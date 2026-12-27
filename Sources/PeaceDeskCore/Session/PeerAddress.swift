/// 局域网和私有网络用的地址。被控端不理会别处来的连接，在解析内容之前就丢掉。
///
/// 这不是认证，只是缩小暴露面：家里有公网 IPv6 时，端口可能直接暴露在互联网上。
public enum PeerAddress {
    /// - Parameter bytes: 4 字节 IPv4 或 16 字节 IPv6，网络字节序。
    public static func isPrivate(_ bytes: [UInt8]) -> Bool {
        switch bytes.count {
        case 4:
            switch (bytes[0], bytes[1]) {
            case (10, _), (127, _), (192, 168), (169, 254): true
            case (172, 16...31): true
            // 运营商级地址段，Tailscale 一类私有网络用它。
            case (100, 64...127): true
            default: false
            }
        case 16:
            if bytes.prefix(10).allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF {
                isPrivate(Array(bytes[12...]))
            } else if bytes.prefix(15).allSatisfy({ $0 == 0 }) {
                bytes[15] == 1
            } else {
                bytes[0] & 0xFE == 0xFC || (bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80)
            }
        default:
            false
        }
    }
}
