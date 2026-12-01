# TASKS.md — StudioHub Implementation Roadmap

## Release 1: Camp & Daily Driver (Beat Finder + Telegram Sync + Auto-Key/ShadowPlay + SOTA Stems & Drum-to-MIDI + Apollo MP3 + Bounce Bot + Lyrics Sync)

### Milestone 1.1: Monorepo Skeleton & C++20/vDSP Core
- [x] **T1.1.1** Initialize monorepo layout, single `StudioHub.xcodeproj` (`StudioHub` unsandboxed + `StudioHubMeterAU` sandboxed stub) configured for Free Personal Team signing and `$(TeamIdentifierPrefix)com.studiohub.shared` App Group via `Info.plist`, plus empty Swift 6 packages (`StudioDSPCore`, `StudioAudioCapture`, `StudioLibrary`, `StudioMLBridge`, `StudioCampTools`).
- [x] **T1.1.2** Implement C++20 wait-free SPMC power-of-2 ring buffer (`alignas(64)`, acquire/release atomics, two-segment `memcpy`) in `CStudioDSP` with wraparound and overrun unit tests.
- [x] **T1.1.3** Implement ITU-R BS.1770-4 K-Weighting biquads (exact coefficients for 44.1/48/88.2/96 kHz), 400ms/75%-overlap gated LUFS (-70 LUFS / -10 LU), and 48-tap 4x polyphase FIR True Peak meter in `CStudioDSP`.
- [x] **T1.1.4** Pass EBU Tech 3341 conformance tests (±0.1 LU loudness, -0.4/+0.2 dBTP True Peak) and `vDSP_fft_zrip` spectrum/correlation unit tests (DC in `realp[0]`, Nyquist in `imagp[0]`).

### Milestone 1.2: Bulletproof Core Audio Process Tap, Live Auto-Key & ShadowPlay
- [x] **T1.2.1** Add `NSAudioCaptureUsageDescription` and build `ProcessTapEngine` on dedicated serial `controlQueue`: exclude own PID, flatten nested user Aggregate Devices (Logic + UAD), create private aggregate with `kAudioSubTapDriftCompensationKey: true`.
- [ ] **T1.2.2** Restrict `kAudioDevicePropertyIOProcStreamUsage` to tap-only input stream; verify Bluetooth headphones stay in A2DP mode without mic degradation.
  - Tap-only stream selection is implemented and tested. Live Bluetooth A2DP verification remains open.
- [x] **T1.2.3** Implement HAL listener & reconnect state machine (`DefaultOutputDevice`, `DefaultInputDevice`, `NominalSampleRate`, `DeviceIsAlive`, `coreaudiod` restart recovery) + `mSampleTime/hostTime` real sample-rate verifier (macOS 26.x fix) + 2s Zero-Stream TCC Watchdog.
- [x] **T1.2.4** Connect three lock-free SPMC consumers: (a) 60fps compact Metering HUD (LUFS/TP/Correlation), (b) Real-time vDSP HPCP (`edma`/`bgate`) Live Auto-Key + BPM, (c) ShadowPlay RAM ring buffer (32 MiB @ 44.1/48 kHz, 64 MiB @ 96 kHz) with global hotkey `⌘⇧S` WAV export to SSD.
- [x] **T1.2.5** Implement DAW recording detector (`kAudioDevicePropertyDeviceIsRunningSomewhere`) to auto-pause background MLX jobs during vocal tracking.

### Milestone 1.3: External-SSD MLX Worker, SOTA Stems (Balanced/Ultra), Apollo MP3 & Drum-to-MIDI
- [x] **T1.3.1** Create `Scripts/setup_ssd_env.sh` provisioning relocatable `uv` Python 3.12 venv on external SSD with `mlx-audio-separator[convert]`, `mlx-audio-io>=1.3.23`, `pymss`, `all-in-one-mlx`, `essentia`, `librosa`/`scipy`, `mido`; route all caches strictly to SSD.
- [x] **T1.3.2** Create `Worker/presets/models.json` with verified URLs/SHA-256 for core checkpoints (`BS-RoFormer-SW` fp32 & fp16, `Becruily Deux`, `InstV7n`, `HyperACE v2 voc/inst`, `Viperx 1297`, `SCNet XL IHF`, `MDX23C-DrumSep`, `Apollo Lew Universal`, `Delimit becruily`, `Mel-Roformer invert-clean`, `DeReverb anvuew`, `DeNoise Gabox`, `Karaoke anvuew`) + `models/custom/` auto-discovery for drop-in `BS-RoFormer-DrumSep-5stem.ckpt` + `preconvert_safetensors.sh`.
- [x] **T1.3.3** Implement `Worker/studio_worker/worker.py` with NDJSON progress protocol, `mlx-audio-separator` + `pymss` backends, 16 GB RAM safety (`batch_size=1`, sequential execution, `mx.clear_cache()`), 3-stage time-domain phase-subtraction (`Mix - Vocals`, `VocalFree - Drums`), `avg_wave` ensembling, and Balanced (`fp16`, `overlap=4`, `TTA=off`) vs Ultra (`fp32`, `overlap=8`, optional `TTA=on`) quality modes.
- [x] **T1.3.4** Integrate MP3 Restoration pre-stage in `worker.py`: auto-detect source bitrate/codec via `ffprobe`; for MP3 <= 192 kbps offer one-click `Apollo (Lew Universal)` bandwidth extension + optional `Delimit` (for brickwalled beats) + `invert-clean`, with a lossless-source safety warning.
- [x] **T1.3.5** Implement `Worker/studio_worker/drum_to_midi.py`: post-DrumSep onset + peak-RMS velocity extraction mapped to General MIDI drum notes (Kick 36, Snare 38, Closed HH 42, Toms 45/47, Ride 51, Crash 49) locked to detected BPM, outputting `drums.mid` alongside drum stems.
- [x] **T1.3.6** Implement `StudioMLBridge` in Swift: `DiskArbitration` mount/unmount guard, `Process` + `Pipe` NDJSON parser, graceful `SIGTERM` cancellation, and SwiftUI **Stem Studio** view with 6 presets, Balanced/Ultra toggle, Apollo/MP3 toggles, and Drum-to-MIDI checkbox.

### Milestone 1.4: Beat Finder (GRDB v7 + `all-in-one-mlx` + Telegram Channel Sync)
- [x] **T1.4.1** Design `GRDB.swift` v7 `DatabasePool` schema on SSD (`tracks`, `segments`, `tags`, `tracks_fts` FTS5 virtual table) + migrations + bitrate/clipping metadata fields.
- [x] **T1.4.2** Integrate `all-in-one-mlx` (UUID-isolated temp dirs, `--mlx-weights-dir` on SSD, Balanced `harmonix-fold0` vs Ultra `harmonix-all` 8-fold toggle) + Essentia `SpectralPeaks -> HPCP(36) -> Key(edma/bgate)` with detuning correction into background batch indexer with priority queue (clicked/hovered beats jump to front).
- [x] **T1.4.3** Implement Trap/Drill Half-Time BPM heuristic (65–88 BPM suspect zone, onset density > 3/s, RMS > 0.4, danceability > 0.55 + clickable `½×` toggle) and sub-bass (20–120 Hz) Drop detector aligned to Harmonix `chorus`/`verse` downbeats.
- [x] **T1.4.4** Build **Telegram Channel Beat Sync** & Folder Watcher: poll configured private beats channel via Telegram Bot API (`getUpdates`, token in Keychain) to auto-download new MP3 beats (<= 20 MB) into `$SSD_ROOT/Beats/`, plus FSEvents watcher on `Beats/` and `Telegram Downloads` (for large WAVs and initial Telegram Desktop export).
- [x] **T1.4.5** Build main SwiftUI **Beat Finder** tab: FTS5 search, Key/Camelot & BPM range filters, bitrate warning badges, waveform view with colored section bars (`Intro`/`Verse`/`Drop`/`Chorus`), instant audition starting at **Drop**, one-click "Send to Stem Studio", and drag-and-drop into Logic Pro 13.

### Milestone 1.5: Camp Workflow Tools (Bounce Bot & Lyrics Sync)
- [x] **T1.5.1** Implement **Camp Bounce Bot** in `StudioCampTools`: FSEvents watcher on Logic `Bounces` folder with file-size & mtime stability debounce -> auto-transcode WAV to 320 kbps MP3/M4A (< 50 MB) -> attach BPM/Key/LUFS metadata -> send to camp chat/friend via Telegram Bot API `sendAudio` on global hotkey `⌘⇧B` with optional short note.
- [x] **T1.5.2** Implement **Camp Lyrics Sync** in `StudioCampTools`: SwiftUI lyrics editor linked to active beat/project + local Wi-Fi server (`NWListener` + `NWProtocolWebSocket` + Bonjour `_studiohub._tcp`) displaying QR code; iPhone opens full-screen dark teleprompter in Safari with zero-latency live text edits, highlighted punch-in lines, and auto-save to project folder.

---

## Release 2: AUv3 Logic Pro Suite, Advanced Phase Fix & Session Passport

### Milestone 2.1: AUv3 Extension (`StudioHubMeterAU`) & App Group Bridge
- [x] **T2.1.1** Verify App Group container (`$(TeamIdentifierPrefix)com.studiohub.shared`) read/write between unsandboxed `StudioHub` and sandboxed `StudioHubMeterAU` for `references/`, `ir_profiles/`, and `presets/state.json`.
  - Verified imports with a Personal Team-signed host and reads with the sandboxed AU in an isolated App Group.
- [x] **T2.1.2** Implement `AUAudioUnit` subclass (`aufx`) linking `CStudioDSP`, reporting exact latency and tail time, and exposing `AUParameterTree` (Bypass, A/B Toggle, Loudness Match, IR Profile selector, Mono, Side-Solo).
- [x] **T2.1.3** Implement Zero-Latency Uniform Partitioned FFT Convolution (`vDSP_fft_zrip`) + speaker soft-clipper for Car Cabin, iPhone Speaker, AirPods, Club Sub, and Mono Cube IR profiles with 20ms clickless crossfade.
- [x] **T2.1.4** Implement lock-free double-buffered Reference A/B player reading pre-analyzed reference tracks & Short-Term LUFS offsets from App Group `references/`.
- [ ] **T2.1.5** Pass `auval -strict -v aufx STHM STHB`, Tracktion `pluginval` (strictness >= 5), and live Logic Pro 13 stress testing (44.1 <-> 96 kHz switches, offline bounce PDC verification).
  - The signed AU passed `auval -strict`. `pluginval` 1.0.4 stops during discovery with `No types found`. Live Logic Pro 13 stress testing is pending.

### Milestone 2.2: Phase Fix & Multi-Stem Audition
- [x] **T2.2.1** Add `Phase Fix / Phase Swapper` node in `studio_worker` (STFT magnitude from High-Fullness `HyperACE v2` resynthesized with clean phase from `Deux` / `Viperx 1297` via `mlx-spectro`).
- [x] **T2.2.2** Add optional Post-FX toggles in Stem Studio (`DeReverb anvuew`, `DeNoise/DeBleed Gabox`, `Karaoke Lead/Back`) and synchronized multi-stem solo/mute audition player before export to Logic.

### Milestone 2.3: Session Passport (Recall for Punch-Ins)
- [x] **T2.3.1** Build **Session Passport** module: one-click snapshot saving JSON + visual card into project folder and GRDB — captures UAD Console / Logic plugin chain screenshot (ScreenCaptureKit), mic model, preamp gain, Key, BPM, linked lyrics, and delivery notes for exact recall weeks later.

---

## Release 3 (AI Vocal & Mix Lab — Milestones 3.1–3.7)

[SPEC_V3.md](SPEC_V3.md) defines the shared contracts and acceptance checks. Each worktree reads the current spec from `main` before implementing its milestone.

- [x] **T3.1 — StudioHubVocalStripAU (Chat 1)**. Build the sandboxed AUv3 with NAM A2, RTNeural S4D, Signalsmith Stretch and the vDSP vocal strip. Deliver `studio-stretch-cli` for Chats 3, 4 and 7, plus the `StudioHubPresetJSON` reader and DSP reference renderer for the shared preset workflow. Verify App Group IPC with the signed host and AU.
- [x] **T3.2 — Suno & Dirty Vocal Rescue (Chat 2)**. Build the MVSep Karaoke/DeReverb/DeEffect, Apollo Vocal and UniverSR 48k chain, with MossFormer2 and LavaSR v2 for dry rap. Publish cleaned 48 kHz WAVs through `vocal_rescue`.
- [x] **T3.3 — Studio Voice Lab & Mono-Safe Choir (Chat 3)**. Integrate YingMusic-SVC, SoulX-Singer + UniverSR, RVC-MLX 48k RefineGAN/TITAN + ContentVec/SPIN, Seed-VC few-shot, and SwiftF0/RMVPE + Sweetspot. Add optional offline post-DSP and four mono-safe choir presets, including **Folk / Cossack Choir (Казачий хор)**. Export the individual dry voices as 48 kHz WAVs.
- [x] **T3.4 — Local Auto-Aligner (Chat 4)**. Use SSL-Pyramid DTW, HubertFA ONNX for breaths and English, and `ctc-forced-aligner` MMS-300M for Russian and English. Publish the shared WarpMap and render it with `studio-stretch-cli`.
- [x] **T3.5 — White-Box Mix & Vocal Matcher (Chat 5)**. Fit reference processing with DiffVox, `dasp-pytorch` and ST-ITO. Protect sub-bass and emit `StudioHubPresetJSON` for `StudioHubVocalStripAU` with a render checked against the shared DSP.
- [x] **T3.6 — Creative AI & Metal Turbo (Chat 6)**. Integrate ACE-Step 1.5 Vocal-to-BGM and SAM-Audio MLX. Provision the pinned Metal `audio.cpp` CLI via `Scripts/setup_audio_cpp.sh` and verify the shared `audio_cpp_bridge`.
- [x] **T3.7 — Piano-Roll Neural Pitch Editor (Chat 7)**. Build `Packages/StudioPitchEditor/` with SwiftF0, Signalsmith and HQ Neural Bounce. Use the shared stretch contract for the timing of offline renders.

### Final integration

- [x] **T3.8 — Final integration**. Unified V3 requests, SSD stage locking, recording pause, License Mode, Vocal & Mix Lab, native Pitch Editor and the SSD installer. Published the Russian guides and generated notices.
  - Signed Debug build, seven Swift packages and the SSD Worker suite pass. Both Audio Units pass strict auval. The signed sandboxed Vocal Strip renders both Matcher preset scopes sample for sample against the native preview after latency compensation.
  - Russian MMS-300M and textless alignment rendered through Signalsmith. The Metal dry-rap chain published 48 kHz Float32 WAV after MossFormer2 and UniverSR.
- [ ] **Release 3 live acceptance**. Run buffer and sample-rate stress with offline bounce and PDC in Logic Pro 13. Exercise HQ Neural Bounce after installing measured external-F0 SoulX profiles. The Metal SoulX stage ran on Z Slim. The final Voice Lab cascade and both Creative AI smoke jobs hit the macOS memory-pressure guard. pluginval 2.0.0 reports `No types found` for both registered AUv3 components at strictness 5.

## Release 4 · DAW Remake (Перебивка для Logic Pro 13 и FL Studio)

- [x] **T4.1 · Сборка**. `daw_remake` работает через общий SSD-лок, отдаёт прогресс и ETA по NDJSON, публикует комплект и `RemakeManifest` атомарно. Basic Pitch работает через ONNX Runtime. Гейт DrumSep фильтрует тихие ложные удары до расчёта MIDI velocity.
- [x] **T4.2 · Охват и перенос**. **Hook Loop** использует `Chorus` из Beat Finder в режиме **Авто**. **Full Track** сохраняет трек от первого даунбита. Logic открывает мастер **Tempo Map** с исходными по времени WAV. FL получает мастер **Constant-BPM** и выровненные WAV.
- [x] **T4.3 · Работа с набором**. Чипы MIDI, WAV и ваншотов можно прослушать и перетащить в DAW, в том числе из панели **Плавающая палитра**. Выровненный вокал передаётся в Suno Rescue и Voice & Choir Lab с BPM и Key. Исходный трек доступен как референс Mix & Vocal Matcher. [Руководство DAW Remake](docs/StudioHub-Guide-RU.html#daw-remake)
