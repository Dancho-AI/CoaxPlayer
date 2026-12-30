import AVFoundation
import AppKit
import SwiftUI

/// 録画の一覧の 1 件。同じ名前の .ts と .mp4 は 1 件にまとめる
struct RecordingItem: Identifiable, Equatable {
    /// 拡張子を除いたパス
    let id: String
    var ts: URL?
    var mp4: URL?
    /// 録画に合わせて保存した実況（.jk.json）
    var jikkyo: URL?
    /// ファイル名の日時。読めなければファイルの作成日時
    let date: Date
    let channelName: String
    let title: String
    /// .ts と .mp4 の合計
    var size: Int64
    /// 再生するファイルの長さ（秒）。測るまでは nil
    var duration: Double?

    /// 名前の付いたファイル（一覧に出す名前、ダイアログに出す名前）
    var displayName: String { URL(fileURLWithPath: id).lastPathComponent }

    var formatLabel: String {
        switch (ts != nil, mp4 != nil) {
        case (true, true): "MP4+TS"
        case (false, true): "MP4"
        default: "TS"
        }
    }

    /// 再生するファイル。MP4 を優先するが、変換中（作りかけ）の MP4 は使わない
    var playURL: URL? {
        if let mp4, !(ts.map(Mp4ConvertQueue.shared.isConverting) ?? false) { return mp4 }
        return ts ?? mp4
    }

    /// 消すファイル（実況の .jk.json も一緒に消す）
    var files: [URL] { [ts, mp4, jikkyo].compactMap { $0 } }
}

/// ~/Movies/coax/ の録画の一覧。開いたとき（と更新のボタン）にだけ読み直す
@MainActor
final class RecordingLibrary: ObservableObject {
    nonisolated static let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/coax")

    @Published private(set) var items: [RecordingItem] = []
    @Published private(set) var loading = false
    /// 測った長さ。パスごとに、大きさと更新日時が同じ間だけ使う
    private var durationCache: [String: (stamp: String, value: Double?)] = [:]
    private var generation = 0
    private static let queue = DispatchQueue(label: "coax.recordings", qos: .utility)

    func refresh() {
        generation += 1
        let current = generation
        loading = true
        Self.queue.async {
            let scanned = Self.scan(Self.directory)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.apply(scanned, generation: current) }
            }
        }
    }

    private func apply(_ scanned: [(RecordingItem, String)], generation current: Int) {
        guard current == generation else { return }
        var missing: [(String, URL, String)] = []
        items = scanned.map { item, stamp in
            var item = item
            if let cached = durationCache[item.id], cached.stamp == stamp {
                item.duration = cached.value
            } else if let url = item.playURL {
                missing.append((item.id, url, stamp))
            }
            return item
        }
        guard !missing.isEmpty else {
            loading = false
            return
        }
        // 長さは 1 件ずつ測り、測れたものから一覧に出す
        Self.queue.async {
            for (id, url, stamp) in missing {
                let value = Self.duration(of: url)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard current == self.generation else { return }
                        self.durationCache[id] = (stamp, value)
                        if let index = self.items.firstIndex(where: { $0.id == id }) { self.items[index].duration = value }
                    }
                }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { if current == self.generation { self.loading = false } }
            }
        }
    }

    /// フォルダーの .ts と .mp4 を、拡張子を除いた名前でまとめる。新しい順。stamp は長さを測り直すかの目印
    nonisolated static func scan(_ directory: URL) -> [(RecordingItem, String)] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .creationDateKey, .isRegularFileKey]
        guard let urls = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys,
                                                     options: [.skipsHiddenFiles]) else { return [] }
        var groups: [String: (ts: URL?, mp4: URL?, size: Int64, created: Date, stamp: String)] = [:]
        var jikkyo: [String: URL] = [:]
        for url in urls {
            if url.lastPathComponent.hasSuffix(JikkyoArchive.suffix) {
                jikkyo[String(url.path.dropLast(JikkyoArchive.suffix.count))] = url
                continue
            }
            let ext = url.pathExtension.lowercased()
            guard ext == "ts" || ext == "mp4",
                  let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            let id = url.deletingPathExtension().path
            var group = groups[id] ?? (nil, nil, 0, .distantFuture, "")
            if ext == "ts" { group.ts = url } else { group.mp4 = url }
            let size = Int64(values.fileSize ?? 0)
            group.size += size
            group.created = min(group.created, values.creationDate ?? values.contentModificationDate ?? Date())
            group.stamp += "\(ext):\(size):\(values.contentModificationDate?.timeIntervalSince1970 ?? 0);"
            groups[id] = group
        }
        return groups.map { id, group in
            let name = URL(fileURLWithPath: id).lastPathComponent
            let parsed = parse(name)
            let item = RecordingItem(id: id, ts: group.ts, mp4: group.mp4, jikkyo: jikkyo[id], date: parsed?.date ?? group.created,
                                     channelName: parsed?.channel ?? "", title: parsed?.title ?? name,
                                     size: group.size, duration: nil)
            return (item, group.stamp)
        }
        .sorted { ($0.0.date, $0.0.id) > ($1.0.date, $1.0.id) }
    }

    /// 「YYYY-MM-DD_HHmm_番号_局名_番組名」を読む（番組名は無いことも、「_2」などが続くこともある）
    nonisolated static func parse(_ name: String) -> (date: Date, channel: String, title: String)? {
        let parts = name.split(separator: "_", maxSplits: 4, omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 4 else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HHmm"
        guard let date = formatter.date(from: parts[0] + "_" + parts[1]) else { return nil }
        return (date, parts[3], parts.count > 4 ? parts[4] : "")
    }

    /// 長さ（秒）。MP4 は AVFoundation で（プロセスを起こさず目次を読むだけなので速い）、TS は ffmpeg -i の Duration で測る
    /// （AVFoundation は TS を開けない。同梱の ffmpeg は ffprobe を持たない）
    nonisolated static func duration(of url: URL) -> Double? {
        guard url.pathExtension.lowercased() == "mp4" else { return Mp4ConvertQueue.duration(of: url) }
        let semaphore = DispatchSemaphore(value: 0)
        let box = Box()
        Task.detached {
            defer { semaphore.signal() }
            if let duration = try? await AVURLAsset(url: url).load(.duration), duration.isNumeric {
                box.value = duration.seconds
            }
        }
        semaphore.wait()
        return box.value
    }

    private final class Box: @unchecked Sendable {
        var value: Double?
    }

    /// ほかの CoaxPlayer も含め、今録画しているファイル（recording-state.json の filePath）。読むだけで書かない
    nonisolated static func sharedRecordingPath() -> String? {
        guard let data = try? Data(contentsOf: SharedRecordingState.defaultURL),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["recording"] as? Bool == true else { return nil }
        return object["filePath"] as? String
    }
}

/// 録画を再生している間の再生位置。0.25 秒ごとに変わるので、シークバーだけが見る
@MainActor
final class PlaybackClock: ObservableObject {
    @Published var position: Double = 0
    @Published var duration: Double = 0
    @Published var paused = false

    func update(position: Double?, duration: Double?, paused: Bool) {
        if let position, abs(position - self.position) >= 0.2 { self.position = position }
        if let duration, duration > 0, abs(duration - self.duration) >= 0.5 { self.duration = duration }
        if paused != self.paused { self.paused = paused }
    }

    func reset() {
        position = 0
        duration = 0
        paused = false
    }

    /// 1:02:03 か 2:03
    static func format(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "--:--" }
        let s = Int(seconds.rounded(.down))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// 録画を再生しているときの情報
struct RecordingPlayback: Equatable {
    let item: RecordingItem
    let url: URL
    let loadedAt: Date

    /// 映像の下の行に出す「録画 12/28（日）17:22 番組名」
    var subtitle: String {
        "録画 \(RecordingListPage.date(item.date))  \(item.title)"
    }
}

/// 録画の一覧。映像の上に重ねて出す。押すと再生し、消すときは確かめる
struct RecordingListPage: View {
    @ObservedObject var model: PlayerModel
    @ObservedObject var library: RecordingLibrary
    @State private var pendingDelete: RecordingItem?
    @State private var selected: String?

    static let opacity = 0.92

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("録画一覧").font(.system(size: 15, weight: .semibold))
                Text("\(library.items.count) 件").foregroundStyle(Color.placeholder)
                IconButton(symbol: "arrow.clockwise", help: "一覧を更新", active: false, spinning: library.loading) {
                    library.refresh()
                }
                IconButton(symbol: "folder", help: "Finder で開く", active: false) {
                    NSWorkspace.shared.open(RecordingLibrary.directory)
                }
                Spacer()
                if model.playback != nil || model.playing == nil {
                    Button("ライブに戻る") { model.returnToLive() }
                        .disabled(model.channels.isEmpty || model.scanning)
                }
                IconButton(symbol: "xmark", help: "閉じる", active: false) { model.showsRecordings = false }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.panel.opacity(Self.opacity))
            Group {
                if library.items.isEmpty {
                    Text(library.loading ? "読み込み中…" : "録画はありません（\(RecordingLibrary.directory.path)）")
                        .foregroundStyle(Color.placeholder)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(library.items) { item in
                                row(item)
                                Divider().overlay(Color.button)
                            }
                        }
                    }
                }
            }
            .background(Color.black.opacity(Self.opacity))
        }
        .alert("録画を削除しますか？", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
               presenting: pendingDelete) { item in
            Button("ゴミ箱に入れる", role: .destructive) { model.deleteRecording(item) }
            Button("キャンセル", role: .cancel) {}
        } message: { item in
            Text("\(item.files.map(\.lastPathComponent).joined(separator: "\n"))\n\nを ゴミ箱に入れます。"
                + (model.playback?.item.id == item.id ? "再生中なので、先に再生を止めます。" : ""))
        }
    }

    private func row(_ item: RecordingItem) -> some View {
        let busy = model.busyReason(item)
        let playing = model.playback?.item.id == item.id
        return HStack(spacing: 10) {
            IconButton(symbol: playing ? "play.fill" : "play", help: busy == "録画中" ? "録画中は再生できない" : "再生",
                       active: playing) { model.playRecording(item) }
                .disabled(busy == "録画中")
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title.isEmpty ? "（番組名なし）" : item.title)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text("\(Self.date(item.date))  \(item.channelName)")
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(Color.placeholder)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if let busy {
                Text(busy).font(.system(size: 12)).foregroundStyle(Color.recording)
            } else if playing {
                Text("再生中").font(.system(size: 12)).foregroundStyle(Color.watching)
            }
            Text(item.duration.map { PlaybackClock.format($0) } ?? (library.loading ? "…" : "--:--"))
                .monospacedDigit()
                .frame(width: 64, alignment: .trailing)
            Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                .monospacedDigit()
                .frame(width: 72, alignment: .trailing)
            Text(item.formatLabel)
                .font(.system(size: 11, weight: .bold))
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .overlay(RoundedRectangle(cornerRadius: 3).stroke(lineWidth: 1))
                .frame(width: 64)
            IconButton(symbol: "trash", help: busy.map { "\($0)のため削除できない" } ?? "削除", active: false) {
                pendingDelete = item
            }
            .disabled(busy != nil)
            .opacity(busy != nil ? 0.35 : 1)
            .help(busy.map { "\($0)のため削除できない" } ?? "削除")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(selected == item.id ? Color.button : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { model.playRecording(item) }
        .simultaneousGesture(TapGesture().onEnded { selected = item.id })
        .help(item.files.map(\.path).joined(separator: "\n"))
    }

    static func date(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ja_JP")
        f.dateFormat = "yyyy/M/d（E）H:mm"
        return f.string(from: date)
    }
}

/// 録画の再生中に映像の下に出す操作の行。再生・一時停止、シークバー（位置／長さ）、ライブに戻る
struct PlaybackBar: View {
    @ObservedObject var model: PlayerModel
    @ObservedObject var clock: PlaybackClock
    /// ドラッグ中の位置。離すまでは時計で上書きしない
    @State private var dragging: Double?

    var body: some View {
        let duration = max(clock.duration, 0.1)
        HStack(spacing: 8) {
            IconButton(symbol: clock.paused ? "play.fill" : "pause.fill",
                       help: clock.paused ? "再生（スペース）" : "一時停止（スペース）", active: false) { model.togglePause() }
            IconButton(symbol: "gobackward.10", help: "10 秒戻る（←）", active: false) { model.seekPlayback(by: -10) }
            IconButton(symbol: "goforward.30", help: "30 秒進む（→）", active: false) { model.seekPlayback(by: 30) }
            Text(PlaybackClock.format(dragging ?? clock.position))
                .monospacedDigit()
                .frame(minWidth: 56, alignment: .trailing)
            Slider(value: Binding(get: { min(dragging ?? clock.position, duration) },
                                  set: { value in
                                      dragging = value
                                      model.seekPlayback(to: value, exact: false)
                                  }),
                   in: 0...duration) { editing in
                if !editing, let value = dragging {
                    model.seekPlayback(to: value, exact: true)
                    // 移った位置が時計に出るまで少し待ってから時計に戻す（元の位置に一瞬戻って見えないように）
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { dragging = nil }
                }
            }
            .controlSize(.small)
            .disabled(clock.duration <= 0)
            .accessibilityLabel("シークバー")
            Text(PlaybackClock.format(clock.duration > 0 ? clock.duration : nil))
                .monospacedDigit()
                .frame(minWidth: 56, alignment: .leading)
            JikkyoReplayToggle(replay: model.jikkyoReplay)
            IconButton(symbol: "list.bullet", help: "録画一覧", active: model.showsRecordings) {
                model.showsRecordings.toggle()
            }
            Button("ライブに戻る") { model.returnToLive() }
                .disabled(model.channels.isEmpty || model.scanning)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(Color.panel)
    }
}

/// 再生バーの「実況」のトグル。ライブの実況のトグルとは別に保存する。.jk.json の無い録画では押せなくする
struct JikkyoReplayToggle: View {
    @ObservedObject var replay: JikkyoReplay

    var body: some View {
        IconButton(symbol: "", title: "実況", help: replay.label, active: replay.enabled && replay.available) {
            replay.enabled.toggle()
        }
        .disabled(!replay.available)
        .opacity(replay.available ? 1 : 0.35)
        .help(replay.label)
        .accessibilityLabel("録画の実況")
    }
}
