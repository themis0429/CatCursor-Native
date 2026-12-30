#pragma once

#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>
#import <simd/simd.h>

#define CGLTF_IMPLEMENTATION
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunused-function"
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#include "third_party/cgltf.h"
#pragma clang diagnostic pop

#include "../src/cat_controller.h"
#include "mac_system.h"

#include <algorithm>
#include <array>
#include <cctype>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <functional>
#include <string>
#include <unordered_map>
#include <vector>

namespace catmac {

struct GlbModelMeta {
    std::string id;           // unique model id (e.g. "shiba", "anya")
    std::string filePath;     // absolute path to .glb / .vrm / .gltf
    std::string nameZh;
    std::string nameEn;
    double scaleMul = 1.0;
    double yawOffsetDeg = 0.0;
    bool hasCustomYaw = false;
    bool outline = true;

    std::string displayName(bool en) const {
        if (en) return !nameEn.empty() ? nameEn : (!nameZh.empty() ? nameZh : id);
        return !nameZh.empty() ? nameZh : (!nameEn.empty() ? nameEn : id);
    }
};

// Pure Metal 3.2 3D glTF 2.0 / .glb / .vrm skeletal animation & rendering engine (macOS 27+ Apple Silicon).
// Uses single-header MIT cgltf, Apple TBDR memoryless 4x MSAA + Depth, GPU 4-bone vertex skinning,
// smooth quaternion cross-fade blending, procedural motion fallback for static models,
// and screen-space white sticker outline + soft ground shadow matching CatCursor's signature look.
class MacGlbEngine {
public:
    static constexpr double kFootAnchorY = 0.78; // feet sit at 78% from top of sprite box

    ~MacGlbEngine() { destroy(); }

    static std::string userModelsDir() {
        @autoreleasepool {
            NSArray<NSString*>* dirs = NSSearchPathForDirectoriesInDomains(
                NSApplicationSupportDirectory, NSUserDomainMask, YES);
            if (dirs && dirs.count > 0) {
                return std::string(dirs[0].UTF8String) + "/CatCursor/models";
            }
        }
        return getPortableDir() + "/models";
    }

    static std::vector<std::string> modelSearchDirs() {
        std::vector<std::string> dirs;
        dirs.push_back(userModelsDir());
        dirs.push_back(getPortableDir() + "/models");
        @autoreleasepool {
            NSString* resPath = [[NSBundle mainBundle] resourcePath];
            if (resPath && resPath.length > 0) {
                dirs.push_back(std::string(resPath.UTF8String) + "/models");
            }
        }
        std::string exe = getExePath();
        if (!exe.empty()) {
            std::string exeDir = exe.substr(0, exe.rfind('/'));
            dirs.push_back(exeDir + "/../Resources/models");
        }
        return dirs;
    }

    static bool isModelFile(NSString* name) {
        NSString* ext = name.pathExtension.lowercaseString;
        return [ext isEqualToString:@"glb"] ||
               [ext isEqualToString:@"vrm"] ||
               [ext isEqualToString:@"gltf"];
    }

    static std::vector<GlbModelMeta> discoverModels() {
        std::vector<GlbModelMeta> out;
        std::unordered_map<std::string, bool> seen;
        @autoreleasepool {
            NSFileManager* fm = [NSFileManager defaultManager];
            for (const auto& baseDir : modelSearchDirs()) {
                NSString* nsBase = [NSString stringWithUTF8String:baseDir.c_str()];
                BOOL isDir = NO;
                if (!nsBase || ![fm fileExistsAtPath:nsBase isDirectory:&isDir] || !isDir) continue;
                NSArray<NSString*>* entries = [fm contentsOfDirectoryAtPath:nsBase error:nil];
                if (!entries) continue;
                NSArray<NSString*>* sorted = [entries sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
                for (NSString* entry in sorted) {
                    if ([entry hasPrefix:@"."]) continue;
                    NSString* full = [nsBase stringByAppendingPathComponent:entry];
                    BOOL subIsDir = NO;
                    if (![fm fileExistsAtPath:full isDirectory:&subIsDir]) continue;

                    GlbModelMeta meta;
                    bool ok = false;
                    if (!subIsDir && isModelFile(entry)) {
                        NSString* stem = [entry stringByDeletingPathExtension];
                        meta.id = stem.UTF8String;
                        meta.filePath = full.UTF8String;
                        meta.nameZh = meta.id;
                        meta.nameEn = meta.id;
                        ok = true;
                    } else if (subIsDir) {
                        ok = parseModelFolder(full, entry, meta);
                    }
                    if (ok && !meta.id.empty() && !seen[meta.id]) {
                        seen[meta.id] = true;
                        out.push_back(std::move(meta));
                    }
                }
            }
        }
        return out;
    }

    bool initGpu(id<MTLDevice> device, id<MTLLibrary> library) {
        if (gpuReady_ && device_ == device) return true;
        releaseGpuPipelines();
        if (!device || !library) return false;
        device_ = device;

        @autoreleasepool {
            NSError* err = nil;
            id<MTLFunction> vs = [library newFunctionWithName:@"glbVertex"];
            id<MTLFunction> fs = [library newFunctionWithName:@"glbFragment"];
            id<MTLFunction> cvs = [library newFunctionWithName:@"glbCompVertex"];
            id<MTLFunction> cfs = [library newFunctionWithName:@"glbCompFragment"];
            if (!vs || !fs || !cvs || !cfs) return false;

            // Pass 1a: 4x MSAA Opaque / Mask pipeline
            MTLRenderPipelineDescriptor* p1 = [[MTLRenderPipelineDescriptor alloc] init];
            p1.vertexFunction = vs;
            p1.fragmentFunction = fs;
            p1.rasterSampleCount = 4;
            p1.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            p1.colorAttachments[0].blendingEnabled = NO;
            p1.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
            psoOpaque_ = [device_ newRenderPipelineStateWithDescriptor:p1 error:&err];
            if (!psoOpaque_) return false;

            // Pass 1b: 4x MSAA Premultiplied Alpha Blend pipeline (translucent hair/glass/eyes)
            p1.colorAttachments[0].blendingEnabled = YES;
            p1.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
            p1.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
            p1.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
            p1.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
            p1.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
            p1.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
            psoBlend_ = [device_ newRenderPipelineStateWithDescriptor:p1 error:&err];
            if (!psoBlend_) return false;

            // Pass 2: Fullscreen White Sticker Outline + Soft Ground Shadow composite
            MTLRenderPipelineDescriptor* p2 = [[MTLRenderPipelineDescriptor alloc] init];
            p2.vertexFunction = cvs;
            p2.fragmentFunction = cfs;
            p2.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            p2.colorAttachments[0].blendingEnabled = NO;
            psoComp_ = [device_ newRenderPipelineStateWithDescriptor:p2 error:&err];
            if (!psoComp_) return false;

            MTLDepthStencilDescriptor* ds = [[MTLDepthStencilDescriptor alloc] init];
            ds.depthCompareFunction = MTLCompareFunctionLessEqual;
            ds.depthWriteEnabled = YES;
            dsOpaque_ = [device_ newDepthStencilStateWithDescriptor:ds];
            ds.depthWriteEnabled = NO;
            dsBlend_ = [device_ newDepthStencilStateWithDescriptor:ds];

            MTLSamplerDescriptor* sWrap = [[MTLSamplerDescriptor alloc] init];
            sWrap.minFilter = MTLSamplerMinMagFilterLinear;
            sWrap.magFilter = MTLSamplerMinMagFilterLinear;
            sWrap.mipFilter = MTLSamplerMipFilterLinear;
            sWrap.sAddressMode = MTLSamplerAddressModeRepeat;
            sWrap.tAddressMode = MTLSamplerAddressModeRepeat;
            sWrap.maxAnisotropy = 4;
            samplerWrap_ = [device_ newSamplerStateWithDescriptor:sWrap];

            MTLSamplerDescriptor* sClamp = [[MTLSamplerDescriptor alloc] init];
            sClamp.minFilter = MTLSamplerMinMagFilterLinear;
            sClamp.magFilter = MTLSamplerMinMagFilterLinear;
            sClamp.mipFilter = MTLSamplerMipFilterNotMipmapped;
            sClamp.sAddressMode = MTLSamplerAddressModeClampToZero;
            sClamp.tAddressMode = MTLSamplerAddressModeClampToZero;
            samplerClamp_ = [device_ newSamplerStateWithDescriptor:sClamp];

            // 1x1 white fallback texture
            MTLTextureDescriptor* wtd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB
                                                                                           width:1 height:1 mipmapped:NO];
            wtd.usage = MTLTextureUsageShaderRead;
            wtd.storageMode = MTLStorageModeShared;
            whiteTex_ = [device_ newTextureWithDescriptor:wtd];
            uint32_t whitePx = 0xFFFFFFFFu;
            [whiteTex_ replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&whitePx bytesPerRow:4];

            rpdMesh_ = [MTLRenderPassDescriptor renderPassDescriptor];
            rpdMesh_.colorAttachments[0].loadAction = MTLLoadActionClear;
            rpdMesh_.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
            rpdMesh_.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 0.0);
            rpdMesh_.depthAttachment.loadAction = MTLLoadActionClear;
            rpdMesh_.depthAttachment.storeAction = MTLStoreActionDontCare;
            rpdMesh_.depthAttachment.clearDepth = 1.0;

            rpdComp_ = [MTLRenderPassDescriptor renderPassDescriptor];
            rpdComp_.colorAttachments[0].loadAction = MTLLoadActionClear;
            rpdComp_.colorAttachments[0].storeAction = MTLStoreActionStore;
            rpdComp_.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 0.0);

            gpuReady_ = (psoOpaque_ && psoBlend_ && psoComp_ && dsOpaque_ && dsBlend_ &&
                         samplerWrap_ && samplerClamp_ && whiteTex_);
            return gpuReady_;
        }
    }

    bool loadModel(const GlbModelMeta& meta, id<MTLCommandQueue> cmdQueue) {
        if (!gpuReady_ || !device_) return false;
        if (loaded_ && meta_.id == meta.id && meta_.filePath == meta.filePath) return true;
        unloadModel();

        cgltf_options opts{};
        cgltf_data* data = nullptr;
        cgltf_result res = cgltf_parse_file(&opts, meta.filePath.c_str(), &data);
        if (res != cgltf_result_success || !data) return false;
        res = cgltf_load_buffers(&opts, data, meta.filePath.c_str());
        if (res != cgltf_result_success) {
            cgltf_free(data);
            return false;
        }

        meta_ = meta;
        // Auto-detect VRM 0.x (faces -Z instead of glTF/VRM 1.0 +Z) unless user explicitly set yawOffsetDeg
        bool isVrm0 = false;
        for (cgltf_size i = 0; i < data->extensions_used_count; ++i) {
            if (data->extensions_used[i] && std::strcmp(data->extensions_used[i], "VRM") == 0) {
                isVrm0 = true;
                break;
            }
        }
        autoYawOffsetRad_ = (isVrm0 && !meta_.hasCustomYaw) ? 3.141592653589793 : (meta_.yawOffsetDeg * 0.017453292519943295);

        std::string baseDir;
        size_t sl = meta.filePath.rfind('/');
        if (sl != std::string::npos) baseDir = meta.filePath.substr(0, sl);

        // 1) Decode all images into GPU sRGB mipmapped MTLTextures
        textures_.resize(data->images_count, nil);
        for (cgltf_size i = 0; i < data->images_count; ++i) {
            textures_[i] = decodeImageToTexture(data->images[i], baseDir, cmdQueue);
        }

        // 2) Materials (PBR Metallic-Roughness + KHR_materials_pbrSpecularGlossiness + KHR_texture_transform)
        materials_.resize(data->materials_count);
        auto loadTexView = [&](const cgltf_texture_view& tv, Material& m) {
            if (tv.texture && tv.texture->image) {
                m.baseTexIdx = static_cast<int>(tv.texture->image - data->images);
            }
            m.baseTexCoord = static_cast<int>(tv.texcoord);
            if (tv.has_transform) {
                const auto& tr = tv.transform;
                if (tr.has_texcoord) m.baseTexCoord = static_cast<int>(tr.texcoord);
                float c = std::cos(tr.rotation);
                float s = std::sin(tr.rotation);
                m.uvXform0 = simd_make_float4(c * tr.scale[0],  s * tr.scale[1],
                                             -s * tr.scale[0],  c * tr.scale[1]);
                m.uvXform1 = simd_make_float4(tr.offset[0], tr.offset[1], 0.0f, 0.0f);
            }
        };
        for (cgltf_size i = 0; i < data->materials_count; ++i) {
            const cgltf_material& cm = data->materials[i];
            Material m{};
            if (cm.has_pbr_metallic_roughness) {
                const auto& pbr = cm.pbr_metallic_roughness;
                m.baseColor = simd_make_float4(pbr.base_color_factor[0], pbr.base_color_factor[1],
                                               pbr.base_color_factor[2], pbr.base_color_factor[3]);
                m.roughness = pbr.roughness_factor;
                m.metallic = pbr.metallic_factor;
                loadTexView(pbr.base_color_texture, m);
            } else if (cm.has_pbr_specular_glossiness) {
                const auto& sg = cm.pbr_specular_glossiness;
                m.baseColor = simd_make_float4(sg.diffuse_factor[0], sg.diffuse_factor[1],
                                               sg.diffuse_factor[2], sg.diffuse_factor[3]);
                m.roughness = std::clamp(1.0f - sg.glossiness_factor, 0.15f, 1.0f);
                m.metallic = 0.0f;
                loadTexView(sg.diffuse_texture, m);
            }
            m.emissive = simd_make_float3(cm.emissive_factor[0], cm.emissive_factor[1], cm.emissive_factor[2]);
            m.alphaCutoff = cm.alpha_cutoff;
            m.alphaMode = (cm.alpha_mode == cgltf_alpha_mode_mask) ? 1u
                        : (cm.alpha_mode == cgltf_alpha_mode_blend) ? 2u : 0u;
            m.unlit = cm.unlit ? 1u : 0u;
            m.doubleSided = cm.double_sided ? 1u : 0u;
            materials_[i] = m;
        }

        // 3) Scene Node hierarchy
        nodes_.resize(data->nodes_count);
        for (cgltf_size i = 0; i < data->nodes_count; ++i) {
            const cgltf_node& cn = data->nodes[i];
            Node& n = nodes_[i];
            n.parent = cn.parent ? static_cast<int>(cn.parent - data->nodes) : -1;
            n.hasMatrix = (cn.has_matrix != 0);
            if (n.hasMatrix) {
                std::memcpy(&n.baseMatrix, cn.matrix, sizeof(float) * 16);
            } else {
                if (cn.has_translation) n.baseT = simd_make_float3(cn.translation[0], cn.translation[1], cn.translation[2]);
                if (cn.has_rotation)    n.baseR = simd_quaternion(cn.rotation[0], cn.rotation[1], cn.rotation[2], cn.rotation[3]);
                if (cn.has_scale)       n.baseS = simd_make_float3(cn.scale[0], cn.scale[1], cn.scale[2]);
            }
            n.animT = n.baseT;
            n.animR = n.baseR;
            n.animS = n.baseS;
            n.worldMatrix = matrix_identity_float4x4;
        }

        // 4) Skins
        skins_.resize(data->skins_count);
        uint32_t runningJointOffset = 0;
        for (cgltf_size si = 0; si < data->skins_count; ++si) {
            const cgltf_skin& cs = data->skins[si];
            Skin sk;
            sk.jointOffset = runningJointOffset;
            sk.joints.resize(cs.joints_count);
            sk.invBind.resize(cs.joints_count, matrix_identity_float4x4);
            for (cgltf_size j = 0; j < cs.joints_count; ++j) {
                sk.joints[j] = cs.joints[j] ? static_cast<int>(cs.joints[j] - data->nodes) : -1;
                if (cs.inverse_bind_matrices && j < cs.inverse_bind_matrices->count) {
                    float m16[16]{};
                    cgltf_accessor_read_float(cs.inverse_bind_matrices, j, m16, 16);
                    std::memcpy(&sk.invBind[j], m16, sizeof(m16));
                }
            }
            runningJointOffset += static_cast<uint32_t>(cs.joints_count);
            skins_[si] = std::move(sk);
        }
        totalJointCount_ = std::max<uint32_t>(1u, runningJointOffset);
        jointMats_.assign(totalJointCount_, matrix_identity_float4x4);

        // 5) Meshes & Primitives attached to scene nodes
        std::vector<GlbVertex> allVerts;
        std::vector<uint32_t> allIndices;

        auto collectNodeMesh = [&](int nodeIdx) {
            const cgltf_node& cn = data->nodes[nodeIdx];
            if (!cn.mesh) return;
            int skinIdx = cn.skin ? static_cast<int>(cn.skin - data->skins) : -1;
            const cgltf_mesh& cm = *cn.mesh;
            for (cgltf_size pi = 0; pi < cm.primitives_count; ++pi) {
                const cgltf_primitive& pr = cm.primitives[pi];
                if (pr.type != cgltf_primitive_type_triangles) continue;

                const cgltf_accessor* accPos = nullptr;
                const cgltf_accessor* accNrm = nullptr;
                const cgltf_accessor* accUv0 = nullptr;
                const cgltf_accessor* accUv1 = nullptr;
                const cgltf_accessor* accCol = nullptr;
                const cgltf_accessor* accJnt = nullptr;
                const cgltf_accessor* accWgt = nullptr;
                for (cgltf_size ai = 0; ai < pr.attributes_count; ++ai) {
                    const cgltf_attribute& attr = pr.attributes[ai];
                    if (attr.type == cgltf_attribute_type_position) accPos = attr.data;
                    else if (attr.type == cgltf_attribute_type_normal) accNrm = attr.data;
                    else if (attr.type == cgltf_attribute_type_texcoord && attr.index == 0) accUv0 = attr.data;
                    else if (attr.type == cgltf_attribute_type_texcoord && attr.index == 1) accUv1 = attr.data;
                    else if (attr.type == cgltf_attribute_type_color && attr.index == 0) accCol = attr.data;
                    else if (attr.type == cgltf_attribute_type_joints && attr.index == 0) accJnt = attr.data;
                    else if (attr.type == cgltf_attribute_type_weights && attr.index == 0) accWgt = attr.data;
                }
                int matIdx = pr.material ? static_cast<int>(pr.material - data->materials) : -1;
                const cgltf_accessor* accUv = (matIdx >= 0 && materials_[matIdx].baseTexCoord == 1 && accUv1)
                                                  ? accUv1 : accUv0;
                if (!accPos || accPos->count == 0) continue;

                uint32_t baseVertex = static_cast<uint32_t>(allVerts.size());
                uint32_t vCount = static_cast<uint32_t>(accPos->count);
                allVerts.resize(baseVertex + vCount);

                uint32_t skinMaxJoint = (skinIdx >= 0) ? static_cast<uint32_t>(skins_[skinIdx].joints.size()) : 0u;
                for (uint32_t v = 0; v < vCount; ++v) {
                    GlbVertex gv{};
                    float p3[3]{0, 0, 0};
                    cgltf_accessor_read_float(accPos, v, p3, 3);
                    gv.pos = simd_make_float4(p3[0], p3[1], p3[2], 1.0f);

                    float n3[3]{0, 1, 0};
                    if (accNrm) cgltf_accessor_read_float(accNrm, v, n3, 3);
                    gv.normal = simd_make_float4(n3[0], n3[1], n3[2], 0.0f);

                    float uv2[2]{0, 0};
                    if (accUv) cgltf_accessor_read_float(accUv, v, uv2, 2);

                    uint32_t packedCol = 0xFFFFFFFFu;
                    if (accCol) {
                        float c4[4]{1, 1, 1, 1};
                        cgltf_size nComp = cgltf_num_components(accCol->type);
                        cgltf_accessor_read_float(accCol, v, c4, nComp);
                        auto toU8 = [](float x) -> uint32_t {
                            return static_cast<uint32_t>(std::lround(std::clamp(x, 0.0f, 1.0f) * 255.0f));
                        };
                        packedCol = toU8(c4[0]) | (toU8(c4[1]) << 8) | (toU8(c4[2]) << 16) | (toU8(c4[3]) << 24);
                    }
                    float colBits = 0.0f;
                    std::memcpy(&colBits, &packedCol, sizeof(float));
                    gv.uvColor = simd_make_float4(uv2[0], uv2[1], colBits, 0.0f);

                    if (skinIdx >= 0 && accJnt && accWgt && skinMaxJoint > 0) {
                        cgltf_uint j4[4]{0, 0, 0, 0};
                        float w4[4]{0, 0, 0, 0};
                        cgltf_accessor_read_uint(accJnt, v, j4, 4);
                        cgltf_accessor_read_float(accWgt, v, w4, 4);
                        for (int k = 0; k < 4; ++k) {
                            if (j4[k] >= skinMaxJoint) j4[k] = 0;
                        }
                        gv.joints = simd_make_ushort4(static_cast<uint16_t>(j4[0]), static_cast<uint16_t>(j4[1]),
                                                      static_cast<uint16_t>(j4[2]), static_cast<uint16_t>(j4[3]));
                        gv.weights = simd_make_float4(w4[0], w4[1], w4[2], w4[3]);
                    } else {
                        gv.joints = simd_make_ushort4(0, 0, 0, 0);
                        gv.weights = simd_make_float4(0, 0, 0, 0);
                    }
                    allVerts[baseVertex + v] = gv;
                }

                uint32_t indexOffset = static_cast<uint32_t>(allIndices.size());
                uint32_t indexCount = 0;
                if (pr.indices && pr.indices->count >= 3) {
                    indexCount = static_cast<uint32_t>(pr.indices->count);
                    allIndices.reserve(indexOffset + indexCount);
                    for (uint32_t k = 0; k < indexCount; ++k) {
                        uint32_t idx = static_cast<uint32_t>(cgltf_accessor_read_index(pr.indices, k));
                        allIndices.push_back(baseVertex + std::min(idx, vCount - 1));
                    }
                } else {
                    indexCount = vCount;
                    allIndices.reserve(indexOffset + indexCount);
                    for (uint32_t k = 0; k < vCount; ++k) allIndices.push_back(baseVertex + k);
                }

                // Synthesize smooth normals if model omitted NORMAL attribute
                if (!accNrm && indexCount >= 3) {
                    for (uint32_t v = 0; v < vCount; ++v) allVerts[baseVertex + v].normal = simd_make_float4(0, 0, 0, 0);
                    for (uint32_t k = 0; k + 2 < indexCount; k += 3) {
                        uint32_t i0 = allIndices[indexOffset + k];
                        uint32_t i1 = allIndices[indexOffset + k + 1];
                        uint32_t i2 = allIndices[indexOffset + k + 2];
                        simd_float3 p0 = allVerts[i0].pos.xyz;
                        simd_float3 p1 = allVerts[i1].pos.xyz;
                        simd_float3 p2 = allVerts[i2].pos.xyz;
                        simd_float3 fn = simd_cross(p1 - p0, p2 - p0);
                        allVerts[i0].normal.xyz += fn;
                        allVerts[i1].normal.xyz += fn;
                        allVerts[i2].normal.xyz += fn;
                    }
                    for (uint32_t v = 0; v < vCount; ++v) {
                        simd_float3 n = allVerts[baseVertex + v].normal.xyz;
                        float len = simd_length(n);
                        allVerts[baseVertex + v].normal.xyz = (len > 1e-6f) ? (n / len) : simd_make_float3(0, 1, 0);
                    }
                }

                DrawItem item;
                item.nodeIdx = nodeIdx;
                item.skinIdx = (skinIdx >= 0 && accJnt && accWgt) ? skinIdx : -1;
                item.materialIdx = pr.material ? static_cast<int>(pr.material - data->materials) : -1;
                item.indexOffset = indexOffset;
                item.indexCount = indexCount;
                item.isBlend = (item.materialIdx >= 0 && materials_[item.materialIdx].alphaMode == 2u);
                draws_.push_back(item);
            }
        };

        // Traverse active scene (or all nodes if no default scene)
        if (data->scene && data->scene->nodes_count > 0) {
            std::vector<uint8_t> visited(data->nodes_count, 0);
            std::function<void(int)> visit = [&](int idx) {
                if (idx < 0 || idx >= static_cast<int>(data->nodes_count) || visited[idx]) return;
                visited[idx] = 1;
                collectNodeMesh(idx);
                const cgltf_node& cn = data->nodes[idx];
                for (cgltf_size c = 0; c < cn.children_count; ++c) {
                    visit(static_cast<int>(cn.children[c] - data->nodes));
                }
            };
            for (cgltf_size r = 0; r < data->scene->nodes_count; ++r) {
                visit(static_cast<int>(data->scene->nodes[r] - data->nodes));
            }
        } else {
            for (cgltf_size i = 0; i < data->nodes_count; ++i) collectNodeMesh(static_cast<int>(i));
        }

        if (allVerts.empty() || allIndices.empty() || draws_.empty()) {
            cgltf_free(data);
            unloadModel();
            return false;
        }

        // Stable-sort so opaque/mask primitives draw before transparent BLEND primitives
        std::stable_sort(draws_.begin(), draws_.end(), [](const DrawItem& a, const DrawItem& b) {
            return (!a.isBlend && b.isBlend);
        });

        // 6) Animations
        animations_.reserve(data->animations_count);
        for (cgltf_size ai = 0; ai < data->animations_count; ++ai) {
            const cgltf_animation& ca = data->animations[ai];
            AnimClip clip;
            clip.name = ca.name ? ca.name : ("anim_" + std::to_string(ai));
            clip.duration = 0.0f;
            for (cgltf_size ci = 0; ci < ca.channels_count; ++ci) {
                const cgltf_animation_channel& ch = ca.channels[ci];
                if (!ch.target_node || !ch.sampler || !ch.sampler->input || !ch.sampler->output) continue;
                if (ch.target_path != cgltf_animation_path_type_translation &&
                    ch.target_path != cgltf_animation_path_type_rotation &&
                    ch.target_path != cgltf_animation_path_type_scale) continue;

                AnimChannel ac;
                ac.nodeIdx = static_cast<int>(ch.target_node - data->nodes);
                ac.path = (ch.target_path == cgltf_animation_path_type_translation) ? 0
                        : (ch.target_path == cgltf_animation_path_type_rotation)    ? 1 : 2;
                ac.interp = (ch.sampler->interpolation == cgltf_interpolation_type_step) ? 0
                          : (ch.sampler->interpolation == cgltf_interpolation_type_cubic_spline) ? 2 : 1;

                cgltf_size nKeys = ch.sampler->input->count;
                if (nKeys == 0) continue;
                ac.times.resize(nKeys);
                for (cgltf_size k = 0; k < nKeys; ++k) {
                    cgltf_accessor_read_float(ch.sampler->input, k, &ac.times[k], 1);
                }
                if (ac.times.back() > clip.duration) clip.duration = ac.times.back();

                int comp = (ac.path == 1) ? 4 : 3;
                cgltf_size outCount = ch.sampler->output->count;
                ac.values.resize(outCount * static_cast<size_t>(comp));
                for (cgltf_size k = 0; k < outCount; ++k) {
                    cgltf_accessor_read_float(ch.sampler->output, k, &ac.values[k * comp], comp);
                }
                clip.channels.push_back(std::move(ac));
            }
            if (!clip.channels.empty()) {
                if (clip.duration < 0.01f) clip.duration = 0.01f;
                animations_.push_back(std::move(clip));
            }
        }

        cgltf_free(data);

        // 7) Classify animations into CatCursor state slots
        classifyClips();

        // 8) Evaluate reference pose (idle @ t=0 or rest pose) to compute exact normalized AABB & foot plane!
        int refClip = slotClip("idle");
        resetNodesToBase();
        if (refClip >= 0) applyClipToNodes(refClip, 0.0f, 1.0f);
        updateWorldAndSkinMatrices();

        simd_float3 bMin = simd_make_float3( 1e9f,  1e9f,  1e9f);
        simd_float3 bMax = simd_make_float3(-1e9f, -1e9f, -1e9f);
        for (const auto& dr : draws_) {
            const simd_float4x4& nm = nodes_[dr.nodeIdx].worldMatrix;
            uint32_t jOff = (dr.skinIdx >= 0) ? skins_[dr.skinIdx].jointOffset : 0u;
            for (uint32_t k = 0; k < dr.indexCount; ++k) {
                const GlbVertex& gv = allVerts[allIndices[dr.indexOffset + k]];
                simd_float4 p = gv.pos;
                simd_float4 wp;
                if (dr.skinIdx >= 0) {
                    float ws = gv.weights.x + gv.weights.y + gv.weights.z + gv.weights.w;
                    if (ws > 1e-4f) {
                        simd_float4 w = gv.weights / ws;
                        wp = simd_mul(jointMats_[jOff + gv.joints.x], p) * w.x +
                             simd_mul(jointMats_[jOff + gv.joints.y], p) * w.y +
                             simd_mul(jointMats_[jOff + gv.joints.z], p) * w.z +
                             simd_mul(jointMats_[jOff + gv.joints.w], p) * w.w;
                    } else {
                        wp = simd_mul(nm, p);
                    }
                } else {
                    wp = simd_mul(nm, p);
                }
                bMin = simd_min(bMin, wp.xyz);
                bMax = simd_max(bMax, wp.xyz);
            }
        }
        simd_float3 ext = simd_max(bMax - bMin, simd_make_float3(1e-4f, 1e-4f, 1e-4f));
        float maxExt = std::max({ext.x, ext.y, ext.z});
        // Balance quadrupeds (wide/long) vs bipeds (tall) so both fill the desktop comfortably
        float visualRef = std::max(ext.y, maxExt * 0.72f);
        normScale_ = 1.0f / std::max(visualRef, 1e-4f);
        normCenterX_ = 0.5f * (bMin.x + bMax.x);
        normMinY_ = bMin.y;
        normCenterZ_ = 0.5f * (bMin.z + bMax.z);
        normHeight_ = ext.y * normScale_;
        normFootRad_ = std::clamp(0.45f * std::hypot(ext.x, ext.z) * normScale_, 0.24f, 0.72f);

        // 9) Upload GPU buffers (zero per-frame allocations after load!)
        vertexBuf_ = [device_ newBufferWithBytes:allVerts.data()
                                          length:allVerts.size() * sizeof(GlbVertex)
                                         options:MTLResourceStorageModeShared];
        indexBuf_ = [device_ newBufferWithBytes:allIndices.data()
                                         length:allIndices.size() * sizeof(uint32_t)
                                        options:MTLResourceStorageModeShared];
        jointBuf_ = [device_ newBufferWithLength:jointMats_.size() * sizeof(simd_float4x4)
                                         options:MTLResourceStorageModeShared];
        if (!vertexBuf_ || !indexBuf_ || !jointBuf_) {
            unloadModel();
            return false;
        }
        std::memcpy(jointBuf_.contents, jointMats_.data(), jointMats_.size() * sizeof(simd_float4x4));

        curClipIdx_ = refClip;
        prevClipIdx_ = -1;
        curTime_ = 0.0f;
        prevTime_ = 0.0f;
        blendAlpha_ = 1.0f;
        procPhase_ = 0.0;
        clickHoldUntil_ = 0.0;
        clickCount_ = 0;
        loaded_ = true;
        return true;
    }

    void unloadModel() {
        vertexBuf_ = nil;
        indexBuf_ = nil;
        jointBuf_ = nil;
        textures_.clear();
        materials_.clear();
        nodes_.clear();
        skins_.clear();
        draws_.clear();
        animations_.clear();
        clipSlots_.clear();
        jointMats_.clear();
        loaded_ = false;
        curClipIdx_ = -1;
        prevClipIdx_ = -1;
    }

    void destroy() {
        unloadModel();
        releaseRenderTargets();
        releaseGpuPipelines();
        device_ = nil;
        gpuReady_ = false;
    }

    bool isLoaded() const { return loaded_ && gpuReady_ && !draws_.empty(); }
    const GlbModelMeta& meta() const { return meta_; }
    size_t animationCount() const { return animations_.size(); }
    size_t triangleCount() const {
        size_t tri = 0;
        for (const auto& d : draws_) tri += d.indexCount / 3;
        return tri;
    }

    void onPointerClick(double nowMs) {
        if (!loaded_) return;
        ++clickCount_;
        clickHoldUntil_ = nowMs + 780.0;
    }

    // Advances skeletal animation + cross-fade blending (or procedural motion if static) and updates GPU joint buffer.
    void stepAnimation(const cat::CatController::FrameOut& p, double dt, double nowMs, bool isDragging) {
        if (!loaded_) return;
        dt = std::clamp(dt, 0.0, 0.05);

        const char* st = p.state ? p.state : "idle";
        bool isClick = (std::strcmp(st, "pawLeft") == 0 || std::strcmp(st, "pawRight") == 0 ||
                        std::strcmp(st, "pawBoth") == 0 || std::strcmp(st, "meow") == 0 ||
                        nowMs < clickHoldUntil_);
        bool isDrag  = isDragging || (std::strcmp(st, "stretch") == 0);
        bool isRun   = (std::strcmp(st, "run") == 0);
        bool isWalk  = (std::strcmp(st, "walk") == 0);
        bool isSleep = (std::strcmp(st, "sleep") == 0 || std::strcmp(st, "lieDown") == 0);
        bool isSit   = (std::strcmp(st, "sit") == 0 || std::strcmp(st, "loading") == 0);
        bool isFun   = (std::strcmp(st, "spinFall") == 0 || std::strcmp(st, "purr360") == 0 ||
                        std::strcmp(st, "pounceWiggle") == 0 || std::strcmp(st, "bigStretch") == 0 ||
                        std::strcmp(st, "tailChase") == 0 || std::strcmp(st, "headShake") == 0 ||
                        std::strcmp(st, "groomPaw") == 0 || std::strcmp(st, "roll") == 0);

        int wantClip = -1;
        float speedMul = 1.0f;
        if (!animations_.empty()) {
            if (isDrag) {
                wantClip = pickClip({"drag", "run", "walk", "idle"});
                speedMul = 1.25f;
            } else if (isClick) {
                bool alt = ((clickCount_ & 1) != 0) && slotClip("click_alt") >= 0;
                wantClip = alt ? slotClip("click_alt") : pickClip({"click", "fun", "idle"});
                speedMul = 1.15f;
            } else if (isRun) {
                wantClip = pickClip({"run", "walk", "idle"});
                speedMul = 1.15f;
            } else if (isWalk) {
                wantClip = pickClip({"walk", "run", "idle"});
                speedMul = 1.05f;
            } else if (isFun) {
                wantClip = pickClip({"fun", "click", "idle"});
            } else if (isSleep) {
                wantClip = pickClip({"sleep", "sit", "idle"});
                speedMul = 0.75f;
            } else if (isSit) {
                wantClip = pickClip({"sit", "idle_alt", "idle"});
            } else {
                wantClip = pickClip({"idle", "sit", "walk"});
            }
        }

        if (wantClip != curClipIdx_ && wantClip >= 0) {
            prevClipIdx_ = curClipIdx_;
            prevTime_ = curTime_;
            curClipIdx_ = wantClip;
            curTime_ = 0.0f;
            blendAlpha_ = (prevClipIdx_ >= 0) ? 0.0f : 1.0f;
        }

        if (curClipIdx_ >= 0) {
            const auto& cl = animations_[curClipIdx_];
            curTime_ = std::fmod(curTime_ + static_cast<float>(dt) * speedMul, cl.duration);
            if (blendAlpha_ < 1.0f && prevClipIdx_ >= 0) {
                const auto& pcl = animations_[prevClipIdx_];
                prevTime_ = std::fmod(prevTime_ + static_cast<float>(dt), pcl.duration);
                blendAlpha_ = std::min(1.0f, blendAlpha_ + static_cast<float>(dt) / 0.16f);
            }
            resetNodesToBase();
            if (blendAlpha_ < 0.999f && prevClipIdx_ >= 0) {
                applyClipToNodes(prevClipIdx_, prevTime_, 1.0f);
                applyClipToNodes(curClipIdx_, curTime_, blendAlpha_);
            } else {
                applyClipToNodes(curClipIdx_, curTime_, 1.0f);
            }
            updateWorldAndSkinMatrices();
            std::memcpy(jointBuf_.contents, jointMats_.data(), jointMats_.size() * sizeof(simd_float4x4));
        }

        // Subtle procedural motion: lively hop/waddle for static/0-anim models (e.g. static Sketchfab/VRM!),
        // or whisper-subtle organic polish on animated models
        bool staticModel = animations_.empty();
        procPhase_ += dt * (isRun ? 10.5 : (isWalk ? 7.2 : (isClick ? 12.0 : 2.2)));
        double targetHop = 0.0, targetPitch = 0.0, targetRoll = 0.0, targetScaleY = 1.0;
        if (staticModel) {
            if (isRun || isWalk || isDrag) {
                double amp = isRun ? 0.12 : 0.075;
                targetHop = std::fabs(std::sin(procPhase_)) * amp;
                targetPitch = isRun ? 0.16 : 0.09;
                targetRoll = std::sin(procPhase_) * (isRun ? 0.11 : 0.07);
            } else if (isClick || isFun) {
                targetHop = std::fabs(std::sin(procPhase_)) * 0.16;
                targetRoll = std::sin(procPhase_ * 1.3) * 0.14;
            } else if (isSleep) {
                targetPitch = 0.18;
                targetScaleY = 0.94 + 0.025 * std::sin(procPhase_ * 0.8);
            } else {
                targetScaleY = 1.0 + 0.022 * std::sin(procPhase_);
            }
        } else if (isDrag) {
            targetHop = 0.06 + 0.03 * std::sin(procPhase_);
        }

        double k = 1.0 - std::exp(-dt / 0.06);
        procHop_ += (targetHop - procHop_) * k;
        procPitch_ += (targetPitch - procPitch_) * k;
        procRoll_ += (targetRoll - procRoll_) * k;
        procScaleY_ += (targetScaleY - procScaleY_) * k;
        curYawRad_ = p.pose.root.yaw + autoYawOffsetRad_;
    }

    // Set exact pose for deterministic offscreen sample rendering (CLI --render-samples-glb).
    void setSamplePose(const std::string& slotName, float timeFrac, double yawRad) {
        if (!loaded_) return;
        int idx = slotClip(slotName);
        if (idx < 0) idx = pickClip({slotName, "idle", "walk"});
        resetNodesToBase();
        if (idx >= 0) {
            float t = std::clamp(timeFrac, 0.0f, 0.99f) * animations_[idx].duration;
            applyClipToNodes(idx, t, 1.0f);
        }
        updateWorldAndSkinMatrices();
        std::memcpy(jointBuf_.contents, jointMats_.data(), jointMats_.size() * sizeof(simd_float4x4));
        curYawRad_ = yawRad + autoYawOffsetRad_;
        procHop_ = 0.0;
        procPitch_ = 0.0;
        procRoll_ = 0.0;
        procScaleY_ = 1.0;
    }

    // Encodes Pass 1 (4x MSAA skinned mesh) + Pass 2 (sticker outline + shadow) into the provided command buffer.
    bool encodeInto(id<MTLCommandBuffer> cmd,
                    id<MTLTexture> targetTex,
                    int physW, int physH,
                    double backingScale,
                    double boxDip,
                    int sizeVal) {
        if (!isLoaded() || !cmd || !targetTex || physW <= 0 || physH <= 0) return false;
        if (!ensureRenderTargets(physW, physH)) return false;

        // Compute normalized model transform: center at (0,0), feet at y=0, scale to canonical 1.0, apply yaw/hop/lean
        simd_float4x4 mNorm = matTranslate(simd_make_float3(-normCenterX_, -normMinY_, -normCenterZ_));
        simd_float4x4 mScale = matScale(simd_make_float3(normScale_, normScale_ * static_cast<float>(procScaleY_), normScale_));
        simd_float4x4 mRot = simd_mul(simd_mul(matRotateY(static_cast<float>(curYawRad_)),
                                               matRotateX(static_cast<float>(procPitch_))),
                                      matRotateZ(static_cast<float>(procRoll_)));
        simd_float4x4 mHop = matTranslate(simd_make_float3(0.0f, static_cast<float>(procHop_), 0.0f));
        simd_float4x4 modelMat = simd_mul(simd_mul(mHop, mRot), simd_mul(mScale, mNorm));

        // Exact 22-deg orthographic desktop camera matching CatRig's isometric elevation!
        // Target height on screen scales smoothly with Small(55)/Medium(78)/Large(116).
        double unitDip = std::clamp(124.0 * (static_cast<double>(sizeVal) / 100.0) * meta_.scaleMul,
                                    48.0, boxDip * 0.68);
        float halfSpan = static_cast<float>((boxDip * 0.5) / std::max(unitDip, 10.0));
        // Shift camera target so normalized feet (y=0) land cleanly at kFootAnchorY (78% from top)
        float anchorNdcY = static_cast<float>(1.0 - 2.0 * kFootAnchorY); // -0.56
        float shiftY = -anchorNdcY * halfSpan;

        constexpr float elev = 0.3839724354f; // 22 deg
        simd_float4x4 viewMat = simd_mul(matTranslate(simd_make_float3(0.0f, -shiftY, -4.0f)), matRotateX(elev));
        simd_float4x4 projMat = matOrtho(-halfSpan, halfSpan, -halfSpan, halfSpan, 0.2f, 12.0f);
        simd_float4x4 viewProj = simd_mul(projMat, viewMat);

        // ---- Pass 1: 4x MSAA Skinned Mesh Pass ----
        rpdMesh_.colorAttachments[0].texture = msaaColorTex_;
        rpdMesh_.colorAttachments[0].resolveTexture = resolveColorTex_;
        rpdMesh_.depthAttachment.texture = msaaDepthTex_;

        id<MTLRenderCommandEncoder> enc1 = [cmd renderCommandEncoderWithDescriptor:rpdMesh_];
        [enc1 setViewport:(MTLViewport){0.0, 0.0, static_cast<double>(physW), static_cast<double>(physH), 0.0, 1.0}];
        [enc1 setVertexBuffer:vertexBuf_ offset:0 atIndex:0];
        [enc1 setVertexBuffer:jointBuf_ offset:0 atIndex:2];
        [enc1 setFragmentSamplerState:samplerWrap_ atIndex:0];

        bool curBlend = false;
        bool psoSet = false;
        int curCull = -1; // 0=none, 1=back

        for (const auto& dr : draws_) {
            if (!psoSet || dr.isBlend != curBlend) {
                curBlend = dr.isBlend;
                psoSet = true;
                [enc1 setRenderPipelineState:(curBlend ? psoBlend_ : psoOpaque_)];
                [enc1 setDepthStencilState:(curBlend ? dsBlend_ : dsOpaque_)];
            }

            Material mat{};
            if (dr.materialIdx >= 0 && dr.materialIdx < static_cast<int>(materials_.size())) {
                mat = materials_[dr.materialIdx];
            }
            // Disable backface culling for double-sided materials or negative-scale mirrored nodes
            const simd_float4x4& nm = nodes_[dr.nodeIdx].worldMatrix;
            simd_float3x3 upper3 = simd_matrix(nm.columns[0].xyz, nm.columns[1].xyz, nm.columns[2].xyz);
            bool mirrored = (dr.skinIdx < 0) && (simd_determinant(upper3) < 0.0f);
            int wantCull = (mat.doubleSided || mirrored) ? 0 : 1;
            if (wantCull != curCull) {
                curCull = wantCull;
                [enc1 setCullMode:(wantCull == 0 ? MTLCullModeNone : MTLCullModeBack)];
                [enc1 setFrontFacingWinding:MTLWindingCounterClockwise];
            }

            GlbDrawUniforms u{};
            u.viewProj = viewProj;
            u.modelMat = modelMat;
            u.nodeMatrix = nm;
            u.baseColor = mat.baseColor;
            u.emissive = simd_make_float4(mat.emissive.x, mat.emissive.y, mat.emissive.z, mat.alphaCutoff);
            bool hasTex = (mat.baseTexIdx >= 0 && mat.baseTexIdx < static_cast<int>(textures_.size()) && textures_[mat.baseTexIdx] != nil);
            u.matParams = simd_make_float4(mat.roughness, mat.metallic,
                                           (dr.skinIdx >= 0) ? 1.0f : 0.0f,
                                           hasTex ? 1.0f : 0.0f);
            u.flags = simd_make_uint4(mat.alphaMode, mat.unlit, mat.doubleSided,
                                      (dr.skinIdx >= 0) ? skins_[dr.skinIdx].jointOffset : 0u);
            u.uvXform0 = mat.uvXform0;
            u.uvXform1 = mat.uvXform1;

            [enc1 setVertexBytes:&u length:sizeof(u) atIndex:1];
            [enc1 setFragmentBytes:&u length:sizeof(u) atIndex:1];
            [enc1 setFragmentTexture:(hasTex ? textures_[mat.baseTexIdx] : whiteTex_) atIndex:0];
            [enc1 drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                             indexCount:dr.indexCount
                              indexType:MTLIndexTypeUInt32
                            indexBuffer:indexBuf_
                      indexBufferOffset:static_cast<NSUInteger>(dr.indexOffset) * sizeof(uint32_t)];
        }
        [enc1 endEncoding];

        // ---- Pass 2: Fullscreen White Sticker Outline + Soft Ground Shadow Composite ----
        rpdComp_.colorAttachments[0].texture = targetTex;
        id<MTLRenderCommandEncoder> enc2 = [cmd renderCommandEncoderWithDescriptor:rpdComp_];
        [enc2 setRenderPipelineState:psoComp_];
        [enc2 setFragmentTexture:resolveColorTex_ atIndex:0];
        [enc2 setFragmentSamplerState:samplerClamp_ atIndex:0];

        float hopShrink = std::clamp(1.0f - static_cast<float>(procHop_) * 1.4f, 0.55f, 1.0f);
        float shRadU = (normFootRad_ / (2.0f * halfSpan)) * 1.25f * hopShrink;
        float shRadV = shRadU * 0.38f;
        float outlinePx = meta_.outline ? static_cast<float>(std::clamp(2.45 * backingScale, 2.0, 6.0)) : 0.0f;

        GlbCompUniforms cu{};
        cu.viewport = simd_make_float4(static_cast<float>(physW), static_cast<float>(physH),
                                       static_cast<float>(backingScale), outlinePx);
        cu.shadowRect = simd_make_float4(0.50f, static_cast<float>(kFootAnchorY) + shRadV * 0.12f, shRadU, shRadV);
        cu.shadowStyle = simd_make_float4(0.24f * hopShrink, meta_.outline ? 1.0f : 0.0f, 0.0f, 0.0f);
        cu.colSticker = simd_make_float4(246.0f / 255.0f, 246.0f / 255.0f, 243.0f / 255.0f, 1.0f);
        [enc2 setFragmentBytes:&cu length:sizeof(cu) atIndex:0];
        [enc2 drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [enc2 endEncoding];

        rpdMesh_.colorAttachments[0].texture = nil;
        rpdMesh_.colorAttachments[0].resolveTexture = nil;
        rpdMesh_.depthAttachment.texture = nil;
        rpdComp_.colorAttachments[0].texture = nil;
        return true;
    }

private:
    struct alignas(16) GlbVertex {
        simd_float4 pos;
        simd_float4 normal;
        simd_float4 uvColor;
        simd_ushort4 joints;
        simd_float4 weights;
    };
    struct alignas(16) GlbDrawUniforms {
        simd_float4x4 viewProj;
        simd_float4x4 modelMat;
        simd_float4x4 nodeMatrix;
        simd_float4 baseColor;
        simd_float4 emissive;
        simd_float4 matParams;
        simd_uint4 flags;
        simd_float4 uvXform0;
        simd_float4 uvXform1;
    };
    struct alignas(16) GlbCompUniforms {
        simd_float4 viewport;
        simd_float4 shadowRect;
        simd_float4 shadowStyle;
        simd_float4 colSticker;
    };

    struct Material {
        simd_float4 baseColor = simd_make_float4(1, 1, 1, 1);
        simd_float3 emissive = simd_make_float3(0, 0, 0);
        float roughness = 0.75f;
        float metallic = 0.0f;
        float alphaCutoff = 0.5f;
        uint32_t alphaMode = 0; // 0=opaque, 1=mask, 2=blend
        uint32_t unlit = 0;
        uint32_t doubleSided = 0;
        int baseTexIdx = -1;
        int baseTexCoord = 0;
        simd_float4 uvXform0 = simd_make_float4(1.0f, 0.0f, 0.0f, 1.0f);
        simd_float4 uvXform1 = simd_make_float4(0.0f, 0.0f, 0.0f, 0.0f);
    };

    struct Node {
        int parent = -1;
        bool hasMatrix = false;
        simd_float4x4 baseMatrix = matrix_identity_float4x4;
        simd_float3 baseT = simd_make_float3(0, 0, 0);
        simd_quatf  baseR = simd_quaternion(0.0f, 0.0f, 0.0f, 1.0f);
        simd_float3 baseS = simd_make_float3(1, 1, 1);
        simd_float3 animT = simd_make_float3(0, 0, 0);
        simd_quatf  animR = simd_quaternion(0.0f, 0.0f, 0.0f, 1.0f);
        simd_float3 animS = simd_make_float3(1, 1, 1);
        bool animDirty = false;
        simd_float4x4 worldMatrix = matrix_identity_float4x4;
    };

    struct Skin {
        uint32_t jointOffset = 0;
        std::vector<int> joints;
        std::vector<simd_float4x4> invBind;
    };

    struct DrawItem {
        int nodeIdx = 0;
        int skinIdx = -1;
        int materialIdx = -1;
        uint32_t indexOffset = 0;
        uint32_t indexCount = 0;
        bool isBlend = false;
    };

    struct AnimChannel {
        int nodeIdx = 0;
        int path = 0;   // 0=T, 1=R, 2=S
        int interp = 1; // 0=STEP, 1=LINEAR, 2=CUBICSPLINE
        std::vector<float> times;
        std::vector<float> values;
    };

    struct AnimClip {
        std::string name;
        float duration = 0.0f;
        std::vector<AnimChannel> channels;
    };

    static bool parseModelFolder(NSString* fullDir, NSString* folderName, GlbModelMeta& out) {
        NSFileManager* fm = [NSFileManager defaultManager];
        out = {};
        out.id = folderName.UTF8String;
        out.nameZh = out.id;
        out.nameEn = out.id;

        NSString* manifestPath = [fullDir stringByAppendingPathComponent:@"model.json"];
        NSString* explicitFile = nil;
        if ([fm fileExistsAtPath:manifestPath]) {
            NSData* data = [NSData dataWithContentsOfFile:manifestPath];
            id obj = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            if ([obj isKindOfClass:[NSDictionary class]]) {
                NSDictionary* d = (NSDictionary*)obj;
                if ([d[@"id"] isKindOfClass:[NSString class]]) out.id = [d[@"id"] UTF8String];
                if ([d[@"nameZh"] isKindOfClass:[NSString class]]) out.nameZh = [d[@"nameZh"] UTF8String];
                if ([d[@"nameEn"] isKindOfClass:[NSString class]]) out.nameEn = [d[@"nameEn"] UTF8String];
                if ([d[@"file"] isKindOfClass:[NSString class]]) explicitFile = d[@"file"];
                if ([d[@"scaleMul"] isKindOfClass:[NSNumber class]]) {
                    out.scaleMul = std::clamp([d[@"scaleMul"] doubleValue], 0.35, 2.5);
                }
                if ([d[@"yawOffsetDeg"] isKindOfClass:[NSNumber class]]) {
                    out.yawOffsetDeg = [d[@"yawOffsetDeg"] doubleValue];
                    out.hasCustomYaw = true;
                }
                if ([d[@"outline"] isKindOfClass:[NSNumber class]]) {
                    out.outline = [d[@"outline"] boolValue] ? true : false;
                }
            }
        }
        if (explicitFile) {
            NSString* p = [fullDir stringByAppendingPathComponent:explicitFile];
            if ([fm fileExistsAtPath:p]) {
                out.filePath = p.UTF8String;
                return true;
            }
        }
        NSArray<NSString*>* items = [fm contentsOfDirectoryAtPath:fullDir error:nil];
        if (!items) return false;
        NSArray<NSString*>* sorted = [items sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
        for (NSString* f in sorted) {
            if ([f hasPrefix:@"."]) continue;
            if (isModelFile(f)) {
                out.filePath = [fullDir stringByAppendingPathComponent:f].UTF8String;
                return true;
            }
        }
        return false;
    }

    id<MTLTexture> decodeImageToTexture(const cgltf_image& img, const std::string& baseDir, id<MTLCommandQueue> cmdQueue) {
        @autoreleasepool {
            CGImageSourceRef src = nullptr;
            if (img.buffer_view && img.buffer_view->buffer && img.buffer_view->buffer->data) {
                const uint8_t* ptr = static_cast<const uint8_t*>(img.buffer_view->buffer->data) + img.buffer_view->offset;
                NSData* nd = [NSData dataWithBytesNoCopy:const_cast<uint8_t*>(ptr)
                                                  length:img.buffer_view->size
                                            freeWhenDone:NO];
                src = CGImageSourceCreateWithData((__bridge CFDataRef)nd, nullptr);
            } else if (img.uri && img.uri[0]) {
                std::string uri = img.uri;
                if (uri.rfind("data:", 0) == 0) {
                    NSString* nsUri = [NSString stringWithUTF8String:uri.c_str()];
                    NSURL* dataUrl = nsUri ? [NSURL URLWithString:nsUri] : nil;
                    NSData* nd = dataUrl ? [NSData dataWithContentsOfURL:dataUrl] : nil;
                    if (nd && nd.length > 0) {
                        src = CGImageSourceCreateWithData((__bridge CFDataRef)nd, nullptr);
                    }
                } else {
                    std::string path = baseDir.empty() ? uri : (baseDir + "/" + uri);
                    NSString* ns = [NSString stringWithUTF8String:path.c_str()];
                    if (ns) {
                        src = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:ns], nullptr);
                    }
                }
            }
            if (!src) return nil;
            CGImageRef cgImg = CGImageSourceCreateImageAtIndex(src, 0, nullptr);
            CFRelease(src);
            if (!cgImg) return nil;

            size_t rw = CGImageGetWidth(cgImg);
            size_t rh = CGImageGetHeight(cgImg);
            if (rw == 0 || rh == 0) { CGImageRelease(cgImg); return nil; }
            // Cap ultra-huge Sketchfab 4K/8K textures cleanly to 1024px for instant load & tiny VRAM on a desktop pet
            constexpr size_t kMaxTex = 1024;
            size_t tw = rw, th = rh;
            if (tw > kMaxTex || th > kMaxTex) {
                double sc = static_cast<double>(kMaxTex) / static_cast<double>(std::max(tw, th));
                tw = std::max<size_t>(1, static_cast<size_t>(std::lround(tw * sc)));
                th = std::max<size_t>(1, static_cast<size_t>(std::lround(th * sc)));
            }

            std::vector<uint8_t> rgba(tw * th * 4, 0);
            CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            CGBitmapInfo bi = static_cast<CGBitmapInfo>(kCGBitmapByteOrder32Big) |
                              static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedLast);
            CGContextRef ctx = CGBitmapContextCreate(rgba.data(), tw, th, 8, tw * 4, cs, bi);
            CGColorSpaceRelease(cs);
            if (!ctx) { CGImageRelease(cgImg); return nil; }
            CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
            CGContextDrawImage(ctx, CGRectMake(0, 0, tw, th), cgImg);
            CGContextRelease(ctx);
            CGImageRelease(cgImg);

            // Un-premultiply RGB so alpha-tested hair/eyelashes & alpha-blended textures don't get dark fringes
            for (size_t i = 0; i < tw * th; ++i) {
                uint8_t a = rgba[i * 4 + 3];
                if (a > 0 && a < 255) {
                    rgba[i * 4 + 0] = static_cast<uint8_t>(std::min<int>(255, (rgba[i * 4 + 0] * 255 + a / 2) / a));
                    rgba[i * 4 + 1] = static_cast<uint8_t>(std::min<int>(255, (rgba[i * 4 + 1] * 255 + a / 2) / a));
                    rgba[i * 4 + 2] = static_cast<uint8_t>(std::min<int>(255, (rgba[i * 4 + 2] * 255 + a / 2) / a));
                }
            }

            bool mip = (tw >= 4 && th >= 4);
            MTLTextureDescriptor* desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB
                                                                                            width:tw height:th mipmapped:mip];
            desc.usage = MTLTextureUsageShaderRead;
            desc.storageMode = MTLStorageModeShared;
            id<MTLTexture> tex = [device_ newTextureWithDescriptor:desc];
            if (!tex) return nil;
            [tex replaceRegion:MTLRegionMake2D(0, 0, tw, th) mipmapLevel:0 withBytes:rgba.data() bytesPerRow:tw * 4];

            if (mip && cmdQueue) {
                id<MTLCommandBuffer> cb = [cmdQueue commandBuffer];
                id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
                [blit generateMipmapsForTexture:tex];
                [blit endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
            }
            return tex;
        }
    }

    static std::string toLower(const std::string& s) {
        std::string r = s;
        for (char& c : r) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
        return r;
    }

    static bool isExcludedAnimName(const std::string& lowerName) {
        return lowerName.find("death") != std::string::npos ||
               lowerName.find("die") != std::string::npos ||
               lowerName.find("dead") != std::string::npos;
    }

    int findClipByKeywords(const std::vector<const char*>& kws, int excludeIdx = -1) const {
        for (const char* kw : kws) {
            for (size_t i = 0; i < animations_.size(); ++i) {
                if (static_cast<int>(i) == excludeIdx) continue;
                std::string lo = toLower(animations_[i].name);
                if (isExcludedAnimName(lo)) continue;
                if (lo.find(kw) != std::string::npos) {
                    return static_cast<int>(i);
                }
            }
        }
        return -1;
    }

    void classifyClips() {
        clipSlots_.clear();
        if (animations_.empty()) return;
        int idle = findClipByKeywords({"idle", "stand", "breath", "wait", "default", "pose"});
        if (idle < 0) {
            for (size_t i = 0; i < animations_.size(); ++i) {
                if (!isExcludedAnimName(toLower(animations_[i].name))) { idle = static_cast<int>(i); break; }
            }
            if (idle < 0) idle = 0;
        }
        clipSlots_["idle"] = idle;

        int idleAlt = findClipByKeywords({"idle_2", "headlow", "look", "stretch", "yes", "nod"}, idle);
        if (idleAlt >= 0) clipSlots_["idle_alt"] = idleAlt;

        int walk = findClipByKeywords({"walk", "trot", "move", "step", "patrol"});
        if (walk >= 0) clipSlots_["walk"] = walk;

        int run = findClipByKeywords({"gallop", "run", "sprint", "dash", "jog", "fast", "fly"});
        if (run >= 0) clipSlots_["run"] = run;

        int click = findClipByKeywords({"wave", "attack", "punch", "thumbsup", "jump", "cheer", "bite", "bark", "yes", "cast"});
        if (click >= 0) clipSlots_["click"] = click;

        int clickAlt = findClipByKeywords({"thumbsup", "jump", "dance", "punch", "attack", "wave", "yes"}, click);
        if (clickAlt >= 0) clipSlots_["click_alt"] = clickAlt;

        int fun = findClipByKeywords({"dance", "eating", "eat", "happy", "victory", "spin", "jump", "wave"});
        if (fun >= 0) clipSlots_["fun"] = fun;

        int sit = findClipByKeywords({"sit", "crouch", "eating", "idle_2", "headlow"});
        if (sit >= 0) clipSlots_["sit"] = sit;

        int sleep = findClipByKeywords({"sleep", "nap", "snooze", "lie", "lay", "rest", "sit", "crouch", "headlow", "idle_2"});
        if (sleep >= 0) clipSlots_["sleep"] = sleep;

        int drag = findClipByKeywords({"gallop_jump", "jump", "fly", "fall", "run", "gallop"});
        if (drag >= 0) clipSlots_["drag"] = drag;
    }

    int slotClip(const std::string& name) const {
        auto it = clipSlots_.find(name);
        return (it != clipSlots_.end()) ? it->second : -1;
    }

    int pickClip(std::initializer_list<std::string> prefs) const {
        for (const auto& s : prefs) {
            int idx = slotClip(s);
            if (idx >= 0) return idx;
        }
        return animations_.empty() ? -1 : 0;
    }

    void resetNodesToBase() {
        for (auto& n : nodes_) {
            n.animT = n.baseT;
            n.animR = n.baseR;
            n.animS = n.baseS;
            n.animDirty = false;
        }
    }

    void applyClipToNodes(int clipIdx, float t, float weight) {
        if (clipIdx < 0 || clipIdx >= static_cast<int>(animations_.size())) return;
        const AnimClip& clip = animations_[clipIdx];
        for (const auto& ch : clip.channels) {
            if (ch.nodeIdx < 0 || ch.nodeIdx >= static_cast<int>(nodes_.size()) || ch.times.empty()) continue;
            size_t nKeys = ch.times.size();
            size_t k0 = 0, k1 = 0;
            float frac = 0.0f;
            if (t <= ch.times.front() || nKeys == 1) {
                k0 = k1 = 0;
            } else if (t >= ch.times.back()) {
                k0 = k1 = nKeys - 1;
            } else {
                auto it = std::upper_bound(ch.times.begin(), ch.times.end(), t);
                k1 = static_cast<size_t>(it - ch.times.begin());
                k0 = (k1 > 0) ? (k1 - 1) : 0;
                float span = std::max(ch.times[k1] - ch.times[k0], 1e-6f);
                frac = std::clamp((t - ch.times[k0]) / span, 0.0f, 1.0f);
            }

            int comp = (ch.path == 1) ? 4 : 3;
            size_t stride = (ch.interp == 2) ? static_cast<size_t>(comp * 3) : static_cast<size_t>(comp);
            size_t valOffset = (ch.interp == 2) ? static_cast<size_t>(comp) : 0u;
            if ((k1 * stride + valOffset + comp) > ch.values.size()) continue;

            const float* v0 = &ch.values[k0 * stride + valOffset];
            const float* v1 = &ch.values[k1 * stride + valOffset];
            if (ch.interp == 0) frac = 0.0f; // STEP

            Node& nd = nodes_[ch.nodeIdx];
            nd.animDirty = true;
            if (ch.path == 0) {
                simd_float3 p0 = simd_make_float3(v0[0], v0[1], v0[2]);
                simd_float3 p1 = simd_make_float3(v1[0], v1[1], v1[2]);
                simd_float3 val = simd_mix(p0, p1, frac);
                nd.animT = (weight >= 0.999f) ? val : simd_mix(nd.animT, val, weight);
            } else if (ch.path == 1) {
                simd_quatf q0 = simd_normalize(simd_quaternion(v0[0], v0[1], v0[2], v0[3]));
                simd_quatf q1 = simd_normalize(simd_quaternion(v1[0], v1[1], v1[2], v1[3]));
                simd_quatf val = (frac > 0.0f) ? simd_slerp(q0, q1, frac) : q0;
                nd.animR = (weight >= 0.999f) ? val : simd_slerp(nd.animR, val, weight);
            } else {
                simd_float3 s0 = simd_make_float3(v0[0], v0[1], v0[2]);
                simd_float3 s1 = simd_make_float3(v1[0], v1[1], v1[2]);
                simd_float3 val = simd_mix(s0, s1, frac);
                nd.animS = (weight >= 0.999f) ? val : simd_mix(nd.animS, val, weight);
            }
        }
    }

    void updateWorldAndSkinMatrices() {
        size_t n = nodes_.size();
        nodeComputed_.assign(n, 0);
        std::function<void(int)> evalNode = [&](int idx) {
            if (idx < 0 || idx >= static_cast<int>(n) || nodeComputed_[idx]) return;
            Node& nd = nodes_[idx];
            simd_float4x4 local;
            if (nd.hasMatrix && !nd.animDirty) {
                local = nd.baseMatrix;
            } else {
                local = simd_mul(simd_mul(matTranslate(nd.animT), simd_matrix4x4(nd.animR)), matScale(nd.animS));
            }
            if (nd.parent >= 0) {
                evalNode(nd.parent);
                nd.worldMatrix = simd_mul(nodes_[nd.parent].worldMatrix, local);
            } else {
                nd.worldMatrix = local;
            }
            nodeComputed_[idx] = 1;
        };
        for (size_t i = 0; i < n; ++i) evalNode(static_cast<int>(i));

        for (const auto& sk : skins_) {
            for (size_t j = 0; j < sk.joints.size(); ++j) {
                int jNode = sk.joints[j];
                simd_float4x4 jm = (jNode >= 0 && jNode < static_cast<int>(n))
                                       ? simd_mul(nodes_[jNode].worldMatrix, sk.invBind[j])
                                       : matrix_identity_float4x4;
                jointMats_[sk.jointOffset + j] = jm;
            }
        }
    }

    bool ensureRenderTargets(int physW, int physH) {
        if (rtW_ == physW && rtH_ == physH && msaaColorTex_ && msaaDepthTex_ && resolveColorTex_) return true;
        releaseRenderTargets();

        // Apple Silicon TBDR memoryless 4x MSAA + Depth = ZERO RAM / VRAM bandwidth!
        MTLTextureDescriptor* mc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                      width:static_cast<NSUInteger>(physW)
                                                                                     height:static_cast<NSUInteger>(physH)
                                                                                  mipmapped:NO];
        mc.textureType = MTLTextureType2DMultisample;
        mc.sampleCount = 4;
        mc.usage = MTLTextureUsageRenderTarget;
        mc.storageMode = MTLStorageModeMemoryless;
        msaaColorTex_ = [device_ newTextureWithDescriptor:mc];

        MTLTextureDescriptor* md = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                                                      width:static_cast<NSUInteger>(physW)
                                                                                     height:static_cast<NSUInteger>(physH)
                                                                                  mipmapped:NO];
        md.textureType = MTLTextureType2DMultisample;
        md.sampleCount = 4;
        md.usage = MTLTextureUsageRenderTarget;
        md.storageMode = MTLStorageModeMemoryless;
        msaaDepthTex_ = [device_ newTextureWithDescriptor:md];

        MTLTextureDescriptor* rc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                      width:static_cast<NSUInteger>(physW)
                                                                                     height:static_cast<NSUInteger>(physH)
                                                                                  mipmapped:NO];
        rc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        rc.storageMode = MTLStorageModePrivate;
        resolveColorTex_ = [device_ newTextureWithDescriptor:rc];

        if (!msaaColorTex_ || !msaaDepthTex_ || !resolveColorTex_) {
            releaseRenderTargets();
            return false;
        }
        rtW_ = physW;
        rtH_ = physH;
        return true;
    }

    void releaseRenderTargets() {
        msaaColorTex_ = nil;
        msaaDepthTex_ = nil;
        resolveColorTex_ = nil;
        rtW_ = rtH_ = 0;
    }

    void releaseGpuPipelines() {
        psoOpaque_ = nil;
        psoBlend_ = nil;
        psoComp_ = nil;
        dsOpaque_ = nil;
        dsBlend_ = nil;
        samplerWrap_ = nil;
        samplerClamp_ = nil;
        whiteTex_ = nil;
        rpdMesh_ = nil;
        rpdComp_ = nil;
        gpuReady_ = false;
    }

    static simd_float4x4 matTranslate(simd_float3 t) {
        simd_float4x4 m = matrix_identity_float4x4;
        m.columns[3] = simd_make_float4(t.x, t.y, t.z, 1.0f);
        return m;
    }
    static simd_float4x4 matScale(simd_float3 s) {
        simd_float4x4 m = matrix_identity_float4x4;
        m.columns[0].x = s.x; m.columns[1].y = s.y; m.columns[2].z = s.z;
        return m;
    }
    static simd_float4x4 matRotateX(float a) {
        float c = std::cos(a), s = std::sin(a);
        return simd_matrix(simd_make_float4(1, 0, 0, 0),
                           simd_make_float4(0, c, s, 0),
                           simd_make_float4(0, -s, c, 0),
                           simd_make_float4(0, 0, 0, 1));
    }
    static simd_float4x4 matRotateY(float a) {
        float c = std::cos(a), s = std::sin(a);
        return simd_matrix(simd_make_float4(c, 0, -s, 0),
                           simd_make_float4(0, 1, 0, 0),
                           simd_make_float4(s, 0, c, 0),
                           simd_make_float4(0, 0, 0, 1));
    }
    static simd_float4x4 matRotateZ(float a) {
        float c = std::cos(a), s = std::sin(a);
        return simd_matrix(simd_make_float4(c, s, 0, 0),
                           simd_make_float4(-s, c, 0, 0),
                           simd_make_float4(0, 0, 1, 0),
                           simd_make_float4(0, 0, 0, 1));
    }
    static simd_float4x4 matOrtho(float l, float r, float b, float t, float zn, float zf) {
        // Right-handed view space (-Z forward) mapped to Metal NDC z in [0, 1]
        return simd_matrix(
            simd_make_float4(2.0f / (r - l), 0, 0, 0),
            simd_make_float4(0, 2.0f / (t - b), 0, 0),
            simd_make_float4(0, 0, -1.0f / (zf - zn), 0),
            simd_make_float4(-(r + l) / (r - l), -(t + b) / (t - b), -zn / (zf - zn), 1.0f));
    }

    id<MTLDevice> device_ = nil;
    id<MTLRenderPipelineState> psoOpaque_ = nil;
    id<MTLRenderPipelineState> psoBlend_ = nil;
    id<MTLRenderPipelineState> psoComp_ = nil;
    id<MTLDepthStencilState> dsOpaque_ = nil;
    id<MTLDepthStencilState> dsBlend_ = nil;
    id<MTLSamplerState> samplerWrap_ = nil;
    id<MTLSamplerState> samplerClamp_ = nil;
    id<MTLTexture> whiteTex_ = nil;
    MTLRenderPassDescriptor* rpdMesh_ = nil;
    MTLRenderPassDescriptor* rpdComp_ = nil;

    id<MTLTexture> msaaColorTex_ = nil;
    id<MTLTexture> msaaDepthTex_ = nil;
    id<MTLTexture> resolveColorTex_ = nil;
    int rtW_ = 0, rtH_ = 0;

    id<MTLBuffer> vertexBuf_ = nil;
    id<MTLBuffer> indexBuf_ = nil;
    id<MTLBuffer> jointBuf_ = nil;
    std::vector<id<MTLTexture>> textures_;
    std::vector<Material> materials_;
    std::vector<Node> nodes_;
    std::vector<uint8_t> nodeComputed_;
    std::vector<Skin> skins_;
    std::vector<DrawItem> draws_;
    std::vector<AnimClip> animations_;
    std::unordered_map<std::string, int> clipSlots_;
    std::vector<simd_float4x4> jointMats_;
    uint32_t totalJointCount_ = 1;

    GlbModelMeta meta_{};
    bool gpuReady_ = false;
    bool loaded_ = false;

    float normScale_ = 1.0f;
    float normCenterX_ = 0.0f;
    float normMinY_ = 0.0f;
    float normCenterZ_ = 0.0f;
    float normHeight_ = 1.0f;
    float normFootRad_ = 0.42f;
    double autoYawOffsetRad_ = 0.0;

    int curClipIdx_ = -1;
    int prevClipIdx_ = -1;
    float curTime_ = 0.0f;
    float prevTime_ = 0.0f;
    float blendAlpha_ = 1.0f;
    double curYawRad_ = 0.0;
    double procPhase_ = 0.0;
    double procHop_ = 0.0;
    double procPitch_ = 0.0;
    double procRoll_ = 0.0;
    double procScaleY_ = 1.0;
    double clickHoldUntil_ = 0.0;
    int clickCount_ = 0;
};

} // namespace catmac
