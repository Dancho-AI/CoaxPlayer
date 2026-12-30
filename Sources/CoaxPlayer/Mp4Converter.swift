import AVFoundation
import Foundation

/// 録画後の MP4 への変換に使うエンコーダー（VideoToolbox のハードウェアエンコード）
enum Mp4Codec: String, CaseIterable, Identifiable {
    case h264, hevc

    var id: String { rawValue }
    var encoder: String {
        switch self {
        case .h264: "h264_videotoolbox"
        case .hevc: "hevc_videotoolbox"
        }
    }
    var label: String {
        switch self {
        case .h264: "H.264"
        case .hevc: "HEVC（H.265）"
        }
    }
}

/// 画質の段階。映像のビットレートを決める
enum Mp4Preset: String, CaseIterable, Identifiable {
    case high, standard, compact

    var id: String { rawValue }
    var label: String {
        switch self {
        case .high: "高画質"
        case .standard: "標準"
        case .compact: "省容量"
        }
    }

    /// 映像のビットレート（ffmpeg の -b:v に渡す形）
    func bitrate(_ codec: Mp4Codec) -> String {
        switch (codec, self) {
        case (.h264, .high): "10M"
        case (.h264, .standard): "6M"
        case (.h264, .compact): "3M"
        case (.hevc, .high): "6M"
        case (.hevc, .standard): "3.5M"
        case (.hevc, .compact): "2M"
        }
    }
}

/// 録画した TS を MP4 にする設定
struct Mp4Profile: Equatable {
    let codec: Mp4Codec
    let preset: Mp4Preset
    /// 変換に成功したら TS を消す
    let deleteTS: Bool

    /// 変換先。TS の拡張子を .mp4 に替えたもの
    static func output(for ts: URL) -> URL {
        ts.deletingPathExtension().appendingPathExtension("mp4")
    }

    /// ffmpeg に渡す引数。video・audio は -map に渡す形（"0:i:273" など）。
    /// 主音声だけにして AAC にし直し、映像は VideoToolbox で圧縮する
    func arguments(input: URL, output: URL, video: String, audio: String) -> [String] {
        var arguments = [
            "-hide_banner", "-loglevel", "error", "-y",
            "-dual_mono_mode", "main",
            "-i", input.path,
            "-map", video, "-map", audio,
            // 放送の 1080i は、そのまま圧縮すると動く輪郭に縞が残る。インターレースの印が付いた
            // フレームだけを解除し、フレーム数は変えない（29.97p）
            "-vf", "bwdif=mode=send_frame:parity=auto:deint=interlaced",
            "-c:v", codec.encoder, "-b:v", preset.bitrate(codec),
        ]
        // QuickTime・Finder のプレビューは hev1 のタグの HEVC を開けない
        if codec == .hevc { arguments += ["-tag:v", "hvc1"] }
        arguments += ["-c:a", "aac", "-b:a", "128k", "-movflags", "+faststart", output.path]
        return arguments
    }
}

/// 変換を 1 本ずつ順に行う。VideoToolbox のエンコーダーを取り合わないよう、同時に 2 本は走らせない
final class Mp4ConvertQueue: @unchecked Sendable {
    static let shared = Mp4ConvertQueue()
    private let queue = DispatchQueue(label: "coax.mp4convert", qos: .utility)

    /// ts を変換する。失敗したら TS を残し、作りかけの MP4 を消して stderr に出す。
    /// deleteTS なら、MP4 の長さが TS とほぼ同じことを確かめてから TS だけを消す
    func enqueue(_ ts: URL, profile: Mp4Profile, video: String, audio: String) {
        pendingLock.withLock { _ = pending.insert(ts.standardizedFileURL.path) }
        queue.async {
            Self.run(ts, profile: profile, video: video, audio: audio)
            self.pendingLock.withLock { _ = self.pending.remove(ts.standardizedFileURL.path) }
        }
    }

    /// 変換を待っている・変換中の TS のパス。録画の一覧で、作りかけの MP4 を再生したり、TS を消したりしないために見る
    private var pending: Set<String> = []
    private let pendingLock = NSLock()

    func isConverting(_ ts: URL) -> Bool {
        pendingLock.withLock { pending.contains(ts.standardizedFileURL.path) }
    }

    static func run(_ ts: URL, profile: Mp4Profile, video: String, audio: String) {
        let output = Mp4Profile.output(for: ts)
        let process = PlayerModel.ffmpeg()
        process.arguments = (process.arguments ?? [])
            + profile.arguments(input: ts, output: output, video: video, audio: audio)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        // -loglevel error なので、ffmpeg の stderr にはエラーだけが出る。そのまま残す
        process.standardError = FileHandle.standardError
        let fm = FileManager.default
        let failed = "録画を MP4 に変換できませんでした（TS は保存済み）: \(ts.path)\n"
        do {
            try process.run()
        } catch {
            FileHandle.standardError.write(Data("\(failed)ffmpeg: \(error.localizedDescription)\n".utf8))
            return
        }
        process.waitUntilExit()
        let size = (try? fm.attributesOfItem(atPath: output.path)[.size] as? Int) ?? 0
        guard process.terminationStatus == 0, size > 0 else {
            try? fm.removeItem(at: output)
            FileHandle.standardError.write(Data(failed.utf8))
            return
        }
        guard profile.deleteTS else { return }
        // TS を消すのは、MP4 が最後まで読める長さになっているときだけ。長さが読めない・食い違うときは残す
        let source = duration(of: ts), converted = mp4Duration(of: output)
        guard let source, let converted, converted > 0, abs(source - converted) <= Self.durationTolerance else {
            let describe = { (d: Double?) in d.map { String(format: "%.2f 秒", $0) } ?? "不明" }
            FileHandle.standardError.write(Data("MP4 の長さが TS と合わないので TS を残します（TS \(describe(source))、MP4 \(describe(converted))）: \(ts.path)\n".utf8))
            return
        }
        let tsSize = (try? fm.attributesOfItem(atPath: ts.path)[.size] as? Int) ?? 0
        do {
            try fm.removeItem(at: ts)
            FileHandle.standardError.write(Data("MP4 に変換できたので TS を消しました: \(ts.lastPathComponent)（\(tsSize) バイト、TS \(String(format: "%.2f", source)) 秒 → MP4 \(String(format: "%.2f", converted)) 秒）\n".utf8))
        } catch {
            FileHandle.standardError.write(Data("変換後の TS を消せませんでした: \(ts.path): \(error.localizedDescription)\n".utf8))
        }
    }

    /// TS と MP4 の長さの差の許容（秒）。TS の長さは EPG・データ放送などのストリームを含めた全体で測るので、
    /// 映像と音声だけの MP4 より 1〜2 秒長く出る（GOP の途中から始まる頭と、終わりの端）。
    /// 変換が途中で切れたときの差はこれよりずっと大きい
    static let durationTolerance: Double = 5

    /// TS の長さ（秒）。ffmpeg -i が出す「Duration: 00:03:02.12」を読む。読めなければ nil。
    /// 同梱の ffmpeg は ffprobe を持たないが、同じ libavformat が測る値なので ffprobe の format=duration と同じになる
    static func duration(of url: URL) -> Double? {
        let process = PlayerModel.ffmpeg()
        process.arguments = (process.arguments ?? []) + ["-hide_banner", "-nostdin", "-i", url.path]
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = pipe
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        // 放送の局名などは UTF-8 でないまま出るので、読めないバイトは置き換えて読む
        let text = String(decoding: data, as: UTF8.self)
        guard let range = text.range(of: #"Duration: (\d+):(\d{2}):(\d{2}(?:\.\d+)?)"#, options: .regularExpression)
        else { return nil }
        let parts = text[range].dropFirst("Duration: ".count).split(separator: ":").compactMap { Double($0) }
        guard parts.count == 3 else { return nil }
        return parts[0] * 3600 + parts[1] * 60 + parts[2]
    }

    /// MP4 の長さ（秒）。AVFoundation で開く（Finder・QuickTime で開けることも、これで確かめる）。
    /// 開けない、映像のトラックが無い、再生できない、後ろが切れているときは nil
    static func mp4Duration(of url: URL) -> Double? {
        let semaphore = DispatchSemaphore(value: 0)
        let box = DurationBox()
        Task.detached {
            defer { semaphore.signal() }
            let asset = AVURLAsset(url: url)
            guard let (duration, playable, tracks) = try? await asset.load(.duration, .isPlayable, .tracks), playable,
                  duration.isNumeric, tracks.contains(where: { $0.mediaType == .video })
            else { return }
            // faststart の MP4 は目次（moov）が頭にあるので、後ろが切れていても長さは読める。
            // 目次にあるサンプルの合計がファイルに収まっていなければ、切れているとみなす
            var samples: Int64 = 0
            for track in tracks {
                guard let length = try? await track.load(.totalSampleDataLength) else { return }
                samples += length
            }
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
            guard samples > 0, samples <= size else { return }
            box.value = duration.seconds
        }
        semaphore.wait()
        return box.value
    }

    private final class DurationBox: @unchecked Sendable {
        var value: Double?
    }
}
