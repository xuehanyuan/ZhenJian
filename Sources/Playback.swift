import AppKit
import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import Metal
import Combine
import UniformTypeIdentifiers

@MainActor
final class PlaybackClock: ObservableObject {
    @Published var elapsed = 0.0
}

@MainActor
final class Playback: ObservableObject {
    enum Phase: UInt32 {
        case empty, loading, ready, failed
    }

    enum Framing: UInt32 {
        case automatic, fill, fit
    }

    enum VideoFilter: String, Sendable {
        case original, warm, cool, mono
    }

    private enum EnhancementMode {
        case off, temporal, detail, spatial
    }

    private lazy var idlePlayer = AVPlayer()
    private(set) var media: PreparedVideo?
    private(set) var compatibility: CompatibilityVideo?
    private var retiredCompatibility: [CompatibilityVideo] = []
    private var compatibilitySeek: (target: Double, deadline: Double, done: (() -> Void)?)?
    var player: AVPlayer { media?.player ?? idlePlayer }
    let clock = PlaybackClock()
    let preferences: Preferences
    @Published var framing = Framing.automatic
    private(set) var queue: [URL] = [] { didSet { queueVersion += 1 } }
    private(set) var queueVersion = 0
    private var core = rs_initial()

    var phase: Phase { Phase(rawValue: core.phase) ?? .failed }
    var playing: Bool { core.playing != 0 }
    var duration: Double { core.duration }
    var videoAspect: CGFloat { core.aspect }
    var speed: Float { Float(core.rate) }
    var volume: Float {
        get { Float(core.volume) }
        set {
            if media?.ambient.checksVolume == true { media?.ambient.checksVolume = false }
            volumeLimit = 1
            if newValue > 0 { manualVolume = min(1, newValue) }
            setOutputVolume(newValue)
        }
    }
    private var manualVolume: Float
    private static let initialAdaptiveVolume: Float = 0.35
    private var volumeLimit: Float = 1
    private var volumeCacheKey: String?
    private var volumeLookup: Task<Void, Never>?

    private var statusObservation: NSKeyValueObservation?
    private var sizeObservation: NSKeyValueObservation?
    private var endObservation: NSObjectProtocol?
    private var stallObservation: NSObjectProtocol?
    private var timeObservation: Any?
    private var pendingSeek: UUID?
    private var imageEffects: Task<Void, Never>?
    private var mediaInfoTask: Task<Void, Never>?
    @Published private(set) var mediaInfo: [String] = []
    @Published private var enhancementMode = EnhancementMode.off
    private var temporalReconstruction: TemporalVideoReconstruction?
    private var cadenceCheck: Task<Void, Never>?
    private var enhancementWindow: (wall: Double, time: Double, slowWindows: Int)?
    private var enhancementStalled = false
    private var warmup: Task<Void, Never>?
    private var homeWarmup: Task<Void, Never>?
    private var homeCandidate: URL?
    private var prepared: [URL: PreparedVideo] = [:]
    private var preparedCompatibility: [URL: CompatibilityVideo] = [:]
    private static let imageContext: CIContext? = MTLCreateSystemDefaultDevice().map {
        CIContext(mtlDevice: $0, options: [.cacheIntermediates: false])
    }
    private var resumeSavedAt = 0.0

    init(preferences: Preferences) {
        self.preferences = preferences
        manualVolume = preferences.volume > 0 ? preferences.volume : 1
        framing = preferences.framing
        setSpeed(preferences.speed)
        volume = preferences.volume
    }

    private func observeTime(of player: AVPlayer) {
        timeObservation = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.15, preferredTimescale: 600), queue: .main
        ) { [weak self, weak player] _ in
            MainActor.assumeIsolated {
                guard let self, self.media?.player === player, self.pendingSeek == nil else { return }
                if self.playing, let ambient = self.media?.ambient, ambient.checksVolume,
                   let limit = ambient.takeVolumeLimit() {
                    self.acceptVolumeLimit(limit)
                }
                let time = self.player.currentTime().seconds
                if self.playing { self.dispatch(RS_SAMPLE, value: time, publish: false) }
                let now = ProcessInfo.processInfo.systemUptime
                if self.enhancementMode != .off { self.checkEnhancement(wall: now, time: time) }
                if self.playing, now - self.resumeSavedAt >= 5 {
                    self.savePosition()
                }
            }
        }
    }

    deinit {
        cadenceCheck?.cancel()
        if let timeObservation { media?.player.removeTimeObserver(timeObservation) }
        if let endObservation { NotificationCenter.default.removeObserver(endObservation) }
        if let stallObservation { NotificationCenter.default.removeObserver(stallObservation) }
    }

    var title: String {
        current.map(preferences.videoName) ?? "本地视频"
    }

    var index: Int? {
        let index = Int(core.selected)
        return queue.indices.contains(index) ? index : nil
    }

    var current: URL? { index.map { queue[$0] } }

    func neighbor(_ offset: Int) -> URL? {
        let index = Int(rs_neighbor(core, Int64(offset)))
        return queue.indices.contains(index) ? queue[index] : nil
    }

    func fills(targetAspect: CGFloat) -> Bool {
        rs_scaling(framing.rawValue, core.aspect, targetAspect) == UInt32(RS_FILL)
    }

    func openPanel(importOnly: Bool = false, onOpen: (() -> Void)? = nil) {
        let panel = NSOpenPanel()
        panel.title = importOnly ? "添加照片和视频" : "打开本地视频"
        panel.prompt = importOnly ? "添加" : "打开"
        panel.allowedContentTypes = [.movie, .avi, .mpeg, .mpeg4Movie, .quickTimeMovie] +
            CompatibilityVideo.extensions.compactMap { UTType(filenameExtension: $0) }
        if importOnly { panel.allowedContentTypes += Self.photoExtensions.compactMap { UTType(filenameExtension: $0) } }
        panel.allowsMultipleSelection = true
        guard let window = NSApp.keyWindow else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK else { return }
            if importOnly {
                self?.importVideos(panel.urls)
            } else if self?.add(panel.urls) == true {
                onOpen?()
            }
        }
    }

    nonisolated static let photoExtensions: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "avif"]
    nonisolated static func isPhoto(_ url: URL) -> Bool {
        photoExtensions.contains(url.pathExtension.lowercased())
    }

    private func localVideos(_ urls: [URL], includePhotos: Bool = false) -> [URL] {
        urls.filter { url in
            guard url.isFileURL else { return false }
            if Self.isPhoto(url) {
                return includePhotos && (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                    && CGImageSourceCreateWithURL(url as CFURL, nil) != nil
            }
            // The known extensions already pass the type check. Avoid asking LaunchServices
            // to identify every file in a saved library before the first frame can load.
            if CompatibilityVideo.extensions.contains(url.pathExtension.lowercased()) {
                return url.withUnsafeFileSystemRepresentation { path in
                    guard let path else { return false }
                    var info = stat()
                    return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
                }
            }
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentTypeKey]),
                  values.isRegularFile == true else { return false }
            return values.contentType?.conforms(to: .movie) == true
        }
    }

    func canOpenVideo(_ url: URL) -> Bool {
        !localVideos([url]).isEmpty
    }

    @discardableResult
    func importVideos(_ urls: [URL]) -> Bool {
        let videos = localVideos(urls, includePhotos: true)
        preferences.rememberVideos(videos)
        return !videos.isEmpty
    }

    @discardableResult
    func add(_ urls: [URL], position: Double? = nil) -> Bool {
        let local = localVideos(urls)
        guard let first = local.first else { return false }
        preferences.rememberVideos(local)
        var known = Set(queue)
        let additions = local.filter { known.insert($0).inserted }
        if !additions.isEmpty { queue.append(contentsOf: additions) }
        play(first, automatically: position == nil ? nil : true, position: position)
        return true
    }

    func playFromLibrary(_ selected: URL, in urls: [URL], position: Double? = nil, saveCurrent: Bool = true) -> Bool {
        var seen = Set<URL>()
        let ordered = localVideos(urls).filter { seen.insert($0).inserted }
        guard let index = ordered.firstIndex(of: selected) else { return false }
        if position == nil, current == selected, phase == .ready {
            if queue != ordered {
                queue = ordered
                dispatch(RS_REINDEX, index: Int64(index), count: Int64(ordered.count))
                warmup?.cancel()
                prepareNeighbors()
            }
            if !playing { toggle() }
        } else {
            play(selected, automatically: position == nil ? nil : true, position: position, orderedQueue: ordered, saveCurrent: saveCurrent)
        }
        return true
    }

    func anticipateFirstOpen(_ url: URL?) {
        guard url != homeCandidate else { return }
        homeWarmup?.cancel()
        if let homeCandidate {
            prepared.removeValue(forKey: homeCandidate)
            preparedCompatibility.removeValue(forKey: homeCandidate)
        }
        homeCandidate = url
        guard let url, url != current else { return }
        homeWarmup = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self, self.homeCandidate == url,
                  ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue else { return }
            if CompatibilityVideo.nativeExtensions.contains(url.pathExtension.lowercased()) {
                self.prepared[url] = PreparedVideo(url, standby: true)
            } else {
                self.preparedCompatibility[url] = CompatibilityVideo(url)
            }
        }
    }

    func play(_ url: URL, automatically: Bool? = nil, position: Double? = nil, orderedQueue: [URL]? = nil, saveCurrent: Bool = true) {
        let nextQueue = orderedQueue ?? queue
        guard let index = nextQueue.firstIndex(of: url) else { return }
        homeWarmup?.cancel()
        if let homeCandidate, homeCandidate != url {
            prepared.removeValue(forKey: homeCandidate)
            preparedCompatibility.removeValue(forKey: homeCandidate)
        }
        homeCandidate = nil
        warmup?.cancel()
        if saveCurrent { savePosition() }
        if let orderedQueue, orderedQueue != queue { queue = orderedQueue }
        detachCurrentPlayback()
        dispatch(RS_SELECT, index: Int64(index), count: Int64(queue.count))
        let autoplay = automatically ?? preferences.autoplay
        let position = position ?? preferences.resumeTime(for: url.path)
        if !CompatibilityVideo.nativeExtensions.contains(url.pathExtension.lowercased()) {
            startCompatibility(url, autoplay: autoplay, position: position)
            return
        }
        let cached = prepared.removeValue(forKey: url)
        let next = cached.flatMap { $0.item.status == .failed ? nil : $0 } ?? PreparedVideo(url)
        next.activate()
        media = next
        if preferences.adaptiveVolume { checkVolume(for: next, at: url) }
        else if volume > 0 { setOutputVolume(manualVolume) }
        applyVolume()
        observeTime(of: next.player)
        install(next.item, autoplay: autoplay, position: position)
        next.onUnsupported = { [weak self, weak next] in
            guard let self, let next, self.media === next else { return }
            self.startCompatibility(url, autoplay: autoplay, position: position)
        }
        if next.unsupported { next.onUnsupported?() }
    }

    func moveQueue(from source: Int, to destination: Int, version: Int) {
        guard version == queueVersion, queue.indices.contains(source), queue.indices.contains(destination),
              source != destination, let current else { return }
        var reordered = queue
        reordered.insert(reordered.remove(at: source), at: destination)
        guard let selected = reordered.firstIndex(of: current) else { return }
        queue = reordered
        dispatch(RS_REINDEX, index: Int64(selected), count: Int64(queue.count))
        warmup?.cancel()
        prepareNeighbors()
    }

    func removeFromQueue(at index: Int) {
        guard queue.indices.contains(index), let selected = self.index else { return }
        var remaining = queue
        let removed = remaining.remove(at: index)
        if remaining.isEmpty {
            savePosition()
            queue = []
            prepared.removeAll()
            preparedCompatibility.removeAll()
            detachCurrentPlayback()
            media = nil
            dispatch(RS_CLEAR)
        } else if index == selected {
            play(remaining[min(index, remaining.count - 1)], automatically: playing, orderedQueue: remaining)
        } else {
            queue = remaining
            let updated = selected - (index < selected ? 1 : 0)
            dispatch(RS_REINDEX, index: Int64(updated), count: Int64(remaining.count))
            warmup?.cancel()
            if phase == .ready { prepareNeighbors() }
        }
        preferences.removeVideoFromLibrary(removed.path)
    }

    private func detachCurrentPlayback() {
        warmup?.cancel()
        cadenceCheck?.cancel()
        cadenceCheck = nil
        imageEffects?.cancel()
        mediaInfoTask?.cancel()
        if !mediaInfo.isEmpty { mediaInfo = [] }
        volumeLookup?.cancel()
        volumeCacheKey = nil
        volumeLimit = 1
        if let timeObservation { media?.player.removeTimeObserver(timeObservation) }
        timeObservation = nil
        media?.player.pause()
        statusObservation?.invalidate()
        sizeObservation?.invalidate()
        if let endObservation { NotificationCenter.default.removeObserver(endObservation) }
        if let stallObservation { NotificationCenter.default.removeObserver(stallObservation) }
        enhancementStalled = false
        temporalReconstruction?.suspend()
        temporalReconstruction = nil
        if enhancementMode != .off { enhancementMode = .off }
        enhancementWindow = nil
        media?.ambient.retire()
        if let compatibility {
            compatibility.decoder.pause()
            retiredCompatibility.append(compatibility)
        }
        compatibility = nil
        compatibilitySeek?.done?()
        compatibilitySeek = nil
        pendingSeek = nil
    }

    func finishVideoTransition(keeping surface: NSView? = nil) {
        retiredCompatibility.removeAll { video in
            guard video.surface !== surface else { return false }
            video.stop()
            return true
        }
    }

    private func install(_ item: AVPlayerItem, autoplay: Bool, position: Double?) {
        stallObservation = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled, object: item, queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self, self.enhancementMode != .off,
                      notification.object as? AVPlayerItem === self.player.currentItem else { return }
                self.disableEnhancement()
            }
        }
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                switch item.status {
                case .readyToPlay where self.phase == .loading:
                    self.updateVideoSize(item.presentationSize)
                    self.dispatch(RS_PREPARED, value: item.duration.seconds)
                    self.refreshMediaInfo()
                    self.updateImageEffects()
                    if !autoplay { self.dispatch(RS_TOGGLE, value: 0) }
                    if let position, position > 0, position < self.duration - 0.5 { self.seek(position) }
                    if autoplay { self.player.playImmediately(atRate: self.speed) }
                    self.prepareNeighbors()
                case .failed:
                    if let url = self.current {
                        self.startCompatibility(url, autoplay: autoplay, position: position)
                    }
                default:
                    break
                }
            }
        }
        sizeObservation = item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                self.updateVideoSize(item.presentationSize)
            }
        }
        endObservation = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self, notification.object as? AVPlayerItem === self.player.currentItem else { return }
                self.dispatch(RS_END)
                self.savePosition()
                if self.preferences.continuous, let next = self.neighbor(1) {
                    self.play(next, automatically: true)
                }
            }
        }
    }

    func toggle() {
        guard phase == .ready else { return }
        enhancementWindow = nil
        if playing {
            if compatibility == nil { player.pause() }
            // A seek in flight owns the clock until its decoder acknowledgement arrives.
            let time = pendingSeek != nil || compatibilitySeek != nil
                ? core.elapsed : (compatibility?.seconds ?? player.currentTime().seconds)
            dispatch(RS_TOGGLE, value: time)
            compatibility?.decoder.pause()
            savePosition()
            return
        }
        let replayFromStart = duration > 0 && core.elapsed == duration &&
            pendingSeek == nil && compatibilitySeek == nil
        if replayFromStart { dispatch(RS_SEEK, value: 0, publish: false) }
        dispatch(RS_TOGGLE, value: core.elapsed)
        if replayFromStart { issueSeek() }
        if let compatibility { compatibility.decoder.play() }
        else { player.playImmediately(atRate: speed) }
    }

    private func prepareNeighbors() {
        let neighbors = [neighbor(1), neighbor(-1)].compactMap { $0 }
        prepared = prepared.filter { neighbors.contains($0.key) }
        let compatibilityNeighbor = neighbors.first { !CompatibilityVideo.nativeExtensions.contains($0.pathExtension.lowercased()) }
        preparedCompatibility = preparedCompatibility.filter { $0.key == compatibilityNeighbor }
        warmup = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .milliseconds(140))
            for url in neighbors {
                guard !Task.isCancelled else { return }
                guard ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue else {
                    self?.prepared.removeAll()
                    self?.preparedCompatibility.removeAll()
                    return
                }
                guard let self else { return }
                if CompatibilityVideo.nativeExtensions.contains(url.pathExtension.lowercased()) {
                    if self.prepared[url] == nil { self.prepared[url] = PreparedVideo(url, standby: true) }
                } else if url == compatibilityNeighbor {
                    if self.preparedCompatibility[url] == nil {
                        self.preparedCompatibility[url] = CompatibilityVideo(url)
                    }
                }
            }
        }
    }

    private static var enhancementPowerAvailable: Bool {
        let process = ProcessInfo.processInfo
        return !process.isLowPowerModeEnabled && process.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }

    var enhancementStatus: String {
        guard preferences.sharpness, phase == .ready else { return "" }
        switch enhancementMode {
        case .temporal: return "时域重建"
        case .detail: return "细节增强"
        case .spatial: return "细节重建"
        case .off: return enhancementStalled ? "已回退至原画" : "当前未启用"
        }
    }

    private func checkEnhancement(wall: Double, time: Double) {
        guard Self.enhancementPowerAvailable else {
            disableEnhancement()
            return
        }
        guard playing, time.isFinite, time < duration - 0.25 else {
            enhancementWindow = nil
            return
        }
        guard let window = enhancementWindow, time >= window.time else {
            enhancementWindow = (wall, time, 0)
            return
        }
        let elapsed = wall - window.wall
        guard elapsed >= 0.8 else { return }
        let slowWindows = time - window.time < 0.85 * elapsed * Double(speed) ? window.slowWindows + 1 : 0
        if slowWindows >= 2 {
            disableEnhancement()
        } else {
            enhancementWindow = (wall, time, slowWindows)
        }
    }

    private func watchCadence(of item: AVPlayerItem, frameRate: Double) {
        // Avoid attaching another AVPlayerItemVideoOutput and copying pixel buffers on a
        // 12 ms main-queue loop. That extra output competed with the enhancement compositor
        // and AmbientLight sampling. Stall protection remains in checkEnhancement(), which
        // already disables enhancement when media time lags wall time.
        _ = item
        _ = frameRate
    }

    private func disableEnhancement() {
        enhancementStalled = true
        updateImageEffects()
    }

    func updateImageEffects(retryEnhancement: Bool = false) {
        cadenceCheck?.cancel()
        cadenceCheck = nil
        imageEffects?.cancel()
        if retryEnhancement { enhancementStalled = false }
        if let compatibility { compatibility.filter(preferences.videoFilter); return }
        guard let item = media?.player.currentItem else { return }
        let sharpness = preferences.sharpness && !enhancementStalled && Self.enhancementPowerAvailable
        let filter = preferences.videoFilter
        let speed = speed
        if !sharpness, enhancementMode != .off {
            temporalReconstruction?.suspend()
            temporalReconstruction = nil
            enhancementMode = .off
            enhancementWindow = nil
            if item.videoComposition != nil { item.videoComposition = nil }
        }
        guard sharpness || filter != .original else {
            if item.videoComposition != nil { item.videoComposition = nil }
            return
        }
        let gpu = Self.imageContext
        imageEffects = Task { [weak self, weak item] in
            guard let asset = item?.asset else { return }
            let reconstruction: TemporalVideoReconstruction?
            let detail: Bool
            let spatial: Bool
            if sharpness, gpu != nil, let tracks = try? await asset.loadTracks(withMediaType: .video),
               tracks.count == 1, let track = tracks.first,
               let (size, frameRate, shortestFrame) = try? await track.load(.naturalSize, .nominalFrameRate, .minFrameDuration),
               frameRate.isFinite, frameRate > 0, frameRate * max(1, speed) <= 60,
               shortestFrame.isNumeric, shortestFrame.seconds >= Double(max(1, speed)) / 60 - 0.000001,
               let characteristics = try? await track.load(.mediaCharacteristics),
               !characteristics.contains(.containsHDRVideo), !Task.isCancelled {
                if TemporalVideoReconstruction.supports(size),
                   shortestFrame.seconds >= Double(max(1, speed)) / 30 - 0.000001 {
                    reconstruction = TemporalVideoReconstruction(frameRate: Double(frameRate), playbackRate: Double(speed))
                } else {
                    reconstruction = nil
                }
                spatial = reconstruction == nil && SpatialVideoReconstruction.supports(size, fps: Double(frameRate), rate: speed) &&
                    shortestFrame.seconds >= Double(max(1, speed)) / 30 - 0.000001
                detail = reconstruction == nil && !spatial && VideoDetailEnhancement.supports(size)
            } else {
                reconstruction = nil
                spatial = false
                detail = false
            }
            guard !Task.isCancelled else { return }
            guard reconstruction != nil || spatial || detail || filter != .original else {
                guard let item, self?.player.currentItem === item else { return }
                self?.temporalReconstruction?.suspend()
                self?.temporalReconstruction = nil
                if self?.enhancementMode != .off { self?.enhancementMode = .off }
                self?.enhancementWindow = nil
                if item.videoComposition != nil { item.videoComposition = nil }
                return
            }
            let composition: AVMutableVideoComposition? = try? await AVMutableVideoComposition.videoComposition(
                with: asset, applyingCIFiltersWithHandler: { request in
                    var image = request.sourceImage
                    let extent = image.extent
                    let outputExtent = CGRect(origin: .zero, size: request.renderSize)
                    if let reconstruction, !extent.isEmpty, !outputExtent.isEmpty {
                        if extent != outputExtent {
                            let scaleX = outputExtent.width / extent.width
                            let scaleY = outputExtent.height / extent.height
                            let input = image.transformed(by: CGAffineTransform(
                                translationX: -extent.minX, y: -extent.minY
                            )).clampedToExtent()
                            let resampler = CIFilter.bicubicScaleTransform()
                            resampler.inputImage = input
                            resampler.scale = Float(scaleY)
                            resampler.aspectRatio = Float(scaleX / scaleY)
                            resampler.parameterB = 0
                            resampler.parameterC = 0.45
                            image = resampler.outputImage ?? input.transformed(
                                by: CGAffineTransform(scaleX: scaleX, y: scaleY)
                            )
                        }
                        image = reconstruction.reconstruct(request.sourceImage, at: request.compositionTime,
                                                           over: image, in: outputExtent).cropped(to: outputExtent)
                    } else if spatial, !extent.isEmpty, !outputExtent.isEmpty {
                        image = SpatialVideoReconstruction.scale(image, into: outputExtent)
                    } else if detail, extent.size == outputExtent.size,
                              VideoDetailEnhancement.supports(extent.size) {
                        image = VideoDetailEnhancement.apply(to: image)
                    }
                    switch filter {
                    case .original: break
                    case .warm, .cool:
                        let red = filter == .warm ? 1.07 : 0.93
                        let blue = filter == .warm ? 0.90 : 1.09
                        image = image.applyingFilter("CIColorMatrix", parameters: [
                            "inputRVector": CIVector(x: red, y: 0, z: 0, w: 0),
                            "inputBVector": CIVector(x: 0, y: 0, z: blue, w: 0)
                        ])
                    case .mono: image = image.applyingFilter("CIPhotoEffectMono")
                    }
                    request.finish(with: image, context: detail || spatial ? nil : gpu)
                }
            )
            guard let item, let self, !Task.isCancelled, self.player.currentItem === item else { return }
            self.temporalReconstruction?.suspend()
            self.temporalReconstruction = nil
            self.enhancementWindow = nil
            let mode: EnhancementMode
            if let composition, let reconstruction, TemporalVideoReconstruction.supports(composition.renderSize) {
                let size = composition.renderSize
                composition.renderSize = CGSize(width: 2 * size.width, height: 2 * size.height)
                if self.pendingSeek != nil { reconstruction.suspend() }
                self.temporalReconstruction = reconstruction
                mode = .temporal
            } else if let composition, spatial {
                let size = composition.renderSize
                composition.renderSize = CGSize(width: 1.5 * size.width, height: 1.5 * size.height)
                mode = .spatial
            } else if let composition, detail, VideoDetailEnhancement.supports(composition.renderSize) {
                mode = .detail
            } else {
                mode = .off
            }
            item.videoComposition = mode == .off && filter == .original ? nil : composition
            if self.enhancementMode != mode { self.enhancementMode = mode }
            if let composition, mode != .off, composition.frameDuration.seconds > 0 {
                self.watchCadence(of: item, frameRate: 1 / composition.frameDuration.seconds)
            }
        }
    }

    func seek(_ seconds: Double, completion: (() -> Void)? = nil) {
        guard phase == .ready, duration > 0, seconds.isFinite else { return }
        dispatch(RS_SEEK, value: seconds, publish: false)
        issueSeek(completion: completion)
        savePosition()
    }

    func savePosition() {
        guard phase == .ready, let current else { return }
        resumeSavedAt = ProcessInfo.processInfo.systemUptime
        preferences.saveResume(path: current.path, time: clock.elapsed, duration: duration)
    }

    func leaveForLibrary() {
        guard phase == .ready, let current else { return }
        let time = pendingSeek != nil || compatibilitySeek != nil
            ? clock.elapsed : (compatibility?.seconds ?? player.currentTime().seconds)
        if playing { toggle() }
        preferences.saveResume(path: current.path, time: time.isFinite ? time : clock.elapsed,
                               duration: duration, leavingPlayer: true)
    }

    private func issueSeek(completion: (() -> Void)? = nil) {
        if let compatibility {
            compatibilitySeek?.done?()
            compatibilitySeek = (core.elapsed, CACurrentMediaTime() + 1.5, completion)
            compatibility.seek(core.elapsed)
            return
        }
        let request = UUID()
        pendingSeek = request
        temporalReconstruction?.suspend()
        enhancementWindow = nil
        player.seek(to: CMTime(seconds: core.elapsed, preferredTimescale: 1000),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self else { return }
                guard self.pendingSeek == request else { completion?(); return }
                self.pendingSeek = nil
                let time = self.player.currentTime()
                self.temporalReconstruction?.resume(at: time)
                if !finished || !self.playing {
                    self.dispatch(RS_SAMPLE, value: time.seconds, publish: false)
                    if !self.playing { self.savePosition() }
                }
                completion?()
            }
        }
    }

    func step(_ offset: Int) {
        guard let url = neighbor(offset) else { return }
        play(url)
    }

    func setSpeed(_ value: Float) {
        let previous = speed
        dispatch(RS_SPEED, value: Double(value))
        if let compatibility { compatibility.decoder.rate = speed }
        else if playing { player.rate = speed }
        if preferences.sharpness, speed != previous { updateImageEffects() }
    }

    func toggleMute() {
        if preferences.adaptiveVolume, volume == 0, manualVolume > 0 {
            let suggested = volumeLimit < 1 ? volumeLimit : Self.initialAdaptiveVolume
            let usesSuggestion = volumeLimit < 1 || media?.ambient.checksVolume == true
            setOutputVolume(usesSuggestion ? suggested : manualVolume)
        } else {
            dispatch(RS_MUTE)
            applyVolume()
        }
    }

    private func setOutputVolume(_ value: Float) {
        dispatch(RS_VOLUME, value: Double(value))
        applyVolume()
    }

    private func applyVolume() {
        media?.ambient.protectedVolume = preferences.adaptiveVolume ? volume : nil
        media?.player.volume = volume
        compatibility?.volume(volume)
    }

    func setAdaptiveVolume(_ enabled: Bool) {
        preferences.adaptiveVolume = enabled
        if enabled, let media, let current {
            checkVolume(for: media, at: current)
        } else {
            volumeLookup?.cancel()
            media?.ambient.checksVolume = false
            volumeCacheKey = nil
            volumeLimit = 1
            if volume > 0 { setOutputVolume(manualVolume) }
        }
        applyVolume()
    }

    private func checkVolume(for media: PreparedVideo, at url: URL) {
        volumeLookup?.cancel()
        volumeCacheKey = nil
        volumeLimit = 1
        media.ambient.checksVolume = true
        if volume > 0 { setOutputVolume(Self.initialAdaptiveVolume) }
        volumeLookup = Task(priority: .utility) { [weak self, weak media] in
            let key = await Task.detached(priority: .utility) {
                let file = URL(fileURLWithPath: url.path)
                guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .creationDateKey]),
                      let bytes = values.fileSize, let modified = values.contentModificationDate else { return nil as String? }
                return "\(bytes):\(modified.timeIntervalSince1970):\(values.creationDate?.timeIntervalSince1970 ?? 0):\(file.path)"
            }.value
            guard !Task.isCancelled, let self, let media, self.media === media, let key else { return }
            self.volumeCacheKey = key
            if media.ambient.checksVolume, let limit = self.preferences.volumeLimit(for: key) {
                self.acceptVolumeLimit(limit)
                media.ambient.checksVolume = false
            } else if self.volumeLimit < 1 {
                self.preferences.rememberVolumeLimit(self.volumeLimit, for: key)
            }
        }
    }

    private func acceptVolumeLimit(_ limit: Float) {
        let suggested = max(0.01, floor(limit * 100 + 0.0001) / 100)
        guard suggested < volumeLimit else { return }
        volumeLimit = suggested
        if volume > 0 { setOutputVolume(suggested) }
        if let key = volumeCacheKey { preferences.rememberVolumeLimit(volumeLimit, for: key) }
    }

    private func updateVideoSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        dispatch(RS_SIZE, value: size.width, extra: size.height)
    }

    func refreshMediaInfo() {
        mediaInfoTask?.cancel()
        guard preferences.showsMediaInfo, phase == .ready else {
            if !mediaInfo.isEmpty { mediaInfo = [] }
            return
        }
        if let compatibility {
            let info = compatibility.videoTrackInfo
            mediaInfo = Self.mediaInfoLines(size: compatibility.decoder.videoSize, fps: info.fps,
                                            codec: info.codec, engine: "VLC")
            return
        }
        guard let item = media?.item else { return }
        mediaInfoTask = Task { [weak self, weak item] in
            guard let item else { return }
            let tracks = (try? await item.asset.loadTracks(withMediaType: .video)) ?? []
            let track = tracks.first { assetTrack in
                item.tracks.contains { $0.isEnabled && $0.assetTrack?.trackID == assetTrack.trackID }
            } ?? tracks.first
            let fps = try? await track?.load(.nominalFrameRate)
            let formats = try? await track?.load(.formatDescriptions)
            guard !Task.isCancelled, let self, self.media?.item === item,
                  self.preferences.showsMediaInfo, self.phase == .ready else { return }
            self.mediaInfo = Self.mediaInfoLines(size: item.presentationSize, fps: fps.map(Double.init),
                                               codec: formats?.first.map(CMFormatDescriptionGetMediaSubType),
                                               engine: "AVFoundation")
        }
    }

    private static func mediaInfoLines(size: CGSize, fps: Double?, codec: UInt32?, engine: String) -> [String] {
        var specs: [String] = []
        if size.width.isFinite, size.height.isFinite, size.width >= 1, size.height >= 1,
           size.width < 100_000, size.height < 100_000 {
            specs.append("\(Int(size.width.rounded())) × \(Int(size.height.rounded()))")
        }
        if let fps, fps.isFinite, fps > 0 {
            specs.append(fps.formatted(.number.precision(.fractionLength(0...2))) + " fps")
        }
        if let codec {
            let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: codec >> $0) }
            if bytes.allSatisfy({ (32...126).contains($0) }) {
                let fourCC = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
                switch fourCC.lowercased() {
                case "avc1", "avc3", "h264": specs.append("H.264")
                case "hvc1", "hev1", "hevc": specs.append("HEVC")
                case "vp09", "vp9": specs.append("VP9")
                case "av01", "av1": specs.append("AV1")
                default: if !fourCC.isEmpty { specs.append(fourCC.uppercased()) }
                }
            }
        }
        let decoder = engine + " · 硬/软解未知"
        return specs.isEmpty ? [decoder] : [specs.joined(separator: " · "), decoder]
    }

    private func startCompatibility(_ url: URL, autoplay: Bool, position: Double?) {
        detachCurrentPlayback()
        media = nil
        if volume > 0 { setOutputVolume(manualVolume) }
        let video = preparedCompatibility.removeValue(forKey: url) ?? CompatibilityVideo(url)
        compatibility = video
        objectWillChange.send()
        video.volume(autoplay ? volume : 0)
        var ended = false
        let started = CACurrentMediaTime()
        video.start { [weak self, weak video] in
            guard let self, let video, self.compatibility === video, self.phase != .failed else { return }
            if video.failed || (self.phase == .loading && CACurrentMediaTime() - started > 15 && !video.ready) {
                self.dispatch(RS_ERROR)
                video.stop()
                return
            }
            if self.phase == .loading, video.ready {
                video.playbackReady()
                self.updateVideoSize(video.decoder.videoSize)
                self.dispatch(RS_PREPARED, value: video.duration)
                self.refreshMediaInfo()
                video.decoder.rate = self.speed
                self.updateImageEffects()
                if !autoplay { video.decoder.pause(); self.dispatch(RS_TOGGLE, value: 0) }
                if let position, position > 0, position < self.duration - 0.5 { self.seek(position) }
                video.volume(self.volume)
                self.prepareNeighbors()
            }
            guard self.phase == .ready else { return }
            if video.ended {
                guard !ended else { return }
                ended = true
                self.dispatch(RS_END)
                self.savePosition()
                if self.preferences.continuous, let next = self.neighbor(1) { self.play(next, automatically: true) }
                return
            }
            ended = false
            let seek = self.compatibilitySeek
            // VLC processes pause on its decoder thread; take the confirmed time rather
            // than leaving the UI on the playing sample captured at the click.
            guard self.playing || video.decoder.state == .paused || seek != nil else { return }
            let time = video.seconds
            if let seek {
                guard abs(time - seek.target) < 0.5 || (self.playing && CACurrentMediaTime() > seek.deadline) else { return }
                self.compatibilitySeek = nil
            }
            let previous = self.core.elapsed
            self.dispatch(RS_SAMPLE, value: time, publish: false)
            seek?.done?()
            if self.playing ? ProcessInfo.processInfo.systemUptime - self.resumeSavedAt >= 5 : previous != self.core.elapsed {
                self.savePosition()
            }
        }
    }

    private func dispatch(
        _ command: Int, index: Int64 = 0, count: Int64 = 0,
        value: Double = 0, extra: Double = 0, publish: Bool = true
    ) {
        let next = rs_update(core, UInt32(command), index, count, value, extra)
        if publish && (command == RS_SELECT || command == RS_REINDEX || command == RS_END || core.phase != next.phase ||
                       core.playing != next.playing || core.aspect != next.aspect ||
                       core.rate != next.rate || core.volume != next.volume) {
            objectWillChange.send()
        }
        core = next
        if clock.elapsed != next.elapsed { clock.elapsed = next.elapsed }
    }
}

final class PlayerSurface: NSView {
    override func makeBackingLayer() -> CALayer { AVPlayerLayer() }
}

@MainActor
final class PreparedVideo {
    let item: AVPlayerItem
    let player = AVPlayer()
    let surface = PlayerSurface()
    let ambient = AmbientLight()
    private let scope: URL?
    private var preparation: Task<Void, Never>?
    private var readiness: NSKeyValueObservation?
    private(set) var unsupported = false
    var onUnsupported: (() -> Void)?

    init(_ url: URL, standby: Bool = false) {
        scope = url.startAccessingSecurityScopedResource() ? url : nil
        item = AVPlayerItem(asset: AVURLAsset(url: url))
        player.actionAtItemEnd = .pause
        player.automaticallyWaitsToMinimizeStalling = false
        surface.frame.size = CGSize(width: 16, height: 9)
        surface.wantsLayer = true
        surface.layer?.backgroundColor = NSColor.black.cgColor
        (surface.layer as? AVPlayerLayer)?.player = player
        if standby {
            readiness = item.observe(\.status, options: [.new]) { [weak self] item, _ in
                Task { @MainActor in
                    guard let self, self.readiness != nil, item.status == .readyToPlay,
                          self.player.status == .readyToPlay else { return }
                    self.player.preroll(atRate: 1) { _ in }
                }
            }
        }
        preparation = Task { [weak self, ambient, item] in
            if let tracks = try? await item.asset.load(.tracks) {
                for kind in [AVMediaType.video, .audio] {
                    let candidates = tracks.filter { $0.mediaType == kind }
                    guard !candidates.isEmpty else { continue }
                    var decodable = false
                    for track in candidates {
                        if (try? await track.load(.isDecodable)) != false { decodable = true; break }
                    }
                    if !decodable {
                        self?.unsupported = true
                        self?.onUnsupported?()
                        return
                    }
                }
            }
            await ambient.attachAudio(to: item)
            guard !Task.isCancelled else { return }
            self?.player.replaceCurrentItem(with: item)
        }
    }

    func activate() {
        guard readiness != nil else { return }
        readiness = nil
        player.cancelPendingPrerolls()
    }

    deinit {
        preparation?.cancel()
        scope?.stopAccessingSecurityScopedResource()
    }
}
