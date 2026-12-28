import AppKit
import PeaceDeskCore

/// 终端用哪种字、多大。所有终端窗口共用一份，改了就记住，下次打开还在。
@MainActor struct TerminalFont {
    /// 测试时整个换掉：不往这台 Mac 上写东西，也不真的打开字体面板。
    static var shared = TerminalFont()

    var load: (String) -> Any? = { UserDefaults.standard.object(forKey: $0) }
    var save: (String, Any?) -> Void = { UserDefaults.standard.set($1, forKey: $0) }
    var openPanel: () -> Void = {
        NSFontPanel.shared.accessoryView = panelNote()
        NSFontPanel.shared.orderFront(nil)
    }

    private static let nameKey = "terminalFontName", sizeKey = "terminalFontSize"

    var isSystem: Bool { load(Self.nameKey) == nil }

    /// 选的字体被卸掉了、名字认不出，就先用系统的等宽字体。名字还留着，装回来又会用上。
    var current: NSFont {
        let size = min(max(load(Self.sizeKey) as? Double ?? RemoteTerminalView.defaultFontSize, 8), 40)
        if let name = load(Self.nameKey) as? String, let font = NSFont(name: name, size: size), font.isMonospaced { return font }
        return .monospacedSystemFont(ofSize: size, weight: .regular)
    }

    func setSize(_ size: CGFloat) { save(Self.sizeKey, Double(size)) }

    func use(_ font: NSFont) {
        // 系统自己的字体名字以点开头，按名字找不回来。
        save(Self.nameKey, font.fontName.hasPrefix(".") ? nil : font.fontName)
        setSize(font.pointSize)
    }

    func useSystem() { save(Self.nameKey, nil) }

    /// 面板里什么字体都列，系统没给只列等宽的办法。附一句话，点了没反应时，人知道为什么。
    static func panelNote() -> NSView {
        let text = NSTextField(labelWithString: String(localized: "终端里只能用等宽字体，选别的不会换过去。")), note = NSStackView(views: [text])
        (text.font, text.textColor) = (.systemFont(ofSize: NSFont.smallSystemFontSize), .secondaryLabelColor)
        note.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        // 不收紧的话，面板会把整块地方都让给它，字体的预览就没了。
        note.setHuggingPriority(.required, for: .vertical)
        note.setFrameSize(note.fittingSize)
        return note
    }
}

extension NSFont {
    /// 每个字母、数字、符号都一样宽，终端才对得齐。自己量，不问 `isFixedPitch`：有的字体说是却不是，有的是却不说。
    var isMonospaced: Bool {
        let letters = (0x20...0x7E).map(UniChar.init)
        var glyphs = [CGGlyph](repeating: 0, count: letters.count), sizes = [CGSize](repeating: .zero, count: letters.count)
        guard CTFontGetGlyphsForCharacters(self, letters, &glyphs, letters.count) else { return false }
        CTFontGetAdvancesForGlyphs(self, .horizontal, glyphs, &sizes, glyphs.count)
        return sizes.allSatisfy { $0.width > 0 && abs($0.width - sizes[0].width) < 0.01 }
    }
}

/// 菜单和字体面板里的动作，由最前面的终端窗口接。别的窗口在前面时没有人接，菜单里的两项就是灰的。
extension TerminalWindowController: NSFontChanging, NSMenuItemValidation {
    @objc func chooseTerminalFont(_ sender: Any?) {
        NSFontManager.shared.setSelectedFont(screen.font, isMultiple: false)
        TerminalFont.shared.openPanel()
    }

    @objc func useSystemFont(_ sender: Any?) {
        TerminalFont.shared.useSystem()
        Self.applyFont()
    }

    /// 在字体面板里点了一种，或者改了大小。
    public func changeFont(_ sender: NSFontManager?) {
        guard let font = sender?.convert(screen.font), font.isMonospaced else { return }
        TerminalFont.shared.use(font)
        Self.applyFont()
    }

    /// 只挑字体和大小，不要下划线、颜色、阴影。
    public func validModesForFontPanel(_ fontPanel: NSFontPanel) -> NSFontPanel.ModeMask { [.collection, .face, .size] }

    public func validateMenuItem(_ item: NSMenuItem) -> Bool { item.action != #selector(useSystemFont) || !TerminalFont.shared.isSystem }

    /// 开着的终端全都换过去。放得下的行数列数跟着变，每个窗口各自告诉它那台 Mac。
    static func applyFont() {
        let font = TerminalFont.shared.current
        for terminal in openWindows { terminal.screen.font = font }
        // 开着的字体面板也要跟上，不然接着在里面换字体，会把用快捷键调过的大小改回去。
        NSFontManager.shared.setSelectedFont(font, isMultiple: false)
    }
}
