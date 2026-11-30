import CoreGraphics
import CoreImage
import CoreText
@testable import DeviceBridge
import ImageIO
import UniformTypeIdentifiers
import Vision
import XCTest

/// Records calls and lets tests reply or cancel on demand.
@MainActor
private final class FakeVisionProvider: VisionProvider {
    var textCalls: [(image: Data, options: VisionTextOptions, done: @MainActor (Result<VisionTextResult, DeviceCallError>) -> Void)] = []
    var barcodeCalls: [(image: Data, options: VisionBarcodeOptions, done: @MainActor (Result<[VisionBarcode], DeviceCallError>) -> Void)] = []
    var cancelled = 0

    func recognizeText(
        _ image: Data,
        options: VisionTextOptions,
        done: @escaping @MainActor (Result<VisionTextResult, DeviceCallError>) -> Void
    ) -> () -> Void {
        textCalls.append((image, options, done))
        return { [weak self] in self?.cancelled += 1 }
    }

    func barcodes(
        _ image: Data,
        options: VisionBarcodeOptions,
        done: @escaping @MainActor (Result<[VisionBarcode], DeviceCallError>) -> Void
    ) -> () -> Void {
        barcodeCalls.append((image, options, done))
        return { [weak self] in self?.cancelled += 1 }
    }
}

@MainActor
final class VisionTests: XCTestCase {
    private var nextID = 0

    /// Minimal valid 1×1 PNG for validation and fake-provider tests.
    private let tinyPNG = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")!

    private func bridge(_ provider: VisionProvider? = nil) -> DeviceBridge {
        let bridge = DeviceBridge(clipboard: nil, ledger: PermissionLedger(store: MemoryLedgerStore()), appVersion: "")
        bridge.addVision(provider)
        return bridge
    }

    private func callAsync(
        _ bridge: DeviceBridge,
        _ method: String,
        _ params: [String: Any],
        owner: Int = 1
    ) async -> [String: Any] {
        nextID += 1
        let id = nextID
        return await withCheckedContinuation { continuation in
            bridge.respond(to: ["id": id, "owner": owner, "method": method, "params": params]) { reply in
                continuation.resume(returning: reply)
            }
        }
    }

    private func errorCode(_ reply: [String: Any]?) -> String? {
        (reply?["error"] as? [String: Any])?["code"] as? String
    }

    private func imageParams(_ data: Data, extra: [String: Any] = [:]) -> [String: Any] {
        var params = extra
        params["image"] = try! DeviceBridge.binary(data)
        return params
    }

    // MARK: Synthetic image generators (CoreGraphics / CoreText / CoreImage)

    private func encodePNG(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw XCTSkip("PNG destination unavailable")
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw XCTSkip("PNG finalization failed")
        }
        return data as Data
    }

    private func encodeJPEG(_ image: CGImage, orientation: CGImagePropertyOrientation) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw XCTSkip("JPEG destination unavailable")
        }
        let properties: [CFString: Any] = [
            kCGImagePropertyOrientation: orientation.rawValue,
        ]
        CGImageDestinationAddImage(dest, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw XCTSkip("JPEG finalization failed")
        }
        return data as Data
    }

    /// Renders crisp black text on white into a `CGImage`, optionally rotated 180°
    /// in the pixel buffer (for EXIF `.down` orientation tests).
    private func renderTextCGImage(
        width: Int,
        height: Int,
        lines: [(text: String, cgY: CGFloat, fontSize: CGFloat)],
        rotate180: Bool = false
    ) throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw XCTSkip("CGContext unavailable")
        }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        if rotate180 {
            ctx.translateBy(x: CGFloat(width), y: CGFloat(height))
            ctx.rotate(by: .pi)
        }

        let black = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
        for line in lines {
            let font = CTFontCreateWithName("Helvetica-Bold" as CFString, line.fontSize, nil)
            let attrs: [CFString: Any] = [
                kCTFontAttributeName: font,
                kCTForegroundColorAttributeName: black,
            ]
            let attrString = CFAttributedStringCreate(nil, line.text as CFString, attrs as CFDictionary)!
            let ctLine = CTLineCreateWithAttributedString(attrString)
            ctx.textPosition = CGPoint(x: 60, y: line.cgY)
            CTLineDraw(ctLine, ctx)
        }
        guard let cgImage = ctx.makeImage() else {
            throw XCTSkip("CGContext makeImage failed")
        }
        return cgImage
    }

    /// Renders crisp black text on white at specified `(text, cgBaselineY)` positions
    /// in CoreGraphics coordinates (origin at bottom-left: larger `cgBaselineY` is higher on screen).
    private func renderTextPNG(width: Int, height: Int, lines: [(text: String, cgY: CGFloat, fontSize: CGFloat)]) throws -> Data {
        try encodePNG(try renderTextCGImage(width: width, height: height, lines: lines))
    }

    /// Generates a real QR code `CGImage` via CoreImage `CIQRCodeGenerator` with a white
    /// quiet zone. `qrRect` is in CoreGraphics coordinates of the upright `(width × height)`
    /// canvas (origin at bottom-left). When `orientation` is `.down` or `.right`, the raw
    /// pixel buffer is pre-rotated so that displaying it with that EXIF orientation restores
    /// the upright `(width × height)` image.
    private func renderQRCodeCGImage(
        payload: String,
        width: Int,
        height: Int,
        qrRect: CGRect,
        orientation: CGImagePropertyOrientation = .up
    ) throws -> CGImage {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else {
            throw XCTSkip("CIQRCodeGenerator unavailable")
        }
        filter.setValue(Data(payload.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else {
            throw XCTSkip("CIQRCodeGenerator produced no image")
        }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let ciContext = CIContext()
        guard let qrCG = ciContext.createCGImage(scaled, from: scaled.extent) else {
            throw XCTSkip("CIContext createCGImage failed")
        }

        let bufferWidth: Int
        let bufferHeight: Int
        switch orientation {
        case .up, .down:
            bufferWidth = width
            bufferHeight = height
        case .right:
            bufferWidth = height
            bufferHeight = width
        default:
            throw XCTSkip("Unsupported test EXIF orientation: \(orientation.rawValue)")
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: bufferWidth,
            height: bufferHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw XCTSkip("CGContext unavailable")
        }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: bufferWidth, height: bufferHeight))

        switch orientation {
        case .up:
            break
        case .down:
            // Raw pixels are rotated 180°; EXIF `.down` rotates them back upright.
            ctx.translateBy(x: CGFloat(width), y: CGFloat(height))
            ctx.rotate(by: .pi)
        case .right:
            // Raw pixels are rotated 90° CCW into (height × width); EXIF `.right`
            // rotates them 90° CW back into the upright (width × height) image.
            ctx.translateBy(x: CGFloat(height), y: 0)
            ctx.rotate(by: .pi / 2)
        default:
            break
        }

        ctx.interpolationQuality = .none
        ctx.draw(qrCG, in: qrRect)
        guard let finalImage = ctx.makeImage() else {
            throw XCTSkip("CGContext makeImage failed")
        }
        return finalImage
    }

    /// Generates a real QR code PNG via CoreImage `CIQRCodeGenerator` with a white quiet zone.
    private func renderQRCodePNG(payload: String, canvasSize: Int = 400, qrRect: CGRect? = nil) throws -> Data {
        let target = qrRect ?? CGRect(x: 60, y: 60, width: canvasSize - 120, height: canvasSize - 120)
        return try encodePNG(try renderQRCodeCGImage(payload: payload, width: canvasSize, height: canvasSize, qrRect: target))
    }

    // MARK: Capabilities, headless, and remote isolation

    func testCapabilitiesAndRemoteAndHeadlessRules() {
        let bare = DeviceBridge(clipboard: nil, ledger: PermissionLedger(store: MemoryLedgerStore()), appVersion: "")
        XCTAssertFalse(bare.capabilities.contains("vision.recognizeText"))
        XCTAssertFalse(bare.capabilities.contains("vision.barcodes"))

        let withVision = bridge(FakeVisionProvider())
        XCTAssertTrue(withVision.capabilities.contains("vision.recognizeText"))
        XCTAssertTrue(withVision.capabilities.contains("vision.barcodes"))
        // No permission trio: local compute on bytes the cell already holds.
        XCTAssertFalse(withVision.capabilities.contains("vision.authorizationStatus"))
        XCTAssertFalse(withVision.capabilities.contains("vision.requestAuthorization"))

        // Headless runs allow Vision without a notebook or ledger grant.
        let headless = withVision.engineDevice(headless: true)
        XCTAssertTrue(headless.allows("vision.recognizeText"))
        XCTAssertTrue(headless.allows("vision.barcodes"))

        // Remote kernels must NEVER see or invoke Vision.
        var remoteHello: [String: Any]?
        withVision.respondRemote(to: ["owner": 1, "method": "hello", "params": [:]]) { remoteHello = $0 }
        let remoteCaps = (remoteHello?["result"] as? [String: Any])?["capabilities"] as? [String] ?? []
        XCTAssertFalse(remoteCaps.contains("vision.recognizeText"))
        XCTAssertFalse(remoteCaps.contains("vision.barcodes"))

        var remoteTextReply: [String: Any]?
        withVision.respondRemote(to: ["id": 1, "owner": 1, "method": "vision.recognizeText", "params": imageParams(tinyPNG)]) {
            remoteTextReply = $0
        }
        XCTAssertEqual(errorCode(remoteTextReply), "unavailable")

        var remoteBarcodeReply: [String: Any]?
        withVision.respondRemote(to: ["id": 2, "owner": 1, "method": "vision.barcodes", "params": imageParams(tinyPNG)]) {
            remoteBarcodeReply = $0
        }
        XCTAssertEqual(errorCode(remoteBarcodeReply), "unavailable")
    }

    // MARK: Bounding box coordinate flip math

    func testVisionBoxConvertsBottomLeftToTopLeftAndClamps() {
        // Vision bottom-left box near the top: origin.y = 0.7, height = 0.2 -> top-left y = 0.1.
        let topBox = VisionBox.fromVision(CGRect(x: 0.1, y: 0.7, width: 0.5, height: 0.2))
        XCTAssertEqual(topBox.x, 0.1, accuracy: 1e-6)
        XCTAssertEqual(topBox.y, 0.1, accuracy: 1e-6)
        XCTAssertEqual(topBox.width, 0.5, accuracy: 1e-6)
        XCTAssertEqual(topBox.height, 0.2, accuracy: 1e-6)

        // Vision bottom-left box near the bottom: origin.y = 0.05, height = 0.15 -> top-left y = 0.8.
        let bottomBox = VisionBox.fromVision(CGRect(x: 0.2, y: 0.05, width: 0.4, height: 0.15))
        XCTAssertEqual(bottomBox.x, 0.2, accuracy: 1e-6)
        XCTAssertEqual(bottomBox.y, 0.8, accuracy: 1e-6)
        XCTAssertEqual(bottomBox.width, 0.4, accuracy: 1e-6)
        XCTAssertEqual(bottomBox.height, 0.15, accuracy: 1e-6)
        XCTAssertLessThan(topBox.y, bottomBox.y)

        // Slightly out-of-bounds rects clamp cleanly into [0, 1].
        let clamped = VisionBox.fromVision(CGRect(x: -0.05, y: -0.02, width: 1.1, height: 1.05))
        XCTAssertEqual(clamped.x, 0.0, accuracy: 1e-6)
        XCTAssertEqual(clamped.y, 0.0, accuracy: 1e-6)
        XCTAssertEqual(clamped.width, 1.0, accuracy: 1e-6)
        XCTAssertEqual(clamped.height, 1.0, accuracy: 1e-6)
    }

    // MARK: Real end-to-end on-device SystemVisionProvider tests

    func testSystemVisionRecognizesSyntheticTextAndTopLeftCoordinates() async throws {
        let png = try renderTextPNG(
            width: 900,
            height: 260,
            lines: [(text: "HELLO 12345", cgY: 95, fontSize: 84)]
        )
        let reply = await callAsync(bridge(), "vision.recognizeText", imageParams(png, extra: ["languages": ["en-US"]]))
        XCTAssertNil(reply["error"], "unexpected error: \(String(describing: reply["error"]))")
        let result = try XCTUnwrap(reply["result"] as? [String: Any])
        let text = try XCTUnwrap(result["text"] as? String)
        let blocks = try XCTUnwrap(result["blocks"] as? [[String: Any]])
        XCTAssertTrue(text.uppercased().contains("HELLO"), "recognized text was: \(text)")
        XCTAssertTrue(text.contains("12345"), "recognized text was: \(text)")
        XCTAssertFalse(blocks.isEmpty)

        let first = try XCTUnwrap(blocks.first)
        let confidence = try XCTUnwrap(first["confidence"] as? Double)
        XCTAssertGreaterThan(confidence, 0)
        XCTAssertLessThanOrEqual(confidence, 1)
        let box = try XCTUnwrap(first["box"] as? [String: Any])
        let x = try XCTUnwrap(box["x"] as? Double)
        let y = try XCTUnwrap(box["y"] as? Double)
        let width = try XCTUnwrap(box["width"] as? Double)
        let height = try XCTUnwrap(box["height"] as? Double)
        XCTAssertGreaterThanOrEqual(x, 0)
        XCTAssertGreaterThanOrEqual(y, 0)
        XCTAssertGreaterThan(width, 0)
        XCTAssertGreaterThan(height, 0)
        XCTAssertLessThanOrEqual(x + width, 1.0 + 1e-6)
        XCTAssertLessThanOrEqual(y + height, 1.0 + 1e-6)
    }

    func testSystemVisionCoordinateFlipTopTextHasSmallerYThanBottomText() async throws {
        // CoreGraphics origin is bottom-left: cgY = 460 is near the TOP, cgY = 70 is near the BOTTOM.
        let png = try renderTextPNG(
            width: 900,
            height: 600,
            lines: [
                (text: "TOP 111", cgY: 460, fontSize: 72),
                (text: "BOTTOM 222", cgY: 70, fontSize: 72),
            ]
        )
        let reply = await callAsync(bridge(), "vision.recognizeText", imageParams(png, extra: [
            "languages": ["en-US"],
            "accurate": true,
            "languageCorrection": true,
        ]))
        XCTAssertNil(reply["error"], "unexpected error: \(String(describing: reply["error"]))")
        let result = try XCTUnwrap(reply["result"] as? [String: Any])
        let blocks = try XCTUnwrap(result["blocks"] as? [[String: Any]])

        let topBlock = blocks.first { (($0["text"] as? String) ?? "").contains("111") }
        let bottomBlock = blocks.first { (($0["text"] as? String) ?? "").contains("222") }
        let topBox = try XCTUnwrap(topBlock?["box"] as? [String: Any], "blocks were: \(blocks)")
        let bottomBox = try XCTUnwrap(bottomBlock?["box"] as? [String: Any], "blocks were: \(blocks)")
        let topY = try XCTUnwrap(topBox["y"] as? Double)
        let bottomY = try XCTUnwrap(bottomBox["y"] as? Double)

        // With top-left origin, TOP 111 (top half) has y < 0.4 and BOTTOM 222 (bottom half) has y > 0.6.
        // If Vision's bottom-left origin were NOT flipped, topY would be > bottomY and this fails!
        XCTAssertLessThan(topY, 0.4, "top text y should be in top half: \(topY)")
        XCTAssertGreaterThan(bottomY, 0.6, "bottom text y should be in bottom half: \(bottomY)")
        XCTAssertLessThan(topY, bottomY)
    }

    func testSystemVisionRecognizeTextFastModeAndAutoLanguage() async throws {
        let png = try renderTextPNG(
            width: 900,
            height: 260,
            lines: [(text: "GANYMEDE 2026", cgY: 95, fontSize: 80)]
        )
        let reply = await callAsync(bridge(), "vision.recognizeText", imageParams(png, extra: [
            "accurate": false,
            "languageCorrection": false,
        ]))
        XCTAssertNil(reply["error"], "unexpected error: \(String(describing: reply["error"]))")
        let result = try XCTUnwrap(reply["result"] as? [String: Any])
        let text = try XCTUnwrap(result["text"] as? String)
        XCTAssertTrue(text.contains("2026") || text.uppercased().contains("GANYMEDE"), "fast OCR got: \(text)")
    }

    func testSystemVisionDetectsSyntheticQRCodeAndFiltersSymbologies() async throws {
        // Place QR code in the upper half (CG y = 260..460 on 500×500 -> top-left y ≈ 0.08..0.48).
        let png = try renderQRCodePNG(
            payload: "https://ganymede-server.com",
            canvasSize: 500,
            qrRect: CGRect(x: 40, y: 260, width: 200, height: 200)
        )
        let b = bridge()

        let reply = await callAsync(b, "vision.barcodes", imageParams(png))
        XCTAssertNil(reply["error"], "unexpected error: \(String(describing: reply["error"]))")
        let codes = try XCTUnwrap(reply["result"] as? [[String: Any]])
        XCTAssertEqual(codes.count, 1)
        let first = try XCTUnwrap(codes.first)
        XCTAssertEqual(first["payload"] as? String, "https://ganymede-server.com")
        XCTAssertEqual(first["symbology"] as? String, "qr")
        let confidence = try XCTUnwrap(first["confidence"] as? Double)
        XCTAssertGreaterThan(confidence, 0)
        let box = try XCTUnwrap(first["box"] as? [String: Any])
        let y = try XCTUnwrap(box["y"] as? Double)
        XCTAssertLessThan(y, 0.3, "QR drawn in top half should have top-left y < 0.3, got \(y)")

        // Filtering to ["qr"] detects it.
        let qrOnly = await callAsync(b, "vision.barcodes", imageParams(png, extra: ["symbologies": ["qr"]]))
        let qrCodes = try XCTUnwrap(qrOnly["result"] as? [[String: Any]])
        XCTAssertEqual(qrCodes.count, 1)
        XCTAssertEqual(qrCodes.first?["payload"] as? String, "https://ganymede-server.com")

        // Filtering to ["ean13"] does not match the QR code.
        let eanOnly = await callAsync(b, "vision.barcodes", imageParams(png, extra: ["symbologies": ["ean13"]]))
        let eanCodes = try XCTUnwrap(eanOnly["result"] as? [[String: Any]])
        XCTAssertEqual(eanCodes.count, 0)

        // Filtering to [] returns [] cleanly.
        let emptyFilter = await callAsync(b, "vision.barcodes", imageParams(png, extra: ["symbologies": []]))
        let emptyCodes = try XCTUnwrap(emptyFilter["result"] as? [[String: Any]])
        XCTAssertEqual(emptyCodes.count, 0)
    }

    // MARK: Off-main-thread execution

    func testSystemVisionRunsInferenceOffMainThread() async throws {
        final class ThreadRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [Bool] = []
            func record(_ isMain: Bool) {
                lock.lock()
                values.append(isMain)
                lock.unlock()
            }
            var snapshot: [Bool] {
                lock.lock()
                defer { lock.unlock() }
                return values
            }
        }
        let recorder = ThreadRecorder()
        let provider = SystemVisionProvider(onWork: { recorder.record(Thread.isMainThread) })
        let b = bridge(provider)
        let blankPNG = try renderTextPNG(width: 64, height: 64, lines: [])

        let textReply = await callAsync(b, "vision.recognizeText", imageParams(blankPNG))
        XCTAssertNil(textReply["error"])
        let barcodeReply = await callAsync(b, "vision.barcodes", imageParams(blankPNG))
        XCTAssertNil(barcodeReply["error"])
        XCTAssertEqual(recorder.snapshot, [false, false], "both Vision methods must execute off the main thread")
    }

    // MARK: Input validation

    func testValidationRejectsInvalidImagesAndOptions() async {
        let provider = FakeVisionProvider()
        let b = bridge(provider)

        // Missing / empty / corrupt / oversized images
        let missing = await callAsync(b, "vision.recognizeText", [:])
        XCTAssertEqual(errorCode(missing), "failed")

        let empty = await callAsync(b, "vision.recognizeText", imageParams(Data()))
        XCTAssertEqual(errorCode(empty), "failed")

        let emptyBarcodes = await callAsync(b, "vision.barcodes", imageParams(Data()))
        XCTAssertEqual(errorCode(emptyBarcodes), "failed")

        let corrupt = await callAsync(b, "vision.recognizeText", imageParams(Data("not an image".utf8)))
        XCTAssertEqual(errorCode(corrupt), "failed")

        let corruptBarcodes = await callAsync(b, "vision.barcodes", imageParams(Data("not an image".utf8)))
        XCTAssertEqual(errorCode(corruptBarcodes), "failed")

        // Oversized (> 16 MiB) base64 payload rejected before decoding.
        let tooLargeBase64 = String(repeating: "A", count: ((DeviceBridge.maxBinaryBytes + 3) / 3) * 4 + 4)
        let oversized = await callAsync(b, "vision.recognizeText", ["image": ["base64": tooLargeBase64]])
        XCTAssertEqual(errorCode(oversized), "failed")

        // Invalid recognizeText options
        let badLangType = await callAsync(b, "vision.recognizeText", imageParams(tinyPNG, extra: ["languages": "en-US"]))
        XCTAssertEqual(errorCode(badLangType), "failed")

        let badLangItem = await callAsync(b, "vision.recognizeText", imageParams(tinyPNG, extra: ["languages": ["  "]]))
        XCTAssertEqual(errorCode(badLangItem), "failed")

        let badAccurateNum = await callAsync(b, "vision.recognizeText", imageParams(tinyPNG, extra: ["accurate": 1]))
        XCTAssertEqual(errorCode(badAccurateNum), "failed")

        let badCorrectionStr = await callAsync(b, "vision.recognizeText", imageParams(tinyPNG, extra: ["languageCorrection": "true"]))
        XCTAssertEqual(errorCode(badCorrectionStr), "failed")

        // Unknown and malformed symbologies
        let unknownSym = await callAsync(b, "vision.barcodes", imageParams(tinyPNG, extra: ["symbologies": ["notARealSymbology"]]))
        XCTAssertEqual(errorCode(unknownSym), "failed")

        let badSymType = await callAsync(b, "vision.barcodes", imageParams(tinyPNG, extra: ["symbologies": "qr"]))
        XCTAssertEqual(errorCode(badSymType), "failed")

        let emptySymItem = await callAsync(b, "vision.barcodes", imageParams(tinyPNG, extra: ["symbologies": [""]]))
        XCTAssertEqual(errorCode(emptySymItem), "failed")

        // None of those invalid calls should ever reach the provider.
        XCTAssertTrue(provider.textCalls.isEmpty)
        XCTAssertTrue(provider.barcodeCalls.isEmpty)
    }

    func testTruncatedCorruptPNGFailsCleanlyInSystemVision() async {
        // Valid 8-byte PNG signature + IHDR header followed by truncated/corrupt data.
        let truncated = Data(tinyPNG.prefix(40))
        let reply = await callAsync(bridge(), "vision.recognizeText", imageParams(truncated))
        XCTAssertEqual(errorCode(reply), "failed")
    }

    // MARK: Cancellation

    func testCancelStopsInFlightCallAndIgnoresLateReply() {
        let provider = FakeVisionProvider()
        let b = bridge(provider)

        var replies: [[String: Any]] = []
        b.respond(to: ["id": 99, "owner": 1, "method": "vision.recognizeText", "params": imageParams(tinyPNG)]) { reply in
            replies.append(reply)
        }
        XCTAssertEqual(provider.textCalls.count, 1)
        XCTAssertTrue(replies.isEmpty)

        // Cancel the call.
        _ = b.handle(["id": 99, "cancel": true])
        XCTAssertEqual(provider.cancelled, 1)
        XCTAssertEqual(replies.count, 1)
        XCTAssertEqual(errorCode(replies.first), "cancelled")

        // A late reply from the provider must NOT fire reply a second time.
        provider.textCalls[0].done(.success(VisionTextResult(text: "late", blocks: [])))
        XCTAssertEqual(replies.count, 1)
    }

    func testCancelBarcodesStopsInFlightCallAndIgnoresLateReply() {
        let provider = FakeVisionProvider()
        let b = bridge(provider)

        var replies: [[String: Any]] = []
        b.respond(to: ["id": 100, "owner": 1, "method": "vision.barcodes", "params": imageParams(tinyPNG)]) { reply in
            replies.append(reply)
        }
        XCTAssertEqual(provider.barcodeCalls.count, 1)
        XCTAssertTrue(replies.isEmpty)

        _ = b.handle(["id": 100, "cancel": true])
        XCTAssertEqual(provider.cancelled, 1)
        XCTAssertEqual(replies.count, 1)
        XCTAssertEqual(errorCode(replies.first), "cancelled")

        // A late reply from the provider must NOT fire reply a second time.
        provider.barcodeCalls[0].done(.success([]))
        XCTAssertEqual(replies.count, 1)
    }

    func testSystemVisionCancelNeverDeliversReply() async throws {
        let png = try renderTextPNG(width: 900, height: 260, lines: [(text: "CANCEL ME", cgY: 95, fontSize: 80)])
        let provider = SystemVisionProvider()
        var delivered = 0
        let cancel = provider.recognizeText(png, options: VisionTextOptions()) { _ in
            delivered += 1
        }
        // Cancel immediately before background work completes.
        cancel()
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(delivered, 0, "cancelled SystemVisionProvider call must not deliver reply")
    }

    /// Cancels AFTER `workQueue` has already entered `onWork` (past the initial
    /// `guard !job.isCancelled` check), proving `job.claimFinish()` suppresses
    /// delivery for both `recognizeText` and `barcodes`.
    func testSystemVisionInFlightCancelSuppressesReplyForTextAndBarcodes() async throws {
        let textPNG = try renderTextPNG(width: 400, height: 140, lines: [(text: "INFLIGHT", cgY: 40, fontSize: 48)])
        let qrPNG = try renderQRCodePNG(payload: "inflight-cancel")

        // 1. recognizeText in-flight cancel
        let textGate = DispatchSemaphore(value: 0)
        let textEntered = DispatchSemaphore(value: 0)
        let textProvider = SystemVisionProvider(onWork: {
            textEntered.signal()
            textGate.wait()
        })
        var textDelivered = 0
        let cancelText = textProvider.recognizeText(textPNG, options: VisionTextOptions()) { _ in
            textDelivered += 1
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                textEntered.wait()
                continuation.resume()
            }
        }
        cancelText()
        textGate.signal()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(textDelivered, 0, "in-flight cancelled recognizeText must not deliver reply")

        // 2. barcodes in-flight cancel
        let barcodeGate = DispatchSemaphore(value: 0)
        let barcodeEntered = DispatchSemaphore(value: 0)
        let barcodeProvider = SystemVisionProvider(onWork: {
            barcodeEntered.signal()
            barcodeGate.wait()
        })
        var barcodeDelivered = 0
        let cancelBarcodes = barcodeProvider.barcodes(qrPNG, options: VisionBarcodeOptions()) { _ in
            barcodeDelivered += 1
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                barcodeEntered.wait()
                continuation.resume()
            }
        }
        cancelBarcodes()
        barcodeGate.signal()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(barcodeDelivered, 0, "in-flight cancelled barcodes must not deliver reply")
    }

    func testVisionJobCancelCallsVNRequestCancelAndBlocksFinish() {
        final class SpyVNRequest: VNRequest, @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            var cancelCount: Int {
                lock.lock()
                defer { lock.unlock() }
                return count
            }
            override func cancel() {
                lock.lock()
                count += 1
                lock.unlock()
                super.cancel()
            }
        }

        let job = VisionJob()
        let spy = SpyVNRequest()
        XCTAssertTrue(job.attach(spy))
        XCTAssertFalse(job.isCancelled)

        job.cancel()
        XCTAssertTrue(job.isCancelled)
        XCTAssertEqual(spy.cancelCount, 1, "VisionJob.cancel() must invoke VNRequest.cancel()")
        XCTAssertFalse(job.claimFinish(), "cancelled VisionJob must refuse delivery")
        XCTAssertFalse(job.attach(SpyVNRequest()), "cancelled VisionJob must refuse new attachments")

        // Normal completion claims finish exactly once.
        let okJob = VisionJob()
        XCTAssertTrue(okJob.claimFinish())
        XCTAssertFalse(okJob.claimFinish())
    }

    // MARK: EXIF orientation, option forwarding, and JSON NSNumber boolean checks

    func testSystemVisionRespectsEXIFOrientation() async throws {
        // Draw TOP 111 at top and BOTTOM 222 at bottom, then rotate raw pixels 180°
        // and store EXIF orientation .down (3) in the JPEG metadata.
        let rotatedPixels = try renderTextCGImage(
            width: 900,
            height: 600,
            lines: [
                (text: "TOP 111", cgY: 460, fontSize: 72),
                (text: "BOTTOM 222", cgY: 70, fontSize: 72),
            ],
            rotate180: true
        )
        let jpegDown = try encodeJPEG(rotatedPixels, orientation: .down)
        let (_, decodedDown) = try SystemVisionProvider.decodeImage(jpegDown, method: "vision.recognizeText")
        XCTAssertEqual(decodedDown, .down)

        let jpegRight = try encodeJPEG(rotatedPixels, orientation: .right)
        let (_, decodedRight) = try SystemVisionProvider.decodeImage(jpegRight, method: "vision.recognizeText")
        XCTAssertEqual(decodedRight, .right)

        // End-to-end OCR on the EXIF-.down JPEG: if `.up` were passed instead of `.down`,
        // TOP 111 would land in the bottom half (y > 0.6) and BOTTOM 222 in the top half (y < 0.4).
        let reply = await callAsync(bridge(), "vision.recognizeText", imageParams(jpegDown, extra: [
            "languages": ["en-US"],
            "accurate": true,
            "languageCorrection": true,
        ]))
        XCTAssertNil(reply["error"], "unexpected error: \(String(describing: reply["error"]))")
        let result = try XCTUnwrap(reply["result"] as? [String: Any])
        let blocks = try XCTUnwrap(result["blocks"] as? [[String: Any]])
        let topBlock = blocks.first { (($0["text"] as? String) ?? "").contains("111") }
        let bottomBlock = blocks.first { (($0["text"] as? String) ?? "").contains("222") }
        let topBox = try XCTUnwrap(topBlock?["box"] as? [String: Any], "blocks were: \(blocks)")
        let bottomBox = try XCTUnwrap(bottomBlock?["box"] as? [String: Any], "blocks were: \(blocks)")
        let topY = try XCTUnwrap(topBox["y"] as? Double)
        let bottomY = try XCTUnwrap(bottomBox["y"] as? Double)
        XCTAssertLessThan(topY, 0.4, "EXIF .down TOP 111 should be in top half: \(topY)")
        XCTAssertGreaterThan(bottomY, 0.6, "EXIF .down BOTTOM 222 should be in bottom half: \(bottomY)")
        XCTAssertLessThan(topY, bottomY)
    }

    func testSystemVisionBarcodesRespectsEXIFOrientation() async throws {
        // Place a 200×200 QR code asymmetrically in the top-left of a non-square 1000×600
        // upright canvas: CG rect (x: 60, y: 340, w: 200, h: 200) corresponds to top-left
        // normalized coordinates x ≈ 0.06, y ≈ 0.10, width ≈ 0.20, height ≈ 0.333.
        // Using a non-square canvas ensures EXIF `.right` exercises both coordinate rotation
        // and axis/aspect-ratio transposition (600×1000 raw buffer -> 1000×600 upright).
        let width = 1000
        let height = 600
        let qrRect = CGRect(x: 60, y: 340, width: 200, height: 200)
        let payload = "https://ganymede-server.com/exif-qr"
        let b = bridge()

        func detectQR(orientation: CGImagePropertyOrientation) async throws -> VisionBox {
            let cgImage = try renderQRCodeCGImage(
                payload: payload,
                width: width,
                height: height,
                qrRect: qrRect,
                orientation: orientation
            )
            if orientation == .right {
                XCTAssertEqual(cgImage.width, height)
                XCTAssertEqual(cgImage.height, width)
            } else {
                XCTAssertEqual(cgImage.width, width)
                XCTAssertEqual(cgImage.height, height)
            }

            let jpeg = try encodeJPEG(cgImage, orientation: orientation)
            let (_, decodedOrientation) = try SystemVisionProvider.decodeImage(jpeg, method: "vision.barcodes")
            XCTAssertEqual(decodedOrientation, orientation)

            let reply = await callAsync(b, "vision.barcodes", imageParams(jpeg))
            XCTAssertNil(reply["error"], "unexpected error for EXIF \(orientation.rawValue): \(String(describing: reply["error"]))")
            let codes = try XCTUnwrap(reply["result"] as? [[String: Any]])
            XCTAssertEqual(codes.count, 1, "expected 1 QR code for EXIF \(orientation.rawValue), got \(codes)")
            let first = try XCTUnwrap(codes.first)
            XCTAssertEqual(first["payload"] as? String, payload)
            XCTAssertEqual(first["symbology"] as? String, "qr")
            let confidence = try XCTUnwrap(first["confidence"] as? Double)
            XCTAssertGreaterThan(confidence, 0)
            XCTAssertLessThanOrEqual(confidence, 1)

            let box = try XCTUnwrap(first["box"] as? [String: Any])
            return VisionBox(
                x: try XCTUnwrap(box["x"] as? Double),
                y: try XCTUnwrap(box["y"] as? Double),
                width: try XCTUnwrap(box["width"] as? Double),
                height: try XCTUnwrap(box["height"] as? Double)
            )
        }

        let uprightBox = try await detectQR(orientation: .up)

        // Check both EXIF `.down` (180°) and EXIF `.right` (90° CW display of 90° CCW buffer).
        // If `performBarcodeDetection` ignored EXIF orientation (passing `.up`), `.down` would
        // report the QR in the bottom-right (x ≈ 0.74, y ≈ 0.57) and `.right` would report it at
        // the bottom with swapped aspect ratio (x ≈ 0.10, y ≈ 0.74, width ≈ 0.33, height ≈ 0.20).
        for orientation in [CGImagePropertyOrientation.down, .right] {
            let box = try await detectQR(orientation: orientation)
            XCTAssertEqual(box.x, 0.06, accuracy: 0.04, "EXIF \(orientation.rawValue) x should be near upright left: \(box)")
            XCTAssertEqual(box.y, 0.10, accuracy: 0.04, "EXIF \(orientation.rawValue) y should be near upright top: \(box)")
            XCTAssertEqual(box.width, 0.20, accuracy: 0.04, "EXIF \(orientation.rawValue) width should match upright 200/1000: \(box)")
            XCTAssertEqual(box.height, 200.0 / 600.0, accuracy: 0.05, "EXIF \(orientation.rawValue) height should match upright 200/600: \(box)")
            XCTAssertLessThan(box.width, box.height, "EXIF \(orientation.rawValue) QR box should preserve upright landscape aspect: \(box)")
            XCTAssertLessThan(box.x + box.width, 0.35, "EXIF \(orientation.rawValue) QR should stay in upright left third: \(box)")
            XCTAssertLessThan(box.y + box.height, 0.50, "EXIF \(orientation.rawValue) QR should stay in upright top half: \(box)")

            XCTAssertEqual(box.x, uprightBox.x, accuracy: 0.02, "EXIF \(orientation.rawValue) x should match upright reference")
            XCTAssertEqual(box.y, uprightBox.y, accuracy: 0.02, "EXIF \(orientation.rawValue) y should match upright reference")
            XCTAssertEqual(box.width, uprightBox.width, accuracy: 0.02, "EXIF \(orientation.rawValue) width should match upright reference")
            XCTAssertEqual(box.height, uprightBox.height, accuracy: 0.02, "EXIF \(orientation.rawValue) height should match upright reference")
        }
    }

    func testBridgeForwardsParsedTextAndBarcodeOptionsToProvider() {
        let provider = FakeVisionProvider()
        let b = bridge(provider)

        b.respond(to: ["id": 201, "owner": 1, "method": "vision.recognizeText", "params": imageParams(tinyPNG)]) { _ in }
        b.respond(to: [
            "id": 202,
            "owner": 1,
            "method": "vision.recognizeText",
            "params": imageParams(tinyPNG, extra: [
                "languages": ["en-US", "fr-FR"],
                "accurate": false,
                "languageCorrection": false,
            ]),
        ]) { _ in }
        b.respond(to: ["id": 203, "owner": 1, "method": "vision.barcodes", "params": imageParams(tinyPNG)]) { _ in }
        b.respond(to: [
            "id": 204,
            "owner": 1,
            "method": "vision.barcodes",
            "params": imageParams(tinyPNG, extra: ["symbologies": ["qr", "ean13"]]),
        ]) { _ in }

        XCTAssertEqual(provider.textCalls.count, 2)
        XCTAssertEqual(provider.textCalls[0].options, VisionTextOptions(languages: nil, accurate: true, languageCorrection: true))
        XCTAssertEqual(
            provider.textCalls[1].options,
            VisionTextOptions(languages: ["en-US", "fr-FR"], accurate: false, languageCorrection: false)
        )
        XCTAssertEqual(provider.barcodeCalls.count, 2)
        XCTAssertEqual(provider.barcodeCalls[0].options, VisionBarcodeOptions(symbologies: nil))
        XCTAssertEqual(provider.barcodeCalls[1].options, VisionBarcodeOptions(symbologies: ["qr", "ean13"]))
    }

    func testMakeTextRequestConfiguresVNRecognizeTextRequest() {
        let explicit = SystemVisionProvider.makeTextRequest(
            VisionTextOptions(languages: ["en-US", "de-DE"], accurate: false, languageCorrection: false)
        )
        XCTAssertEqual(explicit.recognitionLevel, .fast)
        XCTAssertFalse(explicit.usesLanguageCorrection)
        XCTAssertEqual(explicit.recognitionLanguages, ["en-US", "de-DE"])
        XCTAssertFalse(explicit.automaticallyDetectsLanguage)

        let defaults = SystemVisionProvider.makeTextRequest(VisionTextOptions())
        XCTAssertEqual(defaults.recognitionLevel, .accurate)
        XCTAssertTrue(defaults.usesLanguageCorrection)
        XCTAssertTrue(defaults.automaticallyDetectsLanguage)

        let emptyLanguages = SystemVisionProvider.makeTextRequest(VisionTextOptions(languages: []))
        XCTAssertTrue(emptyLanguages.automaticallyDetectsLanguage)
    }

    func testBooleanOptionsRejectNSNumberIntegersFromJSON() throws {
        let provider = FakeVisionProvider()
        let b = bridge(provider)
        let encoded = tinyPNG.base64EncodedString()

        func jsonParams(_ extraJSON: String) throws -> [String: Any] {
            let raw = "{\"image\":{\"base64\":\"\(encoded)\"},\(extraJSON)}"
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        }

        // JSON numbers 1/0 deserialize as NSNumber, where `as? Bool` would wrongly bridge to true/false.
        for bad in [
            try jsonParams("\"accurate\":1"),
            try jsonParams("\"accurate\":0"),
            try jsonParams("\"languageCorrection\":1"),
            try jsonParams("\"languageCorrection\":0"),
            imageParams(tinyPNG, extra: ["accurate": NSNumber(value: 1)]),
            imageParams(tinyPNG, extra: ["languageCorrection": NSNumber(value: 0)]),
        ] {
            var reply: [String: Any]?
            nextID += 1
            b.respond(to: ["id": nextID, "owner": 1, "method": "vision.recognizeText", "params": bad]) { reply = $0 }
            XCTAssertEqual(errorCode(reply), "failed", "numeric NSNumber must be rejected: \(bad)")
        }
        XCTAssertTrue(provider.textCalls.isEmpty)

        // Real JSON booleans deserialize as CFBoolean-backed NSNumber and succeed.
        let validJSON = try jsonParams("\"accurate\":false,\"languageCorrection\":true")
        nextID += 1
        b.respond(to: ["id": nextID, "owner": 1, "method": "vision.recognizeText", "params": validJSON]) { _ in }
        XCTAssertEqual(provider.textCalls.count, 1)
        XCTAssertEqual(provider.textCalls[0].options, VisionTextOptions(languages: nil, accurate: false, languageCorrection: true))
    }

    func testHeadlessEngineExecutesVisionWithoutNotebook() async throws {
        let png = try renderQRCodePNG(payload: "headless-qr")
        let b = bridge()
        let engine = b.engineDevice(headless: true)
        let message: [String: Any] = [
            "id": 1,
            "method": "vision.barcodes",
            "params": imageParams(png, extra: ["symbologies": ["qr"]]),
        ]
        let raw = String(data: try JSONSerialization.data(withJSONObject: message), encoding: .utf8)!
        let replyText: String = await withCheckedContinuation { continuation in
            engine.respond(to: raw) { continuation.resume(returning: $0) }
        }
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(replyText.utf8)) as? [String: Any])
        XCTAssertNil(reply["error"], "unexpected error: \(String(describing: reply["error"]))")
        let codes = try XCTUnwrap(reply["result"] as? [[String: Any]])
        XCTAssertEqual(codes.first?["payload"] as? String, "headless-qr")
        XCTAssertEqual(codes.first?["symbology"] as? String, "qr")
    }

    func testAllSymbologyNamesRoundTrip() {
        XCTAssertEqual(SystemVisionProvider.symbologyByName.count, 24)
        for (name, sym) in SystemVisionProvider.symbologyByName {
            XCTAssertEqual(SystemVisionProvider.symbology(named: name), sym)
            XCTAssertEqual(SystemVisionProvider.canonicalName(for: sym), name)
        }
        XCTAssertNil(SystemVisionProvider.symbology(named: "unknownSymbology"))
    }
}
