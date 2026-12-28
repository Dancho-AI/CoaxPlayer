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
@MainActor
final class JikkyoClient {
    enum Event {
        case connecting
        /// コメントの WebSocket までつながった
        case connected
        case statistics(viewers: Int, comments: Int)
        /// 過去のコメント（backlog が true）か、今のコメント
        case comment(JikkyoComment, backlog: Bool)
        /// 切れた。seconds 秒後につなぎ直す
        case retrying(reason: String, seconds: Int)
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

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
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
                do {
                    try await self.runSession(jk: jk)
                    reason = "切断されました"
                } catch {
                    reason = (error as? Failure)?.description ?? error.localizedDescription
                }
                if Task.isCancelled { return }
                // しばらくつながっていたら（番組の切れ目で切られたときなど）、間隔を最初に戻す
                if Date().timeIntervalSince(began) > 60 { backoff = 2 }
                self.onEvent(.retrying(reason: reason, seconds: backoff))
                try? await Task.sleep(nanoseconds: UInt64(backoff) * 1_000_000_000)
                backoff = min(backoff * 2, 60)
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
        // receive() は Task の取り消しでは戻らないので、ソケットを閉じて戻す
        defer { sockets.close() }
        try await withTaskCancellationHandler {
            watch.resume()
            try await watch.send(.string(#"{"type":"startWatching","data":{"reconnect":false}}"#))

            // room が来るまで読む
            var keepInterval = 30
            var room: (uri: URL, threadID: String, postKey: String)?
            while room == nil {
                guard let message = try await Self.json(from: watch.receive()) as? [String: Any] else { continue }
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
                    self.statistics(data)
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
                        guard let message = try await Self.json(from: watch.receive()) as? [String: Any] else { continue }
                        let data = message["data"] as? [String: Any]
                        switch message["type"] as? String {
                        case "ping":
                            try await watch.send(.string(#"{"type":"pong"}"#))
                        case "statistics":
                            self?.statistics(data)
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
                // コメント
                group.addTask { @MainActor [weak self] in
                    var backlog = true
                    while true {
                        guard let message = try await Self.json(from: commentTask.receive()) as? [String: Any] else { continue }
                        if let ping = message["ping"] as? [String: Any] {
                            if ping["content"] as? String == "rf:0" { backlog = false }
                        } else if let thread = message["thread"] as? [String: Any] {
                            if let code = thread["resultcode"] as? Int, code != 0 { throw Failure("スレッドに入れません（\(code)）") }
                            self?.onEvent(.connected)
                        } else if let chat = message["chat"] as? [String: Any], let parsed = Self.comment(chat) {
                            self?.onEvent(.comment(parsed, backlog: backlog))
                        }
                    }
                }
                // どれかが終われば（切れたら）ソケットを閉じて全部やめる
                defer {
                    sockets.close()
                    group.cancelAll()
                }
                try await group.next()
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
        init(_ watch: URLSessionWebSocketTask) { self.watch = watch }
        func close() {
            watch.cancel(with: .goingAway, reason: nil)
            comment?.cancel(with: .goingAway, reason: nil)
        }
    }

    private func statistics(_ data: [String: Any]?) {
        guard let viewers = data?["viewers"] as? Int else { return }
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
