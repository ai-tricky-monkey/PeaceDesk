import AppKit
import PeaceDeskCore
import SwiftUI
import UniformTypeIdentifiers

/// 文件夹里的东西，选了几个就能拖几个到访达里。
///
/// 用系统的表格，不用 SwiftUI 的列表：那边拖不出还没取回来的文件。
struct FileTable: NSViewRepresentable {
    typealias Item = FilePanelModel.Item

    let items: [Item]
    /// 现在在哪个文件夹。换了就从头看起，只是刷新就留在原处。
    let folder: String
    /// 那台 Mac 的主目录在哪，里面的几个标准文件夹要写中文名。
    let home: String?
    let isConnected: Bool
    @Binding var chosen: Set<String>
    /// 双击，或者选好了按回车。
    let open: () -> Void
    let fetch: ([Item]) -> Void
    let deliver: @MainActor @Sendable (_ path: String, _ destination: URL) async throws -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = context.coordinator.table, scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.horizontalScrollElasticity = .none
        scroll.drawsBackground = false
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) { context.coordinator.show(self) }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        let table = Table()
        private var shown: FileTable
        private var isUpdating = false

        init(_ shown: FileTable) {
            self.shown = shown
            super.init()
            table.addTableColumn(NSTableColumn(identifier: FileCell.identifier))
            table.headerView = nil
            table.style = .inset
            table.rowHeight = 40
            table.backgroundColor = .clear
            table.allowsMultipleSelection = true
            table.setAccessibilityLabel(String(localized: "文件"))
            (table.dataSource, table.delegate, table.target) = (self, self, self)
            table.doubleAction = #selector(open)
            table.pressReturn = { [weak self] in self?.shown.open() }
            let menu = NSMenu()
            menu.delegate = self
            menu.autoenablesItems = false
            menu.addItem(withTitle: String(localized: "取回"), action: #selector(fetchPointed), keyEquivalent: "").target = self
            table.menu = menu
            // 只许复制。拖回自己的窗口里不收。
            table.setDraggingSourceOperationMask(.copy, forLocal: false)
            table.setDraggingSourceOperationMask([], forLocal: true)
        }

        func show(_ next: FileTable) {
            let before = shown
            shown = next
            // 这时改选中的，是照着界面的状态来，不能再报回去。
            isUpdating = true
            defer { isUpdating = false }
            if before.items != next.items || before.home != next.home { table.reloadData() }
            if before.folder != next.folder { table.scroll(.zero) }
            // 传文件时这里一秒来十次，先看要不要改，不必每次把几千项都过一遍。
            guard Set(selected.map(\.id)) != next.chosen else { return }
            table.selectRowIndexes(IndexSet(next.items.indices.filter { next.chosen.contains(next.items[$0].id) }), byExtendingSelection: false)
        }

        private var selected: [Item] { table.selectedRowIndexes.filter(shown.items.indices.contains).map { shown.items[$0] } }

        func numberOfRows(in tableView: NSTableView) -> Int { shown.items.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let cell = tableView.makeView(withIdentifier: FileCell.identifier, owner: nil) as? FileCell ?? FileCell()
            cell.show(shown.items[row], home: shown.home)
            return cell
        }

        func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? { shown.items[row].shownName(home: shown.home) }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isUpdating else { return }
            shown.chosen = Set(selected.map(\.id))
        }

        /// 没连上时拖不动：松了手却一直不来，不如一开始就不让拖。
        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            guard shown.isConnected else { return nil }
            let item = shown.items[row], deliver = shown.deliver
            return RemoteFilePromise.provider(name: item.name, isFolder: item.isFolder) { try await deliver(item.id, $0) }
        }

        @objc private func open() { if table.clickedRow >= 0 { shown.open() } }

        // MARK: 右键菜单

        /// 点在选着的上面就是选着的全部，否则只是点的那一个。
        private var pointed: [Item] {
            guard shown.items.indices.contains(table.clickedRow) else { return [] }
            return table.selectedRowIndexes.contains(table.clickedRow) ? selected : [shown.items[table.clickedRow]]
        }

        func menuNeedsUpdate(_ menu: NSMenu) { menu.items.first?.isEnabled = shown.isConnected && !pointed.isEmpty }

        @objc private func fetchPointed() { shown.fetch(pointed) }
    }

    final class Table: NSTableView {
        var pressReturn: () -> Void = {}

        override func keyDown(with event: NSEvent) {
            if event.keyCode == 36 || event.keyCode == 76 { pressReturn() } else { super.keyDown(with: event) }
        }
    }
}

extension FilePanelModel.Item {
    func shownName(home: String?) -> String { Wording.standardFolderName(id, home: home) ?? name.asLabel }
}

/// 一项：图标、名字，下面一行是大小和修改时间。
private final class FileCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("file")

    private let icon = NSImageView(), name = NSTextField(labelWithString: ""), detail = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        // 拖动时跟着鼠标走的图，系统照这两个画。
        (imageView, textField) = (icon, name)
        name.lineBreakMode = .byTruncatingMiddle
        detail.lineBreakMode = .byTruncatingTail
        detail.font = .preferredFont(forTextStyle: .subheadline)
        detail.textColor = .secondaryLabelColor
        for view in [icon, name, detail] {
            view.translatesAutoresizingMaskIntoConstraints = false
            // 选中时系统只替直接放在里面的文字换颜色，所以不套一层。
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor), icon.centerYAnchor.constraint(equalTo: centerYAnchor), icon.widthAnchor.constraint(equalToConstant: 26), icon.heightAnchor.constraint(equalToConstant: 26),
            name.bottomAnchor.constraint(equalTo: centerYAnchor, constant: 1), detail.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 1)
        ] + [name, detail].flatMap { label in
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return [label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8), label.trailingAnchor.constraint(equalTo: trailingAnchor)]
        })
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ item: FilePanelModel.Item, home: String?) {
        name.stringValue = item.shownName(home: home)
        // 名字太长时看全名；换成了中文名的，看磁盘上真正叫什么。
        name.toolTip = item.name.asLabel
        detail.stringValue = (item.isFolder ? "" : Wording.size(item.bytes) + " · ") + Wording.moment(item.modifiedAt, standsAlone: true)
        icon.image = NSWorkspace.shared.icon(for: item.isFolder ? .folder : UTType(filenameExtension: (item.name as NSString).pathExtension) ?? .data)
    }
}
