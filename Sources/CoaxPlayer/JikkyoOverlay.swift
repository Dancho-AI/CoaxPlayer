import AppKit
import SwiftUI

/// 実況のコメント 1 件。受け取ったものをそのまま持つ（本文はテキストとしてだけ扱う）
struct JikkyoComment {
    enum Position { case naka, ue, shita }
    enum Size { case medium, big, small }

    /// 投稿された時刻（サーバーの date・date_usec）
    let postedAt: Date
    let text: String
    /// 0〜1 の RGB
    let color: (r: Double, g: Double, b: Double)
    let position: Position
    let size: Size
    let userID: String

    /// mail（コマンド）の並びから、色・位置・大きさを読む。知らない語は無視する
    static func parseMail(_ mail: String) -> (color: (r: Double, g: Double, b: Double), position: Position, size: Size) {
        var color = namedColors["white"]!
        var position = Position.naka
        var size = Size.medium
        // 後ろの語ほど優先する（KonomiTV の CommentUtils.parseCommentCommand と同じ）。184 は匿名の印なので読まない
        for word in mail.split(whereSeparator: { $0 == " " || $0 == "\u{3000}" }).map({ $0.lowercased() }) where word != "184" {
            if let named = namedColors[word] {
                color = named
            } else if word.hasPrefix("#"), word.count == 7, let value = UInt32(word.dropFirst(), radix: 16) {
                color = (Double(value >> 16 & 0xff) / 255, Double(value >> 8 & 0xff) / 255, Double(value & 0xff) / 255)
            }
            switch word {
            case "ue": position = .ue
            case "shita": position = .shita
            case "naka": position = .naka
            case "big": size = .big
            case "small": size = .small
            case "medium": size = .medium
            default: break
            }
        }
        return (color, position, size)
    }

    /// ニコニコのコメントの色の名前（プレミアム会員用の色も含む）。値は KonomiTV の CommentUtils に合わせた
    static let namedColors: [String: (r: Double, g: Double, b: Double)] = {
        let table: [String: UInt32] = [
            "white": 0xFFEAEA, "red": 0xF02840, "pink": 0xFD7E80, "orange": 0xFDA708, "yellow": 0xFFE133,
            "green": 0x64DD17, "cyan": 0x00D4F5, "blue": 0x4763FF, "purple": 0xD500F9, "black": 0x1E1310,
            "white2": 0xCCCC99, "niconicowhite": 0xCCCC99, "red2": 0xCC0033, "truered": 0xCC0033,
            "pink2": 0xFF33CC, "orange2": 0xFF6600, "passionorange": 0xFF6600, "yellow2": 0x999900,
            "madyellow": 0x999900, "green2": 0x00CC66, "elementalgreen": 0x00CC66, "cyan2": 0x00CCCC,
            "blue2": 0x3399FF, "marineblue": 0x3399FF, "purple2": 0x6633CC, "nobleviolet": 0x6633CC,
            "black2": 0x666666,
        ]
        return table.mapValues { (Double($0 >> 16 & 0xff) / 255, Double($0 >> 8 & 0xff) / 255, Double($0 & 0xff) / 255) }
    }()
}

/// コメントの見た目の設定。画面側から渡す
struct JikkyoAppearance: Equatable {
    /// 0.1〜1
    var opacity: Double = 0.9
    /// 文字の大きさ（映像の高さに対する倍率。1 で約 13 行）
    var scale: Double = 1
    /// 流れるコメントが画面を横切る秒数
    var duration: Double = 4.5
    /// 上・下の固定コメントを出すか
    var showsFixed = true
}

/// 流れているコメントの配置。行（レーン）ごとに、先に流れているコメントの尾に追いつかない行へ置く。
/// 描画のたびに advance で時刻を進め、出す時刻になったものを置き、流れ終わったものを捨てる
@MainActor
final class CommentStage {
    struct Active {
        let comment: JikkyoComment
        let start: TimeInterval
        let width: CGFloat
        let fontSize: CGFloat
        /// 先頭の行と、使う行の数
        let lane: Int
        let lanes: Int
        /// 流れるコメントの速さ（ポイント毎秒）。固定コメントは 0
        let speed: CGFloat
        let end: TimeInterval
    }

    /// 同時に出すコメントの上限。超えたら古い順に消す
    static let maxActive = 80
    /// 出すのを待つコメントの上限（勢いがあるときに溜まりすぎないように）
    static let maxPending = 400
    /// 固定コメントを出しておく秒数
    static let fixedDuration: TimeInterval = 3

    private(set) var active: [Active] = []
    /// 出す時刻（このプロセスの起動からの秒）とコメント。時刻の順
    private var pending: [(at: TimeInterval, comment: JikkyoComment)] = []
    var size = CGSize.zero
    var appearance = JikkyoAppearance()

    static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// 時刻の出どころ。nil ならこのプロセスの起動からの秒（ライブ）。録画の再生では再生位置（秒）を返す
    var clock: (() -> TimeInterval)?
    /// 一時停止中。時刻が進まないので、描き直しを止める
    var frozen = false

    /// 描くときの今の時刻
    func time() -> TimeInterval { clock?() ?? Self.now() }

    func enqueue(_ comment: JikkyoComment, at time: TimeInterval) {
        let index = pending.lastIndex { $0.at <= time }.map { $0 + 1 } ?? 0
        pending.insert((time, comment), at: index)
        if pending.count > Self.maxPending { pending.removeFirst(pending.count - Self.maxPending) }
    }

    func clear() {
        active.removeAll()
        pending.removeAll()
    }

    /// 今あるコメントと待っているコメントを、すべて出し終わる時刻（このプロセスの起動からの秒）。何も無ければ 0
    var busyUntil: TimeInterval {
        // 待っているコメントは、流れるか固定かで長さが違うので、長いほうで見積もる
        let longest = max(Self.fixedDuration, max(1, appearance.duration))
        let lastPending = pending.last.map { $0.at + longest } ?? 0
        return max(lastPending, active.map(\.end).max() ?? 0)
    }

    /// 出すコメントが無い（描き直しを止めてよい）
    func isIdle(at now: TimeInterval) -> Bool { busyUntil <= now }

    /// 基準の文字の大きさ。映像の高さを約 13 行に分ける
    var baseFontSize: CGFloat { max(10, size.height / 13 / 1.2 * appearance.scale) }
    private var laneHeight: CGFloat { baseFontSize * 1.2 }
    private var laneCount: Int { max(1, Int(size.height / laneHeight)) }

    func advance(to now: TimeInterval) {
        active.removeAll { $0.end <= now }
        guard size.width > 0, size.height > 0 else { return }
        while let first = pending.first, first.at <= now {
            pending.removeFirst()
            place(first.comment, at: now)
        }
        if active.count > Self.maxActive { active.removeFirst(active.count - Self.maxActive) }
    }

    /// 流れているコメントの、今の左端の x
    func x(of item: Active, at now: TimeInterval) -> CGFloat {
        item.speed == 0 ? (size.width - item.width) / 2 : size.width - item.speed * CGFloat(now - item.start)
    }

    func y(of item: Active) -> CGFloat {
        let laneHeight = laneHeight
        switch item.comment.position {
        case .shita:
            return size.height - CGFloat(item.lane + item.lanes) * laneHeight
        case .naka, .ue:
            return CGFloat(item.lane) * laneHeight
        }
    }

    private func place(_ comment: JikkyoComment, at now: TimeInterval) {
        if comment.position != .naka && !appearance.showsFixed { return }
        let factor: CGFloat = switch comment.size {
        case .medium: 1
        case .big: 1.45
        case .small: 0.7
        }
        var fontSize = baseFontSize * factor
        var width = Self.measure(comment.text, fontSize: fontSize)
        let lanes = laneCount
        let used = min(lanes, max(1, Int((fontSize * 1.2 / laneHeight).rounded(.up))))

        if comment.position != .naka {
            // 固定コメントは画面の幅に収まるよう縮める
            if width > size.width * 0.98 {
                fontSize *= size.width * 0.98 / width
                width = Self.measure(comment.text, fontSize: fontSize)
            }
            let lane = fixedLane(position: comment.position, lanes: used, at: now) ?? 0
            active.append(Active(comment: comment, start: now, width: width, fontSize: fontSize, lane: lane, lanes: used,
                                 speed: 0, end: now + Self.fixedDuration))
            return
        }

        let duration = max(1, appearance.duration)
        let speed = (size.width + width) / CGFloat(duration)
        let lane = scrollLane(width: width, speed: speed, lanes: used, at: now)
        active.append(Active(comment: comment, start: now, width: width, fontSize: fontSize, lane: lane, lanes: used,
                             speed: speed, end: now + duration))
    }

    /// 流れるコメントの行。上の行から順に、先に流れているものと重ならない行を探す。
    /// 見つからなければ、いちばん前に流し始めたコメントの行へ重ねる
    private func scrollLane(width: CGFloat, speed: CGFloat, lanes used: Int, at now: TimeInterval) -> Int {
        let count = laneCount
        let scrolling = active.filter { $0.speed > 0 }
        func conflicts(_ other: Active) -> Bool {
            let elapsed = CGFloat(now - other.start)
            // 先のコメントの尾が、まだ右端から出きっていない
            if other.speed * elapsed < other.width { return true }
            // 後から出すほうが速いと、先のコメントが左端から消える前に追いつく
            if speed > other.speed {
                let remaining = CGFloat(other.end - now)
                if speed * remaining > size.width { return true }
            }
            return false
        }
        var bestLane = 0
        var bestStart = TimeInterval.infinity
        for lane in 0...max(0, count - used) {
            let range = lane..<(lane + used)
            let blockers = scrolling.filter { range.overlaps($0.lane..<($0.lane + $0.lanes)) && conflicts($0) }
            if blockers.isEmpty { return lane }
            let latest = blockers.map(\.start).max() ?? 0
            if latest < bestStart {
                bestStart = latest
                bestLane = lane
            }
        }
        return bestLane
    }

    /// 固定コメントの行。上なら上から、下なら下から、空いている行を探す。無ければ最も古いものを消してその行へ
    private func fixedLane(position: JikkyoComment.Position, lanes used: Int, at now: TimeInterval) -> Int? {
        let count = laneCount
        let fixed = active.filter { $0.speed == 0 && $0.comment.position == position }
        for lane in 0...max(0, count - used) {
            let range = lane..<(lane + used)
            if !fixed.contains(where: { range.overlaps($0.lane..<($0.lane + $0.lanes)) }) { return lane }
        }
        if let oldest = fixed.min(by: { $0.start < $1.start }) {
            active.removeAll { $0.start == oldest.start && $0.lane == oldest.lane && $0.speed == 0 }
            return oldest.lane
        }
        return nil
    }

    private static var fontCache: [CGFloat: NSFont] = [:]

    /// 描くときの文字幅（太字のシステムフォント）
    static func measure(_ text: String, fontSize: CGFloat) -> CGFloat {
        let rounded = (fontSize * 2).rounded() / 2
        let font = fontCache[rounded] ?? {
            let font = NSFont.systemFont(ofSize: rounded, weight: .bold)
            fontCache[rounded] = font
            return font
        }()
        return ceil((text as NSString).size(withAttributes: [.font: font]).width) + 2
    }
}

/// コメントを描く SwiftUI のビュー。TimelineView で毎フレーム時刻を進めて Canvas に描く
struct CommentCanvas: View {
    let stage: CommentStage
    let appearance: JikkyoAppearance
    /// コメントが届いたときと出し終わったときに変わる。TimelineView を起こす・止めるのに使う
    let revision: Int

    var body: some View {
        GeometryReader { geometry in
            // 出すコメントが無い間は止める（revision が変わると、ここが評価し直される）
            TimelineView(.animation(paused: stage.frozen || stage.isIdle(at: stage.time()))) { timeline in
                Canvas { gc, size in
                    // timeline.date を読まないと、SwiftUI は Canvas が変わっていないとみなして描き直さない
                    // （コメントが届いたときにしか描かれず、流れずに止まって見える）
                    _ = timeline.date
                    let now = stage.time()
                    stage.size = size
                    stage.appearance = appearance
                    stage.advance(to: now)
                    // 暗い色の文字は白で、それ以外は黒で縁取る。縁取りは影のフィルターでまとめて付ける
                    for dark in [false, true] {
                        gc.drawLayer { layer in
                            layer.addFilter(.shadow(color: dark ? .white.opacity(0.8) : .black.opacity(0.9), radius: 1.2))
                            layer.addFilter(.shadow(color: dark ? .white.opacity(0.6) : .black.opacity(0.7), radius: 2.5))
                            for item in stage.active {
                                let c = item.comment.color
                                let isDark = 0.299 * c.r + 0.587 * c.g + 0.114 * c.b < 0.2
                                guard isDark == dark else { continue }
                                let text = Text(verbatim: item.comment.text)
                                    .font(.system(size: item.fontSize, weight: .bold))
                                    .foregroundColor(Color(red: c.r, green: c.g, blue: c.b))
                                layer.draw(text, at: CGPoint(x: stage.x(of: item, at: now), y: stage.y(of: item)),
                                           anchor: .topLeading)
                            }
                        }
                    }
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .opacity(appearance.opacity)
        .allowsHitTesting(false)
    }
}

/// 映像の NSView の上にコメントを出すための入れ物。SwiftUI のビューのままだと映像の NSView の下に隠れるので、
/// NSHostingView に載せて映像より上の NSView にする。マウスの操作は下へ通す
struct CommentOverlayView: NSViewRepresentable {
    let stage: CommentStage
    let appearance: JikkyoAppearance
    let revision: Int

    final class PassThroughHostingView: NSHostingView<CommentCanvas> {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> PassThroughHostingView {
        let view = PassThroughHostingView(rootView: CommentCanvas(stage: stage, appearance: appearance, revision: revision))
        view.wantsLayer = true
        view.layer?.backgroundColor = .clear
        return view
    }

    func updateNSView(_ nsView: PassThroughHostingView, context: Context) {
        nsView.rootView = CommentCanvas(stage: stage, appearance: appearance, revision: revision)
    }
}
