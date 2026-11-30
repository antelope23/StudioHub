import numpy as np
import pytest
import soundfile as sf


def test_uses_fullness_magnitude_and_reference_phase_across_block_boundaries(tmp_path):
    from studio_worker.audio import BLOCK_FRAMES
    from studio_worker.phase_swapper import swap_phase

    rng = np.random.default_rng(42)
    shape = (2 * BLOCK_FRAMES + 137, 2)
    fullness = rng.normal(0, 0.15, shape).astype(np.float32)
    reference = rng.normal(0, 0.05, shape).astype(np.float32)
    expected = reference_resynthesis(fullness, reference)
    sf.write(tmp_path / "fullness.wav", fullness, 44100, subtype="FLOAT")
    sf.write(tmp_path / "reference.wav", reference, 44100, subtype="FLOAT")

    output = swap_phase(tmp_path / "fullness.wav", tmp_path / "reference.wav", tmp_path / "result.wav")

    actual, sample_rate = sf.read(output, dtype="float32")
    assert sample_rate == 44100
    assert sf.info(output).subtype == "FLOAT"
    np.testing.assert_allclose(actual, expected, atol=2e-5, rtol=2e-5)


def test_short_stereo_track_keeps_original_phase_where_reference_is_silent(tmp_path):
    from studio_worker.phase_swapper import swap_phase

    fullness = np.random.default_rng(1).normal(0, 0.2, (137, 2)).astype(np.float32)
    reference = fullness * [-0.15, 0]
    sf.write(tmp_path / "fullness.wav", fullness, 44100, subtype="FLOAT")
    sf.write(tmp_path / "reference.wav", reference, 44100, subtype="FLOAT")

    output = swap_phase(tmp_path / "fullness.wav", tmp_path / "reference.wav", tmp_path / "result.wav")

    np.testing.assert_allclose(sf.read(output)[0], fullness * [-1, 1], atol=2e-6)


def test_a_loud_reference_channel_does_not_change_the_other_stereo_channel(tmp_path):
    from studio_worker.phase_swapper import swap_phase

    fullness = np.random.default_rng(1).normal(0, 0.2, (137, 2)).astype(np.float32)
    sf.write(tmp_path / "fullness.wav", fullness, 44100, subtype="FLOAT")
    sf.write(tmp_path / "loud.wav", fullness * [4.0, -1e-6], 44100, subtype="FLOAT")
    sf.write(tmp_path / "quiet.wav", fullness * [0, -1e-6], 44100, subtype="FLOAT")

    loud = swap_phase(tmp_path / "fullness.wav", tmp_path / "loud.wav", tmp_path / "result-loud.wav")
    quiet = swap_phase(tmp_path / "fullness.wav", tmp_path / "quiet.wav", tmp_path / "result-quiet.wav")

    np.testing.assert_allclose(sf.read(loud)[0][:, 1], sf.read(quiet)[0][:, 1], atol=2e-6)


@pytest.mark.parametrize(("shape", "rate"), [((15, 2), 44100), ((16, 1), 44100), ((16, 2), 48000)])
def test_rejects_misaligned_audio_before_creating_a_result(tmp_path, shape, rate):
    from studio_worker.phase_swapper import swap_phase

    sf.write(tmp_path / "fullness.wav", np.zeros((16, 2)), 44100, subtype="FLOAT")
    sf.write(tmp_path / "reference.wav", np.zeros(shape), rate, subtype="FLOAT")
    output = tmp_path / "result.wav"

    with pytest.raises(ValueError, match="grid"):
        swap_phase(tmp_path / "fullness.wav", tmp_path / "reference.wav", output)

    assert not output.exists()


def reference_resynthesis(fullness, reference):
    """Whole-track NumPy overlap-add for comparison with the streaming MLX path."""
    fft, hop = 2048, 512
    padding = ((fft // 2, fft // 2), (0, 0))
    amplitude = np.pad(fullness, padding)
    phase = np.pad(reference, padding)
    audio = np.zeros_like(amplitude, dtype=np.float64)
    weights = np.zeros_like(amplitude, dtype=np.float64)
    window = np.hanning(fft + 1)[:-1, None]
    for start in range(0, len(fullness) + 1, hop):
        index = slice(start, start + fft)
        magnitude = np.abs(np.fft.rfft(amplitude[index] * window, axis=0))
        angle = np.angle(np.fft.rfft(phase[index] * window, axis=0))
        audio[index] += np.fft.irfft(magnitude * np.exp(1j * angle), axis=0) * window
        weights[index] += window**2
    unpadded = slice(fft // 2, fft // 2 + len(fullness))
    return audio[unpadded] / weights[unpadded]
