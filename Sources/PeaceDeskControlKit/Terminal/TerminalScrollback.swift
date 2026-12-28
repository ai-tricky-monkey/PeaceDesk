import PeaceDeskCore

/// 在终端里往上滑，看见的是前面的输出。
///
/// 会话都跑在对方的 tmux 或者系统的 screen 里，它们占着整个屏幕，滚出去的行不会留在这边。SwiftTerm 这时会把滑动换成 ↑ ↓ 键：提示符下换出来的是旧命令，顺手一个回车就执行了。
///
/// - tmux：前面的输出它都记着，断开期间的也在。滑动换成三个没人用的键交给它，由它看情形办：在 less、vim 里当作 ↑ ↓，别的时候往上翻。不开它的鼠标模式：开了，在这边就不能拖着选字了。
/// - 系统的 screen：它往上翻的时候，里面正在跑的命令要停下来等。所以不让它占整个屏幕，滚出去的行就留在这边，由 SwiftTerm 自己翻。
///
/// 要对方执行的都写在单引号里，不能有的字符见 `RemoteShell.remoteCommand`。
enum TerminalScrollback {
    /// 往上最多留这么多行。
    static let limit = 10_000

    private static let escape = "\u{1b}"

    // MARK: 这边的画面

    /// 新的连接有输出了，先清掉上一次断开时留下的画面和终端模式。用 `ESC c` 整个复位的话，滚出去的行也跟着没了，所以一样一样地关。
    static let freshScreen = [
        // 按键的写法，两块屏幕各记各的，都要走到。
        "\(escape)[?1047h\(escape)[<99u\(escape)[?1047l\(escape)[<99u",
        // 反色、鼠标、焦点、滑动换成按键、粘贴标记，和别的会让终端自己往那边发东西的。
        "\(escape)[?5;9;1000;1002;1003;1004;1005;1006;1007;1015;1016;2004;2026;2031;2033;2048;5522l",
        // 剩下的它都管，只差画线用的字符集：字母会变成线条。
        "\(escape)[!p\(escape)(B",
        "\(escape)[H\(escape)[2J", notice("")
    ].joined()

    /// 那边的命令借它说一声：现在是在我们开的 tmux 里。更新以前就开着的 screen 会话也占着整个屏幕，却不认得那三个键，会漏进 shell。
    static let noticeCode = 7_272
    static let tmuxNotice = notice("tmux")

    private static func notice(_ text: String) -> String { "\(escape)]\(noticeCode);\(text)\u{7}" }

    // MARK: tmux

    /// 滑动换成的键，写的是 tmux 里的名字。
    enum TmuxKey: String, CaseIterable {
        case back = "C-M-S-PPage", forward = "C-M-S-NPage"
        /// 不看前面的了，回到最下面。
        case leave = "C-M-S-End"

        var bytes: String {
            switch self {
            case .back: "\(escape)[5;8~"
            case .forward: "\(escape)[6;8~"
            case .leave: "\(escape)[1;8F"
            }
        }

        /// 已经翻上去以后做什么。
        fileprivate var whileLookingBack: String {
            switch self {
            case .back: "scroll-up"
            case .forward: "scroll-down"
            case .leave: "cancel"
            }
        }
    }

    /// 接在 `new-session` 前面。窗口开出来以后再改就晚了。用户自己设过的照他的。
    static let beforeTmuxSession = "if-shell -F \"#{==:#{history-limit},2000}\" \"set-option -g history-limit \(limit)\" \";\" "

    /// 接在 `new-session` 后面，每次接上都重来一遍。只管我们自己开的那个 tmux，不改用户的 `~/.tmux.conf`。
    static func afterTmuxSession(isAutomatic: Bool) -> String {
        // 上次翻到一半就走了，接上要看见现在的样子。自己连回去的不动它：可能是坐在那台 Mac 前的人正翻着。
        ((isAutomatic ? [] : ["if-shell -F \"#{pane_in_mode}\" \"send-keys -X cancel\""]) + [
            // 默认把连着来的键当成粘贴，不看绑定，会漏进 shell。
            "set-option assume-paste-time 0",
            "bind-key -n \(TmuxKey.back.rawValue) if-shell -F \"#{alternate_on}\" \"send-keys Up\" \"copy-mode -e ; send-keys -X scroll-up\"",
            "bind-key -n \(TmuxKey.forward.rawValue) if-shell -F \"#{alternate_on}\" \"send-keys Down\"",
            // 没在翻的时候什么都不做。不绑的话会漏进 shell。
            "bind-key -n \(TmuxKey.leave.rawValue) if-shell -F 0 list-keys"
        ] + ["copy-mode", "copy-mode-vi"].flatMap { table in TmuxKey.allCases.map { "bind-key -T \(table) \($0.rawValue) send-keys -X \($0.whileLookingBack)" } })
            .map { " \";\" \($0)" }.joined()
    }

    // MARK: 系统的 screen

    /// 放两个小文件，再让 screen 去读。取消配对时由被控端删掉，位置和 `RemoteLogin.terminalFiles` 必须一致。
    static let screenSetup = [
        "d=\"$HOME/Library/Caches/io.peacedesk.host/Terminal\"; /bin/mkdir -p \"$d\"",
        // 用户自己的照样读。两个标签页可能同时在写，所以先写好再改名。
        "{ echo defscrollback \(limit); [ -e \"$HOME/.screenrc\" ] && echo \"source $HOME/.screenrc\"; echo \"termcapinfo xterm* ti@:te@\"; echo altscreen on; } > \"$d/$$\"; /bin/mv -f \"$d/$$\" \"$d/screenrc\"",
        "[ -e \"$d/73/screen.xterm-256color\" ] || /usr/bin/awk -v f=\"\(screenTerminal)\" \"BEGIN { printf f, 92, 92, 92, 92 }\" | /usr/bin/tic -x -o \"$d\" - 2>/dev/null",
        // 不用 `-c`：文件被清掉以后再去接，整个会话都会没命。
        "export SCREENRC=\"$d/screenrc\" TERMINFO_DIRS=\"$d:$TERMINFO_DIRS\""
    ].joined(separator: "; ")

    /// screen 自己不占整个屏幕了，less 和 vim 还是要占的，不然在里面滑动翻不了，翻过的内容还会混进前面的输出里。
    ///
    /// 所以它们进出时，除了告诉 screen，也绕过 screen 告诉这边一声。`%c` 是反斜杠，命令里不能有。
    private static let screenTerminal = "screen.xterm-256color|PeaceDesk,"
        + "smcup=\(escape)P\(escape)[?1047h\(escape)[?1007h\(escape)%c%c\(escape)[?1049h,"
        + "rmcup=\(escape)P\(escape)[?1007l\(escape)[?1047l\(escape)%c%c\(escape)[?1049l,use=xterm+256color,use=screen.xterm-new,"

    /// 接回原来的 screen 会话时，断开期间的输出不在这边。不说的话，会以为那边就出了这么多。
    ///
    /// 写在最上面，再往上推两行，窄窗口里它会折成两行。接着 screen 会把整个屏幕重画一遍。
    static let gapNotice = "echo \"\(escape)[H\(escape)[J\(String(localized: "—— 从这里接回来的。断开期间和更早的输出，按 ⌃A 再按 [，用 ⌃B 翻，Esc 回来 ——"))\(escape)[999H\"; echo"
}
