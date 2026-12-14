import SwiftUI
import UserNotifications

@main
struct SRERadarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var store = TopicStore.shared

    var body: some Scene {
        MenuBarExtra {
            RadarPanel.view()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "dot.radiowaves.left.and.right")
                Text("\(store.activeCount)")
            }
        }
        .menuBarExtraStyle(.window)
    }
}

enum RadarPanel {
    static let size = NSSize(width: 420, height: 600)
    /// The window opens wider than the design size, so that a normal row of tabs fits
    /// without sideways scrolling. Same height, so nothing is drawn bigger.
    static let windowSize = NSSize(width: 820, height: 600)

    static let minSize = NSSize(width: 360, height: 320)

    /// Fixed size for the menu bar popover and snapshots, flexible for the window.
    @ViewBuilder
    static func view(resizable: Bool = false) -> some View {
        let content = ScaledPanel(followWindow: resizable).environmentObject(TopicStore.shared)
        if resizable {
            content.frame(minWidth: minSize.width, idealWidth: size.width, maxWidth: .infinity,
                          minHeight: minSize.height, idealHeight: size.height, maxHeight: .infinity)
        } else {
            content.frame(width: size.width, height: size.height)
        }
    }
}

/// Draws the panel bigger or smaller as a whole: text, dots, spacing, everything.
/// The scale is the window size against the design size (420 x 600), times the
/// user's zoom slider. The panel is laid out at (size / scale) and then scaled up,
/// so it always fills the window exactly.
struct ScaledPanel: View {
    @EnvironmentObject var store: TopicStore
    /// true in the resizable window, false in the fixed menu bar popover.
    let followWindow: Bool

    var body: some View {
        GeometryReader { geo in
            let fit = min(geo.size.width / RadarPanel.size.width, geo.size.height / RadarPanel.size.height)
            let auto = followWindow ? min(max(fit, 0.85), 2.5) : 1
            let scale = auto * store.zoom
            ContentView()
                .frame(width: geo.size.width / scale, height: geo.size.height / scale)
                .scaleEffect(scale, anchor: .topLeading)
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
        // Reading themeName here makes the whole panel draw again when the theme changes.
        .preferredColorScheme(Theme.named(store.themeName).isDark ? .dark : .light)
    }
}

/// Shows the panel as a normal window too. A crowded menu bar (or the notch) can hide
/// the menu bar icon, so the app must not depend on it: launching the app, or opening
/// it again while it runs, always brings this window up.
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
    /// Show a notification also while the app is in front.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }

    /// A click on a notification brings the window up.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        showWindow()
        done()
    }

    private(set) static weak var shared: AppDelegate?
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self
        // Hover hints use the macOS standard delay. An earlier version stored a 3 second
        // override here, so remove it. To tune it, set NSInitialToolTipDelay (milliseconds).
        UserDefaults.standard.removeObject(forKey: "NSInitialToolTipDelay")
        if Snapshot.runIfRequested() { return }
        if Notifier.available { UNUserNotificationCenter.current().delegate = self }
        showWindow()
        // The app has no menu bar of its own, so the standard shortcuts are handled here.
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command else { return event }
            switch event.charactersIgnoringModifiers {
            case "q": NSApp.terminate(nil); return nil
            case "w": NSApp.keyWindow?.performClose(nil); return nil
            default: return event
            }
        }
    }

    // The app is a normal app with a Dock icon from the moment it starts (no LSUIElement in
    // Info.plist). That matters for desktops (Spaces): the window of an app without a Dock icon
    // can land on top of another app's full screen space and get stuck there. Switching to a
    // normal app after launch is too late: the switch is not instant, and the window was already
    // placed. A normal app's window lives on a desktop, can be dragged between desktops, and has
    // "Assign to" in its Dock menu.

    /// Either a normal window on one desktop, or pinned to all desktops (the pin button).
    func applySpaceBehavior() {
        guard let window else { return }
        // .fullScreenPrimary gives the green button its full screen behaviour.
        window.collectionBehavior = TopicStore.shared.allDesktops
            ? [.canJoinAllSpaces, .fullScreenPrimary]
            : [.managed, .participatesInCycle, .fullScreenPrimary]
    }

    /// The title bar strip takes the theme's top colour, so the window reads as one panel.
    func applyTheme() {
        guard let window else { return }
        let theme = Theme.current
        window.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        window.backgroundColor = NSColor(theme.bgTop)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return false
    }

    func showWindow() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(origin: .zero, size: RadarPanel.windowSize),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
            w.title = AppInfo.name
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            // Not movable by its background: a drag inside the panel reorders tabs instead of
            // moving the window. Move the window by the strip at the very top, as usual.
            w.isMovableByWindowBackground = false
            w.isReleasedWhenClosed = false  // closing hides it, the app keeps running
            // Transparent title bar over the same background colour: it reads as one panel.
            w.contentView = NSHostingView(rootView: RadarPanel.view(resizable: true))
            w.contentMinSize = RadarPanel.minSize
            w.setContentSize(RadarPanel.windowSize)
            w.center()
            // Remembers where you put it. A new name starts from the new, wider default once.
            w.setFrameAutosaveName("SidechannelWindow820")
            w.delegate = self
            window = w
            applyTheme()
            applySpaceBehavior()
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// `SRERadar --snapshot out.png` renders the panel to a PNG and exits.
/// Used by `make snapshot` to check the look without opening the app.
enum Snapshot {
    static func runIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--snapshot"), args.count > i + 1 else { return false }
        let output = URL(fileURLWithPath: args[i + 1])
        // Optional: --snapshot out.png <width> <height> renders the resizable window at that size.
        var size = RadarPanel.size
        if args.count > i + 3, let w = Double(args[i + 2]), let h = Double(args[i + 3]) {
            size = NSSize(width: w, height: h)
        }
        let custom = size != RadarPanel.size
        let host = NSHostingView(rootView: RadarPanel.view(resizable: custom))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: Theme.current.isDark ? .darkAqua : .aqua)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))  // off screen
        window.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { exit(1) }
            host.cacheDisplay(in: host.bounds, to: rep)
            guard let png = rep.representation(using: .png, properties: [:]),
                  (try? png.write(to: output)) != nil else { exit(1) }
            exit(0)
        }
        return true
    }
}
