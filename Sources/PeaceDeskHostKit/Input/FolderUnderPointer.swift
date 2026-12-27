import AppKit
@preconcurrency import ApplicationServices

/// 主控端的人拖着文件停在画面上，那里是访达的哪个文件夹。只看不碰，要「辅助功能」授权。
struct FolderUnderPointer: Sendable {
    /// 问访达要等它回话，不占大家共用的线程。
    private static let queue = DispatchQueue(label: "peacedesk.input.folder", qos: .userInitiated)
    let desktop: URL

    /// - Parameter screen: 正在看的那块屏。
    /// - Returns: 存进哪个文件夹，和它占着这块屏的哪一块（0 到 1）。那里不是访达、认不出来、访达没反应，都是 nil。
    func find(at point: CGPoint, on screen: CGRect) async -> (folder: URL, area: CGRect)? {
        let found = await withCheckedContinuation { answer in Self.queue.async { answer.resume(returning: find(at: point)) } }
        return found.map { ($0.folder, Self.portion($0.area, of: screen)) }
    }

    /// 这一块占着屏幕的哪里，0 到 1。露在屏幕外面的不算。
    static func portion(_ area: CGRect, of screen: CGRect) -> CGRect {
        let area = area.intersection(screen)
        guard !area.isEmpty else { return .zero }
        return CGRect(x: (area.minX - screen.minX) / screen.width, y: (area.minY - screen.minY) / screen.height, width: area.width / screen.width, height: area.height / screen.height)
    }

    private func find(at point: CGPoint) -> FinderPlace? {
        let screen = AXUIElementCreateSystemWide(), deadline = ContinuousClock.now + .milliseconds(400)
        var hit: AXUIElement?, owner: pid_t = 0
        // 人正拖着，访达没反应就不等了。
        AXUIElementSetMessagingTimeout(screen, 0.25)
        guard AXUIElementCopyElementAtPosition(screen, Float(point.x), Float(point.y), &hit) == .success, let hit, AXUIElementGetPid(hit, &owner) == .success,
              NSRunningApplication(processIdentifier: owner)?.bundleIdentifier == "com.apple.finder" else { return nil }
        let place = FinderPlace(under: SystemElement(raw: hit, deadline: deadline), desktop: desktop)
        // 中途超时的话，看到的不全，可能认错。
        return ContinuousClock.now < deadline ? place : nil
    }
}

/// 辅助功能看到的一个界面元素。
protocol InterfaceElement: Equatable {
    var role: String { get }
    /// 屏幕坐标，左上角是原点。
    var frame: CGRect { get }
    /// 访达里代表一个文件或文件夹的那一项才有。
    var file: URL? { get }
    var parent: Self? { get }
    var selectedChildren: [Self] { get }
    /// 只要前几个：一个文件夹里可能有几万项。
    func children(upTo count: Int) -> [Self]
}

/// 访达里能放东西的一个地方。
///
/// 访达里每一项都带着自己的文件地址，窗口和列表却不带，所以开着的是哪个文件夹，要靠里面的第一项来认。
/// 空文件夹只有在分栏里认得出来：它就是前一栏选中的那一项。
struct FinderPlace {
    private static let lists: Set = [kAXListRole, kAXOutlineRole, kAXTableRole]
    /// 到了这些就不再往外找：再往外能找到的，是别的栏、边栏里的东西。
    private static let bounds: Set = [kAXToolbarRole, kAXSplitGroupRole, kAXBrowserRole]

    var folder: URL
    /// 该框住的那一块，屏幕坐标。
    var area: CGRect

    /// - Parameter hit: 鼠标所在的位置最里面的那个元素。
    init?<Element: InterfaceElement>(under hit: Element, desktop: URL) {
        var path = [hit]
        while let last = path.last, ![kAXWindowRole, kAXApplicationRole].contains(last.role) {
            guard path.count < 16, let parent = last.parent else { return nil }
            path.append(parent)
        }
        let roles = path.map(\.role), isDesktop = roles.suffix(2) == [kAXScrollAreaRole, kAXApplicationRole]
        // 菜单栏也直接归应用管。
        guard isDesktop || roles.last == kAXWindowRole else { return nil }
        /// 从里往外数第几层，代表一项还是装着许多项。里面只有一个文件时，看它外面是什么才分得清。
        func isItem(_ index: Int, _ files: [URL]) -> Bool {
            files.count == 1 && !Self.lists.contains(roles[index]) && ![roles[index], roles[index + 1]].contains(kAXScrollAreaRole)
        }
        var file: URL?
        for index in path.indices.dropLast() {
            // 分栏外面的那一层滚动区装着所有的栏，点在它上面的是最后一栏右边的空白。
            guard !Self.bounds.contains(roles[index]), roles[index + 1] != kAXBrowserRole else { return nil }
            let element = path[index], files = Self.firstFiles(in: element)
            if isItem(index, files) {
                guard file == nil else { continue }
                file = files[0]
                guard Self.isFolder(files[0]) else { continue }
                // 框住整行，不只是名字。
                let whole = path.indices[index...].dropLast().prefix { isItem($0, Self.firstFiles(in: path[$0])) }.last ?? index
                (folder, area) = (files[0], path[whole].frame)
                return
            }
            let isList = Self.lists.contains(roles[index])
            guard !files.isEmpty || isList || element.children(upTo: 4).contains(where: { Self.lists.contains($0.role) }) else { continue }
            let found = file?.deletingLastPathComponent() ?? (isDesktop ? desktop : files.isEmpty ? Self.chosenBefore(isList ? path[index + 1] : element) : Self.commonFolder(of: files))
            guard let found else { return nil }
            // 列表比窗口长时，只框看得见的那一截。
            (folder, area) = (found, path[(roles[index...].firstIndex(of: kAXScrollAreaRole) ?? index)].frame)
            return
        }
        // 桌面上什么都没有。
        guard isDesktop else { return nil }
        (folder, area) = (file?.deletingLastPathComponent() ?? desktop, path[path.count - 2].frame)
    }

    /// 里面的前两个文件，连它自己算在内。访达里每一项的地址都很浅，不用往深处找。
    private static func firstFiles<Element: InterfaceElement>(in element: Element) -> [URL] {
        var files: [URL] = [], looked = 0
        func look(_ element: Element, depth: Int) {
            looked += 1
            if let file = element.file, !files.contains(where: { $0.path == file.path }) { files.append(file) }
            guard depth < 4 else { return }
            for child in element.children(upTo: 4) where files.count < 2 && looked < 40 { look(child, depth: depth + 1) }
        }
        look(element, depth: 0)
        return files
    }

    /// 列着的是同一个文件夹里的，才说得出是哪个：搜索结果来自各处。展开着的文件夹，后面跟着的是它里面的。
    private static func commonFolder(of files: [URL]) -> URL? {
        let folder = files[0].deletingLastPathComponent()
        return files.dropFirst().allSatisfy { [folder.path, files[0].path].contains($0.deletingLastPathComponent().path) } ? folder : nil
    }

    private static func isFolder(_ url: URL) -> Bool {
        let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
        return values?.isDirectory == true && values?.isPackage != true
    }

    /// 分栏里空着的一栏，开着的是前一栏选中的那个文件夹。
    private static func chosenBefore<Element: InterfaceElement>(_ column: Element) -> URL? {
        guard column.role == kAXScrollAreaRole, let all = column.parent, all.parent?.role == kAXBrowserRole else { return nil }
        let columns = all.children(upTo: 40).filter { $0.role == kAXScrollAreaRole }
        guard let index = columns.firstIndex(of: column), index > 0, let list = columns[index - 1].children(upTo: 4).first(where: { lists.contains($0.role) }) else { return nil }
        let chosen = list.selectedChildren
        guard chosen.count == 1, let file = firstFiles(in: chosen[0]).first, isFolder(file) else { return nil }
        return file
    }
}

/// 系统给的一个元素。
private struct SystemElement: InterfaceElement {
    let raw: AXUIElement
    /// 过了这时就不再问，当作什么都没有。
    let deadline: ContinuousClock.Instant

    static func == (one: Self, other: Self) -> Bool { CFEqual(one.raw, other.raw) }

    var role: String { read(kAXRoleAttribute) as? String ?? "" }
    var file: URL? { (read(kAXURLAttribute) as? NSURL)?.filePathURL }
    var parent: Self? {
        guard let value = read(kAXParentAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return Self(raw: value as! AXUIElement, deadline: deadline)
    }
    var frame: CGRect {
        var frame = CGRect.zero
        if let value = read("AXFrame"), CFGetTypeID(value) == AXValueGetTypeID() { AXValueGetValue(value as! AXValue, .cgRect, &frame) }
        return frame
    }
    var selectedChildren: [Self] { elements(read(kAXSelectedChildrenAttribute)) }

    func children(upTo count: Int) -> [Self] {
        var found: CFArray?
        guard ContinuousClock.now < deadline, AXUIElementCopyAttributeValues(raw, kAXChildrenAttribute as CFString, 0, count, &found) == .success else { return [] }
        return elements(found)
    }

    private func read(_ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard ContinuousClock.now < deadline, AXUIElementCopyAttributeValue(raw, attribute as CFString, &value) == .success else { return nil }
        return value
    }

    private func elements(_ value: CFTypeRef?) -> [Self] { (value as? [AXUIElement] ?? []).map { Self(raw: $0, deadline: deadline) } }
}
