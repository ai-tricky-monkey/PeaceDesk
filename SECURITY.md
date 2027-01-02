# Security

[English](#english) · [中文](#中文)

## English

> **PeaceDesk is a preview. It has not been run end to end between two real Macs yet.** This page describes what the code does. Screen recording, keyboard and mouse input, locking and extra displays depend on macOS itself, and they still have to be tried on real hardware.

On this page, "the host" is the Mac to be controlled, which runs `PeaceDeskHost.app`. The Mac you control from runs `PeaceDesk.app`.

### Report a vulnerability

Report it privately on GitHub. Open the **Security** tab (it may be called **Security and quality**) and click **Report a vulnerability**, or [go straight to the form](https://github.com/ai-tricky-monkey/PeaceDesk/security/advisories/new). Please don't open a public issue, and keep the details to yourself until there is a fix.

Include the version of each app, the macOS version on each Mac, the steps, and what an attacker could do. Leave out real IP addresses, computer names, user names and pairing codes.

There is no security email address and no promised response time.

### Supported versions

Only the latest release gets security fixes. When a new one comes out, update both Macs.

By default PeaceDesk never checks for updates. It checks once when you choose **Check for Updates…** in either app, and once a day only if you turn on **Check for updates daily**. It tells you about a new version, but never downloads or installs one by itself. To hear from GitHub instead, choose **Watch → Custom → Releases** there.

### Who can connect

- **Only Macs you have paired.** Pairing needs someone at each Mac. Both show the same six digits, and both have to click **They Match**. The host waits two minutes at most, and the first Mac to connect uses up that chance. A Mac posing as yours gets one try, with odds of one in a million.
- **Everyone else is refused** during the TLS 1.3 handshake.
- **A paired Mac can connect at any time** while the host is accepting connections. Nobody at the host is asked first.
- **All paired Macs are trusted equally, and one controls at a time.** If you connect from a second one, it takes over from the first. The screen isn't locked in between.
- **Unpairing takes effect at once.** The session ends, any terminal login that Mac had is removed, and terminals it left open are closed.

### What a paired Mac can do

Pairing a Mac is like handing it your account on the host. It can:

- See the screen and use the keyboard and mouse.
- Read files in your home folder and on external disks, and save files there. It can't save into `Library` or into folders whose names start with a dot.
- Lock, sleep, restart or shut down the host.
- Set itself up with a password-free terminal, if Remote Login is on. That is a full shell under your account, and the host doesn't ask first.

### Keys and passwords

- Each Mac's identity is a key created in its own Secure Enclave. It can't be exported, and the file on disk is useless on another Mac.
- On the Mac you control from, that key asks for Touch ID or your login password when you first connect after opening the app, and again for the first connection after 12 hours. The host's key never asks, because there may be nobody there to answer.
- The terminal uses a separate Secure Enclave key. It asks once each time you open the app.
- PeaceDesk doesn't save the host's password unless you tell it to. A saved password stays on the Mac you control from, encrypted with a Secure Enclave key, and opening it takes Touch ID or that Mac's login password. If the host is locked when you connect, the confirmation you just gave to connect can unlock it too.

### On the network

- Control messages, files and the clipboard use TLS 1.3. Each Mac accepts only the identity it saw during pairing.
- Picture, sound, keyboard and mouse use PeaceDesk's own UDP packets, encrypted with AES-256-GCM. The keys are new for every session and different in each direction. Packet numbers and send times are visible.
- The terminal and port forwarding use the `ssh` that comes with macOS. It accepts only the SSH host keys received over the paired connection.
- There is no account, no server of ours and no data collection. PeaceDesk only talks between your own two Macs, with one exception: it can ask GitHub which version is the latest, and only when you choose **Check for Updates…** or have turned on **Check for updates daily**. It contacts only `api.github.com`, and sends nothing but the request itself and the app's name: no version number, system, language, identifier or cookies. As with any website, GitHub sees your IP address. Each Mac checks on its own, so the daily check has to be turned off on each.
- If a private network such as Tailscale can't link the two Macs directly, it may pass the traffic through its own relay. PeaceDesk has already encrypted it by then, so the relay can't read it.

### The app on the Mac you control from

`PeaceDesk.app` has no code that records the screen, listens for network connections or simulates the keyboard and mouse. `scripts/check.sh` looks for such code in the built app and fails if it finds any.

Three things to know about:

- **Port forwarding.** The system's `ssh` listens on `127.0.0.1`, so any program on that Mac can use a forwarded port. Other computers can't.
- **Quick links.** Web pages can open `peacedesk://` links too, so PeaceDesk asks before it connects or opens a terminal. You can turn that question off only for a link that contains an ID, the kind you copy from a Mac's **⋯** menu. A link that uses a Mac's name always asks.
- **Notifications.** A program in the host's terminal can make a notification appear on the Mac you control from, and choose what it says. The title is always the host's name.

### What it doesn't protect against

- **Someone, or some program, already in your account** on either Mac.
- **People next to the host while you're connected.** Its screen shows what you're doing and its keyboard works, unless you cover the screen.
- **Whoever manages either Mac.** Encryption ends at the app. If a school or an employer manages the Mac you control from, assume they can see the picture, your typing and the files you fetch.
- **Ports opened to the internet.** The host only answers devices on its own network and private addresses, but that just narrows who can try. Don't forward ports 7790 and 7791 on your router. Remote Login and Screen Sharing in macOS don't have this filter.
- **Someone on your network who wants to keep you out.** They can use up a pairing window, or tie up the host with unfinished connections from dozens of addresses. That blocks you. It doesn't let them in.
- **What a Mac did before you unpaired it.**

### Known limits

- **Locking.** We couldn't find a public macOS call that locks the screen. PeaceDeskHost tries three ways, checks the result, and tells you if none of them worked. It locks as soon as you disconnect, or 30 seconds after a connection drops. Until then the desktop stays open. The first can be changed to 1 or 5 minutes, and locking can be turned off in PeaceDeskHost. It doesn't lock when someone at the host ends the session.
- **Covering the screen.** The pointer still moves on the black screen, and macOS password prompts appear on top of it. A display plugged in later may show for about half a second. Anyone at the host can take the screen back by pressing Esc three times or clicking three times quickly. The host locks first, but if locking fails, the desktop shows. Once someone has taken it back, it can't be covered again for 10 minutes.
- **Shared clipboard.** It is off until you click **Share**. After that, whatever you copy on one Mac goes to the other, except items that password managers mark as secret.
- **Finding Macs nearby.** The host announces its name and a hash of its public key on the local network.
- **Logs.** On the host, `~/Library/Logs/PeaceDeskHost/host.log` records times, device names, IP addresses and actions, such as who connected, who was refused and when the screen was locked. **Connection History…** in PeaceDeskHost is read from it, and **Clear History…** deletes all of it, not just the list you see. On the Mac you control from, `~/Library/Logs/PeaceDesk/link.log` gets one line per connection: how fast it was, how often it dropped and how it ended, with no names or addresses. Neither has your keystrokes, clipboard or files in it. Take the names and addresses out of `host.log` before you share it.
- **Downloads.** From 0.9.3 on, the apps are signed with an Apple developer certificate and notarized: Apple has scanned them for known malware, and macOS won't open a copy that was altered afterwards. That isn't a review of the source code. Versions up to 0.9.2 were self-signed and not notarized. The [install script](install.sh) checks the checksum and the signature, and it won't replace an installed app with one signed by a different certificate, except for this one change, unless you add `--new-certificate`. macOS doesn't ask about files downloaded with `curl` at first launch.

### If you lose the Mac you control from

Unpair it on the host. In the PeaceDeskHost window, click **⋯ → Unpair…** next to that Mac. If you aren't there, run this on the host over SSH from another device:

```bash
/Applications/PeaceDeskHost.app/Contents/MacOS/PeaceDeskHost --remove-device
```

On its own it lists the paired Macs. Add a name or an ID to unpair that one.

## 中文

> **PeaceDesk 现在是预览版，还没有在两台真机之间完整连过。** 这一页写的是代码里怎么做的。录屏、键鼠、锁屏、虚拟屏这些要靠系统的部分，还等着真机验证。

下面说的「那台 Mac」，是要被控制的那台，装 `PeaceDeskHost.app`。「这台 Mac」就是你这台，用它去控制，装 `PeaceDesk.app`。

### 报告漏洞

在 GitHub 上私下报告：打开「Security」（也可能叫「Security and quality」），点「Report a vulnerability」，或者[直接打开表单](https://github.com/ai-tricky-monkey/PeaceDesk/security/advisories/new)。不要开公开的 issue，修好之前也请先别把细节说出去。

写上两个应用的版本、两台 Mac 的系统版本、怎么重现、别人能拿它做什么。不要写真实的 IP 地址、电脑名、用户名和配对数字。

没有专门的邮箱，也不承诺多久回复。

### 支持哪个版本

只有最新版会修安全问题。出了新版，两台都要更新。

默认不查更新。你点「检查更新…」时查一次；打开了「每天自动检查更新」，才会每天查一次。它只告诉你有新版，不会自己下载或安装。也可以在 GitHub 上点「Watch → Custom → Releases」，有新版时由 GitHub 告诉你。

### 谁能连

- **只有配对过的 Mac。** 配对时两台前面都要有人，两边出现同一个 6 位数字，都点「一致」才算。那台 Mac 最多等两分钟，第一台连上来的就把这次机会用掉。冒充的人只能试一次，撞对的机会是百万分之一。
- **没配对过的**，在 TLS 1.3 握手时就被拒绝。
- **配对过的随时能连。** 只要那台在接受连接，就不会先问坐在它前面的人。
- **配对过的都一样可信，同一时间只有一台在控制。** 你从第二台连上去，就接过第一台的控制，中间不锁屏。
- **取消配对马上生效。** 连接断开，它的终端登录也一起收回，没关的终端会结束。

### 配对过的 Mac 能做什么

配对，等于把那台 Mac 上你的账号交给它。它能：

- 看屏幕，用键盘和鼠标。
- 读主目录和外接盘里的文件，也能往里存。「资源库」和名字以点开头的文件夹不让存。
- 锁屏、睡眠、重启、关机。
- 那台开着「远程登录」的话，还能给自己开通不用密码的终端。那是你账号下完整的命令行，那台 Mac 不会先问。

### 密钥和密码

- 每台 Mac 的身份是一把密钥，在它自己的安全芯片里生成，导不出来。磁盘上的那份文件，拿到别的 Mac 上没有用。
- 这台 Mac 用这把密钥，要按指纹或输登录密码：打开应用后第一次连接要一次，过了 12 小时再连，又要一次。那台 Mac 前面多半没有人，所以它的密钥不问。
- 终端用另一把密钥，也在安全芯片里。每次打开应用后，第一次用时问一次。
- 默认不存那台 Mac 的密码。存了的话，放在这台 Mac 上，用安全芯片里的密钥加密，取出来要按指纹，或者输这台 Mac 的登录密码。连上时那台正锁着，刚为连接按的那一次也能用来解锁。

### 网络上

- 控制消息、文件和剪贴板走 TLS 1.3，两边都只认配对时见过的身份。
- 画面、声音、键盘鼠标走自己的 UDP 包，用 AES-256-GCM 加密。每次会话换新密钥，两个方向各用各的。包的编号和发送时间是明文。
- 终端和端口映射走系统自带的 ssh，只认从配对过的连接里拿到的那几把 SSH 主机公钥。
- 没有账号，没有我们的服务器，不收集数据。它只在你自己的两台 Mac 之间通信，只有一个例外：问 GitHub 最新的是哪一版，而且要你点了「检查更新…」，或者打开了「每天自动检查更新」才问。只问 `api.github.com`，发出去的只有这个请求本身和应用的名字，没有版本号、系统、语言、编号，也没有 Cookie。和打开任何网站一样，GitHub 看得到你的 IP 地址。两台各查各的，每天检查要分别关。
- Tailscale 这类私有网络打不通直连时，可能会经它自己的服务器中转。PeaceDesk 在那之前已经加密过，中转的服务器看不到内容。

### 你这台上的应用

`PeaceDesk.app` 里没有录屏、监听端口、模拟键盘鼠标的代码。`scripts/check.sh` 会在构建出来的应用里找，找到就算不通过。

有三件事要知道：

- **端口映射。** 系统的 ssh 在 `127.0.0.1` 上监听，这台 Mac 上的程序都能用映射过来的端口。别的电脑不能。
- **快捷网址。** 网页也能打开 `peacedesk://` 开头的网址，所以连接、开终端之前都会先问你。想以后不再问，只能用从那台 Mac 的「⋯」里拷出来、带编号的那种。写名字的，每次都问。
- **通知。** 那台 Mac 的终端里，程序能让这台 Mac 弹出通知，正文由它写。标题总是那台 Mac 的名字。

### 防不住的

- **已经进了你账号的人或程序**，不管是哪一台。
- **你连着的时候，待在那台 Mac 旁边的人。** 你在做什么，它的屏幕上都看得到，键盘也能用，除非你遮住屏幕。
- **管理其中一台 Mac 的人。** 加密只到应用为止。这台 Mac 要是由学校或单位管理，画面、按键和取回的文件，都按对方看得到来对待。
- **开放到外网的端口。** 那台 Mac 只理会同一个网络里的设备和私有网络的地址，但这只是少一些人来试。不要在路由器上把 7790 和 7791 开放出去。系统的「远程登录」和「屏幕共享」没有这一道。
- **同一个网络里存心捣乱的人。** 他能抢先用掉配对的机会，也能用几十个地址占住连接，让你连不上。但他自己也进不来。
- **取消配对之前已经做了的事。**

### 已知的边界

- **锁屏。** 没找到公开的锁屏接口，所以 PeaceDeskHost 用三种办法轮着试，再核对有没有锁上，都不行会告诉你。你断开就锁，网断了等 30 秒再锁，等着的时候桌面是敞着的。前一种可以改成 1 分钟或 5 分钟。不想锁，可以在 PeaceDeskHost 里关掉。坐在那台前面的人自己点了断开，不锁。
- **遮住屏幕。** 光标还会在黑屏上动，系统的密码弹窗会显示在黑屏上面。遮着的时候再插一块屏，可能露出来约半秒。坐在前面的人连按 3 次 Esc，或者快速点 3 下鼠标，就能收回。收回前会先锁屏，锁不上的话，桌面就露出来了。收回以后，10 分钟内不能再遮。
- **共用剪贴板。** 你点了「共用」才开。开了以后，复制的东西都会到另一台，密码管理器标了保密的除外。
- **附近的 Mac 能看到它。** 那台 Mac 会在局域网里广播自己的名字和公钥的哈希。
- **日志。** 那台 Mac 的 `~/Library/Logs/PeaceDeskHost/host.log` 记时间、设备名、IP 地址和动作，例如谁连上了、没让谁连、什么时候锁了屏。PeaceDeskHost 里的「连接记录…」就是从它读的，「清空记录…」会把它整个删掉，不只是看得见的那一页。这台 Mac 的 `~/Library/Logs/PeaceDesk/link.log` 每次连接记一行：多快、断了几次、怎么结束的，没有名字和地址。两边都不记按键、剪贴板和文件内容。把 `host.log` 发给别人之前，先去掉名字和地址。
- **下载的应用。** 0.9.3 起用苹果开发者证书签名，也经过苹果公证：苹果扫过一遍，没有查出已知的恶意软件；之后被人改过的，系统不让打开。这不等于苹果审过源码。0.9.2 和更早的是自己签名的，没有公证。[安装脚本](install.sh)会核对校验值和签名；新版的签名证书和你装着的那份不一样，它就不装，只有这一次换证书例外，别的情况要你加上 `--new-certificate`。用 `curl` 下载的文件，第一次打开时系统不会问。

### 你这台丢了

到那台 Mac 上取消它的配对：在 PeaceDeskHost 的窗口里，点它旁边的「⋯ → 取消配对…」。人不在的话，用别的设备 ssh 登录那台 Mac，运行：

```bash
/Applications/PeaceDeskHost.app/Contents/MacOS/PeaceDeskHost --remove-device
```

不带名字会列出配对过的 Mac，后面加上名字或编号就取消那一台。
