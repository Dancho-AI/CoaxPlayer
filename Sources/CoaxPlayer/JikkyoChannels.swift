import Foundation

/// 局 → ニコニコ実況のチャンネル（jk1 など）の対応。実況は関東の放送が基準なので、キー局の番号に寄せる。
/// 既定の表はコードに持ち、設定の「対応の上書き」で足したり替えたりできる（地方の系列局をキー局へ割り当てるなど）
enum JikkyoChannels {
    /// 局名（NFKC で半角にそろえ、空白を除いたもの）に含まれる語 → jk の番号。上から順に見る
    static let byName: [(String, Int)] = [
        ("NHK総合", 1), ("NHKG", 1),
        ("NHKEテレ", 2), ("Eテレ", 2), ("NHK教育", 2),
        ("日テレ", 4), ("日本テレビ", 4),
        ("テレビ朝日", 5), ("テレ朝", 5),
        ("TBS", 6),
        ("テレ東", 7), ("テレビ東京", 7),
        ("フジテレビ", 8),
        ("TOKYOMX", 9), ("MX", 9),
        ("テレ玉", 10), ("テレビ埼玉", 10),
        ("tvk", 11), ("テレビ神奈川", 11),
        ("チバテレ", 12), ("千葉テレビ", 12),
    ]

    /// 関東の広域局と TOKYO MX のサービス ID（最初のサービス）→ jk。局名で決まらないときに使う
    static let byServiceID: [Int: Int] = [
        1024: 1, 1032: 2, 1040: 4, 1048: 6, 1056: 8, 1064: 5, 1072: 7, 23608: 9,
    ]

    /// 比べるための形。全角の英数字を半角にし、空白を除き、英字は小文字にする
    static func normalize(_ s: String) -> String {
        s.precomposedStringWithCompatibilityMapping
            .filter { !$0.isWhitespace }
            .lowercased()
    }

    /// 「キー = jk番号」を 1 行に 1 つ。キーは物理チャンネル（27 など）か、局名に含まれる語。jk は「jk1」でも「1」でもよい。
    /// # で始まる行と、形の合わない行は無視する
    static func parseOverrides(_ text: String) -> [(key: String, jk: Int)] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let line = line.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), let eq = line.firstIndex(where: { $0 == "=" || $0 == "＝" }) else { return nil }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            var value = normalize(String(line[line.index(after: eq)...]))
            if value.hasPrefix("jk") { value.removeFirst(2) }
            guard !key.isEmpty, let jk = Int(value), jk > 0 else { return nil }
            return (key, jk)
        }
    }

    /// その局の jk の番号。対応が無ければ nil
    static func jk(for channel: Channel, overrides: String) -> Int? {
        let name = normalize(channel.name)
        for (key, jk) in parseOverrides(overrides) {
            if key == channel.channel || name.contains(normalize(key)) { return jk }
        }
        if let jk = byName.first(where: { name.contains(normalize($0.0)) })?.1 { return jk }
        return channel.serviceID.flatMap { byServiceID[$0] }
    }
}
