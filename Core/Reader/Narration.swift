import Foundation
import CryptoKit

struct SpeechBookmark: Codable, Equatable {
    let chapter: Int
    let digest: Data
    var offset: Int

    init(chapter: Int, text: String, offset: Int = 0) {
        self.chapter = chapter
        self.digest = Data(SHA256.hash(data: Data(text.utf8)))
        self.offset = offset
    }

    func verifiedOffset(in text: String, chapter: Int) -> Int? {
        guard self.chapter == chapter, (0..<text.utf16.count).contains(offset),
            digest == Data(SHA256.hash(data: Data(text.utf8))),
            String.Index(text.utf16.index(text.utf16.startIndex, offsetBy: offset), within: text) != nil
        else { return nil }
        return offset
    }
}

struct Narration {
    let text: String
    let ranges: [NSRange]
    private(set) var index: Int
    private let paragraphs: [Int]

    init?(_ text: String, offset: Int = 0, selection: NSRange? = nil) {
        var lines = [NSRange]()
        var starts = [Int]()
        let bounds = NSRange(text.startIndex..., in: text)
        let segment = selection ?? bounds
        guard segment.location >= 0, segment.length > 0,
            segment.location <= bounds.length - segment.length,
            let extent = Range(segment, in: text)
        else { return nil }
        text.enumerateSubstrings(in: extent, options: .byParagraphs) { _, p, _, _ in
            let start = lines.count
            text.enumerateSubstrings(in: p, options: .bySentences) { value, r, _, _ in
                guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return
                }
                let clipped = NSIntersectionRange(NSRange(r, in: text), segment)
                if clipped.length > 0 {
                    starts.append(start)
                    lines.append(clipped)
                }
            }
        }
        guard !lines.isEmpty else { return nil }
        self.text = text
        ranges = lines
        paragraphs = starts
        index = selection == nil ? lines.firstIndex { NSMaxRange($0) > offset } ?? lines.count - 1 : 0
    }

    var range: NSRange { ranges[index] }
    var sentence: String { (text as NSString).substring(with: range) }

    func paragraph(_ step: Int) -> Int? {
        let start = paragraphs[index]
        if step < 0 { return start > 0 ? paragraphs[start - 1] : nil }
        return paragraphs[(index + 1)...].first { $0 > start }
    }

    mutating func seek(_ target: Int) -> Bool {
        guard ranges.indices.contains(target) else { return false }
        index = target
        return true
    }
}

struct Prosody: Codable, Equatable {
    var rate = 1.0
    var pitch = 1.0
    var gap = 0.2
    var automatic = false
    var emphasis = 0.5
    var voice = ""
    enum Style: String, Codable, CaseIterable {
        case plain, calm, lively, story
        var name: String {
            switch self {
            case .plain: return tr("平实")
            case .calm: return tr("沉稳")
            case .lively: return tr("轻快")
            case .story: return tr("讲述")
            }
        }
    }
    var style: Style?

    func phrases(_ text: String) -> [NSRange] {
        let full = NSRange(text.startIndex..., in: text)
        guard automatic else { return [full] }
        var ranges = [NSRange]()
        var start = text.startIndex
        for i in text.indices where "、，,；;：:—…".contains(text[i]) {
            let next = text.index(after: i)
            guard next < text.endIndex, text[next] != text[i],
                  !text[next...].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            ranges.append(NSRange(start..<next, in: text))
            start = next
            if ranges.count == 3 { break }
        }
        ranges.append(NSRange(start..<text.endIndex, in: text))
        return ranges
    }

    func innerPause(after phrase: String) -> Double {
        guard automatic, let last = phrase.last else { return 0 }
        let seconds: Double
        switch last {
        case "、": seconds = 0.06
        case "，", ",": seconds = 0.09
        case "；", ";", "：", ":": seconds = 0.12
        default: seconds = 0.16
        }
        return min(0.16, seconds / max(0.5, rate))
    }


    func adjusted(_ sentence: String) -> Self {
        var result = self
        switch style ?? .plain {
        case .plain: break
        case .calm:
            result.rate *= 0.92
            result.pitch *= 0.94
            result.gap *= 1.5
        case .lively:
            result.rate *= 1.1
            result.pitch *= 1.06
            result.gap *= 1.2
        case .story:
            result.rate *= 0.96
            result.pitch *= 1.1
            result.gap *= 1.9
        }
        if automatic {
            if sentence.count > 44 { result.rate *= 0.96 }
            if sentence.count <= 6 { result.gap += 0.04 }
            if sentence.contains("……") || sentence.contains("——") { result.gap += 0.14 }
            if emphasis > 0, sentence.range(of: #"([一-龥])\1"#, options: .regularExpression) != nil {
                result.pitch += emphasis * 0.05
            }
            let punctuation = sentence.trimmingCharacters(in: .whitespacesAndNewlines).last
            if let punctuation, "?!？！".contains(punctuation) {
                result.pitch *= 1 + emphasis * 0.18
                result.gap += emphasis * 0.25
            } else if let punctuation, "…:：".contains(punctuation) {
                result.gap += emphasis * 0.4
            }
        }
        result.pitch = min(2, max(0.5, result.pitch))
        result.rate = min(2, max(0.5, result.rate))
        result.gap = min(1.2, max(0, result.gap))
        return result
    }
}
