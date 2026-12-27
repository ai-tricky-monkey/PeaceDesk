import Foundation

/// 演示：不用第二台 Mac，在一台电脑上试 PeaceDesk 的主控端。发布页上的 PeaceDeskDemo 就是它；不进两个正式应用，要开着调试开关才编得出来（scripts/build-app.sh demo）。
@main enum Demo {
    @MainActor static func main() {
        #if DEBUG
        setvbuf(stdout, nil, _IOLBF, 0)
        let arguments = CommandLine.arguments
        if arguments.count == 3, arguments[1] == "--host" { DemoHost.run(folder: URL(fileURLWithPath: arguments[2], isDirectory: true)) }
        if arguments.count > 1, arguments[1] == "-F" { DemoSSH.run(arguments) }
        if arguments.count == 3, arguments[1] == "--pictures" { DemoPictures.write(to: URL(fileURLWithPath: arguments[2], isDirectory: true)) }
        DemoController.run()
        #else
        print("演示只有调试版能用：swift run peacedesk-demo")
        #endif
    }
}
