import AppKit
import ImageIO
import Combine
import UniformTypeIdentifiers

@MainActor
final class Preferences: ObservableObject {
    enum Backdrop: String {
        case charcoal, black, slate
    }

    struct ResumePoint: Codable, Equatable {
        let path: String
        let time: Double
    }

    private struct VolumeSample: Codable {
        let file: String
        let limit: Float
    }

    private let store: UserDefaults
    private lazy var volumeSamples = store.data(forKey: "adaptiveVolumeBassSamples")
        .flatMap { try? JSONDecoder().decode([VolumeSample].self, from: $0) } ?? []
    private(set) var albumRevision = 0
    @Published private(set) var albums: [String: [String]] {
        didSet { albumRevision += 1; store.set(albums, forKey: "mediaAlbums") }
    }
    private(set) var listRevision = 0
    private(set) var favoritesRevision = 0
    @Published private(set) var library: [String] { didSet { listRevision += 1; store.set(library, forKey: "videoLibrary") } }
    @Published private var videoNames: [String: String] { didSet { listRevision += 1; store.set(videoNames, forKey: "videoNames") } }
    @Published private(set) var favorites: [String] { didSet { favoritesRevision += 1; store.set(favorites, forKey: "favoriteVideos") } }
    private var resumePositions: [String: Double] {
        didSet { store.set(resumePositions, forKey: "videoResumePositions") }
    }
    @Published private(set) var resumePoint: ResumePoint? {
        didSet { store.set(resumePoint.flatMap { try? JSONEncoder().encode($0) }, forKey: "resumePoint") }
    }
    @Published var backdrop: Backdrop { didSet { store.set(backdrop.rawValue, forKey: "backdrop") } }
    @Published var opacity: Float { didSet { store.set(opacity, forKey: "backgroundOpacity") } }
    @Published var glowEnabled: Bool { didSet { store.set(glowEnabled, forKey: "backgroundGlowEnabled") } }
    @Published private(set) var glowStrength: Float { didSet { store.set(glowStrength, forKey: "backgroundGlowStrength") } }
    @Published private(set) var themeColor: String { didSet { store.set(themeColor, forKey: "themeColor") } }
    @Published var roundedVideo: Bool { didSet { store.set(roundedVideo, forKey: "roundedVideo") } }
    @Published var thumbnailQueue: Bool { didSet { store.set(thumbnailQueue, forKey: "thumbnailQueue") } }
    @Published var sharpness: Bool { didSet { store.set(sharpness, forKey: "sharpness") } }
    @Published var videoFilter: Playback.VideoFilter { didSet { store.set(videoFilter.rawValue, forKey: "videoFilter") } }
    @Published var speed: Float { didSet { store.set(speed, forKey: "defaultSpeed") } }
    @Published var framing: Playback.Framing { didSet { store.set(Int(framing.rawValue), forKey: "defaultFraming") } }
    @Published var volume: Float { didSet { store.set(volume, forKey: "defaultVolume") } }
    @Published var autoplay: Bool { didSet { store.set(autoplay, forKey: "autoplay") } }
    @Published var adaptiveVolume: Bool { didSet { store.set(adaptiveVolume, forKey: "adaptiveVolume") } }
    @Published var showsMediaInfo: Bool { didSet { store.set(showsMediaInfo, forKey: "showsMediaInfo") } }
    @Published var backgroundPlayback: Bool { didSet { store.set(backgroundPlayback, forKey: "backgroundPlayback") } }
    @Published var continuous: Bool { didSet { store.set(continuous, forKey: "continuous") } }
    @Published private(set) var picture: NSImage?
    @Published private(set) var pictureError: String?
    @Published private(set) var importing = false

    init(store: UserDefaults = .standard) {
        self.store = store
        albums = store.dictionary(forKey: "mediaAlbums") as? [String: [String]] ?? [:]
        library = store.stringArray(forKey: "videoLibrary") ?? []
        videoNames = store.dictionary(forKey: "videoNames") as? [String: String] ?? [:]
        favorites = store.stringArray(forKey: "favoriteVideos") ?? []
        let previousResume = store.data(forKey: "resumePoint").flatMap {
            try? JSONDecoder().decode(ResumePoint.self, from: $0)
        }
        var positions = store.dictionary(forKey: "videoResumePositions") as? [String: Double] ?? [:]
        if let previousResume, previousResume.time.isFinite, previousResume.time >= 1,
           positions[previousResume.path] == nil {
            positions[previousResume.path] = previousResume.time
        }
        resumePositions = positions
        resumePoint = previousResume
        store.register(defaults: ["backgroundOpacity": 0.78, "backgroundGlowEnabled": true, "backgroundGlowStrength": 1.0,
                                  "defaultSpeed": 1.0, "defaultVolume": 1.0,
                                  "autoplay": true, "continuous": true])
        backdrop = Backdrop(rawValue: store.string(forKey: "backdrop") ?? "") ?? .charcoal
        opacity = min(1, max(0.58, store.float(forKey: "backgroundOpacity")))
        glowEnabled = store.bool(forKey: "backgroundGlowEnabled")
        glowStrength = Self.clampedGlowStrength(store.double(forKey: "backgroundGlowStrength"))
        themeColor = Self.validThemeColor(store.string(forKey: "themeColor") ?? "") ?? "#E2AC63"
        roundedVideo = store.bool(forKey: "roundedVideo")
        thumbnailQueue = store.bool(forKey: "thumbnailQueue")
        sharpness = store.bool(forKey: "sharpness")
        videoFilter = Playback.VideoFilter(rawValue: store.string(forKey: "videoFilter") ?? "") ?? .original
        speed = min(2, max(0.5, store.float(forKey: "defaultSpeed")))
        framing = UInt32(exactly: store.integer(forKey: "defaultFraming")).flatMap(Playback.Framing.init(rawValue:)) ?? .automatic
        volume = min(1, max(0, store.float(forKey: "defaultVolume")))
        autoplay = store.bool(forKey: "autoplay")
        adaptiveVolume = store.bool(forKey: "adaptiveVolume")
        showsMediaInfo = store.bool(forKey: "showsMediaInfo")
        backgroundPlayback = store.bool(forKey: "backgroundPlayback")
        continuous = store.bool(forKey: "continuous")
        if store.bool(forKey: "useBackgroundImage"), let url = Self.imageURL {
            picture = NSImage(contentsOf: url)
        }
    }

    func rememberVideos(_ urls: [URL]) {
        var seen = Set(library)
        let additions = urls.map(\.path).filter { seen.insert($0).inserted }
        if !additions.isEmpty { library.append(contentsOf: additions) }
    }

    func updateAlbum(_ name: String, replacing old: String?, indices: [Int]) {
        guard !name.isEmpty, name.count <= 60, old == name || albums[name] == nil,
              old.map({ albums[$0] != nil }) ?? true, indices.allSatisfy(library.indices.contains) else { return }
        var updated = albums
        if let old { updated.removeValue(forKey: old) }
        updated[name] = indices.map { library[$0] }
        albums = updated
    }

    func deleteAlbum(_ name: String) { albums.removeValue(forKey: name) }

    func moveLibraryVideo(from: Int, to: Int) {
        guard library.indices.contains(from), library.indices.contains(to), from != to else { return }
        var reordered = library
        reordered.insert(reordered.remove(at: from), at: to)
        library = reordered
    }

    func removeVideoFromLibrary(_ path: String) {
        if library.contains(path) { library.removeAll { $0 == path } }
        if !albums.isEmpty { albums = albums.mapValues { $0.filter { $0 != path } } }
        if resumePoint?.path == path { resumePoint = nil }
    }

    func volumeLimit(for file: String) -> Float? {
        volumeSamples.first { $0.file == file }?.limit
    }

    func rememberVolumeLimit(_ limit: Float, for file: String) {
        guard limit.isFinite, limit > 0, limit < 1, volumeLimit(for: file) != limit else { return }
        volumeSamples.removeAll { $0.file == file }
        volumeSamples.insert(VolumeSample(file: file, limit: limit), at: 0)
        if volumeSamples.count > 256 { volumeSamples.removeLast(volumeSamples.count - 256) }
        store.set(try? JSONEncoder().encode(volumeSamples), forKey: "adaptiveVolumeBassSamples")
    }

    func toggleFavorite(_ path: String) {
        if let index = favorites.firstIndex(of: path) {
            favorites.remove(at: index)
        } else {
            favorites.insert(path, at: 0)
        }
    }

    func videoName(_ url: URL) -> String {
        videoNames[url.path] ?? url.deletingPathExtension().lastPathComponent
    }

    func renameVideo(_ url: URL, to name: String) {
        let title = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(180))
        guard !title.isEmpty else { return }
        videoNames[url.path] = title == url.deletingPathExtension().lastPathComponent ? nil : title
    }

    func setThemeColor(_ color: String) {
        if let color = Self.validThemeColor(color), color != themeColor { themeColor = color }
    }

    func setGlowStrength(_ value: Double) {
        let strength = Self.clampedGlowStrength(value)
        if strength != glowStrength { glowStrength = strength }
    }

    private static func clampedGlowStrength(_ value: Double) -> Float {
        value.isFinite ? Float(min(1.5, max(0, value))) : 1
    }

    private static func validThemeColor(_ color: String) -> String? {
        guard color.utf8.count == 7, color.range(of: "^#[0-9a-fA-F]{6}$", options: .regularExpression) != nil else { return nil }
        return color.uppercased()
    }

    func resumeTime(for path: String) -> Double? {
        resumePositions[path]
    }

    func saveResume(path: String, time: Double, duration: Double, leavingPlayer: Bool = false) {
        guard time.isFinite, duration.isFinite, duration > 0 else { return }
        let unfinished = time < duration - 0.5
        let position: Double? = time >= 1 && unfinished ? time : nil
        if resumePositions[path] != position { resumePositions[path] = position }
        if leavingPlayer || position != nil {
            let point = ResumePoint(path: path, time: unfinished ? max(0, time) : 0)
            if resumePoint != point { resumePoint = point }
        } else if resumePoint?.path == path {
            resumePoint = nil
        }
    }

    func relocateVideo(from old: String, to new: String) {
        guard old != new else { return }
        func replace(_ paths: [String]) -> [String] {
            var seen = Set<String>()
            return paths.map { $0 == old ? new : $0 }.filter { seen.insert($0).inserted }
        }
        if library.contains(old) { library = replace(library) }
        if !albums.isEmpty { albums = albums.mapValues(replace) }
        if favorites.contains(old) { favorites = replace(favorites) }
        if let title = videoNames[old] {
            var names = videoNames
            names.removeValue(forKey: old)
            names[new] = title
            videoNames = names
        }
        if let time = resumePositions[old] {
            var positions = resumePositions
            positions.removeValue(forKey: old)
            positions[new] = time
            resumePositions = positions
        }
        if let point = resumePoint, point.path == old {
            resumePoint = ResumePoint(path: new, time: point.time)
        }
    }

    #if QA
    func persistedResumeState() -> ResumePoint? {
        store.data(forKey: "resumePoint").flatMap { try? JSONDecoder().decode(ResumePoint.self, from: $0) }
    }
    #endif

    private static var imageURL: URL? {
        guard let identifier = Bundle.main.bundleIdentifier else { return nil }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent(identifier, isDirectory: true).appendingPathComponent("background.jpg")
    }

    func importPicture() {
        guard !importing, let window = NSApp.keyWindow else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.prompt = "设为背景"
        panel.beginSheetModal(for: window) { [weak self] result in
            guard result == .OK, let source = panel.url else { return }
            self?.loadPicture(source)
        }
    }

    func loadPicture(_ source: URL) {
        guard !importing else { return }
        importing = true
        pictureError = nil
        Task {
            defer { importing = false }
            do {
                let data = try await Task.detached(priority: .userInitiated) {
                    try Self.resizedPicture(source)
                }.value
                guard let destination = Self.imageURL, let image = NSImage(data: data) else { throw CocoaError(.fileReadCorruptFile) }
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: destination, options: .atomic)
                store.set(true, forKey: "useBackgroundImage")
                picture = image
            } catch {
                pictureError = "无法读取这张图片，请选择另一张。"
            }
        }
    }

    nonisolated private static func resizedPicture(_ url: URL) throws -> Data {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1800
              ] as CFDictionary) else { throw CocoaError(.fileReadCorruptFile) }
        let data = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(output, image, [kCGImageDestinationLossyCompressionQuality: 0.86] as CFDictionary)
        guard CGImageDestinationFinalize(output) else { throw CocoaError(.fileWriteUnknown) }
        return data as Data
    }

    func clearPicture() {
        store.set(false, forKey: "useBackgroundImage")
        picture = nil
        pictureError = nil
    }
}
