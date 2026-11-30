"""Text-guided SAM-Audio separation with bounded, sample-aligned chunks."""

import re
import tempfile
import warnings
from contextlib import ExitStack
from pathlib import Path

import numpy as np
import soundfile as sf

from .audio import audio_info, resample_file
from .runtime import (CreativeError, Progress, V3Artifact, allow_model, install_artifacts,
                      open_job, read_catalog, run_mlx_stage, valid_wav)


SAMPLE_RATE = 48_000
CHUNK_FRAMES = 10 * SAMPLE_RATE
OVERLAP_FRAMES = 2 * SAMPLE_RATE
HOP_FRAMES = CHUNK_FRAMES - OVERLAP_FRAMES
MODEL = "sam-audio-small-fp16"
TEXT_MODEL = "sam-t5-base"


def describe(prompt, mode=None):
    remove = re.match(r"^(?:remove|mute|убери|удали|убрать)\s+", prompt, re.IGNORECASE)
    extract = re.match(r"^(?:isolate|extract|вытащи|выдели|изолируй)\s+", prompt, re.IGNORECASE)
    prefix = remove or extract
    if prefix:
        prompt = re.sub(r"^(?:only|только)\s+", "", prompt[prefix.end():], flags=re.IGNORECASE).strip()
    if mode not in (None, "isolate", "remove") or not prompt:
        raise CreativeError("invalid_request", "SAM-Audio needs a sound description and mode isolate or remove.")
    for pattern, translation in ((r"щелч(?:ок|ки) метронома", "metronome click"),
                                 (r"\bэд[ -]?либы\b", "vocal ad-libs"), (r"\bшум\b", "noise")):
        prompt = re.sub(pattern, translation, prompt, flags=re.IGNORECASE)
    if prompt == "808":
        prompt = "808 bass"
    return prompt, mode or ("remove" if remove else "isolate")


def run(request, ctx, prompt):
    description, mode = describe(prompt, request.options.get("mode"))
    ssd, work, source = open_job(ctx, request.input)
    info = audio_info(source)
    frames = round(info.frames * SAMPLE_RATE / info.samplerate)
    if not frames:
        raise CreativeError("invalid_request", "Input audio is shorter than one sample at 48 kHz.")
    catalog = read_catalog()["models"]
    ctx.check_cancelled()
    allow_model(catalog[MODEL], request.commercial_safe_only)
    allow_model(catalog[TEXT_MODEL], request.commercial_safe_only)
    progress = Progress(ctx)
    with tempfile.TemporaryDirectory(dir=work, prefix="sam-") as directory:
        scratch = Path(directory)
        target, residual = scratch / "target.wav", scratch / "residual.wav"
        payload = dict(input=str(source), scratch=directory, description=description,
                       target=str(target), residual=str(residual))
        stages = [("sam_text", TEXT_MODEL, 0.0, 0.12), ("sam_separate", MODEL, 0.12, 0.86)]
        for stage, model_id, start, width in stages:
            name = f"creative_ai.{stage}"
            progress.emit(name, start)
            run_mlx_stage(ctx, stage, model_id, payload,
                          lambda fraction, **counts: progress.emit(name, start + width * fraction, **counts))
        for path in (target, residual):
            valid_wav(path, sample_rate=SAMPLE_RATE, frames=frames, channels=info.channels)
        target, residual = install_artifacts(ctx, ssd, work, (target, residual))
    if mode == "remove":
        return [V3Artifact("separated_audio", residual, "audio/wav"), V3Artifact("target_audio", target, "audio/wav")]
    return [V3Artifact("separated_audio", target, "audio/wav"), V3Artifact("residual_audio", residual, "audio/wav")]


def separate_file(source, target, residual, predict, check, progress):
    """Run one 10 s block at a time with complementary 2 s Hann fades."""
    fade = (0.5 - 0.5 * np.cos(np.linspace(0.0, np.pi, OVERLAP_FRAMES))).astype(np.float32)[:, None]
    with ExitStack() as stack:
        mix = stack.enter_context(sf.SoundFile(source))
        outputs = [stack.enter_context(sf.SoundFile(path, "w", samplerate=SAMPLE_RATE, channels=mix.channels,
                                                  subtype="FLOAT")) for path in (target, residual)]
        total = max(1, (mix.frames - OVERLAP_FRAMES + HOP_FRAMES - 1) // HOP_FRAMES)
        pending = [None, None]
        for index in range(total):
            check()
            start = index * HOP_FRAMES
            count = min(mix.frames - start, CHUNK_FRAMES)
            mix.seek(start)
            audio = mix.read(CHUNK_FRAMES, dtype="float32", always_2d=True, fill_value=0.0)
            if mix.tell() - start != count or not np.isfinite(audio).all():
                raise CreativeError("invalid_request", "Input audio is truncated or contains non-finite samples.")
            estimates = predict(audio)
            last = index == total - 1
            for stem, (output, estimate) in enumerate(zip(outputs, estimates, strict=True)):
                if estimate.shape != audio.shape or not np.isfinite(estimate).all():
                    raise CreativeError("stage_failed", "SAM-Audio returned an invalid chunk.")
                if pending[stem] is not None:
                    estimate[:OVERLAP_FRAMES] = pending[stem] * (1 - fade) + estimate[:OVERLAP_FRAMES] * fade
                output.write(estimate[:count if last else HOP_FRAMES])
                pending[stem] = estimate[HOP_FRAMES:].copy()
            progress(index + 1, total)


def encode_text(payload, directory, mx, check, notify):
    from mlx_audio.sts.models.sam_audio.text_encoder import T5Config, T5Encoder
    from transformers import AutoTokenizer, T5Config as HFT5Config

    config = HFT5Config.from_pretrained(directory, local_files_only=True)
    encoder = T5Encoder(T5Config.from_hf_config(config))
    weights = T5Encoder.sanitize(mx.load(str(directory / "model.safetensors")))
    encoder.load_weights(list(weights.items()))
    del weights
    encoder.eval()
    check()
    tokenizer = AutoTokenizer.from_pretrained(directory, local_files_only=True)
    tokens = tokenizer([payload["description"]], max_length=512, truncation=True, return_tensors="np")
    mask = mx.array(tokens["attention_mask"])
    embeddings = encoder(input_ids=mx.array(tokens["input_ids"]), attention_mask=mask)
    mx.eval(embeddings, mask)
    check()
    np.savez(Path(payload["scratch"]) / "sam-text.npz", text=np.asarray(embeddings), mask=np.asarray(mask, dtype=bool))
    notify(1.0)


def infer(payload, directory, mx, check, notify):
    from mlx_audio.sts import SAMAudio

    with warnings.catch_warnings():
        warnings.filterwarnings("error", r"Could not load weights:.*|Weights not found at.*|Missing \d+ parameters:.*")
        model = SAMAudio.from_pretrained(directory)
    if model.sample_rate != SAMPLE_RATE:
        raise CreativeError("unsupported_backend", "Unexpected SAM-Audio model rate.")
    # Text encoding is a separate process. Keep the model's lazy T5 loader unused.
    with np.load(Path(payload["scratch"]) / "sam-text.npz") as features:
        text_features, text_mask = mx.array(features["text"]), mx.array(features["mask"])
    mx.eval(text_features, text_mask)
    check()

    def predict(block):
        target, residual = np.empty_like(block), np.empty_like(block)
        for channel in range(block.shape[1]):
            check()
            # Match the diffusion draw across left and right, with batch size one.
            mx.random.seed(0)
            result = model.separate(
                audios=mx.array(block[:, channel][None, None, :]), descriptions=[payload["description"]],
                ode_decode_chunk_size=50, _text_features=text_features, _text_mask=text_mask,
            )
            target[:, channel] = np.asarray(result.target[0]).reshape(-1)
            residual[:, channel] = np.asarray(result.residual[0]).reshape(-1)
            del result
            mx.clear_cache()
            check()
        return target, residual

    source = Path(payload["input"])
    if audio_info(source).samplerate != SAMPLE_RATE:
        converted = Path(payload["scratch"]) / "sam-input.wav"
        resample_file(source, converted, SAMPLE_RATE, check)
        source = converted

    def progress(completed, total):
        notify(completed / total, completed_chunks=completed, total_chunks=total)

    separate_file(source, payload["target"], payload["residual"], predict, check, progress)
