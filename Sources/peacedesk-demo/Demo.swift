import Foundation

/// 演示：不用第二台 Mac，在一台电脑上试 PeaceDesk 的主控端。发布页上的 PeaceDeskDemo 就是它；不进两个正式应用，要开着调试开关才编得出来（scripts/build-app.sh demo）。
@main enum Demo {
    @MainActor static func main() {
        #if DEBUG
        linkTranslations()
        setvbuf(stdout, nil, _IOLBF, 0)
        let arguments = CommandLine.arguments
        if arguments.count >= 3, arguments[1] == "--host" { DemoHost.run(folder: URL(fileURLWithPath: arguments[2], isDirectory: true)) }
        if arguments.count > 1, arguments[1] == "-F" { DemoSSH.run(arguments) }
        if arguments.count >= 3, arguments[1] == "--pictures" { DemoPictures.write(to: URL(fileURLWithPath: arguments[2], isDirectory: true)) }
        DemoController.run()
        #else
        print("演示只有调试版能用（the demo only runs as a debug build）：swift run peacedesk-demo")
        #endif
    }

    #if DEBUG
    /// 系统在程序旁边找每种语言的表。演示没有安装包，就把仓库里的链到它旁边，要赶在第一次查表之前。
    private static func linkTranslations() {
        let folder = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        // 装进了应用的，表在它自己的 Resources 里；往签过名的包里加东西，它就打不开了。
        guard folder.lastPathComponent != "MacOS" else { return }
        // 编译目录平时就在仓库里，往上找；另放了地方的，看是在哪里运行的。
        // 不写 #filePath：打成应用以后，编译它的那台电脑上的路径会留在里面。
        let current = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        guard let tables = resources(above: folder) ?? resources(above: current) else { return }
        for language in ["en.lproj", "zh-Hans.lproj", "zh-Hant.lproj"] {
            try? FileManager.default.createSymbolicLink(at: folder.appending(path: language), withDestinationURL: tables.appending(path: language))
        }
    }

    private static func resources(above folder: URL) -> URL? {
        sequence(first: folder) { $0.path == "/" ? nil : $0.deletingLastPathComponent() }
            .map { $0.appending(path: "Resources") }
            .first { FileManager.default.fileExists(atPath: $0.appending(path: "PeaceDesk-Info.plist").path) }
    }
    #endif
}
