// swift-tools-version: 6.2
import PackageDescription

// 主控端 (PeaceDesk) 绝不依赖 PeaceDeskListener 和 PeaceDeskHostKit：监听、采集、注入的代码不进主控端的安装包。scripts/check.sh 会核对。
let package = Package(
    name: "PeaceDesk",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "PeaceDesk", targets: ["PeaceDesk"]),
        .executable(name: "PeaceDeskHost", targets: ["PeaceDeskHost"]),
        .executable(name: "peacedesk-bench", targets: ["peacedesk-bench"]),
    ],
    dependencies: [
        // 唯一的第三方依赖:终端窗口的字符显示。锁死版本,升级要重新看一遍它对剪贴板控制序列的处理。
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.99.6"),
    ],
    targets: [
        // 逐字节的纠错计算在未优化的调试版里慢几十倍，测试会跑不完，所以调试版也开优化。
        .target(name: "PeaceDeskCore", swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
        .target(name: "PeaceDeskLink", dependencies: ["PeaceDeskCore"]),
        .target(name: "PeaceDeskListener", dependencies: ["PeaceDeskCore", "PeaceDeskLink"]),
        .target(name: "PeaceDeskMedia", dependencies: ["PeaceDeskCore"]),
        .target(name: "PeaceDeskShare", dependencies: ["PeaceDeskCore", "PeaceDeskLink"]),
        .target(name: "PeaceDeskHostKit", dependencies: ["PeaceDeskCore", "PeaceDeskLink", "PeaceDeskListener", "PeaceDeskMedia", "PeaceDeskShare"]),
        .target(name: "PeaceDeskControlKit", dependencies: ["PeaceDeskCore", "PeaceDeskLink", "PeaceDeskMedia", "PeaceDeskShare", "SwiftTerm"]),
        // 合成画面和假网络，只给测试和基准用，不进正式应用。
        .target(name: "PeaceDeskTestKit", dependencies: ["PeaceDeskHostKit", "PeaceDeskControlKit", "PeaceDeskListener"], swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
        .executableTarget(name: "PeaceDesk", dependencies: ["PeaceDeskControlKit"]),
        .executableTarget(name: "PeaceDeskHost", dependencies: ["PeaceDeskHostKit"]),
        .executableTarget(name: "peacedesk-bench", dependencies: ["PeaceDeskHostKit", "PeaceDeskControlKit", "PeaceDeskTestKit"]),
        // 一台电脑上试主控端：那台 Mac 是假的。要开着调试开关编，见 scripts/build-app.sh demo。不进两个正式应用。
        .executableTarget(name: "peacedesk-demo", dependencies: ["PeaceDeskHostKit", "PeaceDeskControlKit", "PeaceDeskTestKit"]),
        .testTarget(name: "PeaceDeskCoreTests", dependencies: ["PeaceDeskCore"]),
        .testTarget(name: "PeaceDeskLinkTests", dependencies: ["PeaceDeskLink", "PeaceDeskListener"]),
        .testTarget(name: "PeaceDeskMediaTests", dependencies: ["PeaceDeskMedia", "PeaceDeskTestKit"]),
        .testTarget(name: "PeaceDeskShareTests", dependencies: ["PeaceDeskShare", "PeaceDeskListener"]),
        .testTarget(name: "PeaceDeskHostKitTests", dependencies: ["PeaceDeskHostKit"]),
        .testTarget(name: "PeaceDeskControlKitTests", dependencies: ["PeaceDeskControlKit", "PeaceDeskHostKit", "PeaceDeskListener", "PeaceDeskTestKit"]),
    ]
)
