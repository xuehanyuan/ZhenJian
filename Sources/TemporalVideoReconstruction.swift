import CoreImage
import CoreMedia

final class TemporalVideoReconstruction: @unchecked Sendable {
    private static let tileSize = 16.0

    private let frameDuration: Double
    private let minimumInterval: Double
    private let lock = NSLock()
    private var previous: (image: CIImage, time: CMTime)?
    private var suspended = false
    private var seekAnchor: Double?

    init?(frameRate: Double, playbackRate: Double) {
        guard frameRate.isFinite, frameRate > 0, frameRate <= 30,
              playbackRate.isFinite, playbackRate > 0, frameRate * playbackRate <= 30,
              Self.kernels.count == 3 else { return nil }
        frameDuration = 1 / frameRate
        minimumInterval = max(1, playbackRate) / 30
    }

    static func supports(_ size: CGSize) -> Bool {
        let shortEdge = min(size.width, size.height)
        let longEdge = max(size.width, size.height)
        return shortEdge >= tileSize && shortEdge <= 480 && longEdge <= 960 &&
            size.width * size.height <= 854 * 480 &&
            size.width.rounded() == size.width && size.height.rounded() == size.height
    }

    func suspend() {
        lock.withLock {
            suspended = true
            previous = nil
            seekAnchor = nil
        }
    }

    func resume(at time: CMTime) {
        lock.withLock {
            suspended = false
            previous = nil
            seekAnchor = time.isNumeric ? time.seconds : nil
        }
    }

    private func takePrevious(for image: CIImage, at time: CMTime) -> CIImage? {
        lock.withLock {
            guard !suspended, time.isNumeric, Self.supports(image.extent.size) else {
                previous = nil
                return nil
            }
            if let anchor = seekAnchor {
                guard abs(time.seconds - anchor) <= 2 * frameDuration else { return nil }
                seekAnchor = nil
            }
            let old = previous
            if let old, time.epoch == old.time.epoch, time <= old.time {
                previous = nil
                return nil
            }
            previous = (image, time)
            guard let old, old.image.extent == image.extent, old.time.epoch == time.epoch else { return nil }
            let interval = (time - old.time).seconds
            guard interval >= minimumInterval - 0.0005,
                  abs(interval - frameDuration) <= 0.18 * frameDuration else { return nil }
            return old.image
        }
    }

    func reconstruct(_ source: CIImage, at time: CMTime, over spatial: CIImage, in bounds: CGRect) -> CIImage {
        guard bounds.origin == .zero, source.extent.width * 2 == bounds.width,
              source.extent.height * 2 == bounds.height else {
            lock.withLock { previous = nil }
            return spatial
        }
        guard let previous = takePrevious(for: source, at: time) else { return spatial }
        let origin = CGAffineTransform(translationX: -source.extent.minX, y: -source.extent.minY)
        let current = source.transformed(by: origin).clampedToExtent().samplingLinear()
        let prior = previous.transformed(by: origin).clampedToExtent().samplingLinear()
        let size = source.extent.size
        let sourceBounds = CGRect(origin: .zero, size: size)
        let grid = CGRect(x: 0, y: 0, width: ceil(size.width / Self.tileSize), height: ceil(size.height / Self.tileSize))
        guard let scene = Self.kernels[0].apply(extent: CGRect(x: 0, y: 0, width: 1, height: 1),
                                                roiCallback: { _, _ in sourceBounds },
                                                arguments: [current, prior, CIVector(x: size.width, y: size.height)]),
              let motion = Self.kernels[1].apply(extent: grid, roiCallback: { index, rect in
                  if index == 2 { return CGRect(x: 0, y: 0, width: 1, height: 1) }
                  return rect.applying(.init(scaleX: Self.tileSize, y: Self.tileSize)).insetBy(dx: -2, dy: -2)
              }, arguments: [current, prior, scene]) else { return spatial }
        return Self.kernels[2].apply(extent: bounds, roiCallback: { index, rect in
            switch index {
            case 0: return rect.insetBy(dx: -4, dy: -4)
            case 3: return rect.applying(.init(scaleX: 1 / (2 * Self.tileSize), y: 1 / (2 * Self.tileSize)))
                .insetBy(dx: -1, dy: -1)
            default: return rect.applying(.init(scaleX: 0.5, y: 0.5)).insetBy(dx: -3, dy: -3)
            }
        }, arguments: [spatial.clampedToExtent(), current, prior, motion.clampedToExtent().samplingLinear(),
                       CIVector(x: size.width, y: size.height)]) ?? spatial
    }

    private static let kernels = CIKernel.makeKernels(source: """
        float luma(vec3 rgb) { return dot(rgb, vec3(0.2126, 0.7152, 0.0722)); }
        vec4 readImage(sampler image, vec2 p) { return sample(image, samplerTransform(image, p)); }
        float readLuma(sampler image, vec2 p) { return luma(readImage(image, p).rgb); }

        kernel vec4 sceneAgreement(sampler current, sampler prior, vec2 size) {
            float changes = 0.0;
            float difference = 0.0;
            for (int y = 0; y < 6; y++) {
                for (int x = 0; x < 8; x++) {
                    vec2 p = (vec2(float(x), float(y)) + 0.5) * size / vec2(8.0, 6.0);
                    vec3 d = abs(readImage(current, p).rgb - readImage(prior, p).rgb);
                    float error = max(d.r, max(d.g, d.b));
                    changes += step(0.075, error);
                    difference += error;
                }
            }
            float stable = 1.0 - step(25.0, changes) * step(3.6, difference);
            return vec4(stable, 0.0, 0.0, 1.0);
        }

        kernel vec4 tileMotion(sampler current, sampler prior, sampler scene) {
            vec4 weak = vec4(0.5, 0.5, 0.0, 1.0);
            if (readImage(scene, vec2(0.5)).r < 0.5) return weak;
            vec2 center = destCoord() * 16.0;
            vec3 tensor = vec3(0.0);
            vec2 projected = vec2(0.0);
            float stationary = 0.0;
            for (int y = 0; y < 4; y++) {
                for (int x = 0; x < 4; x++) {
                    vec2 p = center + 4.0 * vec2(float(x), float(y)) - 6.5;
                    vec4 c = vec4(readLuma(current, p), readLuma(current, p + vec2(1.0, 0.0)),
                                  readLuma(current, p + vec2(0.0, 1.0)), readLuma(current, p + 1.0));
                    vec4 h = vec4(readLuma(prior, p), readLuma(prior, p + vec2(1.0, 0.0)),
                                  readLuma(prior, p + vec2(0.0, 1.0)), readLuma(prior, p + 1.0));
                    vec4 both = 0.5 * (c + h);
                    vec2 gradient = vec2(both.y + both.w - both.x - both.z,
                                         both.z + both.w - both.x - both.y) * 0.5;
                    float change = dot(c - h, vec4(0.25));
                    tensor += vec3(gradient.x * gradient.x, gradient.x * gradient.y, gradient.y * gradient.y);
                    projected += gradient * change;
                    stationary += abs(change);
                }
            }
            float trace = tensor.x + tensor.z;
            float normalDet = tensor.x * tensor.z - tensor.y * tensor.y;
            float texture = normalDet / max(trace, 0.00001);
            if (texture < 0.0012 || stationary < 0.024) return weak;
            vec2 offset = vec2(tensor.z * projected.x - tensor.y * projected.y,
                               tensor.x * projected.y - tensor.y * projected.x) / normalDet;
            if (max(abs(offset.x), abs(offset.y)) > 0.93) return weak;
            vec2 phase = abs(offset - floor(offset + 0.5));
            float novelty = smoothstep(0.16, 0.38, max(phase.x, phase.y));
            if (novelty <= 0.0) return weak;

            float residual = 0.0;
            float worst = 0.0;
            for (int y = 0; y < 4; y++) {
                for (int x = 0; x < 4; x++) {
                    vec2 p = center + 4.0 * vec2(float(x), float(y)) - 6.0;
                    float e = abs(readLuma(current, p - 0.5 * offset) - readLuma(prior, p + 0.5 * offset));
                    residual += e;
                    worst = max(e, worst);
                }
            }
            float confidence = novelty * smoothstep(0.0012, 0.008, texture)
                * (1.0 - smoothstep(0.20, 0.82, residual / stationary))
                * (1.0 - smoothstep(0.16, 0.55, residual))
                * (1.0 - smoothstep(0.04, 0.11, worst));
            return vec4(0.5 + 0.5 * offset * confidence, confidence, 1.0);
        }

        kernel vec4 reconstruct(sampler spatial, sampler current, sampler prior, sampler motion, vec2 size) {
            vec2 q = destCoord();
            vec4 base = readImage(spatial, q);
            vec2 p = 0.5 * q;
            if (any(lessThan(p, vec2(2.0))) || any(greaterThan(p, size - 2.0))) return base;
            vec3 estimate = readImage(motion, p / 16.0).rgb;
            if (estimate.b < 0.06) return base;
            vec2 offset = (estimate.rg - 0.5) * (2.0 / estimate.b);

            // Bring a real sample center onto the current grid and add its luma residual at that phase.
            vec2 previousCenter = floor(p + offset) + 0.5;
            vec2 aligned = previousCenter - offset;
            vec2 phase = abs(aligned - floor(aligned) - 0.5);
            float weight = estimate.b * smoothstep(0.12, 0.35, max(phase.x, phase.y))
                * (1.0 - smoothstep(0.18, 0.5, distance(p, aligned)));
            if (weight < 0.015) return base;

            vec2 center = floor(p) + 0.5;
            vec3 disagreement = abs(readImage(current, center).rgb - readImage(prior, center + offset).rgb);
            float agreement = 1.0 - smoothstep(0.055, 0.17, max(disagreement.r, max(disagreement.g, disagreement.b)));
            float detail = readLuma(prior, previousCenter) - readLuma(spatial, 2.0 * aligned);
            float adjustment = weight * agreement * clamp(detail, -0.10, 0.10);
            return vec4(clamp(base.rgb + vec3(adjustment), 0.0, base.a), base.a);
        }
        """) ?? []
}
