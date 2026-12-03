# White-Box Reference Matcher

`match_wavs` takes dry and reference WAVs and writes a `StudioHubPresetJSON` v1 preset and an optional 48 kHz IEEE float preview of the fitted excerpt. For clips longer than the analysis window, a sustained-energy search selects an active section. Pass `source_start_seconds` and `reference_start_seconds` to select known drop or chorus starts. A mix excerpt must contain 15–30 seconds. Shorter vocal takes work if they contain at least one 400 ms loudness block.

```python
from pathlib import Path
import os

from studio_worker.mix_matcher import match_wavs

ssd = Path(os.environ["STUDIOHUB_SSD_ROOT"])
result = match_wavs(
    ssd / "dry.wav",
    ssd / "reference.wav",
    ssd / "outputs" / "vocal-reference",
    scope="vocal",  # or "mix"
    preview=True,
)
```

Run with `Worker` on `PYTHONPATH` and the SSD virtual environment. The output directory must be new. The Release 3 adapter is `studio_worker.mix_matcher.run`. It uses the Worker context for the model stage, progress, cancellation, and artifact publication. When the SSD provides `bin/studio-preset-render-cli`, `match_wavs` verifies through that renderer. The Release 3 adapter requires it. Standalone analysis without it sets `reference_verified=False` and uses the local DSP preview. The App Group owner publishes the JSON into `vocal_presets/` or `presets/` according to scope.

The vocal fitter uses 160 proposals by default. Its Gaussian prior comes from four original studio starting points covering dry rap, dense lead, melodic lead, and roomy doubles. It scores multi-resolution STFT and loudness together with envelope, echo and stereo features. Both previews preserve the excerpt frame count by default. When a vocal effect extends past the excerpt, the last 2 ms fade to zero. Set `include_tail=True` in Python or `"include_tail": true` in the worker options to export the natural decay. Gain calibration checks the full vocal render and the published preview against a −1 dBTP ceiling. The report retains the full render's peak and the integrated loudness over the source interval.

The mix fitter uses 120 proposals by default. It searches 46 controls across EQ, saturation, LR4 three-band dynamics, makeup gain, M/S width, and a stereo-linked 4× true-peak limiter. The sub-bass shelf has `Q ≤ 0.7071`, bell centers start at 120 Hz, and the summed EQ response stays within ±3 dB with a slope limit of 4 dB per octave over 20–100 Hz. AFx-Rep refines the search alongside the multiresolution STFT and BS.1770-4 integrated LUFS. Output measurements compare the aligned input-duration frames and report true peak including the tail.

The full mix controls are available on `result.fit.mastering_controls`. Preset v1 supports ratios of at least 1 and has no independent limiter fields. Projection clips expansion ratios to 1, sets static output gain from the loudness target and true-peak ceiling, and compares shortlisted renders before selection. `result.fit` reports the optimizer's prediction and loss. The preview uses `result.preset`, the calibrated preset written to disk. `result.rendered_lufs`, `result.rendered_true_peak`, and `result.rendered_subbass_db` measure that render. If the target loudness exceeds what the peak ceiling and v1 gain range permit, the result reports both the requested and measured LUFS.

## Mix dependencies and provenance

- Use PyTorch 2.15 and `dasp-pytorch==0.0.1` in the SSD environment. The fitter takes the `dasp-pytorch` biquad coefficients and runs causal SOS filtering. [dasp-pytorch under Apache 2.0](https://github.com/csteinmetz1/dasp-pytorch/blob/main/LICENSE)
- Place the pinned AFx-Rep checkpoint from the manifest at `$STUDIOHUB_SSD_ROOT/models/mix_matcher/afx-rep.ckpt`. The loader enforces the artifact size and SHA-256, memory-maps the archive and reads the tensors used at inference. [AFx-Rep checkpoint and license](https://huggingface.co/csteinmetz1/afx-rep/tree/1d9a03c88d45a078566cec2b93cdc50259c1afab)
- The encoder in `afx.py` adapts ST-ITO's Cnn14 inference code for serial batch-one Mid/Side evaluation and a FP32 FFT front end. The ST-ITO and original PANNs licenses accompany the adaptation. [ST-ITO source](https://github.com/csteinmetz1/st-ito/blob/ec50e0cc647cc3637d0cbbfc01d059c682c9fb27/st_ito/models/panns.py), [PANNs source](https://github.com/qiuqiangkong/audioset_tagging_cnn)
- The vocal pipeline follows the DiffVox architecture and Gaussian-prior method with original DSP and studio profiles. Its implementation has no learned vocal weights. [DiffVox](https://github.com/SonyResearch/diffvox), [Gaussian-prior paper](https://arxiv.org/abs/2505.11315)

The matcher reclaims caches from 7 GB of live physical footprint. Its watchdog
samples during long fitting kernels and stops the fit at its next cancellation
check on critical macOS pressure or footprint above 8.5 GB for at least
300 ms. The AFx-Rep front end uses FP32 STFT and Mel on CPU, with 10-second
windows and two seconds of overlap. It runs the encoder on MPS by default.
Use a dedicated process for MPS matching because its allocator settings apply
process-wide. `device="cpu"` selects the CPU encoder explicitly.
