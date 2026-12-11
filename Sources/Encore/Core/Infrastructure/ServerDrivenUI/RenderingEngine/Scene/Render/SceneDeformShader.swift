// Level 2 §4 on the GPU: a geometry shader modifier that bends, peels or curls a plane or mesh part by the same
// closed form as `SceneMotionMath.deform`, so a track on `deform.progress` costs a uniform per frame, never new geometry.

#if canImport(SceneKit)
import SceneKit

enum SceneDeformShader {
    /// The bend is written as u·sinc(φ) and u·(1 − cos φ)/φ, identical to sin(φ)·(R − z) and R − cos(φ)·(R − z) with
    /// R = 1/k, but without R, which loses every digit in float as the angle nears 0.
    static let geometry = """
    #pragma arguments
    float deformKind;
    float deformAxis;
    float deformFromMax;
    float deformAngle;
    float deformRadius;
    float deformProgress;
    float deformExtent;
    #pragma body
    float3 p = _geometry.position.xyz;
    float3 n = _geometry.normal;
    float u = deformAxis < 0.5 ? p.x : p.y;
    float z = p.z;
    float nu = deformAxis < 0.5 ? n.x : n.y;
    float u2 = u;
    float z2 = z;
    float turn = 0.0;
    if (deformKind < 0.5) {
        float theta = deformAngle * 0.017453292519943295 * deformProgress;
        if (fabs(theta) >= 1e-6) {
            float phi = theta / deformExtent * u;
            float sinc = fabs(phi) < 1e-3 ? 1.0 - phi * phi / 6.0 : sin(phi) / phi;
            float vers = fabs(phi) < 1e-3 ? phi * 0.5 : (1.0 - cos(phi)) / phi;
            u2 = u * sinc - z * sin(phi);
            z2 = u * vers + z * cos(phi);
            turn = phi;
        }
    } else {
        float half_ = deformExtent * 0.5;
        float s = deformFromMax > 0.5 ? half_ - u : u + half_;
        float sf = deformProgress * deformExtent;
        float a = sf - s;
        if (a > 0.0) {
            float alpha = a / deformRadius;
            float s2;
            if (deformKind < 1.5 && alpha > M_PI_F) {
                s2 = sf + (a - M_PI_F * deformRadius);
                z2 = 2.0 * deformRadius - z;
                turn = M_PI_F;
            } else {
                s2 = sf - (deformRadius - z) * sin(alpha);
                z2 = deformRadius - (deformRadius - z) * cos(alpha);
                turn = alpha;
            }
            u2 = deformFromMax > 0.5 ? half_ - s2 : s2 - half_;
            turn = deformFromMax > 0.5 ? turn : -turn;
        }
    }
    float c = cos(turn);
    float sn = sin(turn);
    float nu2 = nu * c - n.z * sn;
    float nz2 = nu * sn + n.z * c;
    if (deformAxis < 0.5) { p.x = u2; n.x = nu2; } else { p.y = u2; n.y = nu2; }
    p.z = z2;
    n.z = nz2;
    _geometry.position.xyz = p;
    _geometry.normal = n;
    """

    /// Adds the deform to `material` beside its other modifiers, with the static values; `extent` is L.
    static func install(_ d: SceneDeform, extent: Double, on material: SCNMaterial) {
        var modifiers = material.shaderModifiers ?? [:]
        modifiers[.geometry] = geometry
        material.shaderModifiers = modifiers
        let kind: Double = d.kind == .bend ? 0 : (d.kind == .peel ? 1 : 2)
        for (key, value) in [("deformKind", kind), ("deformAxis", Double(d.axis)), ("deformFromMax", d.fromMax ? 1 : 0), ("deformAngle", d.angle),
                             ("deformRadius", d.radius), ("deformProgress", d.progress), ("deformExtent", max(extent, 1e-6))] {
            material.setValue(NSNumber(value: value), forKey: key)
        }
    }
}
#endif
