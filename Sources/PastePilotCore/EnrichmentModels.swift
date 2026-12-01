import Foundation

public struct LinkMetadata: Codable, Equatable, Sendable {
    public let title: String?
    public let summary: String?
    public let siteName: String?
    public let resolvedURL: String

    public init(
        title: String?,
        summary: String?,
        siteName: String?,
        resolvedURL: String
    ) {
        self.title = title
        self.summary = summary
        self.siteName = siteName
        self.resolvedURL = resolvedURL
    }
}

public struct DetectedBarcode: Codable, Equatable, Hashable, Sendable {
    public let payload: String
    public let symbology: String

    public init(payload: String, symbology: String) {
        self.payload = payload
        self.symbology = symbology
    }
}
