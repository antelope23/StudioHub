import json
from pathlib import Path
from types import SimpleNamespace

import numpy as np
import pytest
import soundfile as sf


@pytest.mark.parametrize(("codec", "stream_rate", "container", "container_rate", "eligible"), [
    ("mp3", "192000", "mp3", "195000", True),
    ("mp3", "192001", "mp3", "192000", False),
    ("mp3", "N/A", "mp3", "128000", True),
    ("mp3", None, "mov,mp4,m4a", "160000", False),
    ("aac", "128000", "aac", "128000", False),
    ("pcm_s24le", "2116800", "wav", "2116800", False),
])
def test_ffprobe_uses_stream_codec_and_bitrate(monkeypatch, tmp_path, codec, stream_rate,
                                            container, container_rate, eligible):
    from studio_worker import restoration

    source = tmp_path / "unknown extension.wav"

    def fake_ffprobe(command, **kwargs):
        assert command[0] == "ffprobe"
        assert command[-1] == str(source)
        assert command[command.index("-select_streams") + 1] == "a:0"
        return SimpleNamespace(stdout=json.dumps({
            "streams": [{"codec_name": codec, "bit_rate": stream_rate}],
            "format": {"format_name": container, "bit_rate": container_rate},
        }))

    monkeypatch.setattr(restoration.subprocess, "run", fake_ffprobe)
    info = restoration.probe_source(source)
    assert info.codec == codec
    assert info.restoration_available is eligible
    if codec == "pcm_s24le":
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
    factors = {"restored": 2, "delimit": 0.75, "instrument": 0.8, "vocals": 0.5,
               "drums": 0.25, "bass": 0.25, "guitar": 0.25, "piano": 0.25}

    def fake_model(catalog, model, input_file, directory, stems, quality, **callbacks):
        audio, rate = sf.read(input_file, dtype="float32")
        calls.append((model, audio))
        result = {}
        for stem in stems:
            result[stem] = directory / f"{stem}.wav"
            sf.write(result[stem], audio * factors[stem], rate, subtype="FLOAT")
        return result

    monkeypatch.setattr(worker, "run_model", fake_model)
    return worker, ssd, source, waveform, calls


def test_one_click_restores_before_separation_and_retains_the_instrumental(beat, monkeypatch):
    from studio_worker.restoration import SourceAudio

    worker, ssd, source, mix, calls = beat
    monkeypatch.setattr(worker, "probe_source", lambda path: SourceAudio("mp3", 192000))
    result = worker.run_job({"input": str(source), "restore": True, "delimit": True}, ssd, lambda e: None)

    assert [name for name, _ in calls[:5]] == [
        "apollo-lew-universal", "delimit-becruily", "hyperace-v2-inst", "invert-clean", "bs-roformer-sw-fp16",
    ]
    np.testing.assert_allclose(calls[1][1], mix * 2, atol=1e-7)
    np.testing.assert_allclose(calls[3][1], mix * 0.3, atol=2e-7)
    np.testing.assert_allclose(calls[4][1], mix * 1.35, atol=2e-7)
    restored = Path(result["restored_mix"])
    assert restored.parent == Path(result["output_dir"])
    np.testing.assert_allclose(sf.read(restored)[0], mix * 1.35, atol=2e-7)


def test_lossless_source_warns_and_preserves_the_mix(beat, monkeypatch):
    from studio_worker.restoration import SourceAudio

    worker, ssd, source, mix, calls = beat
    events = []
    monkeypatch.setattr(worker, "probe_source", lambda path: SourceAudio("flac", None))
    result = worker.run_job({"input": str(source), "restore": True}, ssd, events.append)
    assert any(event.get("code") == "lossless_source" for event in events)
    assert calls[0][0] == "bs-roformer-sw-fp16"
    np.testing.assert_array_equal(calls[0][1], mix)
    assert result["restored_mix"] is None


def test_inspection_offers_low_bitrate_mp3_restoration_without_running_a_model(beat, monkeypatch):
    from studio_worker.restoration import SourceAudio

    worker, ssd, source, _, calls = beat
    monkeypatch.setattr(worker, "probe_source", lambda path: SourceAudio("mp3", 128000))
    result = worker.run_job({"action": "inspect", "input": str(source)}, ssd, lambda e: None)
    assert result["source"] == {
        "codec": "mp3", "bitrate_bps": 128000, "lossless": False, "restoration_available": True,
    }
    assert not calls
    assert not (ssd.root / "outputs").exists()


def test_restore_can_skip_delimit_and_invert_clean(beat, monkeypatch):
    from studio_worker.restoration import SourceAudio

    worker, ssd, source, mix, calls = beat
    monkeypatch.setattr(worker, "probe_source", lambda path: SourceAudio("mp3", 160000))
    result = worker.run_job(
        {"input": str(source), "restore": True, "invert_clean": False}, ssd, lambda event: None,
    )
    assert [name for name, _ in calls[:2]] == ["apollo-lew-universal", "bs-roformer-sw-fp16"]
    np.testing.assert_allclose(sf.read(result["restored_mix"])[0], mix * 2, atol=1e-7)


def test_explicit_restore_requires_a_successful_probe(beat, monkeypatch):
    worker, ssd, source, _, calls = beat

    def missing(_source):
        raise RuntimeError("ffprobe is required")

    monkeypatch.setattr(worker, "probe_source", missing)
    with pytest.raises(RuntimeError, match="ffprobe"):
        worker.run_job({"input": str(source), "restore": True}, ssd, lambda event: None)
    assert not calls
