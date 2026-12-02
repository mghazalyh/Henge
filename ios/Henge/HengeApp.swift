import SwiftUI
import AVFAudio

@main
struct HengeApp: App {
    /// Answers for external display scenes before iOS 27 (LegacyExternalDisplay.swift).
    @UIApplicationDelegateAdaptor(HengeAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Order matters: HengeLog takes over stderr, so the engine's and the JIT
        // allocator's first lines land in Documents/henge.log too.
        HengeLog.start()
        PhonePointer.install() // before any view adds a pointer interaction
        Desk.applyBars() // before the first tab bar is made
        HengeLog.log("boot", "address space: \(henge_largest_reservation_gb()) GB can be reserved in one piece")
        EngineTuning.apply()
        HengeLog.logFootprint("app-launch")
        JITBootstrap.noteLaunchState()
        HengeLog.log("app", "increased memory limit: \(Entitlements.increasedMemory ? "yes" : "no"); extended addressing: \(Entitlements.extendedAddressing ? "yes" : "no"); limit \(Entitlements.memoryLimitAtLaunch >> 20) MB")
        // Without the guard, a brk no debugger answers kills the app instead of failing.
        JITBootstrap.installTrapGuard()
        Microphone.configureSession()
        if Microphone.isOn { Microphone.requestPermission() }
        Machines.shared.collectImports()
        DispatchQueue.main.async { KeepAlive.start() } // once the app is up: it watches the Mac and the installer
        // The display question: does this iOS have Apple's paravirtualized graphics at all?
        for path in ["/System/Library/Frameworks/ParavirtualizedGraphics.framework/ParavirtualizedGraphics",
                     "/System/Library/PrivateFrameworks/ParavirtualizedGraphics.framework/ParavirtualizedGraphics"] {
            HengeLog.log("app", "\(path): \(dlopen(path, RTLD_LAZY) != nil ? "present" : "absent")")
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .onOpenURL { url in
                    if let link = ChatLink(url) { // never log the key
                        HengeLog.log("app", "opened with a chat key for \(link.host)")
                        NotificationCenter.default.post(name: ChatLink.notice, object: nil, userInfo: ["link": link])
                    } else {
                        HengeLog.log("app", "opened with \(url.absoluteString)") // henge:// back from LocalDevVPN
                    }
                }
        }
    }
}

struct RootView: View {
    enum Tab: Hashable { case macs, claude, chat, dev, install, settings }
    static let showDevKey = "henge.showDevTab"

    @ObservedObject private var machines = Machines.shared
    @ObservedObject private var jit = JITCoordinator.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var running: VirtualMac?
    @State private var tab = Tab.claude
    @AppStorage(DeskAppearance.key) private var appearance = DeskAppearance.system
    @AppStorage(RootView.showDevKey) private var showDevTab = true
    @State private var chatLink: ChatLink?

    var body: some View {
        ZStack {
            TabView(selection: $tab) {
                GoWorkshopView()
                    .tabItem { Label("OpenCode Go", systemImage: "hammer") }
                    .tag(Tab.claude)
                ChatTabView()
                    .tabItem { Label("Chat", systemImage: "bubble.left.and.bubble.right") }
                    .tag(Tab.chat)
                if showDevTab {
                    DevModeView()
                        .tabItem { Label("Dev", systemImage: "hammer") }
                        .tag(Tab.dev)
                }
                HomeView(running: $running, tab: $tab)
                    .tabItem { Label("Macs", systemImage: "macwindow") }
                    .tag(Tab.macs)
                InstallView()
                    .tabItem { Label("Install", systemImage: "arrow.down.circle") }
                    .tag(Tab.install)
                SettingsView()
                    .tabItem { Label("Settings", systemImage: "gearshape") }
                    .tag(Tab.settings)
            }
            .tint(Desk.accentLight)
            if let running {
                SessionView(mac: running) { self.running = nil }
                    .environment(\.colorScheme, .dark) // still dark while it fades out over a light page
                    .transition(.opacity)
            }
        }
        .background(WindowStyle(style: running != nil ? .dark : appearance.style))
        .sheet(isPresented: $jit.showSetup) { JITSetupFlow() }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            machines.collectImports()
            jit.enableAtLaunchIfAsked()
            // StikDebug can launch Henge before it attaches. A task also runs
            // on the first appearance, when there may be no phase change.
            for _ in 0..<100 {
                guard !Task.isCancelled else { return }
                if JITBootstrap.prewarmed || JITBootstrap.isLive {
                    jit.objectWillChange.send()
                    return
                }
                if JITBootstrap.debuggedFlag || JITBootstrap.canGrantOwnJIT {
                    JITBootstrap.prewarm()
                    // Readiness lives outside the observable coordinator.
                    jit.objectWillChange.send()
                    return
                }
                do { try await Task.sleep(nanoseconds: 100_000_000) }
                catch { return } // going into the background cancels this wait
            }
        }
        .onChange(of: jit.attachGeneration) { _ in JITBootstrap.prewarm() } // the built-in helper attached
        .onChange(of: showDevTab) { on in if !on && tab == .dev { tab = .claude } }
        .onReceive(NotificationCenter.default.publisher(for: ChatLink.notice)) { note in
            chatLink = note.userInfo?["link"] as? ChatLink
        }
        .alert("Save this chat key?", isPresented: Binding(get: { chatLink != nil }, set: { if !$0 { chatLink = nil } }), presenting: chatLink) { link in
            Button("Save") { link.save(); chatLink = nil; tab = .chat }
            Button("Cancel", role: .cancel) { chatLink = nil }
        } message: { link in
            Text("Chat will use the server at \(link.host) with this key. Only save it if you just scanned your own PC's QR code.")
        }
        .task { // testing only: HENGE_AUTOPILOT
            await Autopilot.run { mac in
                // A session still on screen (its Mac stopped) is closed first: the same value again would start nothing.
                guard running != nil else { running = mac; return }
                running = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { running = mac }
            }
        }
    }
}

extension View {
    /// Husk's screens are written against an iOS 15 shim; Henge needs iOS 17, so this is the real thing.
    func hengeDestination<D: Hashable, C: View>(for data: D.Type, @ViewBuilder destination: @escaping (D) -> C) -> some View {
        navigationDestination(for: data, destination: destination)
    }
}
