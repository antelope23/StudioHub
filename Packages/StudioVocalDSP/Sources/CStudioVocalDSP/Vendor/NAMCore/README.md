# NeuralAmpModelerCore

The `NAM/` sources are from [NeuralAmpModelerCore v0.6.0](https://github.com/sdatkinson/NeuralAmpModelerCore/releases/tag/v0.6.0), commit `0b3d3c97b0859a3a8c92a8628c4dd89a25eb5842`. The upstream MIT license is included in `LICENSE`.

- `Dependencies/eigen` contains the Eigen Dense and FFT header dependencies from the upstream submodule commit `bc3b39870ecb690a623a3f49149a358b95c5781d`. The build sets `EIGEN_MPL2_ONLY` and `EIGEN_DONT_PARALLELIZE`. Eigen’s license files are included in that directory.
- `Dependencies/nlohmann/json.hpp` is the v3.12.0 single-header copy shipped with the pinned core. The MIT license is included alongside it.

StudioHub uses the core’s mono WaveNet inference, including the A2 Full and Lite fast path. StudioHub selects a fixed child from a `SlimmableContainer` when preparing a capture and creates one model state per audio channel. Model loading and the initial warmup happen before rendering. Audio callbacks use the pinned core’s warmed history caches, and the adapter supplies calibration and sample-rate conversion.
