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

    /// ts を変換する。失敗したら TS を残し、作りかけの MP4 を消して stderr に出す
    func enqueue(_ ts: URL, profile: Mp4Profile, video: String, audio: String) {
        queue.async {
            Self.run(ts, profile: profile, video: video, audio: audio)
        }
    }

    private static func run(_ ts: URL, profile: Mp4Profile, video: String, audio: String) {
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
        if profile.deleteTS {
            do {
                try fm.removeItem(at: ts)
            } catch {
                FileHandle.standardError.write(Data("変換後の TS を消せませんでした: \(ts.path): \(error.localizedDescription)\n".utf8))
            }
        }
    }
}
