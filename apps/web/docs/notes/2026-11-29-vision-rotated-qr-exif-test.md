## 2026-11-29, Vision rotated-QR EXIF orientation test (#1029)

Follow-up from Round 2 review of #1023 (Refs #1012): added end-to-end EXIF
orientation coverage for `SystemVisionProvider.performBarcodeDetection` in
[`VisionTests.swift`](../../packages/device/swift/Tests/DeviceBridgeTests/VisionTests.swift).

- **Asymmetric rotated-QR generator**: Refactored `renderQRCodePNG` over a new
  `renderQRCodeCGImage(payload:width:height:qrRect:orientation:)` helper that
  places a real CoreImage `CIQRCodeGenerator` QR code asymmetrically in the
  top-left of a non-square `1000×600` upright canvas (`x ≈ 0.06`, `y ≈ 0.10`,
  `width ≈ 0.20`, `height ≈ 0.333`) and pre-rotates the raw pixel buffer for
  EXIF `.down` (180°, `1000×600`) and `.right` (90° CCW buffer, `600×1000`)
  before encoding with `kCGImagePropertyOrientation`.
- **Bounding box and payload assertions**:
  `testSystemVisionBarcodesRespectsEXIFOrientation` verifies `decodeImage`
  extracts `.down` and `.right`, `vision.barcodes` decodes the QR payload and
  `"qr"` symbology cleanly, and the normalized top-left bounding box matches
  both the expected upright top-left coordinates/aspect ratio and an upright
  `.up` reference within `0.02`.
- **Mutation check**: Temporarily replacing `orientation: orientation` with
  `orientation: .up` in `performBarcodeDetection`
  ([`Vision.swift`](../../packages/device/swift/Sources/DeviceBridge/Vision.swift))
  caused `testSystemVisionBarcodesRespectsEXIFOrientation` to fail cleanly on
  both EXIF `.down` (`x ≈ 0.75, y ≈ 0.58`) and EXIF `.right`
  (`x ≈ 0.11, y ≈ 0.75`, swapped `width`/`height`) while the other 20
  `VisionTests` passed; `Vision.swift` was then restored unmodified.
