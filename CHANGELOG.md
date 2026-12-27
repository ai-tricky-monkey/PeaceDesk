# 更新日志 / Changelog

## 0.9.0（2026-12，预览版 / preview）

第一个公开版本。一台 Mac 控制另一台 Mac，打开就是它的桌面。没有账号，也没有我们的服务器。只在一台 Mac 上用合成画面测过，还没有在两台真机之间完整连过。两台都要 Apple 芯片、macOS 26 以上，界面只有中文。

- **看和操作**：有画面和声音，`⌘Tab` 这类系统快捷键也发得过去。每块屏一个窗口，没接显示器自己补一块；能全屏，也能缩成小窗。鼠标停在画面上就能滚，同一台 Mac 的几个窗口之间，第一下点击就算数。
- **文件和剪贴板**：两台共用剪贴板，文件和文件夹也行。文件能拖过去，也能从画面里拖出来；浏览器和「照片」里的图片也能直接拖。`⌃⌥⌘C` 拷下那台此刻的画面。
- **终端和端口**：不开画面也能开终端，关掉窗口，里面的程序接着跑。活停下来、程序响铃、传了 10 秒以上的文件传完，你这台会弹通知，能分别关。字体和大小记得住。回到那台前面，能接着用同一个终端。那台上跑的网页，映射一下端口就能在你这台打开。
- **不在它旁边的时候**：断开就锁屏，按指纹解锁，把那台的屏幕遮黑，远程锁屏、睡眠、重启、关机。
- **连过去**：配对时先点哪边都行，配好直接连上。按住程序坞里的图标能选连哪台；`peacedesk://` 开头的快捷网址放进书签和快捷指令，连之前先问一句。
- **要被控制的那台**：「出门前看一眼…」列出会让你连不上的事，「出门前实测」真的试一遍。「连接记录…」里有谁什么时候连过、谁没让连。「卸载 PeaceDeskHost…」取消所有配对，收回终端钥匙，删掉设置和记录，再把应用放进废纸篓，以后不会自动打开。
- **更新和反馈**：默认不查更新。点「检查更新…」查一次，也可以打开「每天自动检查更新」。只告诉你有新版，不会自己下载。「反馈问题…」先给你看要拷的内容，由你自己粘贴、自己发出。
- **安装**：一行命令也能装。只有一台 Mac，可以先看演示 `PeaceDeskDemo`。
- **试验**，还没有在两台真机上试过：只打开一个应用；那台的桌面大小跟着窗口变；放大画面；触控板手势。

First public release. Control one Mac from another: open it, and you're at the other Mac's desktop. No account, and no server of ours. It has only been tested on one Mac with synthetic video, and has not yet been run end to end between two real Macs. Both Macs need Apple silicon and macOS 26 or later. The interface is only in Chinese.

- **Seeing and controlling.** Picture and sound, and system shortcuts such as `⌘Tab` go through. One window for each display, and if no monitor is attached, it adds a display of its own. Full screen, or a mini window. Scroll with the pointer over the picture, no click needed. Between windows of the same Mac, the first click goes through.
- **Files and clipboard.** The two Macs share a clipboard, files and folders included. Drag files into the picture, or out of it. You can drag pictures straight from a browser or Photos. `⌃⌥⌘C` copies what the other Mac shows right now.
- **Terminal and ports.** Open a terminal with or without the picture. Close its window, and what's running in it keeps running. You get a notification when the work in it goes quiet, when a program rings the bell, or when a file transfer of 10 seconds or more finishes, and each can be turned off. It remembers the font and size. Back at the other Mac, you can pick up the same terminal there. Port forwarding opens a web page served by the other Mac on yours.
- **When you're not next to it.** The other Mac locks when you disconnect, and your fingerprint unlocks it again. Cover its screen, so people nearby see black. Lock, sleep, restart or shut it down remotely.
- **Getting connected.** Start pairing from either Mac, and it connects as soon as you're done. Press and hold the Dock icon to choose a Mac. Put a `peacedesk://` quick link in your bookmarks or Shortcuts, and it asks before it connects.
- **On the Mac to be controlled.** 出门前看一眼… (Before You Leave…) lists what could keep you from connecting, and 出门前实测 (Pre-Trip Test) tries it for real. 连接记录… (Connection History) shows who connected and when, and who was refused. 卸载 PeaceDeskHost… (Uninstall PeaceDeskHost…) unpairs every Mac, takes back the terminal keys, deletes its settings and history, and moves the app to the Trash. It no longer opens at login.
- **Updates and problem reports.** It doesn't check for updates by default. Choose 检查更新… (Check for Updates) to check once, or turn on 每天自动检查更新 (Check for Updates Daily). It only tells you about a new version, and never downloads it by itself. 反馈问题… (Report a Problem) shows you exactly what will be copied, and you paste and submit it yourself.
- **Installing.** One command can do it. If you only have one Mac, try `PeaceDeskDemo` first.
- **Experimental**, not yet tried on two real Macs: opening just one app; a desktop that follows the size of your window; magnifying the picture; trackpad gestures.
