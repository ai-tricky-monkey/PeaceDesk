import PeaceDeskCore
import PeaceDeskLink
import Foundation

/// 两端各有一份的交换规则：哪一份内容最新，接下来该发什么。纯逻辑，不碰剪贴板和网络。
///
/// 两边几乎同时复制时，两份内容会在路上交错；只按到达顺序写，两台机器就互换了内容。
/// 所以每份内容带一个编号，两边按同一条规则认定谁更新，旧的那份不管传到哪一步都作废。
struct ClipboardExchange: Sendable {
    /// 收到一段之后有了什么结果。
    enum Outcome: Equatable {
        /// 对方处理完了本机的内容。
        case delivered(bytes: Int)
        /// 对方的内容收齐了，等着写进剪贴板。轮到它之后，不管写没写，都要调用一次 `finishWriting`。
        case readyToWrite
        /// 对方复制了新内容，但没能发过来。
        case skippedByPeer(ClipboardEvent.SkipReason)
        /// 对方复制了文件，要用时凭编号去取。
        case filesCopiedByPeer(FileCopy)
    }

    /// 每处理完一段内容，回一个空消息。最后一段等写进剪贴板才算处理完，对方据此知道可以粘贴了。
    static let acknowledgement = ChannelFrame.message(Data())
    /// 最多有几段还没得到确认，合 1 MB。只靠通道自己限制的话，路上能攒下十几 MB（2026-12-26 实测），
    /// 慢网上旧内容早已排在前面，放弃也来不及。
    private static let maxUnacknowledged = 4

    private(set) var directions = ClipboardDirections()
    private let origin: UInt64
    /// 两边见过的最新一份。没发出去的本机内容不算，否则对方之后复制的反而会被当成旧的。
    private var latest = ClipboardRevision(number: 0, origin: 0)
    private var outgoing: ClipboardOutgoing?
    /// 本机有一份还没送到。
    var isSending: Bool { outgoing != nil }
    /// 还没告诉对方的那次没能发出去。
    private var skipNotice: ClipboardSkipNotice?
    private var incoming: ClipboardIncoming?
    /// 已经发出、对方还没确认的段数。
    private var unacknowledged = 0
    /// 处理完了、还没向对方确认的段数。
    private var owedAcknowledgements = 0
    /// 收齐了、还没轮到写的份数。各有最后一段没确认。
    private var pendingWrites = 0

    init(origin: UInt64 = .random(in: 1 ... .max)) { self.origin = origin }

    mutating func setDirections(_ new: ClipboardDirections) {
        if !new.sendsLocalChanges { (outgoing, skipNotice) = (nil, nil) }
        if !new.appliesRemoteChanges { incoming?.discard() }
        directions = new
    }

    /// 本机刚复制的内容成为最新的一份，没发完的旧内容就此作废。
    mutating func publish(_ content: ClipboardContent) {
        guard directions.sendsLocalChanges else { return }
        latest = ClipboardRevision(number: latest.number + 1, origin: origin)
        outgoing = ClipboardOutgoing(content, revision: latest)
        skipNotice = nil
        incoming?.discard()
    }

    /// 本机有了新内容，但不能发给对方。它仍比正在收的新，后者不能再写进剪贴板。
    ///
    /// 原因也告诉对方，标成密码的除外：说出来反而让人知道刚复制了密码。
    /// - Parameter copy: 复制的是文件，对方可以凭它来取。
    mutating func keepLocalCopy(skipping reason: ClipboardEvent.SkipReason? = nil, copy: FileCopy? = nil) {
        incoming?.discard()
        skipNotice = reason.flatMap { $0 == .concealed ? nil : ClipboardSkipNotice(skipped: $0, copy: copy) }
    }

    /// 本机复制了文件，它比两边正在传的内容都新。返回 false 表示本机之前那份还有一部分在路上，要等对方处理完：
    /// 文件走另一条通道，和它没有先后，它晚一步写进去就会盖掉文件。
    mutating func retireContent() -> Bool {
        outgoing = nil
        incoming?.discard()
        return unacknowledged == 0
    }

    /// 接下来该发的一段。没有可发的，或者路上已经够多时返回 nil，等有了新动静再来问。
    mutating func nextFrame() throws -> ChannelFrame? {
        if owedAcknowledgements > 0 {
            owedAcknowledgements -= 1
            return Self.acknowledgement
        }
        if let notice = skipNotice {
            skipNotice = nil
            return .message(try JSONEncoder().encode(notice))
        }
        // 清单不用等：对方早一点知道旧内容作废，两边也早一点认定谁最新。
        if let offer = outgoing?.offer {
            outgoing?.offer = nil
            return .message(try JSONEncoder().encode(offer))
        }
        guard unacknowledged < Self.maxUnacknowledged, let segment = outgoing?.segments.popFirst() else { return nil }
        unacknowledged += 1
        return .bytes(segment)
    }

    mutating func receive(_ frame: ChannelFrame) throws -> Outcome? {
        switch frame {
        case Self.acknowledgement:
            guard unacknowledged > 0 else { throw LinkError.malformed(String(localized: "剪贴板：多余的确认")) }
            unacknowledged -= 1
            // 按先后确认，所以全部确认完，最新这份也就送到了。
            guard unacknowledged == 0, let sent = outgoing, sent.offer == nil, sent.segments.isEmpty else { return nil }
            outgoing = nil
            return .delivered(bytes: sent.byteCount)
        case .message(let message):
            if message.count <= ClipboardOffer.maxMessageBytes, let notice = try? JSONDecoder().decode(ClipboardSkipNotice.self, from: message) {
                guard directions.appliesRemoteChanges else { return nil }
                if notice.skipped == .files, let copy = notice.copy, copy.isPlausible { return .filesCopiedByPeer(copy) }
                return .skippedByPeer(notice.skipped)
            }
            begin(try ClipboardOffer(message: message))
            return nil
        case .bytes(let segment):
            guard incoming != nil else { throw LinkError.malformed(String(localized: "剪贴板：没有清单的内容")) }
            guard owedAcknowledgements + pendingWrites < Self.maxUnacknowledged else { throw LinkError.malformed(String(localized: "剪贴板：不等确认就接着发")) }
            try incoming!.append(segment)
            if incoming!.finished != nil {
                pendingWrites += 1
                return .readyToWrite
            }
            owedAcknowledgements += 1
            return nil
        }
    }

    private mutating func begin(_ offer: ClipboardOffer) {
        let isNewer = offer.revision > latest
        if isNewer {
            latest = offer.revision
            outgoing = nil
        }
        incoming = ClipboardIncoming(offer, isWanted: isNewer && directions.appliesRemoteChanges)
    }

    /// 要写进剪贴板的内容。等着写的时候可能已经被更新的取代，或者关掉了接收，那就是 nil。
    mutating func takeReceived() -> ClipboardContent? {
        guard let content = incoming?.finished else { return nil }
        incoming?.discard()
        return content
    }

    mutating func finishWriting() {
        pendingWrites -= 1
        owedAcknowledgements += 1
    }
}
