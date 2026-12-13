import CoreImage

// 3:2 local luma reconstruction. Four interpolation phases x four edge directions;
// the 4x4 filters are constrained to reproduce constant patches exactly.
enum SpatialVideoReconstruction {
    static func supports(_ size: CGSize, fps: Double, rate: Float) -> Bool {
        guard (16...1280).contains(size.width), (16...1280).contains(size.height),
              size.width.rounded() == size.width, size.height.rounded() == size.height else { return false }
        let w = Int(size.width), h = Int(size.height)
        return min(w,h) <= 720 &&
            w % 4 == 0 && h % 4 == 0 && fps > 0 && fps * Double(max(1,rate)) <= 30.001 && kernel != nil
    }

    static func scale(_ source: CIImage, into output: CGRect) -> CIImage {
        let input = source.transformed(by: .init(translationX: -source.extent.minX, y: -source.extent.minY))
        let sx = output.width / input.extent.width, sy = output.height / input.extent.height
        let fallback = input.transformed(by: .init(scaleX: sx, y: sy)).cropped(to: output)
        guard sx == 1.5, sy == 1.5 else { return fallback }
        // Fit and reconstruct in display-referred luma, as in the training pairs;
        // return to Core Image's linear working space before the user's color filter.
        let coded = input.applyingFilter("CILinearToSRGBToneCurve")
        return kernel?.apply(extent: output, roiCallback: { _, rect in
            rect.applying(.init(scaleX: 2.0/3, y: 2.0/3)).insetBy(dx: -2, dy: -2)
        }, arguments: [coded.clampedToExtent().samplingLinear()])?.applyingFilter("CISRGBToneCurveToLinear") ?? fallback
    }

    private static let kernel = CIKernel(source: """
        float lnRead(sampler s, vec2 p) { return dot(sample(s, samplerTransform(s,p)).rgb, vec3(.2126,.7152,.0722)); }
        vec4 lnRow(sampler s, vec2 p, float dx) {
            return vec4(lnRead(s,p-vec2(dx,0.)), lnRead(s,p), lnRead(s,p+vec2(dx,0.)), lnRead(s,p+vec2(2.*dx,0.)));
        }
        float estimate(float index, vec4 row0, vec4 row1, vec4 row2, vec4 row3) {
            if (index < 0.5) return dot(row0, vec4(-0.0359028, -0.0130055, -0.0127496, -0.0246297)) + dot(row1, vec4(-0.0096389, 0.7244404, 0.2329432, -0.0343724)) + dot(row2, vec4(-0.0155239, 0.2212728, 0.1001404, -0.0438953)) + dot(row3, vec4(-0.0287023, -0.0231154, -0.0459888, 0.0087278));
            if (index < 1.5) return dot(row0, vec4(-0.0326528, -0.0225493, -0.0032993, -0.0342467)) + dot(row1, vec4(-0.0041223, 0.7372033, 0.2050752, -0.0114965)) + dot(row2, vec4(-0.0195019, 0.2368126, 0.0895785, -0.0477055)) + dot(row3, vec4(-0.0182550, -0.0371406, -0.0375299, -0.0001697));
            if (index < 2.5) return dot(row0, vec4(-0.0451662, -0.0266815, 0.0265660, -0.0337873)) + dot(row1, vec4(-0.0389333, 0.7600466, 0.1986630, -0.0156049)) + dot(row2, vec4(0.0261388, 0.1867352, 0.0813649, -0.0403443)) + dot(row3, vec4(-0.0283177, -0.0251873, -0.0380954, 0.0126034));
            if (index < 3.5) return dot(row0, vec4(-0.0136584, -0.0151223, -0.0370409, -0.0151641)) + dot(row1, vec4(-0.0178138, 0.7578180, 0.2201270, -0.0430938)) + dot(row2, vec4(-0.0383424, 0.2227582, 0.1056881, -0.0281744)) + dot(row3, vec4(-0.0104922, -0.0364397, -0.0444495, -0.0065999));
            if (index < 4.5) return dot(row0, vec4(-0.0132192, -0.0284028, 0.0208081, -0.0394480)) + dot(row1, vec4(-0.0674578, 0.5488022, 0.4200371, -0.0076795)) + dot(row2, vec4(-0.0543694, 0.1410525, 0.2013235, -0.0459805)) + dot(row3, vec4(0.0043631, -0.0322578, -0.0409182, -0.0066531));
            if (index < 5.5) return dot(row0, vec4(-0.0408616, -0.0365392, 0.0427052, -0.0560366)) + dot(row1, vec4(-0.0347036, 0.5622052, 0.3536725, 0.0428485)) + dot(row2, vec4(-0.0534473, 0.1545009, 0.1788423, -0.0306413)) + dot(row3, vec4(-0.0046898, -0.0315501, -0.0339970, -0.0123080));
            if (index < 6.5) return dot(row0, vec4(-0.0261845, -0.0578782, 0.0454692, -0.0289815)) + dot(row1, vec4(-0.0824702, 0.5870893, 0.2942581, 0.0000128)) + dot(row2, vec4(-0.0145744, 0.2157893, 0.1583754, -0.0268877)) + dot(row3, vec4(-0.0098898, -0.0165773, -0.0323813, -0.0051692));
            if (index < 7.5) return dot(row0, vec4(-0.0090865, -0.0155487, -0.0097887, -0.0404254)) + dot(row1, vec4(-0.0529538, 0.5813587, 0.4187704, -0.0066837)) + dot(row2, vec4(-0.0516185, 0.1320118, 0.1582103, -0.0068715)) + dot(row3, vec4(0.0079798, -0.0417740, -0.0373445, -0.0262358));
            if (index < 8.5) return dot(row0, vec4(-0.0361217, -0.0495059, -0.0522167, -0.0051937)) + dot(row1, vec4(-0.0215981, 0.5581630, 0.1747437, -0.0198292)) + dot(row2, vec4(0.0220209, 0.3774733, 0.1675340, -0.0472914)) + dot(row3, vec4(-0.0457515, 0.0156183, -0.0234301, -0.0146148));
            if (index < 9.5) return dot(row0, vec4(-0.0335367, -0.0609422, -0.0337788, -0.0220950)) + dot(row1, vec4(-0.0288277, 0.5557559, 0.1387536, -0.0141637)) + dot(row2, vec4(0.0408317, 0.4207159, 0.1765833, -0.0357647)) + dot(row3, vec4(-0.0469965, -0.0120807, -0.0295376, -0.0149166));
            if (index < 10.5) return dot(row0, vec4(-0.0353818, -0.0709705, -0.0139032, -0.0215259)) + dot(row1, vec4(-0.0673517, 0.5813784, 0.2063742, -0.0060289)) + dot(row2, vec4(0.0643029, 0.2856366, 0.1728603, -0.0375515)) + dot(row3, vec4(-0.0174145, 0.0003461, -0.0308813, -0.0098893));
            if (index < 11.5) return dot(row0, vec4(-0.0149968, -0.0771251, -0.0337266, -0.0094252)) + dot(row1, vec4(-0.0127502, 0.6057783, 0.1032615, -0.0145658)) + dot(row2, vec4(0.0066373, 0.4248565, 0.1589162, -0.0492069)) + dot(row3, vec4(-0.0382135, -0.0282551, -0.0271375, 0.0059528));
            if (index < 12.5) return dot(row0, vec4(-0.0294247, -0.0568201, -0.0269261, -0.0152270)) + dot(row1, vec4(-0.0474596, 0.4018299, 0.3246690, -0.0301612)) + dot(row2, vec4(-0.0282890, 0.2617710, 0.3188533, -0.0119456)) + dot(row3, vec4(-0.0279487, 0.0298087, -0.0222444, -0.0404854));
            if (index < 13.5) return dot(row0, vec4(-0.0369186, -0.0464326, -0.0245331, -0.0286015)) + dot(row1, vec4(-0.0180902, 0.3434483, 0.3031546, 0.0070045)) + dot(row2, vec4(-0.0259293, 0.3435770, 0.2741216, 0.0188446)) + dot(row3, vec4(-0.0212637, -0.0175760, -0.0181580, -0.0526474));
            if (index < 14.5) return dot(row0, vec4(-0.0273030, -0.0583746, -0.0339611, -0.0053206)) + dot(row1, vec4(-0.0621292, 0.3847335, 0.2923251, 0.0074271)) + dot(row2, vec4(-0.0169373, 0.3013421, 0.2934551, -0.0195934)) + dot(row3, vec4(0.0049234, -0.0070672, -0.0321526, -0.0213673));
            return dot(row0, vec4(-0.0374444, -0.0554255, -0.0516609, 0.0047992)) + dot(row1, vec4(-0.0211041, 0.4307657, 0.3300491, -0.0406101)) + dot(row2, vec4(-0.0486364, 0.3000477, 0.2593866, 0.0018164)) + dot(row3, vec4(-0.0204655, -0.0104241, -0.0059124, -0.0351812));
        }
        kernel vec4 reconstructDetail(sampler s) {
            vec2 p = destCoord() * (2.0/3.0);
            vec2 core = floor(p-0.5)+0.5;
            vec2 f = p-core;
            vec2 flip = step(vec2(0.501),f);
            vec2 dir = 1.0-2.0*flip;
            vec2 anchor = core+flip;
            vec4 a=lnRow(s,anchor-vec2(0.,dir.y),dir.x);
            vec4 b=lnRow(s,anchor,dir.x);
            vec4 c=lnRow(s,anchor+vec2(0.,dir.y),dir.x);
            vec4 d=lnRow(s,anchor+vec2(0.,2.*dir.y),dir.x);
            float gx=b.z+c.z-b.y-c.y;
            float gy=c.y+c.z-b.y-b.z;
            float kind=abs(gx)>2.*abs(gy) ? 0. : (abs(gy)>2.*abs(gx) ? 1. : (gx*gy>=0. ? 2. : 3.));
            vec2 halfPhase = 1.0-step(vec2(0.01),abs(f-0.5));
            float y=estimate(kind+4.*halfPhase.x+8.*halfPhase.y,a,b,c,d);
            vec4 base=sample(s,samplerTransform(s,p));
            float center=dot(base.rgb,vec3(.2126,.7152,.0722));
            float low=min(min(b.y,b.z),min(c.y,c.z)), high=max(max(b.y,b.z),max(c.y,c.z));
            float slack=(high-low)*.12;
            float residual=clamp(y,low-slack,high+slack)-center;
            return vec4(clamp(base.rgb+vec3(residual),vec3(0.),vec3(base.a)),base.a);
        }
        """)
}
