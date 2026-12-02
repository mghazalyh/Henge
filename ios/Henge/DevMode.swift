import SwiftUI

/// The build tools of the terminal, for Dev mode: made once, on first use, sharing the terminal's tool runner.
enum DevTools {
    private static let lock = NSLock()
    private static var made: [String: ToolServer.Tool]?
    private static var localServer: ToolServer?
    private static let serverLock = NSLock()
    private static let commandQueue = DispatchQueue(label: "henge.go.tools", qos: .userInitiated)

    // Preserve the existing build server for xcodebuild/devtools.py callbacks.
    static func ensureLocalServer() -> Bool {
        let all = tools()
        serverLock.lock(); defer { serverLock.unlock() }
        if let server = localServer {
            _ = server.check()
            guard server.isOpen else { return false }
            server.export()
            return true
        }
        let server = ToolServer(tools: Array(all.values))
        guard server.start() else { return false }
        server.export()
        localServer = server
        return true
    }

    static func goCall(_ name: String, _ args: [String: Any], done: @escaping (Bool, String) -> Void) {
        commandQueue.async {
            guard ensureLocalServer() else { done(false, "Cannot start local build helper"); return }
            if ["build", "run_command", "run_program", "download", "github_download"].contains(name) {
                let seed = TerminalSession.projects.appendingPathComponent("Toolchain/bin/sh").path
                var error = [CChar](repeating: 0, count: 512)
                guard henge_tl_tools_start(seed, &error, error.count) == 0 else {
                    done(false, "Translation initialization failed: " + String(cString: error)); return
                }
            }
            let result = tools()[name]?.call(args) ?? (false, "Unknown tool")
            done(result.0, result.1)
        }
    }

    static func tools() -> [String: ToolServer.Tool] {
        lock.lock(); defer { lock.unlock() }
        TerminalSession.setupTools()
        if let made { return made }
        let all = ProjectTools.make(folder: TerminalSession.projects, home: TerminalSession.home, token: { GitHubToken.read() },
                                    run: TerminalSession.runTool, program: TerminalSession.runProgram,
                                    stop: { henge_tl_program_stop() }, stopTools: { henge_tl_tool_stop($0) }, shared: Sharing.folder) {
            HengeLog.log("macapps", "dev: \($0)")
        }
        let m = Dictionary(all.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        made = m
        return m
    }

    /// Runs one tool off the main thread and hands back its answer on it.
    static func call(_ name: String, _ args: [String: Any], done: @escaping (Bool, String) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let r = tools()[name]?.call(args) ?? (false, "No tool named \(name).")
            DispatchQueue.main.async { done(r.0, r.1) }
        }
    }
}

/// The Dev tab: pick a project, look at its files, edit one, build it, run its tests.
struct DevModeView: View {
    @State private var projects: [URL] = []
    @State private var project: URL?
    @State private var files: [String] = []
    @State private var open: String?
    @State private var text = ""
    @State private var saved = ""
    @State private var output = ""
    @State private var outputOK = true
    @State private var busy = ""
    @State private var showFiles = true
    @AppStorage("dev.testCommand") private var testCommand = "make test"

    private var changed: Bool { open != nil && text != saved }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    projectPicker
                    if project != nil {
                        fileList
                        if open != nil { editor }
                        actions
                        if !output.isEmpty || !busy.isEmpty { outputBox }
                    }
                }
                .padding(16)
            }
            .background(Desk.page)
            .navigationTitle("Dev")
        }
        .onAppear(perform: reload)
    }

    // MARK: Parts

    private var projectPicker: some View {
        HStack {
            Text("Project").font(.system(size: 15, weight: .semibold)).foregroundStyle(Desk.dim)
            Spacer()
            if projects.isEmpty {
                Text("None in Files › Foundry › Projects").foregroundStyle(Desk.faint)
            } else {
                Menu {
                    ForEach(projects, id: \.self) { p in Button(p.lastPathComponent) { choose(p) } }
                } label: {
                    Text(project?.lastPathComponent ?? "Pick one").font(.system(size: 16, weight: .bold)).foregroundStyle(Desk.accentLight)
                }
            }
            Button { reload() } label: { Image(systemName: "arrow.clockwise") }.foregroundStyle(Desk.accentLight).padding(.leading, 8)
        }
        .padding(12).background(Desk.card, in: Rectangle())
    }

    private var fileList: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { showFiles.toggle() } label: {
                HStack {
                    Text("Files (\(files.count))").font(.system(size: 15, weight: .semibold)).foregroundStyle(Desk.text)
                    Spacer()
                    Image(systemName: showFiles ? "chevron.up" : "chevron.down").foregroundStyle(Desk.dim)
                }.padding(12)
            }
            if showFiles {
                ForEach(files, id: \.self) { f in
                    Button { openFile(f) } label: {
                        Text(f).font(.system(size: 14, design: .monospaced))
                            .foregroundStyle(f == open ? Desk.accentLight : Desk.text)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12).padding(.vertical, 7)
                    }
                    Rectangle().fill(Desk.hairline).frame(height: 1)
                }
            }
        }
        .background(Desk.card, in: Rectangle())
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(open ?? "").font(.system(size: 14, weight: .semibold, design: .monospaced)).foregroundStyle(Desk.dim).lineLimit(1)
                Spacer()
                if changed { Text("not saved").font(.system(size: 13)).foregroundStyle(Desk.warn) }
                Button("Save") { save() }.disabled(!changed).foregroundStyle(changed ? Desk.accentLight : Desk.faint)
            }
            TextEditor(text: $text)
                .font(.system(size: 13, design: .monospaced))
                .autocorrectionDisabled(true)
                .textInputAutocapitalization(.never)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 320)
                .padding(6)
                .background(Desk.raised, in: Rectangle())
        }
        .padding(12).background(Desk.card, in: Rectangle())
    }

    private var actions: some View {
        VStack(spacing: 10) {
            Button(busy == "build" ? "Building…" : "Build") { build() }
                .buttonStyle(DeskButtonStyle(enabled: busy.isEmpty)).disabled(!busy.isEmpty)
            HStack {
                Text("Tests:").foregroundStyle(Desk.dim)
                TextField("command", text: $testCommand)
                    .font(.system(size: 14, design: .monospaced))
                    .autocorrectionDisabled(true).textInputAutocapitalization(.never)
                    .padding(8).background(Desk.raised, in: Rectangle())
            }
            Button(busy == "test" ? "Running tests…" : "Run Tests") { runTests() }
                .buttonStyle(DeskButtonStyle(enabled: busy.isEmpty && !testCommand.isEmpty)).disabled(!busy.isEmpty || testCommand.isEmpty)
        }
    }

    private var outputBox: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Rectangle().fill(!busy.isEmpty ? Desk.warn : (outputOK ? Desk.good : Desk.bad)).frame(width: 10, height: 10)
                Text(!busy.isEmpty ? "Working…" : (outputOK ? "Done" : "Failed")).font(.system(size: 15, weight: .bold))
                    .foregroundStyle(!busy.isEmpty ? Desk.warn : (outputOK ? Desk.good : Desk.bad))
                Spacer()
                if busy.isEmpty { Button("Clear") { output = "" }.foregroundStyle(Desk.dim) }
            }
            ScrollView(.horizontal) {
                Text(output).font(.system(size: 12, design: .monospaced)).foregroundStyle(Desk.text).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(8).background(Desk.raised, in: Rectangle())
        }
        .padding(12).background(Desk.card, in: Rectangle())
    }

    // MARK: Doing

    private func reload() {
        projects = ProjectTools.projects(in: TerminalSession.projects)
        if let p = project, projects.contains(p) { files = Self.list(p) } else if let first = projects.first { choose(first) } else { project = nil; files = [] }
    }

    private func choose(_ p: URL) {
        if changed { save() }
        project = p; open = nil; text = ""; saved = ""; output = ""
        files = Self.list(p)
    }

    /// Text files of the project, without build output and hidden folders; at most 500.
    static func list(_ root: URL) -> [String] {
        let fm = FileManager.default
        guard let e = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey], options: [.skipsHiddenFiles]) else { return [] }
        let skip: Set<String> = ["build", "out", "node_modules", "DerivedData"]
        let base = root.standardizedFileURL.path + "/"
        var got: [String] = []
        for case let u as URL in e {
            let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            if v?.isDirectory == true { if skip.contains(u.lastPathComponent) || u.pathExtension == "bak" { e.skipDescendants() }; continue }
            if (v?.fileSize ?? 0) > 1_000_000 { continue }
            let path = u.standardizedFileURL.path
            got.append(path.hasPrefix(base) ? String(path.dropFirst(base.count)) : u.lastPathComponent)
            if got.count >= 500 { break }
        }
        return got.sorted()
    }

    private func openFile(_ f: String) {
        guard let p = project else { return }
        if changed { save() }
        let u = p.appendingPathComponent(f)
        guard let d = try? Data(contentsOf: u), let s = String(data: d, encoding: .utf8) else {
            output = "\(f) is not a text file."; outputOK = false; return
        }
        open = f; text = s; saved = s
    }

    private func save() {
        guard let p = project, let f = open else { return }
        do {
            try text.write(to: p.appendingPathComponent(f), atomically: true, encoding: .utf8)
            saved = text
        } catch {
            output = "Could not save \(f): \(error.localizedDescription)"; outputOK = false
        }
    }

    private func build() {
        guard let p = project else { return }
        if changed { save() }
        busy = "build"; output = "Building \(p.lastPathComponent)…"
        DevTools.call("build", ["project": p.lastPathComponent]) { ok, t in busy = ""; outputOK = ok; output = t }
    }

    private func runTests() {
        guard let p = project else { return }
        if changed { save() }
        busy = "test"; output = "$ \(testCommand)"
        DevTools.call("run_command", ["command": testCommand, "folder": p.lastPathComponent, "timeout_seconds": 1800]) { ok, t in
            busy = ""; outputOK = ok; output = "$ \(testCommand)\n" + t
        }
    }
}
