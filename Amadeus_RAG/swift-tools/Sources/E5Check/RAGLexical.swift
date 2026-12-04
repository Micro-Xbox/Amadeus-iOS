import Foundation

/// Python基线的中文双字词/英文词BM25；与E5模型分词是两条独立路径。
struct RAGLexical {
    private struct Field {
        let weight: Double
        let counts: [[String: Int]]
        let lengths: [Int]
        let average: Double
        let frequencies: [String: Int]
    }
    private let fields: [Field]
    private let count: Int

    static func fold(_ text: String) -> String {
        text.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }
    static func normalized(_ text: String) -> String { fold(text.precomposedStringWithCompatibilityMapping) }

    static func terms(_ text: String) -> [String] {
        var text = normalized(text).replacingOccurrences(of: "岡部", with: "冈部", options: .literal)
            .replacingOccurrences(of: "中鉢", with: "中钵", options: .literal)
        for (old, new) in [("妈妈", "母亲"), ("爸爸", "父亲"), ("没有见过", "没见"), ("没见过", "没见"), ("国外", "出国")] {
            text = text.replacingOccurrences(of: old, with: new, options: .literal)
        }
        let source = text as NSString
        let english = try! NSRegularExpression(pattern: "[a-z0-9@]+")
        let chinese = try! NSRegularExpression(pattern: "[\\u3400-\\u9fff]+")
        let range = NSRange(location: 0, length: source.length)
        var tokens = english.matches(in: text, range: range).map { source.substring(with: $0.range) }
        for match in chinese.matches(in: text, range: range) {
            let scalars = Array(source.substring(with: match.range).unicodeScalars)
            if scalars.count == 1 { tokens.append(String(scalars[0])) }
            else { for i in 0..<(scalars.count-1) { tokens.append(String(scalars[i]) + String(scalars[i+1])) } }
        }
        return tokens
    }

    init(chunks: [RAGChunk]) {
        count = chunks.count
        fields = [(2.0, chunks.map(\.claim)), (1.0, chunks.map(\.evidence))].map { weight, texts in
            let counts = texts.map { text in Dictionary(Self.terms(text).map { ($0, 1) }, uniquingKeysWith: +) }
            let lengths = counts.map { $0.values.reduce(0, +) }
            var frequencies: [String: Int] = [:]
            for counts in counts { for term in counts.keys { frequencies[term, default: 0] += 1 } }
            return Field(weight: weight, counts: counts, lengths: lengths,
                         average: max(1, Double(lengths.reduce(0, +))/Double(chunks.count)), frequencies: frequencies)
        }
    }

    func scores(_ question: String) -> [Float] {
        var scores = Array(repeating: Float(0), count: count)
        // 固定求和顺序，避免Swift Set随机种子影响舍入；Python对照容许Float32微小误差。
        let query = Set(Self.terms(question)).sorted()
        for field in fields {
            for term in query {
                guard let df = field.frequencies[term], df > 0 else { continue }
                let idf = log(1 + (Double(count-df)+0.5)/(Double(df)+0.5))
                for i in 0..<count {
                    guard let tf = field.counts[i][term], tf > 0 else { continue }
                    let f = Double(tf)
                    scores[i] += Float(field.weight * idf * f * 2.2 / (f + 1.2*(0.25+0.75*Double(field.lengths[i])/field.average)))
                }
            }
        }
        return scores
    }

    static func termMatches(_ question: String, _ term: String) -> Bool {
        guard !term.isEmpty else { return false }
        let q = normalized(question), t = normalized(term)
        if t.unicodeScalars.contains(where: { (0x3040...0x30FF).contains($0.value) || (0x3400...0x9FFF).contains($0.value) }) {
            return q.range(of: t, options: .literal) != nil
        }
        let pattern = "(?<![a-z0-9])" + NSRegularExpression.escapedPattern(for: t) + "(?![a-z0-9])"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        return regex.firstMatch(in: q, range: NSRange(location: 0, length: (q as NSString).length)) != nil
    }
}
