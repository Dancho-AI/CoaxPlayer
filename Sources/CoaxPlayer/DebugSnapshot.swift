import AppKit

/// 動作確認用。`--debug` で起動し、環境変数 COAXPLAYER_SNAPSHOT にフォルダーを渡したときだけ動く。
/// 起動から決まった時刻に自分のウィンドウを PNG に書き出し、実況のオン・オフと局の切り替えを行う
/// （画面収録の許可が無くても、自分のウィンドウは撮れる）。
/// COAXPLAYER_SNAPSHOT_STEPS に「秒:操作」をカンマ区切りで並べる。操作は shot（撮る）・jikkyo-on・jikkyo-off・oneseg-on・oneseg-off・next（次の局）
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
                    default: break
                    }
                    FileHandle.standardError.write(Data(("snapshot: \(tag) \(model.jikkyo.stateLabel) "
                        + "oneSeg=\(model.oneSeg) available=\(model.oneSegAvailable) \(model.player.videoSummary())\n").utf8))
                }
            }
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
