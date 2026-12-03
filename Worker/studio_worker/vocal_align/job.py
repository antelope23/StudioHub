"""Batch orchestration for the V3 context and direct Python callers."""

import json
import os
import re
import tempfile
import warnings
from pathlib import Path
from types import SimpleNamespace

import numpy as np

from ..release3.contracts import V3Artifact, V3Error
from ..storage import SSD
from .alignment import Settings, ctc_map, identity, lyrics_map, textless_map
from .audio import ANALYSIS_RATE, DELIVERY_RATE, protect_delivery_peak, resample_wav, wav_info
from .features import extract, with_embeddings
from .models import infer, profiles
from .phonemes import Phone
from .render import render
from .runtime import check_memory, memory_scope
from .warp import AlignmentError


def _root(root):
    if not root:
        raise AlignmentError("ssd_unavailable", "Set STUDIOHUB_SSD_ROOT to the mounted StudioHub SSD.")
    try:
        return SSD(root)
    except OSError as exc:
        raise AlignmentError("ssd_unavailable", f"Cannot open the StudioHub SSD: {exc}") from exc


def _request_text(options):
    transcript = options.get("transcript", "")
    if not isinstance(transcript, str):
        raise AlignmentError("invalid_request", "transcript must be a string.")
    transcript = transcript.strip()
    default_language = "en"
    if re.search(r"[А-Яа-яЁё]", transcript):
        default_language = "ru"
    elif re.search(r"[\u3040-\u30ff]", transcript):
        default_language = "ja"
    elif re.search(r"[\u3400-\u9fff]", transcript):
        default_language = "zh"
    language = options.get("language", default_language)
    if not isinstance(language, str) or not re.fullmatch(r"[a-z]{2,3}", language.lower()):
        raise AlignmentError("invalid_request", "language must be an ISO 639-1 or 639-3 code.")
    language = {"eng": "en", "rus": "ru", "cmn": "zh", "zho": "zh", "jpn": "ja"}.get(language.lower(), language.lower())
    return transcript, language


def _progress(ctx, stage, progress, **fields):
    ctx.emit({"event": "progress", "stage": f"auto_aligner.{stage}", "progress": progress, **fields})


def _maps(reference, reference_info, backings, infos, settings, transcript, language, commercial_only, ssd, work, ctx):
    if not settings.tightness:
        for info in infos:
            ctx.check_cancelled()
            yield identity(info.samplerate, info.frames)
        return

    sources = [reference, *backings]
    analysis = [work / f"analysis-{i}.wav" for i in range(len(sources))]
    for source, prepared in zip(sources, analysis):
        resample_wav(source, prepared, ANALYSIS_RATE, ctx.check_cancelled, mono=True)

    failure = None
    for profile in profiles(ssd, settings, transcript, language, commercial_only):
        textless = profile is None or profile.model_id in ("wavlm", "contentvec")
        extension = ".npy" if textless else ".json"
        model_outputs = [work / f"features-{i}{extension}" for i in range(len(sources))]
        if profile is None:
            if settings.feature_backend == "auto":
                ctx.emit({"event": "warning", "code": "ssl_unavailable", "message": "Using local MFCC/chroma features."})
            break
        model_inputs = analysis
        if profile.rate != ANALYSIS_RATE:
            model_inputs = [work / f"singing-{i}.wav" for i in range(len(sources))]
            for source, prepared in zip(sources, model_inputs):
                resample_wav(source, prepared, profile.rate, ctx.check_cancelled, mono=True)
        _progress(ctx, "features", 0.10)
        try:
            infer(profile, model_inputs, model_outputs, transcript, language, work, ssd, ctx)
            break
        except (AlignmentError, V3Error) as exc:
            automatic = settings.feature_backend == "auto" if textless else settings.mode == "auto"
            if not automatic or exc.code != "unsupported_backend":
                raise
            failure = exc
            ctx.emit({"event": "warning", "code": exc.code, "message": str(exc)})
    else:
        raise failure or AlignmentError("unsupported_backend", "No model could perform this alignment.")

    def load_features(index):
        features = extract(analysis[index], ctx.check_cancelled)
        if profile is not None:
            embeddings = np.load(model_outputs[index], mmap_mode="r", allow_pickle=False)
            features = with_embeddings(features, embeddings)
        return features

    def load_phones(index):
        path = model_outputs[index]
        check_memory()
        return [Phone(**span) for span in json.loads(path.read_text(encoding="utf-8"))]

    lead = load_features(0) if textless else load_phones(0)
    mms_lead = extract(analysis[0], ctx.check_cancelled) if profile and profile.model_id == "mms-300m" else None
    _progress(ctx, "align", 0.25, completed_chunks=0, total_chunks=len(backings))
    for i, info in enumerate(infos, 1):
        ctx.check_cancelled()
        check_memory()
        same_duration = info.frames * reference_info.samplerate == reference_info.frames * info.samplerate
        if textless:
            backing = load_features(i)
            yield textless_map(lead, backing, info.samplerate, info.frames, settings, ctx.check_cancelled,
                               preserve_duration=same_duration)
            del backing
        elif mms_lead is not None:
            acoustic = extract(analysis[i], ctx.check_cancelled)
            warp, warning = ctc_map(lead, load_phones(i), mms_lead, acoustic, info.samplerate, info.frames, settings,
                                    ctx.check_cancelled, preserve_duration=same_duration)
            if warning:
                ctx.emit({"event": "warning", "code": "unreliable_lyrics", "message": warning, "backing": i})
            del acoustic
            yield warp
        else:
            yield lyrics_map(lead, load_phones(i), info.samplerate, info.frames, settings, preserve_duration=same_duration)


def _input_path(value, field):
    if not isinstance(value, (str, Path)) or not Path(value).is_absolute():
        raise AlignmentError("invalid_request", f"{field} must be an absolute WAV path.")
    return Path(value)


def _managed_work(ssd, directory):
    try:
        work = ssd.path(directory)
        if not work.is_dir():
            raise ValueError("Working directory does not exist.")
        return work
    except (OSError, ValueError) as exc:
        raise AlignmentError("ssd_unavailable", f"Invalid alignment workspace: {exc}") from exc


@memory_scope()
def run(request, ctx):
    options = request.options
    if not isinstance(options, dict):
        raise AlignmentError("invalid_request", "options must be an object.")
    commercial_only = getattr(request, "commercial_safe_only", False)
    if type(commercial_only) is not bool:
        raise AlignmentError("invalid_request", "commercial_safe_only must be a boolean.")
    settings = Settings.from_options(options)
    transcript, language = _request_text(options)
    if settings.mode in ("singing", "ctc") and not transcript:
        raise AlignmentError("invalid_request", f"{settings.mode} mode requires a nonempty transcript.")
    additional = options.get("backings", [])
    if not isinstance(additional, list):
        raise AlignmentError("invalid_request", "backings must be an array of absolute WAV paths.")
    reference = _input_path(options.get("reference"), "reference")
    paths = [_input_path(request.input, "input"), *(_input_path(path, "backings") for path in additional)]
    reference_info = wav_info(reference)
    input_info = [wav_info(path) for path in paths]
    ssd = _root(ctx.ssd_root)
    work = _managed_work(ssd, ctx.work_dir)
    ready = work / "aligned"
    if ready.exists():
        raise AlignmentError("stage_failed", "The job directory already contains alignment output.")

    _progress(ctx, "prepare", 0)
    with tempfile.TemporaryDirectory(prefix="vocal-align-", dir=work) as private:
        scratch = Path(private)
        pending = scratch / "aligned"
        pending.mkdir()
        maps = _maps(reference, reference_info, paths, input_info, settings, transcript, language,
                     commercial_only, ssd, scratch, ctx)
        artifacts = []
        for i, (source, info, warp) in enumerate(zip(paths, input_info, maps, strict=True), 1):
            wav = f"aligned_{i:02}.wav"
            mapping = f"warp_{i:02}.json"
            warp.write(pending / mapping)
            _progress(ctx, "render", 0.25 + 0.70 * (i - 1) / len(paths), completed_chunks=i - 1,
                      total_chunks=len(paths))
            rendered = pending / wav if info.samplerate == DELIVERY_RATE else scratch / "native-rate.wav"
            render(source, pending / mapping, rendered, ssd_root=ssd.root, check_cancelled=ctx.check_cancelled)
            if info.samplerate != DELIVERY_RATE:
                resample_wav(rendered, pending / wav, DELIVERY_RATE, ctx.check_cancelled)
                rendered.unlink()
            protect_delivery_peak(pending / wav, ctx.check_cancelled)
            artifacts.extend([V3Artifact("aligned_vocal", ready / wav, "audio/wav"),
                              V3Artifact("warp_map", ready / mapping, "application/json")])
        ctx.check_cancelled()
        check_memory(force=True)
        pending.rename(ready)
    _progress(ctx, "render", 0.95, completed_chunks=len(paths), total_chunks=len(paths))
    return artifacts


@memory_scope()
def align_pair(reference, backing, *, options=None, ssd_root=None):
    if options is not None and not isinstance(options, dict):
        raise AlignmentError("invalid_request", "options must be an object.")
    ssd = _root(ssd_root or os.getenv("STUDIOHUB_SSD_ROOT"))
    workspace = ssd.path("tmp")
    workspace.mkdir(exist_ok=True)
    reference, backing = Path(reference).resolve(), Path(backing).resolve()
    reference_info = wav_info(reference)
    info = wav_info(backing)
    settings = Settings.from_options(options or {})
    transcript, language = _request_text(options or {})
    def report(event):
        if event.get("code") == "unreliable_lyrics":
            warnings.warn(event["message"], RuntimeWarning, stacklevel=2)

    ctx = SimpleNamespace(emit=report, check_cancelled=lambda: None)
    with ssd.temporary_workspace(), tempfile.TemporaryDirectory(prefix="vocal-align-", dir=workspace) as private:
        return next(_maps(reference, reference_info, [backing], [info], settings, transcript, language, False,
                          ssd, Path(private), ctx))
