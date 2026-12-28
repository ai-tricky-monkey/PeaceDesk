import PeaceDeskCore
import SwiftUI

/// 文件面板：上面浏览那台 Mac 的文件夹，下面是收发的进度。
struct FilePanel: View {
    typealias Item = FilePanelModel.Item

    let model: RemoteSessionModel
    @State private var chosen: Set<String> = []
    /// 排好序的。
    @State private var listed: [Item] = []
    /// 路径太长，左边露不全。
    @State private var isPathCut = false
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    private var files: FilePanelModel { model.files }
    private var isConnected: Bool { model.phase == .connected }
    /// 那台 Mac 的主目录。
    private var home: String? { files.roots.first }

    var body: some View {
        VStack(spacing: 0) {
            navigation.disabled(!isConnected).padding(8)
            Divider()
            if let problem = files.problem { trouble(problem) }
            folder
            if let note {
                Divider()
                Text(verbatim: note).font(.callout).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
            }
            if !files.transfers.isEmpty {
                Divider()
                TransferList(model: model)
            }
        }
        .task(id: Contents(items: files.items, home: home)) {
            let sorted = await Self.listed(files.items, home: home)
            guard !Task.isCancelled else { return }
            listed = sorted
            // 换了文件夹，或者刷新后没有了的，不能还算选着，否则会取回看不见的东西。
            chosen.formIntersection(sorted.map(\.id))
        }
    }

    private struct Contents: Equatable { var items: [Item], home: String? }

    /// 平时不说话。
    private var note: String? {
        if !isConnected { return String(localized: "连上后才能浏览和取回") }
        let hidden = files.omitted + max(0, files.items.count - Self.most)
        return hidden > 0 ? String(localized: "东西太多，还有 \(hidden) 项没有列出来") : nil
    }

    // MARK: 路径

    private var navigation: some View {
        let levels = Self.levels(of: files.path, from: files.roots)
        return HStack(spacing: 2) {
            icon("chevron.up", String(localized: "上级文件夹")) { files.perform(.open(path: files.parent)) }.disabled(files.parent == nil)
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    ForEach(Array(levels.enumerated()), id: \.offset) { index, level in
                        let isHere = index == levels.count - 1
                        if index > 0 { Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(.tertiary).accessibilityHidden(true) }
                        Button { files.perform(.open(path: level.path)) } label: { Text(verbatim: level.name).fontWeight(isHere ? .semibold : nil).lineLimit(1) }
                            .foregroundStyle(isHere ? .primary : .secondary).help(level.path.asLabel)
                    }
                }
                .buttonStyle(.borderless)
            }
            .scrollIndicators(.never).defaultScrollAnchor(.trailing).defaultScrollAnchor(.leading, for: .alignment).frame(height: 24)
            .onScrollGeometryChange(for: Bool.self) { $0.visibleRect.minX > 1 } action: { isPathCut = $1 }
            // 淡出去，不切掉半个字。
            .mask { LinearGradient(stops: [.init(color: isPathCut ? .clear : .black, location: 0), .init(color: .black, location: 0.12)], startPoint: .leading, endPoint: .trailing) }
            .padding(.trailing, 4)
            // 路径的第一级就是现在这个位置，这里只放别的。
            ForEach(Array(files.roots.enumerated()).filter { $0.element != levels.first?.path }, id: \.offset) { _, root in
                let place = Self.place(root, among: files.roots)
                icon(place.symbol, place.name) { files.perform(.open(path: root)) }
            }
            icon("square.and.arrow.down", String(localized: "取回")) { files.perform(.fetch(listed.map(\.id).filter(chosen.contains))) }.disabled(chosen.isEmpty)
            icon("arrow.clockwise", String(localized: "刷新"), reopen).disabled(files.isLoading)
        }
    }

    private func icon(_ symbol: String, _ name: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 26, height: 24).contentShape(.rect) }.buttonStyle(.borderless).help(name).accessibilityLabel(name)
    }

    private func reopen() { files.perform(.open(path: files.path.isEmpty ? nil : files.path)) }

    private func trouble(_ problem: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(verbatim: problem.asLabel).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button("重试", action: reopen).controlSize(.small).disabled(!isConnected)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    // MARK: 文件夹里的东西

    private var folder: some View {
        FileTable(items: listed, folder: files.path, home: home, isConnected: isConnected, chosen: $chosen, open: open, fetch: { files.perform(.fetch($0.map(\.id))) }, deliver: files.deliver)
            // 新的还没来，眼前的仍是上一个文件夹：压暗一点。来得快就不闪这一下。
            .opacity(files.isLoading ? 0.5 : 1).animation(files.isLoading ? .easeOut(duration: reducesMotion ? 0 : 0.2).delay(0.3) : nil, value: files.isLoading)
            .overlay {
                if files.items.isEmpty, files.problem == nil, files.isLoading || !files.path.isEmpty { Text(files.isLoading ? "正在打开…" : "空文件夹").foregroundStyle(.secondary) }
            }
            .overlay { DropFrame(folderName: files.isReceivingDrop ? Wording.folderName(files.path, home: home) : nil) }
            .frame(minHeight: 120)
    }

    private func open() {
        if isConnected, let action = Self.action(for: chosen, in: listed) { files.perform(action) }
    }

    // MARK: 规则

    /// 一次最多列这么多，再多也没人翻，只会卡住。
    private nonisolated static let most = 5_000

    /// 文件夹在前，按显示的名字排，里面的数字按大小排。十万个要排一秒多，不能占着主线程，否则画面也跟着停。
    @concurrent nonisolated static func listed(_ items: [Item], home: String?) async -> [Item] {
        let named = items.map { (item: $0, name: Wording.standardFolderName($0.id, home: home) ?? $0.name) }
        return named.sorted { $0.item.isFolder != $1.item.isFolder ? $0.item.isFolder : $0.name.localizedStandardCompare($1.name) == .orderedAscending }.prefix(most).map(\.item)
    }

    /// 双击或按回车时做什么：一个文件夹就打开，其他都取回。
    static func action(for chosen: Set<String>, in items: [Item]) -> FileAction? {
        let chosen = items.filter { chosen.contains($0.id) }
        if chosen.count == 1, chosen[0].isFolder { return .open(path: chosen[0].id) }
        return chosen.isEmpty ? nil : .fetch(chosen.map(\.id))
    }

    /// 那台 Mac 让看的一个位置，叫什么、画成什么。
    static func place(_ root: String, among roots: [String]) -> (name: String, symbol: String) {
        if root == roots.first { return (String(localized: "主目录"), "house") }
        return switch root {
        case "/": (String(localized: "磁盘"), "internaldrive")
        case "/Volumes": (String(localized: "外接盘"), "externaldrive")
        default: ((root as NSString).lastPathComponent.asLabel, "folder")
        }
    }

    /// 路径的每一级，从它所在的那个位置画起：再往上那台 Mac 一律不让看，点了只会报错。路径来自对方，太深时只留靠后的几级。
    static func levels(of path: String, from roots: [String]) -> [(name: String, path: String)] {
        guard !path.isEmpty else { return [] }
        let names = path.split(separator: "/"), containing = roots.filter { names.starts(with: $0.split(separator: "/")) }
        // 哪个位置都不在里面的话，只有眼前这一级是确实打得开的。
        let root = containing.max { $0.utf8.count < $1.utf8.count } ?? path
        let inside = names.dropFirst(root.split(separator: "/").count), shown = inside.suffix(32)
        var levels = [(name: place(root, among: roots).name, path: root)], current = (root == "/" ? "" : root) + inside.dropLast(shown.count).map { "/" + $0 }.joined()
        for name in shown {
            current += "/" + name
            levels.append((Wording.standardFolderName(current, home: roots.first) ?? String(name).asLabel, current))
        }
        return levels
    }

    /// 还不知道总共多大时是 0。
    static func progress(done: Int64, total: Int64) -> Double { total > 0 ? min(max(Double(done) / Double(total), 0), 1) : 0 }
}

/// 拖着文件停在面板上时：框住文件夹那一块，写清楚松手会存到哪。
private struct DropFrame: View {
    /// nil 表示没有在拖。
    let folderName: String?
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        ZStack {
            if let folderName {
                // 底下的名单退到后面去，不和这句话搅在一起。
                RoundedRectangle(cornerRadius: 10).fill(.background.opacity(0.7)).strokeBorder(.tint, style: StrokeStyle(lineWidth: 3, dash: [10, 7])).padding(6)
                Text(verbatim: String(localized: "松手就存到「\(folderName)」")).lineLimit(1).truncationMode(.middle).padding(.horizontal, 14).padding(.vertical, 8).glassEffect(in: .capsule).padding(20)
            }
        }
        .animation(reducesMotion ? nil : folderName == nil ? .easeIn(duration: 0.15) : .easeOut(duration: 0.2), value: folderName)
        .allowsHitTesting(false)
    }
}

/// 收发的进度。
private struct TransferList: View {
    let model: RemoteSessionModel
    @State private var height = 0.0

    private var files: FilePanelModel { model.files }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("传输").font(.headline)
                Spacer()
                if files.transfers.contains(where: \.isComplete) {
                    Button("清除已完成") { files.perform(.clearFinished) }.controlSize(.small)
                } else if files.transfers.contains(where: \.hasEnded) {
                    Button("清空记录") { files.perform(.clearEnded) }.controlSize(.small)
                }
            }
            // 少的时候有多高占多高，多了才滚动。
            ScrollView { rows.onGeometryChange(for: Double.self) { $0.size.height } action: { height = $0 } }
                .scrollBounceBehavior(.basedOnSize).frame(maxHeight: min(height, 220))
        }
        .padding(12)
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 12) { ForEach(files.transfers.prefix(100)) { TransferRow(transfer: $0, model: model) } }
    }
}

private struct TransferRow: View {
    let transfer: FilePanelModel.Transfer
    let model: RemoteSessionModel
    @State private var showsSkipped = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            symbol.frame(width: 18, height: 20)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: transfer.name.asLabel).lineLimit(1).truncationMode(.middle).help(transfer.name.asLabel)
                    Spacer(minLength: 4)
                    action
                }
                .frame(minHeight: 20)
                if !transfer.hasEnded { ProgressView(value: FilePanel.progress(done: transfer.doneBytes, total: transfer.totalBytes)).progressViewStyle(.linear).controlSize(.small) }
                details.font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var details: some View {
        Text(verbatim: standing).monospacedDigit().fixedSize(horizontal: false, vertical: true).help(transfer.totalBytes > 0 ? amount : "")
        if transfer.yieldsToPicture {
            HStack(spacing: 6) {
                Text("正在看画面，先保证流畅").fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button("优先传文件") { perform(.prioritize(transfer.id)) }.controlSize(.small).fixedSize().help("这一批不再给画面让路，画面可能会卡")
            }
        }
        if let problem = transfer.revealProblem { Text(verbatim: String(localized: "没能显示：\(problem.asLabel)")).fixedSize(horizontal: false, vertical: true) }
        if !transfer.skipped.isEmpty { skipped }
    }

    private var perform: (FileAction) -> Void { model.files.perform }

    @ViewBuilder private var symbol: some View {
        if case .failed = transfer.state {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityLabel("没有传完")
        } else {
            Image(systemName: transfer.direction == .toHost ? "arrow.up.circle" : "arrow.down.circle").foregroundStyle(.secondary).accessibilityLabel(transfer.direction == .toHost ? "发送" : "取回")
        }
    }

    @ViewBuilder private var action: some View {
        if !transfer.hasEnded {
            icon("xmark.circle.fill", String(localized: "取消")) { perform(.cancel(transfer.id)) }
        } else if transfer.savedIn != nil {
            if transfer.direction == .fromHost {
                icon("magnifyingglass.circle.fill", String(localized: "在访达中显示")) { perform(.reveal(transfer.id)) }
            } else if model.abilities.contains(.revealsFiles) {
                icon("magnifyingglass.circle.fill", String(localized: "在那台 Mac 上显示")) { perform(.reveal(transfer.id)) }.disabled(model.phase != .connected)
            }
        }
    }

    private var amount: String { "\(Wording.size(transfer.doneBytes)) / \(Wording.size(transfer.totalBytes))" }

    private var standing: String {
        switch transfer.state {
        case .running(let speed):
            guard transfer.totalBytes > 0 else { return transfer.waitsFor.map { String(localized: "正在拿\($0)") } ?? String(localized: "正在清点") }
            let left = transfer.secondsLeft.map(Wording.timeLeft) ?? amount
            return speed > 0 ? "\(left) · \(Wording.speed(speed))" : left
        case .waitingToResume: return model.waitsForOwner && model.phase == .connected ? String(localized: "要再按一次指纹，才能接着传") : String(localized: "断线了，连上后接着传")
        case .finished:
            guard let folder = transfer.savedIn else { return String(localized: "传完了") }
            return transfer.direction == .toHost ? String(localized: "已存到那台 Mac 的「\(Wording.folderName(folder, home: model.files.roots.first))」") : String(localized: "已存到「\(Wording.folderName(folder, home: NSHomeDirectory()))」")
        // 箭头这时换成了叹号。不写明往哪边传，磁盘满了都不知道该清哪一台。
        case .failed(let reason): return transfer.direction == .toHost ? String(localized: "没有传到那台 Mac：\(reason.asLabel)") : String(localized: "没有取到这台 Mac：\(reason.asLabel)")
        case .cancelled: return String(localized: "已取消")
        }
    }

    private var skipped: some View {
        DisclosureGroup(isExpanded: $showsSkipped) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(transfer.skipped.prefix(50).enumerated()), id: \.offset) { Text(verbatim: $0.element.asLabel).lineLimit(2).truncationMode(.middle).help($0.element.asLabel) }
                if transfer.skipped.count > 50 { Text(verbatim: String(localized: "还有 \(transfer.skipped.count - 50) 项")) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text(verbatim: String(localized: "跳过了 \(transfer.skipped.count) 项"))
        }
    }

    private func icon(_ symbol: String, _ name: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(.body).foregroundStyle(.secondary).frame(width: 20, height: 20).contentShape(.rect) }.buttonStyle(.borderless).help(name).accessibilityLabel(name)
    }
}
