from contextlib import ExitStack

import numpy as np
import soundfile as sf


SAMPLE_RATE = 44_100
BLOCK_FRAMES = 65_536


def float_wav(path):
    return sf.SoundFile(path, "w", samplerate=SAMPLE_RATE, channels=2, subtype="FLOAT")


def prepare_audio(source, destination):
    """Decode once onto the common stereo grid used for waveform subtraction."""
    try:
        wav = sf.SoundFile(source)
    except sf.LibsndfileError:
        wav = None
    if wav is not None:
        with wav:
            if wav.samplerate == SAMPLE_RATE and wav.channels in (1, 2):
                with float_wav(destination) as output:
                    for block in wav.blocks(blocksize=BLOCK_FRAMES, dtype="float32", always_2d=True):
                        output.write(block if wav.channels == 2 else np.repeat(block, 2, axis=1))
                    if not output.tell():
                        raise ValueError(f"Source audio is empty: {source}")
                return

    import av

    with av.open(str(source)) as container, float_wav(destination) as output:
        if not container.streams.audio:
            raise ValueError(f"Source has no audio track: {source}")
        resampler = av.AudioResampler(format="fltp", layout="stereo", rate=SAMPLE_RATE)
        for frame in container.decode(audio=0):
            for resampled in resampler.resample(frame):
                output.write(resampled.to_ndarray().T)
        for resampled in resampler.resample(None):
            output.write(resampled.to_ndarray().T)
        if not output.tell():
            raise ValueError(f"Source audio is empty: {source}")


def combine(inputs, destination):
    """Add weighted, sample-aligned WAVs without peak normalization or clipping."""
    with ExitStack() as stack:
        files = [(stack.enter_context(sf.SoundFile(path)), scale) for path, scale in inputs]
        frames = files[0][0].frames
        for file, _ in files:
            if (file.samplerate, file.channels, file.frames) != (SAMPLE_RATE, 2, frames):
                raise ValueError(f"Audio does not match the mix grid: {file.name}")
        output = stack.enter_context(float_wav(destination))
        for start in range(0, frames, BLOCK_FRAMES):
            count = min(BLOCK_FRAMES, frames - start)
            block = np.zeros((count, 2), dtype=np.float32)
            for file, scale in files:
                block += file.read(count, dtype="float32", always_2d=True) * scale
            output.write(block)
    return destination
