import DeviceBridge
import Foundation
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// What was shared, as `device.input` (#435, #476): the first text, the first
// web link, and every file, each up to the bridge's 16 MiB. Non-URL items are
// loaded through `loadFileRepresentation` first so large attachments are sized
// on disk before reading their bytes into memory; image providers that yield a
// `UIImage` or `NSImage` (directly, as a keyed archive, or coerced to TIFF)
// are encoded as PNG (or JPEG if PNG exceeds budget).

enum ShareInput {
    #if os(macOS)
    typealias PlatformImage = NSImage
    #else
    typealias PlatformImage = UIImage
    #endif

    /// Upper bound on raw TIFF / keyed-archive temp files read for PNG/JPEG
    /// re-encoding when their uncompressed size exceeds `budget`. Files larger
    /// than this are rejected on size alone without opening.
    private static let maxReencodableImageBytes = DeviceBridge.maxBinaryBytes

    private static let bplistMagic = Data("bplist00".utf8)
    private static let tiffLittleEndianMagic = Data([0x49, 0x49, 0x2A, 0x00])
    private static let tiffBigEndianMagic = Data([0x4D, 0x4D, 0x00, 0x2A])
    private static let pngMagic = Data([0x89, 0x50, 0x4E, 0x47])
    private static let jpegMagic = Data([0xFF, 0xD8, 0xFF])

    /// One shared item, once loaded.
    enum Item: Equatable {
        case text(String)
        case link(URL)
        case file(name: String, type: String, data: Data)
    }

    /// Outcome of attempting `loadFileRepresentation` on one type identifier.
    private enum FileRepresentationOutcome {
        case loaded(Item)
        /// The temporary file existed on disk and exceeded `budget` — do not
        /// fall back to loading it wholly into memory via `loadItem`.
        case overBudget
        /// A file representation existed for this type identifier, but its bytes
        /// were invalid for the advertised type (e.g. a non-image binary plist
        /// under `public.image`) — try other types, but don't retry `loadItem`
        /// on this same type identifier.
        case rejected
        /// No file representation was available for this type identifier.
        case unavailable
    }

    /// The first text and link, and files while their total stays within
    /// the bridge's 16 MiB: an extension gets far less memory than an app,
    /// and the files are copied again as base64 into the script.
    static func input(_ items: [Item]) -> RunInput {
        var input = RunInput()
        var total = 0
        for item in items {
            switch item {
            case let .text(text) where input.text == nil: input.text = text
            case let .link(url) where input.url == nil: input.url = url
            case let .file(name, type, data) where total + data.count <= DeviceBridge.maxBinaryBytes:
                total += data.count
                input.files.append(RunFile(name: name, type: type, data: data))
            default: break
            }
        }
        return input
    }

    /// Loads the providers' items: a file URL as a file, a web link as a
    /// link, plain text as text, and any other data as a file. Files stop
    /// loading once their total passes `budget` (16 MiB by default), and a
    /// file is sized before it's read.
    static func load(_ providers: [NSItemProvider], budget: Int = DeviceBridge.maxBinaryBytes) async -> [Item] {
        var items: [Item] = []
        var remaining = budget
        for provider in providers {
            guard let item = await load(provider, budget: remaining) else { continue }
            if case let .file(_, _, data) = item { remaining -= data.count }
            items.append(item)
        }
        return items
    }

    private static func load(_ provider: NSItemProvider, budget: Int) async -> Item? {
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
           let loaded = try? await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) {
            if let url = loaded as? URL {
                return file(at: url, budget: budget)
            }
            if let data = loaded as? Data,
               let url = URL(dataRepresentation: data, relativeTo: nil),
               url.isFileURL {
                return file(at: url, budget: budget)
            }
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            if provider.canLoadObject(ofClass: URL.self),
               let url = await loadURL(from: provider),
               let scheme = url.scheme, !scheme.isEmpty {
                return url.isFileURL ? file(at: url, budget: budget) : .link(url)
            }
            if let url = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier) as? URL,
               let scheme = url.scheme, !scheme.isEmpty {
                return url.isFileURL ? file(at: url, budget: budget) : .link(url)
            }
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
           let loaded = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) {
            if let text = loaded as? String {
                return .text(text)
            }
            if let data = loaded as? Data,
               data.count <= DeviceBridge.maxBinaryBytes,
               let text = String(data: data, encoding: .utf8) {
                return .text(text)
            }
        }

        let canLoadImage = provider.canLoadObject(ofClass: PlatformImage.self)
        let nonURLTypes = provider.registeredTypeIdentifiers.filter {
            UTType($0)?.conforms(to: .url) != true
        }

        // Load non-URL items through `loadFileRepresentation` first so the
        // temporary file's size is checked before reading its bytes into RAM.
        // Stop immediately on `.overBudget` so we never fall back to loading an
        // oversized attachment into memory via another representation or `loadItem`.
        var rejectedTypes: Set<String> = []
        for typeID in nonURLTypes {
            switch await fileRepresentation(
                from: provider,
                typeIdentifier: typeID,
                canLoadImage: canLoadImage,
                budget: budget
            ) {
            case let .loaded(item): return item
            case .overBudget: return nil
            case .rejected: rejectedTypes.insert(typeID)
            case .unavailable: continue
            }
        }

        // Fall back to `loadItem` for providers without a file representation
        // (such as in-memory `UIImage` / `NSImage` or raw `Data`).
        for typeID in nonURLTypes where !rejectedTypes.contains(typeID) {
            guard let loaded = try? await provider.loadItem(forTypeIdentifier: typeID) else { continue }
            let type = UTType(typeID)
            let isImageType = type?.conforms(to: .image) == true || canLoadImage
            if let url = loaded as? URL, url.isFileURL {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                switch loadFile(
                    at: url,
                    type: type,
                    isImageType: isImageType,
                    suggestedName: provider.suggestedName,
                    budget: budget
                ) {
                case let .loaded(item): return item
                case .overBudget: return nil
                case .rejected, .unavailable: continue
                }
            }
            if let img = loaded as? PlatformImage {
                return image(img, suggestedName: provider.suggestedName, budget: budget)
            }
            if let data = loaded as? Data {
                if data.starts(with: bplistMagic) {
                    if let img = unarchivedImage(from: data) {
                        return image(img, suggestedName: provider.suggestedName, budget: budget)
                    }
                    if isImageType { continue }
                }
                if isImageType, isTIFF(data), let img = PlatformImage(data: data) {
                    return image(img, suggestedName: provider.suggestedName, budget: budget)
                }
                guard data.count <= budget else { return nil }
                return fileItem(data: data, suggested: provider.suggestedName, url: nil, type: type)
            }
        }

        // Object-only image providers (`NSItemProviderReading`).
        if canLoadImage, let img = await loadImage(from: provider) {
            return image(img, suggestedName: provider.suggestedName, budget: budget)
        }
        return nil
    }

    /// Loads a temporary file representation and inspects its size against
    /// `budget` inside the completion handler before reading any bytes.
    private static func fileRepresentation(
        from provider: NSItemProvider,
        typeIdentifier: String,
        canLoadImage: Bool,
        budget: Int
    ) async -> FileRepresentationOutcome {
        let type = UTType(typeIdentifier)
        let isImageType = type?.conforms(to: .image) == true || canLoadImage
        let suggestedName = provider.suggestedName
        return await withCheckedContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, _ in
                guard let url else {
                    continuation.resume(returning: .unavailable)
                    return
                }
                continuation.resume(
                    returning: loadFile(
                        at: url,
                        type: type,
                        isImageType: isImageType,
                        suggestedName: suggestedName,
                        budget: budget
                    )
                )
            }
        }
    }

    private static func loadFile(
        at url: URL,
        type: UTType?,
        isImageType: Bool,
        suggestedName: String?,
        budget: Int
    ) -> FileRepresentationOutcome {
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else {
            return .unavailable
        }
        if size > budget {
            // Uncompressed TIFF or keyed-archive image coercions (e.g. macOS
            // `NSItemProvider(object: nsImage)` writing TIFF under `public.jpeg`)
            // may compress cleanly into `budget` as PNG or JPEG. Peek only the
            // first 8 bytes and cap the raw size so large files are never read.
            if budget > 0, isImageType, size <= maxReencodableImageBytes,
               let header = peekHeader(at: url),
               isTIFF(header) || header.starts(with: bplistMagic),
               let data = try? Data(contentsOf: url),
               let outcome = reencodeImageData(data, isImageType: isImageType, suggestedName: suggestedName, budget: budget) {
                return outcome
            }
            return .overBudget
        }
        guard let data = try? Data(contentsOf: url) else {
            return .unavailable
        }
        guard data.count <= budget else {
            return .overBudget
        }
        if let outcome = reencodeImageData(data, isImageType: isImageType, suggestedName: suggestedName, budget: budget) {
            return outcome
        }
        return .loaded(fileItem(data: data, suggested: suggestedName, url: url, type: type))
    }

    /// Re-encodes keyed-archive (`bplist00`) or raw TIFF image payloads as PNG
    /// or JPEG within `budget`. Returns `nil` when `data` is not an archived
    /// or TIFF image and should be returned as-is.
    private static func reencodeImageData(
        _ data: Data,
        isImageType: Bool,
        suggestedName: String?,
        budget: Int
    ) -> FileRepresentationOutcome? {
        if data.starts(with: bplistMagic) {
            if let img = unarchivedImage(from: data) {
                return image(img, suggestedName: suggestedName, budget: budget).map { .loaded($0) } ?? .overBudget
            }
            return isImageType ? .rejected : nil
        }
        if isImageType, isTIFF(data), let img = PlatformImage(data: data) {
            return image(img, suggestedName: suggestedName, budget: budget).map { .loaded($0) } ?? .overBudget
        }
        return nil
    }

    private static func loadURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                continuation.resume(returning: url)
            }
        }
    }

    private static func loadImage(from provider: NSItemProvider) async -> PlatformImage? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: PlatformImage.self) { object, _ in
                continuation.resume(returning: object as? PlatformImage)
            }
        }
    }

    /// Encodes a `UIImage` (iOS) or `NSImage` (macOS) as PNG, falling back to
    /// JPEG (quality 0.9) if PNG encoding fails or exceeds `budget`.
    static func image(_ image: PlatformImage, suggestedName: String? = nil, budget: Int) -> Item? {
        guard budget > 0 else { return nil }
        let base = imageBaseName(suggestedName)
        #if os(macOS)
        let rep: NSBitmapImageRep?
        if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            rep = NSBitmapImageRep(cgImage: cgImage)
        } else if let tiff = image.tiffRepresentation {
            rep = NSBitmapImageRep(data: tiff)
        } else {
            rep = nil
        }
        guard let rep else { return nil }
        if let png = rep.representation(using: .png, properties: [:]), png.count <= budget {
            return .file(name: "\(base).png", type: "image/png", data: png)
        }
        if let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.9]), jpeg.count <= budget {
            return .file(name: "\(base).jpg", type: "image/jpeg", data: jpeg)
        }
        return nil
        #else
        if let png = image.pngData(), png.count <= budget {
            return .file(name: "\(base).png", type: "image/png", data: png)
        }
        if let jpeg = image.jpegData(compressionQuality: 0.9), jpeg.count <= budget {
            return .file(name: "\(base).jpg", type: "image/jpeg", data: jpeg)
        }
        return nil
        #endif
    }

    /// The file, if its size is known and within `budget`.
    static func file(at url: URL, budget: Int) -> Item? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= budget,
              let data = try? Data(contentsOf: url), data.count <= budget
        else { return nil }
        let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? ""
        return .file(name: url.lastPathComponent, type: type, data: data)
    }

    private static func fileItem(data: Data, suggested: String?, url: URL?, type: UTType?) -> Item {
        let mime = mimeType(url: url, type: type)
        if mime.isEmpty {
            if data.starts(with: pngMagic) {
                let base = imageBaseName(nonEmpty(suggested) ?? url?.lastPathComponent)
                return .file(name: "\(base).png", type: "image/png", data: data)
            }
            if data.starts(with: jpegMagic) {
                let base = imageBaseName(nonEmpty(suggested) ?? url?.lastPathComponent)
                return .file(name: "\(base).jpg", type: "image/jpeg", data: data)
            }
        }
        let name = fileName(suggested: suggested, url: url, type: type)
        return .file(name: name, type: mime, data: data)
    }

    private static func fileName(suggested: String?, url: URL?, type: UTType?) -> String {
        let base: String
        if let suggested = nonEmpty(suggested) {
            base = suggested
        } else if let last = url?.lastPathComponent, !last.isEmpty {
            base = last
        } else {
            base = "shared"
        }
        if !(base as NSString).pathExtension.isEmpty {
            return base
        }
        if let ext = url?.pathExtension, !ext.isEmpty {
            return "\(base).\(ext)"
        }
        if let ext = type?.preferredFilenameExtension, !ext.isEmpty {
            return "\(base).\(ext)"
        }
        return base
    }

    private static func mimeType(url: URL?, type: UTType?) -> String {
        if let mime = type?.preferredMIMEType, !mime.isEmpty {
            return mime
        }
        if let ext = url?.pathExtension, !ext.isEmpty,
           let inferred = UTType(filenameExtension: ext)?.preferredMIMEType {
            return inferred
        }
        return ""
    }

    private static func peekHeader(at url: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: 8)
    }

    private static func isTIFF(_ data: Data) -> Bool {
        data.starts(with: tiffLittleEndianMagic) || data.starts(with: tiffBigEndianMagic)
    }

    private static func unarchivedImage(from data: Data) -> PlatformImage? {
        guard data.starts(with: bplistMagic) else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(ofClass: PlatformImage.self, from: data)
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    private static func imageBaseName(_ suggestedName: String?) -> String {
        guard let suggested = nonEmpty(suggestedName) else { return "shared" }
        let ext = (suggested as NSString).pathExtension
        if !ext.isEmpty, let ut = UTType(filenameExtension: ext), ut.conforms(to: .image) {
            let stem = (suggested as NSString).deletingPathExtension
            return stem.isEmpty ? "shared" : stem
        }
        return suggested
    }
}
