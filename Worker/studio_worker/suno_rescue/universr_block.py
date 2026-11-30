"""Bound ConvNeXt activation sizes while retaining full-window conditioning."""


MAX_EXPANDED_FLOATS = 24_000_000


def tiled_block(torch, block, signal, tile_frames):
    # Only the pointwise layers are tiled. Depthwise convolution sees the entire
    # spectrogram, including its original reflect padding at both time boundaries.
    encoded = block.dwconv(signal).permute(0, 2, 3, 1)
    frames = encoded.shape[2]
    tiles = range(0, frames, tile_frames)

    def expand(start):
        return block.act(block.pwconv1(block.norm(encoded[:, :, start:start + tile_frames])))

    # Global response normalization needs each channel's L2 norm across the
    # entire frequency/time plane. Reduce the tiles first, then recompute one
    # tile at a time under the same global normalizer.
    squared_norms = torch.zeros_like(block.grn.gamma).expand(signal.shape[0], -1, -1, -1).clone()
    for start in tiles:
        magnitude = torch.linalg.vector_norm(expand(start), dim=(1, 2), keepdim=True)
        squared_norms.add_(magnitude.square())
    magnitude = squared_norms.sqrt_()
    gain = block.grn.gamma * (magnitude / (magnitude.mean(dim=-1, keepdim=True) + 1e-6)) + 1

    output = torch.empty_like(signal)
    for start in tiles:
        end = min(frames, start + tile_frames)
        features = expand(start).mul_(gain).add_(block.grn.beta)
        residual = block.pwconv2(features).permute(0, 3, 1, 2)
        output[..., start:end] = signal[..., start:end] + block.drop_path(residual)
        del features, residual
    return output


def project_conditioning(torch, conv, signal, condition, gain, bias, tile_frames=64):
    """Project the frequency-conditioned input without a full 384-channel spatial tensor."""
    batch, _, frequencies, frames = signal.shape
    projected = signal.new_empty((batch, conv.out_channels, frequencies, frames))
    gain = gain.T[None, :, :, None]
    bias = bias.T[None, :, :, None]
    for start in range(0, frames, tile_frames):
        end = min(start + tile_frames, frames)
        spatial = condition[:, :, None, start:end] * gain
        spatial.add_(bias)
        projected[..., start:end] = conv(torch.cat((signal[..., start:end], spatial), dim=1))
    return projected


def _bounded_vector_field(torch, net):
    # Layers and embedding weights come from the pinned UniverSR ConvNeXtUNetCond.
    # During an ODE solve y, the sample rate and positional embeddings are constant.
    functional = torch.nn.functional
    cached_y = cached_sr = cached_condition = None

    def forward(x, t, y, sr_values):
        nonlocal cached_y, cached_sr, cached_condition
        x, pad = net._pad_frames(x)
        batch, _, _, frames = x.shape
        rate = sr_values if isinstance(sr_values, int) else int(sr_values[0])
        embedding = net.sr_embedder(torch.tensor([net.sr_to_idx[rate]], device=x.device)).expand(batch, -1)
        time = net.time_embedder(t) + net.sr_projector(embedding)
        frequencies = net.freq_pos_enc()
        if y is None:
            condition = net.uncond_emb.reshape(1, -1, 1).expand(batch, -1, frames)
        else:
            if y is not cached_y or rate != cached_sr:
                low = functional.pad(y, (0, pad, 0, 0), mode="reflect") if pad else y
                cached_condition = net.conditioning_encoder(low, frequencies[:net.sr_to_lr_bins[rate]], embedding)
                cached_y, cached_sr = y, rate
            condition = cached_condition
        gain, bias = net.film_generator(frequencies[-net.hr_freq_bins:]).chunk(2, dim=-1)
        x = net.init_conv[1](project_conditioning(torch, net.init_conv[0], x, condition, gain, bias))
        skips = [x]
        for encode in net.encoders:
            x = encode(x, time)
            skips.append(x)
        x = net.midcoder(x, time)
        for decode in net.decoders:
            skip = skips.pop()
            if x.shape != skip.shape:
                x = functional.interpolate(x, size=skip.shape[2:])
            x = decode(x + skip, time)
        x = net.final_conv(x + skips.pop())
        return x[..., :-pad] if pad else x

    return forward


def limit_activations(torch, model):
    from universr.models.unet import Block

    def bounded_forward(block):
        original = block.forward

        def forward(x):
            batch, _, frequencies, frames = x.shape
            tile = max(1, MAX_EXPANDED_FLOATS // (batch * frequencies * block.pwconv1.out_features))
            return original(x) if frames <= tile else tiled_block(torch, block, x, tile)

        return forward

    for block in model.modules():
        if isinstance(block, Block):
            block.forward = bounded_forward(block)
    model.model.forward = _bounded_vector_field(torch, model.model)
