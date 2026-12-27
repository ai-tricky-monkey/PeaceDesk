import Foundation

public enum VirtualDisplayError: Error, Equatable, LocalizedError {
    case unsupported
    case invalidRequest(String)
    case helperFailed(String)
    /// 没有在规定时间内上线。
    case timedOut
    /// 换了身份重建之后，系统给的模式还是不对。
    case wrongMode(VirtualDisplayReading)
    case notMain

    public var errorDescription: String? {
        switch self {
        case .unsupported: "这个系统版本不支持虚拟屏"
        case .invalidRequest(let reason): "虚拟屏参数不对：\(reason)"
        case .helperFailed(let reason): "虚拟屏没有建成：\(reason)"
        case .timedOut: "虚拟屏没有按时上线"
        case .wrongMode(let mode): "系统给虚拟屏的模式不对：\(mode.width)×\(mode.height) 点，\(mode.pixelWidth)×\(mode.pixelHeight) 像素，\(mode.refreshRate) Hz\(mode.isMirrored ? "，正在镜像" : "")"
        case .notMain: "虚拟屏没能成为主屏"
        }
    }
}
