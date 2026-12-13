import AppKit
import VLCKit

@MainActor
final class CompatibilityVideo {
    static let extensions = Set("mkv mk3d webm avi divx xvid wmv asf flv f4v ogv ogm mpg mpeg m2v m1v ts mts m2ts m2t vob vro mod tod rm rmvb 3gp 3g2 mov mp4 m4v mxf dv nut nsv y4m ivf h264 h265 hevc av1 mpegts amv wtv rec gxf".split(separator: " ").map(String.init))
    static let nativeExtensions: Set<String> = ["mov", "mp4", "m4v", "3gp", "3g2", "dv"]
    private static let library = VLCLibrary(options: ["--avcodec-hw=any", "--no-play-and-pause", "--no-video-title-show", "--no-osd"])
    let surface = VLCVideoView(frame: .zero)
    let decoder: VLCMediaPlayer
    private let scope: URL?
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var update: (() -> Void)?

    init(_ url: URL) {
        scope = url.startAccessingSecurityScopedResource() ? url : nil
        decoder = VLCMediaPlayer(library: Self.library)
        surface.wantsLayer = true
        surface.backColor = .black
        decoder.drawable = surface
        decoder.media = VLCMedia(url: url)
    }

    var seconds: Double { Double(max(0, libvlc_media_player_get_time(decoder.libVLCMediaPlayer))) / 1000 }
    var duration: Double { Double(max(0, libvlc_media_player_get_length(decoder.libVLCMediaPlayer))) / 1000 }
    var ended: Bool { decoder.state == .ended }
    var failed: Bool { decoder.state == .error }
    var ready: Bool { decoder.hasVideoOut && decoder.videoSize.width > 0 }

    var videoTrackInfo: (fps: Double?, codec: UInt32?) {
        let tracks = decoder.media?.tracksInformation as? [[String: Any]]
        let track = tracks?.first { ($0[VLCMediaTracksInformationType] as? String) == VLCMediaTracksInformationTypeVideo }
        let numerator = (track?[VLCMediaTracksInformationFrameRate] as? NSNumber)?.doubleValue
        let denominator = (track?[VLCMediaTracksInformationFrameRateDenominator] as? NSNumber)?.doubleValue ?? 0
        let codec = (track?[VLCMediaTracksInformationCodec] as? NSNumber)?.uint32Value
        return (denominator > 0 ? numerator.map { $0 / denominator } : nil, codec?.byteSwapped)
    }

    func start(update: @escaping () -> Void) {
        self.update = update
        scheduleUpdates(every: 0.03)
        observers.append(NotificationCenter.default.addObserver(forName: NSNotification.Name("VLCMediaPlayerStateChanged"),
            object: decoder, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.update?() }
            })
        decoder.play()
    }

    func playbackReady() { scheduleUpdates(every: 0.12) }

    private func scheduleUpdates(every interval: TimeInterval) {
        timer?.invalidate()
        let tick = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.update?() }
        }
        tick.tolerance = min(0.02, interval / 5)
        timer = tick
        RunLoop.main.add(tick, forMode: .common)
    }

    func seek(_ seconds: Double) { decoder.time = VLCTime(number: NSNumber(value: Int64((seconds * 1000).rounded()))) }
    func volume(_ value: Float) { decoder.audio?.volume = Int32((value * 100).rounded()) }

    func filter(_ style: Playback.VideoFilter) {
        let filter = decoder.adjustFilter
        filter.isEnabled = style != .original
        if style != .original {
            filter.saturation.value = NSNumber(value: style == .mono ? 0 : 1)
            filter.hue.value = NSNumber(value: style == .warm ? 7 : style == .cool ? -7 : 0)
        }
    }

    func stop() {
        update = nil
        timer?.invalidate()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        decoder.stop()
        decoder.drawable = nil
    }

    deinit {
        scope?.stopAccessingSecurityScopedResource()
    }
}
