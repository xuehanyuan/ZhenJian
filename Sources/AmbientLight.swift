import AppKit
import Accelerate
import AVFoundation
import MediaToolbox
import os

@MainActor
final class AmbientLight {
    let layer = CALayer()
    private let lobes = [CAGradientLayer(), CAGradientLayer()]
    private let colorQueue = DispatchQueue(label: "frame.ambient-color", qos: .utility)
    private var timer: Timer?
    private weak var item: AVPlayerItem?
    private var output: AVPlayerItemVideoOutput?
    private var meter: AudioMeter?
    var checksVolume = false { didSet { meter?.setVolumeCheck(checksVolume) } }
    var protectedVolume: Float? { didSet { meter?.setProtectedVolume(protectedVolume) } }
    func takeVolumeLimit() -> Float? { meter?.takeVolumeLimit() }
    #if QA
    var protectedPeaks: (input: Float, output: Float)? { meter?.protectedPeaks }
    #endif
    private var lastColorSample = -Double.infinity
    private var readingColor = false
    private var lit = false
    private var positionedStage: CGRect?
    private var positionedBounds: CGRect?
    private var motion: Float = 0
    private var contrast: Float = 1
    private var lastTheme: FrameTheme?
    private static let baseProfile: [CGFloat] = [0.72, 0.47, 0.20, 0.048, 0]
    private static let softProfile = equalAreaProfile([0.36, 0.31, 0.23, 0.11, 0])
    private static let crispProfile = equalAreaProfile([0.92, 0.53, 0.17, 0.011, 0])

    private static func equalAreaProfile(_ profile: [CGFloat]) -> [CGFloat] {
        // Area weights for linear interpolation at the radial gradient's five stops.
        let weights: [CGFloat] = [0.0225333333333333, 0.1352, 0.2704, 0.368, 0.2038666666666667]
        func area(_ values: [CGFloat]) -> CGFloat { zip(values, weights).reduce(0) { $0 + $1.0 * $1.1 } }
        let gain = area(baseProfile) / area(profile)
        return profile.map { $0 * gain }
    }

    private var contrastProfile: [CGFloat] {
        if contrast == 1 { return Self.baseProfile }
        let stronger = contrast > 1
        let mix = CGFloat(stronger ? (contrast - 1) * 2 : 1 - contrast)
        let endpoint = stronger ? Self.crispProfile : Self.softProfile
        return zip(Self.baseProfile, endpoint).map { base, limit in base + (limit - base) * mix }
    }
    private static let colorInterval: TimeInterval = 0.32

    init() {
        layer.masksToBounds = true
        for lobe in lobes {
            lobe.type = .radial
            lobe.startPoint = CGPoint(x: 0.5, y: 0.5)
            lobe.endPoint = CGPoint(x: 1, y: 1)
            lobe.locations = [0, 0.26, 0.52, 0.78, 1]
            layer.addSublayer(lobe)
        }
        layer.isHidden = true
        layer.opacity = 0
    }

    func retire() {
        stopUpdating()
        // The active item must keep its output when paused or when the stage
        // hides; removing it can reset the visible frame and media time.
        if let output { item?.remove(output) }
        output = nil
        item = nil
        meter = nil
        fade(to: 0)
    }

    func attachAudio(to item: AVPlayerItem) async {
        self.item = item
        guard let tracks = try? await item.asset.loadTracks(withMediaType: .audio),
              !Task.isCancelled, self.item === item,
              let track = tracks.first(where: { track in
                  item.tracks.contains { $0.assetTrack?.trackID == track.trackID && $0.isEnabled }
              }) ?? tracks.first else { return }
        let meter = AudioMeter()
        meter.setVolumeCheck(checksVolume)
        meter.setProtectedVolume(protectedVolume)
        guard let tap = meter.makeTap() else { return }
        let parameters = AVMutableAudioMixInputParameters(track: track)
        parameters.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        item.audioMix = mix
        self.meter = meter
    }

    func position(_ stage: CGRect?, in bounds: CGRect, playback: Playback, refreshPlayback: Bool = true) {
        guard let stage, stage.intersects(bounds) else {
            guard positionedStage != nil else { return }
            positionedStage = nil
            stopUpdating()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.isHidden = true
            layer.removeAnimation(forKey: "presence")
            layer.opacity = 0
            CATransaction.commit()
            return
        }
        let entering = positionedStage == nil
        if positionedStage != stage || positionedBounds != bounds || layer.isHidden == lit {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if positionedBounds != bounds {
                positionedBounds = bounds
                layer.frame = bounds
                lobes[0].bounds = CGRect(x: 0, y: 0, width: bounds.width * 1.50, height: bounds.height * 1.92)
                lobes[1].bounds = CGRect(x: 0, y: 0, width: bounds.width * 1.28, height: bounds.height * 1.54)
                lobes[1].position = CGPoint(x: bounds.width * 0.79, y: bounds.height * 0.68)
            }
            if positionedStage != stage {
                positionedStage = stage
                lobes[0].position = CGPoint(x: stage.minX + stage.width * 0.31, y: stage.minY + stage.height * 0.32)
            }
            layer.isHidden = !lit
            CATransaction.commit()
        }
        if contrast != playback.preferences.glowStrength {
            contrast = playback.preferences.glowStrength
            if let lastTheme { show(lastTheme, animate: false) }
        }
        guard refreshPlayback || entering else { return }
        guard playback.phase == .ready, playback.playing, playback.player.timeControlStatus == .playing,
              let item, playback.player.currentItem === item else {
            stopUpdating()
            fade(to: 0)
            return
        }
        if output == nil {
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            ])
            item.add(output)
            self.output = output
        }
        if lit { fade(to: 1) }
        let shouldPulse = canPulse(playback)
        meter?.enabled = shouldPulse
        scheduleUpdates(playback, pulsing: shouldPulse)
    }

    private func fade(to opacity: Float) {
        guard layer.opacity != opacity else { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let from = layer.presentation()?.opacity ?? layer.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = opacity
        if !reduceMotion {
            let animation = CABasicAnimation(keyPath: "opacity")
            animation.fromValue = from
            animation.toValue = opacity
            animation.duration = opacity > 0 ? 0.86 : 1.06
            animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(animation, forKey: "presence")
        }
        CATransaction.commit()
    }

    private func stopUpdating() {
        timer?.invalidate()
        timer = nil
        meter?.enabled = false
    }

    private func canPulse(_ playback: Playback) -> Bool {
        meter != nil && playback.player.rate > 0 && playback.volume > 0 &&
            !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private func scheduleUpdates(_ playback: Playback, pulsing: Bool) {
        // While a videoComposition enhancement is active, keep the glow timer on the
        // slower color interval. Motion opacity still updates on each tick, just less often.
        let enhancing = playback.player.currentItem?.videoComposition != nil
        let wantsPulse = (pulsing || motion > 0) && !enhancing
        let interval = wantsPulse ? 1.0 / 30 : Self.colorInterval
        guard timer?.timeInterval != interval else { return }
        timer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self, weak playback] timer in
            MainActor.assumeIsolated {
                guard let self, let playback else { timer.invalidate(); return }
                self.update(playback)
            }
        }
        timer.tolerance = interval / 7
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func update(_ playback: Playback) {
        guard let output, let item, playback.player.currentItem === item, playback.phase == .ready else { return }
        let time = playback.player.currentTime()
        let now = CACurrentMediaTime()
        if !readingColor, now - lastColorSample >= Self.colorInterval - 0.01,
           output.hasNewPixelBuffer(forItemTime: time),
           let frame = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) {
            lastColorSample = now
            readingColor = true
            let frame = ReadOnlyFrame(buffer: frame)
            colorQueue.async { [weak self] in
                let theme = FrameTheme.sample(frame.buffer)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.readingColor = false
                    guard self.output === output, self.timer != nil, self.positionedStage != nil, let theme else { return }
                    self.show(theme)
                }
            }
        }

        let shouldPulse = meter?.enabled == true
        let level = shouldPulse ? (meter?.level(at: time.seconds) ?? 0) * sqrt(playback.volume) : 0
        let target = min(1, max(0, (level - 0.012) * 4.5))
        let next = motion + (target - motion) * (target > motion ? 0.53 : 0.22)
        applyMotion(abs(next - target) < 0.008 ? target : next)
        scheduleUpdates(playback, pulsing: shouldPulse)
    }

    private func applyMotion(_ value: Float) {
        let primaryOpacity = 0.52 + 0.31 * value
        let secondaryOpacity = 0.34 + 0.25 * value
        guard value != motion || lobes[0].opacity != primaryOpacity || lobes[1].opacity != secondaryOpacity else { return }
        motion = value
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        lobes[0].opacity = primaryOpacity
        lobes[1].opacity = secondaryOpacity
        let scale = 1 + CGFloat(motion) * 0.07
        lobes.forEach { $0.setAffineTransform(CGAffineTransform(scaleX: 1, y: scale)) }
        CATransaction.commit()
    }

    private func show(_ theme: FrameTheme, animate: Bool = true) {
        lastTheme = theme
        let profile = contrastProfile
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, lobe) in lobes.enumerated() {
            let hue = (theme.hue + (index == 0 ? 0 : 0.027)).truncatingRemainder(dividingBy: 1)
            let tint = NSColor(hue: hue, saturation: theme.saturation * (index == 0 ? 1 : 0.82),
                               brightness: theme.brightness * (index == 0 ? 1 : 0.88), alpha: 1)
            let colors = profile.map { tint.withAlphaComponent($0).cgColor }
            guard lobe.colors as? [CGColor] != colors else { continue }
            if !animate { lobe.removeAnimation(forKey: "scene") }
            if animate, lit, let old = lobe.presentation()?.colors ?? lobe.colors {
                let blend = CABasicAnimation(keyPath: "colors")
                blend.fromValue = old
                blend.toValue = colors
                blend.duration = 0.54
                lobe.add(blend, forKey: "scene")
            }
            lobe.colors = colors
        }
        lit = true
        if timer != nil { layer.isHidden = false }
        CATransaction.commit()
        if timer != nil { fade(to: 1) }
    }
}

private struct ReadOnlyFrame: @unchecked Sendable {
    let buffer: CVPixelBuffer
}

private struct FrameTheme {
    let hue: CGFloat
    let saturation: CGFloat
    let brightness: CGFloat

    static func sample(_ frame: CVPixelBuffer) -> Self? {
        guard CVPixelBufferGetPlaneCount(frame) == 2,
              CVPixelBufferLockBaseAddress(frame, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard let luminance = CVPixelBufferGetBaseAddressOfPlane(frame, 0)?.assumingMemoryBound(to: UInt8.self),
              let chroma = CVPixelBufferGetBaseAddressOfPlane(frame, 1)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(frame, 0)
        let height = CVPixelBufferGetHeightOfPlane(frame, 0)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(frame, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(frame, 1)
        let matrix = CVBufferCopyAttachment(frame, kCVImageBufferYCbCrMatrixKey, nil) as? String
        let coefficients: (Double, Double) = switch matrix {
        case let value where value == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String): (0.2627, 0.0593)
        case let value where value == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String): (0.299, 0.114)
        case nil where height <= 576: (0.299, 0.114)
        default: (0.2126, 0.0722)
        }
        let (kr, kb) = coefficients
        let kg = 1 - kr - kb
        let binCount = 18
        var bins = Array(repeating: (weight: 0.0, light: 0.0, saturation: 0.0, x: 0.0, y: 0.0), count: binCount)
        var meanLight = 0.0
        var visible = 0.0
        for row in 1...18 {
            let y = row * height / 19
            for column in 1...32 {
                let x = column * width / 33
                let offset = y / 2 * uvStride + x / 2 * 2
                let luma = max(0, (Double(luminance[y * yStride + x]) - 16) / 219)
                let cb = (Double(chroma[offset]) - 128) / 224
                let cr = (Double(chroma[offset + 1]) - 128) / 224
                let redSignal = luma + 2 * (1 - kr) * cr
                let blueSignal = luma + 2 * (1 - kb) * cb
                let red = min(1, max(0, redSignal))
                let blue = min(1, max(0, blueSignal))
                let green = min(1, max(0, (luma - kr * redSignal - kb * blueSignal) / kg))
                let value = max(red, green, blue)
                let delta = value - min(red, green, blue)
                guard value > 0.08 else { continue }
                visible += 1
                meanLight += value
                let saturation = delta / value
                guard delta > 0.055, saturation > 0.15 else { continue }
                let sector = value == red ? (green - blue) / delta
                    : value == green ? 2 + (blue - red) / delta : 4 + (red - green) / delta
                let hue = (sector + 6).truncatingRemainder(dividingBy: 6) / 6
                let bin = min(binCount - 1, Int(hue * Double(binCount)))
                let weight = min(0.65, saturation) * sqrt(value)
                bins[bin].weight += weight
                bins[bin].light += value * weight
                bins[bin].saturation += saturation * weight
                bins[bin].x += cos(hue * 2 * .pi) * weight
                bins[bin].y += sin(hue * 2 * .pi) * weight
            }
        }
        let neighborhoods = bins.indices.map { index in
            [bins[(index + binCount - 1) % binCount], bins[index], bins[(index + 1) % binCount]]
        }
        let dominant = neighborhoods.max(by: {
            $0.reduce(0) { $0 + $1.weight } < $1.reduce(0) { $0 + $1.weight }
        }) ?? []
        let weight = dominant.reduce(0) { $0 + $1.weight }
        let coverage = min(1, weight / max(1, visible * 0.22))
        guard weight > 0.001, coverage > 0.12 else {
            return Self(hue: 0, saturation: 0, brightness: min(0.48, 0.18 + meanLight / max(1, visible) * 0.36))
        }
        let x = dominant.reduce(0) { $0 + $1.x }
        let y = dominant.reduce(0) { $0 + $1.y }
        let hue = (atan2(y, x) / (2 * .pi) + 1).truncatingRemainder(dividingBy: 1)
        let light = dominant.reduce(0) { $0 + $1.light } / weight
        let saturation = dominant.reduce(0) { $0 + $1.saturation } / weight
        return Self(hue: hue, saturation: min(0.67, saturation * 0.86) * coverage,
                    brightness: min(0.76, 0.32 + light * 0.54))
    }
}

private final class AudioMeter {
    private struct Sample {
        var slot = -1
        var rms: Float = 0
    }

    private static let slotsPerSecond = 50.0
    private let samples = OSAllocatedUnfairLock(initialState: (
        enabled: false, ring: Array(repeating: Sample(), count: 512)
    ))
    private var sampleRate = 0.0
    private let volumeCheck = OSAllocatedUnfairLock(initialState: (enabled: false, limit: Float?.none, volume: Float?.none))
    private var audioSettings = (enabled: false, volume: Float?.none)
    private var bassCoefficient: Float = 0
    private var bassChannels = [Float](repeating: 0, count: 32)
    private var trebleCoefficient: Float = 0
    private var trebleChannels = [Float](repeating: 0, count: 32)
    private var peakGain: Float = 1
    private var windowEnergy: Float = 0
    private var windowBass: Float = 0
    private var windowPeak: Float = 0
    private var windowFrames = 0
    private var windowSamples = 0
    private var windowBassSamples = 0

    func setVolumeCheck(_ enabled: Bool) {
        volumeCheck.withLock {
            $0.enabled = enabled
            $0.limit = nil
        }
    }

    func setProtectedVolume(_ volume: Float?) {
        volumeCheck.withLock { $0.volume = volume }
    }

    #if QA
    private let peakTest = OSAllocatedUnfairLock(initialState: Optional<(input: Float, output: Float)>.none)
    var protectedPeaks: (input: Float, output: Float)? { peakTest.withLock { $0 } }
    #endif

    func takeVolumeLimit() -> Float? {
        volumeCheck.withLockIfAvailable { state in
            let limit = state.limit
            state.limit = nil
            return limit
        } ?? nil
    }

    @MainActor var enabled = false {
        didSet {
            guard enabled != oldValue else { return }
            let enabled = enabled
            samples.withLock { $0.enabled = enabled }
        }
    }

    func makeTap() -> MTAudioProcessingTap? {
        let retained = Unmanaged.passRetained(self)
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: retained.toOpaque(),
            init: { _, clientInfo, storage in storage.pointee = clientInfo },
            finalize: { tap in Unmanaged<AudioMeter>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release() },
            prepare: { tap, _, format in
                let meter = Unmanaged<AudioMeter>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                let stream = format.pointee
                meter.sampleRate = stream.mFormatID == kAudioFormatLinearPCM && stream.mBitsPerChannel == 32 &&
                    (stream.mFormatFlags & kAudioFormatFlagIsFloat) != 0 ? stream.mSampleRate : 0
                if meter.sampleRate > 0 {
                    meter.bassCoefficient = Float(1 - exp(-2 * .pi * 120 / meter.sampleRate))
                    meter.trebleCoefficient = Float(1 - exp(-2 * .pi * 2_500 / meter.sampleRate))
                }
                meter.resetAudioWindow()
            },
            unprepare: nil,
            process: { tap, requested, flags, buffers, frames, flagsOut in
                var timeRange = CMTimeRange.invalid
                let status = MTAudioProcessingTapGetSourceAudio(tap, requested, buffers, flagsOut, &timeRange, frames)
                guard status == noErr else { frames.pointee = 0; return }
                let meter = Unmanaged<AudioMeter>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                let discontinuous = ((flags | flagsOut.pointee) & kMTAudioProcessingTapFlag_StartOfStream) != 0
                meter.processVolume(buffers, frames: frames.pointee, discontinuous: discontinuous)
                meter.record(buffers, frames: frames.pointee, start: timeRange.start.seconds, discontinuous: discontinuous)
            }
        )
        var tap: MTAudioProcessingTap?
        if MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap) != noErr {
            retained.release()
            return nil
        }
        return tap
    }

    private func processVolume(_ buffers: UnsafeMutablePointer<AudioBufferList>, frames: Int, discontinuous: Bool) {
        guard sampleRate > 0, frames > 0 else { return }
        audioSettings = volumeCheck.withLockIfAvailable { ($0.enabled, $0.volume) } ?? audioSettings
        if discontinuous { resetAudioWindow() }
        let volume = audioSettings.volume ?? 0
        let measure = audioSettings.enabled
        guard measure || volume > 0 else { peakGain = 1; return }
        let buffers = UnsafeMutableAudioBufferListPointer(buffers)
        var channelOffset = 0
        var blockEnergy: Float = 0
        var blockPeak: Float = 0
        var blockSamples = 0
        var treblePower: Float = 0
        for buffer in buffers {
            let channels = Int(buffer.mNumberChannels)
            defer { channelOffset += channels }
            guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let length = min(frames * channels, Int(buffer.mDataByteSize) / MemoryLayout<Float>.stride)
            guard length > 0 else { continue }
            var power: Float = 0
            var maxSample: Float = 0
            vDSP_svesq(data, 1, &power, vDSP_Length(length))
            vDSP_maxmgv(data, 1, &maxSample, vDSP_Length(length))
            blockEnergy += power
            blockPeak = max(blockPeak, maxSample)
            blockSamples += length
            for channel in 0..<max(0, min(channels, bassChannels.count - channelOffset)) {
                let slot = channelOffset + channel
                var low = bassChannels[slot]
                var trebleBase = trebleChannels[slot]
                var bassEnergy: Float = 0
                var brightEnergy: Float = 0
                var samples = 0
                for index in stride(from: channel, to: length, by: channels) {
                    let sample = data[index]
                    if measure {
                        low += bassCoefficient * (sample - low)
                        bassEnergy += low * low
                    }
                    if volume > 0 {
                        let bright = sample - trebleBase
                        trebleBase += trebleCoefficient * bright
                        brightEnergy += bright * bright
                    }
                    samples += 1
                }
                bassChannels[slot] = low.isFinite ? low : 0
                trebleChannels[slot] = trebleBase.isFinite ? trebleBase : 0
                if measure {
                    windowBass += bassEnergy
                    windowBassSamples += samples
                }
                if samples > 0, brightEnergy.isFinite {
                    treblePower = max(treblePower, brightEnergy / Float(samples))
                }
            }
        }
        guard blockSamples > 0, blockEnergy.isFinite else { return }
        if volume > 0 {
            let rms = sqrt(blockEnergy / Float(blockSamples))
            let limit = min(0.26 / max(0.26, blockPeak * volume),
                            0.09 / max(0.09, rms * volume),
                            0.05 / max(0.05, sqrt(treblePower) * volume))
            let release = Float(1 - exp(-Double(frames) / (sampleRate * 0.12)))
            peakGain = min(limit, peakGain + (1 - peakGain) * release)
            if peakGain < 0.999 {
                var gain = peakGain
                for buffer in buffers {
                    guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                    let length = min(frames * Int(buffer.mNumberChannels), Int(buffer.mDataByteSize) / MemoryLayout<Float>.stride)
                    if length > 0 { vDSP_vsmul(data, 1, &gain, data, 1, vDSP_Length(length)) }
                }
                #if QA
                let peaks = (input: blockPeak * volume, output: blockPeak * volume * peakGain)
                _ = peakTest.withLockIfAvailable { if $0 == nil { $0 = peaks } }
                #endif
            }
        } else {
            peakGain = 1
        }
        guard measure else { return }
        windowEnergy += blockEnergy
        windowPeak = max(windowPeak, blockPeak)
        windowSamples += blockSamples
        windowFrames += frames
        guard Double(windowFrames) >= sampleRate * 0.25 else { return }
        defer { resetVolumeWindow() }
        guard windowSamples > 0, windowEnergy.isFinite else { return }
        let rms = sqrt(windowEnergy / Float(windowSamples))
        guard rms > 0.006 else { return }
        let bass = windowBass.isFinite ? sqrt(windowBass / Float(max(1, windowBassSamples))) : 0
        let target = min(0.8, 0.08 / rms, 0.39 / max(0.39, windowPeak), 0.035 / max(0.035, bass))
        _ = volumeCheck.withLockIfAvailable { state in
            if state.enabled { state.limit = min(state.limit ?? target, target) }
        }
    }

    private func resetVolumeWindow() {
        windowEnergy = 0
        windowBass = 0
        windowPeak = 0
        windowFrames = 0
        windowSamples = 0
        windowBassSamples = 0
    }

    private func resetAudioWindow() {
        resetVolumeWindow()
        peakGain = 1
        for channel in bassChannels.indices {
            bassChannels[channel] = 0
            trebleChannels[channel] = 0
        }
    }

    private func record(_ buffers: UnsafeMutablePointer<AudioBufferList>, frames: Int, start: Double, discontinuous: Bool) {
        guard sampleRate > 0, frames > 0, start >= -0.1, start < 1e12 else { return }
        let step = Self.slotsPerSecond / sampleRate
        let startSlot = start * Self.slotsPerSecond
        _ = samples.withLockIfAvailableUnchecked { state in
            if discontinuous {
                for index in state.ring.indices { state.ring[index].slot = -1 }
            }
            guard state.enabled else { return }
            var frame = 0
            let buffers = UnsafeMutableAudioBufferListPointer(buffers)
            while frame < frames {
                let slot = Int(floor(startSlot + Double(frame) * step))
                let end = min(frames, max(frame + 1, Int(ceil((Double(slot + 1) - startSlot) / step))))
                var energy: Float = 0
                var count = 0
                for buffer in buffers {
                    guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                    let channels = Int(buffer.mNumberChannels)
                    guard channels > 0 else { continue }
                    let limit = min(end, Int(buffer.mDataByteSize) / MemoryLayout<Float>.stride / channels)
                    for index in stride(from: frame, to: limit, by: 8) {
                        for channel in 0..<channels {
                            let value = data[index * channels + channel]
                            energy += value * value
                        }
                        count += channels
                    }
                }
                if slot >= 0, count > 0, energy.isFinite {
                    state.ring[slot % state.ring.count] = Sample(slot: slot, rms: sqrt(energy / Float(count)))
                }
                frame = end
            }
        }
    }

    func level(at seconds: Double) -> Float {
        guard seconds >= 0, seconds < 1e12 else { return 0 }
        let current = Int(seconds * Self.slotsPerSecond)
        return samples.withLockIfAvailable { state in
            for slot in stride(from: current, through: max(0, current - 3), by: -1) {
                let sample = state.ring[slot % state.ring.count]
                if sample.slot == slot { return sample.rms }
            }
            return 0
        } ?? 0
    }
}
