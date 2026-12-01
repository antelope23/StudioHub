"""Generate an instrumental cover conditioned on a dry hook with ACE-Step 1.5."""

import json
import math
import re
import tempfile
from pathlib import Path

import numpy as np
import soundfile as sf

from .audio import audio_info, resample
from .runtime import (CreativeError, Progress, V3Artifact, allow_model, install_artifacts,
                      open_job, read_catalog, run_mlx_stage, valid_wav)


SAMPLE_RATE = 44_100
VAE_SAMPLE_RATE = 48_000
LATENT_RATE = 25
VAE_HOP = VAE_SAMPLE_RATE // LATENT_RATE
VAE_TILE = 128  # latent frames, with context on both sides of the tile
VAE_CONTEXT = 48
MAX_HOOK_SECONDS = 30

STAGES = (
    ("ace_plan", "acestep-5Hz-lm-0.6B"),
    ("ace_text", "ace-qwen3-embedding-0.6b"),
    ("ace_vae_encode", "ace-vae"),
    ("ace_dit", "acestep-v15-turbo"),
    ("ace_vae_decode", "ace-vae"),
)


def _metadata(options):
    bpm = options.get("bpm")
    if bpm is not None and (type(bpm) not in (int, float) or not 30 <= bpm <= 300):
        raise CreativeError("invalid_request", "bpm must be a number between 30 and 300.")
    key = options.get("keyscale", options.get("key"))
    if key is not None:
        normalized = key.split("·")[0].strip().replace("♯", "#").replace("♭", "b") if isinstance(key, str) else ""
        if not re.fullmatch(
            r"[A-G][#b]? (?:minor|major|harmonic minor|dorian|phrygian|mixolydian)", normalized, re.IGNORECASE
        ):
            raise CreativeError("invalid_request", "key must be a Beat Finder key such as F# minor.")
        key = normalized[0].upper() + normalized[1:].lower()
    lyrics = options.get("lyrics", "")
    if not isinstance(lyrics, str) or len(lyrics) > 4000:
        raise CreativeError("invalid_request", "lyrics must be text of at most 4000 characters.")
    seed = options.get("seed", 0)
    if type(seed) is not int or not 0 <= seed < 2**32:
        raise CreativeError("invalid_request", "seed must be an unsigned 32-bit integer.")
    return bpm, key, lyrics, seed


def run(request, ctx, prompt):
    bpm, key, lyrics, seed = _metadata(request.options)
    ssd, work, source = open_job(ctx, request.input)
    info = audio_info(source)
    duration = info.frames / info.samplerate
    frames = round(duration * SAMPLE_RATE)
    if not frames or duration > MAX_HOOK_SECONDS:
        raise CreativeError("invalid_request", f"Provide a dry hook up to {MAX_HOOK_SECONDS} seconds long.")
    catalog = read_catalog()["models"]
    for _, model in STAGES:
        allow_model(catalog[model], request.commercial_safe_only)

    progress = Progress(ctx)
    with tempfile.TemporaryDirectory(dir=work, prefix="ace-") as directory:
        output = Path(directory) / "background_music.wav"
        payload = dict(input=str(source), scratch=directory, output=str(output), prompt=prompt,
                       bpm=bpm, keyscale=key, lyrics=lyrics, seed=seed, duration=duration, output_frames=frames)
        width = 0.98 / len(STAGES)
        for index, (stage, model_id) in enumerate(STAGES):
            name = f"creative_ai.{stage}"
            start = index * width
            progress.emit(name, start)
            run_mlx_stage(ctx, stage, model_id, payload,
                          lambda fraction, **counts: progress.emit(name, start + width * fraction, **counts))
        valid_wav(output, sample_rate=SAMPLE_RATE, frames=frames, channels=2)
        output, = install_artifacts(ctx, ssd, work, (output,))
    return [V3Artifact("background_music", output, "audio/wav")]


def _caption(payload):
    parts = ["Instrumental backing track for a recorded vocal hook. No singing or spoken voices."]
    if payload["bpm"] is not None:
        parts.append(f"{payload['bpm']:g} BPM.")
    if payload["keyscale"] is not None:
        parts.append(f"Key: {payload['keyscale']}.")
    parts.append(payload["prompt"])
    return " ".join(parts)


def plan(payload, directory, mx, check, notify):
    from mlx_audio.tts.models.ace_step.lm import ACEStepLM, LMConfig

    duration = max(1, math.ceil(payload["duration"]))
    planner = ACEStepLM(LMConfig(model_size=str(directory), max_new_tokens=360 + duration * 5))
    planner.load()
    check()
    codes, _ = planner.generate_audio_codes(
        caption=_caption(payload), lyrics=payload["lyrics"], duration=duration, language="unknown", seed=payload["seed"],
    )
    indices = planner.parse_audio_codes(codes)[:duration * 5]
    check()
    if not indices:
        raise CreativeError("stage_failed", "ACE-Step 5 Hz LM did not return any audio codes.")
    np.save(Path(payload["scratch"]) / "ace-plan.npy", np.asarray(indices, dtype=np.int32))
    notify(1.0)


def encode_text(payload, directory, mx, check, notify):
    from mlx_audio.tts.models.ace_step.config import SFT_GEN_PROMPT, TASK_INSTRUCTIONS
    from mlx_audio.tts.models.ace_step.text_encoder import TextEncoder

    encoder = TextEncoder(str(directory))
    check()
    bpm = payload["bpm"] if payload["bpm"] is not None else "N/A"
    key = payload["keyscale"]
    # ACE-Step defines keyscale metadata for major and minor. The caption carries other modes.
    if key is None or key.split(" ", 1)[1] not in ("major", "minor"):
        key = "N/A"
    metadata = f"- bpm: {bpm}\n- timesignature: N/A\n- keyscale: {key}\n- duration: {payload['duration']:.2f} seconds\n"
    text, text_mask = encoder.encode(SFT_GEN_PROMPT.format(TASK_INSTRUCTIONS["cover"], _caption(payload), metadata))
    lyrics, lyric_mask = encoder.embed_tokens("# Languages\nunknown\n\n# Lyric\n[instrumental]<|endoftext|>")
    arrays = dict(text=text, text_mask=text_mask, lyrics=lyrics, lyric_mask=lyric_mask)
    mx.eval(*arrays.values())
    check()
    np.savez(Path(payload["scratch"]) / "ace-text.npz",
             **{name: np.asarray(value.astype(mx.float32)) for name, value in arrays.items()})
    notify(1.0)


def _load_vae(directory, mx):
    import mlx.nn as nn
    from mlx_audio.tts.models.ace_step.vae import AutoencoderOobleck

    config = json.loads((directory / "vae/config.json").read_text())
    fields = ("audio_channels", "channel_multiples", "decoder_channels", "decoder_input_channels",
              "downsampling_ratios", "encoder_hidden_size", "sampling_rate")
    vae = AutoencoderOobleck(**{key: config[key] for key in fields if key in config})
    weights = mx.load(str(directory / "vae/diffusion_pytorch_model.safetensors"))
    # Diffusers saves weight-normalized convolution parameters under parametrizations.weight.
    weights = [(key.replace("parametrizations.weight.original0", "weight_g")
                   .replace("parametrizations.weight.original1", "weight_v"), value.astype(mx.float32))
               for key, value in weights.items()]
    nn.Module.load_weights(vae, weights, strict=True)
    mx.eval(vae.parameters())
    vae.eval()
    if vae.sampling_rate != VAE_SAMPLE_RATE or vae.hop_length != VAE_HOP:
        raise CreativeError("unsupported_backend", "Unexpected ACE-Step VAE rate or frame hop.")
    return vae


def _tiles(length):
    for start in range(0, length, VAE_TILE):
        stop = min(start + VAE_TILE, length)
        yield start, stop, max(0, start - VAE_CONTEXT), min(length, stop + VAE_CONTEXT)


def encode_vocal(payload, directory, mx, check, notify):
    vae = _load_vae(directory, mx)
    check()
    audio, rate = sf.read(payload["input"], dtype="float32", always_2d=True)
    if not np.isfinite(audio).all() or not np.any(audio):
        raise CreativeError("invalid_request", "The dry hook is silent or contains non-finite samples.")
    audio = resample(audio, rate, VAE_SAMPLE_RATE)
    if audio.shape[1] == 1:
        audio = np.repeat(audio, 2, axis=1)
    # FSQ groups five 25 Hz frames into one 5 Hz code.
    length = math.ceil(len(audio) / (5 * VAE_HOP)) * 5
    audio = np.pad(audio, ((0, length * VAE_HOP - len(audio)), (0, 0)))
    latent = np.empty((1, length, 64), dtype=np.float32)
    for start, stop, left, right in _tiles(length):
        check()
        tile = mx.array(audio[left * VAE_HOP:right * VAE_HOP].T[None, :, :])
        value = vae.encode(tile)[:, start - left:stop - left, :]
        mx.eval(value)
        latent[:, start:stop, :] = np.asarray(value)
        del tile, value
        mx.clear_cache()
        check()
        notify(stop / length)
    np.save(Path(payload["scratch"]) / "ace-vocal.npy", latent)


def diffuse(payload, directory, mx, check, notify):
    from mlx_audio.tts.models.ace_step import Model, ModelConfig
    from mlx_audio.utils import apply_quantization

    scratch = Path(payload["scratch"])
    config = json.loads((directory / "config.json").read_text())
    if not config["is_turbo"] or config["quantization"]["bits"] != 4:
        raise CreativeError("unsupported_backend", "ACE-Step requires the pinned 4-bit Turbo DiT.")
    model = Model(ModelConfig.from_dict(config))
    weights = mx.load(str(directory / "model.safetensors"))
    apply_quantization(model, config, weights)
    missing, _ = model.load_weights(weights, strict=False)
    if missing:
        raise CreativeError("stage_failed", f"ACE-Step DiT checkpoint is missing weights: {', '.join(missing[:6])}.")
    del weights
    mx.eval(model.parameters())
    model.eval()
    check()
    notify(0.2)

    vocal = mx.array(np.load(scratch / "ace-vocal.npy")).astype(model.dtype)
    silence = np.load(directory / "silence_latent.npy").transpose(0, 2, 1)
    reference = mx.array(silence[:, :model.config.timbre_fix_frame, :]).astype(model.dtype)
    with np.load(scratch / "ace-text.npz") as text:
        embeddings = {key: mx.array(text[key]).astype(model.dtype) for key in text.files}

    # The vocal sets the cover timing. Blend the LM's arrangement into the interval it planned.
    src_codes, _ = model.tokenizer.tokenize(vocal)
    vocal_context = model.detokenizer(src_codes).astype(model.dtype)
    indices = mx.array(np.load(scratch / "ace-plan.npy"))[None, :, None]
    plan_context = model.detokenizer(model.tokenizer.quantizer.get_output_from_indices(indices)).astype(model.dtype)
    planned = min(vocal_context.shape[1], plan_context.shape[1])
    hints = mx.concatenate((0.8 * vocal_context[:, :planned] + 0.2 * plan_context[:, :planned],
                            vocal_context[:, planned:]), axis=1)
    mx.eval(hints)
    check()
    notify(0.35)

    result = model.generate_audio(
        text_hidden_states=embeddings["text"], text_attention_mask=embeddings["text_mask"],
        lyric_hidden_states=embeddings["lyrics"], lyric_attention_mask=embeddings["lyric_mask"],
        refer_audio_acoustic_hidden_states_packed=reference, refer_audio_order_mask=mx.array([0], dtype=mx.int32),
        src_latents=vocal, chunk_masks=mx.ones_like(vocal), is_covers=mx.ones((1,), dtype=model.dtype),
        seed=payload["seed"], fix_nfe=8, guidance_scale=1.0, lm_hints_25hz=hints,
    )
    latent = result["target_latents"].astype(mx.float32)
    mx.eval(latent)
    check()
    np.save(scratch / "ace-generated.npy", np.asarray(latent))
    notify(1.0)


def decode_bgm(payload, directory, mx, check, notify):
    vae = _load_vae(directory, mx)
    check()
    latent = np.load(Path(payload["scratch"]) / "ace-generated.npy")
    length = latent.shape[1]
    audio = np.empty((length * VAE_HOP, 2), dtype=np.float32)
    for start, stop, left, right in _tiles(length):
        check()
        tile = mx.array(latent[:, left:right, :])
        result = vae.decode(tile)[0, :, (start - left) * VAE_HOP:(stop - left) * VAE_HOP]
        mx.eval(result)
        audio[start * VAE_HOP:stop * VAE_HOP] = np.asarray(result).T
        del tile, result
        mx.clear_cache()
        check()
        notify(0.9 * stop / length)
    trimmed = resample(audio, VAE_SAMPLE_RATE, SAMPLE_RATE)[:payload["output_frames"]]
    if not np.isfinite(trimmed).all() or not np.any(trimmed):
        raise CreativeError("stage_failed", "ACE-Step produced silence or non-finite audio.")
    sf.write(payload["output"], trimmed, SAMPLE_RATE, subtype="FLOAT")
    notify(1.0)
