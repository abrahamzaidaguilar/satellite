# Satellite

A native macOS app (Swift, AppKit, Chromium) that keeps your work web apps in one window.

- **Apps bar:** OrgCS, BT1, Okta, Splunk and others (`Cmd+1..9` to switch), as a rail down the left side or, with **Settings > General > Apps bar**, a bar along the top (see below).
- **Right panel:** Claude, Gemini, Slackbot and a Terminal (`Cmd+Opt+1..9`, toggle with `Cmd+Opt+0`). The switcher shows each assistant's icon beside its name, as separate buttons (or the icon alone, see **Show only the icon** below). The **⋯** button beside the switcher picks the dock side, as in a browser's developer tools: **Main Window** (on the right) or **Separate Window**, which you can place on another screen. The same choice is in View > Dock Assistants.
- **Settings** (`Cmd+,`): extensions, the extension store, keyboard shortcuts, software updates, remembered client certificates, Slack sign-in, website data (clear one site, only the cache so you stay signed in, or everything).
- **Extensions:** JavaScript that runs on the pages you choose, installable from a store.

Sign-ins persist across launches, client certificates are chosen automatically when only one fits (otherwise you pick once and it is remembered), and USB security keys work for passkey (WebAuthn) sign-in.

## Web engine

Pages run in Chromium (through the [Chromium Embedded Framework](https://github.com/chromiumembedded/cef), CEF), so sites see Chrome and behave as they do there. That is what the Service Cloud Voice softphone (Amazon Connect's contact control panel, in a frame of the OrgCS page) and other Chrome-first apps need: WebRTC and microphone access in cross-site frames. Security keys still go through Satellite's own USB client (below), since embedded Chromium has no security-key prompt of its own.

- **Microphone and camera:** the first time a site asks, Satellite asks you (once per site, remembered), then macOS asks once for Satellite. Salesforce's own sites and Amazon Connect's (`salesforce.com`, `force.com`, `my.connect.aws`, `awsapps.com`) get the microphone and camera without the first question, so an incoming call never waits on a dialog.
- **Your data** is in `~/Library/Application Support/Satellite/Chromium` (cookies, site storage, cache). Sign-ins from the WebKit versions of Satellite don't carry over: sign in once again.
- **Developer tools:** right-click a page > Inspect Element.
- The engine is about 250 MB of the app.

## Build and run

Requires macOS 14+, the Swift toolchain (Xcode or Command Line Tools) and cmake (`brew install cmake`).

    scripts/fetch-cef.sh   # once: downloads the pinned CEF build into Vendor/ (~140 MB) and builds its wrapper
    scripts/bundle.sh      # builds dist/Satellite.app (runs fetch-cef.sh itself if needed)
    open dist/Satellite.app

`swift build` compiles everything, but Chromium only loads from an app bundle with its framework and helper apps, so run the bundled app rather than `swift run`. The checks (`scripts/test-*.sh`) build their own small bundle the same way (`scripts/test-lib.sh`); `scripts/test-engine.sh` covers the engine layer and `scripts/test-media.sh` the microphone path the softphone uses.

## Configuration

The apps and assistants start as the built-in ones (OrgCS, BT1, Okta, Splunk and others; Claude, Gemini, Slackbot and Terminal). **Settings > Apps** changes them: drag the grip at the left of a row to reorder, click the pencil to change the name, address or icon (and whether links open as tabs, below), add your own, remove any, and bring a removed one back from **Add**. **Reset to Defaults** restores the built-in ones. Changes apply right away and are saved to `~/Library/Application Support/Satellite/config.json`, which you can also edit by hand (relaunch to pick that up).

Each app has tabs. A link that asks for a new window (`target=_blank`, or `window.open`) opens as a tab inside that app, with a tab bar that appears once there is more than one (`Cmd+W` closes a tab, `Shift+Cmd+[` and `]` switch). Pop-ups that ask for a specific size, such as sign-in windows, keep their own window. Links to other sites normally go to your browser; turn on **Open links in new tabs** for an app (`"tabs": true` in config.json) to keep those as tabs too, which is how Okta launches each application:

    { "id": "okta", "name": "Okta", "symbol": "person.badge.key.fill", "url": "https://salesforce.okta.com/", "tabs": true }

Each app or assistant also has **Show only the icon** (`"iconOnly": true` in config.json, off by default): the apps bar and the assistants switcher then show just its icon, with a badge count beside it where there is one, and the name stays in the tooltip and for VoiceOver. It is a per-item setting, so icon-only and named items can sit side by side.

    { "id": "gemini", "name": "Gemini", "symbol": "sparkles", "url": "https://gemini.google.com/", "iconOnly": true }

config.json can also point the store at another repository:

    "store": { "repository": "kcontreras-csm/satellite-extensions", "branch": null, "directory": null }

Set `SATELLITE_HOME=/some/dir` to use a different data folder.

## Keyboard shortcuts

Every command is in the menus with its shortcut, and **Settings > Shortcuts** lists all of them: click one, press the keys you want (Delete removes it, Esc cancels), or reset it to the default. A shortcut needs `Cmd` or `Ctrl`, and two commands never share one; standard macOS shortcuts (`Cmd+Q`, `Cmd+C`...) are shown but locked. Your choices are saved per command.

| | |
|---|---|
| **Paste without formatting** | `Opt+Shift+Cmd+V` (Edit > Paste and Match Style) pastes only the text, without fonts, colors or links, in pages and text fields. `Shift+Cmd+V` is left to the page, since many web apps use it for their own plain paste; to have Satellite take it instead, assign it to Paste and Match Style in Settings > Shortcuts |
| **Find in page** | `Cmd+F` opens the find bar (starting with the selected text); `Cmd+G` / `Shift+Cmd+G` step to the next / previous match, `Return` / `Shift+Return` do the same in the bar, `Esc` closes it and leaves the match selected. See below for regular expressions |
| **Zoom** | `Cmd+=` (or `Cmd++`) in, `Cmd+-` out, `Cmd+0` actual size; remembered per website |
| **Navigation** | `Cmd+[` back, `Cmd+]` forward, `Cmd+R` reload, `Shift+Cmd+R` reload without cache, `Cmd+.` stop, `Shift+Cmd+H` start page of the app in front |
| **Tabs and apps** | `Shift+Cmd+[` / `]` previous / next tab, `Cmd+W` close tab, `Cmd+1..9` apps, `Opt+Cmd+1..9` assistants, `Opt+Cmd+0` toggle assistants |
| **Page** | `Shift+Cmd+E` send to the assistant, `Cmd+P` print, `Shift+Cmd+L` copy link, `Shift+Cmd+O` open in your default browser, `Shift+Cmd+C` / `S` copy / save page for AI |
| **Links** | **File > Copy Link** (`Shift+Cmd+L`) copies the address of the page in front: the app's current tab, or the assistant you're in. **Copy Link with Title** (no shortcut until you give it one) copies it with the page's title: rich editors such as Slack, Docs and Mail paste the title, linked; plain text gets "title — address". Right-click a tab, or an app in the left rail, for the same two plus **Open in Default Browser** for that tab (or the tab the app shows), and **Close Tab** on tabs that can close |

### Find with regular expressions

The find bar highlights every match on the page and counts them ("3 of 17"), in the page and in its frames (iframes), and reaches into shadow DOM, so it works on Lightning pages. It searches the text as it is shown: hidden elements are skipped, runs of spaces count as one, and a match can run across tags like `Hello <b>wor</b>ld`. Three switches sit under the field (they are remembered, and also in the Edit menu):

| | | |
|---|---|---|
| `.*` | Use Regular Expression (`Opt+Cmd+R`) | JavaScript syntax. The field turns red and says what is wrong while the pattern is invalid. |
| `Aa` | Match Case (`Opt+Cmd+C`) | |
| `ab` | Match Whole Word (`Opt+Cmd+W`) | Also applies to a pattern. |

Without the regex switch what you type is plain text, so `(` or `.` just match themselves and a space matches any run of white space, including the break between two blocks. With it, `^` and `$` match at the start and end of a block (a paragraph, a table cell), `.` stays inside a block while `\s` can cross from one block to the next (`Case Number\s+\d+` finds a label and the value next to it), and `\p{L}`-style classes work. The `...` button copies every match (one per line) to the clipboard. At most 10,000 matches are counted, and a pattern that backtracks badly, like `(a+)+$`, can make the page unresponsive until it finishes, as in any browser.

Extensions can add their own with `satellite.shortcuts` (see below). They show up under an **Extensions** menu and in Settings > Shortcuts, and they never take a shortcut that is already in use.

## Command palette and Satellite shell

**View > Command Palette** (`Shift+Cmd+P`) finds any command by typing part of its name, Satellite's own and the ones extensions add, and runs it with Return. Extensions' commands come first, with the extension's name beside them, so typing an extension's name lists what it offers.

**Shell** in the apps bar (above Groups), **View > Show Satellite Shell** (`Ctrl+\``), or "shell" in the palette opens a JavaScript prompt docked under the page, like the shell panel of MongoDB Compass; drag the divider to resize it, and the same button or command (or `Esc` in the prompt) hides it. **Settings > General > Show the Satellite Shell button** removes the button from the apps bar; the menu, palette and shortcut still open it. It runs in a page of its own with no sign-ins, and reaches Satellite through `sat`:

| | |
|---|---|
| `sat.commands()` | The commands extensions expose, with their arguments |
| `await sat.run('orgcs-remote/omni-set', { status: 'Break' })` | Runs one, with arguments (as you, like the palette) |
| `await sat.pages()` | The pages open in Satellite, with ids |
| `await sat.page('orgcs').read()` | A page (by id, or an app's name; the page in front when left out) as Markdown, as agents read it; `.read('Get Records')` for one part |
| `await sat.page().eval('document.title')` | Runs code in the page in front: its DOM, in an isolated world (not the page's own variables), as an extension's script runs |
| `await sat.soql('SELECT Id, CaseNumber FROM Case LIMIT 5')` | Read-only SOQL as you, against the org in front (or OrgCS); `sat.soql(query, 'bt1')` names another |
| `await sat.app.commands()`, `sat.app.run('nav.reload')` | Satellite's own commands, by id |

`await` works at the prompt, the last result is in `_`, arrays of records show as tables, `↑`/`↓` go through history (kept across launches), `Tab` completes (command ids too, inside `sat.run('`), `Shift+Return` adds a line, and `clear` empties the log. `sat.help()` lists all of it. Nothing asks for permission, because only you type here; it's the same reach Satellite's agents have once you allow them, without the prompts.

## Tab groups

A tab group keeps pages from any apps or addresses together under a name and a color — a case's OrgCS record, its Splunk search and a doc, say. Groups belong to Satellite, not to one app, and are saved in config.json (`"groups"`), so they're still there after a relaunch whether or not they were open.

**Groups** in the rail (above Settings) shows every group in the main window: its color, name and pages, and whether it's **Loaded** (green), partly loaded ("2 of 3 loaded", orange) or **Not loaded**. For each:

- **Load** opens its pages in the background, without switching to them, so they're ready when you look, and an agent can read them through the MCP server (below) without you ever opening the group. **Unload** closes them; the group stays.
- **Open** shows the group in the main window like an app, loading it first if needed: its pages are tabs, behind a chip with the group's name (click the chip to go back to the list). The address bar shows each page's address, read-only.
- The **•••** menu (or right-click) adds an app's page or an address, renames, recolors, or deletes the group. Expand a group (the arrow) to see its pages, each marked loaded or not, with a button to take it out.

**New Group** (top right) makes one **From App** (that app's page), **From Address…**, or empty. Right-click any app's tab, an app in the rail, or the address bar and choose **Add to Group** to copy the page it shows into a group, or into a new one; the page stays in its app.

Closing one of a group's tabs only closes it for now — the page stays in the group, and **Load** reopens it; **Remove from Group** (right-click the tab) takes it out. Closing a group's last tab unloads the group. A link one of its pages opens in a new tab becomes a tab of the group for the session but isn't saved unless you right-click it and choose **Keep in Group**. Pages are saved at the address they were added with, not wherever you navigate them to, since sign-in redirects can put tokens in an address.

**Importing from Chrome.** The Groups view's **Import from Chrome…** scans Chrome's own session files on disk for URLs that look like open tabs, lets you check off which ones to bring in, and saves the checked ones as a new group ("From Chrome"), not loaded until you Load or Open it. This is best-effort, not exact: Chrome's session format is internal, undocumented and unversioned for outside tools, so the scan reads raw bytes for recognizable `http(s)://` strings rather than parsing it structurally. That means it can surface pages you've since navigated away from (a tab's history, not just what's currently open), and it never recovers Chrome's own tab groups — Chrome doesn't expose group names or colors here at all, only Chrome itself knows them. Review the list before importing; nothing is opened until you do.

## Apps bar position

Your apps (with **Groups** and **Settings**) are a rail down the left side of the window by default. **Settings > General > Apps bar** switches between **Left** and **Top**, and takes effect at once. On top, the rail folds away and a slim bar under the toolbar lists the apps, each with its icon and name, from the leading edge; Groups and Settings sit at the trailing end. Badges, the right-click menu, tooltips and `Cmd+1..9` work the same in both, and the address bar stays centered. With many apps in a narrow window the top bar overflows rather than scrolling, so use the left rail if you have more than fit.

## Address bar

The toolbar shows a Safari-like address field for the page in front (the app's current tab, not whatever the assistants panel shows), centered over the page and sized to fit between the buttons on either side; the window title is hidden to make room, as in Safari (the rail shows which app is in front). By default it's read-only: click it to select the whole address, then `Cmd+C` to copy, same as Safari's. It can't be typed into — Satellite's apps are configured destinations, not a general browser — unless the app in front allows it: turn on **Allow editing the address bar** when you edit that app in **Settings > Apps** (`"editableAddress": true` in config.json; off by default). While that app is in front, type an address and press Return to go there, or Esc to back out without navigating; switching to an app without it makes the bar read-only again. The field always reflects the real page, including while you're mid-edit elsewhere — it won't get overwritten until you commit or cancel.

The toolbar's **+** button opens a new, blank tab in the app shown now (there was previously no way to open one by hand — only a page's own links and `window.open` could). Since a blank tab has nowhere to go yet, the address field becomes editable just for that one address, even in an app that doesn't allow editing it; type a destination and press Return, and it locks again afterward for such an app.

## Terminal

An assistant can be a terminal instead of a web page: a native one ([SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)) in the right panel, so a command-line agent such as Claude Code runs next to your work with its full-screen interface, colors and mouse support. It starts with the other assistants and keeps running while you switch between them. The default **Claude** assistant is one of these: it runs `claude` (Claude Code) in a dedicated `~/AI` folder that Satellite creates, so Claude Code only asks to trust that one folder once instead of wherever a shell happened to open, with two characters of padding around the text. **Settings > Apps > Add > New Terminal...** adds one; leave **Command** empty for your login shell, or give one to run (`claude`), and optionally a folder to **Start in**. In config.json:

    { "id": "terminal", "name": "Terminal", "symbol": "terminal", "terminal": {} }
    { "id": "claude-code", "name": "Claude Code", "symbol": "sparkle", "terminal": { "command": "claude", "directory": "~/dot", "theme": "Dracula", "padding": 1.5 } }

**Padding** puts room around the text, counted in characters (the width of one, in the terminal's font): 0 (the default) to 10, in halves, set with **Padding** when you edit the terminal in Settings > Apps, or `"padding"` in config.json. It is filled with the terminal's background, grows and shrinks with the text size (`Cmd+=` / `Cmd+-`), and a click in it goes to the terminal.

**Themes.** Right-click in a terminal and choose **Theme > Choose Theme...** (or **View > Terminal Theme...**, which also works while a program in the terminal takes the mouse for itself) to pick one of 1,251 color themes from [Gogh](https://github.com/Gogh-Co/Gogh): search by name, filter dark or light, and each one shows in the terminal as you select it. Whatever is shown when the list closes is kept for that terminal (`"theme"` in config.json); **Revert** goes back to the one it had. The same list is under **Theme > Choose...** when you edit the terminal in **Settings > Apps**; there the theme is part of the form, so it applies when you save and Cancel leaves it as it was. **System**, the default, uses the system's text colors and follows light and dark mode. The themes are part of Satellite, so nothing is downloaded: `scripts/update-gogh-themes.py <commit>` regenerates them from a given Gogh commit, for review like any other change.

It always starts through your login shell, interactive, so your PATH and profile apply (an app opened from the Dock otherwise gets a bare PATH, where `claude` and Homebrew tools aren't found); after a command exits, the shell stays open. When the session ends, press Return to start a new one. While it has focus it keeps every key without `Cmd` (Ctrl+R, Ctrl+A... belong to the program in it); `Cmd+C`, `Cmd+V` and `Cmd+A` copy, paste and select, `Cmd+=` / `Cmd+-` / `Cmd+0` change its text size, and page commands such as Reload and Find don't reach past it to the app page.

**Send to Assistant** and **Ask About This** work with it: the selection (or page) is pasted at the prompt and Return is not pressed. Satellite only pastes there when the program running has turned on bracketed paste (zsh and Claude Code do), so the text arrives as text; otherwise each line break would act as Return and run the lines as commands, so it goes to the clipboard instead. Nothing on a web page or in an extension can read from or type into a terminal: only config.json and Settings make one, extensions can't add one or change what it runs (like any built-in item they can only rename, hide or badge it), and there is no bridge from pages to it. Case data sent into a terminal that runs an AI tool goes to that tool, so the same rules apply as for the other assistants.

**Run Claude Skill on This.** With text selected on a page, right-click > **Run Claude Skill on This** lists the skills you have installed (the folders of `~/.claude/skills` that have a `SKILL.md`; the first 30, with each one's description as a tooltip). Choosing one puts `/<skill> <the selection>` at the prompt of the Claude terminal in the side panel, so a case number you select can go straight to `/case-first-contact` without copying it and typing the command. The selection goes on one line, Return is not pressed, and it asks first, like Send to Assistant, unless the assistant is trusted. It needs a terminal assistant (the one in front if it runs `claude`, else the first one that does); the menu doesn't show without one.

**Letting an agent read and act on a page.** Satellite always runs a small local MCP (Model Context Protocol) server, so a command-line agent in a terminal — Claude Code, say — can read any page open in Satellite, and optionally click and type on the one in front, instead of you using Send to Assistant each time. It's on whenever Satellite is running; there's nothing to turn on. Six tools:

- `list_open_pages` — every page open in Satellite: each tab of each app (in rail order), each tab group (with whether it's loaded, and its tabs if so), and the web assistants, each page with a short id, its title and address, and which one is shown now. Apps you haven't opened yet are listed as not opened; listing or reading never loads them.
- `read_page` — reads any of those pages by its id: a background tab, another app's tab, or a web assistant, without switching to it (background pages keep running, so they read the same as the one in front). It returns the page as Markdown, laid out for an agent: its visible controls first, in the order they're shown (hidden ones, like other console tabs, after), each with the shortest selector that finds it and a link's address; then its visible text, a table row per line with the cells separated by `|`, so a list view reads as one line per record however large it is; then its HTML, in as much detail as fits.
- `read_active_page` — the same for the page shown now, whose selectors the two tools below act on; pass `app` for another app's current tab.
- `read_tab_group` — the same, for every page of a tab group at once (see Tab groups, above), so an agent can search across related pages. The group has to be loaded; `list_open_pages` lists every group with whether it is, and an agent asking for one that isn't is told to have you press **Load**.
- `click_element` / `type_text` — click an element, or replace a field's content and optionally press Enter, by a selector from `read_active_page`. A click on something that isn't itself a control, like a table cell, clicks the link or button inside it, and the answer says whether the page went somewhere (its new title and address) or stayed put. Typing goes into the field a component hands focus to (as Lightning's inputs do), and Enter arrives as a page's own key handlers expect it. They work inside iframes too, other sites' included (a Visualforce page on a Salesforce one, say): a frame's controls are listed under it with selectors that start `frame:0 >> ` (`frame:0.1 >> ` for a frame inside it), and a click that navigates only the frame says where the frame went. Always the app shown now — unlike reading, acting on a page always needs you looking at it, so these don't take `app`.

Reading (`list_open_pages`, `read_page`, `read_active_page`, `read_tab_group`) and writing (`click_element`, `type_text`) are confirmed separately — allowing one never allows the other. The first time a given terminal's agent calls either kind, Satellite asks you to allow or deny it, with "Don't ask again for \<name\>": for reading, the same reasoning as sending a page to an assistant (pages can hold customer data, and not every agent is approved for it), and it says plainly that the agent can read every open page, not only the one in front; for writing, a stronger one: allowed, an agent can click and type anywhere on the page in front, and with "Don't ask again", on whatever page is in front from then on, in any app, which can submit forms and change data, including in Salesforce. Allowing is remembered per terminal entry; add a new terminal (so it needs its own allow) rather than reusing one that's already trusted if you want to keep agents apart. If an agent asks while Satellite's window is closed, the window opens with the question (and the Dock icon bounces if another app is in front), so a request is never left waiting where no one can see it.

Answers are sized to fit what Claude Code keeps of a tool's output by default (25,000 tokens, about 100,000 characters; it silently cuts the rest): a large page comes in less detail rather than cut off partway, and a tab group's pages share one answer's room evenly. How much page text agents get is its own setting, **Settings > General > Page text for agents**: all text by default, so an agent can search what pages say (tokens in links are still hidden). Interface labels only, or no text, are there too; the agent's answers then say text was left out and where you can change it. Copy Page for AI and Send to Assistant keep their own setting (Page text in snapshots, interface labels only by default). An approval to read is tied to what reading shares: when that grew to all text by default, agents approved before were asked once more.

To connect Claude Code to it, use **Satellite > Install MCP Server**: **Copy Claude Code Command** copies a command to run in a terminal, and **Copy JSON Config** copies the same thing for a `.mcp.json` file (or any MCP client whose config takes that shape). Both point at the Satellite you're running, by its full path — the installed app, or `.build/debug/Satellite` when run with `swift run` — and look like this:

    claude mcp add --scope user satellite -- '/Applications/Satellite.app/Contents/MacOS/Satellite' --mcp-stdio

    { "mcpServers": { "satellite": { "args": ["--mcp-stdio"], "command": "/Applications/Satellite.app/Contents/MacOS/Satellite", "type": "stdio" } } }

The command uses `--scope user`, so Satellite is there in every Claude Code session, whichever folder a terminal starts in (the default, `local`, is only the folder it's run in).

`--mcp-stdio` only works while Satellite itself is running (it relays to it over a Unix socket at `~/Library/Application Support/Satellite/mcp.sock`). Inside a Satellite terminal, it knows which terminal entry is asking (Satellite sets `SATELLITE_MCP_PANE_ID` for whatever runs there), so the allow/deny above is asked, and remembered, per terminal entry. Run anywhere else, it's "a command-line agent", and one approval covers every agent started outside Satellite.

`scripts/test-terminal.sh` checks all of this against your real login shell (without touching your clipboard). SwiftTerm's license is in `THIRD_PARTY_NOTICES.md`, which the bundled app includes.

## Security keys

Sites that ask for a hardware security key (FIDO2 / WebAuthn, such as a YubiKey) work for both sign-in and registration, including PIN entry and older U2F-only keys. Satellite talks to USB keys itself, with its own prompt (embedded Chromium has none). Touch ID, iCloud Keychain and phone passkeys aren't available, and keys are used over USB only. **Settings > General** shows the keys it detects.

## Releases and updates

    scripts/release.sh 1.2.0

Run from a clean `main`, this pushes the tag `v1.2.0`. The **Release** workflow builds the app with that version and publishes a GitHub Release containing `Satellite-1.2.0.zip` and `appcast.json`.

The installed app reads `https://github.com/kcontreras-csm/satellite/releases/latest/download/appcast.json` after launch and every 24 hours (switch off under **Settings > General**), and from **Satellite > Check for Updates...**. If there is a newer version it offers to install: it downloads the zip, verifies the checksum, bundle identifier and signature, replaces itself and relaunches. Only an installed app updates itself, never a `swift run` build. Builds are ad-hoc signed, so macOS may ask again for camera, microphone or Keychain access after an update.

## Extensions

The [store repository](https://github.com/kcontreras-csm/satellite-extensions) lists extensions in an `extensions.json` that a GitHub Action regenerates from its folders. **Settings > Store** shows each one's author, permissions, pages and dependencies before you install it; dependencies install first, and installs are validated before they replace anything. See its `EXTENSIONS.md` for publishing and the full manifest reference. To try extensions from a local folder: `SATELLITE_STORE_DIR=../satellite-extensions swift run`.

**Installing from GitHub.** An extension that isn't in the store can be installed straight from a public github.com repository: **Install from GitHub...** in Settings > Extensions or Settings > Store. Paste a link to a repository, a folder in one (`https://github.com/owner/name/tree/main/my-extension`), a file in that folder, a release or a commit, or type `owner/name`, `owner/name/folder` or `owner/name/folder@branch`. Satellite reads which commit the branch or tag points at (from the refs git itself publishes, not the rate-limited GitHub API) and pins everything to it, so what you review is exactly what is installed even if someone pushes in between. A folder with a `manifest.json` is one extension; a folder with an `extensions.json` is a collection laid out like the store, and you pick one. Libraries an extension needs come from the same repository at the same commit (its collection's `extensions.json`, or a sibling folder named after the dependency), else from the store. The review shows the same permissions and pages as the store, where each piece comes from, and a warning that the code wasn't vetted; Install stays disabled until you confirm you've reviewed it or trust its source. The id is the manifest's `id`, or else the folder (or repository) name in lowercase. These extensions are tagged **GitHub**, record the repository, folder, commit and the branch you asked for, and get **Check for Update**, which looks that branch up again; the store never offers to replace them silently. Private repositories and GitHub Enterprise aren't supported. `scripts/test-github-install.sh` checks all of this against a local stand-in for GitHub.

To write an extension with an AI, open the page you want to change and use **View > Copy Page for AI** (`Shift+Cmd+C`, or the toolbar button; **Save Page for AI...** writes a file). The snapshot holds the page's HTML including shadow DOM and every frame, a list of clickable elements with selectors, the page's custom JavaScript globals, and a short guide to Satellite's extension format, so you can paste it into an AI together with what you want built. Pages often contain customer data, so by default only interface labels are kept and tokens in links are hidden; change this under **Settings > General**, and check the result before you share it.

**Sending to an assistant.** **View > Send to Assistant** (`Shift+Cmd+E`, also in the toolbar's Page for AI menu) puts the selected text, or the whole page when nothing is selected, into the message box of the assistant shown in the side panel. Right-clicking selected text offers **Ask Claude About This** (or whichever assistant is in the panel, with the others under **Ask Another Assistant**). Satellite never presses send: you read what it added and press Return. A selection goes in quoted, with the page's title and address; a page goes in as a snapshot written for an assistant (no extension guide), using the same text setting as Copy Page for AI, so by default only interface labels are kept. Satellite asks before sending to an assistant until you tick **Don't ask again** (or allow it under **Settings > General**), because pages can hold customer data and not every assistant is approved for it. If it can't find the assistant's message box (signed out, or the site changed), the text goes to the clipboard and Satellite says so.

**Developing an extension** is built in. **Settings > Extensions > New Extension...** creates a working project from a template (change a page, add a sidebar link, or restyle a page), can fill in the pages from the one you are looking at, and opens the folder in VS Code (or Cursor, Zed and others; pick one under Settings > General). The project comes with type definitions for the `satellite` API and a schema for `manifest.json`, so the editor autocompletes both. From then on:

- **Hot reload:** saving a file reloads the extension and the open pages it runs on (extensions installed from the store never reload your pages). Switch it off at the bottom of the Extensions tab.
- **Logs:** the list icon on each extension shows its `console.log` output and errors (the icon turns into a red warning when there are new errors), so there is no need to open a web inspector.
- **Your own folders:** **Folders...** adds a folder (say, a git repository of extensions) that Satellite loads extensions from alongside its own.

An extension is a folder with a `manifest.json` (and its scripts), in `~/Library/Application Support/Satellite/Extensions/` or installed from the store:

    {
      "name": "My Extension", "version": "1.0.0", "author": "Your Name", "description": "What it does",
      "matches": ["*://*.force.com/*"], "js": ["content.js"],
      "permissions": ["storage"],
      "settings": [{ "key": "label", "type": "string", "title": "Label", "default": "Queue" }]
    }

Scripts run in an isolated world with top-level `await` and a `satellite` API. Each call needs its permission in the manifest (`settings` needs none). A `"background"` script runs at startup with no page open, and `"type": "library"` extensions are loaded by others with `require('<id>')`. `"web_root": "<folder>"` serves that folder of the extension as web pages at `satellite-ext://<id>/` (its `index.html` by default), so a sidebar item the extension adds can open a web app it ships, WebAssembly included, with no server. Only that folder is served, only to the extension's own pages (websites and other extensions get 403), and only while the extension is enabled; the pages are a secure context with their own IndexedDB and localStorage but no `satellite` API. It works from development folders only for now: the store installs just the files a manifest lists. `scripts/test-webroot.sh` checks it.

    satellite.storage.get / set / remove            // "storage"
    satellite.notify(title, body)                   // "notifications" (bundled app only)
    satellite.openExternal(url)                     // "open-external"
    satellite.salesforce.query(soql)                // "salesforce": read-only SOQL as you, in the page's org

    satellite.relay                                 // "relay": Satellite's shared online relay (Satella)
      .identity() .subscribe(channel) .send(channel, text) .onMessage(({ channel, sender, text }) => {})
    satellite.relay.rooms                           // "relay-rooms": asks once per room group
      .join(group, room) .leave(group, room) .send(group, room, text, to?) .members(group, room)
      .onMessage(({ group, room, sender, text, direct }) => {}) .onJoin(({ group, room, member }) => {}) .onLeave(...)
    satellite.relay.stores.channel / .player        // "relay-stores": asks once per store
      .get(channel, key, { scope, player }?) .set(channel, key, value, { scope }?) .remove(channel, key, { scope }?)
    satellite.relay.notifications                   // "relay-notifications": pushed by the relay
      .subscribe() .unsubscribe() .onNotification(({ prefix, message, suffix, duration }) => {})

    satellite.ui.apps / satellite.ui.assistants     // "ui": the left rail and the right panel
      .list() .add({ id, name, url, symbol, badge, index }) .update(id, patch) .remove(id) .select(id)

    satellite.shortcuts                             // "shortcuts": keyboard shortcuts and menu commands
      .register({ id, title, shortcut: 'Cmd+Shift+K' }, handler) .unregister(id) .list() .onTrigger(callback)

    satellite.settings.get / getAll / set / register / onChange

    satellite.appearance.app / .page / .onChange(callback)   // light or dark (no permission needed)

`shortcuts.register` adds a command (up to 12 per extension) to the Extensions menu and to Settings > Shortcuts, and resolves with `{ id, title, shortcut, requested, conflict, customized }`: `shortcut` is what it has now and is `null` when another command already has the one it asked for (`conflict` names that command) or the user removed it. Registering again with the same id updates it and keeps the user's choice. When the shortcut is pressed the handler runs in the page in front (if the extension runs on it) and in the extension's background script, so register from the script that should react. `ui` can add up to 8 items per list and change built-in ones (hide, rename, badge). Those changes last only while the extension is on. `settings` are declared in the manifest, shown under the slider icon in **Settings > Extensions**, and typed as `string`, `number`, `boolean` or `choice`. Toggling an extension takes effect on the next page load. `appearance.app` is `'light'` or `'dark'`: Satellite's appearance (**Settings > General > Appearance**: System, Light or Dark), which pages also see as `prefers-color-scheme`, so `@media (prefers-color-scheme: dark)` in an extension's CSS follows it too. `appearance.page` is how the page itself looks, which can differ: claude.ai and Slack have their own theme setting, and a site without a dark mode, like Salesforce, stays light in a dark Satellite. It is read from the page's background and declared color scheme, so UI an extension adds to a page should follow `page`. `onChange` is called with `{ app, page }` whenever either changes. `salesforce.query(soql)` resolves with the REST API's `{ totalSize, done, records }` for the org of the page (`orgcs.lightning.force.com` queries `orgcs.my.salesforce.com`), signed in with your Salesforce session inside Satellite; the session itself never reaches the page, and only read-only queries are offered. `relay` gives an extension a live pub/sub channel on Satella, Satellite's shared relay (the same one device management uses): `subscribe(channel)` to start receiving, `onMessage` for each message on a subscribed channel, and `send(channel, text)` to broadcast. Satellite holds the connection natively and gives the extension its own stable sender key — `identity()` returns it so the extension can recognize its own messages — so there is no socket in the page (the page's content-security policy can't block it) and no key for the extension to manage. Channels are 1–128 characters of letters, digits, `.`, `_` or `-`, and messages up to 100 KB of text; the relay is a third-party online service that carries whatever an extension sends, so it needs the `relay` permission and belongs in a review. (The Astroverse chat extension uses it.) The same connection and identity also reach Satella's rooms, stores and notifications, each behind its own permission. `relay.rooms` (`relay-rooms`) joins a room in a group (`join(group, room)` resolves with the other members' keys), sends to everyone else there or to one member (`send(group, room, text, to)`, up to 64 KB and 60 a second), and reports `onMessage`, `onJoin` and `onLeave`; after a reconnect everyone leaves and whoever is still there joins again. `relay.stores` (`relay-stores`) keeps small text values (1 byte to 4 KB) on the relay: `stores.channel` is one value per channel and key shared by everyone on it, and `stores.player` is the extension's own, `private` or `public`; Satellite signs every write with the extension's key, which never reaches JavaScript, and `get` resolves to `null` when there is no value. `relay.notifications` (`relay-notifications`) passes on the notifications the relay itself pushes, as `{ prefix, message, suffix, duration }`. `relay.identity()` works with any of the four relay permissions and returns only the public key. Satellite asks you the first time an extension uses each room group or store, naming the extension, and remembers Allow until it is uninstalled (Don't Allow lasts until Satellite quits). Names starting with `satadm` belong to device management and are refused. `scripts/test-relay.sh` checks this offline.

## Claude Code skills

**Settings > Skills** is a store for [Claude Code skills](https://docs.claude.com/en/docs/claude-code/skills), built like the extension store. It reads a `skills.json` from a GitHub repository (default `kcontreras-csm/claude-skills`; change it with `"skillsStore": { "repository": "owner/name", "branch": "...", "directory": "..." }` in config.json) that lists each skill — its id, name, description, version and files with their git blob SHA. Installing downloads the files, verifies them against those SHAs, and swaps the skill into `~/.claude/skills/<id>` in one move, where Claude Code picks it up. Each installed skill records where it came from (`.satellite-skill.json`), so the tab shows **Update** when the repository has a newer version and **Remove** to delete it; skills you installed by other means are listed separately and can also be removed. A skill is a folder with a `SKILL.md` (its name and description in YAML frontmatter) plus any files it references. Like installing an extension from GitHub, this brings in code from a repository, so treat the source as you would any other. `scripts/test-skills.sh` covers listing, install, verification, update and removal.

The repository publishes `skills.json` the same way the extension store publishes `extensions.json`:

    { "skills": [ { "id": "case-triage", "name": "Case Triage", "description": "…", "version": "1.0.0",
                    "files": [ { "path": "SKILL.md", "sha": "<git blob sha>", "size": 1234 } ] } ] }

## Managing a team's installs

A team that runs Satellite on several Macs can manage them with [`tools/satellite-admin`](tools/satellite-admin/README.md), a small Node console. It takes inventory, removes or blocks extensions, pins versions, locks a few settings, and can block the local MCP server (`mcp off`, so no agent can read or act on pages through it — `read` allows reading only), across devices. Management is **mandatory for the build the team ships**: the admin bakes an enrollment profile into Satellite (`satellite-admin profile --out management.profile`, then `MANAGEMENT_PROFILE=management.profile scripts/bundle.sh`), and every copy of that build enrolls with the admin on first launch, with no user action — and re-enrols from the baked-in profile if the local state file is ever deleted. A build with no profile is an ordinary, unmanaged Satellite (and can still be enrolled by hand with `Satellite --enroll <token>` for testing). The admin can drive all of this from the command line or from a local web dashboard that `satellite-admin serve` prints a URL for (localhost only, key-protected). **Settings > Management** shows the managed device exactly what the policy does — which extensions are blocked or pinned, and which settings are locked (locked settings are greyed out in **Settings > General**) — but offers no way to turn it off. A blocked extension is removed and can't be reinstalled from the store, GitHub or a development folder.

The admin can also **send a device commands**, queued until it's online: any command its extensions expose (with arguments, e.g. `orgcs-remote/omni-set` `status=Offline`), uninstall/disable/enable an extension, or an app action (reload pages, check for updates, show a message, open a page). From the dashboard (**Send command…** on a device, or **Send to all devices…**) or `satellite-admin send …`; the device's **Commands** list in the dashboard (and `satellite-admin tasks`) shows each one waiting, sent, then done or failed with what the device answered. `serve` delivers a device's open tasks the moment it checks in (a heartbeat is enough, so within a minute of Satellite opening) and retries unanswered ones every 30 seconds; the device runs each task once however often it arrives (it keeps a log of task ids for 30 days) and answers a repeat with the first result. A task never delivered expires after 7 days (`--expires`), and a waiting one can be cancelled. Every action the admin sends — those tasks, every policy change (one entry per affected device, done when the device reports applying it), enrolling — is listed per device and in the dashboard's **Activity** list (and `satellite-admin tasks`, `--pending` for what's unconfirmed), as waiting, sent, done, failed or expired. Tasks run without asking the user; Settings > Management says the administrator can do this. Devices older than Satellite 3.2 don't take tasks: the dashboard says so, and their extension buttons still use the old one-off command.

The admin and devices talk over [Satella](tools/satellite-admin/satella.js), the relay the Astroverse extension also uses. Channels are public, so every message is signed (Ed25519) and encrypted to one recipient (X25519 → HKDF-SHA256 → AES-256-GCM); the relay sees only ciphertext. A device trusts only the admin whose profile it carries, applies each policy once, and ignores any policy not newer than the one it has — a replayed old policy can't weaken it. The protocol is implemented once in JavaScript (`tools/satellite-admin/protocol.cjs`) and once in Swift (`Sources/Satellite/ManagementProtocol.swift`); `scripts/test-management.sh` runs both, checks a Swift-sealed message opens in JavaScript, and enrolls a simulated device over the real relay. Management carries only device and extension metadata and the policy — never page or case data. It is not MDM or tamper-proof: someone who rebuilds Satellite from source without the profile isn't bound by it, so treat it as a control over the build you distribute, not an OS-level lock. The relay is a third-party service and hasn't been through a governance review; keep that in mind before shipping a managed build to work machines.
