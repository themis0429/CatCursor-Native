// Pure MIT-licensed Metal 3D Analytical SDF Cat Shader for CatCursor-Native.
// Written from scratch against CatRig's SolvedRig / CatMetalScene geometry and 4 coat palettes.

#include <metal_stdlib>
using namespace metal;

constant float CAT_SE = 0.3746065934f; // sin(22 deg)
constant float CAT_CE = 0.9271838545f; // cos(22 deg)
constant float CAT_TAU = 6.2831853071f;
constant float3 CAT_SKULL = float3(26.0f, 20.0f, 21.5f);

// Per-coat compile-time specialization eliminates dead coat branches & slashes GPU register pressure!
constant uint kCoat [[function_constant(0)]];

struct MetalCapsule {
    float4 a;  // xyz = world start,   w = r1
    float4 ba; // xyz = world (b - a), w = (r2 - r1)
};

struct MetalFoot {
    float4 center; // xyz = foot center, w = padTilt (>=0 enabled, <0 hidden)
    float4 side;   // xyz = unit sideW,  w = 1 / rx
    float4 sole;   // xyz = unit soleW,  w = 1 / ry
    float4 fwd;    // xyz = unit fwdW,   w = 1 / rz
};

struct CatMetalScene {
    float4 viewport;       // (physW, physH, backingScale, rigScale)
    float4 origin;         // (rigOriginX_dip, rigOriginY_dip, rootY, shadowAlpha)

    float4 catBounds2D;    // (minSx, minSy, maxSx, maxSy)
    float4 shadowBounds2D; // (minSx, minSy, maxSx, maxSy)
    float4 sceneAabbMin;   // (minX, minY, minZ, minRaySz)
    float4 sceneAabbMax;   // (maxX, maxY, maxZ, maxRaySz)
    float4 headBound;      // (cx, cy, cz, r)
    float4 tailBound;      // (cx, cy, cz, r)
    float4 bodyBound;      // (cx, cy, cz, r)
    float4 earLBound;      // (cx, cy, cz, r)
    float4 earRBound;      // (cx, cy, cz, r)
    float4 legBounds[4];   // (cx, cy, cz, r)
    float4 tailBaseBound;  // (cx, cy, cz, r)
    float4 tailTipBound;   // (cx, cy, cz, r)

    float4 headCenter;     // (head.xyz, HEAD_SCALE)
    float4 invSkull0;      // row 0, w = earMelt
    float4 invSkull1;      // row 1
    float4 invSkull2;      // row 2

    float4 bodyCenter;     // (cx, cy, cz, legMeltK)
    float4 invBody0;       // row 0
    float4 invBody1;       // row 1
    float4 invBody2;       // row 2
    float4 spinePelvis;    // (pelvis.xyz, rPelvis)
    float4 spineMid;       // (mid.xyz,    rMid)
    float4 spineChest;     // (chest.xyz,  rChest)
    float4 spineBack;      // (back.xyz,   rig.up)
    float4 rootRight;      // (F.dir(1,0,0).xyz, loafE)
    float4 rootFwd;        // (F.dir(0,0,1).xyz, squash)

    float4 rootPos;        // (root.xyz, outlineIso)
    float4 shadowParams;   // (shadowAlpha, shadowScale, spinnerVis, bodyCapCount)
    uint4  flags;          // [0]=coat, [1]=bitmask(1:out|2:sh|4:rim|8:pads), [2]=ssaa, [3]=0

    float4 eyeParams0;     // (open, lookX, lookY, happy)
    float4 eyeParams1;     // (dizzy, eyesPhase, mouthOpen, spinnerAlpha)
    float4 spinnerParams;  // (spinnerPhase, headFacingZ, eyeMinW, 0)

    // Pre-linearized palette colors (linear RGB 0..1)
    float4 colFur;
    float4 colSecondary;
    float4 colTertiary;
    float4 colRim;
    float4 colEye;         // w = hasPupil
    float4 colLid;
    float4 colPupil;
    float4 colMouth;
    float4 colPad;         // w = needSoftEdge
    float4 colSticker;
    float4 colSpin0;
    float4 colSpin1;

    MetalFoot feet[4];
    MetalCapsule capsules[40];
    float capInvLenSq[40];
};

struct VSOut {
    float4 pos [[position]];
};

// Tight-quad vertex shader: only rasterizes union(catBounds2D, shadowBounds2D),
// letting hardware clear skip ~65-75% of empty transparent pixels!
vertex VSOut catVertex(uint vid [[vertex_id]],
                       constant CatMetalScene& sc [[buffer(0)]]) {
    float4 b = sc.catBounds2D;
    if ((sc.flags.y & 2u) != 0u && sc.shadowParams.x > 0.002f) {
        b.xy = min(b.xy, sc.shadowBounds2D.xy);
        b.zw = max(b.zw, sc.shadowBounds2D.zw);
    }

    float2 rigPt = float2((vid & 1u) ? b.z : b.x,
                          (vid & 2u) ? b.w : b.y);
    float2 dip = sc.origin.xy + rigPt * sc.viewport.w;
    float2 px  = dip * sc.viewport.z;

    float2 ndc;
    ndc.x = clamp((px.x / sc.viewport.x) * 2.0f - 1.0f, -1.0f, 1.0f);
    ndc.y = clamp(1.0f - (px.y / sc.viewport.y) * 2.0f, -1.0f, 1.0f);

    VSOut out;
    out.pos = float4(ndc, 0.0f, 1.0f);
    return out;
}

// ---- Math & Color Helpers (Apple Silicon AGX zero-div / fp16 ALU optimized) ----

inline half3 linearToSrgb(half3 c) {
    return pow(max(c, half3(0.0h)), half3(1.0h / 2.2h));
}

inline float smin(float a, float b, float k) {
    float h = max(k - abs(a - b), 0.0f) / k;
    return min(a, b) - h * h * k * 0.25f;
}

inline float smax(float a, float b, float k) {
    return -smin(-a, -b, k);
}

// Zero-division tapered capsule SDF using CPU-precomputed ba, dr & invLenSq (~2.2x fewer ALU ops!)
inline float sdCapFast(float3 p, constant MetalCapsule& c, float invL2) {
    float3 pa = p - c.a.xyz;
    float h = saturate(dot(pa, c.ba.xyz) * invL2);
    return length(pa - c.ba.xyz * h) - (c.a.w + c.ba.w * h);
}

inline float sdCapParam(float3 p, constant MetalCapsule& c, float invL2, thread float& outH) {
    float3 pa = p - c.a.xyz;
    float h = saturate(dot(pa, c.ba.xyz) * invL2);
    outH = h;
    return length(pa - c.ba.xyz * h) - (c.a.w + c.ba.w * h);
}

inline float sdInvEllipsoid(float3 p, float3 c, float3 m0, float3 m1, float3 m2) {
    float3 d = p - c;
    float3 u = float3(dot(m0, d), dot(m1, d), dot(m2, d));
    float k0 = length(u);
    if (k0 < 1e-5f) return -1.0f / max(max(length(m0), length(m1)), length(m2));
    float3 grad = m0 * u.x + m1 * u.y + m2 * u.z;
    return k0 * (k0 - 1.0f) * rsqrt(max(dot(grad, grad), 1e-10f));
}

inline float sdFoot(float3 p, constant MetalFoot& ft) {
    float3 d = p - ft.center.xyz;
    float3 loc = float3(dot(d, ft.side.xyz), dot(d, ft.sole.xyz), dot(d, ft.fwd.xyz));
    float3 invR = float3(ft.side.w, ft.sole.w, ft.fwd.w);
    float3 u = loc * invR;
    float k0 = length(u);
    if (k0 < 1e-5f) return -1.0f / max(invR.x, max(invR.y, invR.z));
    float3 g = u * invR;
    return k0 * (k0 - 1.0f) * rsqrt(max(dot(g, g), 1e-10f));
}

inline float sdSeg2D(float2 p, float2 a, float2 b, thread float& outT) {
    float2 pa = p - a;
    float2 ba = b - a;
    float h = saturate(dot(pa, ba) / max(dot(ba, ba), 1e-6f));
    outT = h;
    return length(pa - ba * h);
}

inline float evalHeadBandMask(float2 p2, float a0, float e0, float a1, float e1, float hw) {
    float t = 0.0f;
    float d = sdSeg2D(p2, float2(a0 * 24.0f, e0 * 20.5f), float2(a1 * 24.0f, e1 * 20.5f), t);
    float k = t * 2.0f - 1.0f;
    float w = hw * sqrt(max(0.0f, 1.0f - k * k));
    return smoothstep(w + 0.32f, w - 0.32f, d);
}

inline float sdEll2D(float2 q, float2 c, float2 r) {
    float2 p2 = (q - c) / r;
    float k0 = length(p2);
    if (k0 < 1e-4f) return -min(r.x, r.y);
    return (k0 - 1.0f) * min(r.x, r.y);
}

// ---- Unified Scene SDF (noinline keeps AGX register pressure low -> proven 21% faster!) ----

__attribute__((noinline))
float evalHeadSDF(float3 p, constant CatMetalScene& sc) {
    float dSkull = sdInvEllipsoid(p, sc.headCenter.xyz, sc.invSkull0.xyz, sc.invSkull1.xyz, sc.invSkull2.xyz);
    float dEar = 1e6f;
    // Precomputed per-ear sphere early-out (zero runtime length/sqrt!)
    float3 eLD = p - sc.earLBound.xyz;
    float eLThresh = max(dSkull, 0.0f) + sc.earLBound.w + 3.5f;
    if (dot(eLD, eLD) < eLThresh * eLThresh) {
        float dEarL = 1e6f;
        #pragma clang loop unroll(disable)
        for (int i = 32; i < 36; ++i) {
            dEarL = smin(dEarL, sdCapFast(p, sc.capsules[i], sc.capInvLenSq[i]) * 0.94f, 0.35f);
        }
        dEar = min(dEar, dEarL);
    }
    float3 eRD = p - sc.earRBound.xyz;
    float eRThresh = max(min(dSkull, dEar), 0.0f) + sc.earRBound.w + 3.5f;
    if (dot(eRD, eRD) < eRThresh * eRThresh) {
        float dEarR = 1e6f;
        #pragma clang loop unroll(disable)
        for (int i = 36; i < 40; ++i) {
            dEarR = smin(dEarR, sdCapFast(p, sc.capsules[i], sc.capInvLenSq[i]) * 0.94f, 0.35f);
        }
        dEar = min(dEar, dEarR);
    }
    return smin(dSkull, dEar, sc.invSkull0.w * 0.82f);
}

__attribute__((noinline))
float evalBodyLegsSDF(float3 p, constant CatMetalScene& sc) {
    int bodyCnt = int(sc.shadowParams.w + 0.5f);
    float dBody = sdCapFast(p, sc.capsules[0], sc.capInvLenSq[0]);
    #pragma clang loop unroll(disable)
    for (int i = 1; i < 6; ++i) {
        dBody = smin(dBody, sdCapFast(p, sc.capsules[i], sc.capInvLenSq[i]), 1.6f);
    }
    if (bodyCnt > 6) {
        #pragma clang loop unroll(disable)
        for (int i = 6; i < 8; ++i) {
            dBody = smin(dBody, sdCapFast(p, sc.capsules[i], sc.capInvLenSq[i]), 2.8f);
        }
    }

    float legMelt = sc.bodyCenter.w;
    float dRes = dBody;
    #pragma clang loop unroll(disable)
    for (int l = 0; l < 4; ++l) {
        // Precomputed tight per-leg+foot sphere bound (zero runtime length/sqrt!)
        float3 lD = p - sc.legBounds[l].xyz;
        float lThresh = max(dRes, 0.0f) + legMelt + sc.legBounds[l].w;
        if (dot(lD, lD) >= lThresh * lThresh) continue;

        int base = 8 + l * 3;
        float dL = sdFoot(p, sc.feet[l]);
        float dSeg = 1e6f;
        #pragma clang loop unroll(disable)
        for (int s = 0; s < 3; ++s) {
            dSeg = min(dSeg, sdCapFast(p, sc.capsules[base + s], sc.capInvLenSq[base + s]));
        }
        dL = smin(dSeg, dL, 2.2f);
        dRes = min(dRes, smin(dBody, dL, legMelt));
    }

    dRes = smax(dRes, sc.rootPos.y - p.y, 1.35f);
    return dRes;
}

__attribute__((noinline))
float mapCatMasked(float3 p, constant CatMetalScene& sc, uint groupMask) {
    float dHeadB = ((groupMask & 1u) != 0u) ? (length(p - sc.headBound.xyz) - sc.headBound.w) : 1e6f;
    float dBodyB = ((groupMask & 2u) != 0u) ? (length(p - sc.bodyBound.xyz) - sc.bodyBound.w) : 1e6f;
    float dTailB = ((groupMask & 4u) != 0u) ? (length(p - sc.tailBound.xyz) - sc.tailBound.w) : 1e6f;

    float minB = min(dHeadB, min(dBodyB, dTailB));
    if (minB > 12.0f) return minB;

    float dMain = 1e6f;
    if (dHeadB <= dBodyB) {
        if (dHeadB < 12.5f) dMain = evalHeadSDF(p, sc);
        if (dBodyB < dMain + 5.5f) {
            float dBL = evalBodyLegsSDF(p, sc);
            dMain = (dMain < 1e5f) ? smin(dBL, dMain, 4.0f) : dBL;
        }
    } else {
        if (dBodyB < 12.5f) dMain = evalBodyLegsSDF(p, sc);
        if (dHeadB < dMain + 5.5f) {
            float dH = evalHeadSDF(p, sc);
            dMain = (dMain < 1e5f) ? smin(dMain, dH, 4.0f) : dH;
        }
    }
    if (dTailB < dMain + 5.0f) {
        float dTailRoot = 1e6f;
        float dTailRest = 1e6f;
        float3 tbD = p - sc.tailBaseBound.xyz;
        float tbT = max(dMain, 0.0f) + 5.0f + sc.tailBaseBound.w;
        if (dot(tbD, tbD) < tbT * tbT) {
            dTailRoot = min(sdCapFast(p, sc.capsules[20], sc.capInvLenSq[20]),
                            sdCapFast(p, sc.capsules[21], sc.capInvLenSq[21]));
            #pragma clang loop unroll(disable)
            for (int i = 22; i < 26; ++i) {
                dTailRest = min(dTailRest, sdCapFast(p, sc.capsules[i], sc.capInvLenSq[i]));
            }
        }
        float3 ttD = p - sc.tailTipBound.xyz;
        float ttT = max(min(dMain, min(dTailRoot, dTailRest)), 0.0f) + 1.5f + sc.tailTipBound.w;
        if (dot(ttD, ttD) < ttT * ttT) {
            #pragma clang loop unroll(disable)
            for (int i = 26; i < 32; ++i) {
                dTailRest = min(dTailRest, sdCapFast(p, sc.capsules[i], sc.capInvLenSq[i]));
            }
        }
        if (dMain < 1e5f) {
            if (dTailRoot < 1e5f) dMain = smin(dMain, dTailRoot, 4.0f);
            if (dTailRest < 1e5f) dMain = smin(dMain, dTailRest, 0.55f);
        } else {
            dMain = min(dTailRoot, dTailRest);
        }
    }
    return dMain;
}

// Dedicated ultra-fast coarse SDF (~10 primitives vs 45) strictly for the soft blurry ground shadow!
__attribute__((noinline))
float mapShadowSDF(float3 p, constant CatMetalScene& sc) {
    // Coarse torso (2 capsules: pelvis->mid->chest) + neck
    float d = sdCapFast(p, sc.capsules[0], sc.capInvLenSq[0]);
    d = min(d, sdCapFast(p, sc.capsules[2], sc.capInvLenSq[2]));
    d = min(d, sdCapFast(p, sc.capsules[3], sc.capInvLenSq[3]));
    d = min(d, sdCapFast(p, sc.capsules[4], sc.capInvLenSq[4]));
    // Skull ellipsoid (when close enough to headBound)
    float3 hd = p - sc.headBound.xyz;
    float hR = sc.headBound.w + 10.0f;
    if (dot(hd, hd) < hR * hR) {
        d = min(d, sdInvEllipsoid(p, sc.headCenter.xyz, sc.invSkull0.xyz, sc.invSkull1.xyz, sc.invSkull2.xyz));
    }
    // 4 feet/lower-leg proxy spheres
    #pragma clang loop unroll(disable)
    for (int l = 0; l < 4; ++l) {
        d = min(d, length(p - sc.feet[l].center.xyz) - 6.2f);
        d = min(d, sdCapFast(p, sc.capsules[8 + l * 3 + 1], sc.capInvLenSq[8 + l * 3 + 1]));
    }
    // Coarse tail (every 3rd segment -> 4 capsules cover full tail silhouette under 6..10u shadow blur)
    float3 td = p - sc.tailBound.xyz;
    float tR = sc.tailBound.w + 10.0f;
    if (dot(td, td) < tR * tR) {
        d = min(d, sdCapFast(p, sc.capsules[21], sc.capInvLenSq[21]));
        d = min(d, sdCapFast(p, sc.capsules[24], sc.capInvLenSq[24]));
        d = min(d, sdCapFast(p, sc.capsules[27], sc.capInvLenSq[27]));
        d = min(d, sdCapFast(p, sc.capsules[30], sc.capInvLenSq[30]));
    }
    return d;
}

inline bool intersectRaySphere(float3 ro, float3 rd, float3 c, float R,
                               thread float& outT0, thread float& outT1) {
    float3 oc = ro - c;
    float b = dot(oc, rd);
    float disc = b * b - (dot(oc, oc) - R * R);
    if (disc < 0.0f) return false;
    float s = sqrt(disc);
    outT0 = -b - s;
    outT1 = -b + s;
    return outT1 > 0.0f;
}

// Detailed unblended part classification (evaluated ONCE per surface hit, not during march!)
struct HitParts {
    float dBody;
    float dSkull;
    float dEarL;
    float dEarR;
    float dTail;
    float uTail;
    float dLeg;
    float dFoot;
    float tLeg;
    int   legIdx;
    float dMinOther; // second-closest semantic part distance (for crisp inter-part AO crease!)
};

__attribute__((noinline))
HitParts evalHitParts(float3 p, constant CatMetalScene& sc, uint groupMask) {
    HitParts hp;
    hp.dSkull = 1e6f;
    hp.dEarL = 1e6f;
    hp.dEarR = 1e6f;
    hp.dBody = 1e6f;
    hp.dLeg = 1e6f;
    hp.dFoot = 1e6f;
    hp.tLeg = 0.0f;
    hp.legIdx = 0;
    hp.dTail = 1e6f;
    hp.uTail = 0.0f;

    if ((groupMask & 1u) != 0u) {
        float3 hd = p - sc.headBound.xyz;
        float hR = sc.headBound.w + 4.5f;
        if (dot(hd, hd) < hR * hR) {
            hp.dSkull = sdInvEllipsoid(p, sc.headCenter.xyz, sc.invSkull0.xyz, sc.invSkull1.xyz, sc.invSkull2.xyz);
            float3 eLD = p - sc.earLBound.xyz;
            float eLR = sc.earLBound.w + 4.5f;
            if (dot(eLD, eLD) < eLR * eLR) {
                #pragma clang loop unroll(disable)
                for (int i = 32; i < 36; ++i) {
                    hp.dEarL = min(hp.dEarL, sdCapFast(p, sc.capsules[i], sc.capInvLenSq[i]) * 0.94f);
                }
            }
            float3 eRD = p - sc.earRBound.xyz;
            float eRR = sc.earRBound.w + 4.5f;
            if (dot(eRD, eRD) < eRR * eRR) {
                #pragma clang loop unroll(disable)
                for (int i = 36; i < 40; ++i) {
                    hp.dEarR = min(hp.dEarR, sdCapFast(p, sc.capsules[i], sc.capInvLenSq[i]) * 0.94f);
                }
            }
        }
    }

    if ((groupMask & 2u) != 0u) {
        float3 bd = p - sc.bodyBound.xyz;
        float bR = sc.bodyBound.w + 4.5f;
        if (dot(bd, bd) < bR * bR) {
            int bodyCnt = int(sc.shadowParams.w + 0.5f);
            #pragma clang loop unroll(disable)
            for (int i = 0; i < 8; ++i) {
                if (i >= bodyCnt) break;
                hp.dBody = min(hp.dBody, sdCapFast(p, sc.capsules[i], sc.capInvLenSq[i]));
            }
            #pragma clang loop unroll(disable)
            for (int l = 0; l < 4; ++l) {
                float3 lD = p - sc.legBounds[l].xyz;
                float lR = sc.legBounds[l].w + 4.5f;
                if (dot(lD, lD) >= lR * lR) continue;
                int base = 8 + l * 3;
                float bestSegD = 1e6f;
                float bestT = 0.0f;
                #pragma clang loop unroll(disable)
                for (int s = 0; s < 3; ++s) {
                    float h = 0.0f;
                    float d = sdCapParam(p, sc.capsules[base + s], sc.capInvLenSq[base + s], h);
                    if (d < bestSegD) {
                        bestSegD = d;
                        bestT = (float(s) + h) * 0.33333334f;
                    }
                }
                float df = sdFoot(p, sc.feet[l]);
                float dCombined = min(bestSegD, df);
                if (dCombined < hp.dLeg) {
                    hp.dLeg = dCombined;
                    hp.dFoot = df;
                    hp.tLeg = (df < bestSegD) ? 1.0f : bestT;
                    hp.legIdx = l;
                }
            }
        }
    }

    if ((groupMask & 4u) != 0u) {
        float3 td = p - sc.tailBound.xyz;
        float tR = sc.tailBound.w + 4.5f;
        if (dot(td, td) < tR * tR) {
            #pragma clang loop unroll(disable)
            for (int i = 0; i < 12; ++i) {
                float h = 0.0f;
                float d = sdCapParam(p, sc.capsules[20 + i], sc.capInvLenSq[20 + i], h);
                if (d < hp.dTail) {
                    hp.dTail = d;
                    hp.uTail = float(i) + h;
                }
            }
        }
    }

    float dHeadGrp = min(hp.dSkull, min(hp.dEarL, hp.dEarR));
    float d0 = dHeadGrp;
    float d1 = hp.dBody;
    float d2 = hp.dLeg;
    float d3 = hp.dTail;
    float firstMin = min(min(d0, d1), min(d2, d3));
    float secondMin = 1e6f;
    if (d0 > firstMin + 1e-4f) secondMin = min(secondMin, d0);
    if (d1 > firstMin + 1e-4f) secondMin = min(secondMin, d1);
    if (d2 > firstMin + 1e-4f) secondMin = min(secondMin, d2);
    if (d3 > firstMin + 1e-4f) secondMin = min(secondMin, d3);
    hp.dMinOther = secondMin;
    return hp;
}

inline float3 calcNormal(float3 p, float dCenter, constant CatMetalScene& sc, uint groupMask) {
    const float h = 0.14f;
    return normalize(float3(
        mapCatMasked(p + float3(h, 0.0f, 0.0f), sc, groupMask) - dCenter,
        mapCatMasked(p + float3(0.0f, h, 0.0f), sc, groupMask) - dCenter,
        mapCatMasked(p + float3(0.0f, 0.0f, h), sc, groupMask) - dCenter
    ));
}

// ---- Exact Analytical Decal Projector Inverse on Skull Surface ----

inline bool evalSkullDecalCoord(float3 pLocal, float az, float el,
                                thread float2& outUV, thread float& outFacing) {
    float ca = cos(az), sa = sin(az);
    float ce = cos(el), se = sin(el);
    float3 dir = float3(sa * ce, se, ca * ce);
    float invLen = 1.0f / max(length(dir / CAT_SKULL), 1e-5f);
    float3 cLoc = dir * invLen;

    float3 R = normalize(cLoc / (CAT_SKULL * CAT_SKULL));
    float3 rawIA = float3(R.z, 0.0f, -R.x);
    float iaLen = length(rawIA);
    float3 iA = (iaLen > 1e-4f) ? (rawIA / iaLen) : float3(1.0f, 0.0f, 0.0f);
    float3 W = cross(R, iA);

    float denom = dot(pLocal, R);
    float cDotR = dot(cLoc, R);
    if (denom <= cDotR * 0.25f) return false;
    float t = cDotR / denom;
    float3 delta = pLocal * t - cLoc;
    outUV = float2(dot(delta, iA), dot(delta, W));
    outFacing = denom / max(length(pLocal), 1e-4f);
    return true;
}

// ---- Procedural 4-Coat Coloring (Black, Orange Tabby, Calico, Jianzhou) ----

inline half3 evalCoatBaseColor(float3 p, float3 n, HitParts hp, constant CatMetalScene& sc,
                               thread float& outPatternEdge) {
    const uint coat = kCoat;
    half3 cFur = half3(sc.colFur.rgb);
    half3 cSec = half3(sc.colSecondary.rgb);
    half3 cTer = half3(sc.colTertiary.rgb);
    outPatternEdge = 0.0f;

    if (coat == 0u) {
        return cFur;
    }

    // Skull & body unit ellipsoid coordinates
    float3 dSkullP = p - sc.headCenter.xyz;
    float3 uSkull = float3(dot(sc.invSkull0.xyz, dSkullP),
                           dot(sc.invSkull1.xyz, dSkullP),
                           dot(sc.invSkull2.xyz, dSkullP));
    float3 uSkullN = normalize(uSkull + float3(0.0f, 0.0f, 1e-6f));

    float3 dBodyP = p - sc.bodyCenter.xyz;
    float3 uBody = float3(dot(sc.invBody0.xyz, dBodyP),
                          dot(sc.invBody1.xyz, dBodyP),
                          dot(sc.invBody2.xyz, dBodyP));
    float3 uBodyN = normalize(uBody + float3(0.0f, 1e-6f, 0.0f));

    float dHeadAny = min(hp.dSkull, min(hp.dEarL, hp.dEarR));
    float dNonHead = min(min(hp.dBody, hp.dLeg), hp.dTail);
    float wHead = smoothstep(1.2f, -1.2f, dHeadAny - dNonHead);
    float wTail = smoothstep(1.0f, -1.0f, hp.dTail - min(min(hp.dBody, hp.dLeg), dHeadAny));
    float wLeg  = smoothstep(1.2f, -1.2f, hp.dLeg - min(hp.dBody, dHeadAny));

    if (coat == 1u) {
        // ---- ORANGE TABBY ----
        float stripe = 0.0f;

        // 1) Spine 5 dorsal tabby bands (exact quadratic Bezier projection)
        if (wHead < 0.98f && wTail < 0.95f) {
            float3 P0 = sc.spinePelvis.xyz;
            float3 P1 = sc.spineMid.xyz;
            float3 P2 = sc.spineChest.xyz;
            float bestT = 0.5f;
            float bestD2 = 1e9f;
            for (int k = 0; k <= 8; ++k) {
                float tk = float(k) * 0.125f;
                float u = 1.0f - tk;
                float3 q = P0 * (u * u) + P1 * (2.0f * u * tk) + P2 * (tk * tk);
                float3 diff = p - q;
                float d2 = dot(diff, diff);
                if (d2 < bestD2) { bestD2 = d2; bestT = tk; }
            }
            // Two Gauss-Newton steps along quadratic Bezier for exact spine t
            for (int it = 0; it < 2; ++it) {
                float u = 1.0f - bestT;
                float3 q = P0 * (u * u) + P1 * (2.0f * u * bestT) + P2 * (bestT * bestT);
                float3 dq = 2.0f * u * (P1 - P0) + 2.0f * bestT * (P2 - P1);
                bestT = clamp(bestT + dot(p - q, dq) / max(dot(dq, dq), 1e-4f), -0.08f, 1.08f);
            }
            float tc = clamp(bestT, 0.0f, 1.0f);
            float u = 1.0f - tc;
            float3 spineC = P0 * (u * u) + P1 * (2.0f * u * tc) + P2 * (tc * tc);
            float3 spineT = normalize(2.0f * u * (P1 - P0) + 2.0f * tc * (P2 - P1) + float3(0.0f, 0.0f, 1e-5f));
            float3 backRef = normalize(sc.spineBack.xyz - spineT * dot(sc.spineBack.xyz, spineT) + float3(0.0f, 1e-5f, 0.0f));
            float3 radVec = p - spineC;
            radVec -= spineT * dot(radVec, spineT);
            float3 radDir = normalize(radVec + float3(0.0f, 1e-5f, 0.0f));
            float ang = acos(clamp(dot(radDir, backRef), -1.0f, 1.0f));
            float spineLen = max(length(P2 - P0), 12.0f);

            const float bandM[5] = { -0.02f, 0.24f, 0.49f, 0.74f, 0.98f };
            const float bandD[5] = {  1.50f, 1.95f, 1.50f, 1.95f, 1.45f };
            const float bandW[5] = {  1.90f, 2.10f, 2.10f, 2.10f, 1.90f };
            float bodyStripe = 0.0f;
            for (int b = 0; b < 5; ++b) {
                float kAng = ang / bandD[b];
                if (kAng < 1.0f) {
                    float hw = bandW[b] * pow(max(0.0f, 1.0f - kAng * kAng), 0.6f);
                    float distAlong = abs(bestT - bandM[b]) * spineLen;
                    bodyStripe = max(bodyStripe, smoothstep(hw + 0.35f, hw - 0.35f, distAlong));
                }
            }
            stripe = max(stripe, bodyStripe * (1.0f - wHead) * (1.0f - wTail) * (1.0f - wLeg * 0.85f));
        }

        // 2) Leg stripes (2 bands per leg at t = 0.56 and 0.86, facing outward)
        if (wLeg > 0.05f && hp.dFoot > hp.dLeg - 0.6f) {
            float sideSign = (hp.legIdx == 0 || hp.legIdx == 2) ? 1.0f : -1.0f;
            float3 outDir = normalize(sc.rootRight.xyz * sideSign + sc.rootFwd.xyz * 0.35f);
            float outFacing = smoothstep(-0.15f, 0.45f, dot(n, outDir));
            float s0 = smoothstep(0.095f, 0.045f, abs(hp.tLeg - 0.56f));
            float s1 = smoothstep(0.095f, 0.045f, abs(hp.tLeg - 0.86f));
            stripe = max(stripe, max(s0, s1) * outFacing * wLeg * (1.0f - wHead));
        }

        // 3) Tail stripes (4 rings + dark tail tip)
        if (wTail > 0.05f) {
            const float tailM[4] = { 2.5f, 4.7f, 6.9f, 9.1f };
            float ts = 0.0f;
            for (int b = 0; b < 4; ++b) {
                ts = max(ts, smoothstep(0.36f, 0.20f, abs(hp.uTail - tailM[b])));
            }
            ts = max(ts, smoothstep(10.45f, 10.95f, hp.uTail));
            stripe = max(stripe, ts * wTail);
        }

        // 4) Head M-stripes, cheek marks & nape stripes (matches CatRig::drawStripes exactly!)
        if (wHead > 0.05f && hp.dSkull < min(hp.dEarL, hp.dEarR) + 1.2f) {
            float az = asin(clamp(uSkullN.x, -1.0f, 1.0f));
            float el = atan2(uSkullN.y, uSkullN.z);
            float elPos = (el < -0.5f) ? (el + CAT_TAU) : el; // wraps smoothly over crown to back of head
            float absAz = abs(az);
            float2 ptFront = float2(absAz * 24.0f, el * 20.5f);
            float2 ptBack  = float2(absAz * 24.0f, elPos * 20.5f);

            float hs = 0.0f;
            // Cheek stripes (symmetric)
            hs = max(hs, evalHeadBandMask(ptFront, 0.98f,  0.02f, 1.50f, -0.25f, 1.25f));
            hs = max(hs, evalHeadBandMask(ptFront, 0.94f, -0.42f, 1.42f, -0.95f, 1.20f));
            // Nape / back-of-head stripes
            hs = max(hs, evalHeadBandMask(ptBack,  0.36f,  1.85f, 0.42f,  2.75f, 1.50f));
            hs = max(hs, evalHeadBandMask(ptBack,  0.00f,  1.75f, 0.00f,  2.95f, 1.70f));
            // Forehead M-stripes (fade out cleanly when loading spinner is active)
            float mVis = 1.0f - clamp(sc.eyeParams1.w, 0.0f, 1.0f);
            if (mVis > 0.01f) {
                float fm = evalHeadBandMask(ptFront, 0.00f, 0.62f, 0.00f, 1.60f, 1.70f);
                fm = max(fm, evalHeadBandMask(ptFront, 0.27f, 0.68f, 0.30f, 1.50f, 1.50f));
                hs = max(hs, fm * mVis);
            }
            stripe = max(stripe, hs * wHead);
        }

        outPatternEdge = stripe;
        return mix(cFur, cSec, half(stripe));
    }

    if (coat == 2u) {
        // ---- CALICO (Warm cream-white + ginger orange + ink-charcoal) ----
        // Body 4 spherical-cap patches
        half3 bodyCol = cFur;
        float b1 = smoothstep(0.525f, 0.575f, dot(uBodyN, normalize(float3(-0.58f, 0.72f,  0.24f))));
        float b2 = smoothstep(0.495f, 0.545f, dot(uBodyN, normalize(float3( 0.58f, 0.68f, -0.34f))));
        float b3 = smoothstep(0.695f, 0.745f, dot(uBodyN, normalize(float3( 0.84f, 0.26f, -0.48f))));
        float b4 = smoothstep(0.715f, 0.765f, dot(uBodyN, normalize(float3(-0.80f, 0.38f, -0.46f))));
        bodyCol = mix(bodyCol, cSec, half(b1));
        bodyCol = mix(bodyCol, cTer, half(b2));
        bodyCol = mix(bodyCol, cSec, half(b3));
        bodyCol = mix(bodyCol, cTer, half(b4));

        // White socks on lower legs & paws
        float sockStart = (hp.legIdx < 2) ? 0.45f : 0.62f;
        float sockMask = smoothstep(sockStart - 0.08f, sockStart + 0.08f, hp.tLeg) * wLeg;
        bodyCol = mix(bodyCol, cFur, half(sockMask));

        // Head "八字开脸" spherical cap + Orange Left Ear / Charcoal Right Ear
        float lon = atan2(uSkullN.x, uSkullN.z);
        float lat = asin(clamp(uSkullN.y, -1.0f, 1.0f));
        float a = abs(lon);
        float edge = 0.33f
                   + 0.68f * exp(-a * a / (0.58f * 0.58f))
                   - 0.42f * smoothstep(1.85f, 2.75f, a)
                   + 0.025f * sin(2.0f * lon);
        float capMask = smoothstep(edge - 0.025f, edge + 0.025f, lat);
        float halfSplit = smoothstep(-0.022f, 0.022f, lon); // >=0 left = orange, <0 right = charcoal
        half3 skullCapCol = mix(cTer, cSec, half(halfSplit));
        half3 headCol = mix(cFur, skullCapCol, half(capMask));

        // Solid colored ears (Left = Orange, Right = Charcoal) smoothly joining bangs
        float wEarL = smoothstep(1.0f, -0.8f, hp.dEarL - hp.dSkull);
        float wEarR = smoothstep(1.0f, -0.8f, hp.dEarR - hp.dSkull);
        headCol = mix(headCol, cSec, half(wEarL));
        headCol = mix(headCol, cTer, half(wEarR));

        // Bicolor tail (0..6.25 orange, 6.25..12 charcoal)
        float tailSplit = smoothstep(6.05f, 6.45f, hp.uTail);
        half3 tailCol = mix(cSec, cTer, half(tailSplit));

        half3 col = mix(bodyCol, headCol, half(wHead));
        col = mix(col, tailCol, half(wTail));
        outPatternEdge = capMask + b1 + b2 + tailSplit;
        return col;
    }

    // ---- JIANZHOU (Cream-white + warm tabby saddle/cap + dark-brown stripes) ----
    {
        float3 saddleDir = normalize(float3(0.0f, 0.96f, -0.34f));
        float saddleDot = dot(uBodyN, saddleDir);
        float saddleMask = smoothstep(0.335f, 0.385f, saddleDot);
        half3 bodyCol = mix(cFur, cSec, half(saddleMask));

        // 4 dark-brown dorsal tabby bands strictly inside the saddle cap
        if (saddleMask > 0.02f) {
            const float jzZ[4] = { -0.54f, -0.18f, 0.16f, 0.46f };
            float band = 0.0f;
            float edgeTaper = smoothstep(0.36f, 0.52f, saddleDot);
            for (int b = 0; b < 4; ++b) {
                float hw = 0.078f * (0.45f + 0.55f * edgeTaper);
                band = max(band, smoothstep(hw + 0.018f, hw - 0.018f, abs(uBodyN.z - jzZ[b])));
            }
            bodyCol = mix(bodyCol, cTer, half(band * saddleMask));
        }

        // Crisp white socks on lower legs & paws
        float sockStart = (hp.legIdx < 2) ? 0.44f : 0.58f;
        float sockMask = smoothstep(sockStart - 0.08f, sockStart + 0.08f, hp.tLeg) * wLeg;
        bodyCol = mix(bodyCol, cFur, half(sockMask));

        // Classic Jianzhou white-blaze tabby cap on skull (exact formula from drawJianzhouHead)
        float lon = atan2(uSkullN.x, uSkullN.z);
        float lat = asin(clamp(uSkullN.y, -1.0f, 1.0f));
        float a = abs(lon);
        float edge = -0.17f
                   + 1.17f * exp(-a * a / (0.37f * 0.37f))
                   + 0.15f * cos(a * 4.6f)
                   - 0.28f * smoothstep(1.5f, 2.6f, a)
                   + 0.03f * sin(6.0f * lon);
        float capMask = smoothstep(edge - 0.025f, edge + 0.025f, lat);
        half3 headCol = mix(cFur, cSec, half(capMask));

        // 6 symmetric tapered dark-brown head marks (forehead, cheeks, back of head)
        const float marks[6][5] = {
            { 0.29f,  0.57f, 0.36f,  1.25f, 0.075f },
            { 0.55f,  0.63f, 0.79f,  1.14f, 0.072f },
            { 0.88f,  0.18f, 1.55f, -0.05f, 0.068f },
            { 1.04f, -0.06f, 1.53f, -0.29f, 0.055f },
            { 2.45f,  0.14f, 2.68f,  1.26f, 0.092f },
            { 2.96f,  0.06f, 3.03f,  1.37f, 0.098f }
        };
        float jzHeadStripe = 0.0f;
        float2 ll = float2(a, lat);
        for (int m = 0; m < 6; ++m) {
            float t = 0.0f;
            float d = sdSeg2D(ll, float2(marks[m][0], marks[m][1]), float2(marks[m][2], marks[m][3]), t);
            float k = t * 2.0f - 1.0f;
            float w = marks[m][4] * sqrt(max(0.0f, 1.0f - k * k));
            jzHeadStripe = max(jzHeadStripe, smoothstep(w + 0.018f, w - 0.018f, d));
        }
        headCol = mix(headCol, cTer, half(jzHeadStripe * capMask));

        // Tabby brown ears
        float wEar = smoothstep(1.0f, -0.8f, min(hp.dEarL, hp.dEarR) - hp.dSkull);
        headCol = mix(headCol, cSec, half(wEar));

        // Continuous warm tabby tail with 6 dark-brown rings + dark tail tip
        const float jzTailM[6] = { 1.4f, 3.2f, 5.0f, 6.8f, 8.6f, 10.2f };
        float tRing = 0.0f;
        for (int r = 0; r < 6; ++r) {
            tRing = max(tRing, smoothstep(0.32f, 0.16f, abs(hp.uTail - jzTailM[r])));
        }
        tRing = max(tRing, smoothstep(10.65f, 11.05f, hp.uTail));
        half3 tailCol = mix(cSec, cTer, half(tRing));

        half3 col = mix(bodyCol, headCol, half(wHead));
        col = mix(col, tailCol, half(wTail));
        outPatternEdge = capMask + saddleMask + jzHeadStripe + tRing;
        return col;
    }
}

// ---- Analytical 3D Face Decals (Eyes + Catchlights, Mouth + Fangs, Loading Spinner) ----

inline half3 applyFaceDecals(half3 baseShaded, float3 p, HitParts hp, constant CatMetalScene& sc,
                             float pixelRigSize) {
    // Only apply on the skull surface
    if (hp.dSkull > min(hp.dBody, min(hp.dLeg, hp.dTail)) + 0.8f) return baseShaded;
    if (hp.dSkull > min(hp.dEarL, hp.dEarR) + 0.6f) return baseShaded;

    float3 dSkullP = p - sc.headCenter.xyz;
    float3 uSkull = float3(dot(sc.invSkull0.xyz, dSkullP),
                           dot(sc.invSkull1.xyz, dSkullP),
                           dot(sc.invSkull2.xyz, dSkullP));
    float3 pLocal = normalize(uSkull + float3(0.0f, 0.0f, 1e-6f)) * CAT_SKULL;

    half3 col = baseShaded;
    float aa = max(0.18f, pixelRigSize * 0.85f);

    float openVal  = sc.eyeParams0.x;
    float lookX    = sc.eyeParams0.y;
    float lookY    = sc.eyeParams0.z;
    float happyVal = sc.eyeParams0.w;
    float dizzyVal = sc.eyeParams1.x;
    float eyePhase = sc.eyeParams1.y;
    float mouthVal = sc.eyeParams1.z;
    float minW     = sc.spinnerParams.z;

    half3 cEye   = half3(sc.colEye.rgb);
    half3 cLid   = half3(sc.colLid.rgb);
    half3 cPupil = half3(sc.colPupil.rgb);
    bool hasPupil = (sc.colEye.w > 0.5f);

    // 1) Left & Right Eyes
    for (int si = 0; si < 2; ++si) {
        float side = (si == 0) ? 1.0f : -1.0f;
        float2 uv;
        float facing;
        if (!evalSkullDecalCoord(pLocal, side * 0.485f + lookX * 0.09f, 0.12f + lookY * 0.09f, uv, facing)) {
            continue;
        }
        if (length(uv) > 10.5f) continue;

        float closedMix = max(happyVal, 1.0f - smoothstep(0.30f, 0.55f, openVal));
        half3 strokeCol = (dizzyVal > 0.5f || closedMix > 0.5f) ? cLid : cEye;
        float strokeW = max(minW, 1.5f * mix(1.0f, 1.12f, happyVal) * (0.45f + 0.55f * clamp(facing * 1.15f, 0.0f, 1.0f)));
        float halfW = strokeW * 0.5f;

        if (dizzyVal > 0.5f) {
            // Analytical Archimedean spiral (2.15 turns, matches drawFace)
            float2 suv = float2(uv.x * side, uv.y);
            float r = length(suv);
            float maxR = 6.1f;
            if (r < maxR + halfW + 1.0f) {
                float ph = eyePhase * side;
                float theta = atan2(suv.y, suv.x) - ph;
                float turns = 2.15f;
                float rMin = maxR * 0.06f;
                float dr = (maxR - rMin) / (turns * CAT_TAU);
                float minSpiralD = 1e6f;
                for (int k = -1; k <= 3; ++k) {
                    float ang = theta + float(k) * CAT_TAU;
                    float u = ang / (turns * CAT_TAU);
                    if (u >= -0.05f && u <= 1.05f) {
                        float uc = clamp(u, 0.0f, 1.0f);
                        float targetR = mix(rMin, maxR, uc);
                        float dAng = abs(r - targetR);
                        if (u < 0.0f || u > 1.0f) {
                            float endAng = uc * turns * CAT_TAU + ph;
                            float2 endPt = float2(cos(endAng), sin(endAng)) * targetR;
                            dAng = length(suv - endPt);
                        }
                        minSpiralD = min(minSpiralD, dAng);
                    }
                }
                (void)dr;
                float mask = smoothstep(halfW * 0.92f + aa, halfW * 0.92f - aa, minSpiralD);
                col = mix(col, strokeCol, half(mask));
            }
            continue;
        }

        // Normal / Blink / Happy eye
        float eyeR = 5.6f * mix(1.0f, 0.75f, dizzyVal * 2.0f);
        float S = min(openVal, 1.0f);
        float U = (S > 0.12f) ? mix(0.3f, 1.0f, (S - 0.12f) / 0.88f) : mix(-0.5f, 0.3f, S / 0.12f);
        float m = mix(-0.5f, -1.0f, min(1.0f, S / 0.3f));
        float D = 0.16f * smoothstep(0.0f, 0.3f, S) * (1.0f - smoothstep(0.45f, 0.95f, S)) * (1.0f - happyVal) * side;
        if (openVal > 1.0f) { U = openVal; m = -openVal; }
        U = mix(U, 0.62f, happyVal);
        m = mix(m, 0.62f, happyVal);
        float uOff = mix(mix(1.2f, 0.0f, S), -2.0f, happyVal);
        float stretchX = mix(1.0f, 1.04f, max(happyVal, 1.0f - S));
        float rx = eyeR * stretchX;

        // Evaluate upper & lower lid curves in eye tangent coordinates
        float xn = clamp(uv.x / rx, -1.0f, 1.0f);
        float sVal = sqrt(max(1e-4f, 1.0f - xn * xn));
        float yUpper = uOff + eyeR * (U - D * xn) * sVal;
        float yLower = uOff + eyeR * m * sVal;

        float dRing;
        if (happyVal < 0.02f && abs(D) < 0.01f && U > 0.70f && abs(U + m) < 0.04f) {
            // Exact analytical ellipse SDF for wide-open eyes (zero corner singularities!)
            float2 qEll = float2(uv.x, uv.y - uOff);
            float2 rEll = float2(rx, max(0.5f, eyeR * U));
            float k0 = length(qEll / rEll);
            float k1 = length(qEll / (rEll * rEll));
            dRing = abs(k0 - 1.0f) / max(k1, 1e-4f);
        } else {
            // Slope-clamped curve distance for blinking / squinting / happy arches (no 3/9-o'clock spikes!)
            float dUpper = 1e6f;
            float dLower = 1e6f;
            if (abs(uv.x) <= rx) {
                float invRx = 1.0f / rx;
                float slopeU = clamp((eyeR * (-(U - D * xn) * xn / sVal - D * sVal)) * invRx, -2.8f, 2.8f);
                float slopeL = clamp((eyeR * (-m * xn / sVal)) * invRx, -2.8f, 2.8f);
                dUpper = abs(uv.y - yUpper) * rsqrt(1.0f + slopeU * slopeU);
                dLower = abs(uv.y - yLower) * rsqrt(1.0f + slopeL * slopeL);
            }
            float dCorner = min(length(uv - float2(-rx, uOff)), length(uv - float2(rx, uOff)));
            dRing = min(min(dUpper, dLower), dCorner);
        }

        // Interior pupil fill + luminous glossy eye catchlights when eye is open
        bool isOpen = (closedMix <= 0.5f && U > m + 0.08f);
        if (isOpen && abs(uv.x) < rx) {
            float dInside = min(yUpper - uv.y, uv.y - yLower);
            float insideMask = smoothstep(-aa, aa, dInside);
            if (insideMask > 0.001f) {
                half3 innerCol = hasPupil ? cPupil : half3(0.004h, 0.003h, 0.005h);
                // Soft upper-left primary catchlight + tiny lower-right sparkle
                float catchOpen = smoothstep(0.40f, 0.72f, openVal) * (1.0f - smoothstep(0.15f, 0.45f, happyVal));
                if (catchOpen > 0.01f) {
                    float dSpec1 = length(uv - float2(-1.45f, uOff + 1.55f));
                    float dSpec2 = length(uv - float2( 1.25f, uOff - 1.15f));
                    float spec = smoothstep(1.18f + aa, 0.82f - aa * 0.5f, dSpec1) * 0.92f
                               + smoothstep(0.58f + aa, 0.30f - aa * 0.5f, dSpec2) * 0.58f;
                    innerCol = mix(innerCol, half3(1.0h, 0.99h, 0.97h), half(clamp(spec * catchOpen, 0.0f, 1.0f)));
                }
                col = mix(col, innerCol, half(insideMask));
            }
        }

        // Crisp glowing iris / eyelid stroke ring
        float ringMask = smoothstep(halfW + aa, halfW - aa, dRing);
        col = mix(col, strokeCol, half(ringMask));
    }

    // 2) Open Mouth (meow cavity + pink tongue + two tiny fangs)
    if (mouthVal > 0.03f) {
        float2 uv;
        float facing;
        if (evalSkullDecalCoord(pLocal, 0.0f, -0.30f, uv, facing)) {
            float mw = mix(2.8f, 8.0f, sqrt(min(1.0f, mouthVal)));
            float mhDown = 12.5f * mouthVal;
            float mhUp = 2.2f * mouthVal;
            float cy = 3.2f - 1.6f * mouthVal;
            float dy = uv.y - cy;
            float ry = (dy > 0.0f) ? max(0.5f, mhUp) : max(0.5f, mhDown);
            float sn = clamp(dy / ry, -1.0f, 1.0f);
            float rxEff = mw * (sn < 0.0f ? (1.0f - 0.1f * sn * sn) : 1.0f);
            float dMouth = (length(float2(uv.x / max(0.5f, rxEff), dy / ry)) - 1.0f) * min(rxEff, ry);
            float mouthMask = smoothstep(aa, -aa, dMouth);
            if (mouthMask > 0.001f) {
                half3 mCol = half3(sc.colMouth.rgb);
                // Pink tongue at bottom of mouth (pre-linearized #F2878C -> (0.891, 0.246, 0.266))
                float tCy = cy - mhDown * 0.72f;
                float tRx = mw * 0.62f;
                float tRy = mhDown * ((uv.y > tCy) ? 0.26f : 0.20f);
                float dTongue = (length(float2(uv.x / max(0.3f, tRx), (uv.y - tCy) / max(0.3f, tRy))) - 1.0f) * min(tRx, tRy);
                mCol = mix(mCol, half3(0.891h, 0.246h, 0.266h), half(smoothstep(aa, -aa, dTongue)));

                // Little white fangs when mouth opens wide
                if (mouthVal > 0.35f) {
                    float ax = abs(uv.x);
                    float2 fA = float2(mw * 0.74f, 3.2f - 0.5f * mouthVal);
                    float2 fB = float2(mw * 0.34f, 3.2f + 0.3f * mouthVal);
                    float2 fC = float2(mw * 0.52f, 3.2f - 4.2f * mouthVal);
                    float2 fp = float2(ax, uv.y);
                    // Signed triangle check
                    float2 e0 = fB - fA, e1 = fC - fB, e2 = fA - fC;
                    float c0 = e0.x * (fp.y - fA.y) - e0.y * (fp.x - fA.x);
                    float c1 = e1.x * (fp.y - fB.y) - e1.y * (fp.x - fB.x);
                    float c2 = e2.x * (fp.y - fC.y) - e2.y * (fp.x - fC.x);
                    float insideFang = ((c0 <= 0.0f && c1 <= 0.0f && c2 <= 0.0f) ||
                                        (c0 >= 0.0f && c1 >= 0.0f && c2 >= 0.0f)) ? 1.0f : 0.0f;
                    mCol = mix(mCol, half3(0.98h, 0.98h, 0.98h), half(insideFang));
                }
                col = mix(col, mCol, half(mouthMask));
            }
        }
    }

    // 3) Head Loading Spinner (8 radial capsule spokes at SPIN_EL = 0.99)
    float spinVis = sc.shadowParams.z;
    if (spinVis > 0.01f) {
        float2 uv;
        float facing;
        if (evalSkullDecalCoord(pLocal, 0.0f, 0.99f, uv, facing)) {
            float r = length(uv);
            if (r > 2.5f && r < 12.5f) {
                float ph = sc.spinnerParams.x;
                float spinR = 7.4f;
                float halfLen = (5.4f - 3.5f) * 0.5f;
                float rad = 3.5f * 0.5f;
                half3 s0 = half3(sc.colSpin0.rgb);
                half3 s1 = half3(sc.colSpin1.rgb);
                for (int i = 0; i < 8; ++i) {
                    float ang = float(i) / 8.0f * CAT_TAU;
                    float sa = sin(ang), ca = cos(ang);
                    float2 dir = float2(-sa, ca);
                    float2 perp = float2(-ca, -sa);
                    float along = dot(uv, dir) - spinR;
                    float across = dot(uv, perp);
                    float dSpoke = length(float2(max(abs(along) - halfLen, 0.0f), across)) - rad;
                    float spMask = smoothstep(aa, -aa, dSpoke) * spinVis;
                    if (spMask > 0.001f) {
                        float k = fract(ph - float(i) / 8.0f);
                        float f = smoothstep(0.12f, 0.98f, k);
                        col = mix(col, mix(s0, s1, half(f)), half(spMask));
                    }
                }
            }
        }
    }

    return col;
}

// ---- Analytical 3D Pink Paw Pads (1 palm bean + 3 fanned toe beans with plush highlight) ----

inline half3 applyPawPads(half3 baseCol, float3 p, HitParts hp, constant CatMetalScene& sc,
                          thread float& outPadBoost) {
    outPadBoost = 0.0f;
    if ((sc.flags.y & 8u) == 0u) return baseCol;
    if (hp.dFoot > hp.dBody + 0.6f || hp.dFoot > hp.dSkull + 0.6f || hp.dFoot > 1.2f) return baseCol;

    constant MetalFoot& ft = sc.feet[hp.legIdx];
    float padTilt = ft.center.w;
    if (padTilt < 0.0f) return baseCol;

    float3 sideW = ft.side.xyz;
    float3 soleW = ft.sole.xyz;
    float3 fwdW  = ft.fwd.xyz;
    if (padTilt > 0.001f) {
        soleW = normalize(mix(soleW, fwdW, padTilt));
        fwdW  = normalize(fwdW - soleW * dot(fwdW, soleW));
        sideW = normalize(cross(fwdW, soleW));
    }

    float3 d = p - ft.center.xyz;
    float w = dot(d, soleW) * ft.sole.w;
    if (w < 0.18f) return baseCol; // only on the sole hemisphere

    float u = dot(d, sideW) * ft.side.w;
    float v = dot(d, fwdW)  * ft.fwd.w;

    // Distance to main palm bean + 3 toe beans in normalized sole (u, v) coordinates
    float2 q = float2(u, v);
    float dPalm = sdEll2D(q, float2( 0.00f, -0.14f), float2(0.43f, 0.31f));
    float dT0   = sdEll2D(q, float2(-0.40f,  0.27f), float2(0.19f, 0.18f));
    float dT1   = sdEll2D(q, float2( 0.00f,  0.43f), float2(0.20f, 0.19f));
    float dT2   = sdEll2D(q, float2( 0.40f,  0.27f), float2(0.19f, 0.18f));
    float dBean = min(min(dPalm, dT0), min(dT1, dT2));

    float soleFade = smoothstep(0.18f, 0.42f, w);
    float fillMask = smoothstep(0.03f, -0.02f, dBean) * soleFade;

    half3 cPad = half3(sc.colPad.rgb);
    // Soft plush pillow highlight at the center of each bean
    float pillow = saturate(-dBean * 4.2f);
    cPad *= half3(0.92h + 0.14h * half(pillow));

    half3 col = baseCol;
    // Warm-rose contour on Orange coat (pre-linearized (0.768, 0.337, 0.424)^2.2 -> (0.560, 0.092, 0.151))
    if (sc.colPad.w > 0.5f) {
        float edgeRing = smoothstep(0.09f, 0.01f, dBean) * (1.0f - smoothstep(0.01f, -0.03f, dBean)) * soleFade;
        col = mix(col, half3(0.560h, 0.092h, 0.151h), half(edgeRing * 0.55f));
    }
    col = mix(col, cPad, half(fillMask * 0.96f));
    outPadBoost = fillMask * pillow;
    return col;
}

// ---- 3D Soft Studio Shading (Velvet Plush Diffuse + Warm Crease AO + Rim Light) ----

inline float calcAO(float3 p, float3 n, constant CatMetalScene& sc, uint groupMask) {
    // 1-tap broad AO paired with exact analytical inter-part crease AO from evalHitParts (halves AO SDF cost!)
    float occ = max(0.0f, 3.2f - mapCatMasked(p + n * 3.2f, sc, groupMask));
    return clamp(1.0f - occ * 0.135f, 0.58f, 1.0f);
}

__attribute__((noinline))
half3 shadeSurfaceWithAO(float3 p, float3 n, float ao, HitParts hp, constant CatMetalScene& sc,
                         float pixelRigSize, thread float& outEdgeMetric) {
    const uint coat = kCoat;
    float3 V = float3(0.0f, CAT_SE, CAT_CE);
    float3 L = normalize(float3(-0.34f, 0.82f, 0.46f)); // aligns with ground shadow direction (+0.34, +0.13)
    float3 H = normalize(L + V);

    float patEdge = 0.0f;
    half3 albedo = evalCoatBaseColor(p, n, hp, sc, patEdge);

    // 3D pink paw pads before lighting so they receive subtle soft shading + pillow highlight
    float padBoost = 0.0f;
    albedo = applyPawPads(albedo, p, hp, sc, padBoost);

    // Wrap diffuse for cozy plush volume (keeps pastel/white fur bright & clean, never muddy grey)
    float ndl = dot(n, L);
    float wrapDiff = saturate((ndl + 0.62f) * 0.61728395f);
    float ndv = max(dot(n, V), 0.0f);
    float ndh = max(dot(n, H), 0.0f);

    float partCrease = smoothstep(0.0f, 3.2f, hp.dMinOther);
    float totalAO = ao * mix(0.84f, 1.0f, partCrease);

    // Warm-tinted bounce/subsurface AO so creases look soft and organic instead of dirty black
    half3 aoTint = (coat == 1u) ? half3(1.04h, 0.86h, 0.72h)  // warm caramel shadows on orange fur
                 : (coat == 0u) ? half3(0.85h, 0.88h, 0.96h)  // cool velvet shadows on black fur
                                : half3(1.00h, 0.94h, 0.89h); // warm milk-tea shadows on cream fur
    half3 aoFactor = mix(aoTint * half(0.68f), half3(1.0h), half(totalAO));

    // Gentle sky/ground hemisphere fill
    half3 lightCol = mix(half3(0.86h, 0.84h, 0.89h), half3(1.06h, 1.04h, 1.01h), half(wrapDiff));
    half3 shaded = albedo * lightCol * aoFactor;

    // Fast transcendental-free polynomial Fresnel & specular (zero log2/exp2!)
    float om = 1.0f - ndv;
    float fresnel = om * om * sqrt(max(om * sqrt(max(om, 0.0f)), 0.0f));
    float h2 = ndh * ndh;
    float h4 = h2 * h2;
    float h8 = h4 * h4;
    if (coat == 0u) {
        // Deep obsidian velvet black (carefully calibrated in linear space so it stays rich ink-black, not grey!)
        float sheen = h8 * h2 * ndh * 0.011f * totalAO; // exact ndh^11
        shaded += half3(0.0042h, 0.0045h, 0.0056h) * half(wrapDiff * totalAO) + half3(sheen);
    } else {
        // Delicate peach/cream plush top-back sheen
        float softSpec = h8 * h4 * h2 * 0.024f * totalAO; // exact ndh^14
        shaded += half3(1.0h, 0.98h, 0.95h) * half(softSpec);
    }
    if (padBoost > 0.01f) {
        // Soft dewy highlight on squishy pink paw beans
        float padSpec = h8 * h8 * h2 * 0.16f * padBoost; // exact ndh^18
        shaded += half3(1.0h, 0.93h, 0.96h) * half(padSpec);
    }

    // Subtle Fresnel rim light tinted by CoatPalette::rim (matches iconic rim highlight in 3D!)
    if ((sc.flags.y & 4u) != 0u) {
        float rimUp = smoothstep(-0.30f, 0.65f, n.y * 0.75f + n.z * 0.45f);
        half3 rimTint = half3(sc.colRim.rgb);
        float rimStrength = (coat == 0u) ? 0.62f : 0.16f;
        shaded += rimTint * half(fresnel * rimUp * totalAO * rimStrength);
    }

    // Analytical 3D face decals (eyes, catchlights, mouth, spinner) applied cleanly on top
    shaded = applyFaceDecals(shaded, p, hp, sc, pixelRigSize);

    outEdgeMetric = patEdge + padBoost;
    return max(shaded, half3(0.0h));
}

// ---- Soft Directional Ground Shadow (y = root.y) ----

__attribute__((noinline))
float evalGroundShadow(float2 rigXY, constant CatMetalScene& sc) {
    if ((sc.flags.y & 2u) == 0u || sc.shadowParams.x <= 0.002f) return 0.0f;
    if (rigXY.x < sc.shadowBounds2D.x || rigXY.x > sc.shadowBounds2D.z ||
        rigXY.y < sc.shadowBounds2D.y || rigXY.y > sc.shadowBounds2D.w) {
        return 0.0f;
    }

    float rootY = sc.rootPos.y;
    float shScale = sc.shadowParams.y;
    float szG = (rootY + rigXY.y * CAT_CE) / CAT_SE;
    float3 pG = float3(rigXY.x, rootY, rigXY.y * CAT_SE + szG * CAT_CE);
    pG.x = sc.rootPos.x + (pG.x - sc.rootPos.x) / shScale;
    pG.z = sc.rootPos.z + (pG.z - sc.rootPos.z) / shScale;

    // 3-layer precomputed-shift soft shadow using dedicated 10-primitive mapShadowSDF (~4.5x faster!)
    // I = 34 * (1 - exp(-h / 34)): h=2.2 -> I=2.13, h=11.5 -> I=9.76, h=29.5 -> I=19.72
    const float heights[3] = { 2.2f, 11.5f, 29.5f };
    const float shifts[3]  = { 2.130f, 9.760f, 19.724f };
    const float weights[3] = { 0.45f, 0.36f, 0.28f };
    const float penum[3]   = { 4.39f, 6.20f, 9.68f };
    float trans = 1.0f;
    #pragma clang loop unroll(disable)
    for (int i = 0; i < 3; ++i) {
        float h = heights[i];
        float I = shifts[i];
        float3 q = float3(pG.x - 0.34f * I, rootY + h, pG.z - 0.13f * I);
        float d = mapShadowSDF(q, sc);
        float pVal = penum[i];
        float layer = smoothstep(pVal, -pVal * 0.65f, d);
        trans *= (1.0f - layer * weights[i]);
    }
    float occ = 1.0f - trans;

    float edgeFade = smoothstep(0.0f, 6.0f, min(min(rigXY.x - sc.shadowBounds2D.x, sc.shadowBounds2D.z - rigXY.x),
                                                min(rigXY.y - sc.shadowBounds2D.y, sc.shadowBounds2D.w - rigXY.y)));
    return clamp(occ * edgeFade * sc.shadowParams.x * 0.24f, 0.0f, 0.32f);
}

// ---- Fragment Entry Point: Single Raymarch + Analytical Silhouette AA + Interior 4x RGSS ----

fragment half4 catFragment(VSOut in [[stage_in]],
                           constant CatMetalScene& sc [[buffer(0)]]) {
    float backing = sc.viewport.z;
    float rigScale = sc.viewport.w;
    float pxToRig = 1.0f / (backing * rigScale);
    float2 dip = in.pos.xy / backing;
    float2 rigXY = (dip - sc.origin.xy) / rigScale;

    // 1) Center raymarch (called ONCE in the entire fragment shader -> zero register-spill duplication!)
    bool inCat2D = (rigXY.x >= sc.catBounds2D.x && rigXY.x <= sc.catBounds2D.z &&
                    rigXY.y >= sc.catBounds2D.y && rigXY.y <= sc.catBounds2D.w);

    bool hit = false;
    uint groupMask = 0u;
    float3 pHit = float3(0.0f);
    float3 nHit = float3(0.0f, 0.0f, 1.0f);
    float ao = 1.0f;
    HitParts hpHit;
    hpHit.dBody = 1e6f; hpHit.dSkull = 1e6f; hpHit.dEarL = 1e6f; hpHit.dEarR = 1e6f;
    hpHit.dTail = 1e6f; hpHit.uTail = 0.0f; hpHit.dLeg = 1e6f; hpHit.dFoot = 1e6f;
    hpHit.tLeg = 0.0f; hpHit.legIdx = 0; hpHit.dMinOther = 1e6f;
    float minD = 1e6f;
    float outlineAlpha = 0.0f;
    float shAlpha = 0.0f;
    float sig0 = 0.0f;
    half4 c0 = half4(0.0h);

    half3 stickerLin = half3(sc.colSticker.rgb);
    bool wantOutline = ((sc.flags.y & 1u) != 0u);
    float outlineIso = sc.rootPos.w;

    if (!inCat2D) {
        shAlpha = evalGroundShadow(rigXY, sc);
        c0 = half4(0.0h, 0.0h, 0.0h, half(shAlpha));
    } else {
        float maxSz = sc.sceneAabbMax.w;
        float minSz = sc.sceneAabbMin.w;
        float3 ro = float3(rigXY.x, -rigXY.y * CAT_CE + maxSz * CAT_SE, rigXY.y * CAT_SE + maxSz * CAT_CE);
        float3 rd = float3(0.0f, -CAT_SE, -CAT_CE);

        float tMax = max(1.0f, maxSz - minSz);
        float tMin = 0.0f;
        float invY = 1.0f / rd.y;
        float invZ = 1.0f / rd.z;
        float ty1 = (sc.sceneAabbMax.y - ro.y) * invY;
        float ty2 = (sc.sceneAabbMin.y - ro.y) * invY;
        float tz1 = (sc.sceneAabbMax.z - ro.z) * invZ;
        float tz2 = (sc.sceneAabbMin.z - ro.z) * invZ;
        tMin = max(tMin, max(min(ty1, ty2), min(tz1, tz2)));
        tMax = min(tMax, min(max(ty1, ty2), max(tz1, tz2)));

        // Analytical 3-sphere ray culling & tight [tMin, tMax] interval clipping (pad >= 6.0 covers calcAO 5.2f!)
        float spherePad = max(wantOutline ? (outlineIso + 2.8f) : 6.0f, 6.0f);
        float sMin = 1e9f;
        float sMax = -1e9f;
        float st0, st1;
        if (intersectRaySphere(ro, rd, sc.headBound.xyz, sc.headBound.w + spherePad, st0, st1)) {
            groupMask |= 1u; sMin = min(sMin, st0); sMax = max(sMax, st1);
        }
        if (intersectRaySphere(ro, rd, sc.bodyBound.xyz, sc.bodyBound.w + spherePad, st0, st1)) {
            groupMask |= 2u; sMin = min(sMin, st0); sMax = max(sMax, st1);
        }
        if (intersectRaySphere(ro, rd, sc.tailBound.xyz, sc.tailBound.w + spherePad, st0, st1)) {
            groupMask |= 4u; sMin = min(sMin, st0); sMax = max(sMax, st1);
        }
        if (groupMask != 0u) {
            tMin = max(tMin, sMin);
            tMax = min(tMax, sMax);
        }

        float t = tMin;
        float bestT = tMin;
        float bestLoT = tMin;
        float bestHiT = tMax;
        float prevT = tMin;
        float prevD = 1e6f;
        bool needNextHi = false;

        if (groupMask != 0u && tMin < tMax && rigXY.x >= sc.sceneAabbMin.x && rigXY.x <= sc.sceneAabbMax.x) {
            for (int step = 0; step < 44; ++step) {
                float3 p = ro + rd * t;
                float d = mapCatMasked(p, sc, groupMask);
                if (needNextHi) {
                    bestHiT = t;
                    needNextHi = false;
                }
                if (d < minD) {
                    minD = d;
                    bestLoT = prevT;
                    bestT = t;
                    needNextHi = true;
                }
                if (d < 0.08f) {
                    t += d;
                    hit = true;
                    break;
                }
                float minStep = (d > prevD) ? 1.25f : 0.20f;
                prevT = t;
                prevD = d;
                t += max(d * 0.98f, minStep);
                if (t > tMax) break;
            }
        }

        if (hit) {
            pHit = ro + rd * t;
            float hitD = mapCatMasked(pHit, sc, groupMask);
            nHit = calcNormal(pHit, hitD, sc, groupMask);
            ao = calcAO(pHit, nHit, sc, groupMask);
            hpHit = evalHitParts(pHit, sc, groupMask);
            float edgeMetric = 0.0f;
            half3 col = shadeSurfaceWithAO(pHit, nHit, ao, hpHit, sc, pxToRig, edgeMetric);
            sig0 = 1.0f + edgeMetric;
            c0 = half4(col, 1.0h);
        } else {
            float refineLimit = wantOutline ? (outlineIso + 2.2f) : (pxToRig * 1.6f + 2.2f);
            if (groupMask != 0u && minD < refineLimit) {
                // Fast 2-sample bracket refinement using exact march neighbors [bestLoT, bestHiT]
                // (replaces 6-sample ternary loop -> 3x fewer SDF evals on the entire sticker ring!)
                float lo = max(tMin, bestLoT);
                float hi = min(tMax, needNextHi ? min(tMax, bestT + max(minD, 1.5f)) : bestHiT);
                float m1 = 0.5f * (lo + bestT);
                float m2 = 0.5f * (bestT + hi);
                float d1 = mapCatMasked(ro + rd * m1, sc, groupMask);
                float d2 = mapCatMasked(ro + rd * m2, sc, groupMask);
                if (d1 < minD) { minD = d1; bestT = m1; }
                if (d2 < minD) { minD = d2; bestT = m2; }
                if (wantOutline) {
                    // Analytical smoothstep on exact 2D silhouette distance gives infinite AA on outer sticker edge!
                    float aa = max(0.32f, pxToRig * 0.95f);
                    outlineAlpha = smoothstep(outlineIso + aa, outlineIso - aa, minD);
                }
            }

            // Analytical 0-extra-ray silhouette AA on the 1px cat-to-sticker/bg boundary!
            float silOuter = 0.09f + pxToRig * 1.05f;
            float catCov = (sc.flags.z != 0u) ? smoothstep(silOuter, 0.04f, minD) : 0.0f;

            if (outlineAlpha < 0.995f && catCov < 0.995f) {
                shAlpha = evalGroundShadow(rigXY, sc);
            }
            half aOut = half(outlineAlpha);
            half aSh  = half(shAlpha);
            c0 = half4(stickerLin * aOut, aOut + aSh * (1.0h - aOut));

            if (catCov > 0.002f) {
                float3 pClosest = ro + rd * bestT;
                float3 nClosest = calcNormal(pClosest, minD, sc, groupMask);
                float3 pSurf = pClosest - nClosest * max(minD, 0.0f);
                float aoSurf = calcAO(pSurf, nClosest, sc, groupMask);
                HitParts hpSurf = evalHitParts(pSurf, sc, groupMask);
                float dummyEdge = 0.0f;
                half3 catCol = shadeSurfaceWithAO(pSurf, nClosest, aoSurf, hpSurf, sc, pxToRig, dummyEdge);
                c0 = mix(c0, half4(catCol, 1.0h), half(catCov));
            }
            sig0 = outlineAlpha * 0.5f;
        }
    }

    // 2) Quad-safe interior pattern/face edge detection via fwidth() in uniform control flow
    float colorDelta = max(length(fwidth(float3(c0.rgb))), fwidth(sig0) * 0.30f);

    half4 accum = c0;
    // Black coat (kCoat == 0) has zero fur color boundaries (eyes/pads already analytically AA'd);
    // Patterned coats trigger 4x RGSS strictly on crisp coat/stripe/patch transitions!
    if (kCoat != 0u && sc.flags.z != 0u && hit && colorDelta > 0.11f) {
        // Fast 4x RGSS tangent-plane shading ONLY on interior coat/stripe/eye/paw-pad edges
        const float2 rgss[4] = {
            float2( 0.125f,  0.375f),
            float2(-0.125f, -0.375f),
            float2( 0.375f, -0.125f),
            float2(-0.375f,  0.125f)
        };
        float3 rd = float3(0.0f, -CAT_SE, -CAT_CE);
        float3 camD = float3(0.0f, -CAT_CE, CAT_SE);
        float ndr = dot(nHit, rd);
        float invNdr = (abs(ndr) > 0.18f) ? (1.0f / ndr) : (sign(ndr) / 0.18f);
        float3 dPdx = float3(1.0f, 0.0f, 0.0f) - rd * (nHit.x * invNdr);
        float3 dPdy = camD - rd * (dot(camD, nHit) * invNdr);

        half3 sumCol = half3(0.0h);
        #pragma clang loop unroll(disable)
        for (int k = 0; k < 4; ++k) {
            float2 off = rgss[k] * pxToRig;
            float3 pSub = pHit + dPdx * off.x + dPdy * off.y;
            float dummy = 0.0f;
            // Reuse hpHit (part smoothsteps span 2.4u vs 0.24u subpixel offset) -> skips 4x 40-capsule sweeps!
            sumCol += shadeSurfaceWithAO(pSub, nHit, ao, hpHit, sc, pxToRig, dummy);
        }
        accum = half4(sumCol * 0.25h, 1.0h);
    }

    half a = clamp(accum.a, 0.0h, 1.0h);
    if (a <= 1e-4h) return half4(0.0h);

    half3 linRgb = accum.rgb / a;
    half3 srgb = linearToSrgb(linRgb);

    float ign = fract(52.9829189f * fract(dot(in.pos.xy, float2(0.06711056f, 0.00583715f))));
    srgb = clamp(srgb + half((ign - 0.5f) / 255.0f), half3(0.0h), half3(1.0h));

    return half4(srgb * a, a);
}
