# 更新日志 / Changelog

## 0.9.3（2027-01，预览版 / preview）

有苹果公证了，第一次打开不再被系统拦下。功能没有变。仍是预览版，还没有在两台真机之间完整连过。

- **用苹果开发者证书签名，也经过苹果公证**。第一次打开，系统只问一句，点「打开」就行。
- **从 0.9.2 或更早的版本更新，系统授权要重新给一遍**：录屏、键盘和鼠标、本地网络。换了签名，系统把它当成新的应用。配对和存的密码都还在。要在被控制的那台前面更新，别在外面换。以后再更新就不用了。

The apps are now notarized by Apple, so macOS no longer blocks the first launch. Nothing else has changed. This is still a preview, not yet run end to end between two real Macs.

- **Signed with an Apple developer certificate and notarized by Apple.** The first time, macOS only asks whether to open the app. Click Open.
- **When you update from 0.9.2 or earlier, you have to grant the permissions again**: screen recording, keyboard and mouse, and local network. The signature changed, so macOS treats the app as new. Pairing and saved passwords stay. Update the Mac to be controlled while you're at it, not from a distance. Later updates won't need this.

## 0.9.2（2026-12，预览版 / preview）

安装更简单了：打开 dmg，把图标拖进「应用程序」。仍是预览版，还没有在两台真机之间完整连过。

- **安装包换成 dmg**，不用解压。演示不用安装，直接在 dmg 里打开。
- **不拖，直接在 dmg 里双击 PeaceDesk 也行**：它会问你要不要「移到「应用程序」并重新打开」，和 PeaceDeskHost 一样。更新也是这样：打开新的 dmg，双击图标，点那个按钮，它自己退出旧的，放进废纸篓。
- **一行命令安装**：先把新版整份复制好，再换掉旧的。中途停下，旧的也还能用。
- **演示**：界面是英文时，假的那台 Mac 上的日期也写成英文。

Installing is simpler now: open the dmg and drag the icon to Applications. This is still a preview, not yet run end to end between two real Macs.

- **The downloads are now dmg files.** There's nothing to unzip. There's nothing to install for the demo: double-click its icon in the dmg.
- **You can also double-click PeaceDesk right in the dmg.** It offers “Move to Applications and Reopen”, as PeaceDeskHost already did. That's also how to update: open the new dmg, double-click the icon and click that button. It quits the old copy and puts it in the Trash.
- **Installing with one command.** The new version is copied completely before it replaces the old one, so stopping halfway leaves you with a working app.
- **Demo.** When the interface is in English, the pretend Mac shows its date in English too.

## 0.9.1（2026-12，预览版 / preview）

界面有英文了，还修了几处小问题。仍是预览版，还没有在两台真机之间完整连过。

- **界面有中文和英文**，跟着系统的语言走：系统是中文就显示中文（简体或繁体），其他都显示英文。
- **修好的**：
  - 断网刚恢复时按的键不会再丢：等新的连接真的接好，才说连上了。
  - 那台 Mac 锁着屏、又看不到画面时，存过密码的话，卡片上就能按指纹解锁。
  - 主窗口正等你回答一个问题时，在另外打开的窗口里按快捷键，不会再把它跳过去。
  - 主窗口缩在程序坞里时按 `⌃⌥⌘M`，小窗会直接出现在屏幕上，不再留在程序坞里。
  - 同时连着两台 Mac 时，「画面回到原来大小」的快捷键写在放大了画面的那一台的菜单里，不会写到另一台去。

The interface is now available in English, and a few small problems are fixed. This is still a preview, not yet run end to end between two real Macs.

- **Chinese and English.** The interface follows your Mac's language: Chinese (Simplified or Traditional) if your Mac is set to Chinese, English otherwise.
- **Fixed:**
  - Keys you press right after the network comes back are no longer lost. The window says it's connected only once the new connection is ready.
  - When the other Mac is locked and there's no picture, the card now offers “Unlock with Touch ID” if you've saved the password.
  - While the main window is waiting for you to answer a question, pressing a shortcut in another window no longer skips the question.
  - If the main window is minimized to the Dock when you press `⌃⌥⌘M`, the mini window now appears on the screen instead of staying in the Dock.
  - With two Macs connected at once, the shortcut for “Actual Size” is now shown in the menu for the Mac whose picture you've magnified, not in the other one's.

## 0.9.0（2026-12，预览版 / preview）

第一个公开版本。一台 Mac 控制另一台 Mac，打开就是它的桌面。没有账号，也没有我们的服务器。只在一台 Mac 上用合成画面测过，还没有在两台真机之间完整连过。两台都要 Apple 芯片、macOS 26 以上，这一版的界面只有中文。

- **看和操作**：有画面和声音，`⌘Tab` 这类系统快捷键也发得过去。每块屏一个窗口，没接显示器自己补一块；能全屏，也能缩成小窗。鼠标停在画面上就能滚，同一台 Mac 的几个窗口之间，第一下点击就算数。
- **文件和剪贴板**：两台共用剪贴板，文件和文件夹也行。文件能拖过去，也能从画面里拖出来；浏览器和「照片」里的图片也能直接拖。`⌃⌥⌘C` 拷下那台此刻的画面。
- **终端和端口**：不开画面也能开终端，关掉窗口，里面的程序接着跑。活停下来、程序响铃、传了 10 秒以上的文件传完，你这台会弹通知，能分别关。字体和大小记得住。回到那台前面，能接着用同一个终端。那台上跑的网页，映射一下端口就能在你这台打开。
- **不在它旁边的时候**：断开就锁屏，按指纹解锁，把那台的屏幕遮黑，远程锁屏、睡眠、重启、关机。
- **连过去**：配对时先点哪边都行，配好直接连上。按住程序坞里的图标能选连哪台；`peacedesk://` 开头的快捷网址放进书签和快捷指令，连之前先问一句。
- **要被控制的那台**：「出门前看一眼…」列出会让你连不上的事，「出门前实测」真的试一遍。「连接记录…」里有谁什么时候连过、谁没让连。「卸载 PeaceDeskHost…」取消所有配对，收回终端钥匙，删掉设置和记录，再把应用放进废纸篓，以后不会自动打开。
- **更新和反馈**：默认不查更新。点「检查更新…」查一次，也可以打开「每天自动检查更新」。只告诉你有新版，不会自己下载。「反馈问题…」先给你看要拷的内容，由你自己粘贴、自己发出。
- **安装**：一行命令也能装。只有一台 Mac，可以先看演示 `PeaceDeskDemo`。
- **试验**，还没有在两台真机上试过：只打开一个应用；那台的桌面大小跟着窗口变；放大画面；触控板手势。

First public release. Control one Mac from another: open it, and you're at the other Mac's desktop. No account, and no server of ours. It has only been tested on one Mac with synthetic video, and has not yet been run end to end between two real Macs. Both Macs need Apple silicon and macOS 26 or later. The interface of this version is only in Chinese.

- **Seeing and controlling.** Picture and sound, and system shortcuts such as `⌘Tab` go through. Each display gets its own window, and if no monitor is attached, PeaceDesk adds a virtual display. The window can go full screen, or shrink to a mini window. Scroll with the pointer over the picture, no click needed. When you switch between windows of the same Mac, the first click goes through.
- **Files and clipboard.** The two Macs share a clipboard, files and folders included. Drag files into the picture, or out of it. You can drag pictures straight from a browser or Photos. `⌃⌥⌘C` copies what the other Mac shows right now.
- **Terminal and ports.** Open a terminal with or without the picture. Close its window, and what's running in it keeps running. You get a notification when the work in it goes quiet, when a program rings the bell, or when a file transfer of 10 seconds or more finishes, and each can be turned off. It remembers the font and size. Back at the other Mac, you can pick up the same terminal there. Port forwarding opens a web page served by the other Mac on yours.
- **When you're not next to it.** The other Mac locks when you disconnect, and your fingerprint unlocks it again. Cover its screen, so people nearby see black. Lock, sleep, restart or shut it down remotely.
- **Getting connected.** Start pairing from either Mac, and it connects as soon as you're done. Press and hold the Dock icon to choose a Mac. Put a `peacedesk://` quick link in your bookmarks or Shortcuts, and it asks before it connects.
- **On the Mac to be controlled.** “Before You Leave…” lists what could keep you from connecting, and the “Pre-Trip Test” tries it for real. “Connection History…” shows who connected and when, and who was refused. “Uninstall PeaceDeskHost…” unpairs every Mac, revokes the terminal keys, deletes its settings and history, and moves the app to the Trash. It no longer opens at login.
- **Updates and problem reports.** It doesn't check for updates by default. Choose “Check for Updates…” to check once, or turn on “Check for updates daily”. It only tells you about a new version, and never downloads it by itself. “Report a Problem…” shows you exactly what will be copied, and you paste and submit it yourself.
- **Installing.** One command can do it. If you only have one Mac, try `PeaceDeskDemo` first.
- **Experimental**, not yet tried on two real Macs: opening just one app; a desktop that follows the size of your window; magnifying the picture; trackpad gestures.
