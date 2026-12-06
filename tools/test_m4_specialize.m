// Function-constant shaders must be specialized on both backends: a function that declares function constants cannot build a
// pipeline state until it is specialized, even when every constant has a default (SPIRV-Cross emits the
// is_function_constant_defined form, as the light pack constant of the patched terrain programs does).
// clang -fobjc-arc -O1 -mmacosx-version-min=14.0 -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -framework IOSurface tools/test_m4_specialize.m -o /tmp/pm-m4-spec && MTL_DEBUG_LAYER=1 /tmp/pm-m4-spec
#import "../src/main/native/puremetal.m"

static int fails = 0;
#define CHECK(c, ...) do { if (!(c)) { printf("FAIL: "); printf(__VA_ARGS__); printf("\n"); fails++; } } while (0)

static const char *SRC =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "constant bool PM_LIGHT_PACK_tmp [[function_constant(78)]];\n"
    "constant bool PM_LIGHT_PACK = is_function_constant_defined(PM_LIGHT_PACK_tmp) ? PM_LIGHT_PACK_tmp : false;\n"
    "struct VOut { float4 pos [[position]]; float4 c; };\n"
    "vertex VOut main0(uint vid [[vertex_id]]) {\n"
    "    VOut o; float2 p = float2((vid << 1) & 2, vid & 2);\n"
    "    o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); o.c = PM_LIGHT_PACK ? float4(1.0) : float4(0.5); return o; }\n"
    "fragment float4 main0_fs(VOut i [[stage_in]]) { return PM_LIGHT_PACK ? i.c * 2.0 : i.c; }\n"
    "fragment float4 plain_fs(VOut i [[stage_in]]) { return i.c; }\n";

int main(void) { @autoreleasepool {
    for (int m4 = 0; m4 <= 1; m4++) {
        PMDevice *d = pm_device_create(1, m4);
        if (!d || (m4 && !d->m4)) { printf("SKIP %s\n", m4 ? "Metal 4" : "Metal 3"); if (d) pm_device_destroy(d); continue; }
        char err[512] = {0};
        if (m4) {
            char why[256] = {0};
            pm_metal4_enable(d, 1, why, sizeof why);
            CHECK(atomic_load(&d->mtl4On) && d->m4Pipelines, "Metal 4 compile path on: %s", why);
        }
        void *lib = pm_library_create(d, SRC, err, sizeof err, 0);
        CHECK(lib, "library (m4=%d): %s", m4, err);
        if (!lib) continue;
        // [0] topology, [1] depth none, [2] vb 0, [3] attr 0, [4] one colour target: RGBA8 (code 6), mask all, no blend + 6 ints.
        int desc[5 + 9] = {0, -1, 0, 0, 1, 6, 15, 0, 0, 0, 0, 0, 0, 0};
        // Default specialization through the plain entry point (what MetalPipeline uses for every shader).
        void *vs = pm_library_function(lib, "main0");
        void *fs = pm_library_function(lib, "main0_fs");
        void *pf = pm_library_function(lib, "plain_fs");
        CHECK(vs && fs && pf, "functions (m4=%d)", m4);
        err[0] = 0;
        void *p1 = pm_pipeline_create(d, vs, fs, desc, "spec-default", err, sizeof err);
        CHECK(p1, "default specialized pipeline (m4=%d): %s", m4, err);
        err[0] = 0;
        void *p2 = pm_pipeline_create(d, vs, pf, desc, "spec-vs-only", err, sizeof err);
        CHECK(p2, "specialized vertex + plain fragment (m4=%d): %s", m4, err);
        // Explicit bool constant on one side, default on the other.
        void *vsOn = pm_library_function_bool(lib, "main0", 78, 1);
        void *fsOn = pm_library_function_bool(lib, "main0_fs", 78, 1);
        err[0] = 0;
        void *p3 = pm_pipeline_create(d, vsOn, fsOn, desc, "spec-bool", err, sizeof err);
        CHECK(p3, "bool specialized pipeline (m4=%d): %s", m4, err);
        printf("%s Metal %d\n", fails ? "done" : "ok", m4 ? 4 : 3);
        pm_device_destroy(d);
    }
    if (fails) { printf("FAILED %d\n", fails); return 1; }
    printf("PASS: function-constant shaders specialized on Metal 3 and Metal 4\n");
    return 0;
}}
