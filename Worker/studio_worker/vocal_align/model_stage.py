"""Private subprocess entry point for local, batch-one ONNX inference."""

import json
import os
import sys
from dataclasses import asdict
from pathlib import Path

import numpy as np
import soundfile as sf

from ..storage import SSD
from .audio import centered_read
from .models import load_profile
from .phonemes import ctc_inputs, decode_ctc, decode_hubert, singing_sequence
from .runtime import check_memory, memory_scope
from .warp import AlignmentError


def _session(profile):
    import onnxruntime as ort

    options = ort.SessionOptions()
    options.intra_op_num_threads = 2
    options.inter_op_num_threads = 1
    options.enable_cpu_mem_arena = False
    options.enable_mem_pattern = False
    options.graph_optimization_level = ort.GraphOptimizationLevel.ORT_DISABLE_ALL
    options.add_session_config_entry("session.disable_prepacking", "1")
    try:
        return ort.InferenceSession(str(profile.file("model.onnx")), sess_options=options,
                                    providers=["CPUExecutionProvider"])
    except (ort.capi.onnxruntime_pybind11_state.InvalidGraph,
            ort.capi.onnxruntime_pybind11_state.NotImplemented) as exc:
        raise AlignmentError("unsupported_backend", f"ONNX export is incompatible with the CPU runtime: {exc}") from exc


def _feed(session, chunk, valid, normalize):
    if normalize and valid:
        audio = chunk[:valid]
        audio -= audio.mean()
        audio /= np.sqrt(audio.var() + 1e-7)
    feed = {}
    for spec in session.get_inputs():
        if spec.name in ("input_values", "waveform", "source", "audio") and len(spec.shape) in (2, 3):
            dtype = np.float16 if spec.type == "tensor(float16)" else np.float32
            waveform = chunk.astype(dtype, copy=False)
            feed[spec.name] = waveform.reshape((1,) * (len(spec.shape) - 1) + (-1,))
        elif spec.name in ("attention_mask", "padding_mask") and len(spec.shape) == 2:
            mask = np.arange(len(chunk))[None, :] < valid
            if spec.name == "padding_mask":
                mask = ~mask
            dtype = {"tensor(int64)": np.int64, "tensor(int32)": np.int32}.get(spec.type, bool)
            feed[spec.name] = mask.astype(dtype)
        else:
            raise AlignmentError("unsupported_backend", f"Unexpected ONNX input {spec.name!r}.")
    return feed


def _outputs(window, names, model, basis):
    if model == "hubertfa":
        return [window[0][0].T, window[1][0, :, None], window[2][0].T], basis
    matrix = np.asarray(window[0][0], dtype=np.float32)
    if names == ("logits",):
        return [matrix], basis
    if matrix.ndim != 2 or matrix.shape[1] > 2_048:
        raise AlignmentError("unsupported_backend", "Expected a frame-major SSL hidden state.")
    if basis is None:
        rng = np.random.default_rng(39)
        basis = rng.standard_normal((matrix.shape[1], 64), dtype=np.float32) / np.float32(8)
    unit = matrix / np.maximum(1e-6, np.linalg.norm(matrix, axis=1, keepdims=True))
    return [unit @ basis], basis


def _predict(session, path, profile, hop, names):
    """Blend overlapping model predictions on their own frame grid."""
    model = profile.model_id
    with sf.SoundFile(path) as audio:
        rate = audio.samplerate
        if rate != profile.rate or audio.channels != 1:
            raise AlignmentError("invalid_request", "The model input must use its mono analysis grid.")
        window_size, advance = 10 * rate, 8 * rate
        total = (audio.frames + hop - 1) // hop
        check_memory()
        weights = np.zeros(total, dtype=np.float32)
        combined = []
        basis = None
        overlap_frames = 0
        covered = 0
        for position in range(0, audio.frames, advance):
            check_memory()
            valid = min(window_size, audio.frames - position)
            chunk = centered_read(audio, position, position + window_size)[:, 0]
            inputs = _feed(session, chunk, valid, normalize=model != "hubertfa")
            outputs, basis = _outputs(session.run(list(names), inputs), names, model, basis)
            check_memory()
            if not all(np.isfinite(o).all() for o in outputs):
                raise AlignmentError("stage_failed", "ONNX returned nonfinite vocal features.")
            if not combined:
                check_memory()
                combined = [np.zeros((total, matrix.shape[1]), dtype=np.float32) for matrix in outputs]
                overlap_frames = max(0, min(map(len, outputs)) - advance // hop)
            first = position // hop
            count = min(total - first, window_size // hop, min(map(len, outputs)))
            end = first + count
            overlap = min(count, overlap_frames, window_size // hop - advance // hop)
            factor = np.ones(count, dtype=np.float32)
            fade = np.sin(np.linspace(0, np.pi / 2, overlap, dtype=np.float32)) ** 2
            done = position + window_size >= audio.frames
            if position and overlap:
                factor[:overlap] = fade
            if not done and overlap:
                factor[-overlap:] = 1 - fade
            for output, values in zip(combined, outputs):
                output[first:end] += factor[:, None] * values[:count]
            weights[first:end] += factor
            covered = end
            if done:
                break
        if not covered or np.any(weights[:covered] <= 0):
            raise AlignmentError("stage_failed", "ONNX did not cover the vocal timeline.")
        for output in combined:
            output[:covered] /= weights[:covered, None]
        return [output[:covered] for output in combined], audio.frames / rate


def _run(data):
    ssd = SSD(data["root"])
    profile = load_profile(ssd, data["model_id"])
    if profile is None:
        raise AlignmentError("unsupported_backend", "The model profile disappeared before inference.")
    model = profile.model_id
    if model == "hubertfa":
        config = json.loads(profile.file("config.json").read_text(encoding="utf-8"))
        vocab = json.loads(profile.file("vocab.json").read_text(encoding="utf-8"))
        mel = config["mel_spec_config"]
        if profile.file("VERSION").read_text().strip() != "5" or mel["sample_rate"] != profile.rate or mel["hop_size"] != 441:
            raise AlignmentError("unsupported_backend", "Expected a HubertFA v5 export on the 10 ms grid.")
        japanese_dict = None
        if data["language"] == "ja" and os.getenv("OPEN_JTALK_DICT_DIR"):
            japanese_dict = ssd.path(os.environ["OPEN_JTALK_DICT_DIR"])
            if not ssd.path(japanese_dict / "sys.dic").is_file():
                raise AlignmentError("unsupported_backend", "OPEN_JTALK_DICT_DIR needs a local Open JTalk sys.dic.")
            for asset in japanese_dict.iterdir():
                ssd.path(asset)
        units = singing_sequence(profile, vocab, data["transcript"], data["language"], japanese_dict)
        names = ("ph_frame_logits", "ph_edge_logits", "cvnt_logits")
        hop = 441
    elif model == "mms-300m":
        units, blank, ctc = ctc_inputs(profile, data["transcript"], data["language"])
        names, hop = ("logits",), 320
    else:
        names = (profile.manifest.get("embedding_output", "last_hidden_state"),)
        hop = 320
    check_memory()
    session = _session(profile)
    check_memory()
    for source, destination in zip(data["audio"], data["results"], strict=True):
        path = ssd.path(destination)
        features, duration = _predict(session, ssd.path(source), profile, hop, names)
        if model == "hubertfa":
            phone_scores, boundary_scores, nonlexical = features
            phones = decode_hubert(phone_scores, boundary_scores[:, 0], nonlexical, units, vocab["vocab"],
                                   vocab["non_lexical_phonemes_dict"].get("AP"), duration=duration, step=hop / profile.rate)
        elif model == "mms-300m":
            phones = decode_ctc(features[0], units, blank, ctc, duration)
        else:
            times = (np.arange(len(features[0]), dtype=np.float32) * hop + 200) / profile.rate
            embeddings = np.column_stack((times, features[0]))
            np.save(path, embeddings, allow_pickle=False)
            del embeddings, features
            continue
        with path.open("w", encoding="utf-8") as stream:
            json.dump([asdict(phone) for phone in phones], stream, ensure_ascii=False, allow_nan=False)
        del features, phones
        if model == "hubertfa":
            del phone_scores, boundary_scores, nonlexical
    check_memory(force=True)


def main():
    request_path, error_path = map(Path, sys.argv[1:])
    try:
        with memory_scope(peer_pid=os.getppid()):
            _run(json.loads(request_path.read_text(encoding="utf-8")))
    except Exception as exc:
        if isinstance(exc, AlignmentError):
            code = exc.code
        elif isinstance(exc, ImportError):
            code = "unsupported_backend"
        elif isinstance(exc, MemoryError):
            code = "memory_budget_exceeded"
        else:
            code = "stage_failed"
        error_path.write_text(json.dumps({"code": code, "message": str(exc)}), encoding="utf-8")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
