import ApplicationServices
@testable import PeaceDeskHostKit
import XCTest

/// 鼠标底下是访达的哪个文件夹。分栏、边栏和桌面的层次照 macOS 26.7.1 的访达实际量到的搭；列表和图标两种照辅助功能的惯例搭，没在真的访达上核对过。
final class FolderUnderPointerTests: XCTestCase {
    private final class Element: InterfaceElement {
        let role: String, frame: CGRect, file: URL?
        var selectedChildren: [Element] = []
        private(set) weak var parent: Element?
        private let all: [Element]

        init(_ role: String, _ frame: CGRect = .zero, file: URL? = nil, _ children: [Element] = []) {
            (self.role, self.frame, self.file, all) = (role, frame, file, children)
            for child in children { child.parent = self }
        }

        /// 占着哪里不重要的。
        convenience init(_ role: String, _ children: [Element]) { self.init(role, .zero, children) }

        static func == (one: Element, other: Element) -> Bool { one === other }
        func children(upTo count: Int) -> [Element] { Array(all.prefix(count)) }
    }

    /// 真的有这些，才分得出哪个是文件夹。
    private let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "peacedesk-pointer-\(UUID().uuidString)")
    private var desktop: URL { home.appending(path: "Desktop") }
    private var contracts: URL { home.appending(path: "文稿/合同") }
    private var report: URL { home.appending(path: "文稿/报告.pdf") }
    private var program: URL { home.appending(path: "文稿/小工具.app") }
    /// 窗口要一直拿着：里面的只记得外面的，不留住它。
    private var windows: [Element] = []

    override func setUp() async throws {
        for folder in [desktop, contracts, program, home.appending(path: "文稿/空的")] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try Data().write(to: report)
        addTeardownBlock { [home] in try? FileManager.default.removeItem(at: home) }
    }

    private func place(under element: Element) -> (folder: URL, area: CGRect)? {
        FinderPlace(under: element, desktop: desktop).map { ($0.folder, $0.area) }
    }

    private func assertPlace(under element: Element, _ folder: URL?, _ area: CGRect? = nil, _ why: String = "", line: UInt = #line) {
        let found = place(under: element)
        XCTAssertEqual(found?.folder.path, folder?.path, why, line: line)
        if let area { XCTAssertEqual(found?.area, area, why, line: line) }
    }

    // MARK: 分栏

    /// 一项：图标和名字，名字上带着文件的地址。
    private func cell(_ file: URL, _ frame: CGRect) -> (whole: Element, name: Element) {
        let name = Element(kAXTextFieldRole, frame.insetBy(dx: 20, dy: 2), file: file)
        return (Element(kAXGroupRole, frame, [Element(kAXImageRole), name]), name)
    }

    private struct Browser {
        var names: [[Element]] = [], lists: [Element] = [], columns: [Element] = [], blank: Element, sidebarRow: Element, toolbarButton: Element
    }

    /// 几栏的窗口，前一栏选中的是后一栏开着的那个。
    private func browser(_ contents: [[URL]]) -> Browser {
        var names: [[Element]] = [], lists: [Element] = [], columns: [Element] = []
        for (number, files) in contents.enumerated() {
            let left = 200 + 200 * Double(number), cells = files.enumerated().map { cell($1, CGRect(x: left, y: 100 + 20 * Double($0), width: 200, height: 20)) }
            // 列表比看得见的那一截长。
            let list = Element(kAXListRole, CGRect(x: left, y: 100, width: 200, height: 9_000), cells.map(\.whole))
            if number + 1 < contents.count, let next = contents[number + 1].first?.deletingLastPathComponent() ?? files.last {
                list.selectedChildren = cells.filter { $0.name.file?.path == next.path }.map(\.whole)
            }
            names.append(cells.map(\.name))
            lists.append(list)
            columns.append(Element(kAXScrollAreaRole, CGRect(x: left, y: 100, width: 200, height: 400), [list, Element(kAXScrollBarRole)]))
        }
        let blank = Element(kAXScrollAreaRole, CGRect(x: 200, y: 100, width: 900, height: 400), columns)
        let sidebarRow = Element(kAXStaticTextRole), toolbarButton = Element(kAXButtonRole)
        let sidebar = Element(kAXScrollAreaRole, [Element(kAXOutlineRole, [Element(kAXRowRole, [Element(kAXCellRole, [sidebarRow])])])])
        windows.append(Element(kAXWindowRole, [Element(kAXSplitGroupRole, [sidebar, Element(kAXBrowserRole, [blank])]), Element(kAXToolbarRole, [Element(kAXGroupRole, [toolbarButton])])]))
        return Browser(names: names, lists: lists, columns: columns, blank: blank, sidebarRow: sidebarRow, toolbarButton: toolbarButton)
    }

    func testAFolderInAColumn() {
        let window = browser([[contracts, report, program]])
        assertPlace(under: window.names[0][0], contracts, CGRect(x: 200, y: 100, width: 200, height: 20), "框住整行，不只是名字")
        assertPlace(under: window.names[0][0].parent!, contracts, CGRect(x: 200, y: 100, width: 200, height: 20), "停在名字旁边也算这一行")
    }

    /// 停在文件上，就是放进它所在的文件夹；应用和文稿包看着是一个文件，不能往里放。
    func testAFileMeansTheFolderItIsIn() {
        let window = browser([[contracts, report, program]]), column = CGRect(x: 200, y: 100, width: 200, height: 400)
        assertPlace(under: window.names[0][1], home.appending(path: "文稿"), column)
        assertPlace(under: window.names[0][2], home.appending(path: "文稿"), column)
    }

    func testBlankSpaceInAColumn() {
        let window = browser([[home.appending(path: "文稿")], [contracts, report]])
        assertPlace(under: window.lists[1], home.appending(path: "文稿"), CGRect(x: 400, y: 100, width: 200, height: 400), "只框看得见的那一截")
        assertPlace(under: window.columns[1], home.appending(path: "文稿"))
        assertPlace(under: window.lists[0], home, nil, "只有一项的栏，空白处也不是那一项")
        assertPlace(under: window.columns[0], home, nil)
    }

    /// 空文件夹里一项都没有，靠前一栏选中了谁来认。
    func testAnEmptyFolderInTheLastColumn() {
        let empty = home.appending(path: "文稿/空的"), window = browser([[contracts, empty], []]), column = CGRect(x: 400, y: 100, width: 200, height: 400)
        assertPlace(under: window.lists[1], empty, column)
        assertPlace(under: window.columns[1], empty, column)
        window.lists[0].selectedChildren = []
        assertPlace(under: window.lists[1], nil, nil, "认不出来就不猜")
    }

    func testNothingToTheRightOfTheLastColumn() {
        assertPlace(under: browser([[contracts, report]]).blank, nil)
    }

    func testSidebarAndToolbarAreNotFolders() {
        let window = browser([[contracts, report]])
        assertPlace(under: window.sidebarRow, nil)
        assertPlace(under: window.toolbarButton, nil)
    }

    // MARK: 列表和图标

    /// 一行有好几格，只有名字那一格带着文件的地址。
    private func list(_ files: [URL]) -> (rows: [Element], sizes: [Element], outline: Element) {
        let sizes = files.map { _ in Element(kAXStaticTextRole) }
        let rows = files.enumerated().map { number, file in
            Element(kAXRowRole, CGRect(x: 200, y: 100 + 20 * Double(number), width: 600, height: 20), [Element(kAXCellRole, [Element(kAXTextFieldRole, file: file)]), Element(kAXCellRole, [sizes[number]])])
        }
        let outline = Element(kAXOutlineRole, CGRect(x: 200, y: 100, width: 600, height: 9_000), rows)
        windows.append(Element(kAXWindowRole, [Element(kAXSplitGroupRole, [Element(kAXScrollAreaRole, CGRect(x: 200, y: 100, width: 600, height: 400), [outline])])]))
        return (rows, sizes, outline)
    }

    func testAList() {
        let window = list([contracts, report])
        assertPlace(under: window.sizes[0], contracts, CGRect(x: 200, y: 100, width: 600, height: 20), "停在大小那一格也是这一行")
        assertPlace(under: window.sizes[1], home.appending(path: "文稿"), CGRect(x: 200, y: 100, width: 600, height: 400))
        assertPlace(under: window.outline, home.appending(path: "文稿"))
    }

    /// 展开着的文件夹后面跟着它里面的，空白处仍然是外面这一层。
    func testAnExpandedFolder() {
        assertPlace(under: list([contracts, contracts.appending(path: "一.pdf")]).outline, home.appending(path: "文稿"))
    }

    /// 搜索结果来自各处，空白处不是任何一个文件夹。
    func testSearchResults() {
        let window = list([report, desktop.appending(path: "截图.png")])
        assertPlace(under: window.outline, nil)
        assertPlace(under: window.sizes[0], home.appending(path: "文稿"), nil, "停在某一项上说得出来")
    }

    func testIcons() {
        let icons = [contracts, report].enumerated().map { Element(kAXImageRole, CGRect(x: 200 + 100 * Double($0), y: 100, width: 80, height: 90), file: $1) }
        let list = Element(kAXListRole, icons)
        windows.append(Element(kAXWindowRole, [Element(kAXSplitGroupRole, [Element(kAXScrollAreaRole, CGRect(x: 200, y: 100, width: 600, height: 400), [list])])]))
        assertPlace(under: icons[0], contracts, CGRect(x: 200, y: 100, width: 80, height: 90))
        assertPlace(under: icons[1], home.appending(path: "文稿"), CGRect(x: 200, y: 100, width: 600, height: 400))
        assertPlace(under: list, home.appending(path: "文稿"))
    }

    // MARK: 桌面

    func testTheDesktop() {
        let whole = CGRect(x: 0, y: 0, width: 1728, height: 1117), disk = URL(fileURLWithPath: "/", isDirectory: true), photo = desktop.appending(path: "截图.png")
        let icons = [disk, photo].map { Element(kAXImageRole, CGRect(x: 1600, y: 40, width: 100, height: 100), file: $0) }
        let group = Element(kAXGroupRole, whole, icons), area = Element(kAXScrollAreaRole, whole, [group])
        windows.append(Element(kAXApplicationRole, [area]))
        assertPlace(under: icons[0], disk, CGRect(x: 1600, y: 40, width: 100, height: 100))
        assertPlace(under: icons[1], desktop, whole)
        assertPlace(under: group, desktop, whole)
        assertPlace(under: area, desktop, whole)
    }

    func testAnEmptyOrNearlyEmptyDesktop() {
        for files in [[], [contracts]] {
            let group = Element(kAXGroupRole, files.map { Element(kAXImageRole, file: $0) }), area = Element(kAXScrollAreaRole, [group])
            windows.append(Element(kAXApplicationRole, [area]))
            assertPlace(under: group, desktop, nil, "\(files.count) 项")
            assertPlace(under: area, desktop, nil, "\(files.count) 项")
        }
    }

    /// 菜单栏、拖着时跟着鼠标的图标也归访达，它们不在任何窗口里。
    func testTheMenuBarIsNotTheDesktop() {
        let item = Element(kAXMenuBarItemRole), bar = Element(kAXMenuBarRole, [item])
        windows.append(Element(kAXApplicationRole, [bar]))
        assertPlace(under: item, nil)
        assertPlace(under: bar, nil)
        assertPlace(under: Element(kAXImageRole), nil, nil, "找不到外面是什么")
    }

    // MARK: 占着屏幕的哪里

    func testThePortionOfTheScreen() {
        let screen = CGRect(x: -2000, y: 100, width: 2000, height: 1000)
        XCTAssertEqual(FolderUnderPointer.portion(CGRect(x: -1500, y: 350, width: 500, height: 250), of: screen), CGRect(x: 0.25, y: 0.25, width: 0.25, height: 0.25))
        XCTAssertEqual(FolderUnderPointer.portion(CGRect(x: -500, y: 600, width: 1000, height: 1000), of: screen), CGRect(x: 0.75, y: 0.5, width: 0.25, height: 0.5), "露在外面的不算")
        XCTAssertEqual(FolderUnderPointer.portion(CGRect(x: 10, y: 0, width: 100, height: 100), of: screen), .zero)
    }
}
