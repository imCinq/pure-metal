// The ENTITY format is Minecraft's unmodified 36-byte vertex. UV, tint and
// quantized normal come from the real baked model. Light/overlay are per submit.
struct PMModelVertex {
    packed_float3 position;
    uchar4 color;
    packed_float2 uv;
    short2 overlay;
    short2 light;
    char4 normal;
};
struct PMModelInstance {
    packed_float3 offset;
    uint first;
    short2 light;
    short2 overlay;
    uint vertices, drawVertex;
};
static_assert(sizeof(PMModelVertex)==36 && sizeof(PMModelInstance)==32, "entity layout");
inline main0_in pmLoadModel(device const PMModelVertex* models,device const PMModelInstance* instances,
                            uint vid,uint instance) {
    PMModelInstance info=instances[instance];
    PMModelVertex v=models[info.first+vid];
    main0_in result;
    result.Position=float3(v.position)+float3(info.offset);
    result.Color=float4(v.color)*(1.0f/255.0f);
    result.UV0=v.uv;
    result.UV1=int2(info.overlay);
    result.UV2=int2(info.light);
    result.Normal=max(float3(v.normal.xyz)*(1.0f/127.0f),-1.0f);
    return result;
}
