import json
import math
import os
import sys
from types import SimpleNamespace

import numpy as np
import pytest
import soundfile as sf


RATE = 48_000


def test_model_subprocess_completes_at_six_gb_and_ignores_its_lifetime_peak(monkeypatch):
    from studio_worker.release3 import runtime as memory
    from studio_worker.vocal_align import runtime

    worker_pid = os.getpid()
    monkeypatch.setattr(memory, "stage_footprint",
                        lambda pid: (200_000_000,) * 2 if pid == worker_pid else (6_000_000_000, 9_000_000_000))
    monkeypatch.setattr(memory, "pressure", lambda: 2)
    assert runtime.run_child([sys.executable, "-c", "import time; time.sleep(0.1)"], lambda: None) == 0


def test_alignment_watchdog_starts_fresh_for_the_next_job(monkeypatch):
    from studio_worker.release3 import runtime as memory
    from studio_worker.vocal_align.runtime import check_memory, memory_scope

    now = 10.0
    monkeypatch.setattr(memory, "pressure", lambda: 2)
    monkeypatch.setattr(memory, "monotonic", lambda: now)
    monkeypatch.setattr(memory, "physical_bytes", lambda: 8_600_000_000)
    with memory_scope():
        check_memory()
        now += .20
        check_memory()
    with memory_scope():
        now += .20
        check_memory()


def take(path, timing, pitch_scale=1.0):
    """A take with known phoneme boundaries, independent pitch, and changing formants."""
    samples = np.zeros(int(3.6 * RATE), dtype=np.float32)
    for index, (start, end) in enumerate(timing):
        a, b = round(start * RATE), round(end * RATE)
        duration = (b - a) / RATE
        times = np.arange(b - a) / RATE
        progress = times / duration
        f0 = (112 + 17 * (index % 4)) * pitch_scale
        phase = 2 * np.pi * f0 * (times + 0.035 * times**2 / duration)
        formant = [710, 390, 480, 820, 410][index % 5] * pitch_scale**0.3
        tone = sum(
            np.sin(harmonic * phase) * (
                0.6 * np.exp(-((harmonic * f0 - formant) / 160) ** 2)
                + 0.4 * np.exp(-((harmonic * f0 - 1_350 - 190 * index) / 250) ** 2)
            )
            for harmonic in range(1, 32)
        )
        envelope = np.minimum(1, np.minimum(times, duration - times) / 0.012)
        samples[a:b] = 0.18 * tone * envelope * (0.8 + 0.2 * np.cos(2 * np.pi * progress))
    sf.write(path, samples, RATE, subtype="FLOAT")
    return samples


LEAD = [(0.265, 0.560), (0.720, 0.995), (1.155, 1.565), (1.810, 2.045), (2.240, 2.710)]
WARPED = [(0.310, 0.645), (0.805, 1.025), (1.185, 1.525), (1.765, 2.065), (2.260, 2.660)]


def assert_landmarks(warp, expected_lead, expected_source):
    lead_landmarks = np.asarray(expected_lead).ravel()
    source_landmarks = np.asarray(expected_source).ravel()
    mapped = np.interp(source_landmarks, [a.src_sec for a in warp], [a.dst_sec for a in warp])
    np.testing.assert_allclose(mapped, lead_landmarks, atol=0.00500001, rtol=0)


def test_rigid_shift_removes_45_ms(tmp_path):
    from studio_worker.vocal_align import align_pair
    from studio_worker.vocal_align.dtw import rigid_shift

    lead = tmp_path / "lead.wav"
    backing = tmp_path / "backing.wav"
    reference = take(lead, LEAD)
    delayed = [(start + 0.045, end + 0.045) for start, end in LEAD]
    take(backing, delayed)
    assert rigid_shift(reference[::240], np.r_[np.zeros(9), reference[::240]][:720]) == 9
    warp = align_pair(lead, backing)
    assert_landmarks(warp, LEAD, delayed)
    assert warp[-1].dst_sec == sf.info(lead).duration


def test_pyramid_aligns_nonlinear_harmony_within_five_ms(tmp_path):
    from studio_worker.vocal_align import align_pair
    from studio_worker.vocal_align.render import render

    lead = tmp_path / "lead.wav"
    harmony = tmp_path / "harmony.wav"
    take(lead, LEAD)
    take(harmony, WARPED, pitch_scale=2 ** (16 / 12))
    warp = align_pair(lead, harmony)
    assert_landmarks(warp, LEAD, WARPED)
    for a, b in zip(warp, warp[1:]):
        assert 0.75 - 1e-9 <= (b.dst_sec - a.dst_sec) / (b.src_sec - a.src_sec) <= 1.5 + 1e-9
    path, output = tmp_path / "harmony.json", tmp_path / "aligned.wav"
    warp.write(path)
    render(harmony, path, output, ssd_root=tmp_path)
    audio, _ = sf.read(output, dtype="float32")
    frame = RATE // 400
    rms = np.sqrt(np.mean(audio[:len(audio) // frame * frame].reshape(-1, frame)**2, axis=1))
    landmarks = np.flatnonzero(np.diff(np.r_[False, rms > 0.025 * rms.max(), False])) / 400
    np.testing.assert_allclose(landmarks, np.asarray(LEAD).ravel(), atol=0.00500001, rtol=0)


def test_textless_can_lengthen_silence_without_stretching_its_neighboring_vowels(tmp_path):
    from studio_worker.vocal_align import align_pair

    lead, backing = tmp_path / "lead.wav", tmp_path / "backing.wav"
    expected = [(0.20, 0.50), (0.79, 1.09)]
    performed = [(0.20, 0.50), (0.70, 1.00)]
    take(lead, expected)
    take(backing, performed)
    warp = align_pair(lead, backing, ssd_root=tmp_path)
    assert_landmarks(warp, expected, performed)


def test_cropping_the_first_silent_interval_respects_sample_ratio_bounds():
    from studio_worker.vocal_align.alignment import Settings, _fit_map

    warp = _fit_map([0, 3, 7], [-2, 2, 6], ["breath", "vowel"], [False, False],
                    np.ones(3, dtype=bool), RATE, 7, Settings(), trim_before=3)
    src, dst = warp.frames(RATE, 7)
    np.testing.assert_array_equal(src, [1, 3, 7])
    np.testing.assert_array_equal(dst, [0, 2, 6])


def test_lyrics_protect_breaths_and_rap_consonants_sample_for_sample():
    from studio_worker.vocal_align.alignment import lyrics_map
    from studio_worker.vocal_align.phonemes import Phone

    backing = [Phone(0.0, 0.06, "п", "consonant"), Phone(0.06, 0.46, "а", "vowel"),
               Phone(0.46, 0.54, "ш", "consonant"), Phone(0.54, 0.69, "AP", "breath"),
               Phone(0.69, 0.79, "SP", "breath"), Phone(0.79, 1.25, "у", "vowel")]
    lead = [Phone(0.03, 0.12, "п", "consonant"), Phone(0.12, 0.57, "а", "vowel"),
            Phone(0.57, 0.67, "ш", "consonant"), Phone(0.67, 0.86, "AP", "breath"),
            Phone(0.86, 0.96, "SP", "breath"), Phone(0.96, 1.42, "у", "vowel")]
    warp = lyrics_map(lead, backing, RATE, int(1.25 * RATE), stationary_vowels=True)
    src, dst = warp.frames(RATE, int(1.25 * RATE))
    locked = np.array([a.kind != "vowel" for a in warp[:-1]])
    np.testing.assert_array_equal(np.diff(dst)[locked], np.diff(src)[locked])
    assert {a.kind for a in warp} == {"consonant", "vowel", "breath"}
    assert src[1] == 2_880
    assert 19_200 < sum(np.diff(dst)[~locked])
    assert dst[-1] == 68_160


def test_warp_json_matches_cli_and_rounds_halves_up(tmp_path):
    from studio_worker.vocal_align.warp import WarpMap

    path = tmp_path / "warp.json"
    path.write_text('[{"src_sec":0,"dst_sec":0.0625,"kind":"vowel"},'
                    '{"src_sec":0.125,"dst_sec":0.1875,"kind":"vowel"}]', encoding="utf-8")
    warp = WarpMap.read(path)
    assert [coordinates.tolist() for coordinates in warp.frames(8, 1)] == [[0, 1], [1, 2]]
    warp.write(path)
    assert json.loads(path.read_text()) == [
        {"src_sec": 0, "dst_sec": 0.0625, "kind": "vowel"},
        {"src_sec": 0.125, "dst_sec": 0.1875, "kind": "vowel"},
    ]


def test_warp_value_immediately_below_half_a_sample_rounds_down():
    from studio_worker.vocal_align.warp import Anchor, WarpMap

    warp = WarpMap([Anchor(0, math.nextafter(0.0625, 0), "vowel"), Anchor(0.125, 0.1875, "vowel")])
    assert warp.frames(8, 1)[1].tolist() == [0, 2]


@pytest.mark.parametrize("last", [
    '{"src_sec":0,"dst_sec":0.1,"kind":"vowel"}',
    '{"src_sec":0.000001,"dst_sec":0.1,"kind":"vowel"}',
    '{"src_sec":0.1,"dst_sec":0,"kind":"vowel"}',
    '{"src_sec":2,"dst_sec":0.1,"kind":"vowel"}',
    '{"src_sec":0.1,"dst_sec":NaN,"kind":"vowel"}',
    '{"src_sec":0.1,"dst_sec":0.1,"kind":"pause"}',
    '{"src_sec":0.1,"dst_sec":0.1,"kind":"breath"}',
    '{"src_sec":0.1,"dst_sec":0.1,"kind":"vowel","extra":0}',
    '{"src_sec":0.1,"dst_sec":0.1,"dst_sec":0.2,"kind":"vowel"}',
])
def test_invalid_warp_never_reaches_renderer(tmp_path, last):
    from studio_worker.vocal_align.warp import WarpMap

    path = tmp_path / "bad.json"
    path.write_text('[{"src_sec":0,"dst_sec":0,"kind":"vowel"},' + last + ']')
    with pytest.raises(ValueError) as exc:
        WarpMap.read(path).frames(RATE, RATE)
    assert exc.value.code == "invalid_warp_map"


@pytest.mark.parametrize("rate", [44_100, 48_000, 96_000])
def test_python_render_crops_offsets_and_copies_unit_ratio(tmp_path, rate):
    from studio_worker.vocal_align.render import render
    from studio_worker.vocal_align.warp import Anchor, WarpMap

    original = (np.arange(rate, dtype=np.float32) / rate).reshape(-1, 1)
    source = tmp_path / "source.wav"
    sf.write(source, original, rate, subtype="FLOAT")
    warp = WarpMap([Anchor(0.05, 0.02, "consonant"), Anchor(0.50, 0.47, "consonant")])
    path = tmp_path / "warp.json"
    warp.write(path)
    result = tmp_path / "out.wav"
    render(source, path, result, ssd_root=tmp_path)
    audio, out_rate = sf.read(result, dtype="float32", always_2d=True)
    assert out_rate == rate and sf.info(result).subtype == "FLOAT"
    assert len(audio) == round(0.47 * rate)
    assert not audio[:round(0.02 * rate)].any()
    np.testing.assert_array_equal(audio[round(0.02 * rate):], original[round(0.05 * rate):rate // 2])
    with pytest.raises(FileExistsError):
        render(source, path, result, ssd_root=tmp_path)


def test_nonlinear_python_render_preserves_pitch_stereo_phase_and_locked_audio(tmp_path):
    from studio_worker.vocal_align.render import render
    from studio_worker.vocal_align.warp import Anchor, WarpMap

    phase = 2 * np.pi * 440 * np.arange(2 * RATE) / RATE
    original = (0.3 * np.stack([np.sin(phase), np.cos(phase)], axis=1)).astype(np.float32)
    source = tmp_path / "source.wav"
    sf.write(source, original, RATE, subtype="FLOAT")
    path = tmp_path / "warp.json"
    WarpMap([Anchor(0, 0, "vowel"), Anchor(0.8, 1.0, "consonant"),
             Anchor(1.1, 1.3, "vowel"), Anchor(2, 2.05, "vowel")]).write(path)
    result = tmp_path / "out.wav"
    render(source, path, result, ssd_root=tmp_path)
    audio, _ = sf.read(result, dtype="float32")
    assert audio.shape == (98_400, 2)
    np.testing.assert_array_equal(audio[48_000:62_400], original[38_400:52_800])
    for start, end in [(0.20, 0.75), (1.45, 1.95)]:
        middle = audio[round(start * RATE):round(end * RATE)]
        spectrum = np.fft.rfft(middle * np.hanning(len(middle))[:, None], axis=0)
        peak = np.argmax(abs(spectrum[:, 0]))
        assert peak * RATE / len(middle) == pytest.approx(440, abs=2)
        assert np.angle(spectrum[peak, 1] / spectrum[peak, 0]) == pytest.approx(np.pi / 2, abs=0.03)
        assert np.sqrt(np.mean(middle**2)) == pytest.approx(0.3 / np.sqrt(2), abs=0.03)


def test_uses_cli_contract_and_reports_cli_rejection(tmp_path):
    from studio_worker.vocal_align.render import render
    from studio_worker.vocal_align.warp import Anchor, WarpMap

    source = tmp_path / "source track.wav"
    sf.write(source, np.ones(RATE, dtype=np.float32), RATE, subtype="FLOAT")
    path = tmp_path / "warp map.json"
    WarpMap([Anchor(0, 0, "vowel"), Anchor(1, 1, "vowel")]).write(path)
    executable = tmp_path / "bin" / "studio-stretch-cli"
    executable.parent.mkdir()
    executable.write_text('#!/bin/sh\nset -eu\n[ "$#" = 7 ]\n[ "$1" = --input ]\n'
                          '[ "$3" = --warp-map ]\n[ -f "$4" ]\n[ "$5" = --output ]\n'
                          '[ "$7" = --vocal-mode ]\ncp "$2" "$6"\n')
    executable.chmod(0o700)
    result = tmp_path / "out.wav"
    render(source, path, result, ssd_root=tmp_path)
    np.testing.assert_array_equal(sf.read(result)[0], np.ones(RATE))
    executable.write_text('#!/bin/sh\nprintf "invalid anchors\\n" >&2\nexit 2\n')
    rejected = tmp_path / "rejected.wav"
    with pytest.raises(ValueError) as exc:
        render(source, path, rejected, ssd_root=tmp_path)
    assert exc.value.code == "invalid_warp_map"
    assert not rejected.exists()


def test_legacy_cli_is_ineligible_and_python_still_renders(tmp_path):
    from studio_worker.vocal_align.render import render
    from studio_worker.vocal_align.warp import Anchor, WarpMap

    source, path, output = [tmp_path / name for name in ("source.wav", "warp.json", "out.wav")]
    original = np.linspace(-0.2, 0.2, RATE, dtype=np.float32)
    sf.write(source, original, RATE, subtype="FLOAT")
    WarpMap([Anchor(0, 0.1, "vowel"), Anchor(1, 1.1, "vowel")]).write(path)
    cli = tmp_path / "bin" / "studio-stretch-cli"
    cli.parent.mkdir()
    cli.write_text('#!/bin/sh\nif [ "$1" = --help ]; then\n'
                   "printf 'studio-stretch-cli INPUT OUTPUT.wav [options]\\n  --time FACTOR\\n'\n"
                   'exit 0\nfi\nprintf "Unknown option --warp-map.\\n" >&2\nexit 2\n')
    cli.chmod(0o700)
    render(source, path, output, ssd_root=tmp_path)
    audio, _ = sf.read(output, dtype="float32")
    assert not audio[:4_800].any()
    np.testing.assert_array_equal(audio[4_800:], original)


def test_native_render_also_copies_protected_input_samples(tmp_path):
    from studio_worker.vocal_align.render import render
    from studio_worker.vocal_align.warp import Anchor, WarpMap

    source, path, output = [tmp_path / name for name in ("source.wav", "warp.json", "out.wav")]
    original = np.linspace(-0.2, 0.2, RATE, dtype=np.float32)
    sf.write(source, original, RATE, subtype="FLOAT")
    WarpMap([Anchor(0, 0, "vowel"), Anchor(0.2, 0.25, "consonant"),
             Anchor(0.3, 0.35, "vowel"), Anchor(1, 1, "vowel")]).write(path)
    cli = tmp_path / "bin" / "studio-stretch-cli"
    cli.parent.mkdir()
    cli.write_text('#!/bin/sh\n[ "$7" = --vocal-mode ] && cp "$2" "$6"\n')
    cli.chmod(0o700)
    render(source, path, output, ssd_root=tmp_path)
    audio, _ = sf.read(output, dtype="float32")
    np.testing.assert_array_equal(audio[12_000:16_800], original[9_600:14_400])


def test_worker_batch_returns_aligned_wavs_and_maps_in_input_order(tmp_path):
    from studio_worker.vocal_align import run
    from studio_worker.vocal_align.warp import WarpMap

    work = tmp_path / "work"
    work.mkdir()
    lead, first, second = [tmp_path / filename for filename in ("lead.wav", "a.wav", "b.wav")]
    take(lead, LEAD)
    delayed = [(a + 0.045, b + 0.045) for a, b in LEAD]
    take(first, delayed)
    take(second, WARPED)
    events = []
    ctx = SimpleNamespace(ssd_root=tmp_path, work_dir=work, emit=events.append, check_cancelled=lambda: None)
    request = SimpleNamespace(input=first, options={"reference": str(lead), "backings": [str(second)]})
    artifacts = run(request, ctx)
    assert [artifact.role for artifact in artifacts] == ["aligned_vocal", "warp_map"] * 2
    assert all(artifact.path.is_relative_to(work) for artifact in artifacts)
    for wav, map_artifact, timing in zip(artifacts[::2], artifacts[1::2], [delayed, WARPED]):
        warp = WarpMap.read(map_artifact.path)
        assert_landmarks(warp, LEAD, timing)
        info = sf.info(wav.path)
        assert (info.samplerate, info.subtype, info.channels) == (RATE, "FLOAT", 1)
        assert info.frames == round(warp[-1].dst_sec * RATE)
    progress = [event["progress"] for event in events if event["event"] == "progress"]
    assert progress == sorted(progress) and progress[-1] < 1.0


def test_v3_render_is_48khz_and_its_map_still_fits_the_original_44100hz_take(tmp_path):
    from studio_worker.vocal_align import run
    from studio_worker.vocal_align.warp import WarpMap

    work = tmp_path / "work"
    work.mkdir()
    backing = tmp_path / "44100hz.wav"
    sf.write(backing, np.zeros((44_106, 2), dtype=np.float32), 44_100, subtype="FLOAT")
    ctx = SimpleNamespace(ssd_root=tmp_path, work_dir=work, emit=lambda _: None, check_cancelled=lambda: None)
    request = SimpleNamespace(input=backing, options={"reference": str(backing), "tightness": 0})
    wav, mapping = run(request, ctx)
    warp = WarpMap.read(mapping.path)
    assert warp.frames(44_100, 44_106)[0].tolist() == [0, 44_106]
    info = sf.info(wav.path)
    assert (info.samplerate, info.frames, info.channels, info.subtype) == (RATE, 48_007, 2, "FLOAT")


def test_auto_recovers_from_a_missing_ssl_checkpoint(tmp_path, monkeypatch):
    from studio_worker.vocal_align import run
    from studio_worker.vocal_align import models

    monkeypatch.setattr(models, "_available", lambda *_: True)
    profile = tmp_path / "models" / "vocal_align" / "contentvec"
    profile.mkdir(parents=True)
    (profile / "manifest.json").write_text(json.dumps({
        "id": "contentvec", "version": "example", "license": "MIT", "license_tier": "commercial_safe",
        "source": "https://github.com/auspicious3000/contentvec", "files": {"model.onnx": "f" * 64},
    }))
    (tmp_path / "tmp").mkdir()
    work = tmp_path / "work"
    work.mkdir()
    lead, backing = tmp_path / "lead.wav", tmp_path / "backing.wav"
    take(lead, LEAD)
    take(backing, WARPED)
    events = []
    ctx = SimpleNamespace(ssd_root=tmp_path, work_dir=work, emit=events.append, check_cancelled=lambda: None)
    request = SimpleNamespace(input=backing, options={"reference": str(lead)})
    assert [artifact.role for artifact in run(request, ctx)] == ["aligned_vocal", "warp_map"]
    assert [ev["code"] for ev in events if ev["event"] == "warning"] == ["unsupported_backend", "ssl_unavailable"]
    request.options["feature_backend"] = "contentvec"
    strict = tmp_path / "strict"
    strict.mkdir()
    ctx.work_dir = strict
    with pytest.raises(ValueError) as exc:
        run(request, ctx)
    assert exc.value.code == "unsupported_backend"
    assert not list(strict.iterdir())


def test_hubertfa_decodes_lexical_frames_aspiration_and_pause():
    from studio_worker.vocal_align.phonemes import decode_hubert

    vocabulary = {"SP": 0, "en/p": 1, "en/aa": 2, "en/s": 3}
    sequence = ["SP", "en/p", "en/aa", "SP", "en/s", "SP"]
    frames = np.full((50, 4), -8.0, dtype=np.float32)
    for a, b, index in [(0, 3, 0), (3, 8, 1), (8, 21, 2), (21, 37, 0), (37, 43, 3), (43, 50, 0)]:
        frames[a:b, index] = 8
    boundaries = np.full(50, -6.0, dtype=np.float32)
    boundaries[[3, 8, 21, 37, 43]] = 6
    nonlexical = np.full((50, 2), -8.0, dtype=np.float32)
    nonlexical[:, 0] = 8
    nonlexical[23:32] = [-8, 8]
    phones = decode_hubert(frames, boundaries, nonlexical, sequence, vocabulary, 1, duration=0.5, step=0.01)
    assert [p.label for p in phones] == ["SP", "en/p", "en/aa", "SP", "AP", "SP", "en/s", "SP"]
    assert phones[2].kind == "vowel"
    assert phones[4].kind == "breath" and phones[4].start == pytest.approx(0.23)
    assert phones[4].end == pytest.approx(0.32)
    assert phones[6].start == pytest.approx(0.37)


def test_hubertfa_can_segment_unspaced_japanese_romaji(tmp_path):
    from studio_worker.vocal_align.phonemes import singing_sequence

    (tmp_path / "ja.txt").write_text("ko\tk o\nn\tN\nni\tn i\nchi\tch i\nwa\tw a\n")
    symbols = ["SP", "ja/k", "ja/o", "ja/N", "ja/n", "ja/i", "ja/ch", "ja/w", "ja/a"]
    vocab = {"dictionaries": {"ja": "ja.txt"}, "vocab": dict(zip(symbols, range(len(symbols)))),
             "language_prefix": True, "silent_phonemes": ["SP"]}
    sequence = singing_sequence(SimpleNamespace(file=lambda name: tmp_path / name), vocab, "konnichiwa", "ja")
    assert [p for p in sequence if p != "SP"] == ["ja/k", "ja/o", "ja/N", "ja/n", "ja/i", "ja/ch", "ja/i", "ja/w", "ja/a"]


def test_hubertfa_backtracks_more_than_255_lyric_states():
    from studio_worker.vocal_align.phonemes import decode_hubert

    repetitions = 150
    sequence = ["SP", *(["en/aa", "SP"] * repetitions)]
    frames = np.tile([[-8.0, 8.0], [8.0, -8.0]], (repetitions, 1)).astype(np.float32)
    edges = np.ones(len(frames), dtype=np.float32)
    spans = decode_hubert(frames, edges, np.zeros((len(frames), 1)), sequence, {"SP": 0, "en/aa": 1}, None,
                          duration=3, step=0.01)
    assert sum(phone.label == "en/aa" for phone in spans) == repetitions


def test_ctc_keeps_multicharacter_russian_sibilants_as_one_fixed_unit():
    from studio_worker.vocal_align.phonemes import ctc_tokens, phones_from_ctc_path

    romanized = [SimpleNamespace(start=0, end=1, txt="p"), SimpleNamespace(start=1, end=2, txt="a"),
                 SimpleNamespace(start=2, end=3, txt="sh"), SimpleNamespace(start=3, end=4, txt="ya")]
    vocabulary = {"<blank>": 0, "p": 1, "a": 2, "s": 3, "h": 4, "y": 5}
    units = ctc_tokens("пашя", romanized, vocabulary, "rus")
    path = np.array([0, 1, 1, 0, 2, 2, 2, 0, 3, 4, 0, 5, 2, 0])
    annotations = phones_from_ctc_path(path, units, blank=0, duration=0.28)
    lexical = [p for p in annotations if p.kind != "breath"]
    assert [(p.label, p.kind) for p in lexical] == [
        ("п", "consonant"), ("а", "vowel"), ("ш", "consonant"), ("я", "vowel")]
    assert lexical[2].start < 0.17 < 0.197 < lexical[2].end


def test_ctc_handles_the_minimum_number_of_frames_for_a_repeat():
    from studio_worker.vocal_align.phonemes import CTCToken, decode_ctc

    tokens = [CTCToken("с", "consonant", (1,)), CTCToken("с", "consonant", (1,))]

    def unsafe_on_minimal_lattice(*_):
        pytest.fail("The upstream native decoder requires frame slack.")

    spans = decode_ctc(np.zeros((3, 2), dtype=np.float32), tokens, 0, unsafe_on_minimal_lattice, duration=0.06)
    assert [span.label for span in spans if span.kind != "breath"] == ["с", "с"]


def test_zero_tightness_preserves_the_original_timeline(tmp_path):
    from studio_worker.vocal_align import align_pair

    lead, backing = tmp_path / "lead.wav", tmp_path / "backing.wav"
    take(lead, LEAD)
    take(backing, WARPED)
    warp = align_pair(lead, backing, options={"tightness": 0}, ssd_root=tmp_path)
    source, destination = warp.frames(RATE, 3 * RATE + 28_800)
    np.testing.assert_array_equal(source, [0, 172_800])
    np.testing.assert_array_equal(destination, source)


def test_protection_can_be_disabled_for_nonstationary_singing():
    from studio_worker.vocal_align.alignment import Settings, lyrics_map
    from studio_worker.vocal_align.phonemes import Phone

    take = [Phone(0, 0.2, "v", "vowel"), Phone(0.2, 0.4, "AP", "breath"),
            Phone(0.4, 0.6, "p", "consonant"), Phone(0.6, 0.8, "a", "vowel")]
    lead = [Phone(0, 0.22, "v", "vowel"), Phone(0.22, 0.48, "AP", "breath"),
            Phone(0.48, 0.64, "p", "consonant"), Phone(0.64, 0.84, "a", "vowel")]
    warp = lyrics_map(lead, take, RATE, 38_400, Settings(protect_breaths=False, protect_consonants=False))
    assert [a.dst_sec for a in warp] == pytest.approx([0, 0.22, 0.48, 0.64, 0.84])


def test_protected_initial_consonant_cannot_be_cropped_to_meet_target_time():
    from studio_worker.vocal_align.alignment import lyrics_map
    from studio_worker.vocal_align.phonemes import Phone

    lead = [Phone(0, 0.02, "п", "consonant"), Phone(0.02, 0.40, "а", "vowel")]
    take = [Phone(0, 0.10, "п", "consonant"), Phone(0.10, 0.50, "а", "vowel")]
    warp = lyrics_map(lead, take, RATE, 24_000, stationary_vowels=True)
    src, dst = warp.frames(RATE, 24_000)
    np.testing.assert_array_equal(src[:2], [0, 4_800])
    np.testing.assert_array_equal(dst[:2], [0, 4_800])


def test_batch_does_not_leave_the_first_render_if_the_second_fails(tmp_path):
    from studio_worker.vocal_align import run

    work = tmp_path / "work"
    work.mkdir()
    lead = tmp_path / "phrase.wav"
    take(lead, LEAD)
    rejected = tmp_path / "bad backing.wav"
    sf.write(rejected, np.full(RATE, np.nan, dtype=np.float32), RATE, subtype="FLOAT")
    ctx = SimpleNamespace(ssd_root=tmp_path, work_dir=work, emit=lambda _: None, check_cancelled=lambda: None)
    request = SimpleNamespace(input=lead, options={"reference": str(lead), "backings": [str(rejected)], "tightness": 0})
    with pytest.raises(ValueError, match="nonfinite"):
        run(request, ctx)
    assert not list(work.iterdir())


@pytest.mark.parametrize("late_import", [False, True])
def test_warning_at_seven_gb_releases_resident_model_caches(monkeypatch, late_import):
    from studio_worker.release3 import runtime as memory
    from studio_worker.vocal_align.runtime import check_memory, memory_scope

    calls = []
    def load_backends():
        monkeypatch.setitem(sys.modules, "mlx.core", SimpleNamespace(clear_cache=lambda: calls.append("mlx")))
        monkeypatch.setitem(sys.modules, "torch.mps", SimpleNamespace(
            is_available=lambda: True, empty_cache=lambda: calls.append("mps")))

    monkeypatch.delitem(sys.modules, "mlx.core", raising=False)
    monkeypatch.delitem(sys.modules, "torch.mps", raising=False)
    if not late_import:
        load_backends()
    monkeypatch.setattr(memory.gc, "collect", lambda: calls.append("gc"))
    monkeypatch.setattr(memory, "physical_bytes", lambda: 7_000_000_000)
    monkeypatch.setattr(memory, "pressure", lambda: 2)
    with memory_scope():
        if late_import:
            load_backends()
        check_memory()
    assert calls == ["gc", "mlx", "mps"]


def test_v3_resampled_delivery_preserves_stereo_balance_without_overload(tmp_path):
    import soxr
    from studio_worker.vocal_align import run

    source = tmp_path / "near-full-scale.wav"
    samples = np.where(np.sin(np.arange(88_200) * (2 * np.pi * 440 / 44_100)) > 0, 0.98, -0.98)
    sf.write(source, np.column_stack((samples, 0.5 * samples)), 44_100, subtype="FLOAT")
    ctx = SimpleNamespace(ssd_root=tmp_path, work_dir=tmp_path, emit=lambda _: None, check_cancelled=lambda: None)
    request = SimpleNamespace(input=source, options={"reference": str(source), "tightness": 0})
    aligned, _ = run(request, ctx)
    audio, rate = sf.read(aligned.path, dtype="float32")
    assert audio.shape == (96_000, 2)
    assert np.abs(audio).max() < 1
    assert np.abs(soxr.resample(audio, rate, 4 * rate)).max() < 1
    np.testing.assert_allclose(audio[:, 1], 0.5 * audio[:, 0], atol=1e-6)


def test_mismatched_mms_lyrics_cannot_move_an_already_aligned_take(tmp_path):
    from studio_worker.vocal_align.alignment import Settings, ctc_map
    from studio_worker.vocal_align.audio import resample_wav
    from studio_worker.vocal_align.features import extract
    from studio_worker.vocal_align.phonemes import Phone

    path, prepared = tmp_path / "vocal.wav", tmp_path / "16k.wav"
    samples = take(path, LEAD)
    resample_wav(path, prepared, 16_000, lambda: None, mono=True)
    acoustic = extract(prepared, lambda: None)
    lead = [Phone(a, b, "а", "vowel") for a, b in LEAD]
    mistranscribed = [Phone(a + 0.1, b + 0.1, "а", "vowel") for a, b in LEAD]
    warp, warning = ctc_map(lead, mistranscribed, acoustic, acoustic, RATE, len(samples),
                            Settings(), lambda: None, preserve_duration=True)
    src, dst = warp.frames(RATE, len(samples))
    assert warning is not None
    np.testing.assert_array_equal(src, dst)


def test_mms_shift_uses_trailing_room_tone_to_keep_equal_clip_endpoints(tmp_path):
    from studio_worker.vocal_align.alignment import Settings, lyrics_map
    from studio_worker.vocal_align.audio import resample_wav
    from studio_worker.vocal_align.features import extract
    from studio_worker.vocal_align.phonemes import Phone

    delayed = [(a + 0.08, b + 0.08) for a, b in LEAD]
    source, prepared = tmp_path / "take.wav", tmp_path / "acoustic.wav"
    samples = take(source, delayed)
    resample_wav(source, prepared, 16_000, lambda: None, mono=True)
    acoustic = extract(prepared, lambda: None)
    def phones(timing):
        return [Phone(a, b, "а", "vowel") for a, b in timing] + [Phone(timing[-1][1], 3.6, "SP", "breath")]
    warp = lyrics_map(phones(LEAD), phones(delayed), RATE, len(samples), Settings(),
                      stationary_vowels=True, features=acoustic, preserve_duration=True)
    assert_landmarks(warp, LEAD, delayed)
    assert warp[-1].dst_sec == 3.6
