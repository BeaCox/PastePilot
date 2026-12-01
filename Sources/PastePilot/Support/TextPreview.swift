import Foundation
import PastePilotCore

enum TextPreview {
    static let summaryCharacterLimit = 240
    static let initialDetailCharacterLimit = TextClipping.initialDetailCharacterLimit
    static let detailLoadStep = 8_000
    static let maxInteractiveDetailCharacterLimit = 40_000
    static let detailCharacterLimit = initialDetailCharacterLimit
    static let countScanCharacterLimit = 100_000
    static let richTextPreviewByteLimit = 48_000
    static let jsonFormattingByteLimit = 32_000

    typealias Snippet = TextClipping.Snippet

    static func summary(
        for item: ClipboardItem,
        userPatterns: [UserSensitivePattern] = []
    ) -> String {
        if item.protectionState == .locked {
            return protectedSummary(for: item)
        }
        if let title = item.userTitle {
            return clippedText(from: title, maxCharacters: summaryCharacterLimit).text
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
        }

        let snippet = clippedText(from: item.content, maxCharacters: summaryCharacterLimit)
        let visibleText = item.containsSensitiveData
            ? ContentAnalyzer.redacted(snippet.text, userPatterns: userPatterns)
            : snippet.text
        return visibleText
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    static func protectedSummary(for item: ClipboardItem) -> String {
        let visibleLabel = [
            item.userTitle,
            item.userNote,
        ].compactMap { value in
            guard let value, !value.isEmpty else { return nil }
            return value
        }.first ?? "Protected item".localized

        return clippedText(
            from: visibleLabel,
            maxCharacters: summaryCharacterLimit
        ).text
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    static func detailSnippet(
        for item: ClipboardItem,
        revealsSensitiveContent: Bool,
        maxCharacters: Int = detailCharacterLimit,
        userPatterns: [UserSensitivePattern] = []
    ) -> Snippet {
        let snippet = clippedText(from: item.content, maxCharacters: maxCharacters)
        let isTruncated = snippet.isTruncated
            || (item.contentCharacterCount ?? snippet.text.count) > snippet.text.count
        guard item.requiresSensitiveContentReveal && !revealsSensitiveContent else {
            return Snippet(text: snippet.text, isTruncated: isTruncated)
        }
        return Snippet(
            text: ContentAnalyzer.redacted(
                snippet.text,
                userPatterns: userPatterns
            ),
            isTruncated: isTruncated
        )
    }

    static func nextDetailCharacterLimit(after currentLimit: Int) -> Int {
        min(currentLimit + detailLoadStep, maxInteractiveDetailCharacterLimit)
    }

    static func clippedText(from text: String, maxCharacters: Int) -> Snippet {
        TextClipping.clippedText(from: text, maxCharacters: maxCharacters)
    }

    static func shouldUsePlainTextFallback(forRichText item: ClipboardItem) -> Bool {
        guard item.kind == .richText else { return false }
        let rtfByteCount = item.richTextRTFBase64?.utf8.count
            ?? item.storedRichTextRTFByteCount
            ?? 0
        let htmlByteCount = item.richTextHTML?.utf8.count
            ?? item.storedRichTextHTMLByteCount
            ?? 0
        return item.content.utf8.count > richTextPreviewByteLimit
            || rtfByteCount > richTextPreviewByteLimit
            || htmlByteCount > richTextPreviewByteLimit
    }

    static func canFormatJSON(_ text: String) -> Bool {
        text.utf8.count <= jsonFormattingByteLimit
    }

    static func characterCountDescription(for text: String) -> String {
        let count = cappedCharacterCount(for: text)
        if count.isTruncated {
            return "%d+ characters".localized(count.value)
        }
        return "%d characters".localized(count.value)
    }

    static func characterCountDescription(for item: ClipboardItem) -> String {
        if let count = item.contentCharacterCount {
            return "%d characters".localized(count)
        }
        return characterCountDescription(for: item.content)
    }

    static func lineCountDescription(for text: String) -> String {
        var index = text.startIndex
        var scanned = 0
        var lines = 1

        while index < text.endIndex {
            if scanned == countScanCharacterLimit {
                return "%d+ lines".localized(lines)
            }
            if text[index].isNewline {
                lines += 1
            }
            index = text.index(after: index)
            scanned += 1
        }

        return "%d lines".localized(lines)
    }

    static func lineCountDescription(for item: ClipboardItem) -> String {
        if let count = item.contentLineCount {
            return "%d lines".localized(count)
        }
        return lineCountDescription(for: item.content)
    }

    private static func cappedCharacterCount(for text: String) -> (
        value: Int,
        isTruncated: Bool
    ) {
        var index = text.startIndex
        var count = 0

        while index < text.endIndex {
            if count == countScanCharacterLimit {
                return (count, true)
            }
            index = text.index(after: index)
            count += 1
        }

        return (count, false)
    }
}
