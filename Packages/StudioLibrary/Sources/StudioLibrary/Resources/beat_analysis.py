"""Beat analysis entry point for the SSD Python environment."""

import fcntl
import gc
from importlib import import_module
import json
import os
from pathlib import Path
import stat
import sys


def demix(path):
    from demucs_mlx import model_converter
    from demucs_mlx.api import Separator, save_audio

    # demucs-mlx 1.4.14 falls back to ~/.cache and has no cache or compile
    # parameter on Separator. Override the cache resolver in this child only.
    cache = Path(os.environ["DEMUCS_MLX_CACHE_DIR"])
    cache.mkdir(parents=True, exist_ok=True)
    model_converter.get_mlx_cache_dir = lambda: cache
    separator = Separator(model="htdemucs", batch_size=1)
    _, stems = separator.separate_audio_file(path)
    output = Path("stems")
    output.mkdir()
    for name, samples in stems.items():
        save_audio(samples, output / f"{name}.wav", separator.samplerate)


def structure(path, options):
    import mlx.core as mx
    import mlx.nn as nn
    from allin1_mlx.cli import main
    from allin1_mlx.models import loaders_mlx

    analysis = import_module("allin1_mlx.analyze")
    load_pretrained = analysis.load_pretrained_model_mlx

    class MaterializedFold(nn.Module):
        def __init__(self, model):
            super().__init__()
            self.model = model
            self.cfg = model.cfg

        def __call__(self, samples, return_embeddings=True):
            result = self.model(samples)
            outputs = [result.logits_beat, result.logits_downbeat, result.logits_section,
                       result.logits_function]
            if not return_embeddings:
                result.embeddings = None
            if result.embeddings is not None:
                outputs.append(result.embeddings)
            mx.eval(*outputs)
            mx.clear_cache()
            gc.collect()
            return result

    # Keep the upstream thresholds and ensemble averaging. Its lazy forwards otherwise
    # retain all eight graphs until the caller evaluates the combined result.
    class SequentialEnsemble(loaders_mlx.EnsembleMLX):
        def __init__(self, models, parallel=False):
            super().__init__([MaterializedFold(model) for model in models], parallel=False)

    loaders_mlx.EnsembleMLX = SequentialEnsemble

    def load_model(model_name=None, *, weights_dir=None, weights_path=None, **kwargs):
        if weights_dir is not None and weights_path is None:
            # Passing an explicit SSD directory disables the upstream fallback.
            # Populate missing folds using its checksum-verifying downloader.
            for fold in loaders_mlx.ENSEMBLE_MODELS.get(model_name, [model_name]):
                base = Path(weights_dir) / f"{fold}_mlx"
                weights = [base.with_suffix(suffix) for suffix in (".safetensors", ".npz")]
                configs = [base.with_suffix(suffix) for suffix in (".yaml", ".yml", ".json")]
                if any(file.is_symlink() for file in weights + configs):
                    raise ValueError("Harmonix model files cannot be symlinks.")
                if not any(file.is_file() for file in weights) or not any(file.is_file() for file in configs):
                    loaders_mlx._resolve_fallback_model(fold, cache_dir=Path(weights_dir))
        model = load_pretrained(model_name=model_name, weights_dir=weights_dir, weights_path=weights_path, **kwargs)
        # Upstream inference also passes return_embeddings to a single fold.
        return model if isinstance(model, SequentialEnsemble) else MaterializedFold(model)

    analysis.load_pretrained_model_mlx = load_model
    # Swift supplies a single literal file. Skipping glob expansion preserves names with ? or *.
    analysis.expand_paths = lambda paths: paths
    sys.argv = ["allin1-mlx", str(path), *options]
    main()


def audio_metadata(path):
    import essentia.standard as es

    audio, sample_rate, channels, _, bitrate, _ = es.AudioLoader(filename=str(path))()
    sample_rate = float(sample_rate)
    if not audio.size or sample_rate <= 0:
        raise ValueError("Empty audio")
    peak = max(float(audio.max()), -float(audio.min()))
    duration = len(audio) / sample_rate
    mono = es.MonoMixer()(audio, channels)
    del audio

    # KeyExtractor runs SpectralPeaks -> HPCP -> Key. At 36 bins its average
    # detuning correction shifts the aggregated profile before key estimation.
    guesses = []
    if peak > 0:
        for profile in ("edma", "bgate"):
            key, scale, strength = es.KeyExtractor(
                sampleRate=sample_rate, hpcpSize=36, profileType=profile,
                averageDetuningCorrection=True,
            )(mono)
            guesses.append((float(strength), f"{key} {scale}"))
    strength, key = max(guesses, key=lambda guess: guess[0], default=(None, None))
    onset_density = danceability = None
    if duration >= 1 and peak > 0:
        # OnsetRate is fixed at 44.1 kHz. Danceability accepts the source rate.
        onset_audio = mono if sample_rate == 44100 else es.Resample(
            inputSampleRate=sample_rate, outputSampleRate=44100,
        )(mono)
        _, onset_density = es.OnsetRate()(onset_audio)
        del onset_audio
        danceability, _ = es.Danceability(sampleRate=sample_rate)(mono)
    return {
        "durationSeconds": duration,
        "musicalKey": key,
        "keyStrength": strength,
        "bitrateKbps": round(bitrate / 1000) if bitrate > 0 else None,
        "isClipped": peak >= 0.99997,
        "onsetDensity": float(onset_density) if onset_density is not None else None,
        "rms": float(es.RMS()(mono)),
        "danceability": float(danceability) if danceability is not None else None,
        "subBass": sub_bass_frames(mono, sample_rate),
    }


def sub_bass_frames(mono, sample_rate):
    import numpy as np
    from scipy.signal import butter, sosfilt

    if sample_rate <= 240:
        return []
    band = butter(4, (20, 120), fs=sample_rate, btype="bandpass", output="sos")
    filtered = sosfilt(band, mono)
    step = round(sample_rate / 10)
    complete_samples = len(filtered) // step * step
    frames = filtered[:complete_samples].reshape(-1, step)
    rms = np.sqrt(np.einsum("ij,ij->i", frames, frames) / step)
    return [
        {"timeSeconds": (index + 0.5) * step / sample_rate, "rms": float(level)}
        for index, level in enumerate(rms)
    ]


def main():
    stage, source, *options = sys.argv[1:]
    source = Path(source)
    with os.fdopen(os.dup(sys.stdout.fileno()), "w", encoding="utf-8") as events:
        os.dup2(sys.stderr.fileno(), sys.stdout.fileno())
        if stage == "audio":
            print(json.dumps({"type": "analysis", "audio": audio_metadata(source)}, allow_nan=False),
                  file=events)
            return
        root = Path(os.environ["STUDIOHUB_SSD_ROOT"])
        # The worker's model gate also holds this SSD-wide lock. A separate
        # command-line render can run alongside the host's scheduling queue.
        flags = os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK
        lock = os.open(root / ".studiohub-inference.lock", flags, 0o600)
        try:
            info = os.fstat(lock)
            if not stat.S_ISREG(info.st_mode) or info.st_dev != root.stat().st_dev:
                raise ValueError("Invalid StudioHub inference lock.")
            fcntl.flock(lock, fcntl.LOCK_EX)
            import mlx.core as mx

            mx.set_cache_limit(0)
            try:
                if stage == "demix":
                    demix(source)
                elif stage == "structure":
                    structure(source, options)
                else:
                    raise ValueError("Unknown analysis stage")
            finally:
                mx.clear_cache()
                gc.collect()
        finally:
            os.close(lock)


if __name__ == "__main__":
    main()
