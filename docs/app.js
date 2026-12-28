"use strict";

// 中文原文都在 index.html 里，这里只放英文。改一处中文，记得改这里同名的那一条。
const EN = {
  skip: "Skip to content",
  version: "0.9.2 preview",
  nav_label: "On this page",
  nav_try: "Try it",
  nav_features: "Features",
  nav_security: "Security",
  nav_compare: "Compare",
  nav_start: "Set up",
  nav_status: "Status",
  nav_faq: "FAQ",
  nav_menu: "Menu",
  nav_download: "Download",

  h1: "Control one Mac from another.<br>Connected directly.",
  hero_tag: "Not yet tested on two real Macs",
  hero_sub: "Open the app and you’re at the other Mac’s desktop. Type as soon as the picture appears. Shortcuts like ⌘Tab go there, too. Close the window to disconnect.",
  duo_h: "One app on each Mac",
  duo_here: "You sit at this one and use the other Mac in a window.<small>For example, a MacBook Pro you carry</small>",
  duo_there: "It sends you its screen and follows your keyboard and mouse.<small>For example, a Mac mini in the study</small>",
  duo_controls: "controls",
  get_here: "Download PeaceDesk <span class=\"kind\">dmg</span>",
  get_there: "Download PeaceDeskHost <span class=\"kind\">dmg</span>",
  hero_note: "Both Macs need Apple silicon, macOS 26 or later, and the same local or private network.<br> <b class=\"nb\">This is a preview</b>, and macOS blocks the first launch. <span class=\"go\"><a href=\"#status\">Where things stand</a> <a href=\"#start\">How to set it up</a></span>",
  hero_cap: "The pictures on this page use demo data. They aren’t screenshots or test results from real Macs.",
  fact1_t: "Locks when you leave",
  fact1_d: "If people are nearby, you can black out the other Mac’s screen, too.",
  fact2_t: "Tells you when work stops",
  fact2_d: "When the other Mac’s terminal has been busy and then goes quiet, your Mac shows a notification.",
  fact3_t: "Free and open source",
  fact3_d: "No paid tier, no account, and no server of ours.",

  try_h: "The window is the other Mac.",
  try_p: "Here are two Macs: the one you control from, and the one being controlled. Click the note and type something.",
  try_fine: "This is a drawing, not a connection to a real Mac. The messages are the app’s own.",
  here_name: "The Mac you control from",
  acts_label: "See what happens",
  act_cut: "Drop the network",
  act_lock: "Lock the screen",
  act_cover: "Black out its screen",
  act_mini: "Mini window",
  act_close: "Close the window",
  d_close: "Close window",
  d_mac: "Study Mac mini",
  d_app: "Notes",
  d_menu1: "File",
  d_menu2: "Edit",
  d_menu3: "Window",
  d_note_label: "A note on the other Mac",
  d_unlock: "Unlock with Touch ID",
  d_leave: "Disconnect",
  d_retry: "Retry Now",
  d_mini_tip: "Double-click to go back to full size",
  d_mini_label: "Mini window. Double-click to go back to full size",
  d_macs: "My Macs",
  d_ready: "Ready to connect",
  d_connect: "Connect",
  d_black: "This Mac is being used remotely.<br>To take it back, press Esc three times or click three times quickly. <span class=\"nb\">The screen then locks.</span>",

  type_h: "⌘Tab goes through, too.",
  type_p1: "If you’ve paired one Mac, opening the app connects straight to it. If you’ve paired several, you pick one first.",
  type_p2: "So do ⌘Space and ⌃ with the arrow keys, once you’ve granted one permission. PeaceDesk keeps only a few shortcuts for itself, all with ⌃⌥⌘. Every other combination goes through.",
  type_key: "Release the keyboard",
  screens_h: "A window for each display.",
  screens_p: "Every display on that Mac can have its own window, placed wherever you like. Need more room? Add a virtual display. It goes away when you close its window.",
  screens_key: "to 9: switch to that display",
  screens_fine: "Up to three windows besides the main one, no more than two of them virtual.<br> With several open, the one in front runs at up to 60&nbsp;fps and the others at 30.",
  app_h: "Open just one app <i class=\"trial\">Experimental</i>",
  app_p: "Pick an app that’s open on the other Mac and use it in a window of its own, next to the windows on your Mac. Close the window and the app goes back where it was.",
  app_fine: "It’s under <span class=\"nb\">View Options → Open in New Window</span> in the toolbar. Not yet tried on two real Macs.",
  files_h: "Copy it across, or drag it.",
  files_p1: "The two Macs share a clipboard, once you’ve said yes the first time you connect. ⌘C here, ⌘V there: text, pictures, files and folders.",
  files_p2: "Drop a file on the picture and it lands in the Finder folder under the pointer, or in <span class=\"nb\">Downloads → PeaceDesk</span> if it isn’t clear which folder that is. Files in the picture drag straight out to your Mac, too. Pictures dragged from a browser or Photos arrive as files.",
  files_p3: "When you copy from the other Mac, anything over 1&nbsp;GB, or that would take more than half a minute, waits until you click for it.",
  files_key: "Open the file panel",
  dev_h: "Two more things, if you write code.",
  dev_p: "Remote Login has to be on in the other Mac’s System Settings. The terminal works once you’ve connected at least once, and port forwarding asks you to click <span class=\"nb\">Authorize</span> the first time.",
  term_h: "Know when work in the terminal stops",
  term_p: "Leave the other Mac’s terminal open and do something else. When something in it has been busy for a while and then stops, your Mac shows a notification, and a click takes you back. Claude Code or Codex waiting for your reply counts, too. It can’t tell finished from waiting, so it notifies you for both.",
  term_p2: "You don’t have to open the picture first. Close the window and your programs keep running; open it again and you’re back in the same session.",
  ports_h: "Port forwarding",
  ports_p: "For a web page running on the other Mac, enter its port and open <code>http://localhost:port</code> here. The system’s own ssh does the listening, on 127.0.0.1 only.",

  away_h: "When nobody’s sitting at it.",
  away_p: "You can’t see who’s near that Mac, so it locks when you disconnect, and you can black out its screen.",
  away1_h: "It locks when you leave",
  away1_p: "Close the window and that Mac locks at once, or after one or five minutes if you prefer. While it’s locked, click <span class=\"nb\">Remember Password…</span> at the top of the picture to save its password once. From then on, your fingerprint unlocks it. The password is encrypted with a key in the Secure Enclave and kept on your own Mac. It isn’t saved unless you ask.",
  away2_h: "Black out its screen",
  away2_p: "You keep working, and people next to that Mac see a black screen. Someone sitting at it can take the screen back by pressing Esc three times or clicking three times quickly. It locks when they do, and you can’t cover it again for 10 minutes. Three things still show: the pointer moves as you work, the system’s password prompts appear on top, and a display that was just plugged in may show for about half a second. If the cover fails, a notice stays at the top of the picture.",
  away3_h: "Before you leave",
  away3_p: "Anything that would keep you from connecting is listed right in the PeaceDeskHost window, with what to do about it. Most come with a button. Click <span class=\"nb\">Before You Leave…</span> there for the rest: what’s worth doing first, and what PeaceDeskHost can’t check by itself, such as whether the lid stays open or a private network login expires. Then click <span class=\"nb\">Start…</span> under Pre-Trip Test. It really records the screen, moves the mouse and locks the screen once, to see that each works.",
  away4_h: "If it can’t connect, it says why",
  away4_p: "Your Mac may not be on the private network, a firewall may be in the way, or PeaceDeskHost may not be accepting connections. Each has its own message. If the other Mac is locked and you can’t see its picture, Touch ID unlocks it if you’ve saved its password. If you haven’t, the window sends you to macOS Screen Sharing. When PeaceDesk can’t tell what’s wrong, it says so: the other Mac is probably off, asleep or offline.",

  sec_h: "No account. <span class=\"nb\">No server of ours.</span>",
  sec_p: "The two Macs recognize each other and encrypt what passes between them. None of it goes through us.",
  sec1_h: "Pairing takes someone at each Mac",
  sec1_p: "The same six digits appear on both, and it only counts once someone clicks They Match on each. After that you can connect at any time, without asking whoever is at the other Mac.",
  sec2_h: "The keys can’t be exported",
  sec2_p: "Each Mac’s identity key stays in its own Secure Enclave.",
  sec3_h: "Strangers are refused at the handshake",
  sec3_p: "Connections use TLS 1.3. Picture, sound and input go over UDP encrypted with AES-GCM, with a new key each time you connect.",
  sec4_h: "Nobody can use it to control your own Mac",
  sec4_p: "PeaceDesk.app has no code for recording the screen, listening on a port or simulating input. <code>scripts/check.sh</code> in the repository looks for it in the built app and fails if it finds any.",
  sec5_h: "It checks it’s you first",
  sec5_p: "The first connection after you open the app needs your fingerprint or password. Leave the app open and it asks again once 12 hours have passed.",
  sec6_h: "What you type isn’t in the log",
  sec6_p: "After each connection, your Mac logs one line: the time, how fast it was, how often it dropped and how it ended. The other Mac’s log also has device names and addresses. Neither has keystrokes, clipboard or file contents.",
  sec_fine: "The Mac you control only answers local and private-network addresses, on port 7790, plus 7791 while pairing. Don’t open either one to the internet on your router.",

  more_h: "And the rest.",
  more_p: "Open any of them for details.",
  close: "Close",
  c1_t: "Mini window",
  c1_s: "Always in front, view only.",
  c1_b: "<p>Shrink the window while you keep an eye on a build or a download. It stays in front, and clicking it does nothing to the other Mac. Double-click to return to full size.</p><p class=\"keys\"><span class=\"combo\"><kbd>⌃</kbd><kbd>⌥</kbd><kbd>⌘</kbd><kbd>M</kbd></span></p><img src=\"assets/en/mini.webp\" width=\"2200\" height=\"1236\" loading=\"lazy\" decoding=\"async\" alt=\"The mini window floating over another app\">",
  c2_t: "Full screen",
  c2_s: "Just the picture.",
  c2_b: "<p>In full screen there’s no title bar and no border. Push the pointer to the middle of the top edge, and the toolbar slides in.</p><p class=\"keys\"><span class=\"combo\"><kbd>⌃</kbd><kbd>⌥</kbd><kbd>⌘</kbd><kbd>Return</kbd></span></p>",
  c3_t: "Shortcuts",
  c3_s: "The few that PeaceDesk keeps for itself.",
  c3_b: "<p>Every key goes to the other Mac, except ⌃⌥⌘ (Control, Option and Command together) with one of the keys below. Those are PeaceDesk’s. Hold ⇧ as well, or press a key that isn’t listed, and it goes to the other Mac as usual.</p><table class=\"keytable\"><tbody><tr><th scope=\"row\"><kbd>Esc</kbd></th><td>Release the keyboard</td></tr><tr><th scope=\"row\"><kbd>1</kbd> to <kbd>9</kbd></th><td>Switch to that display</td></tr><tr><th scope=\"row\"><kbd>Return</kbd></th><td>Enter or leave full screen</td></tr><tr><th scope=\"row\"><kbd>M</kbd></th><td>Enter or leave the mini window</td></tr><tr><th scope=\"row\"><kbd>F</kbd></th><td>Files</td></tr><tr><th scope=\"row\"><kbd>T</kbd></th><td>Terminal</td></tr><tr><th scope=\"row\"><kbd>C</kbd></th><td>Copy what the other Mac shows right now</td></tr><tr><th scope=\"row\"><kbd>S</kbd></th><td>Turn its sound on or off</td></tr><tr><th scope=\"row\"><kbd>`</kbd></th><td>Go to the next Mac’s window (the key above Tab)</td></tr><tr><th scope=\"row\"><kbd>0</kbd></th><td>Stop magnifying (experimental)</td></tr><tr><th scope=\"row\"><kbd>H</kbd></th><td>Hide all windows</td></tr></tbody></table><p>System shortcuts such as ⌘Tab need one permission. <a href=\"#override\">What it’s called and how to grant it</a></p>",
  c4_t: "Picture quality",
  c4_s: "Automatic, with extra care for small text.",
  c4_b: "<p>On a good network it uses the sharpest setting, and eases off when the network struggles. Big changes blur for a moment, then sharpen soon after they settle. The edges of small colored text get extra treatment, though full 4:4:4 color isn’t there yet.</p><p>It uses up to 80&nbsp;Mbps on a local network, up to 20&nbsp;Mbps when you’re away or saving data, and less when the network can’t keep up.</p>",
  c5_t: "Frame rate and HDR",
  c5_s: "Up to 120 fps, untested on real Macs.",
  c5_b: "<p>The frame rate follows whichever display refreshes more slowly, yours or the other Mac’s, up to 120. With several windows open, the one in front runs at up to 60 and the others at 30.</p><p>If both displays support it, you can turn on HDR under View Options in the toolbar.</p><p>None of this has been checked on real Macs yet.</p>",
  c6_t: "Sound",
  c6_s: "Plays on your side by default.",
  c6_b: "<p>It’s stereo, and it plays only on your own Mac. ⌃⌥⌘S turns it on or off. If you want the other Mac to play it as well, turn that on under <span class=\"nb\">More → Less Common</span>.</p>",
  c7_t: "Input methods",
  c7_s: "Uses the other Mac’s own.",
  c7_b: "<p>Languages such as Chinese and Japanese are typed with the other Mac’s own input methods. You can switch between them from your Mac, without going through the other one’s menu bar.</p>",
  c8_t: "No display attached",
  c8_s: "Works all the same.",
  c8_b: "<p>A Mac mini with nothing plugged in is fine. When you connect, it gets a virtual display the same size as your own Mac’s.</p>",
  c9_t: "Power",
  c9_s: "Lock, sleep, restart, shut down.",
  c9_b: "<p>You can lock that Mac, turn its display off, put it to sleep, restart it or shut it down.</p><p>While PeaceDeskHost is accepting connections, that Mac won’t go to sleep on its own, though its display still turns off when nobody is connected. Closing the lid without an external display, running out of battery or choosing Sleep still puts it to sleep.</p><p>After a restart, someone has to log in before you can reach it again. PeaceDesk can’t type at the login window. macOS Screen Sharing can, but you may not be able to reach it from outside, so don’t restart that Mac while you’re away.</p>",
  c10_t: "Trackpad and mouse",
  c10_s: "Scroll wherever the pointer rests.",
  c10_b: "<p>Rest the pointer on the picture and scroll. No click needed first. When you switch between windows of the same Mac, the first click goes through.</p><p>Three- and four-finger swipes stay with your own Mac. To switch the other Mac’s desktops, press <span class=\"nb\">⌃←</span> or <span class=\"nb\">⌃→</span>. To see all its windows, press ⌃↑. These keys need the permission for system shortcuts.</p><p>Pinching, rotating and double-tapping with two fingers go to the other Mac. That part is experimental and hasn’t been tried on two real Macs.</p>",
  c11_t: "Magnify the picture <i class=\"trial\">Experimental</i>",
  c11_s: "Hold ⌃⌥⌘ and scroll to read small text.",
  c11_b: "<p>Hold ⌃⌥⌘ and scroll to magnify the picture, up to 8×. Move the pointer near an edge and the view drifts that way. ⌃⌥⌘0 brings back the whole picture. In the mini window you can also pinch.</p><p>Only your view gets bigger. Nothing changes on the other Mac. Not yet tried on two real Macs.</p>",
  c12_t: "Window-sized desktop <i class=\"trial\">Experimental</i>",
  c12_s: "No black bars, and text isn’t scaled.",
  c12_b: "<p>Under View Options in the toolbar, choose “Add a Display, Sized to the Window”. If the other Mac has two or more displays, it’s under Displays instead. From then on, resize the window and let go, and the other Mac’s menus, icons and text rearrange to fit. No black bars, and text isn’t scaled.</p><p>Each change takes a second or two. It uses a virtual display, which goes away a minute after you disconnect. Not yet tried on two real Macs.</p>",
  c13_t: "Quick ways to connect",
  c13_s: "From the Dock, a bookmark or Shortcuts.",
  c13_b: "<p>Press and hold the PeaceDesk icon in the Dock, and choose a Mac.</p><p>In My Macs, choose ⋯ → Copy Quick Link for a Mac. You get a line like <code>peacedesk://connect/3fa9c1d2</code>, which works in bookmarks, Shortcuts and Raycast. Change <code>connect</code> to <code>terminal</code> and it opens the terminal instead.</p><p>It asks before it connects, because web pages can open these links, too. To stop it from asking, use the link you copy from ⋯, which has a code in it, and select “Don’t ask again for this quick link” when it asks.</p>",
  c14_t: "More about the terminal",
  c14_s: "It remembers the font, and you can pick up where you left off.",
  c14_b: "<p>It uses the system’s own ssh, with a key in your Mac’s Secure Enclave that you can revoke at any time. Programs keep running when the network drops, too. Type <code>exit</code> to end the session.</p><p>Scroll up to see earlier output. It remembers the font and its size.</p><p>Back at the other Mac, choose “Continue the Remote Terminal Here” from its menu bar icon, and you’re in the same terminal.</p><p>To tell when work stops, it only watches for new output. A program that works silently counts as stopped, and very short jobs are left out. You’re also notified when a program rings the bell, or when a file transfer that took more than 10 seconds is done. Each can be turned off in Settings.</p>",
  c15_t: "Connection history",
  c15_s: "Who connected and when, and who was refused.",
  c15_b: "<p>In PeaceDeskHost, click Connection History… to see who connected, when and for how long. For those it refused, it says why.</p><p>It reads this from that Mac’s own log and sends it nowhere. Clear History… deletes the log, too.</p>",

  cmp_h: "Compared with UU Remote and Screen Sharing.",
  cmp_p: "What PeaceDesk lacks comes first, then what works differently. “—” means the documentation didn’t say.",
  cmp_swipe: "Swipe sideways for the other two columns.",
  col_uu: "UU Remote <span class=\"nb\">(UU 远程)</span>",
  col_ss: "macOS Screen Sharing",
  from_us: "From the source code. Not yet confirmed between two real Macs",
  from_uu: "From its public documentation on December 27, 2026. Not tested",
  from_ss: "From Apple’s guide. Not tested",
  yes: "Yes",
  no: "No",
  cannot: "No",
  unwritten: "Not mentioned in its docs",
  g1: "Others have it, PeaceDesk doesn’t",
  r1: "Use it when you’re out, without setting up a private network",
  r1a: "No, it has no relay server of its own",
  r1b: "Yes, sign in to one account on both",
  r1c: "You can connect with an Apple Account. The guide doesn’t say if that works when you’re out",
  r2: "Phone and Windows apps",
  r3: "Help someone else remotely",
  r3c: "Yes, by sending a request to their Apple Account",
  r4: "Type at the login window",
  r4b: "Yes, you log in through the remote picture",
  r4c: "Yes, though Apple’s guide doesn’t say so",
  r5: "Full 4:4:4 color",
  r5b: "With membership, depending on the system and graphics card",
  r5c: "In High Performance mode",
  r6: "Nothing to install",
  r6a: "One app on each Mac",
  r6b: "Needs its client",
  r6c: "Part of macOS",
  g2: "What’s different",
  r8: "Drag a file out of the picture",
  r8a: "Straight to your own Mac",
  r8b: "To a floating button, then click Send",
  r9: "Frame rate",
  r9a: "Up to 120, not checked on real Macs",
  r9b: "Up to 144 with membership, or 60 on a Mac’s virtual display",
  r9c: "30 or 60 in High Performance mode",
  r10a: "Can be turned on if both displays support it, not checked on real Macs",
  r10b: "With membership, Windows to Windows only",
  g3: "In both PeaceDesk and UU Remote",
  r12: "A window per display, mini window",
  r13: "Terminal, port forwarding",
  r14: "Black out the other Mac’s screen",
  r15: "Save the password and unlock with it",
  r15b: "Yes, though the docs don’t say whether it works on a Mac",
  r16: "Open just one app",
  r16a: "Yes, experimental, not tried on real Macs",
  r17: "Notify you when work in the terminal stops",
  r18: "Connect with the lid closed",
  r18a: "Only with an external display and power",
  r18b: "Yes, after turning on “Keep awake” in its settings",
  cmp_pick: "If you only look in now and then, macOS Screen Sharing is all you need. To connect from a phone, or without setting up a private network, pick something that connects through an account.",
  cmp_src: "Sources: <a href=\"https://uuyc.163.com/docs/llms-full.txt\">UU Remote’s documentation</a> (in Chinese); Apple’s <a href=\"https://support.apple.com/guide/mac-help/share-the-screen-of-another-mac-mh14066/mac\">Share the screen of another Mac</a> and <a href=\"https://support.apple.com/guide/mac-help/screen-sharing-type-options-on-mac-mchl1883115d/mac\">Screen sharing type options on Mac</a>. High Performance mode needs Apple silicon on both Macs.",

  start_h: "Setting it up.",
  start_p: "Install both apps and get them to open, then pair them. There are a few permissions to grant, and you’ll need the login password of each Mac. It’s all below. After that, opening the app is all it takes.",
  side1_h: "The Mac to be controlled",
  side2_h: "The Mac you control from",
  s1: "<a href=\"https://github.com/ai-tricky-monkey/PeaceDesk/releases/latest/download/PeaceDeskHost.dmg\">Download PeaceDeskHost</a>, open the dmg and drag the icon to Applications. Then open it from there. <a href=\"#first-open\">macOS will stop it once</a>.",
  s2: "Follow the window, one thing at a time. When it shows <span class=\"nb\">Open System Settings</span>, click it and turn on the switch next to PeaceDeskHost. When a dialog asks, click Allow. From macOS 27.3, the keyboard and mouse permission <a href=\"#override\">takes a few more steps</a>. You can also choose “Not Now, View Only”.",
  s3: "The last step is pairing. First install and open PeaceDesk on the Mac you control from, then come back and click “It’s Open, Start Pairing”. If two minutes go by and nothing happens, click <span class=\"nb\">Wait Two More Minutes</span>.",
  s4: "<a href=\"https://github.com/ai-tricky-monkey/PeaceDesk/releases/latest/download/PeaceDesk.dmg\">Download PeaceDesk</a>, open the dmg and drag the icon to Applications. Then open it from there. <a href=\"#first-open\">macOS will stop it once</a>.",
  s5: "When macOS asks about Local Network, click Allow. Without it, the app can’t reach a Mac on the same network. To send shortcuts like ⌘Tab as well, choose <span class=\"nb\">PeaceDesk → Settings…</span>, click <span class=\"nb\">Open System Settings</span> and grant it <a href=\"#override\">the same permission the other Mac needs for its keyboard and mouse</a>. You can connect without it.",
  s6: "The other Mac shows up in the window by itself. Click <span class=\"nb\">Pair</span> and use Touch ID or your password. You can start on either Mac: this one waits up to 10 minutes. When the same six digits appear on both, click <span class=\"nb\">They Match</span> on each, and you’re connected. If the other Mac never shows up, start pairing on it and click <span class=\"nb\">“Not in the List?”</span> to see its address. Then click <span class=\"nb\">Pair by Address…</span> here and enter it.",
  over_h: "The keyboard and mouse permission: its name in each version of macOS, and how to grant it",
  override: "<table class=\"keytable\"><tbody><tr><th scope=\"row\">macOS 26</th><td>Accessibility</td><td>Turn on the switch next to the app</td></tr><tr><th scope=\"row\">27.0 to 27.2</th><td>Device Control and Data Access</td><td>Turn on the switch next to the app</td></tr><tr><th scope=\"row\">27.3 or later</th><td>System &amp; App Protection Override</td><td>Follow the three steps below</td></tr></tbody></table><ol class=\"steps\"><li>Click + below the list and pick the app from the recent requests. If it isn’t there, find it in Applications.</li><li>When macOS asks which apps it can control, click Override System Protections at the bottom left. Don’t click Choose Apps on the right, or it can only control the apps you pick.</li><li>macOS lists five items. Click OK for each, then click Allow System &amp; App Protection Override. Enter an administrator password and click Modify Settings.</li></ol><p>Apple’s support page calls that bottom-left button Bypass System Protections. Other developers have seen Override System Protections. We haven’t checked it on 27.3 ourselves, so it may be either one. Go by its position: bottom left.</p><p>If you clicked the wrong one, the window says “You can control only the apps you chose”. Select the app in the list, click − to remove it, and add it again.</p><p>PeaceDeskHost needs this permission to move that Mac’s pointer and type on it. Without it you can still see the picture, but the Mac locks when you disconnect, and you can’t unlock it from outside. PeaceDesk uses it only to send system shortcuts such as ⌘Tab.</p><p>Screen recording is simpler. Turn on the switch, and when macOS says the app has to quit first, click Quit &amp; Reopen.</p>",
  curl_h: "Install with one command",
  curl_p1: "Open Terminal on the Mac you’re installing on, then paste and run one of these. On the Mac to be controlled:",
  curl_p2: "On the Mac you control from:",
  curl_p3: "Only one Mac? Look at the demo first:",
  curl_p4: "It downloads the latest version, checks the checksum and the signature, puts the app in Applications and opens it. It doesn’t ask for an administrator password, change system settings or leave anything running. <a href=\"https://github.com/ai-tricky-monkey/PeaceDesk/blob/main/install.sh\">Read the script first</a> if you like. macOS doesn’t quarantine files downloaded with curl, so the first launch isn’t blocked.",
  curl_p5: "If you rarely use Terminal, macOS may stop a command copied from a web page and say <a href=\"https://support.apple.com/en-us/127377\">Possible malware, Paste blocked</a>. Check that it’s one of the commands above, then click Paste Anyway.",
  gate_h: "The first time, macOS will stop you.",
  gate_p: "Neither app is notarized by Apple. They’re signed by the author instead. Allow each one once, and after that a double-click opens it. You may have to allow a new version again.",
  gate1: "Double-click the app. macOS says “PeaceDeskHost” Not Opened (or “PeaceDesk” on the Mac you control from) and that Apple could not verify it’s free of malware. Every app that isn’t notarized gets this message. It doesn’t mean something was found. Click <span class=\"sys\">Done</span>, not <span class=\"sys no\">Move to Trash</span>.",
  gate2: "Open System Settings → Privacy &amp; Security, scroll down to Security, find the line with the app’s name and click <span class=\"sys\">Open Anyway</span>. The button is only there for about an hour after the double-click. If it’s gone, double-click again.",
  gate3: "macOS asks once more. Click <span class=\"sys\">Open Anyway</span> again, then enter this Mac’s login password or use Touch ID.",
  gate_fine: "Control-clicking and choosing Open no longer works. If macOS says the app is damaged, download it again instead of forcing it open. A Mac managed by an organization may not let you open it this way.",
  out_h: "Reaching it from outside",
  out_p: "PeaceDesk has no relay server of its own, so both Macs have to be on the same private network. With Tailscale, you set that up once, at home.",
  out1: "Install Tailscale on both Macs and sign in to the same account. When macOS asks to add a VPN configuration, click Allow.",
  out2: "Once both say they’re connected, connect with PeaceDesk once. It remembers the other Mac’s address.",
  out3: "On Tailscale’s admin page, choose Disable Key Expiry for the Mac to be controlled. Otherwise someone has to sign in at it again after 180 days, the default.",
  out4: "Test it before you leave: turn off <span class=\"nb\">Wi-Fi</span> on the Mac you control from, use your phone’s hotspot, and connect.",
  out_fine: "Tailscale is a separate product with its own account. If the two Macs can’t reach each other directly, traffic goes through its relay, which is slower. PeaceDesk has already encrypted it, so the relay can’t read it.",
  test_h: "Before a long trip",
  test_p: "At the other Mac, save your work, click <span class=\"nb\">Before You Leave…</span>, then <span class=\"nb\">Start…</span> under <span class=\"nb\">Pre-Trip Test</span>. The test really records the screen and moves the mouse, and it locks the screen for about two minutes. Keep your hands off the keyboard and mouse until it’s done, then type the password to unlock that Mac.",

  status_h: "Where things stand.",
  status_p: "0.9 is a preview. Screen recording, keyboard and mouse, locking and virtual displays haven’t been tried end to end between two real Macs. For now it suits people who want to help test it, with both Macs within reach. If you depend on remote access for work, keep using what you have now.",
  led1_h: "Tested",
  led1_p: "All on one Mac, with synthetic frames, a simulated network and a stand-in for the other Mac.",
  led1_1: "More than 2,000 automated tests.",
  led1_5: "Pairing, reconnecting after a drop, locking on disconnect, unlocking by fingerprint, the shared clipboard, and resuming a file transfer cut off partway. The lock screen was a stand-in.",
  led1_2: "Compressing, sending and decoding one frame: 14 to 18&nbsp;ms median, 95% within 27&nbsp;ms. Measured twice on one Mac: version 0.9.0, 3456&nbsp;×&nbsp;2234, sharp quality, 60&nbsp;fps, M4&nbsp;Max, December 27, 2026, while it was also compiling other software. Screen capture, display and real network not included.",
  led1_4: "With a 40&nbsp;ms round trip and data saver on, each case run twice: with 1%, 3% or 5% of packets lost at random, the picture froze for 80&nbsp;ms at most in five runs out of six, and for 162&nbsp;ms in the other. With losses in bursts (2% on average), it was 117&nbsp;ms at most.",
  led2_h: "Waiting for real Macs",
  led2_p: "These need system permissions, which a stand-in can’t exercise.",
  led2_1: "One complete run, from installing, permissions and pairing to connecting: once on a local network, once on a private one.",
  led2_2: "Screen recording, keyboard and mouse, unlocking after a lock, and blacking out the screen.",
  led2_3: "No display attached, virtual displays, 120&nbsp;fps, HDR.",
  led2_4: "Whether a dropped file lands in the right Finder folder. Sending a 1&nbsp;GB file.",
  led2_5: "The four things marked Experimental: opening just one app, a window-sized desktop, magnifying the picture, and trackpad gestures.",
  led2_6: "Recovering after a minute without a network. Two hours of steady use.",
  led3_h: "Not possible yet",
  led3_p: "None of these exist today.",
  led3_1: "Connecting when the two Macs aren’t on the same network. PeaceDesk has no relay server of its own.",
  led3_2: "Typing at the login window of a Mac that has just restarted.",
  led3_3: "Recording, annotation, game controllers, microphone, full 4:4:4 color.",
  led3_4: "An interface in any language other than Chinese or English.",
  led3_5: "Phone and Windows versions, or helping someone else remotely.",
  crash_h: "One crash during testing",
  crash_p: "While the automated tests were running on one Mac, Apple’s video encoder driver crashed once and the whole machine restarted. Several test processes were using the encoder at the time. The cause isn’t known. Save your work on both Macs before you connect, and use PeaceDesk for a few days before you rely on it from far away.",

  faq_h: "Questions",
  q1: "Can I use it when I’m out?",
  a1: "Yes, as long as both Macs are on the same private network, for example with Tailscale on each. <a href=\"#away\">You set that up once, at home</a>. PeaceDesk has no relay server of its own, so without a shared network it can’t connect.",
  q9: "Is it free?",
  a9: "Yes, and there’s no paid tier. The source is public and so is the download.",
  q2: "It isn’t notarized. How do I know what I’m installing?",
  a2: "Notarized apps have been scanned by Apple. These two haven’t. All of the source is public, so if you want to be sure, build it yourself. The download was built on the author’s own Mac. SHA256SUMS.txt shows that it arrived intact, not which source code it was built from.",
  q3: "What happens if the network drops?",
  a3: "The window stays as it was and keeps reconnecting on its own. After 30 seconds without a connection, the other Mac locks. Until then its desktop stays open.",
  q4: "Where is the other Mac’s password kept?",
  a4: "Nowhere, by default. You type it at the lock screen. If you choose to save it, it’s encrypted with a key in the Secure Enclave and kept on the Mac you control from, and every use needs your fingerprint or that Mac’s login password.",
  q5: "It just restarted and nobody has logged in. Now what?",
  a5: "Log in with macOS Screen Sharing first, then connect with PeaceDesk. Screen Sharing has to be turned on beforehand, and the two Macs have to be on the same local network, or on a private network that has already connected by itself. The App Store version of Tailscale doesn’t run until someone logs in, so from outside you probably can’t get in.",
  a5_2: "If FileVault is on, you have to unlock the disk before that by logging in once over ssh, so Remote Login needs to be on beforehand, too. Before a long trip, it’s best to leave another device switched on in that network and go in through it.",
  q6: "Do I need to open ports on my router?",
  a6: "No. The other Mac only answers local and private-network addresses. Don’t open 7790 or 7791 to the internet.",
  q7: "Does it work with an Intel Mac, Windows or an iPhone?",
  a7: "No. Both Macs need Apple silicon and macOS&nbsp;26 or later.",
  q8: "Does it collect anything?",
  a8: "No. There’s no account and no server of ours. Each Mac keeps its own log, with no keystrokes, clipboard or file contents.",
  q10: "Does it contact anyone over the internet?",
  a10: "PeaceDesk only talks between your own two Macs, with one exception: it can ask GitHub which version is the latest. By default it never asks. It asks once when you choose Check for Updates…, and once a day only if you turn on “Check for updates daily”; if a daily check gets no answer, it tries again an hour later.",
  a10_2: "It contacts only api.github.com, and sends nothing but the request itself and the app’s name: no version number, system, language, identifier or cookies. As with any website, GitHub sees your IP address. Each Mac checks on its own. The app never downloads or installs anything by itself: the Download button only opens the release page in your browser.",
  q11: "How do I update it?",
  a11: "Replace it on both Macs, starting with the one to be controlled, and have someone at it. It works the same way on each: open the new dmg, don’t drag anything, and double-click the icon in it. <a href=\"#first-open\">macOS will probably stop it once more</a>. Once you’ve allowed it, click Move to Applications and Reopen. It quits the old copy, puts it in the Trash and opens the new one. The Mac to be controlled disconnects, then reconnects by itself 10 to 20 seconds later.",
  a11_2: "Don’t update that Mac while you’re away. If its permissions don’t carry over, you can’t see it or control it. If you have to, first make sure you can get in from outside with macOS Screen Sharing.",
  q12: "How do I uninstall it?",
  a12: "On the Mac to be controlled, choose Uninstall PeaceDeskHost… from its menu bar icon. It removes every pairing, revokes the terminal keys, deletes its settings and history, moves itself to the Trash, and no longer opens at login. Dragging the app to the Trash isn’t enough: it’s still set to open at login, and the keys stay.",
  a12_2: "For the Mac you control from, remove its pairing in PeaceDeskHost first, then quit the app and drag it to the Trash. On both Macs, remove the permissions in System Settings yourself. <a href=\"https://github.com/ai-tricky-monkey/PeaceDesk/blob/main/README.md#updating-and-uninstalling\">The README</a> covers what to do if an app won’t open, and which files are left.",
  q13: "Something went wrong. How do I tell the author?",
  a13: "Choose Help → Report a Problem… in the menu bar; in PeaceDeskHost it’s under Help at the bottom of the window. You first see exactly what will be copied: app and macOS versions and Mac models, plus how fast recent connections were and how they ended, or, in PeaceDeskHost, whether each of the three permissions has been granted. Nothing is copied until you click Copy and Open, which also opens GitHub’s issue page for you to paste and submit yourself.",
  a13_2: "The text has no names, addresses or accounts, and this feature never sends anything on its own.",

  dl_h: "Two Macs, one app on each.",
  dl_p: "Open the dmg, drag the icon to Applications, and it’s installed.<br> Both Macs need Apple silicon and <span class=\"nb\">macOS 26 or later.</span>",
  first_h: "macOS blocks the first launch",
  first_p: "The apps aren’t notarized by Apple, so macOS blocks them the first time. Go to System Settings → Privacy &amp; Security, scroll down to Security, click Open Anyway and enter your password. Do this once on each Mac, and perhaps again after an update. A Mac managed by a company may not allow it. <a class=\"nb\" href=\"#first-open\">Step by step</a>",
  now_h: "0.9 is a preview",
  now_p: "It suits people who want to help test it. Screen recording, keyboard and mouse, locking and virtual displays haven’t been tried end to end between two real Macs. For your first try, have both Macs within reach. Apple’s video encoder crashed once during testing and the whole Mac restarted. The cause isn’t known, so save your work before you connect. <a class=\"nb\" href=\"#status\">Where things stand</a>",
  dl_demo: "Want a look first? One Mac is enough: <a class=\"nb\" href=\"https://github.com/ai-tricky-monkey/PeaceDesk/releases/latest/download/PeaceDeskDemo.dmg\">download PeaceDeskDemo</a>, open the dmg and double-click the icon. There’s nothing to install. It’s the real PeaceDesk window, connected to a pretend Mac. The picture is synthetic, and the lock screen password is 1234.",
  verify_h: "Check your download",
  verify_p: "Put <a href=\"https://github.com/ai-tricky-monkey/PeaceDesk/releases/latest/download/SHA256SUMS.txt\">SHA256SUMS.txt</a> in the same folder as the dmg, go to that folder in Terminal, and run the line below. The file you downloaded should say OK. If it says FAILED, delete it and download it again.",
  verify_none: "If all it says is <code>no file was verified</code>, the dmg you downloaded isn’t in that folder.",
  copy: "Copy",
  dl_links: "<a href=\"#first-open\">Blocked the first time?</a><a href=\"https://github.com/ai-tricky-monkey/PeaceDesk/releases/latest\">Release notes</a><a href=\"https://github.com/ai-tricky-monkey/PeaceDesk\">Source code</a><a href=\"https://github.com/ai-tricky-monkey/PeaceDesk/blob/main/LICENSE\">AGPL-3.0 license</a>",
  foot_1: "Copyright (C) 2026 <span class=\"nb\">ai-tricky-monkey</span><br>Released under <span class=\"nb\">AGPL-3.0-only.</span>",
  foot_2: "Also by the same author: <a href=\"https://github.com/ai-tricky-monkey/PeaceClaude\">PeaceClaude</a>.<br>The terminal is drawn by SwiftTerm (MIT), the only <span class=\"nb\">third-party dependency.</span>",
  foot_3: "Mac and macOS are trademarks of Apple Inc.<br> PeaceDesk is not affiliated with Apple or NetEase.",

  alt_hero: "The PeaceDesk window, titled “Study Mac mini” and filled with that Mac’s whole desktop",
  alt_home: "The My Macs window, listing three Macs: a Mac mini and a Mac Studio that are ready to connect, and a MacBook Air that’s out of reach",
  alt_screens: "The other Mac’s two displays, each open in its own window",
  alt_app: "A layout app on your own desktop, with a window in front that holds only the code editor running on the other Mac",
  alt_files: "The window with the file panel open on the right, listing the other Mac’s Documents folder, with transfers below",
  alt_terminal: "A terminal window connected to the other Mac, with a video export under way",
  alt_ports: "The port forwarding panel: four ports, three working and one turned off",
  alt_unlock: "The other Mac’s lock screen in the window. A notice at the top says “The other Mac is locked”, next to an Unlock with Touch ID button",
  alt_cover: "Left, the covered screen: all black with two small lines of text. Right, the PeaceDesk window, still in use",
  alt_check: "The Before You Leave window: first three things worth doing, each with a Turn On… button, then the Pre-Trip Test with its Start… button, and at the bottom what that Mac can’t check by itself",
  alt_reach: "A card in the middle of the window saying why it couldn’t connect and what you can do: the other Mac is on, but PeaceDeskHost isn’t accepting connections",
  alt_host: "The PeaceDeskHost window, saying “Ready for connections”",
  alt_pairing: "Six digits shown during pairing, with the question “Do the codes on the two Macs match?”",
};

// 脚本自己要说的话，两种语言都在这里。窗口里的句子照抄应用。
const WORDS = {
  zh: {
    title: document.title,
    description: document.querySelector('meta[name="description"]').content,
    to_dark: "切换到深色",
    to_light: "切换到浅色",
    copied: "已复制",
    note: "今天\n1. 把测试跑完\n2. ",
    job: (done, all) => (done < all ? `编译 ${done} / ${all}` : "编译完成"),
    sub_idle: "点一下画面继续",
    sub_typing: "剪贴板共用中",
    tip_keys: "按 ⌃⌥⌘⎋ 把键盘收回来",
    tip_locked: "已锁屏",
    tip_unlocking: "正在解锁…",
    tip_cover: "那边的人看到黑屏，按不动键盘鼠标；断开后会锁屏。",
    tip_bare: "已锁屏，那台 Mac 的屏幕没遮住",
    tip_taken: "那边的人刚把屏幕收回去，过 10 分钟才能再遮。",
    unlock_bare: "照样解锁",
    cut_title: "连接断了，正在重连",
    cut_text: "画面停在断开前的样子。",
    cut_count: (s) => `已经断开 ${s < 60 ? `${s} 秒` : `${Math.floor(s / 60)} 分 ${String(s % 60).padStart(2, "0")} 秒`}`,
    joining: "正在连接「书房的 Mac mini」",
    joined: "连上了，等第一帧画面",
    say_idle: "窗口里写着「点一下画面继续」，说明键盘还在你这边。",
    say_typing: "键盘在那台 Mac 上了。你打的每个字，都是在那台上打的。",
    say_cut: "窗口停在断开前的样子，自己重连。那台 Mac 照常干活，过 30 秒还没接上，就自己锁屏。",
    say_cut_cover: "屏幕遮着的时候更急：断了 10 秒，那台 Mac 就锁屏。",
    say_cut_locked: "断得太久，那台 Mac 自己锁上了。",
    say_back: "接上了，画面跟上那边现在的样子。",
    say_locked: "那台 Mac 锁着。存过一次密码的话，在这边按一下指纹就行。",
    say_unlocked: "解开了，接着用。",
    say_cover: "坐在那台前面的人只看到黑屏，你这边照常用。在那块黑屏上快速点 3 下，就能收回。",
    say_cover_again: "那台 Mac 锁着，屏幕又自动遮上了。遮过一次，以后每次连上都会这样。",
    say_uncover: "不遮了，那台 Mac 的屏幕又看得见了。你自己关掉的，它不会锁屏。",
    say_taken: "屏幕被坐在那边的人收回去了，那台 Mac 随即锁屏。",
    say_paused: "刚被那边的人收回去，10 分钟内不能再遮。想重来，刷新这一页。",
    say_mini: "小窗一直在最前面，只看不控。双击它，回到原来的大小。",
    say_closed: "关掉窗口就是断开，那台 Mac 马上锁屏。点「连接」再连回去。",
    say_joining: "正在连。",
  },
  en: {
    title: "PeaceDesk: control one Mac from another",
    description: "Control one Mac from another, connected directly. Open the app and you’re at the other Mac’s desktop. It locks when you leave. Free and open source, with no account. Needs Apple silicon and macOS 26 or later. 0.9.2 preview.",
    to_dark: "Switch to dark",
    to_light: "Switch to light",
    copied: "Copied",
    note: "Today\n1. Run the tests\n2. ",
    job: (done, all) => (done < all ? `built ${done} / ${all}` : "build finished"),
    sub_idle: "Click the picture to continue",
    sub_typing: "Clipboard is shared",
    tip_keys: "Press ⌃⌥⌘⎋ to release the keyboard",
    tip_locked: "The other Mac is locked",
    tip_unlocking: "Unlocking…",
    tip_cover: "Anyone at the other Mac sees a black screen and can’t use its keyboard or mouse. It locks when you disconnect.",
    tip_bare: "The other Mac is locked, but its screen isn’t covered",
    tip_taken: "Someone there just took the screen back, so you can’t cover it again for 10 minutes.",
    unlock_bare: "Unlock Anyway",
    cut_title: "Connection lost, reconnecting",
    cut_text: "The picture is from just before the connection was lost.",
    cut_count: (s) => `Disconnected for ${s < 60 ? `${s} sec` : `${Math.floor(s / 60)} min ${String(s % 60).padStart(2, "0")} sec`}`,
    joining: "Connecting to “Study Mac mini”",
    joined: "Connected, waiting for the picture",
    say_idle: "The window says “Click\u00a0the\u00a0picture\u00a0to\u00a0continue”, so the keyboard is still on your side.",
    say_typing: "The keyboard is on the other Mac now. Everything you type is typed there.",
    say_cut: "The window stays as it was and reconnects by itself. The other Mac carries on, and locks after 30 seconds without you.",
    say_cut_cover: "With its screen blacked out it waits less: 10 seconds, and the other Mac locks.",
    say_cut_locked: "That took too long, so the other Mac locked itself.",
    say_back: "Back. The picture catches up with whatever the other Mac is doing now.",
    say_locked: "The other Mac is locked. If you’ve saved its password once, your fingerprint unlocks it from here.",
    say_unlocked: "Unlocked. Carry on.",
    say_cover: "Anyone at that Mac sees black, and you keep working. Click that black screen three times, quickly, to take it back.",
    say_cover_again: "The other Mac is locked, and its screen is black again. Once you’ve turned that on, it happens every time you connect.",
    say_uncover: "The cover is off, and the other Mac’s screen shows again. It doesn’t lock when you take the cover off yourself.",
    say_taken: "Someone at that Mac took the screen back, and it locked right away.",
    say_paused: "Someone there just took it back, so you can’t black it out again for 10 minutes. To start over, reload this page.",
    say_mini: "The mini window stays in front, view only. Double-click it to return to full size.",
    say_closed: "Closing the window disconnects, and the other Mac locks at once. Click Connect to go back.",
    say_joining: "Connecting.",
  },
};

// 英文页用英文界面的截图，在 assets/en/ 里，名字和中文那套一样。后面是宽和高，换了图要跟着改。
const EN_PICTURES = {
  "app": [2200, 1236],
  "check-ready": [960, 1298],
  "check-ready-dark": [960, 1298],
  "cover": [2800, 1680],
  "files": [2482, 1304],
  "files-dark": [2482, 1304],
  "hero-dark": [2400, 1604],
  "hero-light": [2400, 1604],
  "home": [1040, 632],
  "home-dark": [1040, 632],
  "host": [960, 949],
  "host-dark": [960, 949],
  "mini": [2200, 1236],
  "pairing": [840, 840],
  "pairing-dark": [840, 840],
  "ports": [920, 784],
  "ports-dark": [920, 784],
  "reach": [1520, 1054],
  "screens": [2560, 1720],
  "terminal": [1520, 496],
  "unlock": [2400, 1604],
};

const root = document.documentElement;
const byId = (id) => document.getElementById(id);
const every = (selector) => [...document.querySelectorAll(selector)];
const remember = (key, value) => { try { localStorage.setItem(key, value); } catch { /* 存不了，就只管这一次 */ } };

let language = root.dataset.lang === "en" ? "en" : "zh";
const word = (key) => WORDS[language][key];

/* 语言 */

const original = new Map();
function translate(element, attribute, key) {
  const read = () => (attribute ? element.getAttribute(attribute) : element.innerHTML);
  const id = attribute || "html";
  if (!original.has(element)) original.set(element, {});
  const kept = original.get(element);
  if (!(id in kept)) kept[id] = read();
  const text = language === "en" ? EN[key] ?? kept[id] : kept[id];
  if (attribute) element.setAttribute(attribute, text); else element.innerHTML = text;
}

function showLanguage() {
  root.lang = language === "en" ? "en" : "zh-CN";
  document.title = word("title");
  document.querySelector('meta[name="description"]').content = word("description");
  for (const element of every("[data-i18n]")) translate(element, null, element.dataset.i18n);
  for (const element of every("[data-i18n-attr]")) {
    for (const pair of element.dataset.i18nAttr.split(";")) translate(element, ...pair.split(":"));
  }
  const toggle = byId("lang-toggle");
  toggle.textContent = language === "en" ? "中文" : "EN";
  toggle.lang = language === "en" ? "zh-CN" : "en";
  toggle.setAttribute("aria-label", language === "en" ? "切换到中文" : "Switch to English");
  showPictures();
}

/** 截图跟着语言换。宽高一起换，页面才不会跳。 */
const chineseSizes = new Map();
function showPictures() {
  for (const element of every("img, source")) {
    const link = element.localName === "img" ? "src" : "srcset";
    const name = element.getAttribute(link)?.match(/^assets\/(?:en\/)?([\w-]+)\.webp$/)?.[1];
    if (!EN_PICTURES[name]) continue;
    if (link === "src") {
      if (!chineseSizes.has(element)) chineseSizes.set(element, [element.getAttribute("width"), element.getAttribute("height")]);
      const [width, height] = language === "en" ? EN_PICTURES[name] : chineseSizes.get(element);
      element.setAttribute("width", width);
      element.setAttribute("height", height);
    }
    const address = `assets/${language === "en" ? "en/" : ""}${name}.webp`;
    if (element.getAttribute(link) !== address) element.setAttribute(link, address);
  }
}

/* 外观 */

const systemDark = matchMedia("(prefers-color-scheme: dark)");
const isDark = () => (root.dataset.theme ? root.dataset.theme === "dark" : systemDark.matches);

function showTheme() {
  byId("theme-toggle").setAttribute("aria-label", word(isDark() ? "to_light" : "to_dark"));
  if (!root.dataset.theme) return;
  for (const source of every("#hero-dark, .dark-src")) source.media = isDark() ? "all" : "not all";
  for (const meta of every('meta[name="theme-color"]')) meta.content = isDark() ? "#0A0C10" : "#FBFCFE";
}

byId("theme-toggle").addEventListener("click", () => {
  root.dataset.theme = isDark() ? "light" : "dark";
  remember("peacedesk_site_theme", root.dataset.theme);
  showTheme();
});
systemDark.addEventListener("change", showTheme);

/* 演示。state 是全部的状态，draw() 照它画，别处不直接改画面。 */

const demo = byId("demo"), note = byId("note"), mirror = byId("mirror");
const deskHere = byId("desk-here"), deskThere = byId("desk-there"), blackout = byId("there-cover");
const acts = Object.fromEntries(every(".act").map((button) => [button.dataset.act, button]));
const state = { conn: "on", joined: false, locked: false, unlocking: false, cover: false, autoCover: false, takenAt: 0, mini: false, cutAt: 0, flash: "", say: "say_idle" };
const pictureOpened = Date.now();
let isDrafted = false, step = 0, flashTimer = 0, keyTips = 0;

const isUsable = () => state.conn === "on" && !state.locked && !state.mini;
const cutSeconds = () => Math.floor((Date.now() - state.cutAt) / 1000);
// 被那边的人收回以后，10 分钟内不能再遮。
const isPaused = () => Date.now() - state.takenAt < 600_000;
const fromKeyboard = (event) => event.detail === 0;

/** 过一会儿再走下一步。中途改了主意，前面排着的就作废。 */
function later(milliseconds, change) {
  const mine = ++step;
  setTimeout(() => { if (mine === step) { change(); draw(); } }, milliseconds);
}

function flash(key, milliseconds) {
  clearTimeout(flashTimer);
  state.flash = key;
  flashTimer = setTimeout(() => { state.flash = ""; draw(); }, milliseconds);
}

function say(key) { state.say = key; }

function disconnect() {
  step += 1;
  Object.assign(state, { conn: "off", locked: true, unlocking: false, cover: false, mini: false, flash: "", say: "say_closed" });
}

function connect(thenFocus) {
  Object.assign(state, { conn: "joining", joined: false, say: "say_joining" });
  later(900, () => {
    state.joined = true;
    later(700, () => {
      arrive("say_idle");
      if (thenFocus) requestAnimationFrame(() => (state.locked ? byId("pd-unlock") : note).focus());
    });
  });
}

function unlock(thenFocus) {
  state.unlocking = true;
  later(1000, () => {
    Object.assign(state, { unlocking: false, locked: false, say: "say_unlocked" });
    if (thenFocus) requestAnimationFrame(focusNote);
  });
}

function reconnect() { arrive("say_back"); }

/** 接上了。遮过、又没有自己关掉的，和应用一样自动再遮上，刚被收回的除外。 */
function arrive(line) {
  const again = state.autoCover && !state.cover && !isPaused();
  Object.assign(state, { conn: "on", cover: state.cover || again });
  if (state.locked) say(again ? "say_cover_again" : "say_locked"); else say(again ? "say_cover" : line);
}

function takeBack() {
  step += 1;
  Object.assign(state, { cover: false, locked: true, unlocking: false, takenAt: Date.now(), flash: "", say: "say_taken" });
}

function focusNote() {
  note.focus({ preventScroll: true });
  note.setSelectionRange(note.value.length, note.value.length);
}

const act = {
  cut() {
    if (state.conn === "cut") return reconnect();
    step += 1;
    Object.assign(state, { conn: "cut", unlocking: false, cutAt: Date.now(), flash: "", say: state.cover ? "say_cut_cover" : "say_cut" });
  },
  lock() {
    if (state.locked) return unlock();
    state.locked = true;
    say("say_locked");
  },
  cover() {
    if (state.cover) {
      // 和应用一样：自己关掉的不锁屏，以后连上也不再自动遮。
      Object.assign(state, { cover: false, autoCover: false, flash: "", say: state.locked ? "say_locked" : "say_uncover" });
    } else if (isPaused()) {
      say("say_paused");
    } else {
      Object.assign(state, { cover: true, autoCover: true });
      say("say_cover");
      // 锁着的时候，应用顶上先说「已锁屏」。
      if (!state.locked) flash("tip_cover", 7000);
    }
  },
  mini() {
    // 提示看过了，变回来就不再接着显示：那时窗口还没长大，长句子会挤成一团。
    Object.assign(state, { mini: !state.mini, flash: "" });
    say(state.mini ? "say_mini"
      : state.conn === "cut" ? (state.locked ? "say_cut_locked" : state.cover ? "say_cut_cover" : "say_cut")
      : state.locked ? "say_locked" : state.cover ? "say_cover" : "say_idle");
  },
  close() { if (state.conn === "off") connect(); else disconnect(); },
};

function draw() {
  const { conn, locked, unlocking, cover, mini } = state, live = conn === "on";
  demo.dataset.conn = conn;
  demo.dataset.mini = mini;

  deskThere.dataset.locked = locked;
  deskThere.dataset.typing = unlocking;
  blackout.hidden = !cover;
  // 断网以后，这边停在断开前的样子。
  if (live) {
    deskHere.dataset.locked = locked;
    deskHere.dataset.typing = unlocking;
  }

  byId("pd").hidden = conn === "off";
  byId("macs").hidden = conn !== "off";
  deskHere.inert = !isUsable();
  const isTyping = isUsable() && document.activeElement === note;
  byId("pd-sub").textContent = live && !locked ? word(isTyping ? "sub_typing" : "sub_idle") : "";

  const standing = unlocking ? "tip_unlocking" : isPaused() ? (locked ? "tip_bare" : "tip_taken") : locked ? "tip_locked" : "";
  const tip = live && !mini ? state.flash || standing : "", unlockButton = byId("pd-unlock");
  byId("pd-tip").hidden = !tip;
  byId("pd-tip-text").textContent = tip ? word(tip) : "";
  unlockButton.hidden = tip !== "tip_locked" && tip !== "tip_bare";
  unlockButton.textContent = tip === "tip_bare" ? word("unlock_bare") : language === "en" ? EN.d_unlock : original.get(unlockButton).html;

  byId("pd-veil").hidden = !(conn === "cut" || conn === "joining");
  byId("card-title").textContent = conn === "joining" ? word(state.joined ? "joined" : "joining") : word("cut_title");
  byId("card-text").textContent = word("cut_text");
  byId("card-text").hidden = byId("card-count").hidden = conn !== "cut";
  demo.querySelector(".card-btns").hidden = conn !== "cut";
  byId("mini-cover").hidden = !mini;

  const pressed = { cut: conn === "cut", lock: locked && conn !== "off", cover, mini, close: conn === "off" };
  for (const [name, button] of Object.entries(acts)) {
    button.setAttribute("aria-pressed", pressed[name]);
    button.disabled = conn === "off" || conn === "joining" ? name !== "close" : conn === "cut" && (name === "lock" || name === "cover");
  }

  // 中文只在标点处换行，所以空格换成不断行的。一样的话不重写，免得读屏软件重复念。
  const line = language === "zh" ? word(state.say).replaceAll(" ", "\u00a0") : word(state.say);
  if (byId("say").textContent !== line) byId("say").textContent = line;
  tick();
}

/** 每秒走一次：两边的钟、编译进度、断开了多久。 */
function tick() {
  const now = Date.now();
  if (state.conn === "cut") {
    byId("card-count").textContent = word("cut_count")(cutSeconds());
    if (!state.locked && cutSeconds() >= (state.cover ? 10 : 30)) {
      Object.assign(state, { locked: true, cover: false, say: "say_cut_locked" });
      return draw();
    }
  }
  paint(deskThere, now);
  paint(deskHere, state.conn === "cut" ? state.cutAt : now);
}

function paint(desk, at) {
  const locale = language === "en" ? "en-US" : "zh-CN", time = new Date(at), all = 480;
  const done = Math.min(all, Math.floor((((at - pictureOpened) / 1000 + 36) * 6) % (all + 40)));
  desk.querySelector("[data-clock]").textContent = time.toLocaleTimeString("en-GB");
  desk.querySelector("[data-lock-clock]").textContent = time.toLocaleTimeString("en-GB", { hour: "numeric", minute: "2-digit" });
  desk.querySelector("[data-lock-date]").textContent = time.toLocaleDateString(locale, { month: "long", day: "numeric", weekday: "long" });
  desk.querySelector("[data-job]").textContent = word("job")(done, all);
  desk.querySelector("[data-meter]").style.width = `${(done / all) * 100}%`;
}

function fillNote() {
  if (isDrafted) return;
  note.value = mirror.textContent = word("note");
}

for (const [name, button] of Object.entries(acts)) button.addEventListener("click", () => { act[name](); draw(); });

note.addEventListener("input", () => {
  isDrafted = true;
  mirror.textContent = note.value;
  mirror.scrollTop = (note.scrollTop / note.clientHeight) * mirror.clientHeight;
});
// 还没写过字的时候，点在哪里都从最后接着写。
note.addEventListener("click", () => { if (!isDrafted) note.setSelectionRange(note.value.length, note.value.length); });
note.addEventListener("focus", () => {
  say("say_typing");
  if (keyTips++ < 2) flash("tip_keys", 5000);
  draw();
});
note.addEventListener("blur", () => {
  if (state.say === "say_typing") say("say_idle");
  if (state.flash === "tip_keys") state.flash = "";
  draw();
});
note.addEventListener("keydown", (event) => {
  if (event.key === "Escape" && event.ctrlKey && event.altKey && event.metaKey) { event.preventDefault(); note.blur(); }
});
// 点画面的哪里都算「点一下画面」，不必正好点在便笺上。
deskHere.addEventListener("click", (event) => { if (isUsable() && event.target !== note) focusNote(); });

byId("pd-close").addEventListener("click", (event) => { disconnect(); draw(); if (fromKeyboard(event)) byId("macs-connect").focus(); });
byId("card-leave").addEventListener("click", (event) => { disconnect(); draw(); if (fromKeyboard(event)) byId("macs-connect").focus(); });
byId("card-retry").addEventListener("click", (event) => { reconnect(); draw(); if (fromKeyboard(event)) (state.locked ? byId("pd-unlock") : note).focus(); });
// 被点的按钮马上要收起来，焦点先放在窗口上，等画面出来再交给便笺。
byId("macs-connect").addEventListener("click", (event) => { connect(fromKeyboard(event)); draw(); if (fromKeyboard(event)) byId("pd").focus({ preventScroll: true }); });
byId("pd-unlock").addEventListener("click", (event) => { unlock(fromKeyboard(event)); draw(); if (fromKeyboard(event)) byId("pd").focus({ preventScroll: true }); });

const miniCover = byId("mini-cover");
const leaveMini = () => { act.mini(); draw(); };
miniCover.addEventListener("dblclick", leaveMini);
miniCover.addEventListener("click", (event) => {
  if (!fromKeyboard(event) && event.pointerType !== "touch") return;
  leaveMini();
  if (fromKeyboard(event)) byId("pd").focus({ preventScroll: true });
});

// 收回：1 秒内点 3 下，或者 2 秒内按 3 次 Esc。
const recent = { click: [], escape: [] };
function countTo3(kind, window) {
  const now = performance.now();
  recent[kind] = [...recent[kind].filter((at) => now - at < window), now];
  if (recent[kind].length < 3) return;
  recent[kind] = [];
  const hadFocus = document.activeElement === blackout;
  takeBack();
  draw();
  if (hadFocus) acts.cover.focus({ preventScroll: true });
}
blackout.addEventListener("click", () => countTo3("click", 1000));
// 黑屏上写着「连按 3 次 Esc」，所以焦点在哪里都算；在窗口里按的除外，那是你在远程打字。
document.addEventListener("keydown", (event) => { if (event.key === "Escape" && state.cover && !byId("pd").contains(event.target)) countTo3("escape", 2000); });

let clock = 0;
new IntersectionObserver(([entry]) => {
  clearInterval(clock);
  if (!entry.isIntersecting) return;
  tick();
  clock = setInterval(tick, 1000);
}).observe(demo);

/* 不在旁边那一段：右边总得有张图，所以宽屏上不让全收起来 */

const awayItems = every(".away details"), isWide = matchMedia("(min-width: 981px)");
// 窄屏上各开各的。还像宽屏那样开一个关一个的话，上面那项一收，页面往上跳，刚点的标题就躲到页头后面去了。
const groupAway = () => { for (const item of awayItems) if (isWide.matches) item.setAttribute("name", "away"); else item.removeAttribute("name"); };
groupAway();
for (const item of awayItems) {
  item.querySelector("summary").addEventListener("click", (event) => { if (isWide.matches && item.open) event.preventDefault(); });
  // 老一点的浏览器不认 details 的 name，这里补上「开一个就关别的」。
  item.addEventListener("toggle", () => { if (isWide.matches && item.open) for (const other of awayItems) if (other !== item) other.open = false; });
}
isWide.addEventListener("change", () => { groupAway(); if (isWide.matches && !awayItems.some((item) => item.open)) awayItems[0].open = true; });

/* 功能格：没有脚本时就地展开，有脚本时开成一张卡 */

const sheet = byId("sheet");
if (typeof sheet.showModal === "function") {
  for (const cell of every(".cell")) {
    const summary = cell.querySelector("summary");
    summary.setAttribute("role", "button");
    summary.setAttribute("aria-haspopup", "dialog");
    summary.addEventListener("click", (event) => {
      event.preventDefault();
      byId("sheet-title").replaceChildren(...[...summary.querySelector("b").childNodes].map((part) => part.cloneNode(true)));
      byId("sheet-body").replaceChildren(...[...cell.querySelector(".cell-body").children].map((child) => child.cloneNode(true)));
      sheet.showModal();
      sheet.scrollTop = 0;
    });
  }
  byId("sheet-close").addEventListener("click", () => sheet.close());
  sheet.addEventListener("click", (event) => { if (event.target === sheet || event.target.closest('a[href^="#"]')) sheet.close(); });
}

/* 链接指着一项收着的，就把它打开 */

function openTarget() {
  const target = location.hash.length > 1 && byId(location.hash.slice(1));
  if (target && target.matches("details:not(.nav-menu)") && !target.open) {
    target.open = true;
    target.scrollIntoView();
  }
}
addEventListener("hashchange", openTarget);
// 地址里已经是它，又收起来过的，再点一次也要打开。
document.addEventListener("click", (event) => { if (event.target.closest('a[href^="#"]')?.hash === location.hash) openTarget(); });

/* 目录、复制 */

const menu = byId("nav-menu");
menu.addEventListener("click", (event) => { if (event.target.closest("a")) menu.open = false; });
menu.addEventListener("keydown", (event) => { if (event.key === "Escape" && menu.open) { menu.open = false; menu.querySelector("summary").focus(); } });
document.addEventListener("click", (event) => { if (menu.open && !menu.contains(event.target)) menu.open = false; });

for (const box of every(".cmd")) {
  const command = box.querySelector("code"), copy = box.querySelector("button");
  copy.addEventListener("click", async () => {
    try {
      await navigator.clipboard.writeText(command.textContent);
      copy.textContent = word("copied");
      setTimeout(() => { copy.textContent = language === "en" ? EN.copy : original.get(copy).html; }, 1600);
    } catch {
      getSelection().selectAllChildren(command);
    }
  });
}

/* 开始 */

function showAll() {
  showLanguage();
  showTheme();
  fillNote();
  draw();
}

byId("lang-toggle").addEventListener("click", () => {
  language = language === "en" ? "zh" : "en";
  remember("peacedesk_site_lang", language);
  showAll();
});

showAll();
openTarget();
root.classList.remove("switching");
addEventListener("load", () => setTimeout(() => root.classList.add("settled")));
