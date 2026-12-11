// Level 2 §8 (`materialFx`): a material's dissolve, a noise-texture threshold with a glowing edge, as a surface
// shader modifier merged beside the material's own (the foil's toothed edge, the print sheen).

#if canImport(SceneKit)
import MetalKit
import SceneKit
import UIKit

@MainActor
enum SceneDissolveShader {
    /// A pixel whose noise is below `progress` is discarded; one within `edgeWidth` above it glows. The noise is sampled
    /// at the base colour's texture coordinates, so the material always carries a diffuse texture (see `install`).
    static let surface = """
    #pragma arguments
    texture2d<float> dissolveNoise;
    float dissolveProgress;
    float dissolveEdgeWidth;
    float3 dissolveEdgeGlow;
    float4 dissolveBase;
    #pragma body
    _surface.diffuse *= dissolveBase;
    if (dissolveProgress > 0.0) {
        constexpr sampler dissolveNoiseSampler(filter::linear, address::repeat);
        float dissolveN = dissolveNoise.sample(dissolveNoiseSampler, _surface.diffuseTexcoord).r;
        if (dissolveN < dissolveProgress) { discard_fragment(); }
        if (dissolveN < dissolveProgress + dissolveEdgeWidth) { _surface.emission.rgb += dissolveEdgeGlow; }
    }
    """

    /// Installs the dissolve on `material`; the noise image is set with `setNoise` once it is loaded. `textured`: the
    /// material's base colour is a texture (it may still be loading).
    static func install(_ d: SceneDissolve, textured: Bool, on material: SCNMaterial) {
        // The noise reads the diffuse coordinates, which SceneKit declares only for a textured diffuse: until the art
        // lands, or for good on a plain colour, the diffuse is a white texel and the colour rides in `dissolveBase`, so the
        // slot's `multiply` stays the tint's alone.
        var base = SCNVector4(1, 1, 1, 1)
        if !textured, let color = material.diffuse.contents as? UIColor {
            var r: CGFloat = 1, g: CGFloat = 1, b: CGFloat = 1, a: CGFloat = 1
            color.getRed(&r, green: &g, blue: &b, alpha: &a)
            base = SCNVector4(Float(r), Float(g), Float(b), Float(a))
        }
        if !(material.diffuse.contents is UIImage || material.diffuse.contents is MTLTexture) { material.diffuse.contents = whiteTexel }
        material.setValue(NSValue(scnVector4: base), forKey: "dissolveBase")
        var modifiers = material.shaderModifiers ?? [:]
        modifiers[.surface] = merge(modifiers[.surface], surface)
        material.shaderModifiers = modifiers
        let glow = d.edgeColor
        material.setValue(NSNumber(value: d.progress), forKey: "dissolveProgress")
        material.setValue(NSNumber(value: d.edgeWidth), forKey: "dissolveEdgeWidth")
        material.setValue(NSValue(scnVector3: SCNVector3(Float(glow.r * d.edgeIntensity), Float(glow.g * d.edgeIntensity),
                                                         Float(glow.b * d.edgeIntensity))), forKey: "dissolveEdgeGlow")
        setNoise(nil, on: material)
    }

    /// The noise texture (a linear grayscale asset), uploaded as raw values: as sRGB a 0.55 grey would read 0.26 and
    /// shift every threshold. Until it loads, a mid-grey texel stands in. Runs in the load beat (a small texture).
    static func setNoise(_ image: UIImage?, on material: SCNMaterial) {
        let source = image ?? greyTexel
        let texture = source.cgImage.flatMap { cg in
            try? loader?.newTexture(cgImage: cg, options: [.SRGB: false, .generateMipmaps: false])
        }
        material.setValue(SCNMaterialProperty(contents: texture ?? source), forKey: "dissolveNoise")
    }

    private static let loader = MTLCreateSystemDefaultDevice().map(MTKTextureLoader.init)

    /// Two snippets for one entry point as one: their arguments together, then each body in its own scope.
    static func merge(_ existing: String?, _ addition: String) -> String {
        guard let existing, !existing.isEmpty else { return addition }
        func split(_ snippet: String) -> (arguments: String, body: String) {
            guard let body = snippet.range(of: "#pragma body") else { return ("", snippet) }
            var arguments = String(snippet[..<body.lowerBound])
            if let a = arguments.range(of: "#pragma arguments") { arguments = String(arguments[a.upperBound...]) }
            return (arguments, String(snippet[body.upperBound...]))
        }
        let a = split(existing), b = split(addition)
        return "#pragma arguments\n\(a.arguments)\n\(b.arguments)\n#pragma body\n{\n\(a.body)\n}\n{\n\(b.body)\n}\n"
    }

    private static let whiteTexel = texel(UIColor.white)
    private static let greyTexel = texel(UIColor(white: 0.5, alpha: 1))

    private static func texel(_ color: UIColor) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1), format: format).image { ctx in
            color.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        }
    }
}
#endif
