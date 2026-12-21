import CoreGraphics
import Foundation
import ImageIO
import Vision

// `device.vision` (docs/protocol.md, "Vision"): on-device text recognition
// (OCR) and barcode/QR detection over Apple's Vision framework. Runs off the
// main thread on image bytes the cell already holds, so it needs no system
// permission and no ledger prompt, and works in headless runs too. Bounding
// boxes are converted from Vision's bottom-left origin to top-left origin in
// `[0, 1]`. The app turns the namespace on with `DeviceBridge.addVision()`.

/// A normalized rectangle in `[0, 1]` with its origin at the top-left of the image.
public struct VisionBox: Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    /// Converts Vision's bottom-left normalized bounding box to top-left
    /// origin, clamped cleanly to `[0, 1]`.
    public static func fromVision(_ rect: CGRect) -> VisionBox {
        let left = clampUnit(Double(rect.origin.x))
        let right = clampUnit(Double(rect.origin.x + rect.size.width))
        let top = clampUnit(1.0 - Double(rect.origin.y) - Double(rect.size.height))
        let bottom = clampUnit(1.0 - Double(rect.origin.y))
        return VisionBox(
            x: left,
            y: top,
            width: max(0.0, right - left),
            height: max(0.0, bottom - top)
        )
    }

    var dictionary: [String: Any] {
        ["x": x, "y": y, "width": width, "height": height]
    }

    private static func clampUnit(_ value: Double) -> Double {
        guard value.isFinite else { return 0.0 }
        return min(1.0, max(0.0, value))
    }
}

/// One recognized block of text from `vision.recognizeText`.
public struct VisionTextBlock: Sendable, Equatable {
    public var text: String
    public var confidence: Double
    public var box: VisionBox

    public init(text: String, confidence: Double, box: VisionBox) {
        self.text = text
        self.confidence = confidence
        self.box = box
    }

    var dictionary: [String: Any] {
        [
            "text": text,
            "confidence": confidence,
            "box": box.dictionary,
        ]
    }
}

/// The result of `vision.recognizeText`: blocks in reading order and their joined text.
public struct VisionTextResult: Sendable, Equatable {
    public var text: String
    public var blocks: [VisionTextBlock]

    public init(text: String, blocks: [VisionTextBlock]) {
        self.text = text
        self.blocks = blocks
    }

    var dictionary: [String: Any] {
        [
            "text": text,
            "blocks": blocks.map(\.dictionary),
        ]
    }
}

/// Options for `vision.recognizeText`.
public struct VisionTextOptions: Sendable, Equatable {
    public var languages: [String]?
    public var accurate: Bool
    public var languageCorrection: Bool

    public init(languages: [String]? = nil, accurate: Bool = true, languageCorrection: Bool = true) {
        self.languages = languages
        self.accurate = accurate
        self.languageCorrection = languageCorrection
    }
}

/// One barcode or QR code detected by `vision.barcodes`.
public struct VisionBarcode: Sendable, Equatable {
    public var payload: String
    public var symbology: String
    public var confidence: Double
    public var box: VisionBox

    public init(payload: String, symbology: String, confidence: Double, box: VisionBox) {
        self.payload = payload
        self.symbology = symbology
        self.confidence = confidence
        self.box = box
    }

    var dictionary: [String: Any] {
        [
            "payload": payload,
            "symbology": symbology,
            "confidence": confidence,
            "box": box.dictionary,
        ]
    }
}

/// Options for `vision.barcodes`.
public struct VisionBarcodeOptions: Sendable, Equatable {
    public var symbologies: [String]?

    public init(symbologies: [String]? = nil) {
        self.symbologies = symbologies
    }
}

/// Runs Vision requests, behind a protocol so tests can substitute a fake
/// provider alongside real `SystemVisionProvider` tests.
@MainActor
public protocol VisionProvider: AnyObject {
    /// Recognizes text in `image`; calls `done` once unless the returned
    /// cancel closure runs first.
    func recognizeText(
        _ image: Data,
        options: VisionTextOptions,
        done: @escaping @MainActor (Result<VisionTextResult, DeviceCallError>) -> Void
    ) -> () -> Void

    /// Detects barcodes and QR codes in `image`; calls `done` once unless the
    /// returned cancel closure runs first.
    func barcodes(
        _ image: Data,
        options: VisionBarcodeOptions,
        done: @escaping @MainActor (Result<[VisionBarcode], DeviceCallError>) -> Void
    ) -> () -> Void
}

/// Apple's Vision framework, executing off the main thread on a dedicated
/// background queue with `VNRequest.cancel()` support.
@MainActor
public final class SystemVisionProvider: VisionProvider {
    private static let workQueue = DispatchQueue(
        label: "ganymede.device.vision",
        qos: .userInitiated,
        attributes: .concurrent
    )

    /// Test hook invoked on the work queue right before Vision runs.
    private let onWork: (@Sendable () -> Void)?

    public init() {
        onWork = nil
    }

    init(onWork: (@Sendable () -> Void)?) {
        self.onWork = onWork
    }

    /// Canonical wire names for every Vision barcode symbology available on
    /// macOS 26 / iOS 26.
    public nonisolated static let symbologyByName: [String: VNBarcodeSymbology] = [
        "aztec": .aztec,
        "codabar": .codabar,
        "code39": .code39,
        "code39Checksum": .code39Checksum,
        "code39FullASCII": .code39FullASCII,
        "code39FullASCIIChecksum": .code39FullASCIIChecksum,
        "code93": .code93,
        "code93i": .code93i,
        "code128": .code128,
        "dataMatrix": .dataMatrix,
        "ean8": .ean8,
        "ean13": .ean13,
        "gs1DataBar": .gs1DataBar,
        "gs1DataBarExpanded": .gs1DataBarExpanded,
        "gs1DataBarLimited": .gs1DataBarLimited,
        "i2of5": .i2of5,
        "i2of5Checksum": .i2of5Checksum,
        "itf14": .itf14,
        "microPDF417": .microPDF417,
        "microQR": .microQR,
        "msiPlessey": .msiPlessey,
        "pdf417": .pdf417,
        "qr": .qr,
        "upce": .upce,
    ]

    private nonisolated static let nameBySymbology: [VNBarcodeSymbology: String] = Dictionary(
        uniqueKeysWithValues: symbologyByName.map { ($0.value, $0.key) }
    )

    nonisolated static func symbology(named name: String) -> VNBarcodeSymbology? {
        symbologyByName[name]
    }

    nonisolated static func canonicalName(for symbology: VNBarcodeSymbology) -> String {
        if let name = nameBySymbology[symbology] { return name }
        let raw = symbology.rawValue
        let prefix = "VNBarcodeSymbology"
        if raw.hasPrefix(prefix) {
            let trimmed = String(raw.dropFirst(prefix.count))
            if let first = trimmed.first {
                return first.lowercased() + trimmed.dropFirst()
            }
        }
        return raw
    }

    public func recognizeText(
        _ image: Data,
        options: VisionTextOptions,
        done: @escaping @MainActor (Result<VisionTextResult, DeviceCallError>) -> Void
    ) -> () -> Void {
        let job = VisionJob()
        let onWork = self.onWork
        Self.workQueue.async {
            guard !job.isCancelled else { return }
            onWork?()
            let result = Self.performTextRecognition(image: image, options: options, job: job)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard job.claimFinish() else { return }
                    done(result)
                }
            }
        }
        return { job.cancel() }
    }

    public func barcodes(
        _ image: Data,
        options: VisionBarcodeOptions,
        done: @escaping @MainActor (Result<[VisionBarcode], DeviceCallError>) -> Void
    ) -> () -> Void {
        let job = VisionJob()
        let onWork = self.onWork
        Self.workQueue.async {
            guard !job.isCancelled else { return }
            onWork?()
            let result = Self.performBarcodeDetection(image: image, options: options, job: job)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard job.claimFinish() else { return }
                    done(result)
                }
            }
        }
        return { job.cancel() }
    }

    /// Decodes image bytes via ImageIO without AppKit/UIKit and extracts EXIF
    /// orientation so Vision bounding boxes match upright display coordinates.
    nonisolated static func decodeImage(_ data: Data, method: String) throws -> (CGImage, CGImagePropertyOrientation) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            throw DeviceCallError("failed", "\(method): image bytes could not be decoded")
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let rawOrientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value
        let orientation = rawOrientation.flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up
        return (cgImage, orientation)
    }

    nonisolated static func makeTextRequest(_ options: VisionTextOptions) -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = options.accurate ? .accurate : .fast
        request.usesLanguageCorrection = options.languageCorrection
        if let languages = options.languages, !languages.isEmpty {
            request.recognitionLanguages = languages
            request.automaticallyDetectsLanguage = false
        } else {
            request.automaticallyDetectsLanguage = true
        }
        return request
    }

    private nonisolated static func performTextRecognition(
        image: Data,
        options: VisionTextOptions,
        job: VisionJob
    ) -> Result<VisionTextResult, DeviceCallError> {
        do {
            let (cgImage, orientation) = try decodeImage(image, method: "vision.recognizeText")
            let request = makeTextRequest(options)
            guard job.attach(request) else {
                return .failure(DeviceCallError("cancelled", "vision.recognizeText was cancelled"))
            }
            defer { job.detach() }
            let handler = VNImageRequestHandler(cgImage: cgImage, orientation: orientation, options: [:])
            try handler.perform([request])
            let observations = request.results ?? []
            let blocks: [VisionTextBlock] = observations.compactMap { observation in
                guard let candidate = observation.topCandidates(1).first else { return nil }
                return VisionTextBlock(
                    text: candidate.string,
                    confidence: Double(candidate.confidence),
                    box: VisionBox.fromVision(observation.boundingBox)
                )
            }
            let text = blocks.map(\.text).joined(separator: "\n")
            return .success(VisionTextResult(text: text, blocks: blocks))
        } catch let error as DeviceCallError {
            return .failure(error)
        } catch {
            return .failure(DeviceCallError("failed", "vision.recognizeText: \(error.localizedDescription)"))
        }
    }

    private nonisolated static func performBarcodeDetection(
        image: Data,
        options: VisionBarcodeOptions,
        job: VisionJob
    ) -> Result<[VisionBarcode], DeviceCallError> {
        do {
            let (cgImage, orientation) = try decodeImage(image, method: "vision.barcodes")
            let mappedSymbologies: [VNBarcodeSymbology]?
            if let names = options.symbologies {
                if names.isEmpty {
                    // Explicit empty filter matches no barcodes (after verifying image decodes).
                    return .success([])
                }
                mappedSymbologies = try names.map { name in
                    guard let sym = symbology(named: name) else {
                        throw DeviceCallError("failed", "vision.barcodes: unknown symbology \"\(name)\"")
                    }
                    return sym
                }
            } else {
                mappedSymbologies = nil
            }
            let request = VNDetectBarcodesRequest()
            if let mappedSymbologies {
                request.symbologies = mappedSymbologies
            }
            guard job.attach(request) else {
                return .failure(DeviceCallError("cancelled", "vision.barcodes was cancelled"))
            }
            defer { job.detach() }
            let handler = VNImageRequestHandler(cgImage: cgImage, orientation: orientation, options: [:])
            try handler.perform([request])
            let observations = request.results ?? []
            let barcodes: [VisionBarcode] = observations.map { observation in
                VisionBarcode(
                    payload: observation.payloadStringValue ?? "",
                    symbology: canonicalName(for: observation.symbology),
                    confidence: Double(observation.confidence),
                    box: VisionBox.fromVision(observation.boundingBox)
                )
            }
            return .success(barcodes)
        } catch let error as DeviceCallError {
            return .failure(error)
        } catch {
            return .failure(DeviceCallError("failed", "vision.barcodes: \(error.localizedDescription)"))
        }
    }
}

/// Thread-safe cancellation and single-delivery guard for one Vision call.
final class VisionJob: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var finished = false
    private var request: VNRequest?

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    /// Attaches `request` so a cancel can call `VNRequest.cancel()`. Returns
    /// false when already cancelled.
    func attach(_ request: VNRequest) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { return false }
        self.request = request
        return true
    }

    func detach() {
        lock.lock()
        request = nil
        lock.unlock()
    }

    func cancel() {
        let active: VNRequest?
        lock.lock()
        cancelled = true
        active = request
        request = nil
        lock.unlock()
        active?.cancel()
    }

    /// Claims the one delivery of the call's reply; returns false if already
    /// cancelled or delivered.
    func claimFinish() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelled || finished { return false }
        finished = true
        request = nil
        return true
    }
}

extension DeviceBridge {
    /// Turns on `device.vision` (`vision.recognizeText` and `vision.barcodes`).
    /// Needs no system permission and no ledger prompt; works in headless runs
    /// too. Never exposed on `deviceRemote`.
    public func addVision(_ provider: VisionProvider? = nil) {
        let provider = provider ?? SystemVisionProvider()
        addMethod("vision.recognizeText") { params, reply in
            do {
                let (image, options) = try Self.visionTextRequest(params)
                return provider.recognizeText(image, options: options) { result in
                    reply(result.map(\.dictionary))
                }
            } catch {
                reply(.failure(error as? DeviceCallError ?? DeviceCallError("failed", "vision.recognizeText: \(error)")))
                return nil
            }
        }
        addMethod("vision.barcodes") { params, reply in
            do {
                let (image, options) = try Self.visionBarcodeRequest(params)
                return provider.barcodes(image, options: options) { result in
                    reply(result.map { $0.map(\.dictionary) })
                }
            } catch {
                reply(.failure(error as? DeviceCallError ?? DeviceCallError("failed", "vision.barcodes: \(error)")))
                return nil
            }
        }
    }

    /// Validates image bytes for Vision: required `{ base64 }`, non-empty,
    /// `<= DeviceBridge.maxBinaryBytes`, and a valid ImageIO image container.
    static func visionImage(_ params: [String: Any], method: String) throws -> Data {
        let data: Data
        do {
            data = try bytes(params["image"])
        } catch {
            throw DeviceCallError("failed", "\(method): \(error)")
        }
        guard !data.isEmpty else {
            throw DeviceCallError("failed", "\(method): image bytes are empty")
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0
        else {
            throw DeviceCallError("failed", "\(method): image must be decodable image bytes")
        }
        return data
    }

    private static func visionBool(_ value: Any?, name: String, method: String, default fallback: Bool) throws -> Bool {
        guard let value, !(value is NSNull) else { return fallback }
        guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else {
            throw DeviceCallError("failed", "\(method): \(name) must be true or false")
        }
        return flag.boolValue
    }

    static func visionTextRequest(_ params: [String: Any]) throws -> (Data, VisionTextOptions) {
        let method = "vision.recognizeText"
        let image = try visionImage(params, method: method)
        var languages: [String]?
        if let value = params["languages"], !(value is NSNull) {
            guard let list = value as? [Any] else {
                throw DeviceCallError("failed", "\(method): languages must be an array of non-empty language tags")
            }
            languages = try list.map { item in
                guard let tag = item as? String, !tag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw DeviceCallError("failed", "\(method): languages must be an array of non-empty language tags")
                }
                return tag
            }
        }
        let accurate = try visionBool(params["accurate"], name: "accurate", method: method, default: true)
        let languageCorrection = try visionBool(
            params["languageCorrection"], name: "languageCorrection", method: method, default: true)
        return (image, VisionTextOptions(languages: languages, accurate: accurate, languageCorrection: languageCorrection))
    }

    static func visionBarcodeRequest(_ params: [String: Any]) throws -> (Data, VisionBarcodeOptions) {
        let method = "vision.barcodes"
        let image = try visionImage(params, method: method)
        var symbologies: [String]?
        if let value = params["symbologies"], !(value is NSNull) {
            guard let list = value as? [Any] else {
                throw DeviceCallError("failed", "\(method): symbologies must be an array of symbology names")
            }
            symbologies = try list.map { item in
                guard let name = item as? String, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw DeviceCallError("failed", "\(method): symbologies must be an array of symbology names")
                }
                guard SystemVisionProvider.symbology(named: name) != nil else {
                    throw DeviceCallError("failed", "\(method): unknown symbology \"\(name)\"")
                }
                return name
            }
        }
        return (image, VisionBarcodeOptions(symbologies: symbologies))
    }
}
