import AppKit

/// The Satellite shell: a JavaScript prompt docked under the page (View > Satellite Shell, Ctrl+`, or the command
/// palette), like the shell panel of MongoDB Compass. It runs in a web view of its own with a throwaway profile
/// (no sign-ins, no pages), and reaches Satellite only through `sat`:
///
///     sat.help()                                   what's here
///     sat.commands()                               extension commands, with their arguments
///     await sat.run('orgcs-remote/omni-set', { status: 'Break' })
///     sat.pages()                                  open pages, with ids
///     await sat.page('orgcs').read()               a page as Markdown (what agents get)
///     await sat.page('orgcs').eval('document.title')
///     await sat.soql('SELECT Id, CaseNumber FROM Case LIMIT 5')
///     sat.app.commands() / sat.app.run('nav.reload')
///
/// Only the user types here, so nothing asks for permission; what reaches Salesforce is read-only SOQL as the user,
/// and code run in a page runs in an isolated world of its own, as an extension's does.
@MainActor
final class SatelliteShell: NSObject, ScriptMessageHandlerWithReply {
    static let shared = SatelliteShell()
    nonisolated static let world = ContentWorld.world(name: "satellite.shell")
    nonisolated static let handlerName = "satelliteShell"
    /// The isolated world code typed for a page runs in: the page's DOM, none of its scripts' variables.
    nonisolated static let pageWorld = ContentWorld.world(name: "satellite.shell.page")

    /// The main window, for its pages and app commands.
    weak var mainController: MainWindowController?
    /// Esc in the prompt, with nothing to dismiss.
    var onClose: (() -> Void)?
    nonisolated static let historyKey = "shellHistory"

    private let controller = UserContentController()
    private(set) lazy var webView: WebView = {
        controller.addScriptMessageHandler(self, contentWorld: Self.world, name: Self.handlerName)
        controller.addUserScript(UserScript(source: Self.bootstrap, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: Self.world))
        controller.addUserScript(UserScript(source: Self.ui, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: Self.world))
        let view = WebView(userContentController: controller, ephemeral: true)
        view.loadHTMLString(Self.page, baseURL: URL(string: "https://shell.satellite.invalid/"))
        return view
    }()

    /// Puts the keyboard in the prompt.
    func focus() {
        webView.window?.makeFirstResponder(webView)
        webView.evaluateJavaScript("document.getElementById('input') && document.getElementById('input').focus()", in: nil, in: Self.world)
    }

    // MARK: Native side of `sat`

    nonisolated func userContentController(_ userContentController: UserContentController, didReceive message: ScriptMessage,
                                           replyHandler: @escaping (Any?, String?) -> Void) {
        // Only the shell's own document, in its own world, may call this.
        guard message.world == Self.world, message.frameInfo.isMainFrame,
              message.frameInfo.securityOrigin.host == "shell.satellite.invalid" else {
            return replyHandler(nil, "Not allowed")
        }
        let body = message.body as? [String: Any] ?? [:]
        let method = body["method"] as? String ?? ""
        let params = body["params"] as? [String: Any] ?? [:]
        Task { @MainActor in
            do { replyHandler(try await self.handle(method, params) ?? NSNull(), nil) }
            catch { replyHandler(nil, error.localizedDescription) }
        }
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private func handle(_ method: String, _ params: [String: Any]) async throws -> Any? {
        switch method {
        case "commands":
            return ExtensionCommands.shared.commands.map(ExtensionCommands.shared.describe)
        case "history":
            return UserDefaults.standard.stringArray(forKey: Self.historyKey) ?? []
        case "remember":
            guard let line = params["line"] as? String, !line.isEmpty, line.count <= 4_000 else { return nil }
            var lines = UserDefaults.standard.stringArray(forKey: Self.historyKey) ?? []
            if lines.last != line { lines.append(line) }
            UserDefaults.standard.set(Array(lines.suffix(200)), forKey: Self.historyKey)
            return nil
        case "close":
            onClose?()
            return nil
        case "run":
            let id = params["id"] as? String ?? ""
            return try await ExtensionCommands.shared.run(id, arguments: params["args"] as? [String: Any] ?? [:], caller: .person)
        case "pages":
            return pages().map(describe)
        case "read":
            let pane = try page(params["page"])
            var options = PageSnapshot.Options(forAssistant: true)
            options.text = .full
            options.forAgent = true
            if let within = params["within"] as? String, !within.isEmpty { options.within = within }
            return try await PageSnapshot.capture(pane.webView, options: options)
        case "eval":
            let pane = try page(params["page"])
            let code = params["code"] as? String ?? ""
            // As the body of an async function, so `await` works; a bare expression is returned, statements must say `return`.
            let body = Self.isExpression(code) ? "return (\(code)\n)" : code
            return try await pane.webView.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: Self.pageWorld)
        case "soql":
            let soql = (params["soql"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard soql.lowercased().hasPrefix("select ") else { throw Failure("sat.soql takes a SELECT query (it is read-only).") }
            let host = try salesforceHost(params["org"] as? String)
            let text = try await SalesforceAPI.query(soql, pageHost: host)
            return try JSONSerialization.jsonObject(with: Data(text.utf8))
        case "appCommands":
            return ShortcutRegistry.shared.commands.filter { $0.owner == nil && !$0.isFixed }.map { command -> [String: Any] in
                ["id": command.id, "title": command.title, "group": command.group,
                 "shortcut": ShortcutRegistry.shared.combo(for: command.id)?.text as Any? ?? NSNull()]
            }
        case "appRun":
            let id = params["id"] as? String ?? ""
            guard let command = ShortcutRegistry.shared.command(id), command.owner == nil else {
                throw Failure("No app command \u{201C}\(id)\u{201D}. sat.app.commands() lists them.")
            }
            if id == "app.commandPalette" || id == "view.shell" { throw Failure("That one opens the shell or the palette; use it from the menu.") }
            ShortcutRegistry.shared.perform(id)
            return "Ran \u{201C}\(command.title)\u{201D}."
        default:
            throw Failure("Unknown call \(method)")
        }
    }

    // MARK: Pages

    private func pages() -> [OpenPage] { mainController?.openPages() ?? [] }

    private func describe(_ page: OpenPage) -> [String: Any] {
        let kind: String
        switch page.kind {
        case .app: kind = "app"
        case .group: kind = "group"
        case .assistant: kind = "assistant"
        }
        return [
            "id": page.pane.pageID, "app": page.ownerID, "owner": page.owner, "kind": kind,
            "title": page.isLoaded ? page.pane.tabTitle : page.owner,
            "url": page.isLoaded ? page.pane.webView.url?.absoluteString ?? "" : "",
            "loaded": page.isLoaded, "current": page.isCurrentTab,
            "front": page.pane === mainController?.currentWebsitePane,
        ]
    }

    /// A page by its id, or the current tab of an app named by id or name; the page in front when nil.
    private func page(_ raw: Any?) throws -> WebPane {
        let all = pages()
        let pane: WebPane?
        if let text = (raw as? String)?.trimmingCharacters(in: .whitespaces), !text.isEmpty {
            let lowered = text.lowercased()
            pane = all.first { $0.pane.pageID == lowered }?.pane
                ?? all.first { $0.isCurrentTab && ($0.ownerID.lowercased() == lowered || $0.owner.lowercased() == lowered) }?.pane
            guard pane != nil else { throw Failure("No page \u{201C}\(text)\u{201D}. sat.pages() lists them, with ids.") }
        } else {
            pane = mainController?.currentWebsitePane
            guard pane != nil else { throw Failure("No page is in front. Pass a page id or app name, from sat.pages().") }
        }
        guard let pane, pane.didCreateView, pane.webView.url != nil else {
            throw Failure("That page hasn\u{2019}t loaded yet. Open it in Satellite first.")
        }
        return pane
    }

    /// The org a query goes to: the one named (orgcs, or a host), else the page in front's, else OrgCS.
    private func salesforceHost(_ org: String?) throws -> String {
        if let org = org?.trimmingCharacters(in: .whitespaces).lowercased(), !org.isEmpty {
            return org.contains(".") ? org : "\(org).lightning.force.com"
        }
        if let host = mainController?.currentWebsitePane?.currentURL?.host, SalesforceAPI.apiHost(forPageHost: host) != nil { return host }
        return "orgcs.lightning.force.com"
    }

    /// Whether `code` reads as one expression (so its value is returned) rather than statements.
    nonisolated static func isExpression(_ code: String) -> Bool {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let statementStarts = ["return ", "return;", "const ", "let ", "var ", "if ", "if(", "for ", "for(", "while ", "while(",
                               "function ", "class ", "try ", "try{", "throw ", "switch ", "switch(", "do ", "do{"]
        if statementStarts.contains(where: trimmed.hasPrefix) { return false }
        // Several statements on lines or after semicolons.
        let withoutTrailing = trimmed.hasSuffix(";") ? String(trimmed.dropLast()) : trimmed
        return !withoutTrailing.contains(";") && !withoutTrailing.contains("\n")
    }

    // MARK: The shell page

    /// The prompt, log, history and completion, in the shell's world (where `sat` is), after the page is parsed.
    static let ui = #"""
    (function () {
      const log = document.getElementById('log'), input = document.getElementById('input'), hints = document.getElementById('hints');
      // History is kept by Satellite (the shell's own storage is thrown away when it quits).
      const history = [];
      window.__satelliteHandlers.satelliteShell.postMessage({ method: 'history' })
        .then(saved => { history.unshift(...(saved || [])); position = history.length; }).catch(() => {});
      let position = history.length, draft = '';
      const esc = s => String(s).replace(/[&<>]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;' }[c]));
      const scroll = () => { log.scrollTop = log.scrollHeight; };
      const add = (cls, html) => { const d = document.createElement('div'); d.className = 'entry ' + cls; d.innerHTML = html; log.append(d); scroll(); return d; };

      // Results: strings and numbers as they are, arrays of records as tables, other objects folded open one level.
      function render(value, depth) {
        depth = depth || 0;
        if (value === undefined) return '<span class="u">undefined</span>';
        if (value === null) return '<span class="u">null</span>';
        if (typeof value === 'string') return depth ? '<span class="s">' + esc(JSON.stringify(value)) + '</span>' : esc(value);
        if (typeof value === 'number' || typeof value === 'bigint') return '<span class="n">' + esc(value) + '</span>';
        if (typeof value === 'boolean') return '<span class="b">' + value + '</span>';
        if (typeof value === 'function') return '<span class="u">[function ' + esc(value.name || '') + ']</span>';
        if (Array.isArray(value)) {
          const flat = value.length && value.length <= 200 && value.every(v => v && typeof v === 'object' && !Array.isArray(v));
          if (flat && depth < 2) {
            const keys = [...new Set(value.flatMap(v => Object.keys(v).filter(k => k !== 'attributes')))].slice(0, 12);
            return '<table><tr>' + keys.map(k => '<th>' + esc(k) + '</th>').join('') + '</tr>' + value.map(row =>
              '<tr>' + keys.map(k => '<td>' + (row[k] && typeof row[k] === 'object' ? esc(JSON.stringify(row[k])) : render(row[k], depth + 1)) + '</td>').join('') + '</tr>').join('') + '</table>';
          }
          if (!value.length) return '[]';
          return '<details' + (depth < 1 ? ' open' : '') + '><summary>Array(' + value.length + ')</summary><div class="indent">' +
            value.slice(0, 500).map((v, i) => '<div><span class="k">' + i + '</span>: ' + render(v, depth + 1) + '</div>').join('') + '</div></details>';
        }
        if (value instanceof Error) return '<span class="err">' + esc(value.message) + '</span>';
        const entries = Object.entries(value);
        if (!entries.length) return '{}';
        return '<details' + (depth < 1 ? ' open' : '') + '><summary>{' + esc(entries.slice(0, 4).map(e => e[0]).join(', ')) + (entries.length > 4 ? ', …' : '') + '}</summary><div class="indent">' +
          entries.map(([k, v]) => '<div><span class="k">' + esc(k) + '</span>: ' + render(v, depth + 1) + '</div>').join('') + '</div></details>';
      }

      // A line is an expression when it parses as one; otherwise it runs as statements (then `return` gives a value).
      function compile(code) {
        try { return new (async function () {}).constructor('return (' + code + '\n)'); } catch (e) {}
        return new (async function () {}).constructor(code);
      }

      async function run(code) {
        add('in', esc(code));
        history.push(code); if (history.length > 200) history.shift();
        window.__satelliteHandlers.satelliteShell.postMessage({ method: 'remember', params: { line: code } }).catch(() => {});
        position = history.length;
        const started = performance.now();
        try {
          if (code.trim() === 'clear' || code.trim() === 'cls') { log.innerHTML = ''; return; }
          if (code.trim() === 'help') { show(window.__shellHelp()); return; }
          const value = await compile(code)();
          window._ = value;
          show(value, started);
        } catch (error) {
          add('err', esc(error && error.message || String(error)));
        }
      }
      function show(value, started) {
        const entry = add('out', render(value));
        if (started && performance.now() - started > 400) entry.insertAdjacentHTML('beforeend', '<div class="note">' + Math.round(performance.now() - started) + ' ms</div>');
      }

      window.__shellHelp = () => [
        'Satellite shell. JavaScript, with await; the last result is in _.',
        '',
        '  sat.commands()                         commands extensions expose, with their arguments',
        "  await sat.run('ext/command', { … })    runs one (as you, like the palette, with arguments)",
        '  await sat.pages()                      the pages open in Satellite, with ids',
        "  await sat.page('orgcs').read()         a page (by id, or an app's name) as Markdown; .read('Get Records') for a part",
        "  await sat.page().eval('document.title') code in the page in front (an isolated world: its DOM, not its variables)",
        "  await sat.soql('SELECT Id, CaseNumber FROM Case LIMIT 5')   read-only SOQL as you (the org in front, or OrgCS)",
        '  await sat.app.commands()               Satellite\'s own commands; sat.app.run(\'nav.reload\')',
        '',
        '  clear  empties the log · ↑ ↓ history · Tab completes · Shift+Return for a new line · Esc closes the shell',
      ].join('\n');

      // ---- completion ----------------------------------------------------------------------------------------
      let choices = [], chosen = 0, commandCache = null;
      const staticNames = ['sat.help()', 'sat.commands()', "sat.run('", 'sat.pages()', 'sat.page(', 'sat.soql(', 'sat.app.commands()', "sat.app.run('", 'clear', 'await '];
      async function completions(text) {
        const run = /sat\.run\(\s*['"]([^'"]*)$/.exec(text);
        if (run) {
          commandCache = commandCache || (await sat.commands()).map(c => ({ label: c.id, detail: c.title }));
          return commandCache.filter(c => c.label.includes(run[1])).map(c => ({ ...c, insert: text.slice(0, text.length - run[1].length) + c.label + "'" }));
        }
        const word = /[\w.$]*$/.exec(text)[0];
        if (!word) return [];
        return staticNames.filter(n => n.startsWith(word) && n !== word).map(n => ({ label: n, insert: text.slice(0, text.length - word.length) + n }));
      }
      function paintHints() {
        hints.innerHTML = choices.map((c, i) => '<div class="' + (i === chosen ? 'on' : '') + '">' + esc(c.label) + (c.detail ? '<small>' + esc(c.detail) + '</small>' : '') + '</div>').join('');
        hints.style.display = choices.length ? 'block' : 'none';
        [...hints.children].forEach((d, i) => d.onmousedown = e => { e.preventDefault(); accept(i); });
      }
      function accept(i) { input.value = choices[i].insert; choices = []; paintHints(); fit(); input.focus(); commandCache = null; }
      async function suggest() { choices = await completions(input.value); chosen = 0; paintHints(); }

      function fit() { input.style.height = 'auto'; input.style.height = Math.min(160, input.scrollHeight) + 'px'; }
      input.addEventListener('input', () => { fit(); if (choices.length) suggest(); });
      input.addEventListener('keydown', async e => {
        if (choices.length && (e.key === 'ArrowDown' || e.key === 'ArrowUp')) {
          e.preventDefault(); chosen = (chosen + (e.key === 'ArrowDown' ? 1 : choices.length - 1)) % choices.length; paintHints(); return;
        }
        if (choices.length && (e.key === 'Tab' || e.key === 'Enter')) { e.preventDefault(); accept(chosen); return; }
        if (e.key === 'Tab') { e.preventDefault(); await suggest(); if (choices.length === 1) accept(0); return; }
        if (e.key === 'Escape') { if (choices.length) { choices = []; paintHints(); } else window.__satelliteHandlers.satelliteShell.postMessage({ method: 'close' }).catch(() => {}); return; }
        if (e.key === 'Enter' && !e.shiftKey) {
          e.preventDefault();
          const code = input.value.trim(); if (!code) return;
          input.value = ''; fit(); await run(code); return;
        }
        if (e.key === 'ArrowUp' && !input.value.slice(0, input.selectionStart).includes('\n') && position > 0) {
          e.preventDefault(); if (position === history.length) draft = input.value; input.value = history[--position]; fit(); return;
        }
        if (e.key === 'ArrowDown' && !input.value.slice(input.selectionEnd).includes('\n') && position < history.length) {
          e.preventDefault(); position++; input.value = position === history.length ? draft : history[position]; fit(); return;
        }
      });
      window.__shellRun = run;
      add('note', esc('Satellite shell · sat.help() for what you can do'));
      input.focus();
    })();
    """#


    /// `sat`, in the shell's own world. Page code sees `sat` and nothing native beyond it.
    static let bootstrap = #"""
    (function () {
      const call = (method, params) => window.__satelliteHandlers.satelliteShell.postMessage({ method, params: params || {} });
      const clean = value => value === undefined ? null : JSON.parse(JSON.stringify(value));
      const page = id => Object.freeze({
        read: within => call('read', { page: id == null ? null : String(id), within: within == null ? null : String(within) }),
        eval: code => call('eval', { page: id == null ? null : String(id), code: typeof code === 'function' ? '(' + code.toString() + ')()' : String(code) }),
      });
      const sat = Object.freeze({
        help: () => window.__shellHelp(),
        commands: () => call('commands'),
        run: (id, args) => call('run', { id: String(id), args: clean(args || {}) }),
        pages: () => call('pages'),
        page: id => page(id),
        soql: (query, org) => call('soql', { soql: String(query), org: org == null ? null : String(org) }),
        app: Object.freeze({
          commands: () => call('appCommands'),
          run: id => call('appRun', { id: String(id) }),
        }),
      });
      Object.defineProperty(window, 'sat', { value: sat });
    })();
    """#

    /// The shell's document: styles and the log and prompt elements. `ui` brings them to life.
    static let page = #"""
    <!doctype html><html><head><meta charset="utf-8"><meta name="color-scheme" content="light dark"><title>Satellite Shell</title>
    <style>
      :root { --fg: #1d1d1f; --muted: #6e6e73; --bg: #fbfbfd; --line: #e5e5ea; --accent: #0a64d6; --err: #c41e3a; --str: #a8460c; --num: #1d6f42; --key: #6b3fa0; --sel: rgba(10,100,214,.12); }
      @media (prefers-color-scheme: dark) { :root { --fg: #f2f2f7; --muted: #98989d; --bg: #1c1c1e; --line: #38383a; --accent: #5ea2ff; --err: #ff6b6b; --str: #ffa657; --num: #7ee787; --key: #d2a8ff; --sel: rgba(94,162,255,.18); } }
      html, body { margin: 0; height: 100%; background: var(--bg); color: var(--fg); font: 12px/1.45 ui-monospace, SFMono-Regular, Menlo, monospace; }
      body { display: flex; flex-direction: column; }
      #log { flex: 1; overflow: auto; padding: 8px 12px 4px; }
      .entry { padding: 3px 0; border-bottom: 1px solid var(--line); white-space: pre-wrap; word-break: break-word; }
      .in::before { content: '> '; color: var(--accent); font-weight: 600; }
      .in { color: var(--fg); }
      .out { color: var(--fg); }
      .err { color: var(--err); }
      .note { color: var(--muted); }
      .s { color: var(--str); } .n { color: var(--num); } .k { color: var(--key); } .b { color: var(--accent); } .u { color: var(--muted); }
      details > summary { cursor: pointer; list-style: none; } details > summary::-webkit-details-marker { display: none; }
      details > summary::before { content: '▸ '; color: var(--muted); } details[open] > summary::before { content: '▾ '; }
      .indent { padding-left: 16px; }
      table { border-collapse: collapse; margin: 2px 0; } th, td { border: 1px solid var(--line); padding: 1px 6px; text-align: left; vertical-align: top; }
      th { color: var(--muted); font-weight: 600; }
      #prompt { display: flex; align-items: flex-start; border-top: 1px solid var(--line); padding: 6px 12px; gap: 6px; }
      #prompt span { color: var(--accent); font-weight: 600; padding-top: 1px; }
      #input { flex: 1; border: 0; outline: 0; resize: none; background: transparent; color: var(--fg); font: inherit; min-height: 18px; max-height: 160px; padding: 0; }
      #hints { position: fixed; left: 28px; bottom: 34px; max-height: 180px; overflow: auto; background: var(--bg); border: 1px solid var(--line); border-radius: 6px; box-shadow: 0 4px 14px rgba(0,0,0,.18); display: none; min-width: 240px; }
      #hints div { padding: 2px 8px; cursor: pointer; } #hints div.on { background: var(--sel); } #hints small { color: var(--muted); margin-left: 8px; }
    </style></head>
    <body><div id="log"></div><div id="hints"></div><div id="prompt"><span>&gt;</span><textarea id="input" rows="1" spellcheck="false" autocomplete="off" placeholder="sat.help()"></textarea></div>
    </body></html>
    """#
}

/// The page area and the shell under it: a vertical split with a thin divider, like the shell panel of MongoDB
/// Compass. Only the shell's height changes as the window does; the page takes the rest.
final class ShellSplitView: NSSplitView, NSSplitViewDelegate {
    override init(frame: NSRect) {
        super.init(frame: frame)
        isVertical = false
        dividerStyle = .thin
        delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not supported") }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        max(proposed, 160)   // the page keeps at least this much
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        min(proposed, splitView.bounds.height - 120)   // and the shell
    }

    func splitView(_ splitView: NSSplitView, shouldAdjustSizeOfSubview view: NSView) -> Bool {
        view === arrangedSubviews.first   // the page grows and shrinks with the window; the shell keeps its height
    }
}
