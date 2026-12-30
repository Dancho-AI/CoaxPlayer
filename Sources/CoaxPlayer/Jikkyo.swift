import Foundation

/// ニコニコ実況のコメント表示。見ている局に合わせて NX-Jikkyo の接続先を切り替え、届いたコメントを CommentStage へ渡す。
/// つながらなくても、切れても、コメントが出ないだけで視聴と録画には関わらない
@MainActor
final class JikkyoModel: ObservableObject {
    enum State: Equatable {
        /// 実況をオフにしている
        case off
        /// チャンネルを見ていない（停止中・ファイルの再生）
        case idle
        /// この局には実況の対応が無い
        case unavailable
        case connecting(jk: Int)
        case connected(jk: Int, viewers: Int?)
        case retrying(jk: Int, reason: String, seconds: Int)
    }

    /// 起動したときの実況のオン・オフ
    enum Startup: String, CaseIterable, Identifiable {
        case last, on, off
        var id: String { rawValue }
        var label: String {
            switch self {
            case .last: "前回の状態を引き継ぐ"
            case .on: "いつもオン"
            case .off: "いつもオフ"
            }
        }
    }

    private static let defaults = UserDefaults.standard

    /// プレイヤー画面のトグル。切り替えた状態を保存し、次の起動で引き継ぐ（設定の「起動したとき」が前回のときだけ）
    @Published var enabled: Bool {
        didSet {
            Self.defaults.set(enabled, forKey: "jikkyoEnabled")
            update()
        }
    }
    @Published var startup = Startup(rawValue: defaults.string(forKey: "jikkyoStartup") ?? "") ?? .last {
        didSet { Self.defaults.set(startup.rawValue, forKey: "jikkyoStartup") }
    }
    /// 0.1〜1
    @Published var opacity = defaults.object(forKey: "jikkyoOpacity") as? Double ?? 0.9 {
        didSet { Self.defaults.set(opacity, forKey: "jikkyoOpacity") }
    }
    /// 文字の大きさの倍率（0.5〜2）
    @Published var fontScale = defaults.object(forKey: "jikkyoFontScale") as? Double ?? 1 {
        didSet { Self.defaults.set(fontScale, forKey: "jikkyoFontScale") }
    }
    /// 流れるコメントが画面を横切る秒数（3〜8）
    @Published var duration = defaults.object(forKey: "jikkyoDuration") as? Double ?? 4.5 {
        didSet { Self.defaults.set(duration, forKey: "jikkyoDuration") }
    }
    /// コメントを出すのを遅らせる秒数（-10〜10、0.5 刻み）。投稿された時刻から数える
    @Published var delay = defaults.object(forKey: "jikkyoDelay") as? Double ?? 0 {
        didSet { Self.defaults.set(delay, forKey: "jikkyoDelay") }
    }
    @Published var showsFixed = defaults.object(forKey: "jikkyoShowsFixed") as? Bool ?? true {
        didSet {
            Self.defaults.set(showsFixed, forKey: "jikkyoShowsFixed")
            if !showsFixed { stage.clear() }
        }
    }
    /// NG ワード。1 行に 1 つ。本文にこれを含むコメントは出さない（英字の大小は区別しない）
    @Published var ngWords = defaults.string(forKey: "jikkyoNGWords") ?? "" {
        didSet {
            Self.defaults.set(ngWords, forKey: "jikkyoNGWords")
            ngList = Self.parseNG(ngWords)
        }
    }
    /// 局 → jk の対応の上書き（JikkyoChannels.parseOverrides の形）
    @Published var overrides = defaults.string(forKey: "jikkyoOverrides") ?? "" {
        didSet {
            Self.defaults.set(overrides, forKey: "jikkyoOverrides")
            update()
        }
    }

    /// 録画しているあいだ、その局の実況を録画と同じ名前の .jk.json に保存する。選んでいなければオン
    @Published var recordsComments = defaults.object(forKey: "jikkyoRecord") as? Bool ?? true {
        didSet { Self.defaults.set(recordsComments, forKey: "jikkyoRecord") }
    }

    @Published private(set) var state = State.idle
    /// 見ている局（変わるとトグルの表示も変わるので公開する）
    @Published private var channel: Channel?
    /// コメントが届いたときと、出し終わったときに増える。コメントの描き直しを起こす・止めるのに使う
    @Published private(set) var revision = 0
    /// 出し終わったら revision を増やすための待ち
    private var idleCheck: Task<Void, Never>?

    let stage = CommentStage()
    private let client = JikkyoClient(label: "表示用")
    /// 今つないでいる jk
    private var connectedJK: Int?
    private var ngList: [String] = []
    /// 録画中の実況の記録。録画していない・保存しない・対応局でないときは nil
    private(set) var recorder: JikkyoRecorder?

    var appearance: JikkyoAppearance {
        JikkyoAppearance(opacity: opacity, scale: fontScale, duration: duration, showsFixed: showsFixed)
    }

    /// 見ている局の jk。対応が無ければ nil
    var currentJK: Int? { channel.flatMap { JikkyoChannels.jk(for: $0, overrides: overrides) } }

    /// 見ている局に対応する実況チャンネルが無い（トグルを押せなくする）
    var isUnavailable: Bool { channel != nil && currentJK == nil }

    init() {
        let startup = Startup(rawValue: Self.defaults.string(forKey: "jikkyoStartup") ?? "") ?? .last
        switch startup {
        case .last: enabled = Self.defaults.bool(forKey: "jikkyoEnabled")
        case .on: enabled = true
        case .off: enabled = false
        }
        ngList = Self.parseNG(ngWords)
        client.onEvent = { [weak self] event in self?.handle(event) }
    }

    /// 見ている局が変わった（nil は停止・ファイルの再生）
    func setChannel(_ channel: Channel?) {
        guard channel?.channel != self.channel?.channel || channel?.name != self.channel?.name else { return }
        self.channel = channel
        update()
    }

    func toggle() {
        enabled.toggle()
    }

    /// NG ワードを含む（出さない）
    func isNG(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return ngList.contains { lowered.contains($0) }
    }

    /// 録画を始めた。保存がオンで、その局に実況があれば記録を始める
    func startRecording(to url: URL, channel: Channel) {
        stopRecording()
        guard recordsComments else {
            Self.log("録画用: 保存しない設定なので記録しない")
            return
        }
        guard let jk = JikkyoChannels.jk(for: channel, overrides: overrides) else {
            Self.log("録画用: \(channel.name) には実況が無いので記録しない")
            return
        }
        do {
            recorder = try JikkyoRecorder(jk: jk, recording: url, delay: delay)
            Self.log("録画用: jk\(jk) を \(JikkyoArchive.url(forRecording: url).lastPathComponent) に記録する")
        } catch {
            Self.log("録画用: ファイルを作れない（\(error.localizedDescription)）")
        }
        syncRecorder()
    }

    /// 録画を止めた。記録を閉じる
    func stopRecording() {
        recorder?.finish()
        recorder = nil
    }

    /// 表示用の接続が録画と同じ jk を受けていれば、その受信を回す（二重につながない）。そうでなければ裏の接続を張る
    private func syncRecorder() {
        guard let recorder else { return }
        recorder.setOwnConnection(connectedJK != recorder.jk)
    }

    /// 状態に合わせて、つなぐ・切る・つなぎ替える
    private func update() {
        let jk = enabled ? currentJK : nil
        let changed = jk != connectedJK
        if changed {
            client.stop()
            stage.clear()
            scheduleIdleCheck()
            connectedJK = jk
            if let jk {
                Self.log("jk\(jk) へ接続")
                client.start(jk: jk)
            } else {
                Self.log("切断")
            }
            syncRecorder()
        }
        if !enabled {
            state = .off
        } else if channel == nil {
            state = .idle
        } else if let jk {
            if changed { state = .connecting(jk: jk) }
        } else {
            state = .unavailable
        }
    }

    private func handle(_ event: JikkyoClient.Event) {
        guard let jk = connectedJK else { return }
        switch event {
        case .connecting:
            state = .connecting(jk: jk)
        case .connected:
            Self.log("jk\(jk) のコメントを受信開始")
            state = .connected(jk: jk, viewers: nil)
        case .statistics(let viewers, _):
            if case .connected = state { state = .connected(jk: jk, viewers: viewers) }
        case .retrying(let reason, let seconds, let stalled):
            Self.log("jk\(jk): \(reason)。\(seconds) 秒後につなぎ直す")
            state = .retrying(jk: jk, reason: reason, seconds: seconds)
            // 録画がこの接続の受信を使っていれば、記録に欠けがありうることを残す
            if let recorder, !recorder.usesOwnConnection, recorder.jk == jk {
                recorder.noteGap(reason: reason, stalled: stalled, via: "共有")
            }
        case .comment(let comment, let backlog):
            // 録画中なら記録にも回す（NG ワードも含めてすべて。録画を始める前の過去のコメントは記録の側で捨てる）
            if let recorder, !recorder.usesOwnConnection, recorder.jk == jk { recorder.record(comment) }
            // 過去のコメントは出さない
            guard !backlog else { return }
            if Self.verbose { Self.log("コメント: \(comment.text)") }
            guard !isNG(comment.text) else { return }
            // 投稿された時刻 + 遅延で出す。届く前の時刻にはできないので、遅延が負のときは届いたらすぐ出す
            let wait = max(0, comment.postedAt.timeIntervalSinceNow + delay)
            stage.enqueue(comment, at: CommentStage.now() + min(wait, 15))
            revision += 1
            scheduleIdleCheck()
        }
    }

    /// 出すコメントがすべて出し終わったら revision を増やし、描き直しを止めさせる。
    /// それまでに次のコメントが届けば、待ちを作り直す
    private func scheduleIdleCheck() {
        idleCheck?.cancel()
        let wait = max(0.05, stage.busyUntil - CommentStage.now() + 0.05)
        idleCheck = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            // 描くのが遅れて、まだ残っていることがある。そのときは待ち直す
            if self.stage.isIdle(at: CommentStage.now()) {
                self.revision += 1
            } else {
                self.scheduleIdleCheck()
            }
        }
    }

    private static func parseNG(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
    }

    /// 状態を短く。トグルのヘルプと設定に出す
    var stateLabel: String {
        if isUnavailable { return "実況: この局に対応する実況チャンネルが無い（設定の「実況」で割り当てられる）" }
        return switch state {
        case .off: "実況: オフ（押すとオン）"
        case .idle: "実況: チャンネルを見ていない"
        case .unavailable: "実況: この局に対応する実況チャンネルが無い（設定の「実況」で割り当てられる）"
        case .connecting(let jk): "実況: jk\(jk) に接続中…"
        case .connected(let jk, let viewers): "実況: jk\(jk) を受信中" + (viewers.map { "（\($0) 人）" } ?? "")
        case .retrying(let jk, let reason, let seconds): "実況: jk\(jk) \(reason)。\(seconds) 秒後に再接続"
        }
    }

    /// 環境変数 COAXPLAYER_JIKKYO_LOG=1 で、受け取ったコメントの本文も stderr に出す
    static let verbose = ProcessInfo.processInfo.environment["COAXPLAYER_JIKKYO_LOG"] == "1"

    static func log(_ line: String) {
        FileHandle.standardError.write(Data("jikkyo: \(line)\n".utf8))
    }
}
