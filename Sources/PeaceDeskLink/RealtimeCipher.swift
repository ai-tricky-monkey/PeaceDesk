import CryptoKit
import PeaceDeskCore
import Foundation
import Synchronization

/// 单调时钟，微秒。画面时间戳、对时和超时都用它。
public enum LinkClock {
    public static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1_000 }
}

public enum LinkRole: Sendable { case host, controller }

/// 实时通道的加密。每次会话换新种子，两个方向各用一套密钥。
///
/// 包格式：8 字节编号、4 字节发送时刻、密文、16 字节校验。编号和时刻是明文但受校验保护。
struct RealtimeCipher: ~Copyable {
    static let headerSize = 12
    static let tagSize = 16
    /// AES-GCM 一把密钥加密的包越多越不安全。80 Mbps 时约半小时换一把，离安全上限很远。
    static let packetsPerKey: UInt64 = 1 << 24

    private let outgoing: KeySchedule
    private let incoming: KeySchedule
    private let nextCounter = Atomic<UInt64>(0)
    private let window = Mutex(ReplayWindow())

    init(secret: Data, role: LinkRole, packetsPerKey: UInt64 = packetsPerKey) {
        let toController = KeySchedule(secret: secret, label: "peacedesk host to controller", packetsPerKey: packetsPerKey)
        let toHost = KeySchedule(secret: secret, label: "peacedesk controller to host", packetsPerKey: packetsPerKey)
        (outgoing, incoming) = role == .host ? (toController, toHost) : (toHost, toController)
    }

    static func makeSecret() -> Data { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }

    struct Sealed {
        var header: [UInt8]
        var box: AES.GCM.SealedBox
    }

    func seal(_ plaintext: UnsafeRawBufferPointer, sentAt: UInt64) throws -> Sealed {
        let counter = nextCounter.wrappingAdd(1, ordering: .relaxed).oldValue
        var header = ByteWriter(capacity: Self.headerSize)
        header.put(counter)
        header.put(UInt32(truncatingIfNeeded: sentAt))
        return Sealed(header: header.bytes, box: try AES.GCM.seal(plaintext, using: outgoing.key(for: counter), nonce: Self.nonce(counter), authenticating: header.bytes))
    }

    struct Opened {
        var counter: UInt64
        var sentAt: UInt32
        var plaintext: Data
    }

    /// 校验不过、重放或太旧都返回 nil，对方得不到任何回应。
    func open(_ packet: UnsafeRawBufferPointer) -> Opened? {
        guard packet.count > Self.headerSize + Self.tagSize else { return nil }
        let counter = UInt64(littleEndian: packet.loadUnaligned(fromByteOffset: 0, as: UInt64.self))
        let sentAt = UInt32(littleEndian: packet.loadUnaligned(fromByteOffset: 8, as: UInt32.self))
        let body = packet[Self.headerSize..<(packet.count - Self.tagSize)], tag = packet[(packet.count - Self.tagSize)...]
        guard let box = try? AES.GCM.SealedBox(nonce: Self.nonce(counter), ciphertext: body, tag: tag),
              let plaintext = try? AES.GCM.open(box, using: incoming.key(for: counter), authenticating: packet[..<Self.headerSize]),
              window.withLock({ $0.accept(counter) }) else { return nil }
        return Opened(counter: counter, sentAt: sentAt, plaintext: plaintext)
    }

    /// 同一把密钥下编号绝不重复，因此随机数也不重复。
    private static func nonce(_ counter: UInt64) -> AES.GCM.Nonce {
        var bytes = ByteWriter(capacity: 12)
        bytes.put(UInt32(0))
        bytes.put(counter)
        return try! AES.GCM.Nonce(data: bytes.bytes)
    }
}

/// 一个方向的密钥序列。每发满一定个数就换下一把，两端从同一个种子各自推出来，不用互相通知。
private final class KeySchedule: Sendable {
    private let master: SymmetricKey
    private let label: String
    private let packetsPerKey: UInt64
    /// 最近用过的两把。换钥前后，迟到的旧包和新包会交错到达。
    private let recent = Mutex<[(generation: UInt64, key: SymmetricKey)]>([])

    init(secret: Data, label: String, packetsPerKey: UInt64) {
        master = SymmetricKey(data: secret)
        self.label = label
        self.packetsPerKey = packetsPerKey
    }

    func key(for counter: UInt64) -> SymmetricKey {
        let generation = counter / packetsPerKey
        return recent.withLock { recent in
            if let found = recent.first(where: { $0.generation == generation }) { return found.key }
            let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: master, info: Data("\(label) \(generation)".utf8), outputByteCount: 32)
            if recent.count == 2 { recent.remove(at: recent[0].generation < recent[1].generation ? 0 : 1) }
            recent.append((generation, key))
            return key
        }
    }
}
