## 2026-11-29, device.vision OCR and barcodes (#1012)

Implemented Phase 5.2 of the Device API (`device.vision`, Refs #575) with
on-device text recognition (`device.vision.recognizeText`) and barcode/QR
detection (`device.vision.barcodes`) backed by Apple's Vision framework on Mac,
iPad, and iPhone.

- **Coordinates and EXIF orientation**: Vision reports normalized bounding
  boxes with a bottom-left origin. `VisionBox.fromVision(_:)` converts them to
  top-left origin (`y = 1 - rect.origin.y - rect.size.height`) and clamps edges
  to `[0, 1]` so boxes line up directly with canvas and CSS coordinates. Images
  are decoded once off the main thread via ImageIO
  (`CGImageSourceCreateImageAtIndex`) alongside `kCGImagePropertyOrientation`,
  catching truncated or corrupt payloads cleanly while preserving EXIF
  orientation without UIKit/AppKit branching.
- **Off-main-thread execution and cancellation**: `SystemVisionProvider` runs
  `VNRecognizeTextRequest` and `VNDetectBarcodesRequest` on a dedicated
  concurrent background queue (`ganymede.device.vision`) behind a lock-guarded
  `VisionJob` that invokes `VNRequest.cancel()` and ensures a cancelled call
  never delivers a late or duplicate reply.
- **Symbologies and options**: All 24 macOS 26 / iOS 26 `VNBarcodeSymbology`
  constants are mapped bidirectionally to canonical camelCase wire names;
  unknown symbologies fail with `failed` rather than being silently dropped.
  Boolean options use `CFBooleanGetTypeID()` checks so numeric values like `1`
  are rejected cleanly.
- **No permission, headless-ready, on-device only**: Because Vision operates
  only on image bytes the cell already holds, it requires neither TCC
  permission nor a ledger prompt and is wired in both `KernelHost.systemBridge`
  (covering in-app kernels and Shortcuts' headless runner) and
  `ShareBridge.make` (used by `ShareModel.bridge` in the Share extension),
  while staying excluded from `deviceRemote`.
- **Real on-device test findings**: Synthetic CoreGraphics/CoreText OCR tests
  confirmed two real Vision quirks: images of 2×2 pixels or smaller fail inside
  Vision (`each dimension has to be more than 2 pixels`), and disabling
  language correction on ambiguous Latin/Cyrillic glyphs can emit look-alike
  code points (e.g., Cyrillic `А` inside `"ALPHA"`). Keeping `languageCorrection`
  enabled by default and asserting numeric markers + top-vs-bottom `y`
  coordinates makes the coordinate-flip regression test deterministic.
