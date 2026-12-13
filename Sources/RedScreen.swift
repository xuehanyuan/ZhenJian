import AppKit
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    #if QA
    private let preferences = Preferences(store: UserDefaults(suiteName: "local.redscreen.qa.\(UUID().uuidString)") ?? .standard)
    #else
    private let preferences = Preferences()
    #endif
    private lazy var playback = Playback(preferences: preferences)
    private var window: NSWindow!
    private var webPlayer: WebPlayer?
    private var keyboard: Any?
    private var fullscreenTransition = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        let resource: URL
        #if QA
        resource = URL(fileURLWithPath: ProcessInfo.processInfo.environment["FRAME_QA_WEB"] ?? "", isDirectory: true)
        #else
        resource = Bundle.main.resourceURL!.appendingPathComponent("Web", isDirectory: true)
        #endif
        webPlayer = WebPlayer(playback: playback, preferences: preferences, resource: resource) { [weak self] in
            self?.toggleFullscreen()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenu()
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 770),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "帧间"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        let toolbar = NSToolbar(identifier: "FrameRoomTitlebar")
        toolbar.showsBaselineSeparator = false
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        window.titlebarSeparatorStyle = .none
        window.isMovableByWindowBackground = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.minSize = NSSize(width: 350, height: 390)
        window.collectionBehavior = .fullScreenPrimary
        window.delegate = self
        window.isReleasedWhenClosed = false
        guard let playerView = webPlayer else { return }
        window.contentView = playerView
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        keyboard = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.window.isKeyWindow,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                  !(self.window.firstResponder is NSTextView) else { return event }
            switch event.keyCode {
            case 53 where self.window.styleMask.contains(.fullScreen):
                self.toggleFullscreen()
            default:
                return event
            }
            return nil
        }
        #if QA
        verifyPlayer(window: window, playback: playback, interface: playerView)
        #endif
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if playback.add(urls) { webPlayer?.showPlayer() }
        window?.makeKeyAndOrderFront(nil)
    }

    private var keepPlayingInBackground: Bool { preferences.backgroundPlayback && playback.playing }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard keepPlayingInBackground else { return true }
        sender.orderOut(nil)
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { window.makeKeyAndOrderFront(nil) }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !keepPlayingInBackground }

    func applicationWillTerminate(_ notification: Notification) { playback.savePosition() }

    func windowWillStartLiveResize(_ notification: Notification) { webPlayer?.setLiveResize(true) }
    func windowDidEndLiveResize(_ notification: Notification) { webPlayer?.setLiveResize(false) }

    func windowWillEnterFullScreen(_ notification: Notification) { fullscreenTransition = true }
    func windowWillExitFullScreen(_ notification: Notification) { fullscreenTransition = true }
    func windowDidEnterFullScreen(_ notification: Notification) {
        fullscreenTransition = false
        webPlayer?.setFullscreen(true)
    }
    func windowDidExitFullScreen(_ notification: Notification) {
        fullscreenTransition = false
        webPlayer?.setFullscreen(false)
    }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { fullscreenTransition = false }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { fullscreenTransition = false }

    @objc private func openFile() { playback.openPanel { [weak self] in self?.webPlayer?.showPlayer() } }
    @objc private func togglePlayback() { playback.toggle() }
    @objc private func openPreferences() { webPlayer?.showPreferences() }

    @objc private func toggleFullscreen() {
        guard !fullscreenTransition else { return }
        window.toggleFullScreen(nil)
    }

    private func installMenu() {
        let menu = NSMenu()
        let appItem = NSMenuItem()
        menu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "设置…", action: #selector(openPreferences), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出帧间", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let fileItem = NSMenuItem()
        menu.addItem(fileItem)
        let fileMenu = NSMenu(title: "文件")
        fileMenu.addItem(withTitle: "打开视频…", action: #selector(openFile), keyEquivalent: "o").target = self
        fileMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu

        let viewItem = NSMenuItem()
        menu.addItem(viewItem)
        let viewMenu = NSMenu(title: "播放")
        viewMenu.addItem(withTitle: "播放或暂停", action: #selector(togglePlayback), keyEquivalent: "p").target = self
        let fullscreen = viewMenu.addItem(withTitle: "切换全屏", action: #selector(toggleFullscreen), keyEquivalent: "f")
        fullscreen.target = self
        fullscreen.keyEquivalentModifierMask = [.command, .control]
        viewItem.submenu = viewMenu
        NSApp.mainMenu = menu
    }
}

@main
struct RedScreen {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        app.run()
    }
}
