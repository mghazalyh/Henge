import SwiftUI
import UIKit

/// The terminal a command-line Mac program runs in, without macOS (experimental; Native/henge-tl-term.c).
final class TerminalSession: ObservableObject {
    static let shared = TerminalSession()
    let screen = TerminalScreen(cols: 60, rows: 30)
    /// Guards `screen`: the program draws from a thread of its own.
    private let lock = NSLock()
    private var redrawAsked = false
    private var lastOutput = -Double.infinity
    private var ended = false
    /// When Henge went to the background; nil in the foreground.
    var left: Double?
    weak var view: TerminalUIView?
    @Published var status = ""
    @Published var asked: URL?
    private(set) var started = false

    func read<T>(_ body: (TerminalScreen) -> T) -> T { lock.lock(); defer { lock.unlock() }; return body(screen) }

    fileprivate func output(_ bytes: [UInt8]) {
        var answers = ""
        lock.lock()
        screen.reply = { answers += $0 }
        screen.copied = { t in DispatchQueue.main.async { UIPasteboard.general.string = t; TerminalSession.shared.note("Copied") } }
        screen.feed(bytes)
        lastOutput = ProcessInfo.processInfo.systemUptime
        let ask = !redrawAsked
        redrawAsked = true
        lock.unlock()
        if !answers.isEmpty { send(answers) }
        if ask {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                self.lock.lock(); self.redrawAsked = false; self.lock.unlock()
                self.view?.contentChanged()
            }
        }
    }

    /// The program is at work: it drew something a short while ago (Claude Code's progress line moves the whole time it
    /// works, and stands still while it waits for the person), or a tool it called has not answered yet. KeepAlive asks.
    var working: Bool {
        lock.lock()
        let recent = ProcessInfo.processInfo.systemUptime - lastOutput < 45, over = ended
        lock.unlock()
        guard started, !over, !ProgramRunner.active, let server else { return false } // Claude's only: others may draw on and on
        if server.busy { return true }
        // A screen that only moves (no network, a status line) is not worth the battery for longer than this.
        if let left, ProcessInfo.processInfo.systemUptime - max(left, server.called) > 3600 { return false }
        return recent
    }

    private let typing = DispatchQueue(label: "terminal input")
    fileprivate func hasEnded() { lock.lock(); ended = true; lock.unlock() }
    func send(_ s: String) {
        let bytes = Array(s.utf8)
        typing.async { bytes.withUnsafeBufferPointer { p in p.withMemoryRebound(to: CChar.self) { henge_tl_term_write($0.baseAddress, $0.count) } } }
    }
    /// A short word at the top, gone by itself.
    @Published var said = ""
    private var saidCount = 0
    func note(_ s: String) {
        said = s
        saidCount += 1
        let n = saidCount
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { if n == self.saidCount { self.said = "" } }
    }
    func copy(_ s: String) {
        guard !s.isEmpty else { note("Nothing to copy"); return }
        UIPasteboard.general.string = s
        note("Copied")
    }
    func pasteClipboard() {
        let b = UIPasteboard.general
        guard let s = b.string ?? b.url?.absoluteString, !s.isEmpty else {
            note(b.hasStrings || b.hasURLs ? "iOS refused: use the blue Paste button" : "Nothing to paste")
            return
        }
        paste(s)
    }
    func paste(_ s: String) {
        // What copying picks up at the end is not part of it, and would press return.
        var s = s
        while let l = s.last, l.isNewline { s.removeLast() }
        let text = s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r").replacingOccurrences(of: "\u{1b}", with: "")
        send(read { $0.bracketedPaste } ? "\u{1b}[200~\(text)\u{1b}[201~" : text)
    }

    func resize(cols: Int, rows: Int) {
        lock.lock()
        screen.resize(cols: cols, rows: rows)
        lock.unlock()
        if started { henge_tl_term_resize(Int32(cols), Int32(rows)) }
    }

    /// Files › Henge › Projects: where the programs start.
    static var projects: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Projects", isDirectory: true)
    }
    /// Their home folder, out of Files' sight: Claude Code keeps its sign-in there.
    static var home: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Terminal Home", isDirectory: true)
    }

    /// One of the kit's tools, run in this process.
    static func runTool(_ tool: String, _ args: [String], _ env: [String], _ cwd: String?) -> (code: Int32, output: String) {
        var e: [UnsafePointer<CChar>?] = env.map { UnsafePointer(strdup($0)) } + [nil]
        let got = Collected()
        var argv: [UnsafePointer<CChar>?] = ([tool] + args).map { UnsafePointer(strdup($0)) } + [nil]
        let rc = henge_tl_tool_run(tool, Int32(args.count + 1), &argv, &e, cwd, { ctx, p, n in
            guard let ctx, let p else { return }
            Unmanaged<Collected>.fromOpaque(ctx).takeUnretainedValue().add(p, n)
        }, Unmanaged.passUnretained(got).toOpaque())
        for p in argv + e where p != nil { free(UnsafeMutableRawPointer(mutating: p)) }
        return (rc, String(decoding: got.data, as: UTF8.self))
    }
    private final class Collected {
        private let lock = NSLock()
        private(set) var data = Data()
        private let pass: ((Data) -> Void)?
        init(_ pass: ((Data) -> Void)? = nil) { self.pass = pass }
        func add(_ p: UnsafePointer<CChar>, _ n: Int) {
            let d = Data(bytes: p, count: n)
            if let pass { pass(d); return }
            lock.lock(); data.append(d); lock.unlock()
        }
    }
    static func runProgram(_ path: String, _ argv0: String, _ entry: String, _ env: [String], _ output: @escaping (Data) -> Void) -> Int32 {
        var e: [UnsafePointer<CChar>?] = env.map { UnsafePointer(strdup($0)) } + [nil]
        // Kept: a thread of the program that outlives it may still write.
        let box = Unmanaged.passRetained(Collected(output))
        return henge_tl_program_run(path, strdup(argv0), entry, &e, { ctx, p, n in
            guard let ctx, let p else { return }
            Unmanaged<Collected>.fromOpaque(ctx).takeUnretainedValue().add(p, n)
        }, box.toOpaque())
    }
    private static let setupLock = NSLock()
    private static var toolsReady = false
    /// Puts the toolchain in place and readies the in-process tool runner, once: the terminal and Dev mode share it.
    static func setupTools() {
        setupLock.lock(); defer { setupLock.unlock() }
        let tools = projects.appendingPathComponent("Toolchain")
        // Installation must remain retryable if Dev mode was opened before the private toolchain was imported.
        if let pack = Bundle.main.url(forResource: "henge-tools", withExtension: "z"), let did = ProjectMaker.install(pack, in: tools) { HengeLog.log("macapps", "terminal: \(did)") }
        guard !toolsReady else { return }
        toolsReady = true
        // The Toolkit's commands (Projects/Toolkit/bin) for the terminal too, after the toolchain's own names.
        let kit = projects.appendingPathComponent("Toolkit/bin")
        var folders: [UnsafePointer<CChar>?] = [UnsafePointer(strdup(tools.appendingPathComponent("bin").path)), UnsafePointer(strdup(kit.path)), nil]
        var toolEnv: [UnsafePointer<CChar>?] = ProjectMaker.environment(tools: tools, home: home.path).map { UnsafePointer(strdup($0)) } + [nil]
        henge_tl_tool_setup(&folders, 3, &toolEnv)
    }
    private var server: ToolServer?

    func start(_ app: MacApp, arguments: String) {
        guard !started else { return }
        started = true
        status = "Loading \(app.name)…"
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.projects, withIntermediateDirectories: true)
        try? fm.createDirectory(at: Self.home, withIntermediateDirectories: true)
        let tmp = fm.temporaryDirectory.path
        // What Bun programs (Claude Code) need where no code may be generated: no JIT, and a SharedArrayBuffer.
        let pre = fm.temporaryDirectory.appendingPathComponent("terminal-preload.js")
        try? "globalThis.SharedArrayBuffer ??= ArrayBuffer;\n".write(to: pre, atomically: true, encoding: .utf8)
        var env = ["HOME=\(Self.home.path)", "TMPDIR=\(tmp)", "TERM=xterm-256color", "COLORTERM=truecolor",
                   "LANG=en_US.UTF-8", "SHELL=/henge/bin/bash", "PATH=/henge/bin:/usr/bin:/bin", "USER=mobile"]
        env += ["BUN_JSC_useJIT=0", "BUN_OPTIONS=--preload=\(pre.path)", "CLAUDE_CODE_TMPDIR=\(tmp)", "DISABLE_AUTOUPDATER=1"]
        var args = arguments.split(separator: " ").map(String.init)
        let projects = ProjectTools.projects(in: Self.projects)
        // Files > Henge > Shared, the folder a Mac mounts, is the terminal's too.
        try? fm.createDirectory(at: Sharing.folder, withIntermediateDirectories: true)
        setenv("HENGE_SHARED", Sharing.folder.path, 1) // for the tools
        env.append("HENGE_SHARED=" + Sharing.folder.path)
        if (app.executable as NSString).lastPathComponent.lowercased().hasPrefix("claude") {
            args += ["--add-dir", Sharing.folder.path]
            let chats = ProjectMaker.moveChats(home: Self.home, here: Self.projects.path)
            if chats > 0 { HengeLog.log("macapps", "terminal: \(chats) chat(s) of an earlier install are in /resume again") }
            let s = ToolServer(tools: ProjectTools.make(folder: Self.projects, home: Self.home, token: { GitHubToken.read() }, run: Self.runTool, program: Self.runProgram, stop: { henge_tl_program_stop() }, stopTools: { henge_tl_tool_stop($0) }, shared: Sharing.folder) {
                HengeLog.log("macapps", "terminal: \($0)")
            })
            if s.start() {
                env.append(s.export())
                let config = Self.home.appendingPathComponent("henge-tools.json")
                s.writeConfig(to: config, github: GitHubToken.read())
                args += ["--mcp-config", config.path]
                env += ["MCP_TOOL_TIMEOUT=1800000", "MCP_TIMEOUT=60000"]
                server = s
                // In the background iOS takes the port away; it is opened again before the program asks.
                NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { _ in
                    DispatchQueue.global(qos: .userInitiated).async {
                        if !s.check() { HengeLog.log("macapps", "terminal: build tools were closed in the background: \(s.isOpen ? "open again" : "could not open again")") }
                    }
                }
                HengeLog.log("macapps", "terminal: build tools on port \(s.port), \(projects.count) project(s)")
            }
        }
        env.append("PWD=\((projects.count == 1 ? projects[0] : Self.projects).path)")
        let (cols, rows) = read { ($0.cols, $0.rows) }
        let path = app.executable, dir = (projects.count == 1 ? projects[0] : Self.projects).path, name = app.name
        HengeLog.log("macapps", "terminal: opening \(name) (\(cols) by \(rows))")
        Task.detached(priority: .userInitiated) {
            var err = [CChar](repeating: 0, count: 512)
            var a: [UnsafePointer<CChar>?] = args.map { UnsafePointer(strdup($0)) } + [nil]
            var e: [UnsafePointer<CChar>?] = env.map { UnsafePointer(strdup($0)) } + [nil]
            Self.setupTools()
            let rc = henge_tl_term_start(path, &a, &e, dir, Int32(cols), Int32(rows), { bytes, n in
                guard let bytes else { return }
                TerminalSession.shared.output(Array(UnsafeRawBufferPointer(start: bytes, count: n)))
            }, { url in
                guard let url, let u = URL(string: String(cString: url)) else { return }
                DispatchQueue.main.async { TerminalSession.shared.asked = u }
            }, { code in
                HengeLog.log("macapps", "terminal: the program ended with \(code)")
                TerminalSession.shared.hasEnded()
                DispatchQueue.main.async { TerminalSession.shared.status = "Ended (\(code)). Quit Foundry to run it again." }
            }, &err, err.count)
            let why = String(cString: err)
            if rc != 0 { HengeLog.log("macapps", "terminal: could not start \(name): \(why)") }
            await MainActor.run {
                self.status = rc == 0 ? "" : "Could not start it: \(why)"
                let (c, r) = self.read { ($0.cols, $0.rows) }
                henge_tl_term_resize(Int32(c), Int32(r))
            }
        }
    }
}

/// Scrolls also when the finger starts on a key.
/// Lets the terminal's own pan begin only when asked (a program scrolls itself); the scroller does the rest.
private final class PanGate: NSObject, UIGestureRecognizerDelegate {
    let allow: () -> Bool
    init(_ allow: @escaping () -> Bool) { self.allow = allow }
    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool { allow() }
}
/// The hold to select runs beside every other gesture: nothing can cancel it once it has begun.
private final class HoldGate: NSObject, UIGestureRecognizerDelegate {
    /// Not on a selection's handle: that finger moves the handle.
    var allow: (UIGestureRecognizer) -> Bool = { _ in true }
    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool { allow(g) }
    /// Not with a tap: a tap clears the selection, so a hold still has to stop it.
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith o: UIGestureRecognizer) -> Bool { !(o is UITapGestureRecognizer) }
}
/// A selection's handle is dragged only when the finger starts on one.
private final class HandleGate: NSObject, UIGestureRecognizerDelegate {
    let allow: (UIGestureRecognizer) -> Bool
    init(_ allow: @escaping (UIGestureRecognizer) -> Bool) { self.allow = allow }
    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool { allow(g) }
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith o: UIGestureRecognizer) -> Bool { false }
}
private final class KeyScroll: UIScrollView {
    override func touchesShouldCancel(in view: UIView) -> Bool { true }
}

/// Draws the screen and takes the keyboard.
final class TerminalUIView: UIView, UIKeyInput, UITextInputTraits, UIEditMenuInteractionDelegate, UIScrollViewDelegate {
    private let session = TerminalSession.shared
    private var font = UIFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private var boldFont = UIFont.monospacedSystemFont(ofSize: 12, weight: .bold)
    private var cell = CGSize(width: 7, height: 15)
    private var offset = 0 { didSet { if offset == 0 { sub = 0 }; if (offset > 0) != (oldValue > 0) { toBottom.isHidden = offset == 0 }; if !following { syncScroller() } } } // rows scrolled back
    /// iOS's own scrolling for the scrollback: an empty scroll view over the screen whose position is the scrollback
    /// position, so tracking, flicks, slowing down, the bounce at the ends and the indicator are the system's.
    private lazy var scroller: UIScrollView = {
        let v = UIScrollView(frame: bounds)
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        v.backgroundColor = .clear
        v.alwaysBounceVertical = true
        v.showsHorizontalScrollIndicator = false
        v.indicatorStyle = .white
        v.delegate = self
        v.scrollsToTop = false
        return v
    }()
    private var following = false   /* the scroller moved: offset follows it, not the other way */
    private var bounce = CGFloat(0)  /* how far past an end the scroller is pulled: drawn moved by that much */
    private var scrollerRows = -1
    /// Of the row above the first one shown, how many points show: scrolling follows the finger, not whole rows.
    private var sub = CGFloat(0)
    private var panned = CGFloat(0) // of a swipe, what is not yet a row
    private var seenRows = 0
    private var coasting: CADisplayLink?
    private var speed = CGFloat(0)
    private lazy var toBottom: UIButton = {
        var c = UIButton.Configuration.filled()
        c.image = UIImage(systemName: "arrow.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .bold))
        c.baseBackgroundColor = TerminalLook.accent
        c.baseForegroundColor = .black
        c.cornerStyle = .capsule
        let b = UIButton(configuration: c, primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            self.stopCoasting(); self.scroller.setContentOffset(CGPoint(x: 0, y: max(0, self.scroller.contentSize.height - self.scroller.bounds.height)), animated: true)
        })
        b.accessibilityLabel = "Scroll to the bottom"
        b.isHidden = true
        addSubview(b)
        return b
    }()
    private var ctrl = false { didSet { ctrlButton?.configuration?.baseForegroundColor = ctrl ? TerminalLook.accent : .white } }
    private weak var ctrlButton: UIButton?

    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var keyboardAppearance: UIKeyboardAppearance = .dark

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        contentMode = .redraw
        session.view = self
        setFont(size: CGFloat(UserDefaults.standard.object(forKey: "terminal.fontSize") as? Double ?? 11))
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
        insertSubview(scroller, at: 0)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.delegate = panGate
        addGestureRecognizer(pan)
        addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:))))
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
        hold.minimumPressDuration = 0.35
        hold.delegate = holdGate
        holdGate.allow = { [weak self] g in self.map { $0.grabbing == nil && $0.handle(at: g.location(in: $0)) == nil } ?? true }
        addGestureRecognizer(hold)
        let drag = UIPanGestureRecognizer(target: self, action: #selector(dragged(_:)))
        drag.delegate = handleGate
        addGestureRecognizer(drag)
        // Grabbing a handle wins over scrolling and the program's own pan.
        scroller.panGestureRecognizer.require(toFail: drag)
        pan.require(toFail: drag)
        // A finger held still is a selection, not a scroll: the hold runs beside the scroller (a moving finger fails
        // it within a few points and the scroller scrolls); once it begins, it stops the scroller's pan for that touch.
        addInteraction(menu)
        pasteConfiguration = UIPasteConfiguration(forAccepting: NSString.self)
        isAccessibilityElement = true
        accessibilityLabel = "Terminal"
    }
    required init?(coder: NSCoder) { fatalError() }

    private func setFont(size: CGFloat) {
        font = .monospacedSystemFont(ofSize: size, weight: .regular)
        boldFont = .monospacedSystemFont(ofSize: size, weight: .bold)
        let w = ("M" as NSString).size(withAttributes: [.font: font]).width
        cell = CGSize(width: w, height: ceil(font.lineHeight * 1.12))
        fit()
    }
    private func fit() {
        guard bounds.width > 40, bounds.height > 40 else { return }
        session.resize(cols: Int((bounds.width - 8) / cell.width), rows: Int(bounds.height / cell.height))
        setNeedsDisplay()
    }
    /// The own pan only where the scroller does not scroll: a program with the whole screen, or one taking the mouse.
    private lazy var panGate = PanGate { [weak self] in self?.programScrolls ?? false }
    private let holdGate = HoldGate()
    private lazy var handleGate = HandleGate { [weak self] g in self.map { $0.handle(at: g.location(in: $0)) != nil } ?? false }
    private var programScrolls: Bool { session.read { $0.fullScreen || ($0.mouse && $0.mouseNumbers) } }
    /// The scroller's size and position from the scrollback and offset (the bottom is the newest).
    private func syncScroller() {
        guard scroller.superview != nil, bounds.height > 40, !following else { return }
        let (most, program) = session.read { ($0.scrollback.count, $0.fullScreen || ($0.mouse && $0.mouseNumbers)) }
        scroller.isScrollEnabled = !program && selection == nil
        let h = cell.height
        let content = CGSize(width: bounds.width, height: bounds.height + CGFloat(most) * h)
        if scroller.contentSize != content { scroller.contentSize = content }
        if scroller.isDragging || scroller.isDecelerating { return }
        let y = CGFloat(most - min(offset, most)) * h - sub
        if abs(scroller.contentOffset.y - y) > 0.5 {
            following = true
            scroller.contentOffset = CGPoint(x: 0, y: max(0, y))
            following = false
        }
    }
    func scrollViewDidScroll(_ v: UIScrollView) {
        guard !following else { return }
        let most = session.read { $0.scrollback.count }
        let h = cell.height, top = CGFloat(most) * h
        // From the top of the content: the newest rows are at the bottom.
        let back = top - v.contentOffset.y          // points scrolled back from the newest
        let kept = min(max(0, back), top)
        bounce = back - kept
        following = true
        offset = Int(kept / h)
        sub = offset >= most ? 0 : kept - CGFloat(offset) * h
        following = false
        setNeedsDisplay()
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        fit()
        syncScroller()
        toBottom.frame = CGRect(x: bounds.width - 60, y: bounds.height - 60, width: 46, height: 46)
    }
    override func willMove(toWindow w: UIWindow?) { super.willMove(toWindow: w); if w == nil { stopCoasting() } }

    /// Someone reading further up stays at what they read; history a program cleared is gone.
    func contentChanged() {
        let (rows, most) = session.read { ($0.pushed, $0.fullScreen ? 0 : $0.scrollback.count) }
        if offset > 0 { offset = min(offset + max(0, rows - seenRows), most) }
        seenRows = rows
        syncScroller()
        setNeedsDisplay()
    }

    // MARK: selecting

    private lazy var menu = UIEditMenuInteraction(delegate: self)
    private typealias Place = (row: Int, col: Int)
    private var selection: (from: Place, to: Place)? { didSet { if (selection == nil) != (oldValue == nil) { syncScroller() } } }
    private var anchor: (from: Place, to: Place)?
    private var heldAt: Place = (0, 0)
    private func firstRow(_ s: TerminalScreen) -> Int { s.scrollback.count - min(offset, s.scrollback.count) }
    private func place(_ p: CGPoint) -> Place {
        session.read { s in
            (min(max(0, firstRow(s) + Int(max(0, p.y) / cell.height)), s.count - 1), min(max(0, Int((p.x - 4) / cell.width)), s.cols - 1))
        }
    }
    /// Hold to select a word; drag to select more. Letting go shows what can be done with it.
    @objc private func held(_ g: UILongPressGestureRecognizer) {
        if g.state == .began {
            // The scroller lets go of this touch: switching its pan off and on cancels it, the hold keeps the finger.
            scroller.panGestureRecognizer.isEnabled = false
            scroller.panGestureRecognizer.isEnabled = true
            snapToRow()
        }
        let at = place(g.location(in: self))
        switch g.state {
        case .began:
            let w = session.read { $0.word(row: at.row, col: at.col) }
            heldAt = at
            // On a space there is no word: the one cell under the finger, so something is always chosen.
            anchor = w.to > w.from ? ((at.row, w.from), (at.row, w.to)) : ((at.row, at.col), (at.row, at.col + 1))
            selection = anchor
            HengeLog.log("terminal", "hold began row \(at.row) col \(at.col), cols \(anchor!.from.col)..\(anchor!.to.col)")
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case .changed:
            guard let a = anchor else { return }
            // At the edges it scrolls.
            let y = g.location(in: self).y
            if y < cell.height { offset = min(offset + 1, session.read { $0.scrollback.count }) } else if y > bounds.height - cell.height { offset = max(0, offset - 1) }
            let next: Place = (at.row, at.col + 1)
            func before(_ x: Place, _ y: Place) -> Bool { x.row != y.row ? x.row < y.row : x.col < y.col }
            if before(at, a.from) { selection = (from: at, to: a.to) }
            else { selection = (from: a.from, to: before(a.to, next) ? next : a.to) }
        case .ended, .cancelled:
            HengeLog.log("terminal", "hold \(g.state == .ended ? "ended" : "CANCELLED"), selection \(selection.map { "\($0.from) to \($0.to)" } ?? "none")")
            guard selection != nil else { break }
            if !isFirstResponder { becomeFirstResponder() }
            menu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: g.location(in: self)))
        default: break
        }
        setNeedsDisplay()
    }
    /// Where a selection's two handles are drawn: the start's top left, the end's bottom right.
    private func handlePoints() -> (start: CGPoint, end: CGPoint)? {
        guard let x = selection else { return nil }
        let first = session.read { firstRow($0) }, partial = sub > 0 && offset < session.read { $0.scrollback.count }
        let lift = (partial ? sub : 0) + bounce
        return (CGPoint(x: 4 + CGFloat(x.from.col) * cell.width, y: CGFloat(x.from.row - first) * cell.height + lift),
                CGPoint(x: 4 + CGFloat(x.to.col) * cell.width, y: CGFloat(x.to.row - first + 1) * cell.height + lift))
    }
    /// Which handle (true the start) a finger at p is on, within reach of a fingertip.
    private func handle(at p: CGPoint) -> Bool? {
        guard let h = handlePoints() else { return nil }
        // The knob sits beyond the text: above the start, below the end.
        let s = hypot(p.x - h.start.x, p.y - (h.start.y - 4)), e = hypot(p.x - h.end.x, p.y - (h.end.y + 4))
        guard min(s, e) < 30 else { return nil }
        return s <= e
    }
    private var grabbing: Bool?
    /// Drag a handle to choose more or less; letting go shows the menu again.
    @objc private func dragged(_ g: UIPanGestureRecognizer) {
        let p = g.location(in: self)
        switch g.state {
        case .began:
            grabbing = handle(at: p)
            menu.dismissMenu()
            snapToRow()
            UISelectionFeedbackGenerator().selectionChanged()
        case .changed:
            guard let start = grabbing, let x = selection else { return }
            if p.y < cell.height { offset = min(offset + 1, session.read { $0.scrollback.count }) } else if p.y > bounds.height - cell.height { offset = max(0, offset - 1) }
            // The finger is held a little off the text it means: below the start's knob, above the end's.
            let at = place(CGPoint(x: p.x + cell.width / 2, y: p.y + (start ? cell.height / 2 : -cell.height / 2)))
            func before(_ a: Place, _ b: Place) -> Bool { a.row != b.row ? a.row < b.row : a.col < b.col }
            if start {
                if before(at, x.to) { selection = (from: at, to: x.to) }
                else { grabbing = false; selection = (from: x.to, to: at) }
            } else {
                if before(x.from, at) { selection = (from: x.from, to: at) }
                else { grabbing = true; selection = (from: at, to: x.from) }
            }
            if let n = selection, n.from == x.from && n.to == x.to {} else { UISelectionFeedbackGenerator().selectionChanged() }
        case .ended, .cancelled:
            grabbing = nil
            anchor = selection
            HengeLog.log("terminal", "handle let go, selection \(selection.map { "\($0.from) to \($0.to)" } ?? "none")")
            if selection != nil { menu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: p)) }
        default: break
        }
        setNeedsDisplay()
    }
    private var selectedText: String { guard let x = selection else { return "" }; return session.read { $0.text(from: x.from, to: x.to) } }
    func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration, suggestedActions: [UIMenuElement]) -> UIMenu? {
        var items = [UIMenuElement]()
        let text = selectedText
        if !text.isEmpty { items.append(UIAction(title: "Copy") { [weak self] _ in self?.session.copy(text); self?.deselect() }) }
        if let u = session.read({ $0.link(row: heldAt.row, col: heldAt.col) }) {
            items.append(UIAction(title: "Copy Link") { [weak self] _ in self?.session.copy(u.absoluteString); self?.deselect() })
            items.append(UIAction(title: "Open Link") { [weak self] _ in self?.session.asked = u; self?.deselect() })
        }
        // The system's own Paste asks nothing; Henge's reads the clipboard, which iOS may ask about.
        func command(_ e: UIMenuElement) -> UIMenuElement? {
            if let c = e as? UICommand { return c.action == #selector(paste(_:)) ? c : nil }
            return (e as? UIMenu)?.children.lazy.compactMap(command).first
        }
        items.append(suggestedActions.lazy.compactMap(command).first ?? UIAction(title: "Paste") { [weak self] _ in self?.deselect(); self?.paste() })
        let all = session.read { s in (from: (row: 0, col: 0), to: (row: s.count - 1, col: s.cols)) }
        if selection.map({ $0.from != all.from || $0.to != all.to }) ?? true {
            items.append(UIAction(title: "Select All") { [weak self] _ in self?.choose(all) })
        }
        if let x = selection, x.from.row == x.to.row {
            let r = x.from.row, w = session.read { $0.cols }
            items.append(UIAction(title: "Select Line") { [weak self] _ in self?.choose(((r, 0), (r, w))) })
        }
        items.append(UIAction(title: "Copy Everything") { [weak self] _ in guard let s = self?.session else { return }; s.copy(s.read { $0.allText }); self?.deselect() })
        return UIMenu(children: items)
    }
    // The system's own Copy and Paste: an external keyboard's, and the three-finger gestures.
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)) { return UIPasteboard.general.hasStrings || UIPasteboard.general.hasURLs }
        if action == #selector(copy(_:)) { return selection != nil }
        return false
    }
    // From the system's paste key.
    override func canPaste(_ itemProviders: [NSItemProvider]) -> Bool { itemProviders.contains { $0.canLoadObject(ofClass: NSString.self) } }
    override func paste(itemProviders: [NSItemProvider]) {
        guard let p = itemProviders.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else { return }
        _ = p.loadObject(ofClass: NSString.self) { [weak self] got, _ in
            guard let t = got as? String else { return }
            DispatchQueue.main.async { self?.offset = 0; self?.deselect(); self?.session.paste(t) }
        }
    }
    override func paste(_ sender: Any?) { deselect(); paste() }
    override func copy(_ sender: Any?) { session.copy(selectedText); deselect() }
    /// Chooses x from the menu and shows the menu again, the handles at its ends.
    private func choose(_ x: (from: Place, to: Place)) {
        selection = x; anchor = x; setNeedsDisplay()
        let at = handlePoints().map { CGPoint(x: min(max($0.end.x, 20), bounds.width - 20), y: min(max($0.end.y, 20), bounds.height - 20)) } ?? center
        DispatchQueue.main.async { [weak self] in self?.menu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: at)) }
    }
    private func deselect() { selection = nil; anchor = nil; setNeedsDisplay() }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        // A tap on a handle keeps the selection and its menu.
        if selection != nil, handle(at: g.location(in: self)) != nil { return }
        if selection != nil { deselect(); return }
        if !isFirstResponder { becomeFirstResponder() }
    }
    @objc private func panned(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began: stopCoasting(); panned = 0; g.setTranslation(.zero, in: self)
        case .changed:
            scroll(by: g.translation(in: self).y, at: g.location(in: self))
            g.setTranslation(.zero, in: self)
        case .ended:
            speed = g.velocity(in: self).y
            coastAt = g.location(in: self)
            guard abs(speed) > 250 else { return }
            let l = CADisplayLink(target: self, selector: #selector(coast(_:)))
            l.add(to: .main, forMode: .common)
            coasting = l
        default: break
        }
    }
    private var coastAt = CGPoint.zero
    @objc private func coast(_ l: CADisplayLink) {
        let t = CGFloat(l.targetTimestamp - l.timestamp)
        speed *= pow(0.12, t)
        if abs(speed) < 40 || !scroll(by: speed * t, at: coastAt) { stopCoasting() }
    }
    private func stopCoasting() { coasting?.invalidate(); coasting = nil }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) { stopCoasting(); super.touchesBegan(touches, with: event) }
    /// Down (positive) shows what is further up. A program that has the whole screen scrolls itself. false: no further.
    @discardableResult private func scroll(by y: CGFloat, at p: CGPoint) -> Bool {
        panned += y
        let n = Int(panned / cell.height)
        guard n != 0 else { return true }
        panned -= CGFloat(n) * cell.height
        let (full, mouse, numbers, app, most, cols, rows) = session.read { ($0.fullScreen, $0.mouse, $0.mouseNumbers, $0.appCursor, $0.scrollback.count, $0.cols, $0.rows) }
        if mouse && numbers {
            let c = min(max(1, Int((p.x - 4) / cell.width) + 1), cols), r = min(max(1, Int(p.y / cell.height) + 1), rows)
            // A wheel's step is about three rows.
            wheel += n
            let steps = wheel / 3
            wheel -= steps * 3
            if steps != 0 { session.send(String(repeating: "\u{1b}[<\(steps > 0 ? 64 : 65);\(c);\(r)M", count: min(abs(steps), 20))) }
            return true
        }
        if full {
            session.send(String(repeating: (app ? "\u{1b}O" : "\u{1b}[") + (n > 0 ? "A" : "B"), count: min(abs(n), 20)))
            return true
        }
        let was = min(offset, most)
        offset = min(max(0, was + n), most)
        setNeedsDisplay()
        return offset != was
    }
    /// A selection is made on whole rows: the scrollback stopped part way through one goes to the nearer whole row
    /// first, so what is held, highlighted and copied is the row under the finger.
    private func snapToRow() {
        scroller.setContentOffset(scroller.contentOffset, animated: false) // stops a glide
        guard sub > 0 else { return }
        let most = session.read { $0.scrollback.count }
        let up = sub >= cell.height / 2 && offset < most
        sub = 0
        bounce = 0
        offset = up ? offset + 1 : offset
        syncScroller()
        setNeedsDisplay()
    }
    private var wheel = 0
    private var pinchSize: CGFloat = 11
    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        if g.state == .began { pinchSize = font.pointSize }
        let size = min(max((pinchSize * g.scale).rounded(), 6), 24)
        if size != font.pointSize {
            UserDefaults.standard.set(Double(size), forKey: "terminal.fontSize")
            setFont(size: size)
        }
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let back = offset, part = sub
        let (rows, cx, cy, showCursor, partial) = session.read { s -> ([TerminalScreen.Row], Int, Int, Bool, Bool) in
            // With part of a row showing above, one more row is drawn, the whole picture moved up by the rest of it.
            let more = part > 0 && back < s.scrollback.count ? 1 : 0
            let k = min(back + more, s.scrollback.count)
            if k == 0 { return (s.lines, s.cx, s.cy, s.cursorVisible, false) }
            let n = s.rows + more
            let all = s.scrollback.suffix(k).prefix(n) + s.lines.prefix(max(0, n - k))
            return (Array(all), 0, 0, false, more == 1)
        }
        if partial { ctx.translateBy(x: 0, y: part - cell.height) }
        if bounce != 0 { ctx.translateBy(x: 0, y: bounce) }
        // With part of a row showing, the first drawn row is the one above the first whole one.
        let chosen = selection, firstShown = session.read { firstRow($0) } - (partial ? 1 : 0)
        let base = UIColor(white: 0.96, alpha: 1), page = backgroundColor ?? .black
        func color(_ c: UInt32) -> UIColor? {
            guard let v = TerminalScreen.rgb(c) else { return nil }
            return UIColor(red: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
        }
        /// Text on the black page: never too dark to read.
        func ink(_ c: UInt32) -> UIColor? { TerminalScreen.rgb(c).map { TerminalLook.readable($0) } }
        for (y, row) in rows.enumerated() {
            let top = CGFloat(y) * cell.height
            var x = 0
            while x < row.count {
                var st = row[x].style
                st.inverse = st.inverse != (showCursor && y == cy && x == cx)
                // A run of plain cells of one style is drawn at once; others one by one, so columns stay in line.
                var end = x + 1
                let simple = row[x].ch.isASCII && !row[x].wide
                if simple {
                    while end < row.count, row[end].style == row[x].style, row[end].ch.isASCII, !row[end].wide, !row[end].tail,
                          !(showCursor && y == cy && (end == cx || x == cx)) { end += 1 }
                } else if row[x].wide, end < row.count { end += 1 }
                var fg = (color(st.bg) == nil && !st.inverse ? ink(st.fg) : color(st.fg)) ?? base, bg = color(st.bg)
                let caret = showCursor && y == cy && x == cx
                if st.inverse { (fg, bg) = (bg ?? page, caret ? TerminalLook.accent : fg) }
                if st.dim { fg = fg.withAlphaComponent(0.72) }
                let box = CGRect(x: 4 + CGFloat(x) * cell.width, y: top, width: CGFloat(end - x) * cell.width, height: cell.height)
                if let bg {
                    ctx.setFillColor(bg.cgColor)
                    if caret { ctx.addPath(UIBezierPath(roundedRect: box, cornerRadius: 2).cgPath); ctx.fillPath() } else { ctx.fill(box) }
                }
                let text = simple ? String(row[x..<end].map(\.ch)) : String(row[x].ch)
                if text.contains(where: { $0 != " " }) {
                    var a: [NSAttributedString.Key: Any] = [.font: st.bold ? boldFont : font, .foregroundColor: fg]
                    if st.underline { a[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                    if st.italic { a[.obliqueness] = 0.15 }
                    (text as NSString).draw(at: box.origin, withAttributes: a)
                }
                x = end
            }
            if let c = chosen {
                let i = firstShown + y
                guard i >= c.from.row, i <= c.to.row else { continue }
                let a = i == c.from.row ? c.from.col : 0, b = i == c.to.row ? c.to.col : row.count
                ctx.setFillColor(TerminalLook.accent.withAlphaComponent(0.4).cgColor)
                if b > a { ctx.fill(CGRect(x: 4 + CGFloat(a) * cell.width, y: top, width: CGFloat(b - a) * cell.width, height: cell.height)) }
            }
        }
        // The handles: a stem beside the chosen text and a knob beyond it, to drag.
        if let c = chosen {
            ctx.setFillColor(TerminalLook.accent.cgColor)
            for (end, p) in [(false, c.from), (true, c.to)] {
                let y = p.row - firstShown
                guard y >= -1, y <= rows.count else { continue }
                let x = 4 + CGFloat(p.col) * cell.width, top = CGFloat(y) * cell.height
                ctx.fill(CGRect(x: x - 1, y: top, width: 2, height: cell.height))
                ctx.fillEllipse(in: CGRect(x: x - 5, y: end ? top + cell.height : top - 10, width: 10, height: 10))
            }
        }
    }

    // MARK: keyboard

    override var canBecomeFirstResponder: Bool { true }
    var hasText: Bool { true }
    func insertText(_ text: String) {
        offset = 0
        if ctrl, let u = text.lowercased().unicodeScalars.first, u.value >= 0x61, u.value <= 0x7a {
            ctrl = false
            session.send(String(UnicodeScalar(UInt8(u.value - 0x60))))
            return
        }
        ctrl = false
        session.send(text.replacingOccurrences(of: "\n", with: "\r"))
    }
    func deleteBackward() { offset = 0; session.send("\u{7f}") }

    private func arrow(_ c: String) { offset = 0; session.send(session.read { $0.appCursor } ? "\u{1b}O\(c)" : "\u{1b}[\(c)") }
    /// A screen up (up true) or down: the scrollback here; a program that has the whole screen gets Page Up/Down.
    private func page(up: Bool) {
        stopCoasting()
        let (whole, rows) = session.read { ($0.fullScreen, $0.rows) }
        if whole { session.send(up ? "\u{1b}[5~" : "\u{1b}[6~"); return }
        let step = CGFloat(max(1, rows - 2)) * cell.height
        let y = min(max(0, scroller.contentOffset.y + (up ? -step : step)), max(0, scroller.contentSize.height - scroller.bounds.height))
        scroller.setContentOffset(CGPoint(x: 0, y: y), animated: true)
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var rest = Set<UIPress>()
        for p in presses {
            guard let k = p.key else { rest.insert(p); continue }
            switch k.keyCode {
            case .keyboardEscape: session.send("\u{1b}")
            case .keyboardTab: session.send(k.modifierFlags.contains(.shift) ? "\u{1b}[Z" : "\t")
            case .keyboardPageUp: page(up: true)
            case .keyboardPageDown: page(up: false)
            case .keyboardUpArrow where k.modifierFlags.contains(.shift): page(up: true)
            case .keyboardDownArrow where k.modifierFlags.contains(.shift): page(up: false)
            case .keyboardUpArrow: arrow("A")
            case .keyboardDownArrow: arrow("B")
            case .keyboardRightArrow: arrow("C")
            case .keyboardLeftArrow: arrow("D")
            default:
                if k.modifierFlags.contains(.control), let u = k.charactersIgnoringModifiers.lowercased().unicodeScalars.first, u.value >= 0x61, u.value <= 0x7a {
                    session.send(String(UnicodeScalar(UInt8(u.value - 0x60))))
                } else if k.modifierFlags.contains(.command), k.charactersIgnoringModifiers == "v" { paste() }
                else if k.modifierFlags.contains(.command), k.charactersIgnoringModifiers == "c", selection != nil { session.copy(selectedText); deselect() }
                else { rest.insert(p) }
            }
        }
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }

    private func paste() { offset = 0; session.pasteClipboard() }

    /// The keys above the keyboard, in a row that scrolls.
    private lazy var keys: UIView = {
        let bar = UIInputView(frame: CGRect(x: 0, y: 0, width: 320, height: 50), inputViewStyle: .default)
        bar.backgroundColor = .black
        let scroll = KeyScroll(), row = UIStackView()
        scroll.showsHorizontalScrollIndicator = false
        row.spacing = 6
        func key(_ title: String, _ act: @escaping () -> Void) -> UIButton {
            var c = UIButton.Configuration.plain()
            c.attributedTitle = title.isEmpty ? nil : AttributedString(title, attributes: AttributeContainer([.font: UIFont.systemFont(ofSize: 16, weight: .medium)]))
            c.baseForegroundColor = .white
            c.background.backgroundColor = UIColor(white: 0.07, alpha: 1)
            c.background.strokeColor = UIColor(white: 1, alpha: 0.28)
            c.background.strokeWidth = 1
            c.background.cornerRadius = 0
            c.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 9, bottom: 6, trailing: 9)
            return UIButton(configuration: c, primaryAction: UIAction { _ in act() })
        }
        let c = key("ctrl") { [weak self] in self?.ctrl.toggle() }
        ctrlButton = c
        let look = UIPasteControl.Configuration()
        look.displayMode = .labelOnly
        look.cornerStyle = .fixed
        look.cornerRadius = 0
        look.baseBackgroundColor = TerminalLook.accent
        look.baseForegroundColor = .black
        let pasteKey = UIPasteControl(configuration: look)
        pasteKey.target = self
        // Next to tab, where the thumb already is.
        let hide = key("") { [weak self] in _ = self?.resignFirstResponder() }
        hide.configuration?.image = UIImage(systemName: "keyboard.chevron.compact.down")
        hide.accessibilityLabel = "Hide keyboard"
        for k in [pasteKey, key("esc") { [weak self] in self?.session.send("\u{1b}") }, key("tab") { [weak self] in self?.session.send("\t") },
                  hide, key("return") { [weak self] in self?.session.send("\r") }, key("/resume"){ [weak self] in self?.session.send("/resume\r") },
                  key("⇧tab") { [weak self] in self?.session.send("\u{1b}[Z") }, c,
                  key("↑") { [weak self] in self?.arrow("A") }, key("↓") { [weak self] in self?.arrow("B") },
                  key("←") { [weak self] in self?.arrow("D") }, key("→") { [weak self] in self?.arrow("C") },
                  key("pg↑") { [weak self] in self?.page(up: true) }, key("pg↓") { [weak self] in self?.page(up: false) }] {
            row.addArrangedSubview(k)
            let w = k === pasteKey ? 68 : ceil(k.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).width)
            k.widthAnchor.constraint(equalToConstant: max(w, 38)).isActive = true
        }
        scroll.translatesAutoresizingMaskIntoConstraints = false
        row.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(row)
        bar.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: bar.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: bar.topAnchor), scroll.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -8),
            row.centerYAnchor.constraint(equalTo: scroll.frameLayoutGuide.centerYAnchor),
            scroll.contentLayoutGuide.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor)])
        return bar
    }()
    override var inputAccessoryView: UIView? { keys }
}

/// The terminal's own look: true black for an OLED screen, and text that stands out on it.
enum TerminalLook {
    static let accent = UIColor(red: 1, green: 0.55, blue: 0.4, alpha: 1)
    /// A colour a program chose, as text on black: its hue, brought up until it reads well.
    static func readable(_ v: UInt32) -> UIColor {
        let c = [v >> 16 & 255, v >> 8 & 255, v & 255].map { Double($0) / 255 }
        let light = 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]
        let k = light < 0.58 ? min(1, (0.58 - light) / max(0.01, 1 - light)) : 0 // towards white
        let m = c.map { $0 + (1 - $0) * k }
        return UIColor(red: m[0], green: m[1], blue: m[2], alpha: 1)
    }
}

private struct TerminalRepresentable: UIViewRepresentable {
    func makeUIView(context: Context) -> TerminalUIView { TerminalUIView(frame: .zero) }
    func updateUIView(_ view: TerminalUIView, context: Context) {}
}

/// The full screen a program's terminal takes.
struct MacTerminalView: View {
    let app: MacApp
    let arguments: String
    @ObservedObject private var session = TerminalSession.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var jitReady = JITBootstrap.ready
    /// The keyboard brings the same keys with it: one row at a time.
    @State private var keyboardUp = false

    /// A Mac window's red / yellow / green buttons: close (hide), keyboard, copy everything.
    private func light(_ r: Double, _ g: Double, _ b: Double, _ label: String, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Circle().fill(Color(red: r, green: g, blue: b)).frame(width: 13, height: 13)
                .overlay(Circle().strokeBorder(.black.opacity(0.25), lineWidth: 0.5))
                .frame(width: 26, height: 30).contentShape(Rectangle())
        }
        .accessibilityLabel(label)
    }

    /// A square toolbar button, the way Terminal's toolbar has them.
    private func tool(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 12, weight: .medium)).foregroundStyle(Color(white: 0.85))
            .frame(width: 30, height: 24)
            .background(Color(white: 0.30), in: Rectangle())
            .overlay(Rectangle().strokeBorder(.white.opacity(0.12), lineWidth: 0.5))
    }

    private var toggleKeyboard: () -> Void {
        { if let v = session.view { _ = v.isFirstResponder ? v.resignFirstResponder() : v.becomeFirstResponder() } }
    }

    /// A key below the terminal: an arrow (sent the way the program asked for), or plain text.
    private func pad(_ name: String, _ text: String = "", arrow: String? = nil, wide: Bool = false) -> some View {
        Button {
            if let a = arrow { session.send(session.read { $0.appCursor } ? "\u{1b}O\(a)" : "\u{1b}[\(a)") }
            else { session.send(text) }
        } label: {
            Group {
                if name == "esc" || name == "tab" || name == "return" || name.hasPrefix("/") { Text(name).font(.system(size: 16, weight: .medium)) }
                else { Image(systemName: name).font(.system(size: 16, weight: .medium)) }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 9).frame(minWidth: wide ? 56 : 38).frame(height: 34)
            .background(Color(white: 0.07), in: Rectangle())
            .overlay(Rectangle().strokeBorder(.white.opacity(0.28), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
    }

    var body: some View {
        VStack(spacing: 0) {
            // The title bar of a macOS Terminal window.
            HStack(spacing: 0) {
                    light(1.0, 0.37, 0.34, "Hide") { dismiss() }
                    light(1.0, 0.74, 0.18, "Keyboard", toggleKeyboard)
                    light(0.16, 0.79, 0.25, "Copy everything") { session.copy(session.read { $0.allText }) }
                    HStack(spacing: 6) {
                        Image(systemName: "terminal").font(.system(size: 11, weight: .regular)).foregroundStyle(Color(white: 0.6))
                        Text(!session.status.isEmpty ? session.status
                             : "\((app.executable as NSString).lastPathComponent) — zsh — \(session.read { "\($0.cols)×\($0.rows)" })")
                            .font(.system(size: 13, weight: .medium, design: .monospaced)).foregroundStyle(Color(white: 0.82))
                            .lineLimit(1).minimumScaleFactor(0.6)
                    }
                    .frame(maxWidth: .infinity).padding(.horizontal, 6)
                    HStack(spacing: 6) {
                        Text(jitReady ? "JIT ON" : "JIT OFF")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(jitReady ? Color(red: 0.19, green: 1, blue: 0.59) : Color(red: 1, green: 0.48, blue: 0.44))
                            .padding(.horizontal, 6).frame(height: 24)
                            .overlay(Rectangle().strokeBorder((jitReady ? Color(red: 0.19, green: 1, blue: 0.59) : Color(red: 1, green: 0.48, blue: 0.44)).opacity(0.6), lineWidth: 1))
                        // Screenshots from Photos: saved, and their paths typed into Claude's prompt.
                        ScreenshotPicker { tool("photo") }.buttonStyle(.plain).accessibilityLabel("Send screenshots")
                        // Files (logs, text, PDFs…): copied to Projects/Attachments, paths typed into the prompt.
                        FilePicker { tool("paperclip") }.buttonStyle(.plain).accessibilityLabel("Send files")
                        // The system's: iOS refuses an app that reads what another copied by itself.
                        PasteButton(payloadType: String.self) { got in
                            DispatchQueue.main.async { if let t = got.first { session.paste(t) } else { session.note("Nothing to paste") } }
                        }
                        .labelStyle(.iconOnly).buttonBorderShape(.roundedRectangle(radius: 0)).controlSize(.small).tint(Color(white: 0.30))
                    }
            }
            .padding(.horizontal, 10).frame(height: 38)
            .background(LinearGradient(colors: [Color(white: 0.235), Color(white: 0.17)], startPoint: .top, endPoint: .bottom))
            Rectangle().fill(Color.black.opacity(0.9)).frame(height: 1)
            if !session.said.isEmpty {
                Text(session.said).font(.system(size: 12, design: .monospaced)).foregroundStyle(Color(white: 0.75))
                    .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10).padding(.vertical, 4).background(Color(white: 0.10))
            }
            TerminalRepresentable()
            // Answer Claude's questions without the keyboard: arrows pick, return accepts.
            if !keyboardUp {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        pad("esc", "\u{1b}")
                        pad("tab", "\t")
                        Button(action: toggleKeyboard) {
                            Image(systemName: "keyboard").font(.system(size: 16, weight: .medium)).foregroundStyle(.white)
                                .frame(width: 44, height: 34).background(Color(white: 0.07), in: Rectangle())
                                .overlay(Rectangle().strokeBorder(.white.opacity(0.28), lineWidth: 1)).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).accessibilityLabel("Keyboard")
                        ScreenshotPicker {
                            Image(systemName: "photo").font(.system(size: 16, weight: .medium)).foregroundStyle(.white)
                                .frame(width: 44, height: 34).background(Color(white: 0.07), in: Rectangle())
                                .overlay(Rectangle().strokeBorder(.white.opacity(0.28), lineWidth: 1)).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).accessibilityLabel("Send screenshots")
                        FilePicker {
                            Image(systemName: "paperclip").font(.system(size: 16, weight: .medium)).foregroundStyle(.white)
                                .frame(width: 44, height: 34).background(Color(white: 0.07), in: Rectangle())
                                .overlay(Rectangle().strokeBorder(.white.opacity(0.28), lineWidth: 1)).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).accessibilityLabel("Send files")
                        pad("return", "\r", wide: true)
                        pad("/resume", "/resume\r")
                        pad("arrow.left", arrow: "D")
                        pad("arrow.up", arrow: "A")
                        pad("arrow.down", arrow: "B")
                        pad("arrow.right", arrow: "C")
                    }
                    .padding(.horizontal, 8).padding(.vertical, 8)
                }
                .background(Color.black)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in keyboardUp = true }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in keyboardUp = false }
        .background(Color.black).preferredColorScheme(.dark)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .task {
            while !Task.isCancelled { jitReady = JITBootstrap.ready; try? await Task.sleep(nanoseconds: 1_000_000_000) }
        }
        .task {
            // Once the view knows its size, so the program starts at it.
            try? await Task.sleep(nanoseconds: 400_000_000)
            session.start(app, arguments: arguments)
        }
        .alert("Open this page?", isPresented: Binding(get: { session.asked != nil }, set: { if !$0 { session.asked = nil } }), presenting: session.asked) { url in
            Button("Open in Safari") { openURL(url) }
            Button("Copy Link") { session.copy(url.absoluteString) }
            Button("Cancel", role: .cancel) {}
        } message: { url in Text("\(app.name) wants to open \(url.host ?? "a page").") }
    }
}

/// The user's GitHub token (Mac Apps > GitHub), in the Keychain.
enum GitHubToken {
    private static let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "henge.github", kSecAttrAccount as String: "token"]
    static func read() -> String? {
        var q = query, out: CFTypeRef?
        q[kSecReturnData as String] = true
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data, let s = String(data: d, encoding: .utf8), !s.isEmpty else { return nil }
        return s
    }
    @discardableResult static func write(_ s: String) -> Bool {
        SecItemDelete(query as CFDictionary)
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return true }
        var q = query
        q[kSecValueData as String] = Data(t.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }
}
