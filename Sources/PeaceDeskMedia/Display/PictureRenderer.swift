import CoreVideo
import PeaceDeskCore
import Foundation
import Metal
import simd

extension PictureColor {
    /// 显示这种画面的纹理用什么格式。
    public var textureFormat: MTLPixelFormat { self == .hdr ? .rgb10a2Unorm : .bgra8Unorm }
}

/// GPU 读完之前不能还的东西。这里只是拿着不放，不读写。
private final class Borrowed: @unchecked Sendable {
    /// 解码器的缓冲是循环用的，早还了会显示出下一帧的内容。
    private let picture: CVPixelBuffer?
    private var planes: [CVMetalTexture]
    /// 纹理是还到这里去的。窗口一关它就没人用了，要是比纹理先没，系统会在还的那一刻崩溃。
    private let textures: CVMetalTextureCache

    init(picture: CVPixelBuffer?, planes: [CVMetalTexture], textures: CVMetalTextureCache) { (self.picture, self.planes, self.textures) = (picture, planes, textures) }

    deinit { planes = [] }
}

/// 把解码出来的画面画进一张纹理：转颜色、缩放、四周留黑。由同一条队列依次调用。
public final class PictureRenderer {
    public let device: any MTLDevice
    private let queue: any MTLCommandQueue
    private let standard: any MTLRenderPipelineState
    private let hdr: any MTLRenderPipelineState
    private let textures: CVMetalTextureCache

    public init(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()) throws {
        var cache: CVMetalTextureCache?
        guard let device, let queue = device.makeCommandQueue(), CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess, let cache else {
            throw VideoError(action: String(localized: "启动 Metal"), status: kCVReturnUnsupported)
        }
        let library = try device.makeLibrary(source: PictureShader.source, options: nil), descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "pictureVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "pictureFragment")
        func pipeline(_ color: PictureColor) throws -> any MTLRenderPipelineState {
            descriptor.colorAttachments[0].pixelFormat = color.textureFormat
            return try device.makeRenderPipelineState(descriptor: descriptor)
        }
        // 两种都先建好：第一张 HDR 画面来的时候再编译，会卡住一下。
        standard = try pipeline(.standard)
        hdr = try pipeline(.hdr)
        self.device = device
        self.queue = queue
        textures = cache
    }

    /// 画好但不提交，由调用方安排何时上屏。没有画面时整块涂黑。
    ///
    /// 目标的格式必须是这张画面的 `textureFormat`。
    public func draw(_ picture: CVPixelBuffer?, zoom: PictureZoom = PictureZoom(), into target: any MTLTexture) throws -> any MTLCommandBuffer {
        let content = try picture.map { try prepare($0, zoom: zoom, for: target) }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        guard let commands = queue.makeCommandBuffer(), let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else {
            throw VideoError(action: String(localized: "显示画面"), status: kCVReturnError)
        }
        // 放大以后会伸到目标外面，系统不收这样的范围。
        if let content, case let shown = content.area.intersection(CGRect(x: 0, y: 0, width: target.width, height: target.height)), !shown.isEmpty {
            var uniforms = content.uniforms
            encoder.setRenderPipelineState(target.pixelFormat == PictureColor.hdr.textureFormat ? hdr : standard)
            encoder.setScissorRect(MTLScissorRect(x: Int(shown.minX), y: Int(shown.minY), width: Int(shown.width), height: Int(shown.height)))
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout.stride(ofValue: uniforms), index: 0)
            for (index, plane) in content.planes.enumerated() { encoder.setFragmentTexture(CVMetalTextureGetTexture(plane), index: index) }
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        encoder.endEncoding()
        let borrowed = Borrowed(picture: picture, planes: content?.planes ?? [], textures: textures)
        commands.addCompletedHandler { _ in withExtendedLifetime(borrowed) {} }
        return commands
    }

    /// 画面等比放进目标后占哪一块，整像素，左上角原点。鼠标位置换算也用它，两边才对得上。
    public static func placement(of picture: CGSize, in target: CGSize) -> CGRect {
        guard [picture.width, picture.height, target.width, target.height].allSatisfy({ $0 >= 1 && $0.isFinite }) else { return .zero }
        var scale = min(target.width / picture.width, target.height / picture.height)
        // 编码器只收偶数尺寸，窗口可以是奇数；全屏、分屏时窗口也收不到和那边的桌面分毫不差。只差一点点就留边，不为了补满把所有的字都插值得发糊。
        if scale > 1, scale < 1.02 { scale = 1 }
        let width = min(target.width, max(1, (picture.width * scale).rounded())), height = min(target.height, max(1, (picture.height * scale).rounded()))
        return CGRect(x: ((target.width - width) / 2).rounded(.down), y: ((target.height - height) / 2).rounded(.down), width: width, height: height)
    }

    /// 画面里真正有内容的部分，左上角原点。编码器会把画面补到块的整数倍，补出来的边不能显示。
    public static func visibleArea(of picture: CVPixelBuffer) -> CGRect {
        let width = CGFloat(CVPixelBufferGetWidth(picture)), height = CGFloat(CVPixelBufferGetHeight(picture))
        // 系统给的是左下角原点；数值来自码流，可能是任何东西。
        let clean = CVImageBufferGetCleanRect(picture)
        let left = clean.minX.rounded(.up), right = clean.maxX.rounded(.down), top = (height - clean.maxY).rounded(.up), bottom = (height - clean.minY).rounded(.down)
        guard left >= 0, top >= 0, right <= width, bottom <= height, right - left >= 1, bottom - top >= 1 else { return CGRect(x: 0, y: 0, width: width, height: height) }
        return CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    private func prepare(_ picture: CVPixelBuffer, zoom: PictureZoom, for target: any MTLTexture) throws -> (planes: [CVMetalTexture], area: CGRect, uniforms: PictureShader.Uniforms) {
        let format = CVPixelBufferGetPixelFormatType(picture), color = PictureColor(of: picture)
        guard target.pixelFormat == color.textureFormat, let (matrix, offset) = Self.conversion(from: format) else {
            throw VideoError(action: String(localized: "显示画面"), status: kCVReturnInvalidPixelFormat)
        }
        // 头文件要求定期调用，让缓存回收不再用的纹理。
        CVMetalTextureCacheFlush(textures, 0)
        let formats: [MTLPixelFormat] = color == .hdr ? [.r16Unorm, .rg16Unorm] : [.r8Unorm, .rg8Unorm]
        let planes = try formats.enumerated().map { index, format in
            var plane: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(nil, textures, picture, nil, format, CVPixelBufferGetWidthOfPlane(picture, index),
                                                                   CVPixelBufferGetHeightOfPlane(picture, index), index, &plane)
            guard status == kCVReturnSuccess, let plane else { throw VideoError(action: String(localized: "读取画面"), status: status) }
            return plane
        }
        let visible = Self.visibleArea(of: picture), area = zoom.placement(of: visible.size, in: CGSize(width: target.width, height: target.height))
        let uniforms = PictureShader.Uniforms(
            matrix: matrix, offset: offset, origin: SIMD2(Float(area.minX), Float(area.minY)),
            scale: SIMD2(Float(visible.width / area.width), Float(visible.height / area.height)), siting: Self.siting(of: picture),
            first: SIMD2(Int32(visible.minX), Int32(visible.minY)), last: SIMD2(Int32(visible.maxX) - 1, Int32(visible.maxY) - 1)
        )
        return (planes, area, uniforms)
    }

    /// 从纹理里读到的 0...1 换成 RGB：先加偏移，再乘矩阵。不支持的格式返回 nil。
    ///
    /// 结果是编码后的数值，不再做传递函数转换：被控端采集的就是 sRGB 或 PQ 数值，图层按同样的色彩空间解释。
    private static func conversion(from format: OSType) -> (matrix: simd_float3x3, offset: SIMD3<Float>)? {
        // 编码值的满量程、黑、白比黑高多少、色度的中点和跨度。10 位数据放在 16 位的高位。
        let full: Float, black: Float, range: Float, middle: Float, chroma: Float
        switch format {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange: (full, black, range, middle, chroma) = (255, 16, 219, 128, 224)
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: (full, black, range, middle, chroma) = (255, 0, 255, 128, 255)
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange: (full, black, range, middle, chroma) = (65_535 / 64, 64, 876, 512, 896)
        default: return nil
        }
        let isHDR = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let (red, blue): (Float, Float) = isHDR ? (0.2627, 0.0593) : (0.2126, 0.0722), green = 1 - red - blue
        let light = full / range, tint = full / chroma, cr = 2 - 2 * red, cb = 2 - 2 * blue
        return (simd_float3x3(columns: (SIMD3(repeating: light), SIMD3(0, -cb * blue / green, cb) * tint, SIMD3(cr, -cr * red / green, 0) * tint)),
                SIMD3(-black / full, -middle / full, -middle / full))
    }

    /// 一个色度像素管 2×2 个亮度像素，它的中心在哪由标签说明。读错半个亮度像素，彩色小字边上就会有杂色。
    private static func siting(of picture: CVPixelBuffer) -> SIMD2<Float> {
        let location = CVBufferCopyAttachment(picture, kCVImageBufferChromaLocationTopFieldKey, nil) as? String
        return switch location as CFString? {
        case kCVImageBufferChromaLocation_Center: SIMD2(0, 0)
        case kCVImageBufferChromaLocation_Top: SIMD2(0, 0.25)
        case kCVImageBufferChromaLocation_TopLeft: SIMD2(0.25, 0.25)
        case kCVImageBufferChromaLocation_Bottom: SIMD2(0, -0.25)
        case kCVImageBufferChromaLocation_BottomLeft: SIMD2(0.25, -0.25)
        // 没写标签时也按靠左算，系统编解码都是这个约定。
        default: SIMD2(0.25, 0)
        }
    }
}
