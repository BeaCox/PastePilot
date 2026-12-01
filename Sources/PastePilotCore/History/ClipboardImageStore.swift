import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct ClipboardImageStore: Sendable {
    public let directoryURL: URL

    public init(directoryURL: URL) {
        self.directoryURL = directoryURL
    }

    public func image(fileName: String) -> NSImage? {
        NSImage(contentsOf: url(fileName: fileName))
    }

    public func fileURL(fileName: String) -> URL {
        url(fileName: fileName)
    }

    public static func cgImage(at url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    public func thumbnail(fileName: String, pointSize: CGFloat) -> NSImage? {
        let fileURL = url(fileName: fileName)
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else {
            return nil
        }
        let maxPixelSize = max(Int(ceil(pointSize * 2)), 1)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
            source,
            0,
            options as CFDictionary
        ) else {
            return nil
        }
        return NSImage(
            cgImage: cgImage,
            size: NSSize(width: pointSize, height: pointSize)
        )
    }

    public func path(fileName: String) -> String {
        url(fileName: fileName).path
    }

    public func byteCount(fileName: String) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(
            atPath: url(fileName: fileName).path
        )
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    public func save(_ data: Data, fileName: String) throws {
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
        try data.write(to: url(fileName: fileName), options: .atomic)
    }

    public func delete(fileName: String) {
        try? FileManager.default.removeItem(at: url(fileName: fileName))
    }

    public func removeOrphans(retaining fileNames: Set<String>) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil
        ) else {
            return
        }
        for file in files where !fileNames.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func url(fileName: String) -> URL {
        directoryURL.appendingPathComponent(fileName)
    }
}

public struct ProcessedClipboardImage: Sendable {
    public let fileName: String
    public let byteCount: Int
    public let digest: String
    public let width: Int
    public let height: Int
    public let perceptualHash: String?

    public init(
        fileName: String,
        byteCount: Int,
        digest: String,
        width: Int,
        height: Int,
        perceptualHash: String? = nil
    ) {
        self.fileName = fileName
        self.byteCount = byteCount
        self.digest = digest
        self.width = width
        self.height = height
        self.perceptualHash = perceptualHash
    }
}

public enum ClipboardImageProcessingError: Error {
    case encodingFailed
    case exceedsSizeLimit
}

public final class ClipboardImageProcessingQueue: Sendable {
    private let queue = DispatchQueue(
        label: "PastePilot.ImageProcessingQueue",
        qos: .userInitiated
    )

    public init() {}

    public func encodeAndSave(
        _ image: CGImage,
        fileName: String,
        imageStore: ClipboardImageStore,
        sizeLimitBytes: Int,
        completion: @escaping @Sendable (Result<ProcessedClipboardImage, Error>) -> Void
    ) {
        queue.async {
            do {
                guard let pngData = Self.pngData(for: image) else {
                    completion(.failure(ClipboardImageProcessingError.encodingFailed))
                    return
                }
                guard pngData.count <= sizeLimitBytes else {
                    completion(.failure(ClipboardImageProcessingError.exceedsSizeLimit))
                    return
                }

                try imageStore.save(pngData, fileName: fileName)
                let digest = ContentDigest.sha256Hex(for: pngData)
                completion(
                    .success(
                        ProcessedClipboardImage(
                            fileName: fileName,
                            byteCount: pngData.count,
                            digest: digest,
                            width: image.width,
                            height: image.height,
                            perceptualHash: ImagePerceptualHash.signature(for: image)
                        )
                    )
                )
            } catch {
                completion(.failure(error))
            }
        }
    }

    private static func pngData(for image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return data as Data
    }
}
