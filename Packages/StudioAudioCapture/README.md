# StudioAudioCapture

Merge [AudioCaptureUsageDescription.plist](AudioCaptureUsageDescription.plist)
into the host application's Info.plist before calling `ProcessTapEngine.start()`.
macOS uses the host application's description when it asks for system audio
recording permission.
