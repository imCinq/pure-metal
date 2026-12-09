// Vibrant Visuals (Pure Metal's Metal port of the Vibrant Visuals pack): an opaque terrain fragment does not light itself. It leaves what Vibrant Visuals'
// gbuffers_solid needs, packed into the RGBA16F world color with every channel an exact integer; vibrantvisuals/shaders/passes/unpack.fsh reads it back.
//   R = albedo.r (8 bits) | face << 8 (3 bits) | material bit 0 << 11       G = albedo.g | material bits 1..3 << 8 | sky bit 0 << 11
//   B = albedo.b | material bits 4..6 << 8 | sky bit 1 << 11                A = material bit 7 | sky bits 2..5 << 1 | block << 5
// R, G, B: bit 11 is the sign and the low 11 bits + 1 the magnitude (never 0). Alpha holds -(A + 1), so packed terrain is the only negative alpha.
// face: 0 up, 1 down, 2 +x, 3 -x, 4 +z, 5 -z, 6 not axis aligned (unpack takes that normal from the depth). sky and block: 0..63.
// light: x block, y sky, both 0..15. normal: any vector across the face (the cross of the position's derivatives); pos: camera relative.
float pmVvField(uint v) {
    float m = float((v & 2047u) + 1u);
    return (v & 2048u) != 0u ? -m : m;
}

vec4 pmVibrantVisualsPack(vec3 albedo, vec2 light, vec3 normal, vec3 pos, uint mat) {
    uvec3 a = uvec3(clamp(albedo, 0.0, 1.0) * 255.0 + 0.5);
    // toward the camera, whatever the handedness of the screen derivatives
    vec3 n = dot(normal, pos) > 0.0 ? -normal : normal;
    vec3 m = abs(n);
    float l = 0.99 * length(n);
    uint face = 6u;
    if (l > 0.0) {
        if (m.y >= l) face = n.y > 0.0 ? 0u : 1u;
        else if (m.x >= l) face = n.x > 0.0 ? 2u : 3u;
        else if (m.z >= l) face = n.z > 0.0 ? 4u : 5u;
    }
    uint sky = uint(clamp(light.y * (63.0 / 15.0) + 0.5, 0.0, 63.0));
    uint blk = uint(clamp(light.x * (63.0 / 15.0) + 0.5, 0.0, 63.0));
    uint r = a.r | (face << 8u) | ((mat & 1u) << 11u);
    uint g = a.g | (((mat >> 1u) & 7u) << 8u) | ((sky & 1u) << 11u);
    uint b = a.b | (((mat >> 4u) & 7u) << 8u) | (((sky >> 1u) & 1u) << 11u);
    uint w = ((mat >> 7u) & 1u) | ((sky >> 2u) << 1u) | (blk << 5u);
    return vec4(pmVvField(r), pmVvField(g), pmVvField(b), -float(w + 1u));
}
