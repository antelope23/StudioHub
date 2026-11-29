import sys
from types import SimpleNamespace

import numpy as np
import pytest
import soundfile as sf


@pytest.mark.parametrize(("overlap", "expected_calls"), [(4, 5), (8, 9)])
def test_windowed_inference_is_batch_one_and_uses_overlap_count(tmp_path, overlap, expected_calls):
    from studio_worker.inference import Quality, separate_windows

    source = tmp_path / "source.wav"
    output = tmp_path / "stems"
    output.mkdir()
    data = np.linspace(-1.25, 1.25, 64, dtype=np.float32).reshape(64, 1)
    data = np.column_stack((data, -0.5 * data))
    sf.write(source, data, 44100, subtype="FLOAT")
    calls = []
    clears = []

    def infer(chunk):
        assert chunk.shape == (32, 2)
        calls.append(chunk.copy())
        return {"vocals": chunk}

    quality = Quality.from_request("balanced" if overlap == 4 else "ultra")
    separate_windows(source, output, ("vocals",), 32, quality, infer, lambda: clears.append(True))
    assert len(calls) == len(clears) == expected_calls
    restored, sr = sf.read(output / "vocals.wav", dtype="float32")
    assert sr == 44100
    np.testing.assert_allclose(restored, data, atol=2e-7)


def test_tta_undoes_two_augmentations_before_averaging(tmp_path):
    from studio_worker.inference import Quality, separate_windows

    source = tmp_path / "source.wav"
    data = np.column_stack((np.linspace(0, 0.1, 32), np.linspace(0.3, 0.8, 32)))
    sf.write(source, data, 44100, subtype="FLOAT")
    calls = []

    def infer(chunk):
        calls.append(chunk.copy())
        return {"drums": chunk * 0.5}

    separate_windows(source, tmp_path, ("drums",), 32, Quality.from_request("ultra", True),
                     infer, lambda: None)
    assert len(calls) == 3
    np.testing.assert_allclose(calls[1], data[:, ::-1])
    np.testing.assert_allclose(calls[2], -data)
    np.testing.assert_allclose(sf.read(tmp_path / "drums.wav")[0], data * 0.5, atol=1e-7)


def test_pymss_receives_a_single_window_with_the_requested_precision(monkeypatch):
    from studio_worker.inference import Quality, _pymss_predictor

    requested = []

    class FakeSeparator:
        model = SimpleNamespace(mps_model_backend="mlx_full")

        def __init__(self, **kwargs):
            requested.append(kwargs)

        def separate(self, waveform, *, pbar, stems):
            assert waveform.shape == (2, 128)
            assert stems == ["Vocals"]
            return {"Vocals": waveform.T}

    monkeypatch.setitem(sys.modules, "pymss", SimpleNamespace(MSSeparator=FakeSeparator))
    predict = _pymss_predictor(
        {"architecture": "bs_roformer", "weights": "verified.ckpt", "config": "verified.yaml"},
        {"training": {"instruments": ["Vocals"]}}, ("vocals",), Quality.from_request(), 128,
    )
    chunk = np.zeros((128, 2), dtype=np.float32)
    assert np.array_equal(predict(chunk)["vocals"], chunk)
    assert requested[0]["device"] == "mlx"
    assert requested[0]["inference_params"] == {
        "batch_size": 1, "chunk_size": 128, "overlap_size": 0,
        "mps_model_compute_dtype": "float16", "use_amp": False, "normalize": False,
    }
