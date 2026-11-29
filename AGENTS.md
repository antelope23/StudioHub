# AGENTS.md — StudioHub (macOS Audio Production Suite)

## 1. Mission & Target Environment
StudioHub is a native macOS SwiftUI + C++20/vDSP + External-SSD MLX audio production suite built for a real hip-hop/trap studio workflow (recording camps, beat digging from Telegram, mixing, mastering in Logic Pro 13 + UAD).

**Target Hardware & OS (Hard Baseline):**
- MacBook Pro 16" **Apple M1 Pro, 16 GB Unified Memory**.
- **macOS Tahoe 26.7.3** (deployment target macOS 15.0+, verified on macOS 26.x).
- **External SSD (200 GB free)** holds ALL Python environments, ML weights, Beat Library, and separated stems. Zero heavy ML artifacts on internal Mac SSD.
- **Free Apple ID (Personal Team)** local Xcode signing (`Automatically manage signing`).

## 2. Architecture Overview
- **Unsandboxed Host App (`Apps/StudioHub`)**: SwiftUI main window + Menu Bar controller. Houses Beat Finder, Live Auto-Key/BPM, Stem Studio (Balanced & Ultra modes), Drum-to-MIDI, ShadowPlay (60s RAM ring), Metering HUD, Camp Bounce Bot + Telegram Channel Beat Sync, Camp Lyrics Sync (Wi-Fi teleprompter), and Session Passport.
- **Sandboxed AUv3 Effect Extension (`Extensions/StudioHubMeterAU`, `aufx`)**: Embedded inside `StudioHub.app/Contents/PlugIns/` for Logic Pro 13. Shares references and IR profiles via macOS App Group.
- **Shared Real-Time Core (`Packages/StudioDSPCore`)**: C++20 + Accelerate/vDSP zero-allocation DSP (ITU-R BS.1770-4 LUFS, 48-tap 4x FIR True Peak, `vDSP_fft_zrip` spectrum, Zero-Latency Partitioned IR Convolution, Wait-Free SPMC Ring Buffer).
- **Portable External-SSD ML Worker (`Worker/studio_worker`)**: Relocatable `uv` Python 3.12 venv running `mlx-audio-separator`, `pymss` (MLX/MPS), `all-in-one-mlx`, Essentia, `Apollo` MP3 restorer, and Drum-to-MIDI over NDJSON `stdout` IPC.

## 3. Tooling & Verification Protocol (Docs + REA MCP)
- Always verify current API signatures and CLI flags against official repositories/docs before coding: `ssmall256/mlx-audio-separator` (NEVER use deprecated `--speed_mode`; pin `mlx-audio-io>=1.3.23`), `ssmall256/all-in-one-mlx`, `pymss-project/pymss`, `groue/GRDB.swift` v7, Swift 6 `Synchronization.Atomic`, Core Audio Process Taps, ITU-R BS.1770-4, and EBU Tech 3341.
- **REA MCP (Reverse Engineer Anything):** Available in Codex for evidence-based local investigation when needed (e.g., debugging undocumented macOS 26.x Core Audio / AUv3 host behavior, inspecting local SQLite schemas or authorized binaries/artifacts). Always cite concrete evidence from REA outputs; never copy proprietary third-party code or bypass software licenses.

## 4. Hard Engineering Invariants (NEVER VIOLATE)

### 4.1 Real-Time Audio Safety (Core Audio IOProc & AUv3 `internalRenderBlock`)
- ZERO heap allocations (`malloc`/`new`/Swift Array growth), ZERO locks/mutexes, ZERO ObjC/Swift ARC retains, ZERO file I/O, ZERO logging on RT audio threads.
- Never inherit `@MainActor` isolation in Core Audio closures (Swift 6 traps at runtime). Mark bridges `nonisolated @Sendable` or keep them in C/C++.
- Never call `AudioDeviceStop` or teardown from inside the IOProc queue. Execute all setup/teardown/rebuild on a dedicated serial `controlQueue` in strict order:
  `AudioDeviceStop` -> `AudioDeviceDestroyIOProcID` -> `AudioHardwareDestroyAggregateDevice` -> `AudioHardwareDestroyProcessTap`.

### 4.2 Core Audio Process Tap Safety (macOS 26.x + Logic/UAD)
- Exclude own PID via `kAudioHardwarePropertyTranslatePIDToProcessObject`.
- Flatten nested user Aggregate Devices (Logic + UAD setups) to hardware sub-devices before creating the private tap aggregate; set `kAudioSubTapDriftCompensationKey: true`.
- Set `kAudioDevicePropertyIOProcStreamUsage` to enable ONLY the tap input stream (prevents Bluetooth A2DP degradation / mic activation).
- Never trust `AudioHardwareCreateProcessTap == noErr` as TCC permission proof; run a 2-second Zero-Stream Watchdog.
- Listen to `kAudioProcessPropertyIsRunning` (NOT `IsRunningOutput`), `DefaultOutputDevice`, `DefaultInputDevice`, `NominalSampleRate`, `DeviceIsAlive`, and `coreaudiod` restarts (drop dead `AudioObjectID`s without calling `Destroy`, then rebuild).
- **macOS 26.x mitigation:** Always cross-verify actual sample rate via `mSampleTime / hostTime` delta after tap rebuild.

### 4.3 M1 Pro 16 GB RAM & External SSD ML Worker Safety
- **16 GB Unified Memory Guardrails:** Run ML inference with `batch_size = 1`, `--cache_clear_policy aggressive`, and strictly sequential stage execution. Call `mx.clear_cache()` / `gc.collect()` between models in ensembles so macOS never thrashes swap.
- Auto-pause background ML jobs when DAW recording input is active (`kAudioDevicePropertyDeviceIsRunningSomewhere`).
- **Zero Internal Disk Pollution:** Route all Python binaries, caches, model weights, and outputs to external SSD (`STUDIOHUB_SSD_ROOT`) via `UV_PYTHON_INSTALL_DIR`, `UV_CACHE_DIR`, `HF_HOME`, `--model_file_dir`, `MLX_AUDIO_SEPARATOR_DEMUCS_CACHE_DIR`, and `--mlx-weights-dir`.
- Guard all SSD jobs with `DiskArbitration` (unmount approval + disappear callbacks -> graceful `SIGTERM`).
- Isolate every `all-in-one-mlx` invocation in a UUID temp directory to prevent basename collisions.
- Worker writes ONLY NDJSON events to `stdout`; redirect all library logs to `stderr`.
- **Drop-in Mirror Support:** `models.json` must auto-discover drop-in checkpoints in `$STUDIOHUB_SSD_ROOT/models/custom/` (e.g. `BS-RoFormer-DrumSep-5stem.ckpt` automatically taking priority over `MDX23C-DrumSep` when present).

### 4.4 Signing, App Group (Free Personal Team) & Licensing
- Use macOS-style App Group ID `$(TeamIdentifierPrefix)com.studiohub.shared` in both `StudioHub.entitlements` and `StudioHubMeterAU.entitlements`, exposed via `Info.plist` key `StudioHubAppGroupID` (works locally on Free Personal Team without paid Developer Portal).
- Never use ad-hoc (`-`) signing for AUv3. AUv3 must be sandboxed, show zero modal dialogs on init, survive `processBlock` on main thread during `auval`, and report exact latency/tail time.
- Store Telegram Bot token ONLY in macOS Keychain (never in repo, plist, or logs).
- Keep AGPL/GPL libraries (`Essentia`, `libkeyfinder`) strictly inside the external Python worker; never link them into Swift/C++ binaries.

## 5. Build, Test & Verification Commands
- DSP unit & EBU Tech 3341 tests: `swift test --package-path Packages/StudioDSPCore`
- Library (GRDB) unit tests: `swift test --package-path Packages/StudioLibrary`
- Xcode build (App + AUv3): `xcodebuild -project StudioHub.xcodeproj -scheme StudioHub -configuration Debug build`
- AUv3 validation: `Scripts/validate_auv3.sh` (`auval -strict -v aufx STHM STHB` + `pluginval --strictness-level 5`)
- Python worker tests: `"$STUDIOHUB_SSD_ROOT/.venv/bin/pytest" Worker/tests -v`
