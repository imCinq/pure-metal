package io.github.imcinq.puremetal.lod;

import java.io.IOException;
import java.nio.charset.StandardCharsets;

/** The text patch behind LodTextureRepeat (LOD texture repeat and RGSS early-out), without Minecraft dependencies so offline tools can run it. */
public final class LodShaderPatch {
    private LodShaderPatch() {}

    public static String helper() {
        return resource("lod_repeat.glsl");
    }

    static String resource(String name) {
        try (var in = LodShaderPatch.class.getResourceAsStream("/assets/puremetal/shaders/" + name)) {
            if (in == null) throw new IllegalStateException("Missing shader resource " + name);
            return new String(in.readAllBytes(), StandardCharsets.UTF_8);
        } catch (IOException e) { throw new IllegalStateException(e); }
    }

    /** lod: 2x2 face repetition; earlyOut: bit-identical RGSS early-outs. The caller has proven the source stock. */
    public static String patch(String source, boolean sodium, boolean vertex, boolean lod, boolean earlyOut) {
        int location = sodium ? 4 : 5;
        return patch(source, sodium, vertex, lod, earlyOut, location, location + 1);
    }

    /** Same as {@link #patch(String, boolean, boolean, boolean, boolean)} with explicit varying locations for {@code pmLocalPos} and {@code pmRepeatFace}. */
    public static String patch(String source, boolean sodium, boolean vertex, boolean lod, boolean earlyOut, int posLocation, int flagLocation) {
        String qualifiers = vertex ? "out" : "in";
        String varyings = "\nlayout(location = " + posLocation + ") " + qualifiers + " vec3 pmLocalPos;\n"
            + "layout(location = " + flagLocation + ") flat " + qualifiers + " uint pmRepeatFace;\n";
        if (vertex) {
            if (!lod) return source;
            // 26.4 vanilla terrain decodes position and atlas coordinate from TerrainVertexBuffer (vertexData) instead of vertex attributes;
            // vertexData.position is the same section-relative position the Position attribute held.
            boolean decoded = !sodium && source.contains("texCoord0 = vertexData.UV0;");
            String init = sodium ? """
                    // Material bit 7 marks repeated textures. Bits 3 and 4: a top of 2, 4, 8 or 16 blocks at a multiple of its size. Bits 5 and 6: 1 + the axis
                    // of a merged face; its two other axes then carry (size - 1) * 2 + far below one block (SodiumFaceMerger), removed here again.
                    pmLocalPos = _vert_position;
                    pmRepeatFace = (_material_params & 128u) != 0u ? 1u + ((_material_params >> 3u) & 3u) : 0u;
                    uint pmAxis = pmRepeatFace != 0u ? (_material_params >> 5u) & 3u : 0u;
                    if (pmAxis != 0u) {
                        uvec3 pmStored = _deinterleave_u20x3(a_Position);
                        uvec3 pmBits = pmStored & uvec3(31u);
                        _vert_position = (pmStored - pmBits) * VERTEX_SCALE + VERTEX_OFFSET;
                        uvec3 pmSize = (pmBits >> uvec3(1u)) + uvec3(1u);
                        pmLocalPos = vec3((pmBits & uvec3(1u)) * pmSize);
                        uvec2 pmBlocks = pmAxis == 1u ? pmSize.yz : pmAxis == 2u ? pmSize.xz : pmSize.xy;
                        pmRepeatFace = pmBlocks.x | (pmBlocks.y << 8u);
                    }"""
                : decoded ? """
                    // Marked atlas coordinates (LodTextureRepeat): U + 2 is a 2x2 cell; U + 2w and V + 2h a face of w by h blocks.
                    pmLocalPos = vertexData.position;
                    pmRepeatFace = vertexData.UV0.x >= 2.0 ? 1u : 0u;
                    vec2 pmMarker = vec2(pmRepeatFace != 0u ? 2.0 : 0.0, 0.0);
                    if (vertexData.UV0.y >= 2.0) {
                        vec2 pmBlocks = floor(vertexData.UV0 * 0.5);
                        pmRepeatFace = uint(pmBlocks.x) | (uint(pmBlocks.y) << 8u);
                        pmMarker = pmBlocks * 2.0;
                        pmLocalPos -= unpackPosition(int(texelFetch(TerrainVertexBuffer, BufferStartOffsets.x + (gl_VertexIndex >> 2) * PER_FACE_INCREMENT).x));
                    }"""
                : "pmLocalPos = Position; pmRepeatFace = UV0.x >= 2.0 && UV0.x <= 3.0 ? 1u : 0u;";
            String anchor = sodium ? "_vert_init();" : decoded ? "texCoord0 = vertexData.UV0;" : "texCoord0 = UV0;";
            int at = source.indexOf(anchor);
            if (at < 0 || at != source.lastIndexOf(anchor)) throw new IllegalArgumentException("Unsupported LOD vertex shape");
            source = source.replace("void main() {", varyings + "\nvoid main() {");
            source = sodium ? source.replace("_vert_init();", "_vert_init();\n" + init)
                : decoded ? source.replace(anchor, init + "\ntexCoord0 = vertexData.UV0 - pmMarker;")
                : source.replace("texCoord0 = UV0;", init + "\ntexCoord0 = UV0 - vec2(pmRepeatFace != 0u ? 2.0 : 0.0, 0.0);");
        } else {
            String rgss = earlyOut ? resource(sodium ? "rgss_early_out_sodium.glsl" : "rgss_early_out_vanilla.glsl")
                : "const bool PM_RGSS_EARLY_OUT = false;\nvec4 pmSampleRGSS(sampler2D s, vec2 uv, vec2 p) { return sampleRGSS(s, uv, p); }\n";
            String old = sodium ? "u_UseRGSS ? sampleRGSS(u_BlockTex, v_TexCoord, u_TexelSize) : sampleNearest(u_BlockTex, v_TexCoord, u_TexelSize)"
                : "(UseRgss == 1 ? sampleRGSS(Sampler0, texCoord0, 1.0f / TextureSize) : sampleNearest(Sampler0, texCoord0, 1.0f / TextureSize))";
            String replacement;
            if (lod) {
                source = source.replace("void main() {", varyings + rgss + helper() + "\nvoid main() {");
                replacement = sodium ? "pmSampleLod(u_BlockTex, v_TexCoord, u_TexelSize, u_UseRGSS, pmLocalPos, pmRepeatFace)"
                    : "pmSampleLod(Sampler0, texCoord0, 1.0f / TextureSize, UseRgss == 1, pmLocalPos, pmRepeatFace)";
            } else {
                source = source.replace("void main() {", rgss + "\nvoid main() {");
                replacement = old.replace("sampleRGSS(", "pmSampleRGSS(");
            }
            if (!source.contains(old)) throw new IllegalArgumentException("Unsupported LOD shader sample expression");
            source = source.replace(old, replacement);
        }
        return source;
    }

}
