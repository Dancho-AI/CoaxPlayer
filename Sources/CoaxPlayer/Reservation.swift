import Foundation

/// 番組表から予約した録画。終わりは予約した時点の番組表の長さで決め、あとから番組表が変わっても動かさない
struct RecordingReservation: Codable, Identifiable, Equatable {
    enum Status: String, Codable {
        case scheduled, recording, completed, failed, cancelled

        var label: String {
            switch self {
            case .scheduled: "予約中"
            case .recording: "録画中"
            case .completed: "完了"
            case .failed: "失敗"
            case .cancelled: "取消"
            }
        }
    }

    let id: UUID
    /// 物理チャンネル（"27" や "C13"）。`coax tune --ch` に渡すもの
    let channel: String
    let channelName: String
    /// 画面に出す番号（リモコンの番号、無ければ物理チャンネル）
    let number: String
    let service: Int
    let eventID: Int
    let title: String
    let start: Date
    /// start + 番組の長さ（長さが分からない番組は 1 時間）
    let end: Date
    var status: Status
    /// 録画したファイル（最初のファイル。途中で選局し直したときの続きは「_2」などを付けた別のファイル）
    var outputPath: String?
    /// 失敗・取消の理由
    var failureReason: String?
    let createdAt: Date

    init(event: GuideEvent, channel: Channel, now: Date = Date()) {
        id = UUID()
        self.channel = channel.channel
        channelName = channel.name
        number = channel.number
        service = event.service
        eventID = event.eventID
        title = event.title
        start = event.start
        // GuideEvent.end は長さが分からなければ開始から 1 時間
        end = event.end
        status = .scheduled
        createdAt = now
    }

    /// 番組表のこの番組の予約か
    func matches(_ event: GuideEvent, channel: String) -> Bool {
        self.channel == channel && service == event.service && eventID == event.eventID
    }

    /// まだ終わっていない（予約中か録画中）
    var isActive: Bool { status == .scheduled || status == .recording }
}

/// 予約の一覧。~/Library/Application Support/CoaxPlayer/reservations.json に残す
@MainActor
final class ReservationStore: ObservableObject {
    @Published private(set) var reservations: [RecordingReservation] = []
    private let url: URL

    nonisolated static let defaultURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/CoaxPlayer/reservations.json")
    /// 開始時刻を過ぎてからも録画の開始を試みる長さ（選局に数秒かかるため）
    nonisolated static let startWindow: TimeInterval = 30
    /// 録画を番組の終わりより長く続ける秒数
    nonisolated static let endMargin: TimeInterval = 60

    init(url: URL = ReservationStore.defaultURL) {
        self.url = url
        if let data = try? Data(contentsOf: url),
           let saved = try? Self.decoder.decode([RecordingReservation].self, from: data) {
            reservations = saved
        }
        recover()
    }

    /// 起動したとき、アプリが動いていなかった間に始まるはずだった予約と、録画中のまま残った予約を失敗にする
    private func recover(now: Date = Date()) {
        var changed = false
        for index in reservations.indices {
            switch reservations[index].status {
            case .scheduled where reservations[index].start.addingTimeInterval(Self.startWindow) < now:
                reservations[index].status = .failed
                reservations[index].failureReason = "取り逃し（開始時刻にアプリが動いていなかった）"
                changed = true
            case .recording:
                reservations[index].status = .failed
                reservations[index].failureReason = "録画中にアプリが終了した"
                changed = true
            default: break
            }
        }
        if changed { save() }
    }

    func reservation(id: UUID) -> RecordingReservation? {
        reservations.first { $0.id == id }
    }

    /// 番組表の番組の、まだ終わっていない予約
    func reservation(for event: GuideEvent, channel: String) -> RecordingReservation? {
        reservations.first { $0.isActive && $0.matches(event, channel: channel) }
    }

    /// 予約を足す。同じ番組をすでに予約していれば足さない
    @discardableResult
    func add(_ reservation: RecordingReservation) -> Bool {
        guard !reservations.contains(where: {
            $0.isActive && $0.channel == reservation.channel && $0.service == reservation.service
                && $0.eventID == reservation.eventID
        }) else { return false }
        reservations.append(reservation)
        save()
        return true
    }

    /// 予約中のものを取り消す。一覧には残す
    func cancel(_ id: UUID) {
        update(id) {
            guard $0.status == .scheduled else { return }
            $0.status = .cancelled
            $0.failureReason = nil
        }
    }

    /// 一覧から消す。録画中のものは消さない
    func remove(_ id: UUID) {
        guard let index = reservations.firstIndex(where: { $0.id == id }),
              reservations[index].status != .recording else { return }
        reservations.remove(at: index)
        save()
    }

    func update(_ id: UUID, _ change: (inout RecordingReservation) -> Void) {
        guard let index = reservations.firstIndex(where: { $0.id == id }) else { return }
        var reservation = reservations[index]
        change(&reservation)
        guard reservation != reservations[index] else { return }
        reservations[index] = reservation
        save()
    }

    func fail(_ id: UUID, reason: String) {
        update(id) {
            $0.status = .failed
            $0.failureReason = reason
        }
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.encoder.encode(reservations).write(to: url, options: .atomic)
        } catch {
            FileHandle.standardError.write(Data("予約を保存できません: \(error.localizedDescription)\n".utf8))
        }
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}
