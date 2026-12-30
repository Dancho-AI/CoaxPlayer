import Foundation

/// 録画に合わせて保存する実況コメント（`<録画のベース名>.jk.json`）。
///
/// 形（version 1）:
/// ```
/// {"channel":1,"delayMs":0,"recordedAt":"2026-12-30T12:00:00.000+09:00","recording":"….ts","version":1,
///  "comments":[
///   {"t":1234,"text":"…","user":"…","color":"#ffeaea","pos":"naka","size":"medium","date":1798599600123},
///   …
///  ],"endedAt":"…","count":123}
/// ```
/// - t は録画を始めてからの経過ミリ秒で、コメントを出す時刻（投稿された時刻 + 遅れの調整 − 録画を始めた時刻）
/// - date は投稿された時刻（UNIX ミリ秒）。user は NX-Jikkyo の user_id
/// - gaps は受信が途切れてつなぎ直したところ（t は気づいた時刻の経過ミリ秒、reason は理由）。無ければ書かない。
///   見張りが止まったとみなしたときは、その前のしきい値ぶん（既定 90 秒）も取りこぼしている見込みがある
/// - 長い録画でもメモリに溜めないよう、コメントは届くたびに 1 行ずつ書き足す。録画を止めたら `]` と endedAt・count を書いて閉じる。
///   アプリが落ちて閉じられなかったファイルは、読むときに `]}` を補って読む
enum JikkyoArchive {
    static let version = 1
    static let suffix = ".jk.json"

    /// 録画のファイル（.ts・.mp4）か、拡張子を除いたパスから、実況のファイルの場所
    static func url(forRecording url: URL) -> URL {
        URL(fileURLWithPath: url.deletingPathExtension().path + suffix)
    }

    static func url(forRecordingID id: String) -> URL {
        URL(fileURLWithPath: id + suffix)
    }

    static let dateFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = .current
        return f
    }()

    static func encode(_ comment: JikkyoComment, t: Int) -> [String: Any] {
        let c = comment.color
        let hex = String(format: "#%02x%02x%02x", Int((c.r * 255).rounded()), Int((c.g * 255).rounded()), Int((c.b * 255).rounded()))
        let pos = switch comment.position {
        case .naka: "naka"
        case .ue: "ue"
        case .shita: "shita"
        }
        let size = switch comment.size {
        case .medium: "medium"
        case .big: "big"
        case .small: "small"
        }
        return ["t": t, "text": comment.text, "user": comment.userID, "color": hex, "pos": pos, "size": size,
                "date": Int64((comment.postedAt.timeIntervalSince1970 * 1000).rounded())]
    }

    static func decode(_ object: [String: Any]) -> (t: Double, comment: JikkyoComment)? {
        guard let t = (object["t"] as? NSNumber)?.doubleValue, let text = object["text"] as? String, !text.isEmpty else { return nil }
        // 色・位置・大きさは mail と同じ語で書いているので、同じ読み方で読む
        let mail = JikkyoComment.parseMail([object["color"] as? String, object["pos"] as? String, object["size"] as? String]
            .compactMap { $0 }.joined(separator: " "))
        let date = (object["date"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) } ?? Date()
        return (t / 1000, JikkyoComment(postedAt: date, text: text, color: mail.color, position: mail.position,
                                         size: mail.size, userID: object["user"] as? String ?? ""))
    }

    struct Loaded {
        var channel: Int?
        var comments: [(t: Double, comment: JikkyoComment)]
        /// 閉じられていなかった（録画中に落ちた・録画中のファイル）
        var unterminated: Bool
    }

    /// 読む。閉じられていないファイルは `]}` を補って読む。コメントは t の順に並べる
    static func load(_ url: URL) -> Loaded? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        var unterminated = false
        var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if object == nil {
            var text = String(decoding: data, as: UTF8.self)
            while let last = text.last, last.isWhitespace || last == "," { text.removeLast() }
            text += "]}"
            object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
            unterminated = true
        }
        guard let object, let raw = object["comments"] as? [[String: Any]] else { return nil }
        let comments = raw.compactMap(decode).sorted { $0.t < $1.t }
        return Loaded(channel: object["channel"] as? Int, comments: comments, unterminated: unterminated)
    }
}

/// .jk.json を書く。書き込みは裏のキューで、届いたコメントを 1 件ずつ書き足す（メモリには溜めない）
final class JikkyoArchiveWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "coax.jikkyo.archive", qos: .utility)
    private var handle: FileHandle?
    /// キューの上でだけ触る
    private var written = 0

    init(url: URL, header: [String: Any]) throws {
        // ヘッダーの末尾の `}` を `,"comments":[` に替え、そのあとにコメントを書き足していく
        var text = String(decoding: try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys]), as: UTF8.self)
        guard !header.isEmpty, text.hasSuffix("}") else { throw CocoaError(.fileWriteUnknown) }
        text.removeLast()
        text += ",\"comments\":[\n"
        guard FileManager.default.createFile(atPath: url.path, contents: Data(text.utf8)) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        handle = try FileHandle(forWritingTo: url)
        try handle?.seekToEnd()
    }

    func append(_ object: [String: Any]) {
        queue.async { [self] in
            guard let handle, let data = try? JSONSerialization.data(withJSONObject: object) else { return }
            var line = Data((written == 0 ? "" : ",\n").utf8)
            line.append(data)
            try? handle.write(contentsOf: line)
            written += 1
        }
    }

    /// 閉じる。書き残しが無いよう、書き終わるまで待つ
    func finish(endedAt: Date, gaps: [[String: Any]] = []) {
        queue.sync {
            guard let handle else { return }
            var tail = "\n],\"endedAt\":\"\(JikkyoArchive.dateFormatter.string(from: endedAt))\",\"count\":\(written)"
            if !gaps.isEmpty, let data = try? JSONSerialization.data(withJSONObject: gaps, options: [.sortedKeys]) {
                tail += ",\"gaps\":" + String(decoding: data, as: UTF8.self)
            }
            tail += "}\n"
            try? handle.write(contentsOf: Data(tail.utf8))
            try? handle.close()
            self.handle = nil
        }
    }
}

/// 録画 1 本ぶんの実況の記録。表示用の接続が同じ jk を受けていればその受信を回してもらい、
/// そうでなければ（表示がオフ・別の jk）自分で裏の接続を張る。どちらに回すかは JikkyoModel が決める
@MainActor
final class JikkyoRecorder {
    let jk: Int
    let url: URL
    let startedAt: Date
    /// 遅れの調整（秒）。録画を始めたときの値を t に足しておく
    let delay: Double
    private let writer: JikkyoArchiveWriter
    private var ownClient: JikkyoClient?
    /// 同じコメントを二度書かない（つなぎ直したときの過去のコメント、接続を切り替えたときの重なり）
    private var recentKeys = Set<String>()
    private var recentOrder: [String] = []
    private(set) var count = 0
    /// 受信が途切れてつなぎ直したところ。閉じるときに gaps として書く
    private var gaps: [[String: Any]] = []

    var usesOwnConnection: Bool { ownClient != nil }

    init(jk: Int, recording: URL, delay: Double, startedAt: Date = Date()) throws {
        self.jk = jk
        self.url = JikkyoArchive.url(forRecording: recording)
        self.startedAt = startedAt
        self.delay = delay
        writer = try JikkyoArchiveWriter(url: url, header: [
            "version": JikkyoArchive.version, "channel": jk, "recording": recording.lastPathComponent,
            "recordedAt": JikkyoArchive.dateFormatter.string(from: startedAt), "delayMs": Int((delay * 1000).rounded()),
        ])
    }

    /// 届いたコメントを書く。録画を始める前に投稿されたもの（つないだときの過去のコメントなど）は書かない
    func record(_ comment: JikkyoComment) {
        let t = comment.postedAt.timeIntervalSince(startedAt) + delay
        guard comment.postedAt >= startedAt, t >= 0 else { return }
        let key = "\(comment.postedAt.timeIntervalSince1970)|\(comment.userID)|\(comment.text)"
        guard recentKeys.insert(key).inserted else { return }
        recentOrder.append(key)
        if recentOrder.count > 500 { recentKeys.remove(recentOrder.removeFirst()) }
        writer.append(JikkyoArchive.encode(comment, t: Int((t * 1000).rounded())))
        count += 1
    }

    /// 裏の接続を張る・切る
    func setOwnConnection(_ on: Bool) {
        if on, ownClient == nil {
            let client = JikkyoClient(label: "録画用")
            client.onEvent = { [weak self] event in
                guard let self else { return }
                switch event {
                case .comment(let comment, _): self.record(comment)
                case .connected: JikkyoModel.log("録画用: jk\(self.jk) の受信を開始")
                case .retrying(let reason, let seconds, let stalled):
                    JikkyoModel.log("録画用: jk\(self.jk) \(reason)。\(seconds) 秒後につなぎ直す")
                    self.noteGap(reason: reason, stalled: stalled, via: "裏の接続")
                default: break
                }
            }
            ownClient = client
            JikkyoModel.log("録画用: jk\(jk) へ裏の接続を張る")
            client.start(jk: jk)
        } else if !on, let client = ownClient {
            client.stop()
            ownClient = nil
            JikkyoModel.log("録画用: 裏の接続を切り、表示用の接続の受信を使う")
        }
    }

    /// 記録に使っている接続が途切れた。ログに残し、.jk.json の gaps に足す
    func noteGap(reason: String, stalled: Bool, via: String) {
        let t = Int((Date().timeIntervalSince(startedAt) * 1000).rounded())
        guard t >= 0 else { return }
        gaps.append(["t": t, "reason": reason, "stalled": stalled])
        JikkyoModel.log("録画用: \(url.lastPathComponent) の記録に欠けがありうる（\(via)、録画から \(t / 1000) 秒、\(reason)）")
    }

    func finish() {
        if let client = ownClient {
            client.stop()
            ownClient = nil
            JikkyoModel.log("録画用: 裏の接続を切る")
        }
        writer.finish(endedAt: Date(), gaps: gaps)
        JikkyoModel.log("録画用: \(url.lastPathComponent) に \(count) 件を保存" + (gaps.isEmpty ? "" : "（途切れ \(gaps.count) 回）"))
    }
}

/// 録画の再生中に、.jk.json のコメントを再生位置に合わせて流す。
/// 時刻は再生位置（秒）で、0.25 秒ごとに mpv の time-pos に合わせ直し、その間は経過時間で補う（一時停止中は止める）
@MainActor
final class JikkyoReplay: ObservableObject {
    /// 再生バーのトグル。ライブの実況のトグルとは別に保存する。選んでいなければオン
    @Published var enabled = UserDefaults.standard.object(forKey: "jikkyoReplayEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "jikkyoReplayEnabled")
            restart(at: now())
        }
    }
    /// 再生している録画に .jk.json があり、読めた
    @Published private(set) var available = false
    @Published private(set) var count = 0
    /// 描き直しを起こす・止めるのに使う
    @Published private(set) var revision = 0

    let stage = CommentStage()
    /// 出さないコメント（NG ワード）
    var isHidden: (String) -> Bool = { _ in false }

    private var comments: [(t: Double, comment: JikkyoComment)] = []
    /// 次に出すコメント
    private var cursor = 0
    private var basePosition = 0.0
    private var baseUptime = 0.0
    private var paused = false
    /// シークした直後は、mpv の time-pos がまだ前の位置のことがあるので、移った先に届くまで合わせ直さない
    private var seekTarget: Double?
    private var seekGuardUntil = 0.0
    private var lastIdle = true
    private var generation = 0
    private static let queue = DispatchQueue(label: "coax.jikkyo.replay", qos: .userInitiated)

    init() {
        stage.clock = { [weak self] in self?.now() ?? 0 }
    }

    /// 今の再生位置（秒）
    func now() -> Double {
        paused ? basePosition : basePosition + (CommentStage.now() - baseUptime)
    }

    func load(_ url: URL) {
        unload()
        generation += 1
        let current = generation
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        Self.queue.async {
            let loaded = JikkyoArchive.load(url)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard current == self.generation, let loaded else { return }
                    self.comments = loaded.comments
                    self.count = loaded.comments.count
                    self.available = true
                    self.restart(at: self.now())
                    JikkyoModel.log("再生: \(url.lastPathComponent) から \(loaded.comments.count) 件"
                        + (loaded.unterminated ? "（閉じられていないファイル）" : ""))
                }
            }
        }
    }

    func unload() {
        generation += 1
        comments = []
        count = 0
        available = false
        cursor = 0
        basePosition = 0
        baseUptime = CommentStage.now()
        paused = false
        seekTarget = nil
        stage.frozen = false
        stage.clear()
        revision += 1
    }

    /// 0.25 秒ごとに再生位置を渡す
    func tick(position: Double?, paused isPaused: Bool) {
        guard available else { return }
        if isPaused != paused { setPaused(isPaused, position: position) }
        if let position {
            if let target = seekTarget {
                if abs(position - target) < 1.5 || CommentStage.now() > seekGuardUntil {
                    seekTarget = nil
                    rebase(position)
                }
            } else {
                let drift = position - now()
                if abs(drift) > 1.5 {
                    // 思っていない飛び（キー操作のシークなど）
                    restart(at: position)
                } else if abs(drift) > 0.1 {
                    rebase(position)
                }
            }
        }
        feed()
    }

    func setPaused(_ isPaused: Bool, position: Double?) {
        let at = position ?? now()
        paused = isPaused
        rebase(at)
        stage.frozen = isPaused
        revision += 1
    }

    /// シークした。移った先から出し直す（それより前のコメントは出さない）
    func seek(to position: Double) {
        guard available else { return }
        restart(at: position)
        seekTarget = position
        seekGuardUntil = CommentStage.now() + 2
    }

    private func rebase(_ position: Double) {
        basePosition = position
        baseUptime = CommentStage.now()
    }

    private func restart(at position: Double) {
        rebase(position)
        stage.clear()
        cursor = Self.lowerBound(comments, position)
        feed()
        revision += 1
    }

    /// これから 1 秒のうちに出すコメントを、出す時刻（再生位置）で積む
    private func feed() {
        let horizon = now() + 1
        while cursor < comments.count, comments[cursor].t <= horizon {
            let item = comments[cursor]
            cursor += 1
            guard enabled, !isHidden(item.comment.text) else { continue }
            stage.enqueue(item.comment, at: item.t)
        }
        let idle = stage.frozen || stage.isIdle(at: now())
        if idle != lastIdle {
            lastIdle = idle
            revision += 1
        }
    }

    private static func lowerBound(_ comments: [(t: Double, comment: JikkyoComment)], _ t: Double) -> Int {
        var low = 0, high = comments.count
        while low < high {
            let mid = (low + high) / 2
            if comments[mid].t < t { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// 再生バーのトグルのヘルプ
    var label: String {
        guard available else { return "実況（この録画には実況のコメントが保存されていません）" }
        return enabled ? "実況: オン（保存した \(count) 件を再生位置に合わせて流す。押すとオフ）" : "実況: オフ（押すとオン）"
    }
}
