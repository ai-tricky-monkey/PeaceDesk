<h1 align="center">
  <a href="https://ai-tricky-monkey.github.io/PeaceDesk/"><img src="docs/assets/icon.png" alt="PeaceDesk 的图标" width="52" valign="middle" /></a> PeaceDesk
</h1>

<p align="center">
  <a href="https://github.com/ai-tricky-monkey/PeaceDesk/releases/latest"><img src="https://img.shields.io/badge/%E7%89%88%E6%9C%AC-0.9.2%20%E9%A2%84%E8%A7%88%E7%89%88-E57A54?style=flat-square" alt="版本 0.9.2 预览版" /></a>
  <a href="#能不能用"><img src="https://img.shields.io/badge/%E5%B9%B3%E5%8F%B0-macOS%2026%2B%20%7C%20Apple%20%E8%8A%AF%E7%89%87-18181B?style=flat-square" alt="macOS 26 以上，Apple 芯片" /></a>
  <a href="#从源码构建"><img src="https://img.shields.io/badge/Swift-6-F05138?style=flat-square&logo=swift&logoColor=white" alt="用 Swift 6 写成" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/%E5%BC%80%E6%BA%90%E5%8D%8F%E8%AE%AE-AGPL--3.0--only-2563EB?style=flat-square" alt="开源协议 AGPL-3.0-only" /></a>
</p>

<p align="center">
  <sub><a href="README.md">English</a> · <strong>简体中文</strong> · <a href="https://ai-tricky-monkey.github.io/PeaceDesk/">官网</a> · <a href="#安装">安装</a> · <a href="#怎么用">怎么用</a> · <a href="#连不上时">连不上时</a> · <a href="#安全边界">安全</a> · <a href="CHANGELOG.md">更新日志</a></sub>
</p>

<h2 align="center">一台 Mac 控制另一台 Mac，打开就是它的桌面。</h2>

<p align="center">
  画面一出来就能打字，<code>⌘Tab</code> 这类快捷键也归它，关掉窗口就是断开。<br />
  你一断开，它就锁屏；它旁边有人，还能把屏幕遮黑。终端里的活停下来，会通知你。<br />
  免费，源码公开，不分会员，不用注册账号，也没有我们的服务器。
</p>

<p align="center"><strong>现在是预览版，还没有在两台真机之间完整连过。</strong></p>

<h3 align="center">两台 Mac，各装一个</h3>

<table align="center">
  <tr>
    <th width="45%">你拿来控制的 Mac</th>
    <td width="10%" rowspan="3" align="center" nowrap>控制<br />→</td>
    <th width="45%">要被控制的 Mac</th>
  </tr>
  <tr>
    <td align="center" valign="top"><img src="docs/assets/icon.png" alt="PeaceDesk 的图标" width="72" /><br /><sub>你坐在这台前面，在窗口里用另一台。<br />例如随身的 MacBook Pro</sub></td>
    <td align="center" valign="top"><img src="docs/assets/icon-host.png" alt="PeaceDeskHost 的图标" width="72" /><br /><sub>它把画面送过来，键盘鼠标听你的。<br />例如书房的 Mac mini</sub></td>
  </tr>
  <tr>
    <th><a href="https://github.com/ai-tricky-monkey/PeaceDesk/releases/latest/download/PeaceDesk.dmg">下载 PeaceDesk</a>（dmg）</th>
    <th><a href="https://github.com/ai-tricky-monkey/PeaceDesk/releases/latest/download/PeaceDeskHost.dmg">下载 PeaceDeskHost</a>（dmg）</th>
  </tr>
</table>

<p align="center">
  <a href="https://ai-tricky-monkey.github.io/PeaceDesk/"><ins>打开官网 →</ins></a><br />
  <sub>下面说的「那台 Mac」，就是要被控制的那台。<br />只有一台 Mac，想先看看？下载<a href="https://github.com/ai-tricky-monkey/PeaceDesk/releases/latest/download/PeaceDeskDemo.dmg">演示</a>，不用安装，它连的是一台假的。</sub>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/demo-zh-dark.webp" />
    <img src="docs/assets/demo-zh-light.webp" alt="会动的演示：在 PeaceDesk 的窗口里操作另一台 Mac" width="960" />
  </picture>
</p>

<p align="center"><sub>画的演示，<a href="https://ai-tricky-monkey.github.io/PeaceDesk/">官网上可以自己点着玩</a>。这一页的图都不是真机截屏，内容是编的。</sub></p>

## 现在做到哪一步

- **0.9 是预览版，适合愿意帮忙试的人。** 平时靠远程干活的，先接着用你现在的软件。
- **还没有在两台真机之间完整连过。** 只在一台 Mac 上测过，画面是合成的，网络是模拟的。录屏、键盘鼠标、锁屏和虚拟屏，都还等着真机验证。
- 第一次用，请在两台 Mac 都够得着的时候试，先存好手头的东西。跑测试时苹果的视频编码器崩过一次，整台 Mac 重启，原因还没确定。

<details>
<summary><strong>哪些验过，哪些还要在两台真机上验</strong></summary>

| 在一台 Mac 上验过（合成画面、假网络） | 还要在两台真机上验 |
|---|---|
| 配对时核对数字，没配对过的连不上 | 安装、授权、配对 |
| 画面压缩、传过去、解出来，丢包以后怎么补回来 | 同一网络连接、私有网络连接 |
| 断线以后自己接回来 | 断网一分钟自己恢复 |
| 断开后锁屏、按指纹解锁的每一步，锁屏是假的 | 锁屏后解开 |
| 传文件，断了接着传；剪贴板两台共用 | 传 1 GB 文件 |
| 哪些快捷键留在这边，哪些送过去 | 没接显示器、连续用两小时 |

自动测试有两千多个，全在一台 Mac 上跑，另一台由程序假扮。编码器崩溃那次，有好几个测试进程同时在用它。

</details>

## 能不能用

- 两台都要是 **Apple 芯片、macOS 26 以上**。Intel 的 Mac、Windows、iPhone 都不行。
- 两台要在**同一个局域网**，或者同一个私有网络里，例如 Tailscale。PeaceDesk 没有自己的中转服务器。
- 那台 Mac 重启以后，有人登录了才连得上，所以人在外面别点重启。[出门前要准备好](#出门在外)。
- **没有苹果公证**，第一次打开要[手动放行](#第一次打开)。公司管理的 Mac 可能不让。
- 界面有中文（简体、繁体）和英文，跟着系统的语言走：系统是中文就显示中文，其他都显示英文。想单独换，到「系统设置 → 通用 → 语言与地区」，在「应用程序」里加上它。

## 核心特性

<table>
<tr>
<td width="46%" valign="middle">

### 打开就是那台 Mac

只配对过一台时，打开、按一下指纹就连上，画面一出来就能打字。`⌘Tab`、`⌘空格`、`⌃` 加方向键也发得过去，要先给一项系统授权。

[看快捷键 →](#快捷键)

</td>
<td width="54%">
  <img src="docs/assets/home.webp" alt="「我的 Mac」窗口，列着三台 Mac：两台可以连接，一台现在连不上" width="100%" />
</td>
</tr>
<tr>
<td width="46%" valign="middle">

### 终端里的活停下来，就叫你

让那台 Mac 的终端开着，去做别的。里面的活忙了一阵停下来，就弹一条通知，点一下回到那里；Claude Code、Codex 停下来等你回话也算。

</td>
<td width="54%">
  <img src="docs/assets/terminal.webp" alt="那台 Mac 的终端窗口，里面的程序跑到了 61%" width="100%" />
</td>
</tr>
<tr>
<td width="46%" valign="middle">

### 断开就锁屏，还能遮黑

你一断开，那台 Mac 就锁屏；存一次它的密码，以后按指纹解锁。控制的时候还能把它的屏幕遮黑，光标和系统的密码弹窗遮不住。坐在它前面的人连按 3 次 `Esc` 就能收回。

</td>
<td width="54%">
  <img src="docs/assets/cover.webp" alt="左边是那台 Mac 的屏幕，全黑，只有两行灰字说怎么收回。右边是你这台上的 PeaceDesk 窗口，照常能用" width="100%" />
</td>
</tr>
<tr>
<td width="46%" valign="middle">

### 一块屏一个窗口，或者只打开一个应用

那台 Mac 有几块屏，就能开几个窗口；没接显示器，它会自己补一块。也能只拿一个应用过来（**试验**，还没有在两台真机上试过），和你自己的窗口摆在一起，关掉窗口就回原处。

</td>
<td width="54%">
  <img src="docs/assets/app.webp" alt="你这台的桌面上，一个窗口里只有那台 Mac 的代码编辑器，后面是你自己的排版软件" width="100%" />
</td>
</tr>
<tr>
<td width="46%" valign="middle">

### 文件和图片直接拖

拖到画面里访达的哪个文件夹上，就放进哪个；画面里的文件，也能直接拖出来。浏览器和「照片」里的图片，拖过去就是文件。剪贴板两台共用，文件也能一边 `⌘C`、另一边 `⌘V`。

</td>
<td width="54%">
  <img src="docs/assets/files.webp" alt="窗口右边开着文件面板，上面是那台 Mac「文稿」里的文件，下面是正在传的文件和进度" width="100%" />
</td>
</tr>
<tr>
<td width="46%" valign="middle">

### 缩成小窗盯着

等编译、等下载的时候，按 `⌃⌥⌘M` 缩成小窗。它一直在最前面，只看不控制，双击回到原来大小。

</td>
<td width="54%">
  <img src="docs/assets/mini.webp" alt="你这台的桌面，右下角是缩小以后的 PeaceDesk 窗口，压在别的窗口上面" width="100%" />
</td>
</tr>
</table>

还有这些：

- 那台上跑的网页，填个端口，在你这台打开 `http://localhost:端口` 就能看。
- `⌃⌥⌘C` 拷下那台的画面，`⌃⌥⌘S` 开关它的声音，`` ⌃⌥⌘` `` 换到下一台 Mac。
- 按住程序坞里的图标选连哪台；快捷网址能放进书签和快捷指令。
- 关掉终端窗口，程序接着跑；回到那台前面，能接着用同一个终端。
- 中文在那台上组字，这边能切它的输入法；声音默认只在你这台放。
- 能远程锁屏、关屏幕、睡眠、重启、关机。
- 那台的「连接记录…」里有谁什么时候连过、连了多久、谁没让连。
- 帧率最高 120。两边屏幕都支持时，可以在工具栏的「显示」里打开 HDR。这两样都没在真机上验证过。
- **试验**，也没有在两台真机上试过：滚动放大画面，那台的桌面大小跟着窗口变，捏合和旋转送过去。

<details>
<summary><strong>更细的：帧率、延迟、窗口、遮黑、存密码</strong></summary>

- **帧率**照两边屏幕里刷新慢的那块走。同时开着几个窗口时，最前面那个最高 60 帧，其余 30 帧。
- **延迟**：一帧画面压缩、传过去、解出来，中位数 14–18 ms，95% 在 27 ms 以内。这是在一台 Mac 上用合成画面测了两次的结果（3456×2234，清晰，60 帧，M4 Max，0.9.0，2026-12-27，后台同时在编译别的程序），没有算录屏、显示和真实网络的时间。
- **画质**自动调。大面积变化时先糊一下，停住后很快补清楚。
- **网络慢**的时候，标题栏会写「网络有点慢」和走的是哪条路。人在家却写着「私有网络」，先看两台是不是连着同一个 Wi-Fi。
- **窗口**最多另开 3 个，其中另建的虚拟屏最多 2 块，关掉窗口就撤。只打开一个应用，占的也是这 2 块里的一块；那边全屏的应用搬不动，锁着屏时列不出来。
- **桌面大小跟着窗口变**（试验）：拉一下窗口，松手后那台的菜单、图标、文字都重新排好，没有黑边，字不缩放。换一次要一两秒，断开一分钟后撤掉。
- **放大画面**（试验）：按住 `⌃⌥⌘` 滚动就放大，看清小字；鼠标往边上靠，画面跟着挪；`⌃⌥⌘0` 回到原来大小。小窗里双指捏合也行。
- **鼠标**停在画面上就能滚，不用先点；同一台 Mac 的几个窗口之间，第一下点击就算数。
- **触控板**：双指滚动、捏合、旋转、双指轻点两下送给那台 Mac，后三样是试验。三指、四指划动归你这台：换那台的桌面按 `⌃←` `⌃→`，看它的所有窗口按 `⌃↑`，要先给系统快捷键那项授权。
- **遮黑**：光标还会动，系统的密码弹窗会露在上面，刚插上的显示器可能露出来约半秒。坐在那台前面的人连按 3 次 `Esc`，或者快速点 3 下鼠标，就能收回。收回以后会锁屏，10 分钟内不能再遮。
- **按指纹解锁**：默认不存密码。存了的话，用安全芯片里的密钥加密，放在你这台上，取出来要按指纹，或者输你这台的登录密码。不想存了，点「更多 → 不常改的 → 忘掉那台 Mac 的密码…」。
- **会不会睡着**：只要 PeaceDeskHost 在接受连接，那台 Mac 就不会自己睡着，没人连的时候屏幕照常会关。没接显示器时合上盖子、没电、有人手动睡眠，它拦不住。

</details>

## 和别的比

先说它没有的：下面前四行，还有录像、批注、手柄、麦克风、真彩 4:4:4。

| | PeaceDesk<br /><sub>来自源码，还没有在两台真机之间验过</sub> | UU 远程<br /><sub>来自 2026-12-27 的[公开文档](https://uuyc.163.com/docs/llms-full.txt)，没有实测</sub> |
|---|---|---|
| 不在同一个网络里也能连 | 不能，要自己装私有网络 | 能，两台登录同一个账号就行 |
| 手机和 Windows 客户端、远程协助别人 | 没有 | 有 |
| 重启以后在登录窗口登录 | 不能，用系统的「屏幕共享」 | 能 |
| 合上盖子也能连 | 要接着显示器和电源 | 能，要先打开「保持唤醒」 |
| 只打开一个应用 | 有，试验中 | 文档没有写到 |
| 终端里的活停下来就通知 | 有 | 文档没有写到 |
| 把画面里的文件拖出来 | 直接拖到你这台上 | 先拖到悬浮球，再点发送 |
| 帧率 | 最高 120 | 最高 144，Mac 的虚拟屏 60 |
| HDR | 两边屏幕都支持时能打开 | 只有 Windows 之间有 |
| 记住密码来解锁 | 有 | 有，文档没写 Mac 上行不行 |
| 每块屏一个窗口、小窗、终端、端口映射、遮屏 | 有 | 有 |

系统自带的「屏幕共享」不用装，偶尔看一眼，用它就够了。PeaceDesk 多了小窗、终端、端口映射和按指纹解锁，苹果的使用手册里没找到这几样。要用手机控制，或者不想装私有网络，选登录账号就能连的软件。

## 安装

| 哪台 Mac | 装什么 |
|---|---|
| 要被控制的，例如书房的 Mac mini | [PeaceDeskHost.dmg](https://github.com/ai-tricky-monkey/PeaceDesk/releases/latest/download/PeaceDeskHost.dmg) |
| 你拿来控制的，例如随身的 MacBook Pro | [PeaceDesk.dmg](https://github.com/ai-tricky-monkey/PeaceDesk/releases/latest/download/PeaceDesk.dmg) |

打开 dmg，把图标拖进「应用程序」，就装好了。先把两台都装好、都放行，再配对。两台的登录密码都会用到。

<details>
<summary><strong>用一行命令装</strong></summary>

在要装的那台 Mac 上打开「终端」，粘贴运行。要被控制的那台：

```bash
curl -fsSL https://raw.githubusercontent.com/ai-tricky-monkey/PeaceDesk/main/install.sh | bash -s -- host
```

你拿来控制的那台：

```bash
curl -fsSL https://raw.githubusercontent.com/ai-tricky-monkey/PeaceDesk/main/install.sh | bash
```

只有一台 Mac，先看演示：

```bash
curl -fsSL https://raw.githubusercontent.com/ai-tricky-monkey/PeaceDesk/main/install.sh | bash -s -- demo
```

它做这几件事：下载，核对校验值和签名，放进「应用程序」，再打开。不要管理员密码，不改系统设置，不留后台程序。不放心就先[打开脚本看一眼](https://github.com/ai-tricky-monkey/PeaceDesk/blob/main/install.sh)。

平时不怎么用「终端」的，粘贴从网页拷来的命令，系统会说[「可能是恶意软件，已阻止粘贴」](https://support.apple.com/zh-cn/127377)。先对一遍，是上面这一行，再点「仍然粘贴」。

用 `curl` 下载的文件，系统不加隔离标记，所以第一次打开不会被拦，下面「第一次打开」那三步可以跳过。

</details>

<details>
<summary><strong>只有一台 Mac，先看看演示</strong></summary>

下载 [PeaceDeskDemo.dmg](https://github.com/ai-tricky-monkey/PeaceDesk/releases/latest/download/PeaceDeskDemo.dmg)，打开它，双击里面的图标，不用安装。看到的是真的 PeaceDesk 窗口，连着一台假的 Mac，画面是合成的。那台锁屏时，密码是 1234。菜单栏的「演示」里能断网、锁屏、接第二块屏，看看窗口里怎么说。

它只在本机里跑，不连别的电脑。第一次打开也会被系统拦下，照下面三步放行。

</details>

### 第一次打开

没有苹果公证，第一次打开会被系统拦下。两台各放行一次，以后装新版可能还要再做：

1. 双击应用。系统说「未打开」，点「完成」，不要点「移到废纸篓」。没有公证的应用都会这样，不是查出了病毒。
2. 到「系统设置 → 隐私与安全性」，往下拉到「安全性」，点「仍要打开」。这个按钮只在双击后约一小时内有，没看到就再双击一次。
3. 系统再问一次，还是点「仍要打开」，再按指纹或输登录密码。以后双击就能开。

装好就可以推出磁盘，删掉 dmg。没拖，直接双击了 dmg 里的图标也行：点「移到「应用程序」并重新打开」，它自己搬过去。

<details>
<summary><strong>放行不了，或者提示「已损坏」</strong></summary>

- 公司管理的 Mac 可能不允许这样打开。
- 按住 Control 点「打开」已经不管用了，只能到系统设置里点「仍要打开」。
- 提示「已损坏」就重新下载，不要硬开。[怎么核对下载的文件 →](https://github.com/ai-tricky-monkey/PeaceDesk/releases/latest)

</details>

### 要被控制的那台：PeaceDeskHost

1. 打开它，照着窗口一项一项做。系统和防火墙弹窗来问，都点「允许」。
2. 键盘和鼠标那项，macOS 27.3 起要多点几步，下面有说明。也可以「先不开，只看画面」。
3. 最后一步是配对：先到另一台上做下面的第 1、2 步，再回来点「那边打开了，开始配对」。两边出现同一个 6 位数字，都点「一致」。
4. 窗口写着「可以连接」就好了，笔记本可能写「现在能连，但合上盖子就断」。窗口可以关，它在菜单栏里接着运行。

### 你拿来控制的那台：PeaceDesk

1. 打开它，系统问「本地网络」时点「允许」，不给就找不到那台 Mac。
2. 那台 Mac 会自己出现，点它的「配对」，按指纹或输密码。它会等着那边，最多 10 分钟；先点哪边都行。
3. 两边都点了「一致」，就直接连过去。第一次会问要不要共用剪贴板。
4. 想把 `⌘Tab` 这类快捷键也发过去，到「设置…」里点「去打开」，给它键盘和鼠标那项授权。不给也能用，第一次没发过去时 PeaceDesk 会提醒你。

<p align="center">
  <img src="docs/assets/host.webp" alt="PeaceDeskHost 的窗口，写着「可以连接」，下面列着能连它的 Mac" width="40%" />
  &nbsp;
  <img src="docs/assets/pairing.webp" alt="配对时的窗口：一个 6 位数字，下面问「两台上的数字一样吗？」" width="40%" />
</p>

那台 Mac 没有出现，就在它开始配对以后点「列表里没有？」看地址，到这边点「用地址配对…」填进去。

连通了先断开，再到那台跟前，试试锁屏以后还能不能控制：存好手头的东西，点 PeaceDeskHost 窗口左下角的「出门前看一眼…」，做一遍「出门前实测」。约两分钟，别碰键盘鼠标，做完自己输密码解锁。

<details>
<summary><strong>各项授权叫什么、怎么给</strong></summary>

键盘和鼠标那一项，每个版本的系统叫法不一样：

| 系统 | 这一项叫什么 | 怎么给 |
|---|---|---|
| macOS 26 | 辅助功能 | 打开应用旁边的开关 |
| 27.0 到 27.2 | 设备控制和数据访问 | 打开应用旁边的开关 |
| 27.3 起 | 系统与 App 保护覆盖 | 照下面三步 |

1. 点列表下面的「＋」，从「最近请求」里选这个应用。没有就点「选取 App…」，到「应用程序」里找。
2. 问「可控制的 App」时，点左下角的「覆盖系统保护」。别点右边的「选取 App」，那样只能控制选中的几个。
3. 系统列出五项，逐项点「好」，再点「允许系统与 App 保护覆盖」，输管理员密码，点「修改设置」。

左下角那个按钮，苹果的说明里写「绕过系统保护」，别的开发者看到的是「覆盖系统保护」。我们没有在 27.3 上亲自对过，名字可能是这两个里的一个，认位置就行：左下角。

点错了，窗口会说「现在只能控制你选的那几个 App」。在列表里选中它，点「−」移除，再加一次。

PeaceDeskHost 靠这一项动那台 Mac 的键盘和鼠标。先不开也能看画面，只是断开后会锁屏，锁了从外面解不开。以后想开，在 PeaceDeskHost 的窗口里点「去打开」。PeaceDesk 只用这一项发 `⌘Tab` 这类系统快捷键。

其余几项简单些：

- **录屏**：打开开关。系统说要退出才能生效，就点「退出并重新打开」。再问一次时，点「允许」。
- **本地网络**：点「现在就试」。**文件夹**：点「一次问完」，用不着就跳过。弹窗来问都点「允许」。
- **登录时自动打开**：点「打开」。不开的话，那台重启以后就连不上了。

</details>

<details>
<summary><strong>人不在一起怎么配</strong></summary>

请那边的人帮忙就行。两台先连上同一个私有网络，那边的人把地址念给你，你在这边点「用地址配对…」填进去。列表里已经有别的 Mac 时，点右上角的「+」。出现数字以后打电话核对，一样再点「一致」。

把这几步发给那边的人：

1. 在要让我控制的那台 Mac 上打开这个链接，会开始下载：https://github.com/ai-tricky-monkey/PeaceDesk/releases/latest/download/PeaceDeskHost.dmg
2. 打开「下载」文件夹里的 PeaceDeskHost.dmg，把左边的图标拖到右边写着 Applications 的文件夹上，它就是「应用程序」。再打开「应用程序」文件夹，双击 PeaceDeskHost。
3. 弹出「未打开」是正常的，点「完成」。打开「系统设置 → 隐私与安全性」，往下拉到「安全性」，点「仍要打开」。系统再问一次，还是点「仍要打开」，再输这台 Mac 的登录密码。
4. 窗口会一项一项问你。让你去系统设置的，就把 PeaceDeskHost 的开关打开。弹窗问允不允许的，点「允许」。
5. 窗口里写着「系统与 App 保护覆盖」的话，照着它列的三步做：点「＋」选 PeaceDeskHost；点左下角的「覆盖系统保护」（也可能写作「绕过系统保护」），别点「选取 App」；逐项点「好」，再点「允许系统与 App 保护覆盖」，输密码，点「修改设置」。
6. 到了「到另一台 Mac 上打开 PeaceDesk」，点「那边打开了，开始配对」，再点「列表里没有？」，把「私有网络」那行地址念给我。两边的数字一样，再点「一致」。过了两分钟，就点「再等两分钟」。

</details>

## 怎么用

打开就连，关掉窗口就断开；想先看列表，按住 `⌥` 再打开。打开应用后第一次连接要按指纹或输密码，过了 12 小时再连又要一次。

### 快捷键

下面这几个归 PeaceDesk，其余的发给那台 Mac。多按了 `⇧` 就不算。

| 按键 | 做什么 |
|---|---|
| `⌃⌥⌘ Esc` | 把键盘收回来。要接着控制，点一下画面 |
| `⌃⌥⌘ 1` 到 `9` | 换到第几块屏 |
| `⌃⌥⌘ 回车` | 进出全屏。全屏时鼠标推到顶边正中，会出来工具条 |
| `⌃⌥⌘ M` | 进出小窗 |
| `⌃⌥⌘ F`、`⌃⌥⌘ T` | 文件、终端 |
| `⌃⌥⌘ C` | 拷下那台此刻的画面 |
| `⌃⌥⌘ S` | 开关那台的声音 |
| `` ⌃⌥⌘ ` `` | 换到下一台 Mac 的窗口，按 `Tab` 上面那个键 |
| `⌃⌥⌘` 加滚动、`⌃⌥⌘ 0` | 放大画面、回到原来大小（试验） |
| `⌃⌥⌘ H` | 藏起所有窗口 |

### 想做的事

工具栏只有图标，鼠标停上去有说明：显示（滑杆）、文件（文件夹）、终端、更多（⋯）。

| 想做的事 | 怎么做 |
|---|---|
| 发文件、取文件 | 拖过去，拖出来。认不出拖到哪个文件夹的，放进那台的「下载 → PeaceDesk」 |
| 开终端 | 点「终端」，或者列表里的「⋯ → 打开终端」。那台要先开系统的「远程登录」 |
| 活停下来时叫我 | 终端窗口开着就行，在「设置…」里能关 |
| 看那台上跑的网页 | 「更多 → 端口映射…」，也要「远程登录」 |
| 多开窗口，或者只打开一个应用 | 「显示 → 在新窗口打开」 |
| 桌面大小跟着窗口变（试验） | 「显示」里选「另建一块，大小跟着窗口变」 |
| 按指纹解锁 | 那台锁着屏时，点画面顶上的「记住密码…」 |
| 遮住那台的屏幕 | 「更多 → 遮住那台 Mac 的屏幕」，以后连上自动遮 |
| 画面不对劲 | 「更多 → 不常改的 → 刷新画面」 |

<details>
<summary><strong>从程序坞、快捷网址、快捷指令一下连上</strong></summary>

- **程序坞**：按住 PeaceDesk 的图标，选连哪台。窗口都关了、应用还开着时，点一下图标就出来列表。
- **快捷网址**：在列表里点那台 Mac 的「⋯ → 拷贝快捷网址」，得到 `peacedesk://connect/3fa9c1d2` 这样一行。放进书签、Raycast，一点就连。
- **快捷指令**：新建一个，加一步「打开URL」，把它粘进去。
- **终端**：`open peacedesk://connect/3fa9c1d2`。把 `connect` 换成 `terminal`，打开的就是那台的终端。

连之前会先问一句，因为网页也能打开这种网址。想以后不再问，要用从「⋯」里拷出来的那种带编号的，问的时候勾上「以后打开这个快捷网址时不再问」；用 Mac 的名字写的，每次都会问。换上新版后先打开一次应用，系统才认得这种网址。

</details>

<details>
<summary><strong>工具栏、终端、端口映射、传文件、遮屏的细节</strong></summary>

**工具栏**

- 那台有两块以上的屏时，最左边多一个「屏幕」，看哪块、另建一块都在那里选。只有一块时，都在「显示」里。
- 「显示」里还有全屏、小窗、放大画面、省流量、HDR 和帧率。「更多」里还有锁屏、切换输入法和电源。
- 断开后多久锁屏，在「更多 → 不常改的 → 断开后」里选：马上、1 分钟、5 分钟。
- 想让那台也出声，在「更多 → 不常改的」里打开「那台 Mac 也出声」。

**终端**

- 在那台的「系统设置 → 通用 → 共享」里打开「远程登录」，只允许你自己的账号。终端走系统自带的 ssh。
- 第一次会问以后要不要免输密码。钥匙在你这台的安全芯片里，随时能收回：「更多 → 不常改的 → 收回终端授权…」。
- 那台装了 `tmux` 就用它，没装就用系统自带的 `screen`，所以关掉窗口、断了网，程序都接着跑，下次打开还接得上。要结束就输入 `exit`。
- 往上滑，看到的是前面的输出。用 `screen` 的，断开期间的输出要按终端里写的那几个键去翻。
- 字体在菜单栏「显示 → 终端字体…」里选，`⌘+` `⌘−` 改大小。
- 回到那台 Mac 前面，点菜单栏图标里的「在这里接着用远程终端」。

**停下来就叫你**

- 它分不出是做完了，还是在等你回话，两种都会叫你。它只看还有没有新的输出，所以一声不吭干活的，也会被当成停了；太短的活不叫。
- 同一个终端 10 秒最多叫一次，你看过它就收走通知。
- 程序响铃、自己发来一句话（OSC 9、777）、传了 10 秒以上的文件传完，也会叫。在「设置…」（`⌘,`）里能分别关。

**端口映射**

- 填上那台的端口就行，它那个局域网里别的设备也能填。第一次要点一下「授权」。
- 也走系统自带的 ssh，只在你这台的 `127.0.0.1` 上监听。

**传文件、复制粘贴**

- 在那台上复制的文件，切回你这台就自动取过来。超过 1 GB，或者要半分钟以上的不自动取，点画面顶上的「取到这台 Mac」，取好了在「下载」里。传到一半断了，接着传。
- `⌃⌥⌘F` 打开文件面板，能看那台的主目录和外接盘，选中了点「取回」。`.app` 要先压缩。
- 正看着画面时，文件会让着它，传得慢一些。急着要，在文件面板里点「优先传文件」，画面可能会卡。
- 共用剪贴板在「更多」里随时能开关。只想共用一个方向，到「更多 → 不常改的」里关掉另一个。

**遮屏**

- 那台的「系统设置 → 锁定屏幕」里，「需要密码」要选「立即」，不然遮不了。没遮住时，画面顶上会一直写着，查得出原因的也写在那里。

</details>

## 出门在外

两台都要连着同一个私有网络，例如 Tailscale。都连着它的时候，先在家连一次，那台 Mac 的地址就记下了，到了外面打开就能连。出门前，在 PeaceDeskHost 里点「出门前看一眼…」，把列出来的事做完。

<details>
<summary><strong>用 Tailscale 的话，在家做一次就行</strong></summary>

1. 两台 Mac 都装上 Tailscale，登录同一个账号。系统问要不要添加 VPN 配置，点「允许」。
2. 两台都显示已连接以后，用 PeaceDesk 连一次，那台 Mac 的地址就记下了。
3. 在 Tailscale 的管理页面里，给那台 Mac 关掉密钥过期。不关的话，默认 180 天后要有人到它前面重新登录。
4. 出门前试一次：关掉手边这台的 Wi-Fi，换成手机热点，再连。

Tailscale 是别人家的产品，要注册它的账号。两台直连不上时，它会经中转，慢一些；PeaceDesk 在那之前已经加密过，中转看不到内容。

</details>

<details>
<summary><strong>出门前确认这几样</strong></summary>

<table>
<tr>
<td width="66%" valign="middle">

1. PeaceDeskHost 的窗口里要是列着「要处理的问题」，先处理掉。再点「出门前看一眼…」，做一遍「出门前实测」。做完要自己输密码解锁，所以要有人在旁边。
2. 接着电源，盖子开着。没接显示器时，合上盖子它就睡了。
3. 「值得先做的」里有「出门前打开一次，把录屏授权续上」，就点「现在就试」，再点「允许」。系统隔一阵会再问一次录屏授权。
4. 打开系统的「屏幕共享」和「远程登录」，只允许你自己的账号。PeaceDeskHost 出问题时，要靠它们进去。
5. 出门期间不升级那台的系统。升级可能让授权失效。
6. 想好它自己重启了怎么办。没登录之前，私有网络的应用可能还没运行，从外面找不到它。最好在同一个局域网里留一台常开的设备，从那里用「屏幕共享」登录。
7. 靠它出远门之前，先在家连着用几天。

</td>
<td width="34%">
  <img src="docs/assets/check.webp" alt="PeaceDeskHost 的「出门前看一眼」，从上到下是值得先做的、「出门前实测」，和它自己查不出来的" width="100%" />
</td>
</tr>
</table>

</details>

## 连不上时

窗口里会说出查到的原因，卡片上的按钮就是下一步。PeaceDeskHost 出了问题，还能用系统自带的「屏幕共享」进去，所以出门前先把它打开。

<p align="center">
  <img src="docs/assets/reach.webp" alt="连不上那台 Mac 时，窗口中间的卡片说出原因，下面是能做的事" width="480" />
</p>

<details>
<summary><strong>各种情况怎么办</strong></summary>

| 情况 | 怎么办 |
|---|---|
| 刚重启过，磁盘还锁着 | 在同一个局域网里用 ssh 登录那台 Mac，输登录密码解锁磁盘 |
| 停在登录窗口 | 用系统的「屏幕共享」登录。它要开着，两台在同一个局域网，或者私有网络已经自己连上；Tailscale 的商店版要登录后才运行 |
| 那台锁着屏，看不到画面 | 存过它的密码，就在卡片上点「按指纹解锁」；没存过，用「屏幕共享」解锁。解开以后会自己接上 |
| 录屏授权过期了 | 用「屏幕共享」进去，点「允许」 |
| PeaceDeskHost 没接受连接 | 在卡片上点「把它叫起来」，那台开着「远程登录」才有这个按钮。开终端还要输密码的话，点了以后它会拷好一条命令，再打开终端：登录，粘贴，按回车。还是不行，就用「屏幕共享」进去打开它，看看是不是点过「停止接受连接」 |
| 提示要重新配对 | 那台 Mac 上取消过配对，或者删过它的数据。两台前面都要有人，重新配一次 |

前两种情况的步骤，还有启动 PeaceDeskHost 的命令，都在列表里那台 Mac 的「⋯ → 连不上时的办法…」里。

</details>

## 安全边界

- 没有账号，没有我们的服务器，不收集任何数据。只有检查更新会问 GitHub，默认不问。
- 只有配对过的 Mac 能连，别的在 TLS 1.3 握手时就被拒绝。身份密钥在各自的安全芯片里，导不出来。
- 配对过的 Mac 随时能连进来，看屏幕、用键盘鼠标、读写主目录和外接盘里的文件，不会先问坐在那台前面的人。不想要了，在 PeaceDeskHost 里点它的「⋯ → 取消配对…」。
- 你点断开，那台马上锁屏；网断了，等 30 秒再锁，这之前桌面是敞着的。
- `PeaceDesk.app` 里没有录屏、监听端口、模拟键鼠的代码，别人不能靠它控制你这台。
- 那台只处理来自局域网和私有网络地址的连接，端口 7790，配对时另开 7791。**不要在路由器上把它们开放到外网。**
- 你这台要是归别人管理，画面、按键和取回的文件，都当对方看得到。

防不住什么、怎么报告漏洞，写在 [SECURITY.md](SECURITY.md#中文) 里。

<details>
<summary><strong>检查更新、反馈问题、日志：各有什么会出去</strong></summary>

**检查更新。** PeaceDesk 只在你自己的两台 Mac 之间通信，只有一个例外：问 GitHub 最新的是哪一版。默认不问。你点「检查更新…」时问一次；你打开了「每天自动检查更新」，才会每天问一次，没问到就过一小时再试。只问 api.github.com，发出去的只有这个请求本身和应用的名字，没有版本号、系统、语言、编号，也没有 Cookie。和打开任何网站一样，GitHub 会看到你的网络地址。两台各查各的，要分别关。应用不会自己下载或替换，「去下载」只是用浏览器打开 GitHub 上的发布页。

**反馈问题。** 菜单栏里点「帮助 → 反馈问题…」，PeaceDeskHost 里是窗口最下面的「帮助」。它先把要拷的内容原样给你看：应用和系统的版本、机型，PeaceDesk 里还有最近几次连接有多快、怎么断的，PeaceDeskHost 里还有三项授权给没给。点「拷贝并打开」才拷到剪贴板，再打开 GitHub 的提问页，由你自己粘贴、自己发出。里面没有名字、地址和账号，这个功能自己不往外发任何东西。

**日志**只留在各自的 Mac 上。

- 你这台的 `~/Library/Logs/PeaceDesk/link.log`：每次连接多快、断了几次、怎么结束的，没有名字和地址。
- 那台的 `~/Library/Logs/PeaceDeskHost/host.log`：时间、动作、设备名和来源地址。「连接记录…」就是从它读的，点「清空记录…」会把它一起删掉。
- 两份都不记按键、剪贴板和文件内容。

</details>

<details>
<summary><strong>你这台丢了怎么办</strong></summary>

从别的设备用 ssh 登录那台 Mac，运行：

```bash
/Applications/PeaceDeskHost.app/Contents/MacOS/PeaceDeskHost --remove-device
```

它会列出配对过的 Mac。后面加上名字或编号，就取消那一台：连接马上断开，那台锁屏，终端登录也一起收回。

</details>

## 更新和卸载

两台都要换，先换那台的 PeaceDeskHost，换的时候要有人在它前面。PeaceDeskHost 拖进废纸篓不算卸载，要点它菜单栏图标里的「卸载 PeaceDeskHost…」。

<details>
<summary><strong>更新</strong></summary>

想看有没有新版，在菜单栏的「PeaceDesk」里点「检查更新…」；PeaceDeskHost 的在它的菜单栏图标里。

两个应用做法一样：打开新的 dmg，不用拖，双击里面的图标。系统多半还会拦一次，照[第一次打开](#第一次打开)放行。然后点「移到「应用程序」并重新打开」。它自己退出旧的，放进废纸篓，再打开新的。不用重新配对。

PeaceDeskHost 要在它前面更新，会断开十几秒，再自己连回来。人在外面先别换：授权万一没保住，就看不到、也动不了。非换不可的话，先确认系统的「屏幕共享」从外面连得进去。

两边版本不一样也能连，只是新功能用不上。

配对和授权应该都还在：PeaceDeskHost 的窗口里没有「要处理的问题」，「能连它的 Mac」里还有你这台，就没问题。

</details>

<details>
<summary><strong>卸载</strong></summary>

只把应用拖进废纸篓，自动运行和登录终端的钥匙还在。

**PeaceDeskHost（那台 Mac）**：在那台前面，点菜单栏图标里的「卸载 PeaceDeskHost…」。有人正控制着那台的话，先断开。卸载会取消所有配对，收回终端钥匙，删掉设置和记录，把应用放进废纸篓，最后关掉「登录时自动打开」。系统设置里的授权还留着，要自己到「隐私与安全性」里去掉。

**PeaceDesk（你这台）**

1. 先在那台 Mac 的 PeaceDeskHost 窗口里，点你这台的「⋯ → 取消配对…」。
2. 退出 PeaceDesk，删掉「应用程序」里的 `PeaceDesk.app`，和「资源库」里这几样。连接用的密钥也在里面，删了就恢复不了：

   ```text
   ~/Library/Application Support/io.peacedesk.controller
   ~/Library/Caches/io.peacedesk.controller
   ~/Library/Logs/PeaceDesk
   ~/Library/Preferences/io.peacedesk.controller.plist
   ```

3. 在「系统设置 → 隐私与安全性」里去掉它的授权：「本地网络」，还有发快捷键用的那一项。

**PeaceDeskHost 打不开了，就自己动手**

1. 停掉它和自动运行：

   ```bash
   launchctl bootout gui/$(id -u)/io.peacedesk.host
   ```

2. 删掉「应用程序」里的 `PeaceDeskHost.app` 和这几样：

   ```text
   ~/Library/LaunchAgents/io.peacedesk.host.plist
   ~/Library/Application Support/io.peacedesk.host
   ~/Library/Caches/io.peacedesk.host
   ~/Library/Logs/PeaceDeskHost
   ~/Library/Preferences/io.peacedesk.host.plist
   ```

3. 开过不用输密码的终端，或者给端口映射授过权的话，删掉 `~/.ssh/authorized_keys` 里带 `peacedesk:` 的行。
4. 建过 `/etc/ssh/sshd_config.d/050-peacedesk.conf` 的话，用 `sudo` 删掉它，不然「远程登录」一直只收公钥。
5. 用不着了的话，关掉系统的「屏幕共享」和「远程登录」。

</details>

## 从源码构建

要 Xcode 27.3 以上。先跑演示，一台 Mac 就够：

```bash
git clone https://github.com/ai-tricky-monkey/PeaceDesk.git
cd PeaceDesk
swift run peacedesk-demo
```

<details>
<summary><strong>建一张证书，构建两个应用</strong></summary>

先自己建一张代码签名证书：

1. 打开「钥匙串访问」，在菜单里选「证书助理 → 创建证书…」。
2. 名字自己起，身份类型选「自签名根证书」，证书类型选「代码签名」。
3. 以后一直用这一张。系统按签名记住录屏、键盘鼠标这些授权，换了证书就要重新给一遍。

再写明证书的名字，没写就会停下：

```bash
export PEACEDESK_SIGN_IDENTITY="证书名"
scripts/build-app.sh controller
scripts/build-app.sh host
scripts/check.sh --skip-bench
scripts/package.sh
```

- `build-app.sh` 构建并签名 `PeaceDesk.app` 和 `PeaceDeskHost.app`，放在 `build/`。
- `check.sh` 跑全部测试、查翻译，再查构建好的两个应用：安全设置对不对，`PeaceDesk.app` 里有没有录屏、监听端口、模拟键鼠的代码。有一项不过就以 1 退出。
- `package.sh` 把两个应用和演示各做成一个 dmg，再写 `SHA256SUMS.txt`。

脚本找不到证书的话，先看名字写得是不是一模一样，`security find-identity -p codesigning` 能列出来。只想看看能不能编过，就把名字写成 `-`，用临时签名，每次重新构建后授权都要重给。

`--skip-bench` 跳过的只是约 7 分钟的画面实测，测试本身也会用到硬件视频编码器，所以怎么跑都要先存好手头的东西，一次只跑一份。原因在[现在做到哪一步](#现在做到哪一步)。

</details>

## 许可和致谢

- 许可是 [AGPL-3.0-only](LICENSE)，`Copyright (C) 2026 ai-tricky-monkey`。自己用，什么都不用做；发给别人，或者改过以后让别人通过网络用，要按同样的许可给出源码。
- 终端里的字由 [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)（MIT）显示，这是[唯一的第三方依赖](THIRD_PARTY_NOTICES.md)，谢谢它的作者。
- 现在最缺的是真机上的结果。连不上、卡住、画面不对，都欢迎[提 issue](https://github.com/ai-tricky-monkey/PeaceDesk/issues/new/choose)。
- 同一作者的另一个项目：[PeaceClaude](https://github.com/ai-tricky-monkey/PeaceClaude)。

<details>
<summary><strong>改代码、改名再发布、打包</strong></summary>

- 想改代码，先看 [CONTRIBUTING.md](CONTRIBUTING.md#中文)。你提交的代码，版权人以后也可能用别的许可发布。
- 改过的版本要发给别人，得换掉名字和图标，见 [NOTICE](NOTICE)。
- 公开的提交历史从 0.9.0 开始，之前的没有带过来。
- 没有公开的自动构建，下载的文件是作者在自己的 Mac 上打的包，测试要自己跑。

</details>
