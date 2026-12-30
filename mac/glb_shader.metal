// Pure MIT-licensed Metal 3.2 3D GLB/VRM Skeletal Skinning & Sticker-Outline Shader
// for CatCursor-Native (macOS 27+ Apple Silicon).
// Pass 1: 4x MSAA tile-memoryless skinned mesh pass with plush/anime studio lighting.
// Pass 2: Screen-space white sticker outline + soft grounded elliptical shadow composite.

#include <metal_stdlib>
using namespace metal;

struct GlbVertex {
    float4 pos;      // xyz = position, w = 1
    float4 normal;   // xyz = normal,   w = 0
    float4 uvColor;  // xy = texcoord0, z = packed RGBA8 vertex color (as float bits), w = unused
    ushort4 joints;  // JOINTS_0 (4 bone indices)
    float4 weights;  // WEIGHTS_0 (4 bone weights)
};

struct GlbDrawUniforms {
    float4x4 viewProj;   // camera view-projection matrix
    float4x4 modelMat;   // normalized character transform (scale, center, feet@y=0, yaw/lean/hop)
    float4x4 nodeMatrix; // local mesh node world matrix (used for unskinned meshes / fallback)
    float4   baseColor;  // linear RGBA baseColorFactor
    float4   emissive;   // linear RGB emissiveFactor, w = alphaCutoff
    float4   matParams;  // x = roughness, y = metallic, z = hasSkin, w = hasBaseTex
    uint4    flags;      // x = alphaMode (0=opaque,1=mask,2=blend), y = unlit, z = doubleSided, w = jointOffset
    float4   uvXform0;   // KHR_texture_transform 2x2: (m00, m01, m10, m11)
    float4   uvXform1;   // KHR_texture_transform offset: (offset.x, offset.y, 0, 0)
};

struct GlbVSOut {
    float4 pos      [[position]];
    float3 worldPos;
    float3 worldNrm;
    float2 uv;
    half4  vtxColor;
};

inline half3 glbLinearToSrgb(half3 c) {
    return pow(max(c, half3(0.0h)), half3(1.0h / 2.2h));
}

inline half4 unpackLinearRgba8(float bits) {
    uint u = as_type<uint>(bits);
    return half4(half(u & 0xFFu),
                 half((u >> 8) & 0xFFu),
                 half((u >> 16) & 0xFFu),
                 half((u >> 24) & 0xFFu)) * half(1.0h / 255.0h);
}

vertex GlbVSOut glbVertex(uint vid [[vertex_id]],
                          device const GlbVertex* verts [[buffer(0)]],
                          constant GlbDrawUniforms& u [[buffer(1)]],
                          device const float4x4* jointMats [[buffer(2)]]) {
    GlbVertex v = verts[vid];

    float4 localPos = float4(v.pos.xyz, 1.0f);
    float3 localNrm = v.normal.xyz;

    float4 objPos;
    float3 objNrm;
    if (u.matParams.z > 0.5f) {
        float wSum = v.weights.x + v.weights.y + v.weights.z + v.weights.w;
        if (wSum > 1e-4f) {
            float invW = 1.0f / wSum;
            float4 w = v.weights * invW;
            uint base = u.flags.w;
            float4x4 skin =
                w.x * jointMats[base + v.joints.x] +
                w.y * jointMats[base + v.joints.y] +
                w.z * jointMats[base + v.joints.z] +
                w.w * jointMats[base + v.joints.w];
            objPos = skin * localPos;
            objNrm = (skin * float4(localNrm, 0.0f)).xyz;
        } else {
            objPos = u.nodeMatrix * localPos;
            objNrm = (u.nodeMatrix * float4(localNrm, 0.0f)).xyz;
        }
    } else {
        objPos = u.nodeMatrix * localPos;
        objNrm = (u.nodeMatrix * float4(localNrm, 0.0f)).xyz;
    }

    float4 wp = u.modelMat * objPos;
    float3 wn = (u.modelMat * float4(objNrm, 0.0f)).xyz;
    float nLen2 = dot(wn, wn);
    wn = (nLen2 > 1e-8f) ? (wn * rsqrt(nLen2)) : float3(0.0f, 1.0f, 0.0f);

    GlbVSOut out;
    out.pos = u.viewProj * wp;
    out.worldPos = wp.xyz;
    out.worldNrm = wn;
    float2 rawUv = v.uvColor.xy;
    out.uv = float2(u.uvXform0.x * rawUv.x + u.uvXform0.y * rawUv.y + u.uvXform1.x,
                    u.uvXform0.z * rawUv.x + u.uvXform0.w * rawUv.y + u.uvXform1.y);
    out.vtxColor = unpackLinearRgba8(v.uvColor.z);
    return out;
}

fragment half4 glbFragment(GlbVSOut in [[stage_in]],
                           bool isFrontFacing [[front_facing]],
                           constant GlbDrawUniforms& u [[buffer(1)]],
                           texture2d<half> baseTex [[texture(0)]],
                           sampler linearSamp [[sampler(0)]]) {
    half4 texCol = (u.matParams.w > 0.5f) ? baseTex.sample(linearSamp, in.uv) : half4(1.0h);
    half4 albedo = texCol * half4(u.baseColor) * in.vtxColor;

    half alpha = albedo.a;
    if (u.flags.x == 1u) {
        if (float(alpha) < u.emissive.w) discard_fragment();
        alpha = 1.0h;
    } else if (u.flags.x == 0u) {
        alpha = 1.0h;
    }
    if (alpha <= 1e-4h) discard_fragment();

    half3 litRgb;
    if (u.flags.y != 0u) {
        // KHR_materials_unlit / MToon-unlit: keep bright vivid anime colors with whisper-soft grounding
        float gnd = mix(0.92f, 1.0f, smoothstep(-0.02f, 0.16f, in.worldPos.y));
        litRgb = albedo.rgb * half(gnd) + half3(u.emissive.rgb);
    } else {
        float3 n = normalize(in.worldNrm);
        if (!isFrontFacing) n = -n;

        // Matches CatCursor studio plush lighting direction so 3D GLB & SDF cats feel unified on desktop
        float3 V = float3(0.0f, 0.3746066f, 0.9271839f);
        float3 L = normalize(float3(-0.34f, 0.82f, 0.46f));
        float3 H = normalize(L + V);

        float ndl = dot(n, L);
        // Gentle wrap diffuse preserves vibrant anime faces & low-poly colors without muddy black shadows
        float wrapDiff = saturate((ndl + 0.68f) * (1.0f / 1.68f));
        float ndv = max(dot(n, V), 0.0f);
        float ndh = max(dot(n, H), 0.0f);

        float rough = clamp(u.matParams.x, 0.15f, 1.0f);
        float metal = clamp(u.matParams.y, 0.0f, 1.0f);

        // Subtle hemisphere sky/ground fill + gentle foot grounding near y=0
        half3 hemi = mix(half3(0.76h, 0.75h, 0.83h), half3(1.08h, 1.06h, 1.02h), half(wrapDiff));
        float footAO = mix(0.86f, 1.0f, smoothstep(-0.02f, 0.18f, in.worldPos.y));
        half3 diffCol = albedo.rgb * half(1.0f - metal * 0.45f) * hemi * half(footAO);

        // Soft glossy highlight scaled by roughness/metallic
        float specPow = mix(36.0f, 6.0f, rough);
        float specStrength = mix(0.18f, 0.03f, rough) * mix(1.0f, 2.2f, metal);
        float spec = pow(ndh, specPow) * specStrength;
        half3 specTint = mix(half3(1.0h, 0.98h, 0.95h), albedo.rgb, half(metal));

        // Cozy Fresnel rim highlight so dark hair/outfits separate cleanly on Dark Mode wallpapers
        float om = 1.0f - ndv;
        float fresnel = om * om * sqrt(max(om, 0.0f));
        float rimUp = smoothstep(-0.25f, 0.70f, n.y * 0.70f + n.z * 0.50f);
        half3 rimCol = mix(half3(0.96h, 0.95h, 1.0h), albedo.rgb + half3(0.25h), half(0.35h))
                     * half(fresnel * rimUp * 0.20f);

        litRgb = diffCol + specTint * half(spec) + rimCol + half3(u.emissive.rgb);
    }

    half3 srgb = glbLinearToSrgb(max(litRgb, half3(0.0h)));
    return half4(srgb * alpha, alpha);
}

// ---- Pass 2: Fullscreen White Sticker Outline + Soft Ground Shadow Composite ----

struct GlbCompUniforms {
    float4 viewport;    // (physW, physH, backingScale, outlineRadiusPx)
    float4 shadowRect;  // (centerU, centerV, radiusU, radiusV) in normalized [0..1] UV
    float4 shadowStyle; // (shadowAlpha, outlineEnable, 0, 0)
    float4 colSticker;  // sRGB sticker outline color (#F6F6F3)
};

struct GlbCompVSOut {
    float4 pos [[position]];
    float2 uv;
};

vertex GlbCompVSOut glbCompVertex(uint vid [[vertex_id]]) {
    float2 p = float2((vid & 1u) ? 1.0f : -1.0f,
                      (vid & 2u) ? -1.0f : 1.0f);
    GlbCompVSOut out;
    out.pos = float4(p, 0.0f, 1.0f);
    out.uv = float2((vid & 1u) ? 1.0f : 0.0f,
                    (vid & 2u) ? 1.0f : 0.0f);
    return out;
}

fragment half4 glbCompFragment(GlbCompVSOut in [[stage_in]],
                               constant GlbCompUniforms& u [[buffer(0)]],
                               texture2d<half> colorTex [[texture(0)]],
                               sampler clampSamp [[sampler(0)]]) {
    half4 fg = colorTex.sample(clampSamp, in.uv);

    // 1) Crisp multi-ring anti-aliased white sticker outline (matches CatCursor's signature look!)
    half outAlpha = 0.0h;
    if (u.shadowStyle.y > 0.5f && fg.a < 0.995h && u.viewport.w > 0.25f) {
        float2 invSz = 1.0f / max(u.viewport.xy, float2(1.0f));
        float rOuter = u.viewport.w;
        float rInner = rOuter * 0.54f;
        half maxA = fg.a;

        // 12-tap outer ring + 6-tap inner ring for smooth circular sticker silhouette
        const float2 dir12[12] = {
            float2( 1.000000f,  0.000000f), float2( 0.866025f,  0.500000f),
            float2( 0.500000f,  0.866025f), float2( 0.000000f,  1.000000f),
            float2(-0.500000f,  0.866025f), float2(-0.866025f,  0.500000f),
            float2(-1.000000f,  0.000000f), float2(-0.866025f, -0.500000f),
            float2(-0.500000f, -0.866025f), float2( 0.000000f, -1.000000f),
            float2( 0.500000f, -0.866025f), float2( 0.866025f, -0.500000f)
        };
        for (int i = 0; i < 12; ++i) {
            maxA = max(maxA, colorTex.sample(clampSamp, in.uv + dir12[i] * rOuter * invSz).a);
        }
        for (int i = 0; i < 12; i += 2) {
            maxA = max(maxA, colorTex.sample(clampSamp, in.uv + dir12[i] * rInner * invSz).a);
        }
        outAlpha = smoothstep(0.18h, 0.72h, maxA);
    }

    // 2) Soft 3-layer elliptical ground shadow beneath feet
    half shAlpha = 0.0h;
    if (u.shadowStyle.x > 0.002f && fg.a < 0.995h && outAlpha < 0.995h) {
        float2 d = (in.uv - u.shadowRect.xy) / max(u.shadowRect.zw, float2(1e-4f));
        float r2 = dot(d, d);
        if (r2 < 1.35f) {
            float r = sqrt(r2);
            float s0 = smoothstep(1.15f, 0.20f, r) * 0.45f;
            float s1 = smoothstep(0.78f, 0.05f, r) * 0.40f;
            float s2 = smoothstep(0.45f, 0.00f, r) * 0.25f;
            shAlpha = half(clamp((s0 + s1 + s2) * u.shadowStyle.x, 0.0f, 0.30f));
        }
    }

    // Composite: shadow -> sticker outline -> 4x MSAA 3D model (all premultiplied sRGB)
    half3 stickerSrgb = half3(u.colSticker.rgb);
    half4 bg = half4(stickerSrgb * outAlpha, outAlpha + shAlpha * (1.0h - outAlpha));
    half4 outCol = half4(fg.rgb + bg.rgb * (1.0h - fg.a), fg.a + bg.a * (1.0h - fg.a));

    if (outCol.a <= 1e-4h) return half4(0.0h);

    // Subtle 1-LSB IGN dithering prevents banding on smooth shadow gradients
    float ign = fract(52.9829189f * fract(dot(in.pos.xy, float2(0.06711056f, 0.00583715f))));
    half3 straight = clamp(outCol.rgb / outCol.a + half((ign - 0.5f) / 255.0f), half3(0.0h), half3(1.0h));
    return half4(straight * outCol.a, outCol.a);
}
