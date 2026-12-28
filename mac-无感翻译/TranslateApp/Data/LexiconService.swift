import Foundation

/// 本地词典：音标（CMUdict，BSD 式许可）+ 词性（Princeton WordNet，可商用带声明）。
/// 数据文件 Resources/lexicon.tsv（word \t IPA \t POS codes n/v/a/r），许可文本同目录。
/// 缺失隐藏不编造：查不到返回 nil；词形回退（复数/过去式等）只给词性、不冒充原词音标。
final class LexiconService {
    static let shared = LexiconService()

    struct Entry: Equatable {
        var ipa: String?          // 不含斜杠，展示时加 / /
        var pos: [String]         // ["n.", "v."] 等
        var displayLine: String? {
            var parts: [String] = []
            if let ipa, !ipa.isEmpty { parts.append("/\(ipa)/") }
            if !pos.isEmpty { parts.append(pos.joined(separator: " / ")) }
            return parts.isEmpty ? nil : parts.joined(separator: "  ·  ")
        }
    }

    private var table: [String: Entry]?
    private var cache: [String: Entry?] = [:]
    private let lock = NSLock()
    private let injected: [String: Entry]?

    init(injected: [String: Entry]? = nil) { self.injected = injected }

    /// 仅单个英文词（可含内部连字符/撇号）才查；短语/句子/中文返回 nil（隐藏行）。
    static func normalizedWord(_ text: String) -> String? {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        t = t.trimmingCharacters(in: CharacterSet(charactersIn: "\"“”‘’()[]{}<>.,;:!?"))
        guard !t.isEmpty, !t.contains(where: { $0.isWhitespace }) else { return nil }
        let lower = t.lowercased()
        guard lower.allSatisfy({ ($0.isLetter && $0.isASCII) || $0 == "-" || $0 == "'" }),
              lower.contains(where: { $0.isLetter }) else { return nil }
        return lower
    }

    func entry(for text: String) -> Entry? {
        guard let word = Self.normalizedWord(text) else { return nil }
        lock.lock(); defer { lock.unlock() }
        if let hit = cache[word] { return hit }
        let result = lookup(word)
        if cache.count > 512 { cache.removeAll() }
        cache[word] = result
        return result
    }

    func displayLine(for text: String) -> String? { entry(for: text)?.displayLine }

    private func lookup(_ word: String) -> Entry? {
        let dict = load()
        if let e = dict[word], e.displayLine != nil { return e }
        // 词形回退只补词性：brakes→brake 的 n./v.，音标不沿用（读音已变）
        for base in Self.baseForms(word) {
            if let e = dict[base], !e.pos.isEmpty {
                return Entry(ipa: dict[word]?.ipa, pos: e.pos)
            }
        }
        if let e = dict[word] { return e.displayLine == nil ? nil : e }
        return nil
    }

    static func baseForms(_ w: String) -> [String] {
        var out: [String] = []
        func add(_ s: String) { if s.count >= 2, s != w, !out.contains(s) { out.append(s) } }
        if w.hasSuffix("ies") { add(String(w.dropLast(3)) + "y") }
        if w.hasSuffix("es") { add(String(w.dropLast(2))) }
        if w.hasSuffix("s"), !w.hasSuffix("ss") { add(String(w.dropLast())) }
        if w.hasSuffix("ied") { add(String(w.dropLast(3)) + "y") }
        if w.hasSuffix("ed") {
            add(String(w.dropLast(2))); add(String(w.dropLast()))
            let stem = String(w.dropLast(2))
            if stem.count >= 2, stem.last == stem.dropLast().last { add(String(stem.dropLast())) }
        }
        if w.hasSuffix("ing") {
            let stem = String(w.dropLast(3))
            add(stem); add(stem + "e")
            if stem.count >= 2, stem.last == stem.dropLast().last { add(String(stem.dropLast())) }
        }
        if w.hasSuffix("iest") { add(String(w.dropLast(4)) + "y") }
        if w.hasSuffix("ier") { add(String(w.dropLast(3)) + "y") }
        if w.hasSuffix("est") { add(String(w.dropLast(3))) }
        if w.hasSuffix("er") { add(String(w.dropLast(2))) }
        if w.hasSuffix("ly") { add(String(w.dropLast(2))) }
        return out
    }

    private func load() -> [String: Entry] {
        if let table { return table }
        if let injected { table = injected; return injected }
        var dict: [String: Entry] = [:]
        dict.reserveCapacity(180_000)
        if let url = Bundle.main.url(forResource: "lexicon", withExtension: "tsv"),
           let text = try? String(contentsOf: url, encoding: .utf8) {
            dict = Self.parse(text)
        }
        table = dict
        return dict
    }

    static func parse(_ text: String) -> [String: Entry] {
        var dict: [String: Entry] = [:]
        for line in text.split(separator: "\n") {
            if line.hasPrefix("#") { continue }
            let cols = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard cols.count == 3 else { continue }
            let pos = cols[2].compactMap { c -> String? in
                switch c {
                case "n": return "n."
                case "v": return "v."
                case "a": return "adj."
                case "r": return "adv."
                default: return nil
                }
            }
            dict[String(cols[0])] = Entry(ipa: cols[1].isEmpty ? nil : String(cols[1]), pos: pos)
        }
        return dict
    }
}
