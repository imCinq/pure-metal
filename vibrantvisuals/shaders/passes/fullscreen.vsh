// Pure Metal Vibrant Visuals: the vertex stage of every pass, a fullscreen triangle (TranslateVibrantVisuals builds gl_MultiTexCoord0 and
// ftransform from the vertex index). vUv runs 0..1 over the pass's target, whatever its size.
out vec2 vUv;
void main() {
    vUv = gl_MultiTexCoord0.xy;
    gl_Position = ftransform();
}
