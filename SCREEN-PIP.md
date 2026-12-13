# VietSub Live 3.0 (experimental)
- Website mode retains 2.5 implementation.
- Screen mode uses ReplayKit Broadcast Upload Extension, Apple Vision, local shared App Group, Translation and AVKit sample-buffer PiP.
- Screen frames are analyzed locally; only recognized text is written to the shared container; audio buffers are discarded.
- Sign both targets with a profile permitting the same App Group (group.vn.vietsublive.player). Generic ESign certificates may not support this entitlement; changing bundle IDs requires updating provisioning and group IDs. No jailbreak or private APIs.
- PiP alpha compositing and transport controls are system controlled. The rendered frame requests 5% black alpha, but it may appear opaque. requiresLinearPlayback disables seeking, not guaranteed play/pause hiding.
- Translation in PiP/background, capture-protected apps, OCR rotations, and signing must be tested on an actual iPhone. No guarantee of transparent overlay or processing while suspended.
- Use: open controls, select screen mode, download languages, start system broadcast (VietSub Screen), open PiP, switch to film app. Stop broadcast in Control Center when done.
