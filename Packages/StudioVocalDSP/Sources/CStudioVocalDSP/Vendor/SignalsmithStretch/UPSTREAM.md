# Signalsmith Stretch and Signalsmith Linear

Signalsmith Stretch is pinned to commit `88061fd4eda56a2353c5d65c74aa3f4ccf76f9da`. Its build configuration pins Signalsmith Linear to tag `0.6.6`, commit `7bb1c8f36794d6980080ce817c91f8da8fe56a66`. [Stretch source](https://github.com/Signalsmith-Audio/signalsmith-stretch/tree/88061fd4eda56a2353c5d65c74aa3f4ccf76f9da) · [Linear source](https://github.com/Signalsmith-Audio/linear/tree/7bb1c8f36794d6980080ce817c91f8da8fe56a66)

Each directory ships the upstream MIT license and the headers required by the Stretch engine with the Accelerate FFT backend.

The local Stretch build reserves `(bands + 1)/2` peaks at configuration. Adjacent peaks require a separating band, so this capacity also covers the maximum peak count in an odd-length spectrum. The temporary process buffer and the STFT state copies are also sized there. The `flush()` calculation subtracts the hop using signed arithmetic so tail lengths shorter than one hop do not underflow.

The silence shortcut waits for two blocks of silence in both input and output frames. At fast playback rates it would otherwise bypass the output before queued synthesis had drained.
