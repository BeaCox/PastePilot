import Foundation

public enum TextClipping {
    public static let initialDetailCharacterLimit = 8_000

    public struct Snippet: Equatable, Sendable {
        public let text: String
        public let isTruncated: Bool

        public init(text: String, isTruncated: Bool) {
            self.text = text
            self.isTruncated = isTruncated
        }
    }

    public static func clippedText(from text: String, maxCharacters: Int) -> Snippet {
        guard maxCharacters > 0 else {
            return Snippet(text: "", isTruncated: !text.isEmpty)
        }

        var index = text.startIndex
        var count = 0
        while index < text.endIndex && count < maxCharacters {
            index = text.index(after: index)
            count += 1
        }

        return Snippet(
            text: String(text[..<index]),
            isTruncated: index < text.endIndex
        )
    }
}
