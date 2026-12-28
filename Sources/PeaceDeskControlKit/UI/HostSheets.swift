import PeaceDeskCore
import PeaceDeskLink
import SwiftUI

/// 小窗口的统一排法：标题、内容、右下角一排按钮。
struct SheetLayout<Content: View, Buttons: View>: View {
    let title: String
    @ViewBuilder let content: Content
    @ViewBuilder let buttons: Buttons

    var body: some View {
        WholePoints {
            VStack(alignment: .leading, spacing: 12) {
                Text(verbatim: title).font(.title2.weight(.semibold)).lineLimit(1).truncationMode(.middle).help(title)
                content
                HStack(spacing: 8) {
                    Spacer()
                    buttons
                }
                .padding(.top, 8)
            }
            .padding(20)
        }
    }
}

struct RenameSheet: View {
    let host: SavedHost
    let save: (String) -> Void
    let close: () -> Void
    @State private var name: String

    init(host: SavedHost, save: @escaping (String) -> Void, close: @escaping () -> Void) {
        self.host = host
        self.save = save
        self.close = close
        _name = State(initialValue: host.name.asLabel)
    }

    /// 全是空白就不能存。
    static func cleaned(_ name: String) -> String? {
        let cleaned = name.asLabel.trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? nil : cleaned
    }

    var body: some View {
        SheetLayout(title: String(localized: "改名")) {
            TextField("名字", text: $name).textFieldStyle(.roundedBorder).labelsHidden()
            Text("只改这里显示的名字，那台 Mac 上不变。").foregroundStyle(.secondary)
        } buttons: {
            Button("取消", action: close).keyboardShortcut(.cancelAction)
            Button("保存") {
                if let name = Self.cleaned(name) { save(name) }
                close()
            }
            .keyboardShortcut(.defaultAction).disabled(Self.cleaned(name) == nil)
        }
        .frame(width: 340)
    }
}

/// 删除前系统提醒里的两个按钮。默认的是「取消」：删了要两台 Mac 前都有人才能再配对。
struct RemovalChoices: View {
    static let consequence = String(localized: "以后要重新配对才能连。那台 Mac 上也记着这次配对，不再用的话，在它那边也取消。")
    let remove: () -> Void

    var body: some View {
        Button("删除", role: .destructive, action: remove)
        Button("取消", role: .cancel) {}.keyboardShortcut(.defaultAction)
    }
}

/// 从这边更新不了那台上的 PeaceDeskHost，要有人在它前面。
struct HowToUpdateSheet: View {
    let copyAddress: () -> Void
    let close: () -> Void
    @State private var isCopied = false

    var body: some View {
        SheetLayout(title: String(localized: "更新那台 Mac 上的 PeaceDeskHost")) {
            Text("最好有人在它前面。在那台上打开下载页，下载并打开新的 PeaceDeskHost，双击窗口里的图标，点「移到「应用程序」并重新打开」。会断开十几秒，然后自己接回来。").fixedSize(horizontal: false, vertical: true)
            Text("人在外面的话，先确认它的「屏幕共享」连得进去：授权万一没保住，要靠它。").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } buttons: {
            Button(isCopied ? "已拷贝" : "拷贝下载页网址") {
                copyAddress()
                isCopied = true
            }
            Button("好", action: close).keyboardShortcut(.defaultAction)
        }
        .frame(width: 400)
    }
}

/// 一行一个的地址。
struct AddressLines: Equatable {
    var addresses: [String] = []
    /// 第一处看不懂的地方。
    var problem: String?

    init(_ text: String) {
        for (index, line) in text.components(separatedBy: .newlines).enumerated() {
            let line = line.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            guard HostAddress(line) != nil else {
                problem = String(localized: "第 \(index + 1) 行不是地址：\(String(line.prefix(40)))")
                return
            }
            if !addresses.contains(line) { addresses.append(line) }
        }
    }
}

struct AddressSheet: View {
    let host: SavedHost
    let save: ([String]) -> Void
    let close: () -> Void
    @State private var text: String

    init(host: SavedHost, save: @escaping ([String]) -> Void, close: @escaping () -> Void) {
        self.host = host
        self.save = save
        self.close = close
        _text = State(initialValue: host.addresses.joined(separator: "\n"))
    }

    var body: some View {
        let lines = AddressLines(text), learned = (host.learnedAddresses ?? []).prefix(8).map(\.asLabel)
        SheetLayout(title: String(localized: "「\(host.name.asLabel)」的地址")) {
            Text("连上一次以后，它会把私有网络里的地址告诉这里，一般不用填。").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            section(String(localized: "它自己说的")) {
                Text(verbatim: learned.isEmpty ? String(localized: "还没有") : learned.joined(separator: "\n")).foregroundStyle(.secondary)
            }
            section(String(localized: "自己填的")) {
                TextEditor(text: $text)
                    .font(.body.monospaced()).autocorrectionDisabled().accessibilityLabel("地址，一行一个")
                    .scrollContentBackground(.hidden).scrollIndicators(.never).padding(6).frame(height: 72)
                    .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: 8))
                    .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.separator) }
                HStack(spacing: 4) {
                    if lines.problem != nil { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                    Text(verbatim: lines.problem ?? String(localized: "一行一个，例如 100.64.0.12")).foregroundStyle(lines.problem == nil ? .secondary : .primary)
                }
                .font(.subheadline)
            }
        } buttons: {
            Button("取消", action: close).keyboardShortcut(.cancelAction)
            // 编辑框里回车是换行，所以用 ⌘回车保存。
            Button("保存") {
                save(lines.addresses)
                close()
            }
            .buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: .command).disabled(lines.problem != nil).help("⌘回车")
        }
        .frame(width: 360)
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            content()
        }
    }
}

/// PeaceDesk 自己进不去的几种情况，按那台 Mac 停在哪一步排好顺序。
struct EmergencySheet: View {
    let host: SavedHost
    let perform: (ControllerAction) -> Void
    let close: () -> Void
    /// 剪贴板里只有最后拷的那一条。
    @State private var copied: String?

    var body: some View {
        SheetLayout(title: String(localized: "连不上「\(host.name.asLabel)」时")) {
            Text("它重启过，就从第 1 步做起；停在登录窗口，从第 2 步做起。人在外面时，这两步多半要借家里另一台开着的电脑来做：它登录之前，私有网络还没连上。").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            step("1", String(localized: "解锁磁盘"), String(localized: "把命令粘到「终端」里运行，输它的登录密码。连接自己断开就是解锁了，等一两分钟再做第 2 步。"), warning: String(localized: "密码别连着输错，错满 10 次就只能到它跟前恢复。")) {
                // 一个地址都没有时拷不成，应用会另外说明。
                copy(String(localized: "拷贝解锁命令"), .copyUnlockCommand(host.id), succeeds: host.systemAddress(isAtHome: true) != nil)
            }
            step("2", String(localized: "用「屏幕共享」登录"), String(localized: "登录窗口只认系统自己的「屏幕共享」。")) {
                Button("打开屏幕共享") { perform(.openScreenSharing(host.id)) }
            }
            step("3", String(localized: "等它自己回来"), String(localized: "登录以后，PeaceDeskHost 会自己运行，再点「连接」。")) { EmptyView() }
            Divider()
            step(nil, String(localized: "它开着，但 PeaceDeskHost 没接受连接"), String(localized: "从「⋯」里打开它的终端，粘贴运行这条命令。")) { copy(String(localized: "拷贝启动命令"), .copyHostStartCommand, succeeds: true) }
        } buttons: {
            Button("完成", action: close).keyboardShortcut(.defaultAction)
        }
        .frame(width: 400)
    }

    private func copy(_ title: String, _ action: ControllerAction, succeeds: Bool) -> some View {
        Button(copied == title ? String(localized: "已拷贝") : title) {
            perform(action)
            if succeeds { copied = title }
        }
    }

    private func step(_ number: String?, _ title: String, _ detail: String, warning: String? = nil, @ViewBuilder button: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let number { Text(verbatim: number).font(.headline).foregroundStyle(.secondary).monospacedDigit() }
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(title).font(.headline)
                    Spacer(minLength: 0)
                    button().fixedSize()
                }
                // 和按钮一样高，没有按钮的那步才不会挤着。
                .frame(minHeight: 24)
                Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let warning {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text(warning).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}
