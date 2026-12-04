import Foundation
import GSVFrontendJA
import GSVRuntime

// BEGIN AmadeusHostPreNormalization
/// Host-specific Japanese pre-normalization rules for Amadeus/Steins;Gate proper nouns and domain
/// acronyms applied before delegating to ``GSVFrontendJA.JapaneseOpenJTalkFrontend``.
enum AmadeusHostTextNormalizer: Sendable {
    struct ProperNounKatakanaRule: Sendable, Equatable {
        let pattern: String
        let katakana: String
    }

    private struct CompiledAcronymRule: @unchecked Sendable {
        let regex: NSRegularExpression
        let katakana: String
    }

    /// 19 ordered longest-first character proper-noun Kanji rules covering Simplified Chinese,
    /// Japanese Shinjitai, and Traditional/Kyujitai variants that OpenJTalk otherwise drops or misreads.
    static let properNounKatakanaRules: [ProperNounKatakanaRule] = [
        // Full name: 牧 + (瀬/濑/瀨) + (紅/红) + 莉 + (栖/棲) (length 5)
        ProperNounKatakanaRule(pattern: "牧瀬紅莉栖", katakana: "マキセクリス"),
        ProperNounKatakanaRule(pattern: "牧濑红莉栖", katakana: "マキセクリス"),
        ProperNounKatakanaRule(pattern: "牧瀬红莉栖", katakana: "マキセクリス"),
        ProperNounKatakanaRule(pattern: "牧濑紅莉栖", katakana: "マキセクリス"),
        ProperNounKatakanaRule(pattern: "牧瀨紅莉栖", katakana: "マキセクリス"),
        ProperNounKatakanaRule(pattern: "牧瀨红莉栖", katakana: "マキセクリス"),
        ProperNounKatakanaRule(pattern: "牧瀬紅莉棲", katakana: "マキセクリス"),
        ProperNounKatakanaRule(pattern: "牧濑红莉棲", katakana: "マキセクリス"),
        ProperNounKatakanaRule(pattern: "牧瀬红莉棲", katakana: "マキセクリス"),
        ProperNounKatakanaRule(pattern: "牧濑紅莉棲", katakana: "マキセクリス"),
        ProperNounKatakanaRule(pattern: "牧瀨紅莉棲", katakana: "マキセクリス"),
        ProperNounKatakanaRule(pattern: "牧瀨红莉棲", katakana: "マキセクリス"),
        // Given name alone: (紅/红) + 莉 + (栖/棲) (length 3)
        ProperNounKatakanaRule(pattern: "紅莉栖", katakana: "クリス"),
        ProperNounKatakanaRule(pattern: "红莉栖", katakana: "クリス"),
        ProperNounKatakanaRule(pattern: "紅莉棲", katakana: "クリス"),
        ProperNounKatakanaRule(pattern: "红莉棲", katakana: "クリス"),
        // Surname alone: 牧 + (瀬/濑/瀨) (length 2)
        ProperNounKatakanaRule(pattern: "牧瀬", katakana: "マキセ"),
        ProperNounKatakanaRule(pattern: "牧濑", katakana: "マキセ"),
        ProperNounKatakanaRule(pattern: "牧瀨", katakana: "マキセ"),
    ]

    /// Longest-first Steins;Gate & Amadeus domain ASCII acronym entries applied on ASCII word boundaries
    /// prior to `GSVFrontendJA`'s generic tech-acronym prepass.
    static let domainAcronymEntries: [(pattern: String, katakana: String)] = [
        ("Steins;Gate", "シュタインズゲート"),
        ("Amadeus", "アマデウス"),
        ("IBN5100", "アイビーエヌ5100"),
        ("D-Mail", "ディーメール"),
        ("Kurisu", "クリス"),
        ("Steins", "シュタインズ"),
        ("Okabe", "オカベ"),
        ("CERN", "セルン"),
        ("Data", "データ"),
        ("Dメール", "ディーメール"),
        ("Gate", "ゲート"),
        ("SERN", "セルン"),
        ("Time", "タイム"),
        ("IBN", "アイビーエヌ"),
        ("Lab", "ラボ"),
        ("FG", "エフジー"),
    ]

    private static let compiledDomainAcronyms: [CompiledAcronymRule] = {
        let sorted = domainAcronymEntries.sorted { lhs, rhs in
            if lhs.pattern.count != rhs.pattern.count {
                return lhs.pattern.count > rhs.pattern.count
            }
            return lhs.pattern.lowercased() < rhs.pattern.lowercased()
        }
        return sorted.map { entry in
            let key = entry.pattern
            // Match GSVFrontendJA's class-specific ASCII boundaries so digit-adjacent terms
            // like "Amadeus2", "Lab004", and "SERN300" match while "Laboratory" / "AmadeusX" do not.
            let left: String
            if let first = key.unicodeScalars.first {
                if isASCIILetter(first) {
                    left = "(?<![A-Za-z])"
                } else if isASCIIDigit(first) {
                    left = "(?<![0-9])"
                } else {
                    left = ""
                }
            } else {
                left = ""
            }
            let right: String
            if let last = key.unicodeScalars.last {
                if isASCIILetter(last) {
                    right = "(?![A-Za-z])"
                } else if isASCIIDigit(last) {
                    right = "(?![0-9])"
                } else {
                    right = ""
                }
            } else {
                right = ""
            }
            let escaped = NSRegularExpression.escapedPattern(for: key)
            let regex = try! NSRegularExpression(
                pattern: "\(left)\(escaped)\(right)",
                options: [.caseInsensitive]
            )
            return CompiledAcronymRule(regex: regex, katakana: entry.katakana)
        }
    }()

    private static func isASCIILetter(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A)
    }

    private static func isASCIIDigit(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return v >= 0x30 && v <= 0x39
    }

    /// Normalize proper-noun Kanji variants (longest-first) and Steins;Gate/Amadeus ASCII domain
    /// acronyms (longest-first on ASCII alphanumeric word boundaries) into Katakana.
    static func applyHostPreNormalization(_ text: String) -> String {
        var result = normalizeProperNounKanjiToKatakana(text)
        for rule in compiledDomainAcronyms {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            let template = NSRegularExpression.escapedTemplate(for: rule.katakana)
            result = rule.regex.stringByReplacingMatches(in: result, range: range, withTemplate: template)
        }
        return result
    }

    static func normalizeProperNounKanjiToKatakana(_ text: String) -> String {
        guard text.contains("牧") || text.contains("紅") || text.contains("红") else {
            return text
        }
        var result = text
        for rule in properNounKatakanaRules {
            if result.contains(rule.pattern) {
                result = result.replacingOccurrences(of: rule.pattern, with: rule.katakana)
            }
        }
        return result
    }
}
// END AmadeusHostPreNormalization

/// Host Japanese frontend wrapping ``GSVFrontendJA.JapaneseOpenJTalkFrontend`` with Amadeus-specific
/// character proper-noun and Steins;Gate domain acronym pre-normalization.
final class AmadeusJapaneseFrontend: TextFrontend, Sendable {
    var frontendID: String { base.frontendID }
    var symbolSet: String { base.symbolSet }
    let maxTargetPhones: Int

    private let base: JapaneseOpenJTalkFrontend

    init(
        dictionaryURL: URL,
        userDictionaryURL: URL? = nil,
        maxTargetPhones: Int,
        asciiPrepass: Bool = true
    ) throws {
        let safeMax = max(1, maxTargetPhones)
        self.maxTargetPhones = safeMax
        self.base = try JapaneseOpenJTalkFrontend(
            dictionaryURL: dictionaryURL,
            userDictionaryURL: userDictionaryURL,
            maxTargetPhones: safeMax,
            asciiPrepass: asciiPrepass
        )
    }

    static func applyHostPreNormalization(_ text: String) -> String {
        AmadeusHostTextNormalizer.applyHostPreNormalization(text)
    }

    func process(text: String) throws -> [FrontendSegment] {
        let preNormalized = Self.applyHostPreNormalization(text)
        return try base.process(text: preNormalized)
    }
}
