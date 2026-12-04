import Foundation

private enum TokenizerConfigurationError: Error, CustomStringConvertible {
    case invalid(String)
    var description: String { switch self { case .invalid(let text): return text } }
}

/// 固定E5单句编码契约；不实现通用tokenizer、pair或decode接口。
final class E5Tokenizer {
    private struct Piece { let id: Int; let score: Float }
    private let pieces: [Data: Piece]
    private let maxPieceBytes: Int
    private let unknownScore: Float
    private let normalizer: PrecompiledMap
    private let specials: [String: Int]
    private let specialRegex: NSRegularExpression
    let padID: Int

    init(folder: URL) throws {
        let data = try Data(contentsOf: folder.appendingPathComponent("tokenizer.json"))
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = json["model"] as? [String: Any], model["type"] as? String == "Unigram",
              model["unk_id"] as? Int == 3, model["byte_fallback"] as? Bool == false,
              let vocab = model["vocab"] as? [[Any]],
              let norm = json["normalizer"] as? [String: Any], norm["type"] as? String == "Precompiled",
              let charsmap = norm["precompiled_charsmap"] as? String,
              let pre = json["pre_tokenizer"] as? [String: Any], pre["type"] as? String == "Sequence",
              let pipeline = pre["pretokenizers"] as? [[String: Any]], pipeline.count == 2,
              pipeline[0]["type"] as? String == "WhitespaceSplit",
              pipeline[1]["type"] as? String == "Metaspace", pipeline[1]["replacement"] as? String == "▁",
              pipeline[1]["prepend_scheme"] as? String == "always",
              let added = json["added_tokens"] as? [[String: Any]],
              let post = json["post_processor"] as? [String: Any],
              let single = post["single"] as? [[String: Any]], single.count == 3,
              (single[0]["SpecialToken"] as? [String: Any])?["id"] as? String == "<s>",
              (single[1]["Sequence"] as? [String: Any])?["id"] as? String == "A",
              (single[2]["SpecialToken"] as? [String: Any])?["id"] as? String == "</s>" else {
            throw TokenizerConfigurationError.invalid("需要当前Python导出的E5有效tokenizer配置；不支持其他管线")
        }
        var table: [Data: Piece] = [:]
        table.reserveCapacity(vocab.count)
        var longest = 0
        var lowest: Float = .greatestFiniteMagnitude
        for (id, entry) in vocab.enumerated() {
            guard entry.count == 2, let token = entry[0] as? String, let number = entry[1] as? NSNumber,
                  number.floatValue.isFinite, !token.isEmpty else {
                throw TokenizerConfigurationError.invalid("Invalid Unigram vocabulary")
            }
            let bytes = Data(token.utf8)
            guard table.updateValue(Piece(id: id, score: number.floatValue), forKey: bytes) == nil else {
                throw TokenizerConfigurationError.invalid("Duplicate vocabulary bytes")
            }
            longest = max(longest, bytes.count)
            lowest = min(lowest, number.floatValue)
        }
        // Swift String相等会合并规范等价字符；词表键必须按UTF8字节区分。
        pieces = table
        maxPieceBytes = longest
        unknownScore = lowest-10
        normalizer = try PrecompiledMap(base64: charsmap)
        var specialIDs: [String: Int] = [:]
        for item in added {
            guard let content = item["content"] as? String, let id = item["id"] as? Int,
                  item["normalized"] as? Bool == false, item["lstrip"] as? Bool == false,
                  item["rstrip"] as? Bool == false, item["single_word"] as? Bool == false,
                  table[Data(content.utf8)]?.id == id else { throw TokenizerConfigurationError.invalid("Unsupported added token") }
            specialIDs[content] = id
        }
        guard specialIDs == ["<s>": 0, "<pad>": 1, "</s>": 2, "<unk>": 3, "<mask>": 250001] else {
            throw TokenizerConfigurationError.invalid("E5 special token IDs changed")
        }
        specials = specialIDs
        padID = 1
        specialRegex = try NSRegularExpression(pattern: specialIDs.keys.sorted { $0.count > $1.count }
            .map(NSRegularExpression.escapedPattern).joined(separator: "|"))
    }

    func encode(text: String, addSpecialTokens: Bool = true) -> [Int] {
        let source = text as NSString
        var result = addSpecialTokens ? [0] : []
        var start = 0
        // Added tokens在正规化前识别，避免把全角＜ｍａｓｋ＞错误地当成特殊token。
        for match in specialRegex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            result += encodeOrdinary(source.substring(with: NSRange(location: start, length: match.range.location-start)))
            result.append(specials[source.substring(with: match.range)]!)
            start = NSMaxRange(match.range)
        }
        result += encodeOrdinary(source.substring(from: start))
        if addSpecialTokens { result.append(2) }
        return result
    }

    private func encodeOrdinary(_ text: String) -> [Int] {
        let normalized = normalizer.normalize(text)
        return normalized.unicodeScalars.split(whereSeparator: Self.isWhitespace).flatMap { word in
            let string = String(String.UnicodeScalarView(word))
            return unigram(string.unicodeScalars.first?.value == 0x2581 ? string : "▁" + string)
        }
    }

    // Unicode White_Space，与Rust WhitespaceSplit一致，不使用额外的零宽字符清理。
    private static func isWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 9...13, 0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000: return true
        default: return false
        }
    }

    private func unigram(_ word: String) -> [Int] {
        let bytes = Array(word.utf8)
        var offsets = [0]
        for scalar in word.unicodeScalars { offsets.append(offsets.last! + scalar.utf8.count) }
        let n = offsets.count-1
        var scores = Array(repeating: -Float.infinity, count: n+1)
        var previous = Array(repeating: 0, count: n+1)
        var ids = Array(repeating: 3, count: n+1)
        scores[0] = 0
        for begin in 0..<n {
            var hasSingle = false
            for end in (begin+1)...n {
                if offsets[end]-offsets[begin] > maxPieceBytes { break }
                guard let piece = pieces[Data(bytes[offsets[begin]..<offsets[end]])] else { continue }
                if end == begin+1 { hasSingle = true }
                let candidate = scores[begin] + piece.score
                if candidate > scores[end] {
                    scores[end] = candidate; previous[end] = begin; ids[end] = piece.id
                }
            }
            if !hasSingle, scores[begin]+unknownScore > scores[begin+1] {
                scores[begin+1] = scores[begin]+unknownScore; previous[begin+1] = begin; ids[begin+1] = 3
            }
        }
        var reversed: [Int] = []
        var position = n
        while position > 0 { reversed.append(ids[position]); position = previous[position] }
        var result: [Int] = []
        for id in reversed.reversed() where id != 3 || result.last != 3 { result.append(id) }
        return result
    }
}

/// SentencePiece Darts字符映射。算法来源：HF spm_precompiled，Apache-2.0；见THIRD-PARTY.md。
private struct PrecompiledMap {
    private let units: [UInt32]
    private let replacements: [UInt8]

    init(base64: String) throws {
        guard let data = Data(base64Encoded: base64), data.count >= 4 else { throw TokenizerConfigurationError.invalid("Invalid charsmap") }
        let bytes = Array(data)
        func uint32(_ at: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(bytes[at+$1]) << ($1*8) } }
        let size = Int(uint32(0))
        guard size > 0, size % 4 == 0, size <= bytes.count-4 else { throw TokenizerConfigurationError.invalid("Invalid trie size") }
        units = stride(from: 4, to: 4+size, by: 4).map(uint32)
        replacements = Array(bytes[(4+size)...])
    }

    private func transform(_ text: String) -> String? {
        func offset(_ unit: UInt32) -> Int { Int((unit >> 10) << ((unit & (1 << 9)) >> 6)) }
        var position = offset(units[0])
        for byte in text.utf8 {
            if byte == 0 { break }
            position ^= Int(byte)
            guard units.indices.contains(position) else { return nil }
            let unit = units[position]
            guard unit & ((1 << 31) | 0xFF) == UInt32(byte) else { return nil }
            position ^= offset(unit)
            if (unit >> 8) & 1 != 0 {
                guard units.indices.contains(position) else { return nil }
                let begin = Int(units[position] & ((1 << 31)-1))
                guard replacements.indices.contains(begin) else { return nil }
                var end = begin
                while end < replacements.count, replacements[end] != 0 { end += 1 }
                return String(bytes: replacements[begin..<end], encoding: .utf8)
            }
        }
        return nil
    }

    func normalize(_ text: String) -> String {
        var output = ""
        for grapheme in text {
            let part = String(grapheme)
            if part.utf8.count < 6, let replacement = transform(part) {
                output += replacement
            } else {
                for scalar in part.unicodeScalars {
                    let part = String(scalar)
                    output += transform(part) ?? part
                }
            }
        }
        return output
    }
}
