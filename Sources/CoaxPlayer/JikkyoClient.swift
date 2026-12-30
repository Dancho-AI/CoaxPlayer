import Foundation

/// NX-Jikkyo（https://nx-jikkyo.tsukumijima.net、tsukumijima/NX-Jikkyo）からコメントを受け取る。受信だけで、投稿はしない。
///
/// 流れ（NX-Jikkyo の server/app/routers/websocket.py と、KonomiTV の LiveCommentManager.ts に合わせた）:
/// 1. 視聴セッションの WebSocket `wss://nx-jikkyo.tsukumijima.net/api/v1/channels/jkN/ws/watch` につなぎ、
///    `{"type":"startWatching","data":{"reconnect":false}}` を送る
/// 2. `seat`（keepIntervalSec）、`room`（messageServer.uri・threadId・yourPostKey）が来る。
///    `ping` には `pong` を返し、keepIntervalSec ごとに `keepSeat` を送る。`disconnect` が来たらつなぎ直す
/// 3. room の messageServer.uri（コメントの WebSocket、サブプロトコルなし）につなぎ、旧ニコ生と同じ
///    `[{"ping":{"content":"rs:0"}},{"ping":{"content":"ps:0"}},{"thread":{...,"res_from":-N}},{"ping":{"content":"pf:0"}},{"ping":{"content":"rf:0"}}]`
///    を送る。過去のコメント（res_from の分）が来たあと `rf:0` の ping が返り、そのあとが今のコメント
/// 4. コメントは `{"chat":{"thread","no","vpos","date","date_usec","mail","user_id","premium","anonymity","content"}}`
///
/// 無受信の見張り: コメントの WebSocket だけが、エラーも閉じる知らせも出さずに止まることがある（視聴の WebSocket の統計は届き続ける）。
/// そこで、ソケットごとに最後に受けた時刻を持ち、しきい値（既定 90 秒）を超えて何も来なければ、止まったとみなして張り直す。
/// コメントの少ない局でも誤って張り直さないよう、コメントのソケットへ heartbeat 秒（既定 30 秒）ごとに
/// `[{"ping":{"content":"keep:N"}}]` を送る（サーバーがそのまま返すので、生きていれば必ず何かが届く）。あわせて WebSocket の ping も打つ。
/// 統計のコメント数が増えているのに、しきい値を超えてコメントが 1 件も届かないときも張り直す
@MainActor
final class JikkyoClient {
    enum Event {
        case connecting
        /// コメントの WebSocket までつながった
        case connected
        case statistics(viewers: Int, comments: Int)
        /// 過去のコメント（backlog が true）か、今のコメント
        case comment(JikkyoComment, backlog: Bool)
        /// 切れた。seconds 秒後につなぎ直す。stalled は見張りが止まったとみなして張り直した
        case retrying(reason: String, seconds: Int, stalled: Bool)
    }

    /// 見張りの設定。環境変数で変えられる（試験用。既定は本番の値）
    enum Watchdog {
        /// これだけの秒数、ソケットから何も受けなければ止まったとみなす（COAXPLAYER_JIKKYO_STALL_SEC、既定 90、最小 5）
        static let stallSeconds = max(5, env("COAXPLAYER_JIKKYO_STALL_SEC") ?? 90)
        /// コメントのソケットへ ping を送る間隔（COAXPLAYER_JIKKYO_HEARTBEAT_SEC、既定 30、最小 5）
        static let heartbeatSeconds = max(5, env("COAXPLAYER_JIKKYO_HEARTBEAT_SEC") ?? 30)
        /// 試験用: つないでからこの秒数たったら、コメントのソケットから届くものを読み捨て、止まった状態をまねる。
        /// 1 つのクライアントにつき最初の 1 回だけ（COAXPLAYER_JIKKYO_SIMULATE_STALL_SEC、既定は無し）
        static let simulateStallAfter = env("COAXPLAYER_JIKKYO_SIMULATE_STALL_SEC")
        /// 見張りで続けて張り直すときの待ち（秒）。今のコメントが届けば最初に戻す
        static let waits = [2, 10, 30, 60]
        /// 統計のコメント数がこれだけ増えたのに届かなければ、止まったとみなす
        static let statsGrowth = 3

        private static func env(_ name: String) -> Int? {
            ProcessInfo.processInfo.environment[name].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        }
    }

    static let base = "wss://nx-jikkyo.tsukumijima.net/api/v1/channels"

    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpAdditionalHeaders = ["User-Agent": "CoaxPlayer"]
        return URLSession(configuration: config)
    }()
    private var task: Task<Void, Never>?
    /// 受け取る過去のコメントの数（受信の確かめ用。画面には出さない）
    var backlogCount = 10
    var onEvent: (Event) -> Void = { _ in }
    /// ログに出す役目（表示用・録画用）
    let label: String
    /// 止まった状態のまねを済ませた
    private var simulatedStall = false
    /// 見張りで続けて張り直した回数。今のコメントが届けば 0 に戻す
    private var stallStreak = 0

    init(label: String = "表示用") {
        self.label = label
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
        /// 見張りが止まったとみなした
        var stalled = false
        init(_ description: String, stalled: Bool = false) {
            self.description = description
            self.stalled = stalled
        }
    }

    /// 1 回のセッションの受信の様子。見張りが読む
    @MainActor
    private final class Liveness {
        var active = true
        var lastWatch = Date()
        /// コメントのソケットから最後に何か（コメント・ping の返り・thread）を受けた時刻。つなぐまでは nil
        var lastComment: Date?
        /// 最後に今のコメント（chat）を受けた時刻
        var lastChat: Date?
        /// 統計のコメント数の最新と、最後にコメントを受けたときの値
        var statsComments: Int?
        var statsAtChat: Int?
        /// 見張りが止まったとみなした理由
        var stall: String?
    }

    /// jkN へつなぐ。つないでいれば切ってからつなぎ直す。切れたら、間隔を広げながら（最大 60 秒）つなぎ直し続ける
    func start(jk: Int) {
        stop()
        task = Task { [weak self] in
            var backoff = 2
            while !Task.isCancelled {
                guard let self else { return }
                self.onEvent(.connecting)
                let began = Date()
                var reason: String
                var stalled = false
                do {
                    try await self.runSession(jk: jk)
                    reason = "切断されました"
                } catch {
                    reason = (error as? Failure)?.description ?? error.localizedDescription
                    stalled = (error as? Failure)?.stalled ?? false
                }
                if Task.isCancelled { return }
                // しばらくつながっていたら（番組の切れ目で切られたときなど）、間隔を最初に戻す
                if Date().timeIntervalSince(began) > 60 { backoff = 2 }
                var wait = backoff
                if stalled {
                    // 見張りの張り直しは、続くほど間を空ける（短い間に繰り返さない）
                    wait = Watchdog.waits[min(self.stallStreak, Watchdog.waits.count - 1)]
                    self.stallStreak += 1
                } else {
                    backoff = min(backoff * 2, 60)
                }
                self.onEvent(.retrying(reason: reason, seconds: wait, stalled: stalled))
                try? await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000_000)
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    private func runSession(jk: Int) async throws {
        guard let watchURL = URL(string: "\(Self.base)/jk\(jk)/ws/watch") else { throw Failure("URL が作れません") }
        let watch = session.webSocketTask(with: watchURL)
        let sockets = Sockets(watch)
        let live = Liveness()
        let watchdog = startWatchdog(jk: jk, live: live, sockets: sockets)
        // 受信の処理は別の Task で回し、ここでは「どれかが終わった・見張りが発動した・取り消された」の最初の 1 つを待つ。
        // URLSessionWebSocketTask の receive() は、ソケットを閉じても戻らないことがある（アプリの中で確かめた）。
        // 受信を待つ子が全部終わるのを待つと、セッションが終わらず、つなぎ直しも起きないため、残った子は待たずに置いていく
        let work = Task { @MainActor [weak self] in
            do {
                try await self?.runSockets(jk: jk, watch: watch, sockets: sockets, live: live)
                sockets.finish(nil)
            } catch {
                sockets.finish(error)
            }
        }
        defer {
            live.active = false
            watchdog.cancel()
            work.cancel()
            sockets.close()
        }
        do {
            try await withTaskCancellationHandler {
                try await sockets.waitFinish()
            } onCancel: {
                sockets.finish(CancellationError())
                sockets.close()
            }
        } catch {
            Self.trace("[\(label)] jk\(jk) セッションが終わった（\(error)）")
            // 見張りがソケットを閉じたときは、閉じたことによるエラーではなく見張りの理由を返す
            if let stall = live.stall { throw Failure(stall, stalled: true) }
            throw error
        }
        if let stall = live.stall { throw Failure(stall, stalled: true) }
    }

    /// COAXPLAYER_JIKKYO_LOG=1 のときだけ出す、接続の終わり方の記録
    static func trace(_ line: String) {
        if JikkyoModel.verbose { JikkyoModel.log("trace: " + line) }
    }

    /// しきい値を超えて受信が無ければ、理由を live.stall に入れてセッションを終わらせ、ソケットを閉じる
    private func startWatchdog(jk: Int, live: Liveness, sockets: Sockets) -> Task<Void, Never> {
        let limit = TimeInterval(Watchdog.stallSeconds)
        // 視聴のソケットは 30 秒ごとの ping が来るだけのこともあるので、短いしきい値で試すときも 90 秒は待つ
        let watchLimit = max(limit, 90)
        let step = UInt64(min(5, max(1, Watchdog.stallSeconds / 5))) * 1_000_000_000
        let label = label
        return Task { @MainActor in
            while !Task.isCancelled, live.active {
                try? await Task.sleep(nanoseconds: step)
                guard !Task.isCancelled, live.active, live.stall == nil else { return }
                let now = Date()
                var reason: String?
                var silence = 0.0
                if let last = live.lastComment, now.timeIntervalSince(last) > limit {
                    silence = now.timeIntervalSince(last)
                    reason = "コメントの WebSocket から \(Int(silence)) 秒受信が無い"
                } else if now.timeIntervalSince(live.lastWatch) > watchLimit {
                    silence = now.timeIntervalSince(live.lastWatch)
                    reason = "視聴の WebSocket から \(Int(silence)) 秒受信が無い"
                } else if let last = live.lastChat, now.timeIntervalSince(last) > limit,
                          let stats = live.statsComments, let base = live.statsAtChat, stats - base >= Watchdog.statsGrowth {
                    silence = now.timeIntervalSince(last)
                    reason = "統計ではコメントが \(stats - base) 件増えたのに \(Int(silence)) 秒届かない"
                }
                guard let reason else { continue }
                live.stall = "見張り: \(reason)"
                JikkyoModel.log("見張り発動 [\(label)] \(JikkyoClient.clock.string(from: now)) jk\(jk): \(reason)（しきい値 \(Watchdog.stallSeconds) 秒）。張り直す")
                sockets.finish(nil)
                sockets.close()
                return
            }
        }
    }

    static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private func runSockets(jk: Int, watch: URLSessionWebSocketTask, sockets: Sockets, live: Liveness) async throws {
        try await withTaskCancellationHandler {
            watch.resume()
            try await watch.send(.string(#"{"type":"startWatching","data":{"reconnect":false}}"#))

            // room が来るまで読む
            var keepInterval = 30
            var room: (uri: URL, threadID: String, postKey: String)?
            while room == nil {
                let received = try await watch.receive()
                live.lastWatch = Date()
                guard let message = Self.json(from: received) as? [String: Any] else { continue }
                let data = message["data"] as? [String: Any]
                switch message["type"] as? String {
                case "ping":
                    try await watch.send(.string(#"{"type":"pong"}"#))
                case "seat":
                    keepInterval = max(5, data?["keepIntervalSec"] as? Int ?? 30)
                case "room":
                    guard let server = data?["messageServer"] as? [String: Any],
                          let uri = (server["uri"] as? String).flatMap(URL.init(string:)),
                          let threadID = data?["threadId"] as? String
                    else { throw Failure("room の形が違います") }
                    room = (uri, threadID, data?["yourPostKey"] as? String ?? "")
                case "statistics":
                    self.statistics(data, live: live)
                case "disconnect":
                    throw Failure("切断されました（\(data?["reason"] as? String ?? "理由なし")）")
                case "error":
                    throw Failure("エラー（\(data?["message"] as? String ?? data?["code"] as? String ?? "不明")）")
                default:
                    break
                }
            }
            guard let room else { return }

            let commentTask = session.webSocketTask(with: room.uri)
            sockets.comment = commentTask
            live.lastComment = Date()
            live.lastChat = live.lastComment
            live.statsAtChat = live.statsComments
            commentTask.resume()
            let thread: [String: Any] = [
                "version": "20061206", "thread": room.threadID, "threadkey": room.postKey,
                "user_id": "", "res_from": -max(0, backlogCount),
            ]
            let request: [[String: Any]] = [
                ["ping": ["content": "rs:0"]], ["ping": ["content": "ps:0"]], ["thread": thread],
                ["ping": ["content": "pf:0"]], ["ping": ["content": "rf:0"]],
            ]
            try await commentTask.send(.string(String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)))

            try await withThrowingTaskGroup(of: Void.self) { group in
                // 視聴セッションの保守（ping への pong、keepSeat、統計、切断の知らせ）
                group.addTask { @MainActor [weak self] in
                    while true {
                        let received = try await watch.receive()
                        guard live.active else { throw CancellationError() }
                        live.lastWatch = Date()
                        guard let message = Self.json(from: received) as? [String: Any] else { continue }
                        let data = message["data"] as? [String: Any]
                        switch message["type"] as? String {
                        case "ping":
                            try await watch.send(.string(#"{"type":"pong"}"#))
                        case "statistics":
                            self?.statistics(data, live: live)
                        case "disconnect":
                            throw Failure("切断されました（\(data?["reason"] as? String ?? "理由なし")）")
                        case "error":
                            throw Failure("エラー（\(data?["message"] as? String ?? data?["code"] as? String ?? "不明")）")
                        default:
                            break
                        }
                    }
                }
                group.addTask { @MainActor in
                    while true {
                        try await Task.sleep(nanoseconds: UInt64(keepInterval) * 1_000_000_000)
                        try await watch.send(.string(#"{"type":"keepSeat"}"#))
                    }
                }
                // コメントのソケットの生存確認。サーバーが返す ping（届けば受信として数える）と、WebSocket の ping
                group.addTask { @MainActor [weak self] in
                    var n = 0
                    while true {
                        try await Task.sleep(nanoseconds: UInt64(Watchdog.heartbeatSeconds) * 1_000_000_000)
                        n += 1
                        try await commentTask.send(.string(#"[{"ping":{"content":"keep:\#(n)"}}]"#))
                        let label = self?.label ?? ""
                        commentTask.sendPing { error in
                            guard let error else { return }
                            Task { @MainActor in
                                guard live.active, live.stall == nil else { return }
                                live.stall = "見張り: WebSocket の ping に応答が無い（\(error.localizedDescription)）"
                                JikkyoModel.log("見張り発動 [\(label)] \(JikkyoClient.clock.string(from: Date())) jk\(jk): ping に応答が無い（\(error.localizedDescription)）。張り直す")
                                sockets.finish(nil)
                                sockets.close()
                            }
                        }
                    }
                }
                // コメント
                let simulateAt = (self.simulatedStall ? nil : Watchdog.simulateStallAfter).map { Date().addingTimeInterval(TimeInterval($0)) }
                group.addTask { @MainActor [weak self] in
                    var backlog = true
                    while true {
                        let received = try await commentTask.receive()
                        // 置いていかれた（セッションが終わった）あとに戻ってきたものは捨てる
                        guard live.active else { throw CancellationError() }
                        if let simulateAt, Date() >= simulateAt {
                            // 試験用: 止まった状態をまねて、届いたものを読み捨てる
                            if self?.simulatedStall == false {
                                self?.simulatedStall = true
                                JikkyoModel.log("試験: [\(self?.label ?? "")] jk\(jk) のコメントの受信を止めたふりをする")
                            }
                            continue
                        }
                        live.lastComment = Date()
                        guard let message = Self.json(from: received) as? [String: Any] else { continue }
                        if let ping = message["ping"] as? [String: Any] {
                            let content = ping["content"] as? String ?? ""
                            if content == "rf:0" { backlog = false }
                            if JikkyoModel.verbose, content.hasPrefix("keep:") {
                                JikkyoModel.log("[\(self?.label ?? "")] jk\(jk) 生存確認の返り \(content)")
                            }
                        } else if let thread = message["thread"] as? [String: Any] {
                            if let code = thread["resultcode"] as? Int, code != 0 { throw Failure("スレッドに入れません（\(code)）") }
                            self?.onEvent(.connected)
                        } else if let chat = message["chat"] as? [String: Any] {
                            // 出さないもの（運営のコマンド）も、届いたことには数える（統計のコメント数と比べるため）
                            if !backlog {
                                live.lastChat = live.lastComment
                                live.statsAtChat = live.statsComments
                                self?.stallStreak = 0
                            }
                            if let parsed = Self.comment(chat) { self?.onEvent(.comment(parsed, backlog: backlog)) }
                        }
                    }
                }
                // どれかが終われば（切れたら）ソケットを閉じて全部やめる
                defer {
                    sockets.close()
                    group.cancelAll()
                }
                do {
                    try await group.next()
                } catch {
                    Self.trace("[\(self.label)] jk\(jk) 受信の 1 つが終わった（\(error)）。残りを止める")
                    throw error
                }
            }
        } onCancel: {
            sockets.close()
        }
    }

    /// 取り消しのハンドラーからも閉じられるよう、ソケットをまとめて持つ
    private final class Sockets: @unchecked Sendable {
        private let lock = NSLock()
        let watch: URLSessionWebSocketTask
        private var _comment: URLSessionWebSocketTask?
        var comment: URLSessionWebSocketTask? {
            get { lock.withLock { _comment } }
            set { lock.withLock { _comment = newValue } }
        }
        /// セッションの終わり。最初の 1 回だけ数える
        private var ended: Result<Void, Error>?
        private var waiter: CheckedContinuation<Void, Error>?
        init(_ watch: URLSessionWebSocketTask) { self.watch = watch }

        func finish(_ error: Error?) {
            let resume: CheckedContinuation<Void, Error>? = lock.withLock {
                guard ended == nil else { return nil }
                ended = error.map { .failure($0) } ?? .success(())
                defer { waiter = nil }
                return waiter
            }
            if let error { resume?.resume(throwing: error) } else { resume?.resume() }
        }

        func waitFinish() async throws {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                let done: Result<Void, Error>? = lock.withLock {
                    if ended == nil { waiter = c }
                    return ended
                }
                if let done { c.resume(with: done) }
            }
        }
        func close() {
            watch.cancel(with: .goingAway, reason: nil)
            comment?.cancel(with: .goingAway, reason: nil)
        }
    }

    private func statistics(_ data: [String: Any]?, live: Liveness) {
        guard let viewers = data?["viewers"] as? Int else { return }
        if let comments = data?["comments"] as? Int {
            // スレッドが替わって数が減ったときなどは、比べる元を合わせ直す
            if let base = live.statsAtChat, comments < base { live.statsAtChat = comments }
            if live.statsAtChat == nil, live.lastChat != nil { live.statsAtChat = comments }
            live.statsComments = comments
        }
        onEvent(.statistics(viewers: viewers, comments: data?["comments"] as? Int ?? 0))
    }

    private static func json(from message: URLSessionWebSocketTask.Message) -> Any? {
        let data: Data
        switch message {
        case .string(let text): data = Data(text.utf8)
        case .data(let bytes): data = bytes
        @unknown default: return nil
        }
        return try? JSONSerialization.jsonObject(with: data)
    }

    /// chat を JikkyoComment にする。運営のコマンド（premium が 2・3 で / で始まるもの）は出さない
    static func comment(_ chat: [String: Any]) -> JikkyoComment? {
        guard let content = chat["content"] as? String, !content.isEmpty else { return nil }
        let premium = chat["premium"] as? Int ?? 0
        if premium >= 2 && content.hasPrefix("/") { return nil }
        let date = (chat["date"] as? Double) ?? Double(chat["date"] as? Int ?? 0)
        let usec = (chat["date_usec"] as? Double) ?? Double(chat["date_usec"] as? Int ?? 0)
        let mail = JikkyoComment.parseMail(chat["mail"] as? String ?? "")
        // 1 行で流す。長すぎるものは切る
        var text = content.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        if text.count > 120 { text = String(text.prefix(120)) + "…" }
        return JikkyoComment(postedAt: date > 0 ? Date(timeIntervalSince1970: date + usec / 1_000_000) : Date(),
                             text: text, color: mail.color, position: mail.position, size: mail.size,
                             userID: chat["user_id"] as? String ?? "")
    }
}
