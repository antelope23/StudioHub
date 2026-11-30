import json
from pathlib import Path
from types import SimpleNamespace

import numpy as np
import pytest
import soundfile as sf


@pytest.mark.parametrize(("codec", "stream_rate", "container", "container_rate", "count", "eligible"), [
    ("mp3", "192000", "mp3", "195000", 1, True),
    ("mp3", "192001", "mp3", "192000", 1, False),
    ("mp3", "N/A", "mp3", "128000", 1, True),
    ("mp3", None, "mov,mp4,m4a", "160000", 2, False),
    ("opus", None, "ogg", "87698", 1, True),
    ("opus", None, "ogg", "87698", 2, False),
    ("aac", "128000", "aac", "128000", 1, True),
    ("flac", "128000", "flac", "128000", 1, False),
    ("pcm_s24le", "2116800", "wav", "2116800", 1, False),
    ("mp4als", "128000", "mov,mp4,m4a", "128000", 1, False),
    ("unknown_codec", "64000", "caf", "64000", 1, False),
])
def test_ffprobe_uses_stream_codec_and_bitrate(monkeypatch, tmp_path, codec, stream_rate,
                                            container, container_rate, count, eligible):
    from studio_worker import restoration

    source = tmp_path / "unknown extension.wav"

    def fake_ffprobe(command, **kwargs):
        assert command[0] == "ffprobe"
        assert command[-1] == str(source)
        assert command[command.index("-select_streams") + 1] == "a:0"
        return SimpleNamespace(stdout=json.dumps({
            "streams": [{"codec_name": codec, "bit_rate": stream_rate, "sample_rate": "48000"}],
            "format": {"format_name": container, "bit_rate": container_rate, "nb_streams": count},
        }))

    monkeypatch.setattr(restoration.subprocess, "run", fake_ffprobe)
    info = restoration.probe_source(source)
    assert info.codec == codec
    assert info.restoration_available is eligible
    assert info.format_name == container
    assert info.sample_rate_hz == 48_000
    if codec in {"pcm_s24le", "mp4als", "flac"}:
        assert info.lossless
    if stream_rate == "192000":
        assert info.bitrate_bps == 192000


@pytest.fixture
def beat(tmp_path, monkeypatch):
    from studio_worker import worker
    from studio_worker.storage import SSD

    source = tmp_path / "source.wav"
    t = np.arange(4096, dtype=np.float32) / 44100
    waveform = np.column_stack((0.6 * np.sin(2500 * t), 0.5 * np.cos(3500 * t)))
    sf.write(source, waveform, 44100, subtype="FLOAT")
    ssd = SSD(tmp_path)
    (tmp_path / "tmp").mkdir()
    calls = []
    factors = {"restored": 2, "delimit": 0.75, "instrument": 0.8, "instrumental": 0.75,
               "vocals": 0.5, "drums": 0.25, "bass": 0.25, "guitar": 0.25, "piano": 0.25}

    def fake_model(catalog, model, input_file, directory, stems, quality, **callbacks):
        audio, rate = sf.read(input_file, dtype="float32")
        calls.append((model, audio))
        result = {}
        for stem in stems or ("kick", "snare", "toms", "hh", "cymbals"):
            result[stem] = directory / f"{stem}.wav"
            sf.write(result[stem], audio * factors.get(stem, 0.1), rate, subtype="FLOAT")
        callbacks["on_chunk"](1, 1, 0)
        return result

    monkeypatch.setattr(worker, "run_model", fake_model)
    return worker, ssd, source, waveform, calls


def test_apollo_and_delimit_precede_separation_on_the_same_mix(beat, monkeypatch):
    from studio_worker.restoration import SourceAudio

    worker, ssd, source, mix, calls = beat
    monkeypatch.setattr(worker, "probe_source", lambda path: SourceAudio("mp3", 192000))
    result = worker.run_job(
        {"input": str(source), "preset": "clean-instrumental", "apollo": "auto",
         "delimit": True, "keep_intermediate_stems": True}, ssd, lambda e: None,
    )

    assert [name for name, _ in calls] == ["apollo-lew-universal", "delimit-becruily", "becruily-deux"]
    np.testing.assert_allclose(calls[1][1], mix * 2, atol=1e-7)
    np.testing.assert_allclose(calls[2][1], mix * 1.5, atol=2e-7)
    restored = Path(result["restored_mix"])
    assert restored.parent == Path(result["output_dir"])
    np.testing.assert_allclose(sf.read(restored)[0], mix * 1.5, atol=2e-7)


@pytest.mark.parametrize(("codec", "bitrate", "apollo"), [
    ("flac", None, "on"), ("mp4als", 128_000, "on"), ("pcm_s24le", 2_116_800, "auto"),
    ("mp3", 128_000, "off"), ("unknown_codec", 64_000, "on"),
])
def test_delimit_runs_without_apollo_for_lossless_and_mp3(beat, monkeypatch, codec, bitrate, apollo):
    from studio_worker.restoration import SourceAudio

    worker, ssd, source, mix, calls = beat
    events = []
    monkeypatch.setattr(worker, "probe_source", lambda path: SourceAudio(codec, bitrate))
    result = worker.run_job(
        {"input": str(source), "preset": "restore-only", "apollo": apollo, "delimit": True}, ssd, events.append,
    )
    lossless = codec in {"flac", "mp4als", "pcm_s24le"}
    assert any(event.get("code") == "lossless_source" for event in events) == lossless
    assert [name for name, _ in calls] == ["delimit-becruily"]
    np.testing.assert_array_equal(calls[0][1], mix)
    assert Path(result["output_dir"]).name == "source [Restore Only]"
    assert {file.name for file in Path(result["output_dir"]).iterdir()} == {"restored.wav"}
    assert result["stems"] == result["drum_stems"] == {}
    assert result["drums_midi"] is None
    np.testing.assert_allclose(sf.read(result["restored_mix"])[0], mix * 0.75, atol=1e-7)


def test_inspection_offers_low_bitrate_mp3_restoration_without_running_a_model(beat, monkeypatch):
    from studio_worker.restoration import SourceAudio

    worker, ssd, source, _, calls = beat
    monkeypatch.setattr(worker, "probe_source", lambda path: SourceAudio("mp3", 128000))
    result = worker.run_job({"action": "inspect", "input": str(source)}, ssd, lambda e: None)
    assert result["source"] == {
        "codec": "mp3", "bitrate_bps": 128000, "lossless": False, "lossy": True, "restoration_available": True,
        "format_name": None, "sample_rate_hz": None,
    }
    assert not calls
    assert not (ssd.root / "outputs").exists()


@pytest.mark.parametrize(("flags", "bitrate", "should_restore"), [
    ({}, 192_000, True),
    ({"apollo": "auto"}, 320_000, False),
    ({"apollo": "auto"}, None, False),
    ({"apollo": "on"}, 320_000, True),
    ({"apollo": "on"}, None, True),
    ({"apollo": "off"}, 128_000, False),
    ({"restore": True}, 128_000, True),
    ({"restore": False}, 128_000, False),
])
def test_apollo_modes_and_legacy_flag(beat, monkeypatch, flags, bitrate, should_restore):
    from studio_worker.restoration import SourceAudio

    worker, ssd, source, mix, calls = beat
    monkeypatch.setattr(worker, "probe_source", lambda path: SourceAudio("mp3", bitrate))
    result = worker.run_job(
        {"input": str(source), "preset": "restore-only", **flags}, ssd, lambda event: None,
    )
    assert [name for name, _ in calls] == (["apollo-lew-universal"] if should_restore else [])
    np.testing.assert_allclose(sf.read(result["restored_mix"])[0], mix * (2 if should_restore else 1), atol=1e-7)


def test_failed_probe_skips_apollo_without_blocking_delimit(beat, monkeypatch):
    worker, ssd, source, _, calls = beat

    def missing(_source):
        raise RuntimeError("ffprobe is required")

    monkeypatch.setattr(worker, "probe_source", missing)
    events = []
    worker.run_job({"input": str(source), "preset": "restore-only", "apollo": "on", "delimit": True},
                   ssd, events.append)
    assert any(event.get("code") == "source_probe_failed" for event in events)
    assert [name for name, _ in calls] == ["delimit-becruily"]


@pytest.mark.parametrize(("preset", "include_instrumental", "phase_fix", "uses_cleanup"), [
    ("clean-instrumental", False, False, True),
    ("clean-instrumental", False, True, True),
    ("clean-acapella", True, False, True),
    ("clean-acapella", False, False, False),
    ("pro-beat-drum-kit-10-stem", False, False, True),
    ("studio-instrumental", False, False, False),
    ("restore-only", False, False, False),
])
def test_invert_clean_runs_at_vocal_subtraction_without_apollo(
    beat, preset, include_instrumental, phase_fix, uses_cleanup,
):
    worker, ssd, source, mix, calls = beat
    events = []
    result = worker.run_job(
        {"input": str(source), "preset": preset, "apollo": "off", "invert_clean": True,
         "include_instrumental": include_instrumental, "phase_fix": phase_fix}, ssd, events.append,
    )
    models = [name for name, _ in calls]
    assert "apollo-lew-universal" not in models
    assert models.count("invert-clean") == int(uses_cleanup)
    if uses_cleanup:
        vocal_input = calls[models.index("invert-clean")][1]
        if preset == "pro-beat-drum-kit-10-stem":
            np.testing.assert_allclose(calls[models.index("bs-roformer-sw-fp16")][1], mix - vocal_input * 0.5, atol=2e-7)
        else:
            np.testing.assert_allclose(sf.read(result["stems"]["instrumental"])[0], mix - vocal_input * 0.5, atol=2e-7)
        if "vocals" in result["stems"]:
            np.testing.assert_allclose(sf.read(result["stems"]["vocals"])[0], vocal_input * 0.5, atol=2e-7)
    progress = [event["progress"] for event in events if event["event"] == "progress"]
    assert progress == sorted(progress)
