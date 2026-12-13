import CoreImage

enum VideoDetailEnhancement {
    static func supports(_ size: CGSize) -> Bool {
        let shortEdge = min(size.width, size.height)
        let longEdge = max(size.width, size.height)
        return shortEdge >= 2 && shortEdge <= 720 && longEdge <= 1280 && kernel != nil
    }

    static func apply(to source: CIImage) -> CIImage {
        kernel?.apply(extent: source.extent, roiCallback: { _, region in
            region.insetBy(dx: -1, dy: -1)
        }, arguments: [source.clampedToExtent()]) ?? source
    }

    private static let kernel = CIKernel(source: """
        float detailLuma(vec3 rgb) { return dot(rgb, vec3(0.2126, 0.7152, 0.0722)); }
        float detailNeighbor(sampler image, vec2 p) {
            return detailLuma(sample(image, samplerTransform(image, p)).rgb);
        }
        float smoothNeighbor(float difference) {
            return difference * (1.0 - smoothstep(0.007, 0.054, abs(difference)));
        }

        kernel vec4 enhanceDetail(sampler image) {
            vec2 p = destCoord();
            vec4 base = sample(image, samplerTransform(image, p));
            float center = detailLuma(base.rgb);
            float left = detailNeighbor(image, p - vec2(1.0, 0.0));
            float right = detailNeighbor(image, p + vec2(1.0, 0.0));
            float below = detailNeighbor(image, p - vec2(0.0, 1.0));
            float above = detailNeighbor(image, p + vec2(0.0, 1.0));
            float dl = left - center;
            float dr = right - center;
            float db = below - center;
            float da = above - center;
            float cleanup = 0.15 * (smoothNeighbor(dl) + smoothNeighbor(dr) +
                                    smoothNeighbor(db) + smoothNeighbor(da));

            bool horizontal = abs(dr - dl) >= abs(da - db);
            vec2 across = horizontal ? vec2(dl, dr) : vec2(db, da);
            vec2 along = horizontal ? vec2(db, da) : vec2(dl, dr);
            float span = abs(across.y - across.x);
            float scale = max(span, 0.001);
            // A coherent soft edge crosses the center and has little variation along the edge.
            float balance = -across.x * across.y > 0.0 ? min(abs(across.x), abs(across.y)) / scale : 0.0;
            float edgeContinuity = smoothstep(0.74, 0.97, 1.0 - (abs(along.x) + abs(along.y)) / scale);
            float gain = 0.65 * smoothstep(0.016, 0.14, balance) * edgeContinuity * smoothstep(0.10, 0.31, span);
            float adjustment = clamp(cleanup - 0.5 * gain * (across.x + across.y), -0.026, 0.026);
            return vec4(base.rgb + vec3(adjustment), base.a);
        }
        """)
}
