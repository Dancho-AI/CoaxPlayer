import AppKit

/// 動作確認用。`--debug` で起動し、環境変数 COAXPLAYER_SNAPSHOT にフォルダーを渡したときだけ動く。
/// 起動から決まった時刻に自分のウィンドウを PNG に書き出し、実況のオン・オフと局の切り替えを行う
/// （画面収録の許可が無くても、自分のウィンドウは撮れる）。
/// COAXPLAYER_SNAPSHOT_STEPS に「秒:操作」をカンマ区切りで並べる。操作は shot（撮る）・jikkyo-on・jikkyo-off・oneseg-on・oneseg-off・next（次の局）。
/// 録画の一覧は recordings（開く）・close・play（COAXPLAYER_SNAPSHOT_MATCH を名前に含む最初の録画を再生）・seekNN（NN% へ）・
/// play=名前の一部・pause・resume・live（ライブに戻る）・delete（MATCH の録画を確かめずに消す）・delete=名前の一部・refresh・record・record-stop・dump（一覧の状態を出す）。
/// 録画の実況は jkrec-on・jkrec-off（設定「録画時に実況も保存する」）、replay-on・replay-off（再生バーの実況）。
/// 音声は audio（音声の切り替えのボタンと同じく、次のトラックへ）。retune は今の局を選局し直す
@MainActor
enum DebugSnapshot {
    static func start(model: PlayerModel) {
        let env = ProcessInfo.processInfo.environment
        guard model.config.debug, let dir = env["COAXPLAYER_SNAPSHOT"], !dir.isEmpty else { return }
        let steps = (env["COAXPLAYER_SNAPSHOT_STEPS"] ?? "15:shot").split(separator: ",").compactMap { step -> (Double, String)? in
            let parts = step.split(separator: ":")
            guard parts.count == 2, let at = Double(parts[0]) else { return nil }
            return (at, String(parts[1]))
        }
        for (index, (at, action)) in steps.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + at) {
                MainActor.assumeIsolated {
                    let tag = String(format: "%02d-%@", index, action)
                    switch action {
                    case "shot": shot(to: URL(fileURLWithPath: dir).appendingPathComponent("snapshot-\(tag).png"))
                    case "jikkyo-on": model.jikkyo.enabled = true
                    case "jikkyo-off": model.jikkyo.enabled = false
                    case "oneseg-on": if !model.oneSeg { model.toggleOneSeg() }
                    case "oneseg-off": if model.oneSeg { model.toggleOneSeg() }
                    case "next": model.switchChannel(by: 1)
                    case "recordings": model.showsRecordings = true
                    case "close": model.showsRecordings = false
                    case "play": if let item = matched(model) { model.playRecording(item) }
                    case let play where play.hasPrefix("play="):
                        if let item = matched(model, String(play.dropFirst(5))) { model.playRecording(item) }
                    case let delete where delete.hasPrefix("delete="):
                        if let item = matched(model, String(delete.dropFirst(7))) { model.deleteRecording(item) }
                    case "refresh": model.recordings.refresh()
                    case "pause": if !model.clock.paused { model.togglePause() }
                    case "resume": if model.clock.paused { model.togglePause() }
                    case "live": model.returnToLive()
                    case "delete": if let item = matched(model) { model.deleteRecording(item) }
                    case "record": if model.recording == nil { model.toggleRecording() }
                    case "record-stop": if model.recording != nil { model.toggleRecording() }
                    case "dump": dump(model)
                    case "audio": model.cycleAudioTrack()
                    case "retune": if let channel = model.current { model.play(channel) }
                    case "jkrec-on": model.jikkyo.recordsComments = true
                    case "jkrec-off": model.jikkyo.recordsComments = false
                    case "replay-on": model.jikkyoReplay.enabled = true
                    case "replay-off": model.jikkyoReplay.enabled = false
                    case let seek where seek.hasPrefix("seek"):
                        if let percent = Double(seek.dropFirst(4)) {
                            model.seekPlayback(to: model.clock.duration * percent / 100, exact: true)
                        }
                    default: break
                    }
                    let playback = model.playback?.url.lastPathComponent ?? "-"
                    let pos = PlaybackClock.format(model.clock.position) + "/" + PlaybackClock.format(model.clock.duration)
                    let recording = model.recording?.lastPathComponent ?? "-"
                    var line = "snapshot: \(tag) \(model.jikkyo.stateLabel) oneSeg=\(model.oneSeg) available=\(model.oneSegAvailable) "
                    line += "\(model.player.videoSummary()) playback=\(playback) pos=\(pos) paused=\(model.clock.paused) "
                    line += "playing=\(model.playing ?? "-") current=\(model.current?.channel ?? "-") recording=\(recording) "
                    let replay = model.jikkyoReplay
                    line += "replay=\(replay.available ? "\(replay.enabled ? "on" : "off")/\(replay.count)件/表示\(replay.stage.active.count)@\(String(format: "%.1f", replay.now()))" : "-") "
                    line += "jkrec=\(model.jikkyo.recorder.map { "jk\($0.jk)/\($0.count)件/\($0.usesOwnConnection ? "裏" : "共有")" } ?? "-") "
                    line += "audio=\(model.currentAudioTrack?.label ?? "-")/\(model.audioTracks.map(\.label).joined(separator: "|")) "
                    line += "status=\(model.status)\n"
                    FileHandle.standardError.write(Data(line.utf8))
                }
            }
        }
    }

    private static func matched(_ model: PlayerModel, _ name: String? = nil) -> RecordingItem? {
        let match = name ?? ProcessInfo.processInfo.environment["COAXPLAYER_SNAPSHOT_MATCH"] ?? ""
        return model.recordings.items.first { match.isEmpty || $0.id.contains(match) }
    }

    private static func dump(_ model: PlayerModel) {
        for item in model.recordings.items {
            let line = "recordings: \(item.displayName) | \(RecordingListPage.date(item.date)) | \(item.channelName) | \(item.title) | "
                + "\(PlaybackClock.format(item.duration)) | \(item.size) | \(item.formatLabel) | play=\(item.playURL?.pathExtension ?? "-") | "
                + "busy=\(model.busyReason(item) ?? "-") | jk=\(item.jikkyo?.lastPathComponent ?? "-")\n"
            FileHandle.standardError.write(Data(line.utf8))
        }
    }

    private typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

    /// CGWindowListCreateImage は Swift からは使えなくなったので、シンボルを引いて呼ぶ
    private static func shot(to url: URL) {
        guard let window = NSApp.windows.first(where: { $0.title == "CoaxPlayer" && $0.isVisible }),
              let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return }
        let create = unsafeBitCast(symbol, to: CreateImage.self)
        // kCGWindowListOptionIncludingWindow、kCGWindowImageBoundsIgnoreFraming
        guard let image = create(.null, 1 << 3, UInt32(window.windowNumber), 1 << 0)?.takeRetainedValue(),
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return }
        try? png.write(to: url)
    }
}
