import SwiftUI
import AppKit
import QuartzCore

struct VeilApp: App {
    @State private var store: ServerStore
    @State private var connection = ConnectionManager()
    @State private var pinger = PingTester()
    @State private var loc: Loc
    @State private var control = ControlServer()
    @State private var updater = UpdateChecker()
    @State private var menuBar = MenuBarController()
    @State private var widgetBridge = WidgetBridge()
    @State private var deepLink = DeepLinkCoordinator()
    @State private var hiddenStartupAttempt: UUID?
    @State private var startupNotice: String?
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    /// Startup needs to be able to raise the update window when the previous
    /// install left a failure behind.
    @Environment(\.openWindow) private var openWindow

    init() {
        let store = ServerStore()
        _store = State(initialValue: store)
        _loc = State(initialValue: Loc(language: store.settings.language))
    }

    var body: some Scene {
        VeilMainWindow {
            ContentView()
                .hideWindowTitle()
                .veilEnvironment(store: store, connection: connection,
                                 pinger: pinger, loc: loc, control: control,
                                 updater: updater)
                .environment(deepLink)
                .frame(minWidth: CompactLayout.minimumWidth, minHeight: 520)
                .onAppear { startUp() }
                .alert(loc("Auto-connect on launch"),
                       isPresented: Binding(get: { startupNotice != nil },
                                            set: { if !$0 { startupNotice = nil } })) {
                    Button("OK") { startupNotice = nil }
                } message: { Text(startupNotice ?? "") }
        }
        .windowResizability(.contentSize)
        .onChange(of: store.settings.showMenuBarIcon) { _, visible in
            menuBar.setVisible(visible)
        }
        .onChange(of: connection.state) { _, state in
            guard let attempt = hiddenStartupAttempt, state != .connecting else { return }
            hiddenStartupAttempt = nil
            if case .failed = state, connection.connectionAttempt == attempt {
                revealStartupFailure()
            }
        }
        .onChange(of: connection.isConnected) { _, connected in
            let degraded = connection.degradedReason != nil || connection.proxyRestoreError != nil
            menuBar.setConnected(connected, degraded: degraded)
        }
        .onChange(of: store.settings.autoUpdateOnlyWhileTUN
                  && SubscriptionService.canAutoUpdate(store, connection: connection)) { _, ready in
            guard ready, appDelegate.instanceLock.isPrimary else { return }
            Task {
                guard store.settings.autoUpdateOnlyWhileTUN else { return }
                await SubscriptionService.refreshDue(store, connection: connection)
            }
        }
        .onChange(of: connection.degradedReason) { _, _ in
            let degraded = connection.degradedReason != nil || connection.proxyRestoreError != nil
            menuBar.setConnected(connection.isConnected, degraded: degraded)
        }
        .onChange(of: connection.proxyRestoreError) { _, _ in
            let degraded = connection.degradedReason != nil || connection.proxyRestoreError != nil
            menuBar.setConnected(connection.isConnected, degraded: degraded)
        }
        .commands {
            VeilCommands(loc: loc, updater: updater, store: store)
        }

        // Settings is a window of its own rather than a sheet: a long form no
        // longer hangs off the edges of a main window the user made small.
        //
        // Settings is a resizable NavigationSplitView window rather than the
        // SwiftUI `Settings` scene, so multiple views and commands can open it
        // directly via `openWindow(id: WindowID.settings)` and size it freely.
        Window(loc("Settings"), id: WindowID.settings) {
            SettingsView()
                .onAppear { appDelegate.windowRequested = true }
                .veilEnvironment(store: store, connection: connection,
                                 pinger: pinger, loc: loc, control: control,
                                 updater: updater)
        }
        .defaultSize(width: 820, height: 640)

        Window(loc("About Northwake"), id: WindowID.about) {
            AboutWindow()
                .onAppear { appDelegate.windowRequested = true }
                .veilEnvironment(store: store, connection: connection,
                                 pinger: pinger, loc: loc, control: control,
                                 updater: updater)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)

        Window(loc("Software Update"), id: WindowID.update) {
            UpdateWindow()
                .onAppear { appDelegate.windowRequested = true }
                .veilEnvironment(store: store, connection: connection,
                                 pinger: pinger, loc: loc, control: control,
                                 updater: updater)
        }
        .windowResizability(.contentSize)
    }

    /// Everything that has to happen once, when the main window first appears.
    ///
    /// `onAppear` fires again every time the window is reopened from the menu
    /// bar. Running all of this a second time tore the live TUN core down (the
    /// crash cleanup below cannot tell a leftover tunnel from the current one),
    /// reconnected on top of a working connection — so the guard is essential.
    private func startUp() {
        guard !appDelegate.didStartUp else {
            appDelegate.windowRequested = true
            return
        }
        appDelegate.didStartUp = true
        loc.language = store.settings.language
        store.settings.appearance.applyToApp()
        ThemeDissolve.warmUp()
        connection.loc = loc
        connection.bind(store)
        pinger.onPingBatchFinished = { [weak store, weak pinger] servers, tunActive in
            guard let store, let pinger, store.settings.detectExitCountryOnPing else { return }
            let missing = servers.filter { server in
                guard let reading = pinger.latency(for: server.id), reading != nil else { return false }
                return store.annotation(for: server.id).exitCountry == nil
            }
            guard !missing.isEmpty else { return }
            pinger.detectCountries(missing, tunActive: tunActive) { [weak store] detected in
                store?.recordExitCountries(detected)
            }
        }
        NotificationManager.installDelegate()
        control.onLog = { [weak connection] line in
            connection?.appendLog(line)
        }
        let isPrimary = appDelegate.instanceLock.acquire()
        control.ownsSocket = isPrimary
        // The HTTP API and its bearer token are gone; the socket needs neither.
        _ = Keychain.remove(account: KeychainAccount.legacyAPIToken)
        appDelegate.store = store
        DockIcon.setHidden(store.settings.hideDockIcon)
        appDelegate.connection = connection
        menuBar.configure(store: store, connection: connection, loc: loc) { [appDelegate, openWindow] in
            appDelegate.windowRequested = true
            openWindow(id: WindowID.main)
        }
        appDelegate.bindSubscriptionHandler { [weak appDelegate, deepLink, openWindow] subscription in
            appDelegate?.windowRequested = true
            deepLink.enqueue(subscription)
            openWindow(id: WindowID.main)
            NSApp.activate()
        }
        if store.settings.notifyOnConnect {
            NotificationManager.requestAuthorization()
        }
        // A second instance must never mistake the live tunnel for crash leftovers.
        if isPrimary {
            let startup = NorthwakeStartup.capture(store, connection)
            let (available, hidden) = launchPresentation(startup)
            if hidden {
                DispatchQueue.main.async {
                    // A link may have been received AND consumed since the first
                    // check. An explicit open or a manual action always wins.
                    guard startup == .capture(store, connection),
                          !startup.enabled || connection.waitingForAutoConnect,
                          launchPresentation(startup).hidden else { return }
                    NSApp.hide(nil)
                }
            }
            startup.beginPrimary(connection: connection, cleanup: {
                let errors = SystemProxy.restoreAfterCrashDetailed()
                TunManager.emergencyCleanup()
                return errors
            }) { restoreErrors in
                defer {
                    if connection.pendingStartupAttempt == startup.attempt {
                        connection.pendingStartupAttempt = nil
                    }
                }
                if !restoreErrors.isEmpty {
                    let summary = restoreErrors.map(\.message).joined(separator: " | ")
                    connection.setProxyRestoreError(summary)
                    connection.logEvent(.warn, component: .proxy,
                                        "could not restore saved system proxy settings after previous session",
                                        fields: [("error", summary)])
                    if hidden { revealStartupFailure() }
                } else if startup.enabled {
                    await autoConnect(startup, available: available, hidden: hidden)
                }
            } enableCommands: {
                control.sync(settings: store.settings, store: store, connection: connection)
                widgetBridge.start(store: store, connection: connection, pinger: pinger)
                appDelegate.bindWidgetBridge(widgetBridge)
            }
        } else {
            connection.logEvent(.info, component: .app,
                                "another Northwake instance is running — skipping crash cleanup and auto-connect")
        }
        SubscriptionFetcher.purgeLegacyCache()
        if isPrimary {
            Task { await SubscriptionService.refreshDue(store, connection: connection) }
        }
        // Warm the process catalog so the control API's /v1/apps has data
        // before the picker is ever opened.
        Task { await ProcessCatalog.shared.reload() }
        // Auto-download geo .dat files if the active preset needs them and
        // they're missing (first launch).
        if store.settings.routingPreset.needsGeoAssets,
           !GeoAssetManager.shared.hasAssets {
            Task {
                await GeoAssetManager.shared.download(
                    source: store.settings.geoSource,
                    customGeoip: store.settings.customGeoipURL,
                    customGeosite: store.settings.customGeositeURL)
            }
        }
        // Keep the community rule lists fresh in the background.
        Task { await CommunityListManager.shared.refreshDue(store.settings) }
        // Open the update window whenever a background check (on launch or
        // scheduled) discovers a newer release or starts downloading it.
        updater.onPresentUpdate = { [openWindow] in
            openWindow(id: WindowID.update)
        }
        // An install runs after this process is gone, so a failed one can only
        // be reported by the launch that follows it. Checked before the next
        // check is scheduled, which would otherwise offer the same update
        // again with no hint of why the last attempt did nothing.
        if updater.reportPreviousInstall() {
            openWindow(id: WindowID.update)
        } else {
            updater.checkOnLaunch()
        }
        scheduleBackgroundRefresh()
    }

    private func startupServerExists(_ id: UUID) -> Bool {
        // Avoid flattening a large subscription list on every Wi-Fi tick.
        // Fall back to the store's group resolver for a pinned group.
        store.subscriptions.contains { $0.servers.contains { $0.id == id } }
            || store.server(withID: id) != nil
    }

    private func launchPresentation(_ startup: NorthwakeStartup) -> (available: Bool, hidden: Bool) {
        startup.presentation(
            startHidden: UserDefaults.standard.bool(forKey: "northwake.startHidden"),
            showMenuBarIcon: store.settings.showMenuBarIcon,
            hasPendingDeepLink: deepLink.pendingSubscription != nil,
            windowRequested: appDelegate.windowRequested,
            serverExists: startupServerExists
        )
    }

    /// Login can precede Wi-Fi. Reuse the path monitor without sending probes or
    /// initiating a second connection after a user has disconnected.
    private func autoConnect(_ startup: NorthwakeStartup, available: Bool, hidden: Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(120))
        while !Task.isCancelled, connection.pendingStartupAttempt == startup.attempt {
            let action = startup.action(
                current: .capture(store, connection),
                state: connection.state, available: available,
                pathObserved: connection.observedInitialPath,
                reachable: connection.isNetworkSatisfied && !connection.isSleeping,
                expired: ContinuousClock.now >= deadline,
                serverExists: startupServerExists)
            switch action {
            case .cancel:
                return
            case .wait:
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                continue
            case .connect(let id):
                if let server = store.server(withID: id) {
                    let accepted = connection.connectAndRemember(to: server)
                    if hidden {
                        if accepted { hiddenStartupAttempt = connection.connectionAttempt }
                        else { revealStartupFailure() }
                    }
                    return
                }
                fallthrough
            case .missing:
                startupNotice = loc.northwake(
                    "The startup server is unavailable. Select a server in Northwake settings.",
                    "Сервер для автоподключения недоступен. Выбери сервер в настройках Northwake.")
            case .timeout:
                startupNotice = loc.northwake(
                    "No network was available for two minutes. Connect manually when you are online.",
                    "За две минуты сеть не появилась. Когда она будет доступна, подключись вручную.")
            }
            if hidden { revealStartupFailure() }
            return
        }
    }

    private func revealStartupFailure() {
        appDelegate.windowRequested = true
        openWindow(id: WindowID.main)
        DispatchQueue.main.async {
            NSApp.unhide(nil)
            DockIcon.activate()
        }
    }

    /// Keeps subscriptions, community lists and the update check fresh while
    /// the app sits in the menu bar for days.
    ///
    /// They used to be checked only at launch — and, by accident, whenever the
    /// window was reopened. The system scheduler picks the moment itself, so
    /// the work lands alongside other wake-ups instead of adding its own.
    private func scheduleBackgroundRefresh() {
        let scheduler = NSBackgroundActivityScheduler(identifier: "io.github.eg5or.northwake.mac.refresh")
        scheduler.repeats = true
        scheduler.interval = 60 * 60
        scheduler.tolerance = 15 * 60
        scheduler.qualityOfService = .utility
        let store = store
        let connection = connection
        let instanceLock = appDelegate.instanceLock
        let updater = updater
        scheduler.schedule { completion in
            let done = SchedulerCompletion(completion)
            Task { @MainActor in
                if instanceLock.isPrimary {
                    await SubscriptionService.refreshDue(store, connection: connection)
                }
                await CommunityListManager.shared.refreshDue(store.settings)
                updater.checkInBackgroundIfDue()
                done.finish()
            }
        }
        appDelegate.refreshScheduler = scheduler
    }
}

/// Carries the scheduler's completion handler across to the main actor.
private final class SchedulerCompletion: @unchecked Sendable {
    private let handler: NSBackgroundActivityScheduler.CompletionHandler
    init(_ handler: @escaping NSBackgroundActivityScheduler.CompletionHandler) {
        self.handler = handler
    }
    func finish() { handler(.finished) }
}

extension EnvironmentValues {
    /// True while the user selected the true-black AMOLED theme.
    @Entry var isAMOLED: Bool = false
}

/// Injects the app-wide observable objects and the appearance/writing-direction
/// settings every window needs, so a new window is one modifier away from
/// behaving like the main one.
private struct VeilEnvironment: ViewModifier {
    let store: ServerStore
    let connection: ConnectionManager
    let pinger: PingTester
    let loc: Loc
    let control: ControlServer
    let updater: UpdateChecker

    private var isAMOLED: Bool {
        store.settings.appearance == .amoled
    }

    func body(content: Content) -> some View {
        content
            .amoledSurface()
            .environment(store)
            .environment(connection)
            .environment(pinger)
            .environment(loc)
            .environment(control)
            .environment(updater)
            .environment(\.isAMOLED, isAMOLED)
            .environment(\.layoutDirection, loc.isRTL ? .rightToLeft : .leftToRight)
            .onChange(of: store.settings.appearance, initial: true) { _, newValue in
                newValue.applyToApp()
            }
    }
}

extension AppAppearance {
    /// Drives `NSApp.appearance` directly rather than SwiftUI's
    /// `.preferredColorScheme`, which sticks on macOS when returning to `.system`
    /// (`nil`) and updates AppKit chrome / Liquid Glass out of sync with SwiftUI.
    @MainActor
    func applyToApp() {
        let target: NSAppearance? = switch self {
        case .system:        nil
        case .light:         NSAppearance(named: .aqua)
        case .dark, .amoled: NSAppearance(named: .darkAqua)
        }
        if NSApp.appearance?.name != target?.name {
            NSApp.appearance = target
        }
    }
}

/// Transitions visible windows smoothly across appearance or language changes
/// by capturing a whole-window snapshot before applying the new state atomically
/// underneath.
///
/// - `dissolve`: Telegram-style Metal particle dissolve radiating from the
///   pointer (falls back to `run` if Metal is unavailable).
/// - `run`: smooth alpha crossfade for language switches.
@MainActor
enum WindowCrossfade {
    private static let overlayID = ThemeDissolve.overlayID

    static func dissolve(duration: TimeInterval = 0.50, apply: () -> Void) {
        let mouseScreen = NSEvent.mouseLocation
        var handles: [ThemeDissolve.DissolveHandle] = []
        var fallbackOverlays: [NSImageView] = []

        for window in NSApp.windows where window.isVisible && !window.isMiniaturized {
            guard let host = window.contentView?.superview ?? window.contentView else { continue }
            if ThemeDissolve.isFreshOverlayActive(on: host) { continue }
            host.subviews.filter { $0.identifier == overlayID }.forEach { $0.removeFromSuperview() }

            guard let shot = ThemeDissolve.capture1x(of: host, window: window) else { continue }

            let mouseWin = window.convertPoint(fromScreen: mouseScreen)
            let pt = host.convert(mouseWin, from: nil)
            let hw = max(host.bounds.width, 1)
            let hh = max(host.bounds.height, 1)
            let originUV = SIMD2<Float>(
                Float(pt.x / hw),
                Float(host.isFlipped ? (pt.y / hh) : (1.0 - pt.y / hh))
            )

            if let handle = ThemeDissolve.install(on: host,
                                                  above: nil,
                                                  frame: host.bounds,
                                                  rep: shot.rep,
                                                  fallbackBG: shot.fallbackBG,
                                                  originUV: originUV,
                                                  duration: duration) {
                handles.append(handle)
                continue
            }

            let image = NSImage(size: host.bounds.size)
            image.addRepresentation(shot.rep)
            let overlay = makeFallbackOverlay(image: image, bounds: host.bounds)
            host.addSubview(overlay, positioned: .above, relativeTo: nil)
            fallbackOverlays.append(overlay)
        }

        apply()

        // Let AppKit + SwiftUI flush the new appearance one display cycle
        // underneath the frozen frame 0 before unpausing the dissolve clock.
        if !handles.isEmpty {
            let capturedHandles = handles
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) {
                for handle in capturedHandles {
                    handle.begin()
                }
            }
        }
        fadeOut(fallbackOverlays, duration: 0.24)
    }

    static func run(duration: TimeInterval = 0.24, apply: () -> Void) {
        var overlays: [NSImageView] = []

        for window in NSApp.windows where window.isVisible && !window.isMiniaturized {
            guard let host = window.contentView?.superview ?? window.contentView else { continue }
            host.subviews.filter { $0.identifier == overlayID }.forEach { $0.removeFromSuperview() }

            guard let shot = ThemeDissolve.capture1x(of: host, window: window) else { continue }
            let image = NSImage(size: host.bounds.size)
            image.addRepresentation(shot.rep)

            let overlay = makeFallbackOverlay(image: image, bounds: host.bounds)
            host.addSubview(overlay, positioned: .above, relativeTo: nil)
            overlays.append(overlay)
        }

        apply()
        fadeOut(overlays, duration: duration)
    }

    private static func makeFallbackOverlay(image: NSImage, bounds: NSRect) -> NSImageView {
        let overlay = NonInteractiveImageView(frame: bounds)
        overlay.identifier = overlayID
        overlay.image = image
        overlay.imageScaling = .scaleAxesIndependently
        overlay.autoresizingMask = [.width, .height]
        overlay.wantsLayer = true
        overlay.alphaValue = 1
        return overlay
    }

    private static func fadeOut(_ overlays: [NSImageView], duration: TimeInterval) {
        guard !overlays.isEmpty else { return }
        let captured = overlays
        DispatchQueue.main.async {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = duration
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                for overlay in captured {
                    overlay.animator().alphaValue = 0
                }
            }, completionHandler: {
                MainActor.assumeIsolated {
                    for overlay in captured {
                        overlay.removeFromSuperview()
                    }
                }
            })
        }
    }

    private final class NonInteractiveImageView: NSImageView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// Applies a pure-black canvas and matching `NSWindow` chrome when AMOLED mode
/// is active, restoring the system defaults when the user switches away.
private struct AMOLEDSurfaceModifier: ViewModifier {
    @Environment(\.isAMOLED) private var isAMOLED

    func body(content: Content) -> some View {
        content
            .background {
                ZStack {
                    if isAMOLED {
                        Color.black.ignoresSafeArea()
                    }
                    AMOLEDWindowStyler(enabled: isAMOLED)
                }
                .transaction { $0.animation = nil }
            }
    }
}

/// Hides the default grey `Form` / `List` backing in AMOLED mode so pure black
/// shows through behind grouped cards and rows.
private struct AMOLEDScrollBackgroundModifier: ViewModifier {
    @Environment(\.isAMOLED) private var isAMOLED

    func body(content: Content) -> some View {
        content
            .scrollContentBackground(isAMOLED ? .hidden : .automatic)
            .background(
                Color.black
                    .opacity(isAMOLED ? 1 : 0)
                    .ignoresSafeArea()
                    .transaction { $0.animation = nil }
            )
    }
}

/// Syncs the hosting `NSWindow`'s background color and titlebar transparency
/// with the AMOLED setting so the titlebar never leaves a grey band above a
/// pitch-black window.
private struct AMOLEDWindowStyler: NSViewRepresentable {
    let enabled: Bool

    func makeNSView(context: Context) -> StylerView {
        let view = StylerView()
        view.enabled = enabled
        return view
    }

    func updateNSView(_ nsView: StylerView, context: Context) {
        nsView.enabled = enabled
        nsView.apply()
    }

    final class StylerView: NSView {
        var enabled = false
        private var originalTitlebarTransparent: Bool?
        private var originalSeparatorStyle: NSTitlebarSeparatorStyle?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        func apply() {
            guard let window else { return }
            if originalTitlebarTransparent == nil {
                originalTitlebarTransparent = window.titlebarAppearsTransparent
            }
            if originalSeparatorStyle == nil {
                originalSeparatorStyle = window.titlebarSeparatorStyle
            }
            window.backgroundColor = enabled ? .black : .windowBackgroundColor
            if enabled {
                window.titlebarAppearsTransparent = true
                window.titlebarSeparatorStyle = .none
            } else {
                // Windows with a hidden title own their transparent,
                // separator-free titlebar across all themes.
                if window.titleVisibility != .hidden {
                    if let original = originalTitlebarTransparent {
                        window.titlebarAppearsTransparent = original
                    }
                    if let originalSep = originalSeparatorStyle {
                        window.titlebarSeparatorStyle = originalSep
                    }
                }
            }
        }
    }
}

/// Keeps the standard native titlebar height and traffic-light positioning
/// while hiding the title text, background tint and separator line so the
/// header card below sits on one seamless window surface.
private struct HiddenWindowTitle: NSViewRepresentable {
    func makeNSView(context: Context) -> TitleHidingView { TitleHidingView() }

    func updateNSView(_ nsView: TitleHidingView, context: Context) {
        nsView.apply()
    }

    final class TitleHidingView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        func apply() {
            guard let window else { return }
            if window.titleVisibility != .hidden {
                window.titleVisibility = .hidden
            }
            if !window.titlebarAppearsTransparent {
                window.titlebarAppearsTransparent = true
            }
            if window.titlebarSeparatorStyle != .none {
                window.titlebarSeparatorStyle = .none
            }
        }
    }
}

extension View {
    func hideWindowTitle() -> some View {
        background(HiddenWindowTitle())
    }
    func veilEnvironment(store: ServerStore, connection: ConnectionManager,
                         pinger: PingTester, loc: Loc, control: ControlServer,
                         updater: UpdateChecker) -> some View {
        modifier(VeilEnvironment(store: store, connection: connection,
                                 pinger: pinger, loc: loc, control: control,
                                 updater: updater))
    }

    func amoledSurface() -> some View {
        modifier(AMOLEDSurfaceModifier())
    }

    func amoledScrollBackground() -> some View {
        modifier(AMOLEDScrollBackgroundModifier())
    }
}

/// Only the frontmost main window publishes these commands. A missing
/// action disables its menu item and shortcut, including in other windows.
struct MainWindowActions {
    var add: (() -> Void)?
    var search: (() -> Void)?
    var refresh: (() -> Void)?
    var ping: (() -> Void)?
    var disconnect: (() -> Void)?
    var route: (() -> Void)?
    var log: (() -> Void)?
}

struct ServerListActions {
    var connect: (() -> Void)?
    var delete: (() -> Void)?
    var copyLink: (() -> Void)?
    var rename: (() -> Void)?
    var showQR: (() -> Void)?
    var listFocused: Bool
    var connected: Bool
}

extension FocusedValues {
    @Entry var mainWindowActions: MainWindowActions?
    @Entry var serverListActions: ServerListActions?
}

/// The application menu: About, Check for Updates, Settings.
///
/// The standard About panel is replaced so the version, the build and the
/// project links sit together; everything else in the menu is AppKit's own.
private struct VeilCommands: Commands {
    @FocusedValue(\.mainWindowActions) private var main
    @FocusedValue(\.serverListActions) private var list
    let loc: Loc
    let updater: UpdateChecker
    let store: ServerStore
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button(loc("Settings…")) {
                store.requestedSettingsPane = .general
                openWindow(id: WindowID.settings)
            }
                .keyboardShortcut(",", modifiers: .command)
        }
        CommandGroup(replacing: .appInfo) {
            Button(loc("About Northwake")) { openWindow(id: WindowID.about) }
            Button(loc("Check for Updates…")) {
                Task {
                    await UpdateAlert.runUserCheck(updater, loc: loc) {
                        openWindow(id: WindowID.update)
                    }
                }
            }
        }
        CommandMenu(loc("Server")) {
            Button(loc("Add Server or Subscription…")) { main?.add?() }
                .keyboardShortcut("n")
                .disabled(main?.add == nil)
            Button(loc("Search servers…")) { main?.search?() }
                .keyboardShortcut("f")
                .disabled(main?.search == nil)
            Divider()
            Button(loc("Refresh Subscriptions")) { main?.refresh?() }
                .keyboardShortcut("r")
                .disabled(main?.refresh == nil)
            Button(loc("Test Ping")) { main?.ping?() }
                .keyboardShortcut("t")
                .disabled(main?.ping == nil)
            Divider()
            Button(loc("Rename and tag…")) { list?.rename?() }
                .disabled(list?.rename == nil)
            Button(loc("Copy link")) { list?.copyLink?() }
                .disabled(list?.copyLink == nil)
            Button(loc("Show QR code")) { list?.showQR?() }
                .disabled(list?.showQR == nil)
            Divider()
            Button(loc("Delete Selected"), role: .destructive) { list?.delete?() }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(list?.delete == nil)
        }
        CommandMenu(loc("Connection")) {
            Button(list?.connected == true ? loc("Switch here") : loc("Connect")) {
                list?.connect?()
            }
            .keyboardShortcut(list?.listFocused == true ? .defaultAction : nil)
            .disabled(list?.connect == nil)
            Button(loc("Disconnect")) { main?.disconnect?() }
                .disabled(main?.disconnect == nil)
            Divider()
            Button(loc("Route & Relay Chain…")) { main?.route?() }
                .disabled(main?.route == nil)
            Button(loc("Log")) { main?.log?() }
                .disabled(main?.log == nil)
        }
        CommandGroup(after: .toolbar) {
            // Routing is a set of panes in Settings now, not a window of its
            // own; the shortcut opens it there.
            Button(loc("Routing…")) {
                store.requestedSettingsPane = .rules
                openWindow(id: WindowID.settings)
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
        }
    }
}

/// Classifies incoming `northwake://` URLs between subscription imports (`northwake://add/...`)
/// and silent desktop widget actions (`northwake://toggle`, `northwake://disconnect`, `northwake://connect/...`).
enum VeilDeepLink: Equatable {
    case addSubscription(String)
    case widget(URL)

    static func parse(_ url: URL) -> VeilDeepLink? {
        if let subscription = AddInputClassifier.subscriptionFromDeepLink(url.absoluteString) {
            return .addSubscription(subscription)
        }
        if WidgetBridge.isWidgetURL(url) {
            return .widget(url)
        }
        return nil
    }
}

/// Carries a pending `northwake://add/` subscription URL from `AppDelegate` to `ContentView`,
/// including when the app is launched cold or reopened from the menu bar tray.
@MainActor
@Observable
final class DeepLinkCoordinator {
    var pendingSubscription: String?

    func enqueue(_ subscription: String) {
        pendingSubscription = subscription
    }

    func takePendingSubscription() -> String? {
        defer { pendingSubscription = nil }
        return pendingSubscription
    }
}

/// Handles "close to tray" and clean shutdown of the tunnel on quit so the
/// network is never left routed through a stopped tunnel.
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var store: ServerStore?
    weak var connection: ConnectionManager?
    private weak var widgetBridge: WidgetBridge?
    private var pendingWidgetURLs: [URL] = []
    private var subscriptionHandler: ((String) -> Void)?
    private var pendingSubscription: String?
    /// Set once the first window has run the start-up work.
    var didStartUp = false
    var windowRequested = false
    let instanceLock = InstanceLock()
    var refreshScheduler: NSBackgroundActivityScheduler?

    @MainActor
    func bindWidgetBridge(_ bridge: WidgetBridge) {
        widgetBridge = bridge
        let urls = pendingWidgetURLs
        pendingWidgetURLs.removeAll()
        for url in urls {
            bridge.handleURL(url)
        }
    }

    @MainActor
    func bindSubscriptionHandler(_ handler: @escaping (String) -> Void) {
        subscriptionHandler = handler
        if let pending = pendingSubscription {
            pendingSubscription = nil
            handler(pending)
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in
            for url in urls {
                switch VeilDeepLink.parse(url) {
                case .addSubscription(let subscription):
                    if let handler = subscriptionHandler {
                        handler(subscription)
                    } else {
                        pendingSubscription = subscription
                    }
                case .widget(let widgetURL):
                    // A URL can come from any web page. Require local confirmation.
                    let alert = NSAlert()
                    alert.messageText = NSLocalizedString("Change VPN connection?", comment: "")
                    alert.informativeText = NSLocalizedString("An external link requested a VPN change.", comment: "")
                    alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
                    alert.addButton(withTitle: NSLocalizedString("Allow", comment: ""))
                    guard alert.runModal() == .alertSecondButtonReturn else { continue }
                    if let bridge = widgetBridge {
                        bridge.handleURL(widgetURL)
                    } else {
                        pendingWidgetURLs.append(widgetURL)
                    }
                case nil:
                    break
                }
            }
        }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Bare SPM executables (`swift run Veil`) start with `.prohibited`
        // activation policy; switch to `.regular` so macOS shows the window.
        if NSApp.activationPolicy() == .prohibited {
            NSApp.setActivationPolicy(.regular)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if Bundle.main.bundleURL.pathExtension != "app" && !(store?.settings.hideDockIcon ?? false) {
            NSApp.activate()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        windowRequested = true
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        guard let settings = store?.settings else { return false }
        return !(settings.closeToTray || settings.hideDockIcon)
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Always restore routes/proxy on quit, even if the user force-quits the
        // window, so the machine isn't left without internet.
        connection?.disconnect()
        // Teardown is queued off the main thread; it has to finish before the
        // process does, or the machine is left pointing at a dead proxy.
        ConnectionManager.waitForTransport()
        store?.flushPendingSave()
        if instanceLock.isPrimary {
            // Belt-and-suspenders: ensure any orphaned tunnel is torn down.
            TunManager.emergencyCleanup()
            instanceLock.release()
        }
    }
}

extension ConnectionManager {
    var waitingForAutoConnect: Bool {
        pendingStartupAttempt == connectionAttempt && state == .disconnected
    }

    /// Cancel only a wait, never a later manual connection.
    func cancelAutoConnect(attempt: UUID) {
        guard waitingForAutoConnect, pendingStartupAttempt == attempt else { return }
        pendingStartupAttempt = nil
    }
}

struct NorthwakeStartup: Equatable {
    let enabled: Bool
    let selection: UUID?
    let pin: String?
    let mode: TunnelMode
    let attempt: UUID

    @MainActor
    static func capture(_ store: ServerStore, _ connection: ConnectionManager) -> Self {
        // An unset pin and an explicit unpin are equivalent. A non-string
        // value is invalid and must never silently select another server.
        let pin = UserDefaults.standard.object(forKey: "northwake.pin") ?? ""
        return Self(enabled: store.settings.autoConnectOnLaunch,
                    selection: store.selectedServerID,
                    pin: pin as? String ?? "invalid",
                    mode: store.settings.mode, attempt: connection.connectionAttempt)
    }

    /// Widget startup can synchronously deliver a connect or stop command.
    /// Publish the cancellable wait first, then submit cleanup to the same FIFO
    /// as transport starts *before* opening any command entry point. Deferring
    /// submission to a Task could let cleanup tear down a newly started tunnel.
    @MainActor
    func beginPrimary(connection: ConnectionManager,
                      cleanup: @escaping @Sendable () -> [SystemProxy.ProxyError],
                      completion: @escaping @MainActor @Sendable ([SystemProxy.ProxyError]) async -> Void,
                      enableCommands: () -> Void) {
        if enabled { connection.pendingStartupAttempt = attempt }
        ConnectionManager.enqueueTransport(cleanup) { errors in
            Task { await completion(errors) }
        }
        enableCommands()
    }

    var targetID: UUID? { Self.target(enabled: enabled, selection: selection, pin: pin) }

    /// A normal launch needs the selected server. Auto-connect needs its exact
    /// target, even when a different server is still selected and available.
    func presentation(startHidden: Bool, showMenuBarIcon: Bool, hasPendingDeepLink: Bool,
                      windowRequested: Bool = false,
                      serverExists: (UUID) -> Bool) -> (available: Bool, hidden: Bool) {
        let id = enabled ? targetID : selection
        let available = id.map(serverExists) ?? false
        let hidden = startHidden && showMenuBarIcon && available && !hasPendingDeepLink && !windowRequested
        return (available, hidden)
    }

    enum Action: Equatable {
        case cancel, wait, timeout, missing, connect(UUID)
    }

    func action(current: Self, state: ConnectionState, available: Bool,
                pathObserved: Bool, reachable: Bool, expired: Bool,
                serverExists: (UUID) -> Bool = { _ in true }) -> Action {
        // Both connect and disconnect rotate the attempt, even if the state
        // is already back to disconnected when we check again.
        guard enabled, current == self, state == .disconnected else { return .cancel }
        // A refresh can remove the target while cleanup or Wi-Fi is pending.
        // Never substitute another server, even when the previous selection survives.
        guard available, let targetID, serverExists(targetID) else { return .missing }
        guard !expired else { return .timeout }
        guard pathObserved && reachable else { return .wait }
        return .connect(targetID)
    }

    // A missing pin must not silently route through an unintended exit.
    static func target(enabled: Bool, selection: UUID?, pin: String?) -> UUID? {
        guard enabled else { return nil }
        guard let pin, !pin.isEmpty else { return selection }
        return UUID(uuidString: pin)
    }
}
