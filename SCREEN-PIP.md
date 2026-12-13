# VietSub Live 3.0 (experimental)
- Website mode retains 2.5 implementation.
- Screen mode uses ReplayKit Broadcast Upload Extension, Apple Vision, local shared App Group, Translation and AVKit sample-buffer PiP.
- Screen frames are analyzed locally; only recognized text is written to the shared container; audio buffers are discarded.
- Sign both targets with a profile permitting the same App Group (group.vn.vietsublive.player). Generic ESign certificates may not support this entitlement; changing bundle IDs requires updating provisioning and group IDs. No jailbreak or private APIs.
- PiP alpha compositing and transport controls are system controlled. The rendered frame requests 5% black alpha, but it may appear opaque. requiresLinearPlayback disables seeking, not guaranteed play/pause hiding.
- Translation in PiP/background, capture-protected apps, OCR rotations, and signing must be tested on an actual iPhone. No guarantee of transparent overlay or processing while suspended.
- Use: open controls, select screen mode, download languages, start system broadcast (VietSub Screen), open PiP, switch to film app. Stop broadcast in Control Center when done.

## 3.1
- Replaced App Group with device-local UDP on 127.0.0.1:49271; only OCR text is transmitted, no screen images or audio. This experimental transport is not authenticated and must be tested in the iOS sandbox. It is not a remote service.
- Detect embedded broadcast extension ID at runtime; visible system recording picker, Control Center fallback, connection diagnostics. Both app and extension must still be validly signed. No App Group entitlement requested.
- Background execution, PiP transparency and system control behavior remain unverified on physical devices.
