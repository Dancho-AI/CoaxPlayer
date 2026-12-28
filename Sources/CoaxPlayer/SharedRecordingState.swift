import Foundation

/// 録画しているかどうかを、ほかのアプリ（RemoTV）に知らせるファイル。
/// ~/Library/Application Support/TorneShared/recording-state.json に、録画を始めたときと止めたときに書く
struct SharedRecordingState: Equatable {
    struct Recording: Equatable {
        /// 物理チャンネル（Channel.channel のまま。"27" や "C13"）
        let physical: String
        let channelName: String
        let title: String?
        let startedAt: Date
        /// 予定の終わり。手動の録画は nil、予約は番組の終わり + 60 秒
        let plannedEndAt: Date?
        /// "manual" か "reservation"
        let source: String
        let filePath: String
    }

    /// 録画していなければ nil
    let recording: Recording?
    let updatedAt: Date

    static let defaultURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/TorneShared/recording-state.json")

    /// 書き出す JSON の中身。録画していないときは、録画の項目を null にする
    func jsonObject() -> [String: Any] {
        let iso = Self.formatter
        guard let r = recording else {
            return [
                "recording": false,
                "channel": NSNull(),
                "program": NSNull(),
                "source": NSNull(),
                "filePath": NSNull(),
                "updatedAt": iso.string(from: updatedAt),
            ]
        }
        return [
            "recording": true,
            "channel": ["physical": r.physical, "name": r.channelName],
            "program": [
                "title": r.title.map { $0 as Any } ?? NSNull(),
                "startedAt": iso.string(from: r.startedAt),
                "plannedEndAt": r.plannedEndAt.map { iso.string(from: $0) as Any } ?? NSNull(),
            ],
            "source": r.source,
            "filePath": r.filePath,
            "updatedAt": iso.string(from: updatedAt),
        ]
    }

    func jsonData() throws -> Data {
        try JSONSerialization.data(withJSONObject: jsonObject(),
                                   options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    /// 一時ファイルに書いてから置き換える。失敗しても録画は止めず、stderr に出すだけにする
    func write(to url: URL = SharedRecordingState.defaultURL) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            // .atomic は同じディレクトリの一時ファイルに書いてからリネームする
            try jsonData().write(to: url, options: .atomic)
        } catch {
            FileHandle.standardError.write(Data("録画の状態を書き出せません: \(error.localizedDescription)\n".utf8))
        }
    }

    /// 前回、録画中のまま終わって（落ちて）残ったファイルなら、録画していないと書き直す
    static func resetIfStale(at url: URL = SharedRecordingState.defaultURL) {
        guard let data = try? Data(contentsOf: url),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["recording"] as? Bool == true else { return }
        SharedRecordingState(recording: nil, updatedAt: Date()).write(to: url)
    }

    /// 日本時間の ISO 8601（2026-12-28T21:00:00+09:00）
    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.timeZone = TimeZone(identifier: "Asia/Tokyo")
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
}
