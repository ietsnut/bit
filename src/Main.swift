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
                openWindow(id: "main")
                NSApp.activate()
            }
            Divider()
            Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
        } label: {
            // Working agents keep going with the window closed: the mark lights up and counts them, subagents included.
            let working = Store.shared.metas.reduce(0) { $0 + ($1.running ? 1 : 0) + runningSubs($1).count }
            // The number goes left of the mark; the menu bar sets the two tight together, so a space gives it room.
            if working > 0 { Text("\(working) ").monospacedDigit() }
            Image(nsImage: Delegate.mark)
                .opacity(working > 0 ? 1 : 0.6)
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
                    if phase == .active {
                        Store.shared.wake()
                        Store.shared.tidy()
                    }
                }
                .onOpenURL { Store.shared.pair($0.absoluteString) }
    }
}

#if os(iOS)
/// Registers for pushes and opens the session a tapped notification is about.
final class Phone: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ app: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { ok, _ in
            if ok { DispatchQueue.main.async { app.registerForRemoteNotifications() } }
        }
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
            if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
            if !CGPreflightPostEventAccess() { CGRequestPostEventAccess() }
        }
        for name in [NSWindow.didResizeNotification, NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification,
                     NSWindow.didExitFullScreenNotification, NSWindow.didEndLiveResizeNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { n in
                MainActor.assumeIsolated { (n.object as? NSWindow).map(Delegate.inset) }
            }
        }
        DispatchQueue.main.async { NSApp.windows.forEach(Delegate.inset) }
    }

    /// The window buttons sit further in than the system puts them: centered 26 pt from the top, starting 24 pt from the left.
    /// The sidebar's actions line up with them. AppKit lays them out again on resize, so this runs after each.
    static func inset(_ window: NSWindow) {
        guard !window.styleMask.contains(.fullScreen), let close = window.standardWindowButton(.closeButton),
              let bar = close.superview, let container = bar.superview else { return }
        let height: CGFloat = 52
        container.frame = NSRect(x: 0, y: window.frame.height - height, width: window.frame.width, height: height)
        for (i, kind) in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].enumerated() {
            guard let b = window.standardWindowButton(kind) else { continue }
            b.setFrameOrigin(NSPoint(x: 24 + CGFloat(i) * 20, y: (bar.frame.height - b.frame.height) / 2))
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
#endif

