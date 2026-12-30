package io.github.imcinq.puremetal.lod;

/** Vertex patch of core/sky_occluder; no game classes, so tools can compile its output. */
final class SkyOccluderClip {
    private SkyOccluderClip() {}

    /**
     * Stock alpha is exactly 0 where the view angle is at or above the start angle, so with a start angle below the horizon
     * nothing above the horizon changes. The clip plane is that horizon (worldDirection.y = dot(ModelViewMat[1], viewDirection),
     * linear across the screen), half a degree or more above the first pixel the shader can change. Other angles clip nothing.
     */
    static String patch(String source) {
        String main = "void main() {";
        int end = source.lastIndexOf('}');
        if (!source.contains(main) || end < 0) return source;
        String body = source.substring(0, end)
            + "    gl_ClipDistance[0] = OcclusionStartAngle <= -0.5 && OcclusionEndAngle < OcclusionStartAngle\n"
            + "        ? -dot(ModelViewMat[1].xyz, viewDirection) : 1.0;\n}\n";
        return body.replace(main, "layout(std140) uniform SkyOccluderInfo {\n    float OcclusionStartAngle;\n    float OcclusionEndAngle;\n};\n\n"
            + "out float gl_ClipDistance[1];\n\n" + main);
    }
}
