"""Release 3 voice conversion, few-shot adaptation and choir job orchestration."""

import json
from hashlib import sha256
from dataclasses import dataclass
from pathlib import Path
from tempfile import TemporaryDirectory

import numpy as np
import soundfile as sf

from ..release3.audio_cpp_bridge import audio_cpp_bridge
from ..release3.contracts import V3Artifact
from .audio import (SAMPLE_RATE, ChunkPlan, apply_source_activity, export_headroom, has_reverb_tail, normalize,
                    phase_correlation, pre_filter, read_mono, resample, source_activity, stereo_bus, studio_post_dsp, write_wav)
from .choir import ChoirPart, articulation, choir_parts, layer_f0, parse_chords, parse_key
from .bootstrap import SOULX
from .models import RVC, SEED, Engine, Registry, RVCVoice, VoiceLabError, check_license
from .pitch import F0_RATE, SweetspotAnalyzer, VocalRange, mask_f0, merge_f0, sample_f0, whisper_gain
from .post import render_preset
from .stages import BACKENDS, Runtime
from .warp import build_warp_map, render_warp, stretch_fallback


@dataclass(frozen=True)
class Voice:
    model: Engine
    reference: Path | None = None
    rvc: RVCVoice | None = None


@dataclass(frozen=True)
class JobOptions:
    voices: tuple[Voice, ...]
    parts: tuple[ChoirPart, ...]
    key: tuple[int, ...] | None
    chords: tuple
    choir: bool
    f0_backend: str
    chunk_seconds: int
    render_mix: bool
    export_dry: bool
    studio_post: bool
    source_air: bool
    post_preset: Path | None
    seed: int
    few_shot_inputs: tuple[Path, ...]
    few_shot_steps: int | None


def _file(value, *, wav=False):
    if not isinstance(value, (str, Path)):
        raise ValueError("Expected an absolute file path.")
    path = Path(value)
    if not path.is_absolute() or not path.is_file() or (wav and path.suffix.lower() != ".wav"):
        raise ValueError(f"Missing or invalid {'WAV ' if wav else ''}file: {path}")
    return path.resolve()


def _flag(options, name, default=False):
    value = options.get(name, default)
    if type(value) is not bool:
        raise ValueError(f"{name} must be a boolean.")
    return value


def _bind_voice(catalog, runtime, model, options):
    if model.id != RVC:
        return Voice(model, reference=_file(options.get("reference"), wav=True))
    declared = options.get("voice_id")
    checkpoint = options.get("checkpoint")
    root = runtime.volume.path(model.data["voice_directory"])
    if checkpoint is not None:
        checkpoint = runtime.volume.path(_file(checkpoint))
        if (not checkpoint.is_relative_to(root) or not 1 <= len(checkpoint.relative_to(root).parts) <= 2
                or checkpoint.suffix.lower() != ".pth"):
            raise ValueError("Choose a .pth checkpoint in the SSD models/rvc_voices directory.")
        voice_name = checkpoint.stem if checkpoint.parent == root else checkpoint.parent.name
        if declared is not None and declared != voice_name:
            raise ValueError("RVC checkpoint and voice_id do not identify the same voice.")
        declared = voice_name
        if checkpoint.parent == root or not runtime.volume.path(checkpoint.parent / "manifest.json").is_file():
            return Voice(model, rvc=_local_voice(catalog, runtime, checkpoint, options))
    elif isinstance(declared, str) and Path(declared).name == declared:
        local = runtime.volume.path(root / f"{declared}.pth")
        if local.is_file() and not runtime.volume.path(root / declared / "manifest.json").is_file():
            return Voice(model, rvc=_local_voice(catalog, runtime, local, options))
    rvc = catalog.rvc_voice(runtime.volume, declared, options, runtime.commercial_safe_only)
    if checkpoint is not None and rvc.weights != checkpoint:
        raise ValueError("RVC checkpoint does not match the manifest.")
    return Voice(model, rvc=rvc)


def _local_voice(catalog, runtime, checkpoint, options):
    index = runtime.volume.path(checkpoint.with_suffix(".index"))
    digest = sha256(str(checkpoint.relative_to(runtime.volume.root)).encode()).hexdigest()[:16]
    with TemporaryDirectory(prefix="rvc-voice-", dir=runtime.work_dir, ignore_cleanup_errors=True) as scratch:
        directory = Path(scratch)
        output = directory / "voice.json"
        runtime.run(RVC, "inspect", [{"output": output}], {"weights": checkpoint}, directory,
                    seconds=10, sample_rate=SAMPLE_RATE, backends=("pytorch_cpu",))
        with output.open(encoding="utf-8") as file:
            details = json.load(file)
    if options.get("encoder", "ContentVec") != "ContentVec":
        raise ValueError("For a custom encoder, specify the voice's encoder in its manifest.")
    rates = catalog.rvc_rates(options)
    return RVCVoice(id=f"local-{digest}", weights=checkpoint, index=index if index.is_file() else None,
                    encoder="ContentVec", vocoder=details["vocoder"], vocal_range=None, **rates)


def _options(request, runtime):
    options = request.options
    if not isinstance(options, dict):
        raise ValueError("Voice Lab options must be an object.")
    catalog = Registry()
    default = catalog.select(options.get("model_id"), runtime.commercial_safe_only)
    choir = options.get("choir_preset")
    if choir is None:
        if any(name in options for name in ("layer_count", "chords")):
            raise ValueError("Layer count and chords require a choir preset.")
        parts = (ChoirPart("lead", 0, 0, 0, 0, 0, 0),)
        key, chords = None, ()
    else:
        parts = choir_parts(choir, options.get("layer_count"))
        key = None
        if "key" in options or any(part.degrees for part in parts):
            key = parse_key(options.get("key"), options.get("scale"))
        chords = parse_chords(options.get("chords", []))

    overrides = options.get("voices", [{}])
    if not isinstance(overrides, list) or not 1 <= len(overrides) <= len(parts):
        raise ValueError("voices must list between one voice and the number of choir parts.")
    voices = []
    for descriptor in overrides:
        if isinstance(descriptor, str):
            if default.id == RVC and Path(descriptor).is_absolute():
                descriptor = {"checkpoint": descriptor}
            else:
                descriptor = {"voice_id" if default.id == RVC else "reference": descriptor}
        if not isinstance(descriptor, dict):
            raise ValueError("A voice requires a reference WAV or an installed RVC voice_id.")
        model = catalog.select(descriptor.get("model_id", default.id), runtime.commercial_safe_only)
        voices.append(_bind_voice(catalog, runtime, model, options | descriptor))

    f0_backend = options.get("f0_backend", "swiftf0")
    if f0_backend not in ("swiftf0", "rmvpe"):
        raise ValueError("f0_backend must be swiftf0 or rmvpe.")
    check_license(catalog.components[f0_backend], runtime.commercial_safe_only)
    chunk_seconds = options.get("chunk_seconds", 10)
    if type(chunk_seconds) is not int or not 10 <= chunk_seconds <= 15:
        raise ValueError("chunk_seconds must be an integer from 10 to 15.")

    studio_post = _flag(options, "apply_studio_post_dsp")
    source_air = _flag(options, "blend_source_air")
    post_preset = _file(options["post_preset"]) if "post_preset" in options else None
    render_mix = _flag(options, "render_mix", choir is None or studio_post or post_preset is not None)
    export_dry = _flag(options, "export_individual_dry", True)
    if not render_mix and not export_dry:
        raise ValueError("Enable either render_mix or export_individual_dry.")
    if (studio_post or post_preset) and not render_mix:
        raise ValueError("Studio post-processing requires a voice_mix export.")
    if source_air and not studio_post:
        raise ValueError("Source air is part of apply_studio_post_dsp.")
    seed = options.get("seed", 0)
    if type(seed) is not int or not 0 <= seed <= 0xFFFFFFFF:
        raise ValueError("seed must be an unsigned 32-bit integer.")

    training_inputs, training_steps = (), None
    if "few_shot_inputs" in options:
        clips = options["few_shot_inputs"]
        if not any(voice.model.id == SEED for voice in voices) or not isinstance(clips, list) or not clips:
            raise ValueError("Seed-VC few_shot_inputs must be a nonempty list of dry WAVs.")
        training_inputs = tuple(dict.fromkeys(_file(clip, wav=True) for clip in clips))
        infos = [sf.info(path) for path in training_inputs]
        if any(info.frames <= 0 or info.channels not in (1, 2) for info in infos):
            raise ValueError("Seed-VC training inputs must contain mono or stereo audio.")
        training_steps = catalog.few_shot_steps(options.get("few_shot_steps"), sum(info.duration for info in infos))
    elif "few_shot_steps" in options:
        raise ValueError("few_shot_steps requires few_shot_inputs.")

    return JobOptions(tuple(voices), parts, key, chords, choir is not None, f0_backend, chunk_seconds, render_mix, export_dry,
                      studio_post, source_air, post_preset, seed, training_inputs, training_steps)


class RenderStages:
    def __init__(self, runtime, options, directory):
        self.runtime = runtime
        self.options = options
        self.directory = directory
        self.seconds = options.chunk_seconds
        self.reference_cache = {}
        self.content_cache = {}
        self.speaker_cache = {}
        self.wave_cache = {}

    def pitch(self, source, directory, activity=None):
        directory.mkdir(parents=True)
        if activity is None:
            activity = source_activity(source, F0_RATE)
        wave_plan = ChunkPlan(SAMPLE_RATE, len(source), self.seconds)
        out_frames = (len(source) + SAMPLE_RATE // F0_RATE - 1) // (SAMPLE_RATE // F0_RATE)
        pitch_plan = ChunkPlan(F0_RATE, out_frames, self.seconds)
        tasks = []
        for index, chunk in enumerate(wave_plan.chunks):
            self.runtime.checkpoint()
            audio = wave_plan.get(source, chunk)
            if self.options.f0_backend == "swiftf0":
                audio *= np.float32(whisper_gain(audio[:chunk.valid]))
            wav = write_wav(directory / f"pitch-{index:04}.wav", resample(audio, SAMPLE_RATE, 16_000), 16_000)
            tasks.append({"input": wav, "output": directory / f"pitch-{index:04}.npz"})

        self.runtime.run(self.options.f0_backend, "pitch", tasks, {}, directory,
                         seconds=self.seconds, sample_rate=16_000)
        grid = np.arange(pitch_plan.size) / F0_RATE

        def collect():
            for job, chunk in zip(tasks, pitch_plan.chunks, strict=True):
                try:
                    with np.load(self.runtime.volume.path(job["output"]), allow_pickle=False) as raw:
                        f0 = sample_f0(mask_f0(raw["f0"], raw["confidence"]), raw["time_sec"], grid)
                except (OSError, KeyError, ValueError) as error:
                    raise VoiceLabError("stage_failed", "F0 stage returned an invalid pitch track.") from error
                f0[chunk.valid:] = 0
                yield f0

        # A pitch detector can confidently lock onto bleed after whisper gain.
        pitch = merge_f0(pitch_plan, collect())
        pitch[activity < .1] = 0
        return pitch

    def _reference(self, path, rate):
        key = path, rate
        if key in self.reference_cache:
            return self.reference_cache[key]
        directory = self.directory / f"reference-{len(self.reference_cache)}"
        audio = pre_filter(read_mono(path))
        pitch = self.pitch(audio, directory)
        result = self._prepare_reference(audio, pitch, rate, directory)
        self.reference_cache[key] = result
        return result

    def _prepare_reference(self, audio, pitch, rate, directory):
        target = VocalRange.from_f0(pitch)
        if target is None:
            raise VoiceLabError("invalid_request", "No confident pitch in the reference audio.")
        directory.mkdir(exist_ok=True)
        maximum = 10 * F0_RATE
        if len(pitch) > maximum:
            count = np.r_[0, np.cumsum(pitch > 0)]
            start = int(np.argmax(count[maximum:] - count[:-maximum]))
            hop = SAMPLE_RATE // F0_RATE
            audio = audio[start * hop:(start + maximum) * hop]
            pitch = pitch[start:start + maximum]
        wav = write_wav(directory / "reference.wav", resample(normalize(audio), SAMPLE_RATE, rate), rate)
        f0 = directory / "reference-f0.npy"
        np.save(f0, pitch, allow_pickle=False)
        return wav, f0, target

    def reference(self, voice):
        if voice.reference is None:
            return {"reference": None}, voice.rvc.vocal_range
        audio, pitch, target = self._reference(voice.reference, voice.model.sample_rate_hz)
        return {"reference": audio, "reference_f0": pitch}, target

    def _chunks(self, source, rate, directory):
        plan = ChunkPlan(SAMPLE_RATE, len(source), self.seconds)
        jobs = []
        for i, chunk in enumerate(plan.chunks):
            self.runtime.checkpoint()
            wav = write_wav(directory / f"input-{i:04}.wav", resample(plan.get(source, chunk), SAMPLE_RATE, rate), rate)
            jobs.append({"input": wav, "frames": rate * self.seconds, "output_rate": rate,
                         "valid_frames": round(chunk.valid * rate / SAMPLE_RATE), "start_sec": chunk.start // SAMPLE_RATE})
        return jobs

    def _pitch_files(self, jobs, pitch, directory):
        for index, task in enumerate(jobs):
            start = task["start_sec"] * F0_RATE
            size = self.seconds * F0_RATE
            values = pitch[start:start + size]
            output = directory / f"f0-{index:04}.npy"
            np.save(output, np.pad(values, (0, size - len(values))), allow_pickle=False)
            task["f0"] = output

    def _batch(self, model, stage, jobs, params, directory, suffix, *, rate=None, variant="", backends=BACKENDS):
        rate = model.sample_rate_hz if rate is None else rate
        tasks = [job | {"output": directory / f"{stage}-{i:04}{suffix}"} for i, job in enumerate(jobs)]
        identifier = "universr" if stage == "universr" else model.id
        self.runtime.run(identifier, stage, tasks, params, directory, seconds=self.seconds,
                         sample_rate=rate, variant=variant, backends=backends)
        return [self.runtime.volume.path(task["output"]) for task in tasks]

    def native_lead(self, voice, source, directory):
        model_id = "soulx-singer" if voice.model.id == SOULX else SEED
        if not self.runtime.prepare_native(model_id):
            return None
        rate = voice.model.sample_rate_hz
        reference = read_mono(voice.reference, rate)
        path = write_wav(directory / "reference.wav", reference[:10 * rate], rate)
        jobs = self._chunks(source, rate, directory)
        enhanced = []
        for i, job in enumerate(jobs):
            converted = directory / f"soulx-{i:04}.wav"
            seed = (self.options.seed + i) % 2**32
            audio_cpp_bridge(self.runtime.ctx, operation="singing_voice_conversion", model_id=model_id,
                             input_path=job["input"], output_path=converted, reference_path=path,
                             request_options={"seed": seed}, on_progress=lambda fraction: _progress(
                                 self.runtime.ctx, "synthesis", .08 + .12 * (i + fraction) / len(jobs),
                                 completed_chunks=i, total_chunks=len(jobs)))
            info = sf.info(converted)
            audio = read_mono(converted, rate)
            # The SVC decoder quantizes its output to 50 Hz frames.
            if info.samplerate != rate or info.channels != 1 or abs(len(audio) - job["frames"]) > rate // 25:
                error = VoiceLabError("unsupported_backend", f"{voice.model.id} returned an unexpected WAV format or length.")
                self.runtime.fallback_native(model_id, error)
                return None
            padded = np.pad(audio, (0, max(0, job["frames"] - len(audio))))[:job["frames"]]
            write_wav(converted, padded, rate)
            enhanced.append({"input": converted, "seed": seed, "output_rate": SAMPLE_RATE,
                             "frames": SAMPLE_RATE * self.seconds})
        blocks = (self._batch(voice.model, "universr", enhanced, {}, directory, ".wav")
                  if "universr" in voice.model.stages else [item["input"] for item in enhanced])
        plan = ChunkPlan(SAMPLE_RATE, len(source), self.seconds)
        return plan.join((read_mono(block) for block in blocks), independent_voices=True)

    def convert(self, voice, source, pitch, references, directory, random_seed, adapted):
        model = voice.model
        rate = model.sample_rate_hz
        if rate not in self.wave_cache:
            self.wave_cache[rate] = self._chunks(source, rate, directory)
        jobs = [job | {"seed": (random_seed + index) % (2**32)}
                for index, job in enumerate(self.wave_cache[rate])]
        self._pitch_files(jobs, pitch, directory)
        params = dict(references)
        content_variant = ""
        if voice.rvc:
            rvc = voice.rvc
            params.update({"weights": rvc.weights, "index": rvc.index, "vocoder": rvc.vocoder, "encoder": rvc.encoder,
                           "protect": rvc.protect, "index_rate": rvc.index_rate, "rms_mix_rate": rvc.rms_mix_rate})
            if rvc.index is None and rvc.index_rate:
                self.runtime.warning("rvc_index_missing", "RVC voice has no retrieval index.")
                params["index_rate"] = 0.0
            content_variant = rvc.encoder.lower()

        key = (model.id, voice.reference, content_variant)
        if key not in self.content_cache:
            self.content_cache[key] = self._batch(model, "content", jobs, params, directory, ".npz", variant=content_variant)
        for task, content in zip(jobs, self.content_cache[key], strict=True):
            task["content"] = content

        if "speaker" in model.stages:
            if key not in self.speaker_cache:
                self.speaker_cache[key], = self._batch(model, "speaker", [{"input": params["reference"]}], params, directory, ".npy")
            params["speaker"] = self.speaker_cache[key]

        if voice.rvc:
            voice_id = voice.rvc.id
            latents = self._batch(model, "acoustic", jobs, params, directory, ".npz", variant=voice_id, backends=("mlx",))
            vocoder_jobs = [job | {"latent": path} for job, path in zip(jobs, latents, strict=True)]
            rendered = self._batch(model, "vocoder", vocoder_jobs, params, directory, ".wav",
                                   variant=f"{voice.rvc.vocoder.lower()}.{voice_id}", backends=("mlx",))
        else:
            if model.id == SEED and adapted is not None:
                params["adapted_checkpoint"] = adapted
            mel = self._batch(model, "acoustic", jobs, params, directory, ".npy")
            rendered = self._batch(model, "vocoder", [job | {"mel": path} for job, path in zip(jobs, mel, strict=True)],
                                   params, directory, ".wav")
        if "universr" in model.stages:
            for wav in rendered:
                self.runtime.check_wav(wav, rate, rate * self.seconds, channels=1)
            enhancers = [{"input": wav, "seed": job["seed"], "frames": model.output_rate_hz * self.seconds,
                          "output_rate": model.output_rate_hz} for job, wav in zip(jobs, rendered, strict=True)]
            rendered = self._batch(model, "universr", enhancers, {}, directory, ".wav")

        def collect():
            for wav in rendered:
                self.runtime.checkpoint()
                self.runtime.check_wav(wav, model.output_rate_hz, model.output_rate_hz * self.seconds, channels=1)
                yield read_mono(wav)

        return ChunkPlan(SAMPLE_RATE, len(source), self.seconds).join(collect(), independent_voices=True)

    def train(self, model):
        training = self.directory / "training"
        training.mkdir()
        examples = []
        for index, path in enumerate(self.options.few_shot_inputs):
            source = pre_filter(read_mono(path))
            directory = training / f"clip-{index:04}"
            pitch = self.pitch(source, directory)
            jobs = self._chunks(normalize(source), model.sample_rate_hz, directory)
            self._pitch_files(jobs, pitch, directory)
            examples.extend(job for job in jobs if job["valid_frames"] >= model.sample_rate_hz // 2)
        if not examples:
            raise VoiceLabError("invalid_request", "Training data does not contain usable vocal clips.")
        content = self._batch(model, "content", examples, {}, training, ".npz")
        speakers = self._batch(model, "speaker", examples, {}, training, ".npy")
        examples = [job | {"content": features, "speaker": style}
                    for job, features, style in zip(examples, content, speakers, strict=True)]
        checkpoint = training / "ft_model.pth"
        self.runtime.run(SEED, "train", [{"examples": examples, "output": checkpoint}],
                         {"steps": self.options.few_shot_steps, "seed": self.options.seed}, training,
                         seconds=self.seconds, sample_rate=model.sample_rate_hz)
        return self.runtime.volume.path(checkpoint)


def _progress(ctx, stage, progress, **details):
    ctx.emit({"event": "progress", "stage": f"voice_lab.{stage}", "progress": progress, **details})


def _matches_register(source, converted):
    voiced = (source > 0) & (converted > 0)
    if not voiced.any():
        return False
    return np.mean(np.abs(12 * np.log2(converted[voiced] / source[voiced])) < 1) >= .9


def _render(request, runtime, options, directory, published):
    ctx = runtime.ctx
    _progress(ctx, "prepare", .02)
    raw = read_mono(_file(request.input))
    if options.chords and options.chords[-1].start_sec >= len(raw) / SAMPLE_RATE:
        raise ValueError("Chord starts must fall inside the lead clip.")
    filtered = pre_filter(raw)
    activity = source_activity(filtered, F0_RATE)
    if has_reverb_tail(filtered):
        runtime.warning("reverb_detected", "The source has a detectable reverb tail. Dry vocals work best.")
    stages = RenderStages(runtime, options, directory)
    source = normalize(filtered)
    native = None
    first = options.voices[0]
    # Native SVC accepts a scalar transposition. Choir, edited F0 and training
    # use the split stages, which consume the actual per-frame pitch contour.
    if (hasattr(ctx, "request") and first.model.id in (SOULX, SEED) and not options.choir
            and "f0_backend" not in request.options and not options.source_air and not options.few_shot_inputs):
        native_dir = directory / "native-lead"
        native_dir.mkdir()
        try:
            _progress(ctx, "synthesis", .08)
            native = stages.native_lead(first, source, native_dir)
        except Exception as error:
            runtime.fallback_native("soulx-singer" if first.model.id == SOULX else SEED, error)
    if native is None:
        _progress(ctx, "pitch", .08)
        pitch = stages.pitch(filtered, directory / "lead-pitch", activity)
        kinds = articulation(filtered, pitch) if options.choir else None
    trained = None
    if options.few_shot_inputs:
        _progress(ctx, "train", .15)
        trained = stages.train(next(voice.model for voice in options.voices if voice.model.id == SEED))

    files = []
    layout = []
    mixes = []
    export = directory / "export"
    export.mkdir()
    for index, part in enumerate(options.parts):
        runtime.checkpoint()
        _progress(ctx, "synthesis", .25 + .65 * index / len(options.parts),
                  completed_models=index, total_models=len(options.parts))
        voice = options.voices[index % len(options.voices)]
        layer_dir = directory / f"layer-{index+1:02}"
        layer_dir.mkdir()
        if native is None:
            references, target_range = stages.reference(voice)
            sweetspot = SweetspotAnalyzer().analyze(pitch, target_range)
            pitch_seed, warp_seed = map(int, np.random.SeedSequence([options.seed, index]).generate_state(2))
            conditioned = layer_f0(pitch, sweetspot.semitones, part, options.key, options.chords, seed=pitch_seed)
            dry = stages.convert(voice, source, conditioned, references, layer_dir, pitch_seed, trained)
        else:
            dry = native
        dry = apply_source_activity(dry, activity, F0_RATE)
        warp = None
        if options.choir:
            warp = build_warp_map(len(dry), kinds, vowel_ms=part.vowel_ms, consonant_ms=part.consonant_ms, seed=warp_seed)
            dry = render_warp(dry, warp, part.formant_st, layer_dir, runtime)

        name = f"voice_{index+1:02}.wav"
        dry = export_headroom(dry)
        dry_path = write_wav((export if options.export_dry else layer_dir) / name, dry)
        if options.export_dry:
            files.append(("dry_voice", name, "audio/wav"))
        layout.append({"path": name, "name": part.name, "pan": part.pan, "gain_db": part.gain_db,
                       "start_frame": 0, "model_id": voice.model.id})
        if options.render_mix:
            mix_path = dry_path
            if options.studio_post:
                air = None
                if options.source_air and _matches_register(pitch, conditioned):
                    air = raw if warp is None else stretch_fallback(raw, warp, formant_st=0)
                mix_path = write_wav(layer_dir / "post.wav", studio_post_dsp(dry, source_air=air))
            mixes.append((mix_path, part.pan, 10 ** (part.gain_db / 20)))

    metadata = {"schema_version": 1, "sample_rate_hz": SAMPLE_RATE, "frames": len(raw), "layers": layout}
    if options.render_mix:
        _progress(ctx, "mix", .94)
        if options.choir:
            mix = stereo_bus((read_mono(path), pan, gain) for path, pan, gain in mixes)
        else:
            mix = read_mono(mixes[0][0])
        if options.post_preset:
            mix = render_preset(mix, options.post_preset, export.parent, runtime)
        if mix.ndim == 2:
            metadata["phase_correlation"] = phase_correlation(mix)
        write_wav(export / "voice_mix.wav", export_headroom(mix))
        files.append(("voice_mix", "voice_mix.wav", "audio/wav"))
    if options.export_dry:
        (export / "voice_layers.json").write_text(json.dumps(metadata, ensure_ascii=False, allow_nan=False, indent=2), encoding="utf-8")
        files.append(("voice_layout", "voice_layers.json", "application/json"))
    runtime.checkpoint()
    _progress(ctx, "export", .99)
    export.rename(published)
    return [V3Artifact(role, published / path, media_type) for role, path, media_type in files]


def run(request, ctx) -> list[V3Artifact]:
    """Return prepared artifacts to the Release 3 router for atomic publication."""
    try:
        commercial_safe_only = request.commercial_safe_only
        if type(commercial_safe_only) is not bool:
            raise ValueError("commercial_safe_only must be a boolean.")
        runtime = Runtime(ctx, commercial_safe_only)
        options = _options(request, runtime)
        published = runtime.volume.path(runtime.work_dir / "voice_lab")
        if published.exists():
            raise ValueError("Voice Lab job directory already contains staged results.")
        with TemporaryDirectory(prefix="voice-lab-", dir=runtime.work_dir, ignore_cleanup_errors=True) as scratch:
            return _render(request, runtime, options, Path(scratch), published)
    except VoiceLabError:
        raise
    except (ValueError, sf.LibsndfileError) as error:
        if getattr(error, "code", None) and not isinstance(error, sf.LibsndfileError):
            raise
        raise VoiceLabError("invalid_request", str(error)) from error
    except OSError as error:
        code = "ssd_unavailable" if not Path(ctx.ssd_root).is_dir() else "stage_failed"
        raise VoiceLabError(code, str(error)) from error
