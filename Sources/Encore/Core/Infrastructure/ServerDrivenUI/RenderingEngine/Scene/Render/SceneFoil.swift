// The `foil` material (scene-v1 §25.4): printed foil under a clear film, toothed crimps and a film streak,
// drawn from the maps the scene supplies (url textures, §25.3), with the stage's pack lights. No art is made
// here: every image comes from the scene's assets.

#if canImport(UIKit) && canImport(SceneKit)
import SceneKit
import UIKit
import Metal

@MainActor
enum SceneFoil {
    /// A foil wrapper's maps, as their images arrive.
    struct Maps {
        var normal: Any?
        var roughness: Any?
        var metalness: Any?
        var occlusion: Any?
        var clearcoatNormal: Any?
        var clearcoatRoughness: Any?
    }

    /// The packs' direct lights: a warm key and the shadow caster, a cool rim. `mask` limits them to the packs.
    static func packLights(mask: Int) -> [SCNNode] {
        let key = SCNNode(); key.light = SCNLight(); key.light?.type = .omni
        key.light?.intensity = 160; key.light?.color = UIColor(red: 1, green: 0.85, blue: 0.7, alpha: 1)
        key.light?.categoryBitMask = mask
        key.position = SCNVector3(3.4, 3.0, 1.4)

        // casts the packs' shadows onto each other (the floor has its own contact shadows)
        let shadowKey = SCNNode(); shadowKey.light = SCNLight(); shadowKey.light?.type = .directional
        shadowKey.light?.intensity = 200; shadowKey.light?.color = UIColor(red: 1, green: 0.92, blue: 0.84, alpha: 1)
        shadowKey.light?.castsShadow = true
        shadowKey.light?.shadowMode = .forward
        shadowKey.light?.shadowMapSize = CGSize(width: 1024, height: 1024)
        shadowKey.light?.shadowSampleCount = 4
        shadowKey.light?.shadowRadius = 6
        shadowKey.light?.shadowColor = UIColor(white: 0, alpha: 0.6)
        shadowKey.light?.orthographicScale = 3.5
        shadowKey.light?.categoryBitMask = mask
        shadowKey.eulerAngles = SCNVector3(-0.5, 0.45, 0)
        shadowKey.name = "shadowKey"

        let rim = SCNNode(); rim.light = SCNLight(); rim.light?.type = .directional
        rim.light?.intensity = 260; rim.light?.color = UIColor(red: 0.6, green: 0.75, blue: 1, alpha: 1)
        rim.eulerAngles = SCNVector3(-0.4, .pi * 0.85, 0)
        rim.light?.categoryBitMask = mask
        return [key, shadowKey, rim]
    }

    // MARK: - Shaders

    /// Teeth cut into the crimps' outer edges (top and bottom of the texture).
    static let toothedEdge = """
    float2 tuv = _surface.diffuseTexcoord;
    float tooth = abs(2.0 * fract(tuv.x * 36.0) - 1.0) * 0.0065;
    if (tuv.y < tooth || tuv.y > 1.0 - tooth) { discard_fragment(); }
    """

    /// The seal strip has only its top edge cut.
    static let toothedTopEdge = """
    #pragma arguments
    float tear;
    #pragma body
    float2 tuv = _surface.diffuseTexcoord;
    float tooth = abs(2.0 * fract(tuv.x * 36.0) - 1.0) * 0.09;
    if (tuv.y < tooth) { discard_fragment(); }
    // once cut, the strip's lower edge is torn, not straight: an uneven, jagged line
    float cell = floor(tuv.x * 90.0);
    float jag = fract(sin(cell * 12.9898) * 43758.5453);
    float slope = fract(tuv.x * 90.0);
    float rag = 0.06 + 0.16 * mix(jag, fract(sin((cell + 1.0) * 12.9898) * 43758.5453), slope);
    if (tear > 0.5 && tuv.y > 1.0 - rag) { discard_fragment(); }
    """

    /// A highlight stretched along the pack's length (film over foil reflects as a streak, not a
    /// dot), from a light that follows the device's tilt, with a thin-film colour shift and a
    /// fresnel-bright film edge. `shade` dims it with the pack's own shelf shading.
    static let filmStreak = """
    #pragma arguments
    float shade;
    float3 streakLight;
    #pragma body
    float3 N = normalize(_surface.normal);
    float3 V = normalize(_surface.view);
    float3 L = normalize((scn_frame.viewTransform * float4(streakLight, 0.0)).xyz);
    float3 H = normalize(L + V);
    float3 up = normalize((scn_node.modelViewTransform * float4(0.0, 1.0, 0.0, 0.0)).xyz);
    float3 B = normalize(cross(N, up));
    float3 T = cross(B, N);
    float nh = max(dot(N, H), 0.08);
    float th = dot(H, T) / 0.42;
    float bh = dot(H, B) / 0.045;
    float streak = exp(-(th * th + bh * bh) / (nh * nh)) * step(0.0, dot(N, L));
    float nv = saturate(dot(N, V));
    float3 film = mix(float3(1.0), 0.6 + 0.4 * cos(6.2831 * (nv * 1.15 + float3(0.0, 0.33, 0.67))), 0.28);
    float rim = pow(1.0 - nv, 4.0);
    _output.color.rgb += (streak * 0.55 * film + rim * 0.06 * film) * shade;
    """

    // MARK: - Materials

    /// A foil wrapper over `art` with `maps`; scalars stand in for any map not supplied.
    @discardableResult
    static func wrapper(art: Any?, maps: Maps, spec: SceneMaterial, into m: SCNMaterial = SCNMaterial()) -> SCNMaterial {
        m.lightingModel = .physicallyBased
        m.shaderModifiers = [.surface: toothedEdge, .fragment: filmStreak]
        m.setValue(NSNumber(value: 1.0), forKey: "shade")
        apply(art: art, maps: maps, spec: spec, to: m)
        m.setValue(NSValue(scnVector3: SCNVector3(-0.35, 0.55, 0.75)), forKey: "streakLight")
        return m
    }

    static func apply(art: Any?, maps: Maps, spec: SceneMaterial, to m: SCNMaterial) {
        m.diffuse.contents = art ?? UIColor(white: 0.5, alpha: 1)
        // The material's colour dims the print and its streak alike (a pack set back in a display).
        if let c = spec.baseColorFactor {
            m.multiply.contents = SceneTextures.uiColor(c)
            m.setValue(NSNumber(value: (c.r + c.g + c.b) / 3), forKey: "shade")
        }
        m.metalness.contents = maps.metalness ?? spec.metallic
        m.roughness.contents = maps.roughness ?? spec.roughness
        m.normal.contents = maps.normal
        m.ambientOcclusion.contents = maps.occlusion
        m.clearCoat.contents = spec.clearcoat
        m.clearCoatNormal.contents = maps.clearcoatNormal
        m.clearCoatRoughness.contents = maps.clearcoatRoughness ?? spec.clearcoatRoughness
        for p in [m.diffuse, m.metalness, m.roughness, m.normal, m.ambientOcclusion, m.clearCoatNormal, m.clearCoatRoughness] {
            p.mipFilter = .linear
            p.maxAnisotropy = 8
        }
    }

    /// The seal strip across the top crimp: the crimp's rows of the same art and maps (`fraction` of the height).
    static func sealStrip(art: Any?, maps: Maps, spec: SceneMaterial, fraction: CGFloat) -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .physicallyBased
        applySeal(art: art, maps: maps, spec: spec, fraction: fraction, to: m)
        m.shaderModifiers = [.surface: toothedTopEdge, .fragment: filmStreak]
        m.setValue(NSNumber(value: 1.0), forKey: "shade")
        m.setValue(NSNumber(value: 0.0), forKey: "tear")
        m.setValue(NSValue(scnVector3: SCNVector3(-0.35, 0.55, 0.75)), forKey: "streakLight")
        return m
    }

    static func applySeal(art: Any?, maps: Maps, spec: SceneMaterial, fraction: CGFloat, to m: SCNMaterial) {
        m.diffuse.contents = crop(art, fraction) ?? UIColor(white: 0.5, alpha: 1)
        m.metalness.contents = 0.9
        m.roughness.contents = 0.42
        let sealNormal = crop(maps.clearcoatNormal ?? maps.normal, fraction)
        m.normal.contents = sealNormal
        m.clearCoatNormal.contents = sealNormal
        m.ambientOcclusion.contents = crop(maps.occlusion, fraction)
        m.clearCoat.contents = 1.0
        m.clearCoatRoughness.contents = 0.16
        for p in [m.diffuse, m.normal, m.clearCoatNormal, m.ambientOcclusion] { p.mipFilter = .linear; p.maxAnisotropy = 8 }
    }

    /// The seal's share of the pack's height, 0...1. A served height of 0 is allowed by the parser, so the
    /// ratio is guarded here: a non-finite one would trap converting rows to Int.
    static func crimpFraction(crimp: Double, height: Double) -> CGFloat {
        let ratio = crimp / height
        return ratio.isFinite ? CGFloat(min(max(ratio, 0), 1)) : 0
    }

    /// The top `fraction` of an image's rows.
    static func crop(_ image: Any?, _ fraction: CGFloat) -> CGImage? {
        guard let ui = image as? UIImage, let cg = ui.cgImage ?? redrawn(ui) else { return nil }
        let share = fraction.isFinite ? min(max(fraction, 0), 1) : 0
        let rows = max(1, Int((CGFloat(cg.height) * share).rounded()))
        return cg.cropping(to: CGRect(x: 0, y: 0, width: cg.width, height: rows))
    }

    /// A bitmap of an image that has none (a prepared-for-display image may be backed by an IOSurface only).
    private static func redrawn(_ image: UIImage) -> CGImage? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        return UIGraphicsImageRenderer(size: image.size, format: format).image { _ in image.draw(at: .zero) }.cgImage
    }

    /// Sets the streak's light on every foil material (device tilt), in world space.
    static func setStreakLight(_ dir: SCNVector3, on materials: [SCNMaterial]) {
        let value = NSValue(scnVector3: dir)
        for m in materials { m.setValue(value, forKey: "streakLight") }
    }
}
#endif
