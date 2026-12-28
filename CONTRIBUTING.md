# Contributing

[English](#english) · [中文](#中文)

## English

PeaceDesk is a preview, and it has not been run end to end between two real Macs yet. **Trying it on two Macs and [reporting what happened](https://github.com/ai-tricky-monkey/PeaceDesk/issues/new/choose) helps more than anything else.**

### Before you start

- Read [DESIGN.md](DESIGN.md). It is written in Chinese. Its six rules and its list of words to use apply to every change to the interface.
- For anything bigger than a small fix, open an issue first.

### What won't be accepted

- **Accounts and relay servers.** PeaceDesk connects two Macs directly.
- **Code in `PeaceDesk.app` that records the screen, listens for network connections or simulates the keyboard and mouse.** That app runs on the Mac you control from, and nobody should be able to use it to control that Mac. `scripts/check.sh` fails if it finds such code.

### Build

You need a Mac with Apple silicon, macOS 26 or later, Xcode 27.3 or later, and a code signing certificate. A self-signed one is fine, and [the README](README.md#build-from-source) shows how to create it. Keep using the same one. macOS ties permissions such as screen recording to the signature, so a different certificate means granting them all again.

```bash
export PEACEDESK_SIGN_IDENTITY="name of your certificate"
scripts/build-app.sh controller
scripts/build-app.sh host
```

You get `PeaceDesk.app` for the Mac you control from and `PeaceDeskHost.app` for the Mac to be controlled, both in `build/`. `scripts/package.sh` builds these two and the demo, and makes the dmg files that go on the release page.

If you only have one Mac, run `swift run peacedesk-demo`. It opens the real PeaceDesk window, connected to a pretend Mac on the same computer, and needs no certificate. Its **Demo** menu can cut the network, lock the screen or plug in a second display. It uses the language of your Mac. For the other one, add `-AppleLanguages '(zh-Hans)'` or `-AppleLanguages '(en)'` to the command.

### Test

> **Save your work before you run the tests.** The picture tests use the hardware video encoder. Apple's encoder driver crashed once during tests on the author's Mac, and the whole machine restarted. The cause is still unknown. Several processes were using the encoder at the time, so run one copy of the tests at a time.

```bash
scripts/check.sh --skip-bench
```

This runs all the tests, checks the translations, then builds and signs both apps and checks their security settings, so it needs the certificate. Without `--skip-bench` it adds a picture benchmark, which takes about seven minutes on a Mac that isn't doing anything else.

### Text in the interface

The source code holds the Chinese text, and the Chinese text is the key for the other languages. Write `Text("取消")`, or `String(localized: "取消")` where a `String` is needed. Then add the English to `Resources/en.lproj/Localizable.strings`. Text that counts something ("1 file", "2 files") goes in `Localizable.stringsdict` instead. Write whole sentences, because pieces joined with `+` rarely make sense in another language.

```bash
scripts/check-translations --traditional
```

This fills in Traditional Chinese by itself, then lists text without English, placeholders that don't match and leftovers. If you don't write Chinese, make your best guess and say so in the pull request.

### Before you open a pull request

- `scripts/check.sh --skip-bench` passes.
- A bug fix comes with a test that fails without the fix.
- A change to the interface comes with screenshots: light, dark, the narrowest window and a very long name.
- Code, tests, screenshots and commit messages contain no real IP addresses, names, file paths or certificate names. When you need a device name, use “Study Mac mini” or “Travel MacBook Pro”, or in Chinese 「书房的 Mac mini」 or 「随身的 MacBook Pro」.
- You agree that your work is released under AGPL-3.0-only, and that the copyright holder may also release it under other terms as part of PeaceDesk. [NOTICE](NOTICE) has the exact wording.

If you found a security problem, don't open an issue or a pull request. Follow [SECURITY.md](SECURITY.md).

## 中文

PeaceDesk 现在是预览版，还没有在两台真机之间完整连过。**最有用的帮助，是拿两台 Mac 试一试，再[把结果告诉我们](https://github.com/ai-tricky-monkey/PeaceDesk/issues/new/choose)。**

### 动手之前

- 先读 [DESIGN.md](DESIGN.md)。里面有六条规矩和一张用词表，改界面、写文案都照它来。
- 改动比较大的，先开个 issue 说一声。

### 不接受的

- **账号和中转服务器。** PeaceDesk 只做两台直接连。
- **在 `PeaceDesk.app` 里录屏、监听端口、模拟键盘鼠标的代码。** 它装在你这台上，不能让人拿它反过来控制你这台。`scripts/check.sh` 查到这类代码就不通过。

### 构建

要一台 Apple 芯片的 Mac、macOS 26 以上、Xcode 27.3 以上，还要一张代码签名证书。自己建的就行，步骤在 [README](README.zh-CN.md#从源码构建) 里。以后一直用这一张：录屏这些授权，系统是按签名记的，换了证书就要重新给一遍。

```bash
export PEACEDESK_SIGN_IDENTITY="证书名"
scripts/build-app.sh controller
scripts/build-app.sh host
```

做出来的应用在 `build/` 里：`PeaceDesk.app` 装在你这台，`PeaceDeskHost.app` 装在要被控制的那台。`scripts/package.sh` 会把它们和演示一起构建，做成发布页上的那几个 dmg。

只有一台 Mac 的话，运行 `swift run peacedesk-demo`。打开的是真的 PeaceDesk 窗口，连着的那台 Mac 由同一台电脑上的程序假扮，不用证书。菜单「演示」里能断网、锁屏、接上第二块屏。界面用这台 Mac 的语言，想看英文的，就在命令后面加上 `-AppleLanguages '(en)'`。

### 测试

> **跑测试之前，先把手头的东西存好。** 画面测试会用硬件视频编码器。在作者那台 Mac 上，苹果的编码器驱动跑测试时崩过一次，整台机器重启，原因还不知道。当时有好几个进程同时在用编码器，所以一次只跑一份。

```bash
scripts/check.sh --skip-bench
```

它会跑全部测试、查翻译，再构建、签名两个应用，检查它们的安全设置，所以也要用到证书。不加 `--skip-bench`，会多一项画面实测，约 7 分钟，这段时间机器要空着。

### 界面上的字

源码里写中文，中文原文就是别的语言的键。写 `Text("取消")`；要的是 `String`，就写 `String(localized: "取消")`。再把英文加进 `Resources/en.lproj/Localizable.strings`；带数目的（「1 file」「2 files」）加进旁边的 `Localizable.stringsdict`。写整句，不要拿 `+` 拼：拆开的几段换成英文，多半接不起来。

```bash
scripts/check-translations --traditional
```

它先把繁体补上，再列出还没有英文的、占位符对不上的和多出来的旧键。

### 提交之前

- `scripts/check.sh --skip-bench` 能通过。
- 修了 bug，就带上一个测试，没有这次修改时它会失败。
- 改了界面，就附上截图：浅色、深色、最窄的窗口、很长的名字。
- 代码、测试、截图和提交说明里，没有真实的 IP 地址、名字、本机路径和证书名。例子里的设备名用「书房的 Mac mini」「随身的 MacBook Pro」。
- 你同意自己写的部分按 AGPL-3.0-only 发布，也同意版权人以后用别的许可，把它放在 PeaceDesk 里发布。原文在 [NOTICE](NOTICE) 里。

发现了安全问题，不要开 issue，也不要提 PR，照 [SECURITY.md](SECURITY.md) 私下报告。
