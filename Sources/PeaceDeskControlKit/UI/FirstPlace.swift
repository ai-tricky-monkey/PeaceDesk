import CoreGraphics

/// 多开的窗口头一次放在哪。以后照人摆的来，不再用它。
enum FirstPlace {
    /// 最长的一边连这么多都没有就看不清了，宁可盖住别的窗口一角。
    static let smallest = 480.0

    /// - Parameters:
    ///   - picture: 那块屏多大，只看它的形状。
    ///   - titleBar: 标题栏多高。
    ///   - windows: 已经开着的窗口，不盖住它们。
    ///   - areas: 这台 Mac 每块屏上能放窗口的地方，主窗口在的那块在最前。
    /// - Returns: 连标题栏一起的位置。
    static func frame(for picture: CGSize, titleBar: CGFloat, beside windows: [CGRect], in areas: [CGRect]) -> CGRect? {
        guard let home = areas.first, picture.width > 0, picture.height > 0 else { return nil }
        // 尺寸是那台 Mac 说的，太离谱的话窗口会细成一条。
        let ratio = min(5, max(0.2, picture.width / picture.height))
        func fit(_ room: CGSize) -> CGSize {
            let width = max(0, min(room.width, (room.height - titleBar) * ratio)).rounded(.down)
            return CGSize(width: width, height: (width / ratio).rounded(.down) + titleBar)
        }
        /// 这块屏上空着的地方，哪里放得最大就放哪里，最多占这块屏的八成。
        func roomiest(in area: CGRect) -> CGRect? {
            let places = rooms(in: area, around: windows).map { room in
                let size = fit(CGSize(width: min(room.width, area.width * 0.8), height: min(room.height, area.height * 0.8)))
                return CGRect(x: (room.midX - size.width / 2).rounded(), y: (room.midY - size.height / 2).rounded(), width: size.width, height: size.height)
            }
            return places.filter { max($0.width, $0.height) >= smallest }.max { $0.width < $1.width }
        }
        // 有第二块屏就放过去。
        if let place = areas.dropFirst().compactMap(roomiest).max(by: { $0.width < $1.width }) ?? roomiest(in: home) { return place }
        // 哪块屏都占满了。缩小一点放在主窗口这块屏的角上，挑盖住得最少的那个角。
        let size = fit(CGSize(width: home.width * 0.45, height: home.height * 0.45))
        let corners = [home.maxX - size.width, home.minX].flatMap { x in [home.minY, home.maxY - size.height].map { CGRect(origin: CGPoint(x: x, y: $0), size: size) } }
        func covered(_ place: CGRect) -> CGFloat { windows.map { $0.intersection(place) }.reduce(0) { $0 + $1.width * $1.height } }
        return corners.min { covered($0) < covered($1) }
    }

    /// 大小定死了的窗口：左上角还在 `old` 那里，露到外面才往回挪。那块屏放不下，就换到放得下的一块。
    static func frame(of size: CGSize, from old: CGRect, in areas: [CGRect]) -> CGRect {
        var frame = CGRect(x: old.minX, y: old.maxY - size.height, width: size.width, height: size.height)
        let roomy = areas.filter { $0.width >= size.width && $0.height >= size.height }
        func shared(_ area: CGRect) -> CGFloat {
            let shared = area.intersection(old)
            return shared.width * shared.height
        }
        guard let area = (roomy.isEmpty ? areas : roomy).max(by: { shared($0) < shared($1) }) else { return frame }
        frame.origin.x = max(area.minX, min(frame.minX, area.maxX - size.width))
        // 哪块都放不下时，标题栏要露着。
        frame.origin.y = min(max(frame.minY, area.minY), area.maxY - size.height)
        return frame
    }

    /// 空着的地方，每一处都尽量大，彼此可以重叠。
    private static func rooms(in area: CGRect, around windows: [CGRect]) -> [CGRect] {
        windows.reduce([area]) { rooms, window in
            rooms.flatMap { room -> [CGRect] in
                let taken = room.intersection(window)
                guard !taken.isEmpty else { return [room] }
                return [CGRect(x: room.minX, y: room.minY, width: taken.minX - room.minX, height: room.height),
                        CGRect(x: taken.maxX, y: room.minY, width: room.maxX - taken.maxX, height: room.height),
                        CGRect(x: room.minX, y: room.minY, width: room.width, height: taken.minY - room.minY),
                        CGRect(x: room.minX, y: taken.maxY, width: room.width, height: room.maxY - taken.maxY)].filter { !$0.isEmpty }
            }
        }
    }
}
