import SwiftUI
import UserNotifications
#if os(macOS)
import ServiceManagement
#endif

@main
enum Main {
    static func main() {
        #if os(macOS)
        if CommandLine.arguments.contains("--host") { Daemon.run() }
        if CommandLine.arguments.contains("--register-host") { Daemon.reregister() }
        #endif
        BitApp.main()
    }
}

struct BitApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor private var phone: Phone
    #endif
    #if os(macOS)
    @NSApplicationDelegateAdaptor private var delegate: Delegate
    @Environment(\.openWindow) private var openWindow
    #endif
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        #if os(macOS)
        main.defaultSize(width: 1040, height: 720).windowStyle(.hiddenTitleBar).windowToolbarStyle(.unifiedCompact)
        MenuBarExtra {
            Button("Open Bit") {
                NSApp.setActivationPolicy(.regular)
                openWindow(id: "main")
                NSApp.activate()
            }
            Divider()
            Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
        } label: {
            // Agents keep working with the window closed: the mark lights up while any do, subagents included.
            Image(nsImage: Delegate.mark)
                .opacity(Store.shared.metas.contains(where: \.busy) ? 1 : 0.6)
        }
        #else
        main
        #endif
    }

    private var main: some Scene {
        // One window on the Mac: reopening brings it back instead of restoring a second.
        #if os(macOS)
        Window("Bit", id: "main") { content }
        #else
        WindowGroup(id: "main") { content }
        #endif
    }

    private var content: some View {
            Root()
                .themed()
                .onChange(of: phase) {
                    if phase != .active { Store.shared.flushDrafts() }
                    if phase == .active {
                        Store.shared.wake()
                        Store.shared.tidy()
                        #if os(iOS)
                        Island.shared.sync()
                        #endif
                    }
                }
                .onOpenURL { url in
                    if let id = Live.chat(url) { Store.shared.target = id } else { Store.shared.pair(url.absoluteString) }
                }
    }
}

#if os(iOS)
/// Registers for pushes and opens the session a tapped notification is about.
final class Phone: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ app: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        // Without permission too: the Live Activity needs the token, and has its own switch in Settings.
        app.registerForRemoteNotifications()
        Island.shared.watch()
        return true
    }

    func application(_ app: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        let hex = token.map { String(format: "%02x", $0) }.joined()
        Task { @MainActor in Store.shared.token = hex }
    }

    /// The app is open, so the chat list already shows what's new.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent n: UNNotification) async -> UNNotificationPresentationOptions {
        []
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive r: UNNotificationResponse) async {
        let id = r.notification.request.content.userInfo["session"] as? String
        await MainActor.run { Store.shared.target = id }
    }
}
#endif

#if os(macOS)
final class Delegate: NSObject, NSApplicationDelegate {
    static let mark: NSImage = {
        let image = NSImage(named: "Mark")!.copy() as! NSImage
        image.size = NSSize(width: 16, height: 16 * 108.89 / 106.96)
        image.isTemplate = true
        return image
    }()

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !Store.demo {
            if SMAppService.mainApp.status != .enabled { try? SMAppService.mainApp.register() }
            // Request once per user. After a denial, desktop tools direct the user to Settings.
            let defaults = UserDefaults.standard
            let asked = "didCheckScreenRecordingAtFirstLaunch"
            if !defaults.bool(forKey: asked) {
                defaults.set(true, forKey: asked)
                if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
            }
            if !defaults.bool(forKey: "didCheckAccessibilityAtFirstLaunch") {
                defaults.set(true, forKey: "didCheckAccessibilityAtFirstLaunch")
                if !CGPreflightPostEventAccess() { CGRequestPostEventAccess() }
            }
        }
        for name in [NSWindow.didResizeNotification, NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification,
                     NSWindow.didExitFullScreenNotification, NSWindow.didEndLiveResizeNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { n in
                MainActor.assumeIsolated { (n.object as? NSWindow).map(Delegate.inset) }
            }
        }
        for name in [NSWindow.willCloseNotification, NSWindow.didBecomeKeyNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                DispatchQueue.main.async { Delegate.dock() }
            }
        }
        DispatchQueue.main.async { NSApp.windows.forEach(Delegate.inset) }
    }

    /// Close and minimize only, tucked into the corner: centered 26 pt from the top and 26 pt from the left, the
    /// same as the sidebar's actions from its right edge. AppKit lays them out again on resize, so this runs after each.
    static func inset(_ window: NSWindow) {
        guard !window.styleMask.contains(.fullScreen), let close = window.standardWindowButton(.closeButton),
              let bar = close.superview, let container = bar.superview else { return }
        let height: CGFloat = 52
        container.frame = NSRect(x: 0, y: window.frame.height - height, width: window.frame.width, height: height)
        // Hiding the zoom button lays the bar out again, after this: place the others once more when it's done.
        if let zoom = window.standardWindowButton(.zoomButton), !zoom.isHidden {
            zoom.isHidden = true
            DispatchQueue.main.async { inset(window) }
        }
        for (i, kind) in [NSWindow.ButtonType.closeButton, .miniaturizeButton].enumerated() {
            guard let b = window.standardWindowButton(kind) else { continue }
            b.setFrameOrigin(NSPoint(x: 26 - b.frame.width / 2 + CGFloat(i) * 20, y: (bar.frame.height - b.frame.height) / 2))
        }
    }

    /// Closing the window leaves no trace but the menu bar mark (the agents keep working in the host); opening it
    /// brings back the Dock icon.
    static func dock() {
        let open = NSApp.windows.contains { $0.isVisible && $0.styleMask.contains(.titled) && !($0 is NSPanel) }
        let policy: NSApplication.ActivationPolicy = open ? .regular : .accessory
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }

    func applicationWillTerminate(_ notification: Notification) { MainActor.assumeIsolated { Store.shared.flushDrafts() } }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
#endif

