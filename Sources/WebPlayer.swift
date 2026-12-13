import AppKit
import AVFoundation
import Combine
import UniformTypeIdentifiers
import WebKit
import VLCKit

@MainActor
final class WebPlayer: NSView, WKScriptMessageHandler, WKNavigationDelegate {
    private let playback: Playback
    private let preferences: Preferences
    private let fullscreenAction: () -> Void
    private let browser: PlayerBrowser
    private let videoClip = NSView()
    private var displayed: PreparedVideo?
    private weak var compatibilitySurface: NSView?
    private var visibleSurface: NSView?
    private var visibleMedia: PreparedVideo?
    private var pendingSurface: NSView?
    private var frameReadiness: NSKeyValueObservation?
    private var frameWait: Task<Void, Never>?
    private var timeControl: AnyCancellable?
    private let grip = WindowGrip()
    private let backdropBlur = NSVisualEffectView()
    private let background = NSView()
    private let picture = CALayer()
    private var displayedPicture: NSImage?
    private var observations = Set<AnyCancellable>()
    private var windowVisibility: AnyCancellable?
    private var available = false
    private var initialStateIsCurrent = false
    private var liveResize = false
    private var pendingPreferences = false
    private var pendingPlayer = false
    private var homeVisible = true
    private var queuedPublish = false
    private var sentLists: (queue: Int, library: Int, favorites: Int, albums: Int)?
    private var favoritePaths = Set<String>()
    private var fullscreen = false
    private var stage: CGRect?
    private var stageRadius: CGFloat = 0
    private var stageExpanded = false
    private weak var lightsWindow: NSWindow?
    private var lightsOriginal: [(button: NSButton, hidden: Bool)] = []
    private var lightsTracking: NSTrackingArea?
    private var lightsMonitor: Any?
    private var lightsTimer: Timer?
    private var lightsDeadline: TimeInterval = 0
    private var lightsAcceptsMoved = false
    private var lightsHidden = false
    private var pointerOutsideWindow = false
    private let lightsIdleInterval: TimeInterval = 2.8
    private var libraryError = ""
    private var missingVideo: (url: URL, position: Double?)?
    private var libraryLocationRevision = 0

    init(playback: Playback, preferences: Preferences, resource: URL, fullscreenAction: @escaping () -> Void) {
        self.playback = playback
        self.preferences = preferences
        self.fullscreenAction = fullscreenAction
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(LocalAssets(root: resource, preferences: preferences), forURLScheme: "frame-app")
        config.websiteDataStore = .nonPersistent()
        browser = PlayerBrowser(frame: .zero, configuration: config)
        super.init(frame: .zero)
        wantsLayer = true
        backdropBlur.material = .hudWindow
        backdropBlur.blendingMode = .behindWindow
        backdropBlur.state = .active
        backdropBlur.isHidden = true
        addSubview(backdropBlur)
        background.wantsLayer = true
        addSubview(background)
        picture.contentsGravity = .resizeAspectFill
        picture.masksToBounds = true
        background.layer?.addSublayer(picture)
        videoClip.wantsLayer = true
        videoClip.layer?.masksToBounds = true
        videoClip.isHidden = true
        addSubview(videoClip)
        browser.setValue(false, forKey: "drawsBackground")
        browser.underPageBackgroundColor = .clear
        browser.autoresizingMask = [.width, .height]
        browser.navigationDelegate = self
        browser.dropTarget = self
        browser.registerForDraggedTypes([.fileURL])
        #if QA
        if #available(macOS 13.3, *) { browser.isInspectable = true }
        #endif
        config.userContentController.add(WeakPlayerHandler(target: self), name: "player")
        addSubview(browser)
        addSubview(grip)
        registerForDraggedTypes([.fileURL])
        playback.objectWillChange.sink { [weak self] in self?.publishSoon() }.store(in: &observations)
        preferences.objectWillChange.sink { [weak self] in self?.publishSoon() }.store(in: &observations)
        playback.clock.$elapsed.sink { [weak self] time in
            self?.evaluate("window.frameTime?.(\(time))")
        }.store(in: &observations)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.positionVideo() }
            .store(in: &observations)
        installInitialState()
        browser.load(URLRequest(url: URL(string: "frame-app://local/index.html")!))
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowVisibility = window.map { window in
            NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification, object: window)
                .sink { [weak self] _ in self?.positionVideo() }
        }
        positionVideo()
    }

    override func layout() {
        super.layout()
        let frame = bounds
        if browser.frame != frame { browser.frame = frame }
        if !backdropBlur.isHidden && backdropBlur.frame != frame { backdropBlur.frame = frame }
        if background.frame != frame { background.frame = frame }
        if picture.contents != nil && picture.frame != frame { picture.frame = frame }
        let trailing = frame.width <= 485 ? 133.0 : 149.0
        let gripFrame = NSRect(x: 167, y: max(0, frame.height - 45),
                               width: max(0, frame.width - 167 - trailing), height: 38)
        if grip.frame != gripFrame { grip.frame = gripFrame }
        positionVideo(refreshPlayback: false)
    }

    func setLiveResize(_ active: Bool) {
        guard liveResize != active else { return }
        liveResize = active
        evaluate("window.frameWindowResizing = \(active); window.dispatchEvent(new Event('frame-window-resize'))")
    }

    func setFullscreen(_ enabled: Bool) {
        fullscreen = enabled
        grip.isHidden = enabled
        initialStateIsCurrent = false
        publish()
    }

    func showPreferences() {
        if fullscreen { fullscreenAction() }
        pendingPreferences = true
        if available && !fullscreen {
            evaluate("window.framePreferences?.()")
            pendingPreferences = false
        }
    }

    func showPlayer() {
        if available {
            evaluate("window.framePlayer?.()")
        } else {
            pendingPlayer = true
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else { return false }
        if homeVisible { return playback.importVideos(urls) }
        let opened = playback.add(urls)
        if opened { showPlayer() }
        return opened
    }

    private func openSubtitles() {
        guard playback.phase == .ready, let current = playback.current, let window,
              window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "加载本地字幕"
        panel.prompt = "加载"
        panel.allowedContentTypes = [UTType(filenameExtension: "srt") ?? .plainText]
        panel.directoryURL = current.deletingLastPathComponent()
        panel.beginSheetModal(for: window) { [weak self] result in
            guard result == .OK, let self, let source = panel.url, self.playback.current == current else { return }
            var payload = ["key": String(current.hashValue)]
            if source.pathExtension.lowercased() == "srt", let text = Self.readSubtitles(source) {
                payload["name"] = source.lastPathComponent
                payload["text"] = text
            } else {
                payload["error"] = "无法读取字幕。请选择不超过 2 MB 的 UTF-8 或 UTF-16 .srt 文件。"
            }
            if let data = try? JSONEncoder().encode(payload), let json = String(data: data, encoding: .utf8) {
                self.evaluate("window.frameLoadSubtitles?.(\(json))")
            }
        }
    }

    private static func readSubtitles(_ source: URL) -> String? {
        guard (try? source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let file = try? FileHandle(forReadingFrom: source) else { return nil }
        defer { try? file.close() }
        let limit = 2 * 1024 * 1024
        guard let data = try? file.read(upToCount: limit + 1), data.count <= limit else { return nil }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16)
        }
        return String(data: data, encoding: .utf8)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, message.frameInfo.securityOrigin.protocol == "frame-app",
              let body = message.body as? [String: Any], let action = body["action"] as? String else { return }
        let number = (body["value"] as? NSNumber)?.doubleValue
        let value = number.flatMap { $0.isFinite ? $0 : nil }
        switch action {
        case "ready":
            available = true
            if pointerOutsideWindow {
                evaluate("window.frameWindowPointerOutside = true; window.dispatchEvent(new Event('frame-window-pointer-boundary'))")
            }
            if liveResize {
                evaluate("window.frameWindowResizing = true; window.dispatchEvent(new Event('frame-window-resize'))")
            }
            publish(sendState: !initialStateIsCurrent)
            initialStateIsCurrent = false
            if playback.clock.elapsed > 0 { evaluate("window.frameTime?.(\(playback.clock.elapsed))") }
            if pendingPlayer || playback.current != nil {
                pendingPlayer = false
                showPlayer()
            }
        case "openSubtitles": openSubtitles()
        case "surface":
            let previousStage = stage
            let previousRadius = stageRadius
            let previousExpanded = stageExpanded
            if let coordinates = body["value"] as? [Double], coordinates.count == 6,
               coordinates.allSatisfy(\.isFinite), coordinates[2] > 0, coordinates[3] > 0 {
                stage = CGRect(x: coordinates[0], y: coordinates[1], width: coordinates[2], height: coordinates[3])
                stageRadius = max(0, min(coordinates[4], 30))
                stageExpanded = coordinates[5] == 1
            } else {
                stage = nil
                stageExpanded = false
            }
            if stage != previousStage || stageRadius != previousRadius || stageExpanded != previousExpanded {
                positionVideo(refreshPlayback: false)
            }
        case "homeVisible":
            homeVisible = body["value"] as? Bool ?? false
            if !homeVisible { playback.anticipateFirstOpen(nil) }
        case "anticipate":
            guard homeVisible else { return }
            let url = value.flatMap(Int.init(exactly:)).flatMap { index in
                preferences.library.indices.contains(index) ? URL(fileURLWithPath: preferences.library[index], isDirectory: false) : nil
            }
            playback.anticipateFirstOpen(url)
        case "open": playback.openPanel { [weak self] in self?.showPlayer() }
        case "import": playback.openPanel(importOnly: true)
        case "saveAlbum", "deleteAlbum":
            guard let edit = body["value"] as? [String: Any], let name = edit["name"] as? String,
                  edit["version"] as? Int == preferences.listRevision,
                  edit["revision"] as? Int == preferences.albumRevision else { return }
            if action == "deleteAlbum" { preferences.deleteAlbum(name) }
            else if let indices = edit["indices"] as? [Int] {
                preferences.updateAlbum(name, replacing: edit["old"] as? String, indices: indices)
            }
        case "playLibrary":
            let request = body["value"] as? [String: Any]
            guard let index = request?["index"] as? Int ?? value.flatMap({ Int(exactly: $0) }),
                  preferences.library.indices.contains(index) else { return }
            let url = URL(fileURLWithPath: preferences.library[index], isDirectory: false)
            var paths = preferences.library
            if let name = request?["album"] as? String {
                guard let members = preferences.albums[name] else { return }
                let included = Set(members)
                paths = paths.filter(included.contains)
            }
            let videos = paths.map { URL(fileURLWithPath: $0, isDirectory: false) }
            finishLibraryOpen(playback.playFromLibrary(url, in: videos), url: url)
        case "toggle": playback.toggle()
        case "returnToLibrary":
            if !preferences.backgroundPlayback { playback.leaveForLibrary() }
        case "backgroundPlayback":
            if let enabled = body["value"] as? Bool { preferences.backgroundPlayback = enabled }
        case "mute": playback.toggleMute()
        case "fullscreen": fullscreenAction()
        case "select":
            if let value, let index = Int(exactly: value), playback.queue.indices.contains(index) {
                let url = playback.queue[index]
                if playback.canOpenVideo(url) {
                    libraryError = ""
                    missingVideo = nil
                    playback.play(url)
                } else {
                    finishLibraryOpen(false, url: url)
                }
            }
        case "favorite":
            if playback.phase == .ready, let path = playback.current?.path {
                preferences.toggleFavorite(path)
            }
        case "moveQueue":
            guard let move = body["value"] as? [String: Any],
                  let version = move["version"] as? Int,
                  let source = move["from"] as? Int,
                  let destination = move["to"] as? Int else { return }
            if move["library"] as? Bool == true {
                guard version == preferences.listRevision else { return }
                preferences.moveLibraryVideo(from: source, to: destination)
                libraryLocationRevision += 1
            } else {
                playback.moveQueue(from: source, to: destination, version: version)
            }
        case "renameQueue", "favoriteQueue", "removeQueue", "revealQueue":
            guard let row = body["value"] as? [String: Any],
                  let version = row["version"] as? Int, let index = row["index"] as? Int else { return }
            let library = row["library"] as? Bool == true
            let url: URL
            if library {
                guard version == preferences.listRevision, preferences.library.indices.contains(index) else { return }
                url = URL(fileURLWithPath: preferences.library[index], isDirectory: false)
            } else {
                guard version == playback.queueVersion, playback.queue.indices.contains(index) else { return }
                url = playback.queue[index]
            }
            if action == "removeQueue" {
                let previousLibraryCount = preferences.library.count
                if library { preferences.removeVideoFromLibrary(url.path) }
                else { playback.removeFromQueue(at: index) }
                if preferences.library.count != previousLibraryCount { libraryLocationRevision += 1 }
            } else if action == "favoriteQueue" {
                preferences.toggleFavorite(url.path)
            } else if action == "revealQueue" {
                var directory: ObjCBool = false
                guard url.isFileURL, FileManager.default.fileExists(atPath: url.path, isDirectory: &directory), !directory.boolValue else {
                    libraryError = "找不到原文件"
                    missingVideo = nil
                    publishSoon()
                    return
                }
                if libraryError == "找不到原文件" {
                    libraryError = ""
                    publishSoon()
                }
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } else if let name = row["name"] as? String {
                preferences.renameVideo(url, to: name)
            }
        case "openFavorite", "removeFavorite":
            if let value, let index = Int(exactly: value), preferences.favorites.indices.contains(index) {
                let path = preferences.favorites[index]
                if action == "removeFavorite" {
                    libraryError = ""
                    missingVideo = nil
                    preferences.toggleFavorite(path)
                } else {
                    openSaved(path)
                }
            }
        case "resume":
            if let point = preferences.resumePoint { openSaved(point.path, position: point.time) }
        case "relocateVideo":
            chooseVideoLocation()
        case "clearLibraryError":
            libraryError = ""
            missingVideo = nil
            publishSoon()
        case "seek": if let value { playback.seek(value) }
        case "seekTimeline":
            if let request = body["value"] as? [String: Double], let time = request["time"], time.isFinite,
               let rawID = request["id"], let id = Int(exactly: rawID), id > 0 {
                let acknowledge = { [weak self] in
                    guard let self else { return }
                    self.evaluate("window.frameTime?.(\(self.playback.clock.elapsed), \(id))")
                }
                if playback.phase == .ready && playback.duration > 0 {
                    playback.seek(time, completion: acknowledge)
                } else {
                    acknowledge()
                }
            }
        case "volume": if let value { playback.volume = Float(min(1, max(0, value))) }
        case "adjustVolume":
            if let value, abs(value) == 0.10, playback.phase == .ready {
                playback.volume = min(1, max(0, playback.volume + Float(value)))
            }
        case "thumbnailQueue":
            if let enabled = body["value"] as? Bool { preferences.thumbnailQueue = enabled }
        case "themeColor":
            if let color = body["value"] as? String { preferences.setThemeColor(color) }
        case "speed", "defaultSpeed":
            if let value, (0.5...2).contains(value) {
                if action == "defaultSpeed" { preferences.speed = Float(value) }
                playback.setSpeed(Float(value))
            }
        case "framing", "defaultFraming":
            if let value, let raw = UInt32(exactly: value), let mode = Playback.Framing(rawValue: raw) {
                if action == "defaultFraming" { preferences.framing = mode }
                playback.framing = mode
            }
        case "defaultVolume":
            if let value, (0...1).contains(value) {
                preferences.volume = Float(value)
                playback.volume = Float(value)
            }
        case "backdrop":
            if let key = body["value"] as? String, let color = Preferences.Backdrop(rawValue: key) {
                preferences.backdrop = color
                preferences.clearPicture()
            }
        case "opacity":
            if let value, (0.58...1).contains(value) { preferences.opacity = Float(value) }
        case "glowEnabled":
            if let enabled = body["value"] as? Bool { preferences.glowEnabled = enabled }
        case "glowStrength":
            if let value { preferences.setGlowStrength(value) }
        case "picture": preferences.importPicture()
        case "roundedVideo": if let value = body["value"] as? Bool { preferences.roundedVideo = value }
        case "sharpness":
            if let value = body["value"] as? Bool, preferences.sharpness != value {
                preferences.sharpness = value
                playback.updateImageEffects(retryEnhancement: value)
            }
        case "videoFilter":
            if let name = body["value"] as? String, let filter = Playback.VideoFilter(rawValue: name),
               preferences.videoFilter != filter {
                preferences.videoFilter = filter
                playback.updateImageEffects()
            }
        case "clearPicture": preferences.clearPicture()
        case "autoplay": if let enabled = body["value"] as? Bool { preferences.autoplay = enabled }
        case "adaptiveVolume": if let enabled = body["value"] as? Bool { playback.setAdaptiveVolume(enabled) }
        case "showsMediaInfo":
            if let enabled = body["value"] as? Bool {
                preferences.showsMediaInfo = enabled
                playback.refreshMediaInfo()
            }
        case "continuous": if let enabled = body["value"] as? Bool { preferences.continuous = enabled }
        default: break
        }
    }

    private func openSaved(_ path: String, position: Double? = nil) {
        let url = URL(fileURLWithPath: path, isDirectory: false)
        let opened: Bool
        if let position {
            let library = preferences.library.map { URL(fileURLWithPath: $0, isDirectory: false) }
            let ordered = playback.queue.contains(url) ? playback.queue : library
            opened = playback.playFromLibrary(url, in: ordered.contains(url) ? ordered : ordered + [url], position: position)
        } else {
            opened = playback.add([url])
        }
        finishLibraryOpen(opened, url: url, position: position)
    }

    private func finishLibraryOpen(_ opened: Bool, url: URL, position: Double? = nil) {
        libraryError = opened ? "" : "找不到视频文件"
        missingVideo = opened ? nil : (url, position)
        publishSoon()
        if opened { showPlayer() }
    }

    private func chooseVideoLocation() {
        guard let pending = missingVideo, let window, window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "重新定位：" + preferences.videoName(pending.url)
        panel.message = "请选择同一部视频的新位置。"
        panel.prompt = "重新定位"
        let extensions = CompatibilityVideo.extensions.compactMap { UTType(filenameExtension: $0) }
        panel.allowedContentTypes = [.movie] + extensions
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let self, let url = panel.url,
                  self.missingVideo?.url == pending.url else { return }
            self.relocatePendingVideo(to: url)
        }
    }

    private func relocatePendingVideo(to url: URL) {
        guard let pending = missingVideo else { return }
        guard playback.canOpenVideo(url) else {
            libraryError = "无法打开所选文件，请选择有效的视频"
            publishSoon()
            return
        }
        playback.savePosition()
        preferences.relocateVideo(from: pending.url.path, to: url.path)
        libraryLocationRevision += 1
        let library = preferences.library.map { URL(fileURLWithPath: $0, isDirectory: false) }
        let ordered = playback.queue.contains(pending.url)
            ? playback.queue.map { $0 == pending.url ? url : $0 } : library
        let opened = playback.playFromLibrary(url, in: ordered.contains(url) ? ordered : ordered + [url],
                                             position: pending.position, saveCurrent: false)
        finishLibraryOpen(opened, url: url, position: pending.position)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(navigationAction.request.url?.scheme == "frame-app" ? .allow : .cancel)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        available = false
        stage = nil
        positionVideo()
        installInitialState()
        webView.reload()
    }

    private func updateWindowLightsMode() {
        let target = stageExpanded && stage != nil && !fullscreen && window?.styleMask.contains(.fullScreen) == false ? window : nil
        if lightsWindow === target && (target != nil || lightsTracking == nil) { return }
        lightsTimer?.invalidate()
        lightsTimer = nil
        if let tracking = lightsTracking { removeTrackingArea(tracking) }
        lightsTracking = nil
        if let monitor = lightsMonitor { NSEvent.removeMonitor(monitor) }
        lightsMonitor = nil
        lightsWindow?.acceptsMouseMovedEvents = lightsAcceptsMoved
        for entry in lightsOriginal { entry.button.isHidden = entry.hidden }
        lightsOriginal = []
        lightsHidden = false
        lightsWindow = target
        guard let target else { setWindowPointerOutside(false); return }

        let kinds: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        lightsOriginal = kinds.compactMap { kind in target.standardWindowButton(kind).map { ($0, $0.isHidden) } }
        lightsAcceptsMoved = target.acceptsMouseMovedEvents
        target.acceptsMouseMovedEvents = true
        let tracking = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited],
                                      owner: self, userInfo: nil)
        addTrackingArea(tracking)
        lightsTracking = tracking
        lightsMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .leftMouseDragged, .scrollWheel]) { [weak self] event in
            if let self, event.window === self.lightsWindow {
                self.trackWindowLights(at: self.convert(event.locationInWindow, from: nil))
            }
            return event
        }
        trackWindowLights(at: convert(target.mouseLocationOutsideOfEventStream, from: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        guard lightsTracking != nil else { super.mouseEntered(with: event); return }
        trackWindowLights(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        guard let tracking = lightsTracking, event.trackingArea == nil || event.trackingArea === tracking else {
            super.mouseExited(with: event)
            return
        }
        pointerLeftWindow()
    }

    private func setWindowPointerOutside(_ outside: Bool) {
        guard pointerOutsideWindow != outside else { return }
        pointerOutsideWindow = outside
        evaluate("window.frameWindowPointerOutside = \(outside); window.dispatchEvent(new Event('frame-window-pointer-boundary'))")
    }

    private func pointerLeftWindow() {
        guard !pointerOutsideWindow else { return }
        setWindowPointerOutside(true)
        hideWindowLights()
    }

    private func trackWindowLights(at point: NSPoint) {
        guard lightsTracking != nil else { return }
        guard bounds.contains(point) else { pointerLeftWindow(); return }
        setWindowPointerOutside(false)
        if lightsHidden {
            lightsHidden = false
            for entry in lightsOriginal { entry.button.isHidden = entry.hidden }
        }
        restartLightsDeadline()
    }

    private func restartLightsDeadline() {
        guard !lightsHidden else { return }
        lightsDeadline = ProcessInfo.processInfo.systemUptime + lightsIdleInterval
        if lightsTimer == nil { scheduleLightsHide(after: lightsIdleInterval) }
    }

    private func scheduleLightsHide(after delay: TimeInterval) {
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.lightsTracking != nil else { return }
                self.lightsTimer = nil
                let remaining = self.lightsDeadline - ProcessInfo.processInfo.systemUptime
                if remaining > 0 { self.scheduleLightsHide(after: remaining) }
                else { self.hideWindowLights() }
            }
        }
        lightsTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func hideWindowLights() {
        lightsTimer?.invalidate()
        lightsTimer = nil
        guard !lightsHidden else { return }
        lightsHidden = true
        for entry in lightsOriginal { entry.button.isHidden = true }
    }

    private func positionVideo(refreshPlayback: Bool = true) {
        updateWindowLightsMode()
        let hideGrip = fullscreen
        if grip.isHidden != hideGrip { grip.isHidden = hideGrip }
        if refreshPlayback {
            if displayed !== playback.media {
                if let light = displayed?.ambient.layer {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { [weak light] in
                        light?.removeFromSuperlayer()
                    }
                }
                timeControl = nil
                displayed = playback.media
                if let displayed {
                    background.layer?.addSublayer(displayed.ambient.layer)
                    prepareSurface(displayed.surface)
                    timeControl = displayed.player.publisher(for: \.timeControlStatus, options: [.new])
                        .receive(on: DispatchQueue.main)
                        .sink { [weak self] _ in self?.positionVideo() }
                }
            }
            if compatibilitySurface !== playback.compatibility?.surface {
                compatibilitySurface = playback.compatibility?.surface
                if let compatibilitySurface { prepareSurface(compatibilitySurface) }
            }
        }

        let blocked = playback.phase == .failed || playback.index == nil
        let hideVideo = stage == nil || blocked
        if refreshPlayback && blocked {
            frameReadiness = nil
            frameWait?.cancel()
            pendingSurface?.removeFromSuperview()
            visibleSurface?.removeFromSuperview()
            pendingSurface = nil
            visibleSurface = nil
            visibleMedia = nil
            playback.finishVideoTransition()
        }
        let frame = stage.map {
            CGRect(x: $0.minX, y: bounds.height - $0.maxY, width: $0.width, height: $0.height)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if videoClip.isHidden != hideVideo { videoClip.isHidden = hideVideo }
        if let frame {
            if videoClip.frame != frame { videoClip.frame = frame }
            if let clip = videoClip.layer, clip.cornerRadius != stageRadius { clip.cornerRadius = stageRadius }
            let fit = videoClip.bounds
            if let visibleSurface, visibleSurface.frame != fit { visibleSurface.frame = fit }
            if let pendingSurface, pendingSurface.frame != fit { pendingSurface.frame = fit }
            let fill = playback.fills(targetAspect: frame.width / frame.height)
            if let surface = compatibilitySurface as? VLCVideoView {
                if surface.fillScreen != fill { surface.fillScreen = fill }
            } else if let layer = displayed?.surface.layer as? AVPlayerLayer {
                let gravity: AVLayerVideoGravity = fill ? .resizeAspectFill : .resizeAspect
                if layer.videoGravity != gravity { layer.videoGravity = gravity }
            }
        }
        CATransaction.commit()
        if let pendingSurface, pendingSurface.layer is AVPlayerLayer, canPresent(pendingSurface) {
            showSurface(pendingSurface)
        }
        if let displayed, compatibilitySurface == nil {
            let showLight = preferences.glowEnabled && !fullscreen && !stageExpanded &&
                window?.occlusionState.contains(.visible) == true
            displayed.ambient.position(showLight ? frame : nil, in: bounds, playback: playback,
                                       refreshPlayback: refreshPlayback)
        }
    }

    private func prepareSurface(_ surface: NSView) {
        playback.finishVideoTransition(keeping: visibleSurface)
        frameReadiness = nil
        frameWait?.cancel()
        if let pendingSurface, pendingSurface !== visibleSurface { pendingSurface.removeFromSuperview() }
        pendingSurface = surface
        surface.frame = videoClip.bounds
        if let visibleSurface {
            videoClip.addSubview(surface, positioned: .below, relativeTo: visibleSurface)
        } else {
            videoClip.addSubview(surface)
        }
        if let layer = surface.layer as? AVPlayerLayer {
            frameReadiness = layer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self, weak surface] _, _ in
                Task { @MainActor in
                    guard let self, let surface, self.pendingSurface === surface, self.canPresent(surface) else { return }
                    self.showSurface(surface)
                }
            }
            return
        }
        frameWait = Task { [weak self, weak surface] in
            var readyAt: CFTimeInterval?
            while !Task.isCancelled, let self, let surface, self.pendingSurface === surface {
                if self.canPresent(surface) {
                    let now = CACurrentMediaTime()
                    if self.playback.playing || (readyAt.map { now - $0 >= 0.025 } ?? false) {
                        self.showSurface(surface)
                        return
                    }
                    if readyAt == nil { readyAt = now }
                } else {
                    readyAt = nil
                }
                try? await Task.sleep(for: .milliseconds(12))
            }
        }
    }

    private func canPresent(_ surface: NSView) -> Bool {
        guard playback.phase == .ready, !videoClip.isHidden else { return false }
        if let layer = surface.layer as? AVPlayerLayer {
            return playback.media?.surface === surface && layer.isReadyForDisplay
        }
        guard let video = playback.compatibility, video.surface === surface else { return false }
        return video.ready && ((video.decoder.media?.statistics.displayedPictures ?? 0) > 0 ||
            video.seconds >= 0.08 || !playback.playing)
    }

    private func showSurface(_ surface: NSView) {
        guard pendingSurface === surface else { return }
        frameReadiness = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let previousMedia = visibleMedia
        visibleSurface?.removeFromSuperview()
        visibleSurface = surface
        visibleMedia = displayed?.surface === surface ? displayed : nil
        pendingSurface = nil
        CATransaction.commit()
        withExtendedLifetime(previousMedia) {}
        playback.finishVideoTransition(keeping: visibleSurface)
    }

    private func publishSoon() {
        initialStateIsCurrent = false
        guard !queuedPublish else { return }
        queuedPublish = true
        DispatchQueue.main.async { [weak self] in
            self?.queuedPublish = false
            self?.publish()
        }
    }

    private func publish(sendState: Bool = true) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let backdrop: NSColor = switch preferences.backdrop {
        case .charcoal: NSColor(srgbRed: 0.125, green: 0.117, blue: 0.11, alpha: 1)
        case .black: NSColor(white: 0.07, alpha: 1)
        case .slate: NSColor(srgbRed: 0.19, green: 0.21, blue: 0.25, alpha: 1)
        }
        backdropBlur.isHidden = fullscreen || preferences.opacity >= 1
        if !backdropBlur.isHidden { backdropBlur.frame = bounds }
        background.layer?.backgroundColor = fullscreen ? NSColor.black.cgColor : backdrop.withAlphaComponent(CGFloat(preferences.opacity)).cgColor
        picture.opacity = fullscreen ? 0 : preferences.opacity * 0.35
        if displayedPicture !== preferences.picture {
            displayedPicture = preferences.picture
            picture.contents = displayedPicture?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        if picture.contents != nil { picture.frame = bounds }
        CATransaction.commit()
        positionVideo()
        guard available else { return }
        if sendState, let json = stateJSON() { evaluate("window.frameState?.(\(json))") }
        if pendingPreferences && !fullscreen { showPreferences() }
    }

    private func installInitialState() {
        // Let the library render with real labels on its first React paint instead
        // of showing an empty library and waiting for a WebKit message round trip.
        let controller = browser.configuration.userContentController
        controller.removeAllUserScripts()
        sentLists = nil
        initialStateIsCurrent = false
        guard let json = stateJSON() else { return }
        controller.addUserScript(WKUserScript(source: "window.frameInitialState = \(json)",
                                               injectionTime: .atDocumentStart, forMainFrameOnly: true))
        initialStateIsCurrent = true
    }

    private func stateJSON() -> String? {
        let resume: Any
        if let point = preferences.resumePoint {
            var info: [String: Any] = ["title": preferences.videoName(URL(fileURLWithPath: point.path)), "time": point.time]
            info["coverIndex"] = preferences.library.firstIndex(of: point.path)
            resume = info
        } else {
            resume = NSNull()
        }
        var payload: [String: Any] = [
            "phase": playback.phase.rawValue, "index": playback.index ?? -1, "title": playback.title,
            "queueVersion": playback.queueVersion,
            "duration": playback.duration, "aspect": playback.videoAspect, "playing": playback.playing,
            "volume": playback.volume, "fullscreen": fullscreen, "speed": playback.speed, "framing": playback.framing.rawValue,
            "backdrop": preferences.backdrop.rawValue, "opacity": preferences.opacity, "picture": preferences.picture != nil,
            "glowEnabled": preferences.glowEnabled, "glowStrength": preferences.glowStrength,
            "pictureError": preferences.pictureError ?? "", "importing": preferences.importing,
            "roundedVideo": preferences.roundedVideo, "sharpness": preferences.sharpness, "videoFilter": preferences.videoFilter.rawValue,
            "enhancementStatus": playback.enhancementStatus,
            "usesCompatibilityVideo": playback.compatibility != nil,
            "defaultSpeed": preferences.speed, "defaultFraming": preferences.framing.rawValue,
            "defaultVolume": preferences.volume, "autoplay": preferences.autoplay, "continuous": preferences.continuous,
            "adaptiveVolume": preferences.adaptiveVolume,
            "showsMediaInfo": preferences.showsMediaInfo, "mediaInfo": playback.mediaInfo,
            "resume": resume, "libraryError": libraryError, "canRelocate": missingVideo != nil,
            "libraryLocationRevision": libraryLocationRevision, "themeColor": preferences.themeColor,
            "subtitleMediaKey": playback.current.map { String($0.hashValue) } ?? "",
            "thumbnailQueue": preferences.thumbnailQueue, "backgroundPlayback": preferences.backgroundPlayback,
            "libraryVersion": preferences.listRevision
        ]
        let queueChanged = sentLists?.queue != playback.queueVersion
        let libraryChanged = sentLists?.library != preferences.listRevision
        let favoritesChanged = sentLists?.favorites != preferences.favoritesRevision
        if favoritesChanged { favoritePaths = Set(preferences.favorites) }
        if queueChanged || libraryChanged {
            payload["queue"] = playback.queue.map(preferences.videoName)
            let coverIndices = playback.queue.isEmpty ? [:] : Dictionary(
                preferences.library.enumerated().lazy.map { ($1, $0) }, uniquingKeysWith: { first, _ in first }
            )
            payload["queuePreviews"] = playback.queue.map { url in
                ["cover": coverIndices[url.path].map { $0 as Any } ?? NSNull(),
                 "format": url.pathExtension.uppercased()] as [String: Any]
            }
        }
        if queueChanged || favoritesChanged {
            payload["queueFavorites"] = playback.queue.map { favoritePaths.contains($0.path) }
        }
        if libraryChanged {
            payload["photos"] = preferences.library.map { Playback.isPhoto(URL(fileURLWithPath: $0, isDirectory: false)) }
            payload["library"] = preferences.library.map { preferences.videoName(URL(fileURLWithPath: $0, isDirectory: false)) }
        }
        if libraryChanged || favoritesChanged {
            payload["libraryFavorites"] = preferences.library.map { favoritePaths.contains($0) }
            payload["favoritePhotos"] = preferences.favorites.map { Playback.isPhoto(URL(fileURLWithPath: $0, isDirectory: false)) }
            payload["favorites"] = preferences.favorites.map { preferences.videoName(URL(fileURLWithPath: $0, isDirectory: false)) }
        }
        if libraryChanged || sentLists?.albums != preferences.albumRevision {
            let lookup = preferences.albums.isEmpty ? [:] : Dictionary(
                preferences.library.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
            payload["albums"] = preferences.albums.keys.sorted().map { name in
                ["name": name, "indices": (preferences.albums[name] ?? []).compactMap { lookup[$0] }.sorted()] as [String: Any]
            }
            payload["albumRevision"] = preferences.albumRevision
        }
        sentLists = (playback.queueVersion, preferences.listRevision, preferences.favoritesRevision, preferences.albumRevision)
        payload["favorited"] = playback.current.map { favoritePaths.contains($0.path) } ?? false
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else {
            sentLists = nil
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private func evaluate(_ javascript: String) {
        guard available else { return }
        browser.evaluateJavaScript(javascript) { _, error in
            if let error { NSLog("Player interface: %@", error.localizedDescription) }
        }
    }

    #if QA
    func testRelocatePendingVideo(to url: URL) { relocatePendingVideo(to: url) }

    func inspect(_ script: String) async -> Bool? {
        (try? await browser.evaluateJavaScript(script)) as? Bool
    }

    var hasRestrictedWindowGrip: Bool {
        guard window?.isMovableByWindowBackground == false, grip.frame.width > 0 else { return false }
        let inside = NSPoint(x: grip.frame.midX, y: grip.frame.midY)
        let outside = NSPoint(x: bounds.midX, y: bounds.midY)
        return hitTest(inside) === grip && hitTest(outside) !== grip
    }

    var hasOpaqueVideo: Bool {
        guard let video = displayed?.surface else { return false }
        return !video.isHidden && video.layer?.opacity == 1 && video.layer?.backgroundColor?.alpha == 1 &&
            background.layer?.backgroundColor.map { $0.alpha < 1 } == true
    }

    var hasBlurryBackdrop: Bool { !backdropBlur.isHidden && backdropBlur.blendingMode == .behindWindow }
    #endif
}

@MainActor
private final class WeakPlayerHandler: NSObject, WKScriptMessageHandler {
    weak var target: WebPlayer?

    init(target: WebPlayer) { self.target = target }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

private final class WindowGrip: NSView {
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            window?.zoom(nil)
        } else {
            window?.performDrag(with: event)
        }
    }
}

private final class PlayerBrowser: WKWebView {
    weak var dropTarget: WebPlayer?

    override var mouseDownCanMoveWindow: Bool { false }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        dropTarget?.draggingEntered(sender) ?? []
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggingEntered(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dropTarget?.performDragOperation(sender) ?? false
    }
}

@MainActor
private final class LocalAssets: NSObject, WKURLSchemeHandler {
    private let root: URL
    private let preferences: Preferences
    private let covers = NSCache<NSURL, NSData>()
    private let coverDurations = NSCache<NSURL, NSNumber>()
    private weak var browser: WKWebView?
    private var queuedCovers: [(task: WKURLSchemeTask, file: URL, uri: URL, index: Int)] = []
    private var activeCover: WKURLSchemeTask?
    private var coverWorker: Task<Void, Never>?

    init(root: URL, preferences: Preferences) {
        self.root = root
        self.preferences = preferences
        covers.totalCostLimit = 24 * 1024 * 1024
        coverDurations.countLimit = 2048
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let uri = task.request.url, uri.host == "local", uri.path != "/",
              !uri.pathComponents.contains("..") else {
            task.didFailWithError(URLError(.badURL))
            return
        }
        if uri.pathComponents.count == 3, ["photos", "favorite-photos"].contains(uri.pathComponents[1]) {
            let paths = uri.pathComponents[1] == "photos" ? preferences.library : preferences.favorites
            guard let index = Int(uri.deletingPathExtension().lastPathComponent), paths.indices.contains(index),
                  Playback.isPhoto(URL(fileURLWithPath: paths[index], isDirectory: false)) else {
                task.didFailWithError(URLError(.badURL))
                return
            }
            queuedCovers.insert((task, URL(fileURLWithPath: paths[index]), uri, index), at: 0)
            loadNextCover()
            return
        }
        if uri.pathComponents.count == 3, uri.pathComponents[1] == "covers" {
            guard let index = Int(uri.deletingPathExtension().lastPathComponent),
                  preferences.library.indices.contains(index) else {
                task.didFailWithError(URLError(.fileDoesNotExist))
                return
            }
            browser = webView
            let file = URL(fileURLWithPath: preferences.library[index])
            if let cached = covers.object(forKey: file as NSURL) {
                if let duration = coverDurations.object(forKey: file as NSURL) {
                    publishDuration(duration.doubleValue, index: index, uri: uri)
                }
                respond(to: task, at: uri, with: cached as Data, mime: "image/jpeg")
            } else {
                queuedCovers.append((task, file, uri, index))
                loadNextCover()
            }
            return
        }
        let resource = root.appendingPathComponent(String(uri.path.dropFirst()))
        let mime: String
        switch resource.pathExtension {
        case "html": mime = "text/html"
        case "css": mime = "text/css"
        case "js": mime = "text/javascript"
        default:
            task.didFailWithError(URLError(.unsupportedURL))
            return
        }
        do {
            let data = try Data(contentsOf: resource, options: .mappedIfSafe)
            respond(to: task, at: uri, with: data, mime: mime)
        } catch {
            task.didFailWithError(error)
        }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        queuedCovers.removeAll { $0.task === task }
        if activeCover === task {
            activeCover = nil
            coverWorker?.cancel()
        }
    }

    private func respond(to task: WKURLSchemeTask, at uri: URL, with data: Data, mime: String) {
        task.didReceive(URLResponse(url: uri, mimeType: mime, expectedContentLength: data.count,
                                    textEncodingName: mime.hasPrefix("text/") ? "utf-8" : nil))
        task.didReceive(data)
        task.didFinish()
    }

    private func loadNextCover() {
        guard coverWorker == nil else { return }
        while let next = queuedCovers.first, next.uri.pathComponents[1] == "covers",
              let data = covers.object(forKey: next.file as NSURL) {
            queuedCovers.removeFirst()
            if let duration = coverDurations.object(forKey: next.file as NSURL) {
                publishDuration(duration.doubleValue, index: next.index, uri: next.uri)
            }
            respond(to: next.task, at: next.uri, with: data as Data, mime: "image/jpeg")
        }
        guard !queuedCovers.isEmpty else { return }
        let request = queuedCovers.removeFirst()
        activeCover = request.task
        coverWorker = Task(priority: .utility) {
            let preview = request.uri.pathComponents[1] != "covers"
            let (data, duration) = await Self.coverJPEG(request.file, preview: preview)
            if activeCover === request.task {
                if let duration { coverDurations.setObject(NSNumber(value: duration), forKey: request.file as NSURL) }
                if let data, !preview { covers.setObject(data as NSData, forKey: request.file as NSURL, cost: data.count) }
                if let duration { publishDuration(duration, index: request.index, uri: request.uri) }
                if let data {
                    respond(to: request.task, at: request.uri, with: data, mime: "image/jpeg")
                } else {
                    request.task.didFailWithError(URLError(.cannotDecodeContentData))
                }
            }
            activeCover = nil
            coverWorker = nil
            loadNextCover()
        }
    }

    private func publishDuration(_ duration: Double, index: Int, uri: URL) {
        let revision = URLComponents(url: uri, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name == "v" })?.value.flatMap(Int.init) ?? 0
        browser?.evaluateJavaScript("window.frameCoverDuration?.(\(index), \(duration), \(revision))", completionHandler: nil)
    }

    nonisolated private static func coverJPEG(_ url: URL, preview: Bool) async -> (Data?, Double?) {
        guard FileManager.default.isReadableFile(atPath: url.path) else { return (nil, nil) }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if Playback.isPhoto(url) {
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: preview ? 4096 : 640]
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return (nil, nil) }
            return (NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: preview ? 0.95 : 0.8]), nil)
        }
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 960, height: 540)
        let seconds = (try? await asset.load(.duration).seconds) ?? 0
        let offset = seconds.isFinite ? min(12, max(0, seconds * 0.23)) : 0
        let time = CMTime(seconds: offset, preferredTimescale: 600)
        let duration = seconds.isFinite && seconds > 0 ? seconds : nil
        let result = try? await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await generator.image(at: time)
        } onCancel: {
            generator.cancelAllCGImageGeneration()
        }
        guard let result, !Task.isCancelled else { return (nil, duration) }
        let jpeg = NSBitmapImageRep(cgImage: result.image).representation(using: .jpeg, properties: [.compressionFactor: 0.78])
        return (jpeg, duration)
    }
}
