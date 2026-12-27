<h1 align="center">
  <a href="https://ai-tricky-monkey.github.io/PeaceDesk/"><img src="docs/assets/icon.png" alt="PeaceDesk icon" width="52" valign="middle" /></a> PeaceDesk
</h1>

<p align="center">
  <a href="https://github.com/ai-tricky-monkey/PeaceDesk/releases/latest"><img src="https://img.shields.io/badge/version-0.9.0%20preview-E57A54?style=flat-square" alt="Version 0.9.0 preview" /></a>
  <a href="#can-i-use-it"><img src="https://img.shields.io/badge/platform-macOS%2026%2B%20%7C%20Apple%20silicon-18181B?style=flat-square" alt="macOS 26 or later, Apple silicon" /></a>
  <a href="#build-from-source"><img src="https://img.shields.io/badge/Swift-6-F05138?style=flat-square&logo=swift&logoColor=white" alt="Written in Swift 6" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-AGPL--3.0--only-2563EB?style=flat-square" alt="License AGPL-3.0-only" /></a>
</p>

<p align="center">
  <sub><strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="https://ai-tricky-monkey.github.io/PeaceDesk/">Website</a> · <a href="#install">Install</a> · <a href="#using-it">Using it</a> · <a href="#when-it-wont-connect">When it won't connect</a> · <a href="#security">Security</a> · <a href="CHANGELOG.md">Changelog</a></sub>
</p>

<h2 align="center">Control one Mac from another.<br />Open it, and you're at the other Mac's desktop.</h2>

<p align="center">
  Type as soon as the picture appears, shortcuts like <code>⌘Tab</code> included. Close the window to disconnect.<br />
  The other Mac locks when you disconnect, and its screen can go black while you work.<br />
  When work in its terminal stops, you get a notification.<br />
  Free and open source. No paid tiers, no account, and no server of ours.
</p>

<p align="center"><strong>This is a preview. It hasn't been run end to end between two real Macs yet.<br />The interface is only in Chinese for now.</strong></p>

<h3 align="center">
  <a href="https://github.com/ai-tricky-monkey/PeaceDesk/releases/latest/download/PeaceDesk.zip"><ins>Download PeaceDesk</ins></a> &nbsp;·&nbsp; <a href="https://github.com/ai-tricky-monkey/PeaceDesk/releases/latest/download/PeaceDeskHost.zip"><ins>Download PeaceDeskHost</ins></a> &nbsp;·&nbsp; <a href="https://ai-tricky-monkey.github.io/PeaceDesk/"><ins>Visit the website →</ins></a>
</h3>

<p align="center"><sub>You need both: PeaceDesk on the Mac you control from, and PeaceDeskHost on the Mac to be controlled, called "the other Mac" below.<br />Only have one Mac? <a href="https://github.com/ai-tricky-monkey/PeaceDesk/releases/latest/download/PeaceDeskDemo.zip">Try the demo</a> with a pretend one.</sub></p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/demo-en-dark.webp" />
    <img src="docs/assets/demo-en-light.webp" alt="Animated demo: using another Mac inside a PeaceDesk window" width="960" />
  </picture>
</p>

<p align="center"><sub>A drawn demo. <a href="https://ai-tricky-monkey.github.io/PeaceDesk/">Try it yourself on the website</a>. The pictures here aren't from real Macs, and their contents are invented.</sub></p>

## Where it stands

- **0.9 is a preview, for people who want to help test it.** If you work remotely every day, keep what you have for now.
- **It hasn't been run end to end between two real Macs yet.** All testing was on one Mac, with synthetic video and a simulated network. Screen recording, keyboard and mouse control, locking and virtual displays still need real hardware.
- For your first try, have both Macs within reach and save your work. Apple's video encoder crashed once during testing and restarted the Mac. The cause is still unknown.

<details>
<summary><strong>What's been tested, and what still needs two real Macs</strong></summary>

| Tested on one Mac (synthetic video, simulated network) | Still needs two real Macs |
|---|---|
| Comparing numbers when pairing, and refusing Macs that aren't paired | Installing, granting permissions, pairing |
| Compressing, sending and decoding the picture, and making up for lost packets | Connecting on the same network, and over a private network |
| Reconnecting after the connection drops | Recovering by itself after a minute without a network |
| Each step of locking after you disconnect and unlocking with Touch ID, with a stand-in lock screen | Unlocking it once it's locked |
| Sending files and resuming them, sharing the clipboard | Sending a 1 GB file |
| Which shortcuts stay here and which go across | No monitor attached, two hours of continuous use |

There are more than 2,000 automated tests. They all run on one Mac, with a program standing in for the other. When the encoder crashed, several test processes were using it at once.

</details>

## Can I use it?

- Both Macs need **Apple silicon and macOS 26 or later**. No Intel Macs, Windows or iPhone.
- They have to be on **the same local network**, or the same private network, such as Tailscale. PeaceDesk has no relay server.
- After the other Mac restarts, someone has to log in before you can connect, so don't restart it while you're away. [Get ready before you leave](#away-from-home).
- **It isn't notarized by Apple**, so you have to [allow it yourself](#first-launch). A company-managed Mac may not let you.
- The interface is only in Chinese. This page adds the English to each label.

## Features

<table>
<tr>
<td width="46%" valign="middle">

### Open it, and you're there

With one Mac paired, open PeaceDesk, use Touch ID, and you're connected. You can type as soon as the picture appears. `⌘Tab`, `⌘Space` and `⌃` with the arrow keys go through too, once you grant one permission.

[Keyboard shortcuts →](#keyboard-shortcuts)

</td>
<td width="54%">
  <img src="docs/assets/home.webp" alt="The My Macs window listing three Macs, two ready to connect and one out of reach" width="100%" />
</td>
</tr>
<tr>
<td width="46%" valign="middle">

### Know when terminal work stops

Leave the other Mac's terminal open and do something else. When work in it runs for a while and then stops, you get a notification. Claude Code or Codex waiting for your reply counts too.

</td>
<td width="54%">
  <img src="docs/assets/terminal.webp" alt="A terminal window on the other Mac, with a program 61% done" width="100%" />
</td>
</tr>
<tr>
<td width="46%" valign="middle">

### Locks when you leave, can go black

The other Mac locks when you disconnect, and once you save its password, Touch ID unlocks it. You can also black out its screen while you work, except for the pointer and macOS password prompts. Anyone sitting at it can take it back by pressing `Esc` three times.

</td>
<td width="54%">
  <img src="docs/assets/cover.webp" alt="On the left, the other Mac's screen, black except for two lines of gray text on how to take it back. On the right, the PeaceDesk window on your Mac, still usable" width="100%" />
</td>
</tr>
<tr>
<td width="46%" valign="middle">

### A window per display, or just one app

Each display on the other Mac can have its own window, and with no monitor attached, it adds a virtual one. You can also bring over a single app (**experimental**, not yet tried on two real Macs) to use next to your own. Close its window, and the app goes back where it was.

</td>
<td width="54%">
  <img src="docs/assets/app.webp" alt="Your desktop, with one window that holds only the other Mac's code editor, in front of a layout app of your own" width="100%" />
</td>
</tr>
<tr>
<td width="46%" valign="middle">

### Drag files and pictures across

Drop files on a Finder folder in the picture and they land there, or drag files straight out of the picture. Images from a browser or Photos arrive as files. The clipboard is shared, so `⌘C` on one Mac and `⌘V` on the other works for files too.

</td>
<td width="54%">
  <img src="docs/assets/files.webp" alt="The file panel on the right of the window, listing the other Mac's Documents folder, with transfers in progress below" width="100%" />
</td>
</tr>
<tr>
<td width="46%" valign="middle">

### Shrink it and keep watch

Waiting for a build or a download? Press `⌃⌥⌘M`, and the window shrinks, stays on top and is view-only. Double-click it to go back to full size.

</td>
<td width="54%">
  <img src="docs/assets/mini.webp" alt="Your desktop, with the shrunken PeaceDesk window at the bottom right, on top of another window" width="100%" />
</td>
</tr>
</table>

Also:

- Enter a port, and web pages served by the other Mac open on yours at `http://localhost:port`.
- `⌃⌥⌘C` copies its picture, `⌃⌥⌘S` turns its sound on or off, `` ⌃⌥⌘` `` goes to the next Mac.
- Hold the Dock icon to pick a Mac, or put a quick link in your bookmarks or Shortcuts.
- Programs keep running when you close the terminal window. Back at that Mac, carry on in the same terminal.
- Typing in Chinese uses the other Mac's input method, and you can switch it from yours. Sound plays only on your Mac by default.
- Lock the other Mac, turn off its display, or have it sleep, restart or shut down.
- Its **连接记录…** (Connection History) shows who connected, when and for how long, and who was turned away.
- Up to 120 frames per second. If both displays support HDR, you can turn it on under **显示** (Display) in the toolbar. Neither is confirmed on real hardware.
- **Experimental**, not tried on two real Macs either: magnifying the picture, a desktop that follows your window's size, pinch and rotate gestures.

<details>
<summary><strong>Details: frame rate, delay, windows, screen cover, saved passwords</strong></summary>

- **Frame rate** follows whichever display refreshes more slowly. With several windows open, the front one gets up to 60 frames per second and the others 30.
- **Delay**: compressing, sending and decoding one frame takes 12.1 ms at the median, and 95% finish within 16.2 ms. That was measured on one Mac with synthetic video (3456 × 2234, sharp quality, 60 fps, M4 Max, December 26, 2026). It leaves out screen capture, display and real network time. The video code has changed since then, and this hasn't been measured again.
- **Picture quality** is automatic. When a lot changes at once, the picture goes soft, then sharpens soon after it settles.
- **On a slow network**, the title bar says **网络有点慢** (Network Is a Bit Slow) and which route you're on. If you're at home and it says **私有网络** (Private Network), check that both Macs are on the same Wi-Fi.
- **Windows**: up to 3 besides the main one. Up to 2 of those can be virtual displays you add, which go away when you close their windows. A single app uses one of those 2. Apps in full screen can't be brought over, and nothing is listed while the other Mac is locked.
- **A desktop that follows your window's size** (experimental): resize the window and let go, and the other Mac lays out its menus, icons and text again. There are no black bars, and text isn't scaled. Each change takes a second or two, and it all goes back a minute after you disconnect.
- **Magnifying the picture** (experimental): hold `⌃⌥⌘` and scroll to read small text. Move the pointer toward an edge to see more. `⌃⌥⌘0` goes back to the original size. In the mini window, you can pinch instead.
- **Mouse**: put the pointer over the picture and scroll, without clicking first. Between windows of the same Mac, the first click already counts.
- **Trackpad**: two-finger scrolling, pinching, rotating and a double-tap with two fingers go to the other Mac. The last three are experimental. Swipes with three or four fingers stay on your own Mac. To switch spaces on the other one, press `⌃←` or `⌃→`, and to see all its windows, press `⌃↑`. That takes the permission for system shortcuts.
- **Covering the screen**: the pointer still moves, macOS password prompts appear on top, and a display that was just plugged in may show for about half a second. Anyone sitting at the other Mac can take it back by pressing `Esc` three times or clicking three times quickly. It locks when they do, and you can't cover it again for 10 minutes.
- **Unlocking with Touch ID**: no password is saved unless you ask. A saved one is encrypted with a key in the Secure Enclave and stays on your Mac. Using it takes Touch ID or your Mac's login password. To remove it, choose **更多 → 不常改的 → 忘掉那台 Mac 的密码…** (More → Less Common → Forget the Other Mac's Password).
- **Sleep**: while PeaceDeskHost is accepting connections, the other Mac won't go to sleep by itself, though its display still turns off when nobody is connected. It can't stop the Mac from sleeping when the lid closes with no external display, when the battery runs out, or when someone chooses Sleep.

</details>

## How it compares

What it lacks: the top four rows below, plus recording, annotation, game controllers, microphone input and 4:4:4 color.

| | PeaceDesk<br /><sub>from its source code, not yet confirmed on two real Macs</sub> | UU Remote (UU 远程), by NetEase<br /><sub>from its [public documentation](https://uuyc.163.com/docs/llms-full.txt) of December 27, 2026, not tested</sub> |
|---|---|---|
| Connecting across networks | No, you set up a private network yourself | Yes, once both sign in to the same account |
| Phone and Windows apps, remote help for others | No | Yes |
| Logging in after a restart | No, use macOS Screen Sharing | Yes |
| Connecting with the lid closed | Only with a monitor and power connected | Yes, after turning on 保持唤醒 (Keep Awake) |
| Opening just one app | Yes, experimental | Not mentioned in the docs |
| A notification when work in the terminal stops | Yes | Not mentioned in the docs |
| Dragging a file out of the picture | Straight onto your Mac | Onto a floating ball, then click Send |
| Frame rate | Up to 120 | Up to 144, or 60 on a Mac's virtual displays |
| HDR | Can be turned on if both displays support it | Only between Windows PCs |
| Unlocking with a saved password | Yes | Yes, but the docs don't say if that includes Macs |
| Window per display, mini window, terminal, port forwarding, screen cover | Yes | Yes |

macOS Screen Sharing is already on your Mac and is enough for an occasional look. PeaceDesk adds a mini window, a terminal, port forwarding and Touch ID unlocking, which we didn't find in Apple's user guide. To connect from a phone, or without a private network, pick an app that uses an account.

## Install

| Which Mac | What to install |
|---|---|
| The Mac to be controlled, say a Mac mini in the study | [PeaceDeskHost](https://github.com/ai-tricky-monkey/PeaceDesk/releases/latest/download/PeaceDeskHost.zip) |
| The Mac you control from, say a MacBook Pro you carry | [PeaceDesk](https://github.com/ai-tricky-monkey/PeaceDesk/releases/latest/download/PeaceDesk.zip) |

Install both apps and get them to open, then pair them. You'll need each Mac's login password.

<details>
<summary><strong>Install with one command</strong></summary>

Open Terminal on the Mac you're installing on, then paste and run the command for it. The Mac to be controlled:

```bash
curl -fsSL https://raw.githubusercontent.com/ai-tricky-monkey/PeaceDesk/main/install.sh | bash -s -- host
```

The Mac you control from:

```bash
curl -fsSL https://raw.githubusercontent.com/ai-tricky-monkey/PeaceDesk/main/install.sh | bash
```

Just the demo, if you only have one Mac:

```bash
curl -fsSL https://raw.githubusercontent.com/ai-tricky-monkey/PeaceDesk/main/install.sh | bash -s -- demo
```

The script downloads the app, checks the checksum and the signature, puts it in Applications and opens it. It doesn't ask for an administrator password, change system settings or leave anything running in the background. If you'd rather check first, [read the script](https://github.com/ai-tricky-monkey/PeaceDesk/blob/main/install.sh).

If you rarely use Terminal, macOS may stop a command copied from a web page and say [**Possible malware, Paste blocked**](https://support.apple.com/en-us/127377). Check that it's the line above, then click **Paste Anyway**.

macOS doesn't put the quarantine mark on files downloaded with `curl`, so nothing is blocked the first time, and you can skip the three steps under First launch.

</details>

<details>
<summary><strong>Only have one Mac? Try the demo</strong></summary>

Download [PeaceDeskDemo](https://github.com/ai-tricky-monkey/PeaceDesk/releases/latest/download/PeaceDeskDemo.zip), unzip it and double-click it. It opens the real PeaceDesk window, connected to a pretend Mac with synthetic video. When that Mac is locked, its password is 1234. The **演示** (Demo) menu in the menu bar can cut the network, lock the screen or plug in a second display, so you can see what the window says.

It runs only on your own Mac and doesn't connect to any other. You have to allow it once too, as described below.

</details>

### First launch

The apps aren't notarized by Apple, so macOS blocks them the first time. Allow each one once, and maybe again after an update:

1. Unzip, drag the app into Applications, and double-click it. macOS says **Not Opened**. Click **Done**, not **Move to Trash**. Every app without notarization gets this. It isn't a sign of malware.
2. Go to **System Settings → Privacy & Security**, scroll down to **Security**, and click **Open Anyway**. The button stays for about an hour. If it's gone, double-click again.
3. macOS asks once more. Confirm, then use Touch ID or type your login password.

<details>
<summary><strong>Can't allow it, or macOS says it's damaged?</strong></summary>

- A company-managed Mac may not let you open it this way.
- Control-clicking and choosing Open no longer works. **Open Anyway** in System Settings is the only way.
- If macOS says the app is damaged, download it again instead of forcing it open. [How to check your download →](https://github.com/ai-tricky-monkey/PeaceDesk/releases/latest)

</details>

### On the Mac to be controlled: PeaceDeskHost

1. Open it and follow the window item by item. When macOS or the firewall asks, click **Allow**.
2. From macOS 27.3 on, the keyboard and mouse item takes a few more steps, explained below. Or choose **先不开，只看画面** (Not Now, View Only).
3. Pairing comes last. Do steps 1 and 2 on the Mac you control from, then come back and click **那边打开了，开始配对** (It's Open, Start Pairing). If both show the same 6-digit number, click **一致** (They Match) on each.
4. When the window says **可以连接** (Ready), you can close it. A laptop may say **现在能连，但合上盖子就断** (Ready, but Only While the Lid Is Open) instead. PeaceDeskHost keeps running in the menu bar.

### On the Mac you control from: PeaceDesk

1. Open it and click **Allow** when macOS asks about the local network. Otherwise it can't find the other Mac.
2. The other Mac shows up by itself. Click **配对** (Pair) next to it, then use Touch ID or your password. It waits up to 10 minutes, so either Mac can go first.
3. Once you've clicked **一致** on both, it connects right away. The first time, it asks whether to share the clipboard.
4. To send shortcuts like `⌘Tab` too, click **去打开** (Open Settings) in **设置…** (Settings) and grant the keyboard and mouse permission. This is optional. The first time one doesn't get through, PeaceDesk will tell you.

<p align="center">
  <img src="docs/assets/host.webp" alt="The PeaceDeskHost window, saying it is ready for connections, with the Macs that can connect listed below" width="40%" />
  &nbsp;
  <img src="docs/assets/pairing.webp" alt="The pairing window: a 6-digit number, and the question whether both Macs show the same one" width="40%" />
</p>

If the other Mac doesn't show up, start pairing on it and click **列表里没有？** (Not in the List?) to see its address. Then click **用地址配对…** (Pair by Address) on yours and type it in.

Once that works, disconnect. At the other Mac, test whether it can still be controlled while locked: save your work, click **出门前看一眼…** (Before You Leave) at the bottom left of the PeaceDeskHost window, and run **出门前实测** (Pre-Trip Test). Don't touch it for about two minutes, then type the password to unlock it.

<details>
<summary><strong>Permissions: what they're called, how to grant them</strong></summary>

The keyboard and mouse one has a different name depending on the macOS version:

| macOS | What it's called | How to grant it |
|---|---|---|
| 26 | Accessibility | Turn on the switch next to the app |
| 27.0 to 27.2 | Device Control and Data Access | Turn on the switch next to the app |
| 27.3 or later | System & App Protection Override | Follow the three steps below |

1. Click **+** below the list and pick the app from the recent requests. If it isn't there, find it in Applications.
2. When macOS asks which apps it can control, click **Override System Protections** at the bottom left. Don't click **Choose Apps** on the right, or it can only control the apps you pick.
3. macOS lists five items. Click **OK** for each, then **Allow System & App Protection Override**. Enter an administrator password and click **Modify Settings**.

Apple's support page calls the button at the bottom left **Bypass System Protections**. Other developers have seen **Override System Protections**. We haven't checked it on 27.3 ourselves, so it may be either one. Go by its position: bottom left.

If you clicked the wrong one, the window says **现在只能控制你选的那几个 App** (It Can Only Control the Apps You Chose). Select the app in the list, click **−** to remove it, and add it again.

PeaceDeskHost uses this permission to move the pointer and type on the other Mac. Without it you can still see the picture, but the other Mac locks when you disconnect, and then you can't unlock it from outside. To grant it later, click **去打开** (Open Settings) in the PeaceDeskHost window. PeaceDesk uses this permission only to send system shortcuts like `⌘Tab`.

The others are simpler:

- **Screen recording**: turn on the switch. If macOS says the app has to quit first, click **Quit & Reopen**. If it asks again, click **Allow**.
- **Local network**: click **现在就试** (Try It Now). **Folders**: click **一次问完** (Ask All at Once), or skip them if you don't need them. Click **Allow** on every prompt.
- **Open at login**: click **打开** (Turn On). Without it, you can't connect after the other Mac restarts.

</details>

<details>
<summary><strong>Pairing from a distance</strong></summary>

You need someone at the other Mac to help. Put both Macs on the same private network first. Your helper reads you the address, and you click **用地址配对…** (Pair by Address) on yours and type it in. If your list already shows another Mac, click **+** at the top right instead. When the numbers appear, compare them over the phone, and click **一致** only if they match.

Send these steps to the person at the other Mac:

1. On the Mac I'll be controlling, open this link to start the download: https://github.com/ai-tricky-monkey/PeaceDesk/releases/latest/download/PeaceDeskHost.zip
2. Open the Downloads folder, drag PeaceDeskHost into Applications, and double-click it there. If you still see a zip, double-click it first to unzip it.
3. A "Not Opened" message is normal. Click Done. Go to System Settings → Privacy & Security, scroll down to Security, click Open Anyway, and enter this Mac's login password.
4. The window goes through a few items one by one. When it sends you to System Settings, turn on the switch for PeaceDeskHost. When a prompt asks for permission, click Allow.
5. If the window mentions 系统与 App 保护覆盖 (System & App Protection Override), follow the three steps it lists: click + and pick PeaceDeskHost; click Override System Protections at the bottom left (it may say Bypass System Protections), not Choose Apps; click OK for each item, then Allow System & App Protection Override; enter the password and click Modify Settings.
6. When you get to 到另一台 Mac 上打开 PeaceDesk (Open PeaceDesk on the Other Mac), click 那边打开了，开始配对 (It's Open, Start Pairing), then 列表里没有？ (Not in the List?), and read me the address marked 私有网络 (Private Network). If both Macs show the same number, click 一致 (They Match). If two minutes have passed, click 再等两分钟 (Wait Two More Minutes).

</details>

## Using it

Open it to connect, and close the window to disconnect. Hold `⌥` while opening it to see the list first. It asks for Touch ID or your password the first time you connect after opening it, and again after 12 hours.

### Keyboard shortcuts

These belong to PeaceDesk. Everything else goes to the other Mac, including these with `⇧` added.

| Keys | What they do |
|---|---|
| `⌃⌥⌘ Esc` | Release the keyboard. Click the picture to take control again |
| `⌃⌥⌘ 1` to `9` | Switch to that display |
| `⌃⌥⌘ Return` | Enter or leave full screen. Push the pointer to the top center for the toolbar |
| `⌃⌥⌘ M` | Enter or leave the mini window |
| `⌃⌥⌘ F`, `⌃⌥⌘ T` | Files, terminal |
| `⌃⌥⌘ C` | Copy the other Mac's picture |
| `⌃⌥⌘ S` | Turn the other Mac's sound on or off |
| `` ⌃⌥⌘ ` `` | Go to the next Mac's window. It's the key above `Tab` |
| `⌃⌥⌘` and scroll, `⌃⌥⌘ 0` | Magnify, back to original size (experimental) |
| `⌃⌥⌘ H` | Hide all PeaceDesk windows |

### Common tasks

The toolbar has icons only. Hover for their names: **显示** (Display, sliders), **文件** (Files, folder), **终端** (Terminal), **更多** (More, three dots).

| To do this | How |
|---|---|
| Send or get files | Drag them in or out. If no folder is recognized, they go to its Downloads → PeaceDesk |
| Open a terminal | **终端** in the toolbar, or **⋯ → 打开终端** (Open Terminal) in the list. Turn on Remote Login on the other Mac first |
| Get notified when work stops | Leave the terminal window open. Notifications can be turned off in **设置…** (Settings) |
| See a web page it serves | **更多 → 端口映射…** (Port Forwarding). This needs Remote Login too |
| Open more windows, or just one app | **显示 → 在新窗口打开** (Open in New Window) |
| Match its desktop to your window (experimental) | Under **显示**, choose **另建一块，大小跟着窗口变** (New Display, Sized to the Window) |
| Unlock with Touch ID | While it's locked, click **记住密码…** (Remember Password) at the top of the picture |
| Cover its screen | **更多 → 遮住那台 Mac 的屏幕** (Cover That Mac's Screen). It stays on for later connections |
| Fix a broken picture | **更多 → 不常改的 → 刷新画面** (Less Common → Refresh Picture) |

<details>
<summary><strong>Connect from the Dock, a quick link or Shortcuts</strong></summary>

- **Dock**: hold the PeaceDesk icon and pick a Mac. If the app is still open with no windows, click the icon to see the list.
- **Quick link**: in the list, choose **⋯ → 拷贝快捷网址** (Copy Quick Link) for that Mac. You get a line like `peacedesk://connect/3fa9c1d2`. Put it in your bookmarks or in Raycast, and one click connects.
- **Shortcuts**: create a shortcut, add the **Open URLs** action, and paste the link into it.
- **Terminal**: `open peacedesk://connect/3fa9c1d2`. Change `connect` to `terminal` to open that Mac's terminal instead.

It asks before connecting, because web pages can open links like this too. To stop it from asking, use the link you copy from **⋯**, which has a code in it. A link written with the Mac's name asks every time. After installing a new version, open the app once so that macOS recognizes these links.

</details>

<details>
<summary><strong>Details: toolbar, terminal, port forwarding, files, screen cover</strong></summary>

**Toolbar**

- If the other Mac has two or more displays, **屏幕** (Displays) comes first, on the left. Pick the one to see there, or create a new one. With one display, it's all under **显示**.
- **显示** also has full screen, the mini window, magnifying, data saver, HDR and frame rate. **更多** also has locking, switching the input method, and power.
- To choose how soon the other Mac locks after you disconnect, go to **更多 → 不常改的 → 断开后** (After Disconnecting): right away, after 1 minute or after 5.
- To hear the sound on the other Mac as well, turn on **更多 → 不常改的 → 那台 Mac 也出声** (Play Sound on the Other Mac Too).

**Terminal**

- On the other Mac, turn on Remote Login in **System Settings → General → Sharing**, for your own account only. The terminal uses the ssh that comes with macOS.
- The first time, it asks whether to skip the password from then on. The key is in your Mac's Secure Enclave, and you can revoke it at any time with **更多 → 不常改的 → 收回终端授权…** (Revoke Terminal Access).
- It uses `tmux` if the other Mac has it, and the `screen` command that comes with macOS if not. Programs keep running when you close the window or lose the connection, and next time you're back in the same session. Type `exit` to end it.
- Scroll up to see earlier output. With `screen`, the terminal tells you which keys to press to see what you missed while disconnected.
- Pick a font with **显示 → 终端字体…** (View → Terminal Font) in the menu bar. `⌘+` and `⌘−` change the size.
- Back at the other Mac, click the menu bar icon and choose **在这里接着用远程终端** (Continue the Remote Terminal Here).

**When work stops**

- It can't tell a finished job from one waiting for your reply, so it notifies you for both. It only watches for new output, so a program that works silently counts as stopped, too. Very short jobs are left out.
- Click the notification to go to that terminal. Each terminal notifies you at most once every 10 seconds, and the notification goes away once you've looked.
- You're also notified when a program rings the bell or sends a message of its own (OSC 9 or 777), and when a transfer that took more than 10 seconds is done. You can turn each of these off in **设置…** (Settings, `⌘,`).

**Port forwarding**

- Enter a port on the other Mac. Other devices on its local network work too. The first time, click **授权** (Authorize).
- This also goes over the ssh that comes with macOS, and listens only on `127.0.0.1` on your Mac.

**Files, copy and paste**

- Files copied on the other Mac come over by themselves when you leave its window. Anything over 1 GB, or that would take more than half a minute, waits until you click **取到这台 Mac** (Fetch to This Mac) at the top of the picture, and then goes to Downloads. An interrupted transfer picks up where it left off.
- `⌃⌥⌘F` opens the file panel, which shows the other Mac's home folder and external disks. Select something and click **取回** (Fetch). Zip `.app` bundles first.
- While you're watching the picture, files give way to it and go more slowly. If you need them sooner, click **优先传文件** (Prioritize Files) in the file panel. The picture may stutter.
- Turn the shared clipboard on or off at any time with **更多 → 共用剪贴板** (Share Clipboard). To share one way only, turn the other way off under **更多 → 不常改的**.

**Covering the screen**

- On the other Mac, the option to require a password in **System Settings → Lock Screen** has to be set to **Immediately**. Otherwise the screen can't be covered. When it isn't covered, a notice stays at the top of the picture, with the reason if it's known.

</details>

## Away from home

Both Macs have to be on the same private network, such as Tailscale. While both are on it, connect once at home, and PeaceDesk remembers the address for later. Before you leave, click **出门前看一眼…** (Before You Leave) in PeaceDeskHost and take care of what it lists.

<details>
<summary><strong>With Tailscale, set up once at home</strong></summary>

1. Install Tailscale on both Macs and sign in to the same account. When macOS asks to add a VPN configuration, click Allow.
2. Once both say they're connected, connect with PeaceDesk once. It remembers the other Mac's address.
3. On Tailscale's admin page, choose Disable Key Expiry for the Mac to be controlled. Otherwise someone has to sign in at it again after 180 days, the default.
4. Test it before you leave: turn off Wi-Fi on the Mac you control from, use your phone's hotspot, and connect.

Tailscale is a separate product with its own account. If the two Macs can't reach each other directly, traffic goes through its relay, which is slower. PeaceDesk has already encrypted it, so the relay can't read it.

</details>

<details>
<summary><strong>What to check before you leave</strong></summary>

<table>
<tr>
<td width="66%" valign="middle">

1. If the PeaceDeskHost window lists anything under **要处理的问题** (Problems to Fix), deal with that first. Then click **出门前看一眼…** (Before You Leave) and run **出门前实测** (Pre-Trip Test). Someone has to be there to type the password and unlock it afterwards.
2. Keep it plugged in with the lid open. Without an external display, it sleeps when the lid closes.
3. If **值得先做的** (Worth Doing First) lists **出门前打开一次，把录屏授权续上** (Renew Screen Recording Before You Leave), click **现在就试** (Try It Now), then **Allow**. macOS asks about screen recording again from time to time.
4. Turn on Screen Sharing and Remote Login in System Settings, for your own account only. They're your way in if something goes wrong with PeaceDeskHost.
5. Don't update macOS on it while you're away. An update may undo the permissions.
6. Plan for a restart you didn't ask for. Until someone logs in, the private network app may not be running, so you can't find the Mac from outside. It's best to leave another device on in the same local network, and to log in from there with Screen Sharing.
7. Use it at home for a few days in a row before you rely on it from far away.

</td>
<td width="34%">
  <img src="docs/assets/check.webp" alt="The Before You Leave page in PeaceDeskHost: what to do first, the pre-trip test, and what it can't check by itself" width="100%" />
</td>
</tr>
</table>

</details>

## When it won't connect

The window says what it found, and the button on the card is the next step. If PeaceDeskHost itself fails, macOS Screen Sharing still gets you in, so turn that on before you leave.

<p align="center">
  <img src="docs/assets/reach.webp" alt="A card in the middle of the window explaining why the other Mac can't be reached, with buttons for what to do next" width="480" />
</p>

<details>
<summary><strong>What to do in each case</strong></summary>

| What happened | What to do |
|---|---|
| Disk still locked after a restart | From the same local network, log in to the other Mac with ssh and enter the login password to unlock the disk |
| Stuck at the login window | Log in with macOS Screen Sharing. It has to be on, with both Macs on the same local network, or on a private network that has already connected by itself. Tailscale's App Store version only runs after someone logs in |
| It's locked and you can't see the picture | Unlock it with Screen Sharing. The picture comes back by itself |
| Screen recording has expired | Get in with Screen Sharing and click **Allow** |
| PeaceDeskHost isn't accepting connections | Click **把它叫起来** (Wake It) on the card. The button appears only if Remote Login is on there. If its terminal still asks you for a password, PeaceDesk copies a command and opens the terminal: log in, paste it and press Return. If that doesn't help, get in with Screen Sharing, open PeaceDeskHost, and see whether someone chose **停止接受连接** (Stop Accepting Connections) |
| It asks you to pair again | The pairing was removed on the other Mac, or its data was deleted. Pair again, with someone at each Mac |

The steps for the first two, and the command that starts PeaceDeskHost, are in the list under **⋯ → 连不上时的办法…** (If You Can't Connect).

</details>

## Security

- No account, no server of ours, no data collected. Only checking for updates contacts GitHub, and it's off by default.
- Only paired Macs can connect. Others are refused during the TLS 1.3 handshake. Each Mac's identity key stays in its own Secure Enclave and can't be exported.
- A paired Mac can connect at any time, see the screen, use the keyboard and mouse, and read and save files in the home folder and on external disks. Nobody there is asked first. To end that, click **⋯ → 取消配对…** (Unpair) next to it in PeaceDeskHost.
- When you disconnect, the other Mac locks at once. If the network drops, it locks after 30 seconds, with its desktop open until then.
- `PeaceDesk.app` has no code that records the screen, listens on a port or simulates input, so nobody can use it to control your Mac.
- The other Mac only handles connections from local and private network addresses, on port 7790, plus 7791 while pairing. **Don't open these ports to the internet on your router.**
- If someone else manages your Mac, assume they can see the picture, your keystrokes and the files you fetch.

[SECURITY.md](SECURITY.md) covers what this doesn't protect against and how to report a vulnerability.

<details>
<summary><strong>Updates, problem reports, logs: what leaves your Mac</strong></summary>

**Checking for updates.** PeaceDesk only talks between your own two Macs, with one exception: it can ask GitHub which version is the latest. By default it never asks. It asks once when you choose 检查更新… (Check for Updates), and once a day only if you turn on 每天自动检查更新 (Check for Updates Daily); if a daily check gets no answer, it tries again an hour later. It contacts only api.github.com, and sends nothing but the request itself and the app's name: no version number, system, language, identifier or cookies. As with any website, GitHub sees your IP address. Each Mac checks on its own. The app never downloads or installs anything by itself: 去下载 (Download) only opens the release page in your browser.

**Report a problem.** Choose 帮助 → 反馈问题… (Help → Report a Problem) in the menu bar; in PeaceDeskHost it's under 帮助 at the bottom of the window. You first see exactly what will be copied: app and macOS versions and Mac models, plus how fast recent connections were and how they ended (in PeaceDesk), or whether each of the three permissions is granted (in PeaceDeskHost). Nothing is copied until you click 拷贝并打开 (Copy and Open), which also opens GitHub's issue page for you to paste and submit yourself. The text has no names, addresses or accounts, and this feature never sends anything on its own.

**Logs** stay on each Mac.

- `~/Library/Logs/PeaceDesk/link.log` on your Mac: how fast each connection was, how often it dropped and how it ended. No names or addresses.
- `~/Library/Logs/PeaceDeskHost/host.log` on the other Mac: times, actions, device names and the addresses connections came from. **连接记录…** (Connection History) is read from it, and **清空记录…** (Clear History) deletes it too.
- Neither records keystrokes, the clipboard or file contents.

</details>

<details>
<summary><strong>If you lose the Mac you control from</strong></summary>

Log in to the other Mac with ssh from another device and run:

```bash
/Applications/PeaceDeskHost.app/Contents/MacOS/PeaceDeskHost --remove-device
```

It lists the paired Macs. Add a name or number to unpair one: its connection drops at once, the other Mac locks, and its terminal access goes too.

</details>

## Updating and uninstalling

Update both, PeaceDeskHost first, with someone at that Mac. Dragging PeaceDeskHost to the Trash doesn't uninstall it. Choose **卸载 PeaceDeskHost…** (Uninstall PeaceDeskHost) from its menu bar icon.

<details>
<summary><strong>Updating</strong></summary>

To look for a new version, choose **检查更新…** (Check for Updates) from the PeaceDesk menu at the top of the screen. For PeaceDeskHost, it's under the menu bar icon.

Keep the old downloads for now. Different versions can still connect, just without the new features.

- **PeaceDeskHost**: update it at the Mac itself. Unzip the new one, double-click it, and click **移到「应用程序」并重新打开** (Move to Applications and Reopen). The old copy goes to the Trash, and the connection comes back by itself ten seconds or so later. Don't do this while you're away: if the permissions don't survive, you can't see or control that Mac. If it can't wait, first make sure you can get in from outside with macOS Screen Sharing.
- **PeaceDesk**: quit it, replace the copy in Applications, and open the new one. There's no need to pair again.

macOS will probably block the new download once more. Allow it as on [first launch](#first-launch). Pairing and permissions should still be there. If the PeaceDeskHost window shows nothing under **要处理的问题** (Problems to Fix), and your Mac is still listed under **能连它的 Mac** (Macs That Can Connect), all is well.

</details>

<details>
<summary><strong>Uninstalling</strong></summary>

If you only drag the app to the Trash, it's still set to start by itself, and the key for the terminal is still there.

**PeaceDeskHost (the other Mac)**: at that Mac, choose **卸载 PeaceDeskHost…** (Uninstall PeaceDeskHost) from the menu bar icon. If someone is controlling that Mac, disconnect first. Uninstalling removes every pairing, revokes the terminal keys, deletes settings and records, moves the app to the Trash, and finally stops it from starting at login. The permissions in System Settings stay. Remove those yourself under **Privacy & Security**.

**PeaceDesk (your Mac)**

1. In the PeaceDeskHost window on the other Mac, click **⋯ → 取消配对…** (Unpair) next to your Mac.
2. Quit PeaceDesk. Delete `PeaceDesk.app` from Applications, and these from your Library folder. The key used to connect is among them, and it can't be recovered:

   ```text
   ~/Library/Application Support/io.peacedesk.controller
   ~/Library/Caches/io.peacedesk.controller
   ~/Library/Logs/PeaceDesk
   ~/Library/Preferences/io.peacedesk.controller.plist
   ```

3. In **System Settings → Privacy & Security**, remove it from **Local Network** and from the permission it used to send shortcuts.

**If PeaceDeskHost won't open, do it by hand**

1. Stop it, and stop it from starting by itself:

   ```bash
   launchctl bootout gui/$(id -u)/io.peacedesk.host
   ```

2. Delete `PeaceDeskHost.app` from Applications, and these:

   ```text
   ~/Library/LaunchAgents/io.peacedesk.host.plist
   ~/Library/Application Support/io.peacedesk.host
   ~/Library/Caches/io.peacedesk.host
   ~/Library/Logs/PeaceDeskHost
   ~/Library/Preferences/io.peacedesk.host.plist
   ```

3. If you ever used the terminal without a password, or authorized port forwarding, delete the lines containing `peacedesk:` from `~/.ssh/authorized_keys`.
4. If you created `/etc/ssh/sshd_config.d/050-peacedesk.conf`, delete it with `sudo`. Otherwise Remote Login keeps accepting public keys only.
5. If you no longer need them, turn off Screen Sharing and Remote Login.

</details>

## Build from source

You need Xcode 27.3 or later. Try the demo first. One Mac is enough:

```bash
git clone https://github.com/ai-tricky-monkey/PeaceDesk.git
cd PeaceDesk
swift run peacedesk-demo
```

<details>
<summary><strong>Create a certificate and build the two apps</strong></summary>

First, create a code signing certificate of your own:

1. Open Keychain Access and choose **Certificate Assistant → Create a Certificate…** from its menu.
2. Pick any name. Set the identity type to **Self Signed Root** and the certificate type to **Code Signing**.
3. Keep using this one. macOS ties permissions such as screen recording, keyboard and mouse to the signature, so with a different certificate you have to grant them all again.

Then set its name. Without it, the scripts stop:

```bash
export PEACEDESK_SIGN_IDENTITY="Your Certificate Name"
scripts/build-app.sh controller
scripts/build-app.sh host
scripts/check.sh --skip-bench
scripts/package.sh
```

- `build-app.sh` builds and signs `PeaceDesk.app` and `PeaceDeskHost.app` into `build/`.
- `check.sh` runs all the tests, then looks at both built apps: whether their security settings are right, and whether `PeaceDesk.app` contains code that records the screen, listens on a port or simulates input. It exits with 1 if anything fails.
- `package.sh` zips both apps and the demo, and writes `SHA256SUMS.txt`.

If a script can't find your certificate, check that you typed its name exactly. `security find-identity -p codesigning` lists what you have. To see whether it compiles at all, use `-` as the name. That gives you an ad-hoc signature, and you'll have to grant permissions again after every build.

`--skip-bench` only leaves out the video benchmark, which takes about 7 minutes. The tests use the hardware video encoder too, so save your work first either way, and run one copy at a time. [Where it stands](#where-it-stands) explains why.

</details>

## License and thanks

- Licensed under [AGPL-3.0-only](LICENSE). `Copyright (C) 2026 ai-tricky-monkey`. Using it yourself comes with no obligations. If you pass it on, or let others use a modified version over a network, offer the source under the same license.
- [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) (MIT) draws the text in the terminal. It's the [only third-party dependency](THIRD_PARTY_NOTICES.md). Thanks to its author.
- What we need most: results from real Macs. If it won't connect, freezes or looks wrong, [open an issue](https://github.com/ai-tricky-monkey/PeaceDesk/issues/new/choose).
- By the same author: [PeaceClaude](https://github.com/ai-tricky-monkey/PeaceClaude).

<details>
<summary><strong>Changing the code, renaming and republishing, packaging</strong></summary>

- To change the code, start with [CONTRIBUTING.md](CONTRIBUTING.md). Code comments and most of [DESIGN.md](DESIGN.md) are in Chinese. The copyright holder may also release code you contribute under other terms.
- A modified version that you pass on needs another name and icon. See [NOTICE](NOTICE).
- The public history starts at 0.9.0. Earlier commits aren't included.
- There is no public CI. The downloads are packaged on the author's own Mac, so run the tests yourself.

</details>
