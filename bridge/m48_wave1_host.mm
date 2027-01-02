// SPDX-License-Identifier: MIT
// Deterministic ASan+UBSan host unit tests for M4.8 3D & M7 Wave 1 in NativeBridgeMetalFrontend.mm:
//   - 3D-1: setDepthClipMode: forwarding + feDedup + invalid enum refusal
//   - 3D-2 (GAP-2): setColorStoreAction:atIndex: / setDepthStoreAction: / setStencilStoreAction:
//     + MTLStoreActionUnknown deferred SingleSampleCopy + S5 slot-index fix (slot 1 with slot 0 nil)
//   - 3D-3 (GAP-3 + GAP-1): supportsFeatureSet:10000..10005 + honestSamplesEnabled override
//   - 3D-5 (GAP-5): waitUntilScheduled GPU completion wait for non-WS IOSurface CBs without blocking on _handlers
//   - GAP-4 Tier 4A: intra-process MTLSharedEventHandle export/import + dealloc weak invalidation
//   - Texture blits: mip clipping, argument and block validation, cube faces and empty IOSurface writes
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurfaceRef.h>
#include <array>
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <vector>
#include <unistd.h>
#include "../NativeBridgeMetalFrontend.h"
#include "NativeMetalObjects.h"

struct NmbDevice { int dummy; };
struct NmbBuffer { void *ptr = nullptr; uint64_t len = 0; void (*release)(void *, void *, uint64_t) = nullptr; void *ctx = nullptr; };
struct NmbTexture { NmbTextureDescriptor desc = {}; uint64_t size = 4096; };
struct NmbQueue { int dummy; };
struct NmbEncoder { NmbCommandBuffer *cb = nullptr; bool is_blit = false; };
struct NmbEvent {
    std::atomic<uint64_t> val{0};
    std::mutex lock;
    struct PendingListener { uint64_t at; void (*fn)(void *, uint64_t); void *ctx; };
    std::vector<PendingListener> listeners;
};
struct NmbCommandBuffer {
    uint64_t status = MTLCommandBufferStatusNotEnqueued;
    bool native_pres = false;
    void (*on_sched)(void *) = nullptr; void *on_sched_ctx = nullptr;
    void (*on_comp)(void *) = nullptr; void *on_comp_ctx = nullptr;
};

static std::mutex gRecLock;
static std::vector<uint64_t> gDepthClipModes;
static std::vector<std::pair<uint32_t, uint64_t>> gColorStoreActions;
static std::vector<uint64_t> gDepthStoreActions;
static std::vector<uint64_t> gStencilStoreActions;
static std::atomic<uint32_t> gBlitEncoders{0};
static std::atomic<uint32_t> gBlitCopies{0};
struct TextureCopy {
    std::array<uint64_t, 3> size;
    uint64_t srcSlice = 0, srcLevel = 0, dstSlice = 0, dstLevel = 0;
    std::array<uint64_t, 3> srcOrigin = {}, dstOrigin = {};

    bool operator==(const TextureCopy &other) const {
        return size == other.size && srcSlice == other.srcSlice && srcLevel == other.srcLevel &&
               dstSlice == other.dstSlice && dstLevel == other.dstLevel &&
               srcOrigin == other.srcOrigin && dstOrigin == other.dstOrigin;
    }
};
static std::vector<TextureCopy> gTextureCopies;
static std::atomic<int> gWaitResult{0};
static std::atomic<uint32_t> gWaitCalls{0};
static std::atomic<uint32_t> gWaitScheduledCalls{0};
static std::atomic<uint32_t> gPassResolveTexNonNull{0};
static std::atomic<uint32_t> gMissingCalls{0};
static std::atomic<uint32_t> gSeedSourceRegistrations{0};
static NmbSurfaceSeedFn gLastSeedFn = nullptr;
static const void *gLastSeedCtx = nullptr;
static std::atomic<uint32_t> gReplaceCalls{0};
static std::atomic<uint32_t> gSeedDuringReplace{0};
static const char *gLastErr = "mock error";

static void onMissing(const char *cls, const char *sel) {
    (void)cls; (void)sel;
    gMissingCalls.fetch_add(1, std::memory_order_relaxed);
}

static bool mockMacFamily() {
    const char *v = getenv("METAL2VULKAN_MAC_FAMILY");
    return !v || strcmp(v, "0") != 0;
}

extern "C" {
const char *nmb_last_error(void) { return gLastErr; }
const char *nmb_runtime_build(void) { return "mock-m48-wave1"; }
NmbDevice *nmb_device_open(const char *, const char *) { return new NmbDevice{1}; }
NmbDevice *nmb_device_open_with_worker_start(const char *, const char *, void (*)(void)) { return new NmbDevice{1}; }
void nmb_device_release(NmbDevice *d) { delete d; }
size_t nmb_device_name(const NmbDevice *, char *out, size_t size) {
    if (out && size) strlcpy(out, "MockAdreno740", size);
    return strlen("MockAdreno740");
}
uint64_t nmb_device_max_buffer_length(const NmbDevice *) { return 1ull << 30; }
bool nmb_device_work_stats(const NmbDevice *, uint64_t out[10]) { memset(out, 0, 10 * sizeof(uint64_t)); return true; }
bool nmb_device_shader_cache_detail(const NmbDevice *, uint64_t out[24]) { memset(out, 0, 24 * sizeof(uint64_t)); return true; }
bool nmb_device_texture_counts(const NmbDevice *, uint64_t out[8]) { memset(out, 0, 8 * sizeof(uint64_t)); return true; }
bool nmb_device_flow_counts(const NmbDevice *, uint64_t out[8]) { memset(out, 0, 8 * sizeof(uint64_t)); return true; }
bool nmb_device_runtime_metrics(const NmbDevice *, uint64_t *) { return false; }
bool nmb_device_runtime_metrics_v3(const NmbDevice *, uint64_t *, uint32_t, uint32_t *w) { if (w) *w = 0; return false; }
bool nmb_device_phase1_report(const NmbDevice *, uint64_t *, uint32_t, uint32_t *w) { if (w) *w = 0; return false; }
bool nmb_device_phase1_pf_report(const NmbDevice *, uint64_t *, uint32_t, uint32_t *w) { if (w) *w = 0; return false; }
bool nmb_device_phase1_pf_exec_report(const NmbDevice *, uint64_t *, uint32_t, uint32_t *w) { if (w) *w = 0; return false; }
bool nmb_device_phase1_im_report(const NmbDevice *, uint64_t *, uint32_t, uint32_t *w) { if (w) *w = 0; return false; }
bool nmb_device_phase1_im_top16(const NmbDevice *, uint64_t *, uint32_t, uint32_t *w) { if (w) *w = 0; return false; }
bool nmb_device_phase1_ic3_detail(const NmbDevice *, uint64_t *, uint32_t, uint32_t *w) { if (w) *w = 0; return false; }
bool nmb_device_set_phase1_turnip_hooks(const NmbDevice *, void (*)(const void *), void (*)(uint64_t)) { return true; }
bool nmb_device_set_turnip_store_dontcare_hook(const NmbDevice *, void (*)(void *, uint32_t, bool, bool)) { return true; }
bool nmb_device_set_turnip_surface_gen_hook(const NmbDevice *, uint64_t (*)(uint64_t)) { return true; }
bool nmb_buffer_set_surface_seed_source(NmbBuffer *, NmbSurfaceSeedFn fn, const void *ctx) {
    gSeedSourceRegistrations.fetch_add(1);
    gLastSeedFn = fn;
    gLastSeedCtx = ctx;
    return true;
}
static std::atomic<uint64_t> gHostImportMemHandle{0x12340000ULL};
static std::atomic<bool> gManifestIncomplete{false};
static std::atomic<uint32_t> gSetSurfaceIdCalls{0};
static std::atomic<uint64_t> gLastSetSurfaceMem{0};
static std::atomic<uint32_t> gLastSetSurfaceId{0};
static std::atomic<uint32_t> gSetSurfaceIdReturn{1};
static uint32_t mockSetSurfaceId(uint64_t rawMem, uint32_t surfId) {
    gSetSurfaceIdCalls.fetch_add(1);
    gLastSetSurfaceMem.store(rawMem);
    gLastSetSurfaceId.store(surfId);
    return gSetSurfaceIdReturn.load();
}
uint64_t nmb_buffer_host_import_memory(const NmbBuffer *b) {
    return b ? gHostImportMemHandle.load() : 0;
}
extern "C" void native_bridge_metal_set_surface_lock_waits_for_test(bool on, uint32_t (*setSurfaceId)(uint64_t, uint32_t));
extern "C" void native_bridge_metal_set_surface_lock_hooks_for_test(
    kern_return_t (*lockFn)(IOSurfaceRef, IOSurfaceLockOptions, uint32_t *),
    kern_return_t (*unlockFn)(IOSurfaceRef, IOSurfaceLockOptions, uint32_t *));
extern "C" size_t native_bridge_metal_held_import_count_for_test(void);
extern "C" void native_bridge_metal_set_held_bytes_cap_for_test(uint64_t bytes);
extern "C" uint64_t native_bridge_metal_held_bytes_cap_for_test(void);
extern "C" uint64_t native_bridge_metal_prune_count_for_test(void);
extern "C" void native_bridge_metal_set_wait_sched_surface_mode_for_test(int mode);
extern "C" void native_bridge_metal_set_hold_grace_ms(uint32_t ms);
extern "C" void native_bridge_metal_trim_surface_imports(void);
extern "C" uint64_t native_bridge_metal_relieve_memory(void);

// Simulated kernel Opd2515AgxSurface lock model for OPEN-1 Red->Green verification:
// when a single-plane surface is registered and GPU writes to it, kernel device cache becomes
// `current` so IOSurfaceLock(kIOSurfaceLockAvoidSync) returns kIOReturnCannotLock, while plain
// IOSurfaceLock(0) waits/clears `current` and increments IOSurfaceGetSeed().
static std::atomic<IOSurfaceRef> gSimCurrentSurf{nullptr};
static std::atomic<bool> gSimCacheCurrent{false};
static std::atomic<uint32_t> gSimAvoidSyncRefused{0};
static std::atomic<uint32_t> gSimPlainLockOk{0};
static std::atomic<uint32_t> gSimActiveLocks{0};
static std::atomic<uint32_t> gSimBadUnlocks{0};
static kern_return_t simSurfaceLock(IOSurfaceRef s, IOSurfaceLockOptions opts, uint32_t *seed) {
    if (s == gSimCurrentSurf.load(std::memory_order_acquire) && gSimCacheCurrent.load(std::memory_order_acquire)) {
        if (opts & kIOSurfaceLockAvoidSync) {
            gSimAvoidSyncRefused.fetch_add(1, std::memory_order_relaxed);
            return kIOReturnCannotLock;
        }
        gSimCacheCurrent.store(false, std::memory_order_release);
        gSimPlainLockOk.fetch_add(1, std::memory_order_relaxed);
    }
    const kern_return_t kr = IOSurfaceLock(s, opts, seed);
    if (kr == kIOReturnSuccess) gSimActiveLocks.fetch_add(1, std::memory_order_relaxed);
    return kr;
}
static kern_return_t simSurfaceUnlock(IOSurfaceRef s, IOSurfaceLockOptions opts, uint32_t *seed) {
    uint32_t cur = gSimActiveLocks.load(std::memory_order_relaxed);
    while (cur > 0 && !gSimActiveLocks.compare_exchange_weak(cur, cur - 1, std::memory_order_relaxed)) {}
    if (cur == 0) {
        gSimBadUnlocks.fetch_add(1, std::memory_order_relaxed);
        return kIOReturnError;
    }
    return IOSurfaceUnlock(s, opts, seed);
}
bool nmb_device_phase1_m47_stats(const NmbDevice *, uint64_t *out, uint32_t cap, uint32_t *w) {
    if (out && cap >= 6) memset(out, 0, 6 * sizeof(uint64_t));
    if (w) *w = (out && cap >= 6) ? 6 : 0;
    return out && cap >= 6;
}
bool nmb_device_set_darwin_submit_manifest(const NmbDevice *, bool) { return true; }
uint64_t nmb_device_purge(const NmbDevice *, uint32_t, uint64_t) { return 0; }
uint64_t nmb_device_purge_pending(const NmbDevice *) { return 0; }
bool nmb_device_purge_counts(const NmbDevice *, uint64_t out[16]) { memset(out, 0, 16 * sizeof(uint64_t)); return true; }
bool nmb_device_trim_kept_memory(const NmbDevice *) { return true; }
void nmb_gpu_diagnostic_hook(void (*)(uint32_t, uint64_t, uint64_t, uint64_t)) {}
void nmb_command_buffer_set_obs5_context(const NmbCommandBuffer *, uint32_t, uint32_t) {}
size_t nmb_allocation_sites(uint64_t *, size_t) { return 0; }
uint64_t nmb_purge_age_ms(void) { return 5000; }
bool nmb_device_shader_cache_stats(const NmbDevice *, struct NmbShaderCacheStats *out) { if (out) memset(out, 0, sizeof(*out)); return true; }
bool nmb_command_buffer_enqueue(NmbCommandBuffer *) { return true; }
bool nmb_command_buffer_wait_scheduled(NmbCommandBuffer *) { gWaitScheduledCalls.fetch_add(1); return true; }
bool nmb_command_buffer_manifest_incomplete(const NmbCommandBuffer *) { return gManifestIncomplete.load(); }
int nmb_command_buffer_wait(NmbCommandBuffer *, uint64_t) { gWaitCalls.fetch_add(1); return gWaitResult.load(); }
bool nmb_command_buffer_native_presentation(const NmbCommandBuffer *cb) {
    if (cb) const_cast<NmbCommandBuffer *>(cb)->native_pres = true;
    return true;
}

static const struct { const char *name; uint32_t kind; } kSelectors[] = {
    {"readWriteTextureSupport", NMB_ANSWER_COUNT},
    {"supportsTexture2DMultisampleArray", NMB_ANSWER_FLAG},
    {"supportsTextureSampleCount:", NMB_ANSWER_FLAG_ARG},
    {"supportsFamily:", NMB_ANSWER_FLAG_ARG},
};
const char *nmb_device_answer_selector(size_t index, uint32_t *kind) {
    if (index >= sizeof(kSelectors) / sizeof(kSelectors[0])) return nullptr;
    if (kind) *kind = kSelectors[index].kind;
    return kSelectors[index].name;
}
bool nmb_device_answer(const NmbDevice *, const char *selector, uint64_t arg, uint64_t *out) {
    if (!selector || !out) return false;
    if (!strcmp(selector, "readWriteTextureSupport")) { *out = MTLReadWriteTextureTier2; return true; }
    if (!strcmp(selector, "supportsTexture2DMultisampleArray")) { *out = 1; return true; }
    if (!strcmp(selector, "supportsTextureSampleCount:")) { *out = (arg == 1 || arg == 2 || arg == 4) ? 1 : 0; return true; }
    if (!strcmp(selector, "supportsFamily:")) {
        bool ok = (arg == 1001 || arg == 1002 || arg == 1003 || arg == 3001 || arg == 3002);
        if (mockMacFamily() && (arg == 2001 || arg == 2002 || arg == 3003)) ok = true;
        *out = ok ? 1 : 0;
        return true;
    }
    return false;
}

NmbBuffer *nmb_buffer_new(NmbDevice *, uint64_t length, uint64_t, const void *) {
    auto *b = new NmbBuffer(); b->ptr = calloc(1, (size_t)(length ? length : 16)); b->len = length; return b;
}
NmbBuffer *nmb_buffer_new_no_copy(NmbDevice *, void *ptr, uint64_t length, uint64_t) {
    auto *b = new NmbBuffer(); b->ptr = ptr; b->len = length; return b;
}
NmbBuffer *nmb_buffer_new_no_copy_releasing(NmbDevice *, void *ptr, uint64_t length, uint64_t,
                                            void (*release)(void *, void *, uint64_t), void *ctx) {
    auto *b = new NmbBuffer(); b->ptr = ptr; b->len = length; b->release = release; b->ctx = ctx; return b;
}
void nmb_buffer_release(NmbBuffer *b) { if (!b) return; if (b->release) b->release(b->ctx, b->ptr, b->len); delete b; }
void *nmb_buffer_contents(const NmbBuffer *b) { return b ? b->ptr : nullptr; }
uint64_t nmb_buffer_length(const NmbBuffer *b) { return b ? b->len : 0; }
uint64_t nmb_buffer_allocated_size(const NmbBuffer *b) { return b ? b->len : 0; }
NmbTexture *nmb_texture_new(NmbDevice *, const struct NmbTextureDescriptor *d) { auto *t = new NmbTexture(); if (d) t->desc = *d; return t; }
NmbTexture *nmb_texture_new_on_buffer(NmbBuffer *, const struct NmbTextureDescriptor *d, uint64_t, uint64_t, bool) {
    auto *t = new NmbTexture(); if (d) t->desc = *d; return t;
}
NmbTexture *nmb_texture_new_view(NmbTexture *base, uint64_t format, uint64_t kind, const uint64_t[2], const uint64_t[2], bool) {
    auto *t = new NmbTexture(); if (base) t->desc = base->desc; t->desc.format = format; if (kind) t->desc.type = kind; return t;
}
void nmb_texture_release(NmbTexture *t) { delete t; }
void nmb_texture_set_surface_seed(const NmbTexture *, uint32_t) {}
void nmb_texture_describe(const NmbTexture *t, struct NmbTextureDescriptor *out) { if (t && out) *out = t->desc; }
uint64_t nmb_texture_allocated_size(const NmbTexture *t) { return t ? t->size : 0; }
NmbQueue *nmb_queue_new(NmbDevice *) { return new NmbQueue{1}; }
NmbQueue *nmb_queue_new_with_max_command_buffer_count(NmbDevice *, size_t) { return new NmbQueue{1}; }
void nmb_queue_release(NmbQueue *q) { delete q; }
NmbCommandBuffer *nmb_command_buffer_new(NmbQueue *) { return new NmbCommandBuffer(); }
void nmb_command_buffer_release(NmbCommandBuffer *cb) { delete cb; }
bool nmb_command_buffer_keep(const NmbCommandBuffer *, const void *, uint32_t) { return true; }
bool nmb_command_buffer_on_scheduled(NmbCommandBuffer *cb, void (*h)(void *), void *ctx) { cb->on_sched = h; cb->on_sched_ctx = ctx; return true; }
bool nmb_command_buffer_on_completed(NmbCommandBuffer *cb, void (*h)(void *), void *ctx) { cb->on_comp = h; cb->on_comp_ctx = ctx; return true; }
bool nmb_command_buffer_commit(NmbCommandBuffer *cb) {
    cb->status = MTLCommandBufferStatusScheduled;
    if (cb->on_sched) cb->on_sched(cb->on_sched_ctx);
    if (cb->on_comp) {
        auto comp = cb->on_comp;
        void *ctx = cb->on_comp_ctx;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            cb->status = MTLCommandBufferStatusCompleted;
            comp(ctx);
        });
    } else {
        cb->status = MTLCommandBufferStatusCompleted;
    }
    return true;
}
uint64_t nmb_command_buffer_status(const NmbCommandBuffer *cb) { return cb ? cb->status : MTLCommandBufferStatusError; }
size_t nmb_command_buffer_error(const NmbCommandBuffer *, char *out, size_t size) { if (out && size) strlcpy(out, gLastErr, size); return strlen(gLastErr); }
uint64_t nmb_command_buffer_metal_error_code(const NmbCommandBuffer *) { return 0; }
double nmb_command_buffer_gpu_time(const NmbCommandBuffer *, bool) { return 0.0; }
uint64_t nmb_command_buffer_diagnostic_id(const NmbCommandBuffer *) { return 1; }
bool nmb_command_buffer_cpu_prof(const NmbCommandBuffer *, uint64_t *out24) { if (out24) memset(out24, 0, 24 * sizeof(uint64_t)); return true; }

NmbEncoder *nmb_blit_encoder_new(NmbCommandBuffer *cb) { gBlitEncoders.fetch_add(1); return new NmbEncoder{cb, true}; }
NmbEncoder *nmb_render_encoder_new(NmbCommandBuffer *cb, const struct NmbRenderPassDescriptor *d) {
    if (d) {
        for (int i = 0; i < 8; ++i)
            if (d->colors[i].resolve_texture) gPassResolveTexNonNull.fetch_add(1);
    }
    return new NmbEncoder{cb, false};
}
bool nmb_encoder_end(NmbEncoder *e) { delete e; return true; }
void nmb_encoder_discard(NmbEncoder *e) { delete e; }
bool nmb_encoder_set_texture(NmbEncoder *, uint32_t, NmbTexture *, uint32_t) { return true; }
bool nmb_blit_copy_texture(NmbEncoder *, NmbTexture *, uint64_t ss, uint64_t sl, const uint64_t so[3],
                           const uint64_t size[3], NmbTexture *, uint64_t ds, uint64_t dl, const uint64_t dst[3]) {
    std::lock_guard<std::mutex> lock(gRecLock);
    gTextureCopies.push_back({{size[0], size[1], size[2]}, ss, sl, ds, dl,
                              {so[0], so[1], so[2]}, {dst[0], dst[1], dst[2]}});
    gBlitCopies.fetch_add(1);
    return true;
}
bool nmb_render_set_depth_clip_mode(NmbEncoder *, uint64_t mode) {
    std::lock_guard<std::mutex> lock(gRecLock);
    gDepthClipModes.push_back(mode);
    if (mode > 1) { gLastErr = "invalid depth clip mode"; return false; }
    return true;
}
bool nmb_render_set_color_store_action(NmbEncoder *, uint64_t action, uint32_t index) {
    std::lock_guard<std::mutex> lock(gRecLock);
    gColorStoreActions.push_back({index, action});
    return true;
}
bool nmb_render_set_depth_store_action(NmbEncoder *, uint64_t action) {
    std::lock_guard<std::mutex> lock(gRecLock);
    gDepthStoreActions.push_back(action);
    return true;
}
bool nmb_render_set_stencil_store_action(NmbEncoder *, uint64_t action) {
    std::lock_guard<std::mutex> lock(gRecLock);
    gStencilStoreActions.push_back(action);
    return true;
}

NmbEvent *nmb_event_new(NmbDevice *, bool shared) { (void)shared; return new NmbEvent(); }
void nmb_event_release(NmbEvent *e) { delete e; }
uint64_t nmb_shared_event_value(const NmbEvent *e) { return e ? e->val.load() : 0; }
bool nmb_shared_event_set_value(NmbEvent *e, uint64_t v) {
    if (!e) return true;
    std::vector<NmbEvent::PendingListener> fire;
    {
        std::lock_guard<std::mutex> g(e->lock);
        uint64_t cur = e->val.load();
        if (v <= cur) return true;
        e->val.store(v);
        auto it = e->listeners.begin();
        while (it != e->listeners.end()) {
            if (it->at <= v) { fire.push_back(*it); it = e->listeners.erase(it); }
            else ++it;
        }
    }
    for (const auto &l : fire) l.fn(l.ctx, v);
    return true;
}
bool nmb_shared_event_wait(NmbEvent *e, uint64_t v, uint64_t) { return e && e->val.load() >= v; }
bool nmb_shared_event_notify(NmbEvent *e, uint64_t v, void (*fn)(void *, uint64_t), void *ctx) {
    if (!e || !fn) return false;
    uint64_t cur = 0;
    {
        std::lock_guard<std::mutex> g(e->lock);
        cur = e->val.load();
        if (cur < v) { e->listeners.push_back({v, fn, ctx}); return true; }
    }
    fn(ctx, cur);
    return true;
}

// Remaining unused stubs
const void *nmb_fixture_air(size_t *) { return nullptr; }
const void *nmb_scanout_convert_air(size_t *) { return nullptr; }
const void *nmb_function_constant_air(size_t *) { return nullptr; }
bool nmb_system_cache_open(const char *, const uint32_t *, size_t) { return true; }
void nmb_cache_readable_by_all(bool) {}
bool nmb_system_cache_counts(uint64_t[4]) { return true; }
uint8_t *nmb_system_cache_read(const char *, uint64_t, size_t *) { return nullptr; }
void nmb_system_cache_verdict(bool, uint64_t) {}
bool nmb_device_fast_path_counts(const NmbDevice *, uint64_t[15]) { return true; }
bool nmb_device_pass_counts(const NmbDevice *, uint64_t[10]) { return true; }
bool nmb_device_memory_counts(const NmbDevice *, uint64_t[10]) { return true; }
bool nmb_device_runtime_memory(const NmbDevice *, NmbRuntimeMemory *) { return true; }
bool nmb_device_memory_kinds(const NmbDevice *, uint64_t[48]) { return true; }
bool nmb_device_pipeline_counts(const NmbDevice *, uint64_t[8]) { return true; }
size_t nmb_stage_ring_read(uint64_t, void *, size_t, uint64_t *) { return 0; }
size_t nmb_device_release_kept_memory(const NmbDevice *) { return 0; }
bool nmb_no_copy_remaps(uint64_t[2]) { return true; }
size_t nmb_last_warning(char *, size_t) { return 0; }
bool nmb_device_max_threads_per_threadgroup(const NmbDevice *, uint64_t[3]) { return true; }
size_t nmb_device_vendor_name(const NmbDevice *, char *, size_t) { return 0; }
size_t nmb_device_family_waivers(const NmbDevice *, char *, size_t) { return 0; }
uint64_t nmb_device_linear_bytes_per_row(const NmbDevice *, uint64_t, uint64_t) { return 0; }
NmbBinaryArchive *nmb_binary_archive_new(NmbDevice *, const char *) { return nullptr; }
void nmb_binary_archive_release(NmbBinaryArchive *) {}
bool nmb_binary_archive_serialize(NmbBinaryArchive *, const char *) { return true; }
uint64_t nmb_buffer_gpu_address(const NmbBuffer *) { return 0; }
bool nmb_buffer_hold(const NmbBuffer *) { return true; }
void nmb_buffer_unhold(const NmbBuffer *) {}
struct NmbHeap { uint64_t size = 4096; };
NmbHeap *nmb_heap_new(NmbDevice *, uint64_t size, uint64_t, uint64_t) { return new NmbHeap{size ? size : 4096}; }
void nmb_heap_release(NmbHeap *h) { delete h; }
uint64_t nmb_heap_size(const NmbHeap *h) { return h ? h->size : 0; }
uint64_t nmb_heap_used_size(const NmbHeap *) { return 0; }
uint64_t nmb_heap_allocated_size(const NmbHeap *) { return 0; }
uint64_t nmb_heap_max_available_size(const NmbHeap *, uint64_t) { return 0; }
uint64_t nmb_heap_set_purgeable_state(const NmbHeap *, uint64_t) { return 0; }
NmbBuffer *nmb_heap_new_buffer(const NmbHeap *, uint64_t, uint64_t, uint64_t) { return nullptr; }
NmbTexture *nmb_heap_new_texture(const NmbHeap *, const struct NmbTextureDescriptor *, uint64_t) { return nullptr; }
bool nmb_device_heap_texture_size_and_align(const NmbDevice *, const struct NmbTextureDescriptor *, uint64_t[2]) { return true; }
bool nmb_device_heap_buffer_size_and_align(const NmbDevice *, uint64_t, uint64_t, uint64_t[2]) { return true; }
NmbTexture *nmb_texture_new_on_surface(NmbDevice *, NmbBuffer *, const struct NmbTextureDescriptor *d, uint64_t, uint64_t, uint32_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint32_t, NmbSurfaceSeedFn, const void *) {
    auto *t = new NmbTexture(); if (d) t->desc = *d; return t;
}
bool nmb_ycbcr_surface_counts(const NmbDevice *, uint64_t[14]) { return true; }
NmbTexture *nmb_texture_new_linear(NmbBuffer *, const struct NmbTextureDescriptor *d, uint64_t, uint64_t, uint64_t) {
    auto *t = new NmbTexture(); if (d) t->desc = *d; return t;
}
uint64_t nmb_texture_set_purgeable_state(const NmbTexture *, uint64_t) { return 0; }
uint64_t nmb_buffer_set_purgeable_state(const NmbBuffer *, uint64_t) { return 0; }
bool nmb_texture_hold(const NmbTexture *) { return true; }
void nmb_texture_unhold(const NmbTexture *) {}
uint64_t nmb_device_current_allocated_size(const NmbDevice *) { return 0; }
bool nmb_texture_make_aliasable(const NmbTexture *) { return true; }
bool nmb_texture_is_aliasable(const NmbTexture *) { return true; }
bool nmb_buffer_make_aliasable(const NmbBuffer *) { return true; }
bool nmb_buffer_is_aliasable(const NmbBuffer *) { return true; }
NmbTexture *nmb_texture_new_view_swizzle(NmbTexture *, uint64_t, uint64_t, const uint64_t[2], const uint64_t[2], uint64_t) { return nullptr; }
uint32_t nmb_function_constant_count(const NmbFunction *) { return 0; }
size_t nmb_function_constant_name_size(const NmbFunction *, uint32_t) { return 0; }
bool nmb_function_constant_at(const NmbFunction *, uint32_t, char *, size_t, uint64_t *, uint64_t *, bool *) { return true; }
int32_t nmb_function_attribute_count(const NmbFunction *) { return 0; }
size_t nmb_function_attribute_at(const NmbFunction *, uint32_t, char *, size_t, uint64_t[5]) { return 0; }
bool nmb_render_set_viewports(NmbEncoder *, const double *, size_t) { return true; }
bool nmb_render_set_scissors(NmbEncoder *, const uint64_t *, size_t) { return true; }
bool nmb_texture_replace(NmbTexture *, const uint64_t[6], uint64_t, uint64_t, const void *, uint64_t, uint64_t, uint64_t) {
    gReplaceCalls.fetch_add(1);
    if (gLastSeedFn && gLastSeedCtx) gSeedDuringReplace.store(gLastSeedFn(gLastSeedCtx));
    return true;
}
bool nmb_texture_get_bytes(const NmbTexture *, void *, uint64_t, uint64_t, uint64_t, const uint64_t[6], uint64_t, uint64_t) { return true; }
NmbLibrary *nmb_library_new(NmbDevice *, const void *, size_t, bool) { return nullptr; }
void nmb_library_release(NmbLibrary *) {}
uint32_t nmb_library_function_count(const NmbLibrary *) { return 0; }
size_t nmb_library_function_name(const NmbLibrary *, uint32_t, char *, size_t) { return 0; }
NmbFunction *nmb_function_new(NmbLibrary *, const char *) { return nullptr; }
NmbFunction *nmb_function_new_specialized(NmbLibrary *, const char *, const struct NmbConstant *, uint32_t) { return nullptr; }
NmbFunction *nmb_function_new_zero_constants(NmbLibrary *, const char *) { return nullptr; }
NmbFunction *nmb_function_new_required_constants(NmbLibrary *, const char *, uint32_t) { return nullptr; }
NmbFunction *nmb_function_new_specialized_zero_rest(NmbLibrary *, const char *, const struct NmbConstant *, uint32_t) { return nullptr; }
void nmb_function_release(NmbFunction *) {}
uint64_t nmb_function_type(const NmbFunction *) { return 0; }
uint64_t nmb_function_patch_type(const NmbFunction *) { return 0; }
int64_t nmb_function_patch_control_point_count(const NmbFunction *) { return 0; }
bool nmb_function_set_specialized_name(NmbFunction *, const char *) { return true; }
NmbArgumentLayout *nmb_argument_layout(const NmbFunction *, uint64_t) { return nullptr; }
NmbArgumentLayout *nmb_argument_layout_from_descriptors(const struct NmbArgumentDescriptor *, size_t) { return nullptr; }
NmbArgumentLayout *nmb_argument_child(const NmbArgumentLayout *, uint64_t) { return nullptr; }
void nmb_argument_release(NmbArgumentLayout *) {}
uint64_t nmb_argument_length(const NmbArgumentLayout *) { return 0; }
uint64_t nmb_argument_alignment(const NmbArgumentLayout *) { return 1; }
uint64_t nmb_argument_offset(const NmbArgumentLayout *, uint64_t, uint32_t) { return UINT64_MAX; }
uint64_t nmb_texture_argument_id(const NmbTexture *) { return 0; }
uint64_t nmb_sampler_argument_id(const NmbSampler *) { return 0; }
NmbComputePipeline *nmb_compute_pipeline_new(NmbDevice *, NmbFunction *) { return nullptr; }
NmbComputePipeline *nmb_compute_pipeline_new_with_descriptor(NmbDevice *, const struct NmbComputePipelineDescriptor *, const struct NmbPipelineOptions *) { return nullptr; }
void nmb_compute_pipeline_release(NmbComputePipeline *) {}
uint64_t nmb_compute_pipeline_max_threads(const NmbComputePipeline *) { return 0; }
uint64_t nmb_compute_pipeline_execution_width(const NmbComputePipeline *) { return 0; }
NmbRenderPipeline *nmb_render_pipeline_new(NmbDevice *, const struct NmbRenderPipelineDescriptor *) { return nullptr; }
NmbComputePipeline *nmb_compute_pipeline_new_with_options(NmbDevice *, NmbFunction *, const struct NmbPipelineOptions *) { return nullptr; }
NmbRenderPipeline *nmb_render_pipeline_new_with_options(NmbDevice *, const struct NmbRenderPipelineDescriptor *, const struct NmbPipelineOptions *) { return nullptr; }
bool nmb_binary_archive_add_render(NmbBinaryArchive *, const struct NmbRenderPipelineDescriptor *) { return true; }
bool nmb_binary_archive_add_compute(NmbBinaryArchive *, NmbFunction *) { return true; }
bool nmb_binary_archive_add_compute_descriptor(NmbBinaryArchive *, const struct NmbComputePipelineDescriptor *) { return true; }
void nmb_render_pipeline_release(NmbRenderPipeline *) {}
NmbReflection *nmb_render_pipeline_reflection(const struct NmbRenderPipelineDescriptor *) { return nullptr; }
NmbReflection *nmb_compute_pipeline_reflection(const struct NmbComputePipelineDescriptor *) { return nullptr; }
NmbReflection *nmb_library_reflection(const NmbLibrary *, const char *) { return nullptr; }
const char *nmb_reflection_json(const NmbReflection *) { return nullptr; }
void nmb_reflection_release(NmbReflection *) {}
NmbSampler *nmb_sampler_new(NmbDevice *, const struct NmbSamplerDescriptor *) { return nullptr; }
void nmb_sampler_release(NmbSampler *) {}
NmbDepthStencil *nmb_depth_stencil_new(NmbDevice *, const struct NmbDepthStencilDescriptor *) { return nullptr; }
void nmb_depth_stencil_release(NmbDepthStencil *) {}
int nmb_command_buffer_uses_buffer(const NmbCommandBuffer *, const NmbBuffer *) { return 0; }
int nmb_command_buffer_uses_texture(const NmbCommandBuffer *, const NmbTexture *) { return 0; }
static std::atomic<uint64_t> gRejectedSignalValue{0};
bool nmb_command_buffer_signal_event(NmbCommandBuffer *, NmbEvent *, uint64_t value) {
    if (value && gRejectedSignalValue.load() == value) { gLastErr = "signal event refused"; return false; }
    return true;
}
bool nmb_command_buffer_wait_event(NmbCommandBuffer *, NmbEvent *, uint64_t) { return true; }
NmbFence *nmb_fence_new(NmbDevice *) { return nullptr; }
void nmb_fence_release(NmbFence *) {}
bool nmb_encoder_update_fence(NmbEncoder *, NmbFence *, uint64_t) { return true; }
bool nmb_encoder_wait_fence(NmbEncoder *, NmbFence *, uint64_t) { return true; }
NmbEncoder *nmb_compute_encoder_new(NmbCommandBuffer *cb) { return new NmbEncoder{cb, false}; }
NmbEncoder *nmb_compute_encoder_with_dispatch(NmbCommandBuffer *, uint64_t) { return nullptr; }
bool nmb_encoder_use_resource(NmbEncoder *, const NmbBuffer *, const NmbTexture *, uint64_t, uint64_t) { return true; }
bool nmb_encoder_use_heap(NmbEncoder *, const NmbCommandBuffer *, const NmbHeap *, uint64_t) { return true; }
bool nmb_heap_hold(const NmbHeap *) { return true; }
void nmb_heap_unhold(const NmbHeap *) {}
bool nmb_encoder_memory_barrier(NmbEncoder *, uint64_t, uint64_t) { return true; }
bool nmb_encoder_set_buffer(NmbEncoder *, uint32_t, NmbBuffer *, uint64_t, uint32_t) { return true; }
bool nmb_encoder_set_buffer_offset(NmbEncoder *, uint32_t, uint64_t, uint32_t) { return true; }
bool nmb_encoder_set_bytes(NmbEncoder *, uint32_t, const void *, size_t, uint32_t) { return true; }
bool nmb_encoder_set_sampler(NmbEncoder *, uint32_t, NmbSampler *, uint32_t) { return true; }
NmbRenderPipeline *nmb_tile_pipeline_new(NmbDevice *, const NmbTilePipelineDescriptor *, const struct NmbPipelineOptions *) { return nullptr; }
bool nmb_render_tile_size(NmbEncoder *, uint64_t *) { return true; }
bool nmb_render_dispatch_threads_per_tile(NmbEncoder *, const uint64_t *) { return true; }
bool nmb_render_dispatch_threads_per_tile_in_region(NmbEncoder *, const uint64_t *, const uint64_t *) { return true; }
bool nmb_render_set_threadgroup_memory_length(NmbEncoder *, uint64_t, uint64_t, uint32_t) { return true; }
bool nmb_compute_set_pipeline(NmbEncoder *, NmbComputePipeline *) { return true; }
bool nmb_compute_set_threadgroup_memory(NmbEncoder *, uint32_t, uint32_t) { return true; }
bool nmb_compute_dispatch(NmbEncoder *, const uint64_t[3], const uint64_t[3], bool) { return true; }
bool nmb_compute_dispatch_indirect(NmbEncoder *, NmbBuffer *, uint64_t, const uint64_t[3]) { return true; }
bool nmb_render_set_pipeline(NmbEncoder *, NmbRenderPipeline *) { return true; }
bool nmb_render_set_depth_stencil(NmbEncoder *, NmbDepthStencil *) { return true; }
bool nmb_render_set_viewport(NmbEncoder *, const double[6]) { return true; }
bool nmb_render_set_scissor(NmbEncoder *, const uint64_t[4]) { return true; }
bool nmb_render_set_raster(NmbEncoder *, uint64_t, uint64_t, uint64_t) { return true; }
bool nmb_render_set_stencil_reference(NmbEncoder *, uint32_t, uint32_t) { return true; }
bool nmb_render_set_blend_color(NmbEncoder *, const float[4]) { return true; }
bool nmb_render_set_depth_bias(NmbEncoder *, float, float, float) { return true; }
bool nmb_render_set_line_width(NmbEncoder *, float) { return true; }
bool nmb_render_set_visibility_mode(NmbEncoder *, uint64_t, uint64_t) { return true; }
bool nmb_render_draw(NmbEncoder *, uint64_t, uint32_t, uint32_t, uint32_t, uint32_t) { return true; }
bool nmb_render_draw_indexed(NmbEncoder *, uint64_t, uint32_t, uint64_t, NmbBuffer *, uint64_t, uint32_t, int32_t, uint32_t) { return true; }
bool nmb_render_set_tessellation_factor_buffer(NmbEncoder *, NmbBuffer *, uint64_t, uint64_t) { return true; }
bool nmb_render_set_tessellation_factor_scale(NmbEncoder *, float) { return true; }
bool nmb_render_draw_patches(NmbEncoder *, uint32_t, uint32_t, uint32_t, NmbBuffer *, uint64_t, NmbBuffer *, uint64_t, uint32_t, uint32_t, NmbBuffer *, uint64_t) { return true; }
bool nmb_blit_copy_buffer(NmbEncoder *, NmbBuffer *, uint64_t, NmbBuffer *, uint64_t, uint64_t) { return true; }
bool nmb_blit_fill_buffer(NmbEncoder *, NmbBuffer *, uint64_t, uint64_t, uint8_t) { return true; }
bool nmb_blit_buffer_to_texture(NmbEncoder *, NmbBuffer *, uint64_t, uint64_t, uint64_t, const uint64_t[3], NmbTexture *, uint64_t, uint64_t, const uint64_t[3]) { return true; }
bool nmb_blit_texture_to_buffer(NmbEncoder *, NmbTexture *, uint64_t, uint64_t, const uint64_t[3], const uint64_t[3], NmbBuffer *, uint64_t, uint64_t, uint64_t) { return true; }
bool nmb_render_draw_indirect(NmbEncoder *, uint64_t, NmbBuffer *, uint64_t) { return true; }
bool nmb_render_draw_indexed_indirect(NmbEncoder *, uint64_t, uint64_t, NmbBuffer *, uint64_t, NmbBuffer *, uint64_t) { return true; }
bool nmb_blit_buffer_to_texture_options(NmbEncoder *, NmbBuffer *, uint64_t, uint64_t, uint64_t, const uint64_t[3], NmbTexture *, uint64_t, uint64_t, const uint64_t[3], uint64_t) { return true; }
bool nmb_blit_texture_to_buffer_options(NmbEncoder *, NmbTexture *, uint64_t, uint64_t, const uint64_t[3], const uint64_t[3], NmbBuffer *, uint64_t, uint64_t, uint64_t, uint64_t) { return true; }
bool nmb_blit_generate_mipmaps(NmbEncoder *, NmbTexture *) { return true; }
} // extern "C"

@interface NSObject (NBWave1PrivateQueries)
- (BOOL)supportsTexture2DMultisampleArray;
@end

#define CHECK(cond, msg) do { if (!(cond)) { std::fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, msg); return 1; } } while (0)

static id<MTLTexture> makeTex(id<MTLDevice> dev, NSUInteger samples) {
    auto *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:16 height:16 mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    d.sampleCount = samples;
    if (samples > 1) d.textureType = MTLTextureType2DMultisample;
    return [dev newTextureWithDescriptor:d];
}

static bool checkBlit(id<MTLCommandQueue> q, void (^encode)(id<MTLBlitCommandEncoder>),
                      const std::vector<TextureCopy> &expected, NSString *refusal = nil) {
    {
        std::lock_guard<std::mutex> lock(gRecLock);
        gTextureCopies.clear();
    }
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    encode(blit);
    [blit endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (refusal) {
        if (cb.status != MTLCommandBufferStatusError || ![cb.error.localizedDescription isEqualToString:refusal]) return false;
    } else if (cb.status != MTLCommandBufferStatusCompleted) return false;
    std::lock_guard<std::mutex> lock(gRecLock);
    return gTextureCopies == expected;
}

static bool checkRegion(id<MTLCommandQueue> q, id<MTLTexture> src, id<MTLTexture> dst, TextureCopy copy,
                        std::array<uint64_t, 3> expected, NSString *refusal = nil) {
    const auto s = copy.srcOrigin, d = copy.dstOrigin, z = copy.size;
    TextureCopy result = copy;
    result.size = expected;
    return checkBlit(q, ^(id<MTLBlitCommandEncoder> blit) {
        [blit copyFromTexture:src sourceSlice:copy.srcSlice sourceLevel:copy.srcLevel sourceOrigin:MTLOriginMake(s[0], s[1], s[2])
                   sourceSize:MTLSizeMake(z[0], z[1], z[2]) toTexture:dst destinationSlice:copy.dstSlice
             destinationLevel:copy.dstLevel destinationOrigin:MTLOriginMake(d[0], d[1], d[2])];
    }, refusal ? std::vector<TextureCopy>{} : std::vector<TextureCopy>{result}, refusal);
}

static int testTextureCopies(id<MTLDevice> dev, id<MTLCommandQueue> q) {
    auto *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                  width:32 height:32 mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    desc.mipmapLevelCount = 3;
    id<MTLTexture> src = [dev newTextureWithDescriptor:desc];
    desc.width = desc.height = 16;
    id<MTLTexture> small = [dev newTextureWithDescriptor:desc];
    CHECK(checkBlit(q, ^(id<MTLBlitCommandEncoder> b) {
        [b copyFromTexture:src toTexture:small];
    }, {{{16,16,1}, 0,1,0,0}, {{8,8,1}, 0,2,0,1}}), "whole copy starts at matching source mip");
    CHECK(checkBlit(q, ^(id<MTLBlitCommandEncoder> b) {
        [b copyFromTexture:small toTexture:src];
    }, {{{16,16,1}, 0,0,0,1}, {{8,8,1}, 0,1,0,2}}), "whole copy starts at matching destination mip");
    CHECK(checkBlit(q, ^(id<MTLBlitCommandEncoder> b) {
        [b copyFromTexture:src sourceSlice:0 sourceLevel:0 toTexture:small destinationSlice:0 destinationLevel:0
                sliceCount:1 levelCount:2];
    }, {}, @"texture copy mip dimensions differ"), "explicit range requires matching starting mips");

    desc.width = 30;
    desc.height = 28;
    id<MTLTexture> dst = [dev newTextureWithDescriptor:desc];
    // The last HEVC tile can request a full macroblock past the visible image.
    CHECK(checkRegion(q, src, dst, {{16,16,1}, 0,0,0,0, {18,16,0}, {16,16,0}}, {14,12,1}), "2D tile clipped to image");
    CHECK(checkRegion(q, src, dst, {{8,8,1}, 0,2,0,1, {1,0,0}, {6,8,0}}, {7,6,1}), "clip against distinct mip levels");
    CHECK(checkRegion(q, src, dst, {{UINT32_MAX,1,1}}, {30,1,1}), "largest bridge extent still clips");
    CHECK(checkBlit(q, ^(id<MTLBlitCommandEncoder> b) {
        [b copyFromTexture:src toTexture:dst];
    }, {}, @"texture copy mip dimensions differ"), "whole copy requires a matching base mip");

    desc.textureType = MTLTextureType3D;
    desc.depth = 8;
    id<MTLTexture> volume = [dev newTextureWithDescriptor:desc];
    desc.depth = 6;
    id<MTLTexture> target = [dev newTextureWithDescriptor:desc];
    CHECK(checkRegion(q, volume, target, {{8,8,4}, 0,1,0,1, {8,5,1}, {5,8,1}}, {7,6,2}), "3D mip clips all axes");
    CHECK(checkRegion(q, volume, target, {{8,8,0}}, {8,8,0}), "zero depth stays empty between 3D textures");

    NSString *bounds = @"texture copy argument out of bounds";
    const NSUInteger big = (NSUInteger)UINT32_MAX + 1;
    const TextureCopy invalid[] = {
        {{1,1,1}, 1,0,0,0}, {{1,1,1}, 0,0,1,0}, {{1,1,1}, 0,3,0,0}, {{1,1,1}, 0,0,0,3},
        {{1,1,1}, 0,1,0,0, {16,0,0}}, {{1,1,1}, 0,0,0,1, {}, {0,14,0}},
        {{1,1,1}, 0,0,0,0, {0,0,1}}, {{1,1,1}, 0,0,0,0, {}, {NSUIntegerMax,0,0}},
        {{big,1,1}}, {{1,big,1}}, {{1,1,big}}, {{0,big,1}}
    };
    for (const auto &bad : invalid) {
        CHECK(checkRegion(q, src, dst, bad, {}, bounds), "invalid copy refused before bridge");
    }
    CHECK(checkBlit(q, ^(id<MTLBlitCommandEncoder> b) {
        [b copyFromTexture:src sourceSlice:0 sourceLevel:0 toTexture:dst destinationSlice:0 destinationLevel:2
                sliceCount:1 levelCount:2];
    }, {}, @"texture copy range out of bounds"), "refuse entire invalid mip range");

    desc.textureType = MTLTextureType2D;
    desc.width = desc.height = 10;
    desc.depth = desc.mipmapLevelCount = 1;
    desc.pixelFormat = MTLPixelFormatASTC_4x4_LDR;
    id<MTLTexture> astc = [dev newTextureWithDescriptor:desc], other = [dev newTextureWithDescriptor:desc];
    NSString *block = @"texture copy is not block-aligned";
    CHECK(checkRegion(q, astc, other, {{3,4,1}}, {}, block), "interior partial block");
    CHECK(checkRegion(q, astc, other, {{4,4,1}, 0,0,0,0, {1,0,0}}, {}, block), "unaligned source");
    CHECK(checkRegion(q, astc, other, {{4,4,1}, 0,0,0,0, {}, {0,1,0}}, {}, block), "unaligned destination");
    CHECK(checkRegion(q, astc, other, {{4,4,1}, 0,0,0,0, {8,0,0}}, {}, block), "partial block only at source edge");
    CHECK(checkRegion(q, astc, other, {{4,4,1}, 0,0,0,0, {}, {0,8,0}}, {}, block), "partial block only at destination edge");
    CHECK(checkRegion(q, astc, other, {{4,4,1}, 0,0,0,0, {8,8,0}, {8,8,0}}, {2,2,1}), "both edges allow partial block");
    CHECK(checkRegion(q, astc, other, {{4,4,1}, 0,0,0,0, {4,0,0}, {0,4,0}}, {4,4,1}), "full ASTC block");

    desc.pixelFormat = MTLPixelFormatRGBA8Unorm;
    desc.height = 1;
    for (MTLTextureType type : {MTLTextureType1D, MTLTextureType1DArray}) {
        desc.textureType = type;
        id<MTLTexture> a = [dev newTextureWithDescriptor:desc], b = [dev newTextureWithDescriptor:desc];
        CHECK(checkRegion(q, a, b, {{11,0,0}}, {10,1,1}), "1D copy normalizes height and depth before clipping");
    }
    desc.height = desc.width;
    for (NSUInteger cubes : {1u, 2u}) {
        desc.textureType = cubes == 1 ? MTLTextureTypeCube : MTLTextureTypeCubeArray;
        desc.arrayLength = cubes;
        id<MTLTexture> a = [dev newTextureWithDescriptor:desc], b = [dev newTextureWithDescriptor:desc];
        std::vector<TextureCopy> faces;
        for (NSUInteger i = 0; i < cubes * 6; ++i) faces.push_back({{10,10,1}, i,0,i,0});
        CHECK(checkBlit(q, ^(id<MTLBlitCommandEncoder> blit) {
            [blit copyFromTexture:a toTexture:b];
        }, faces), "whole cube copy includes every face in order");
        CHECK(checkBlit(q, ^(id<MTLBlitCommandEncoder> blit) {
            [blit copyFromTexture:a sourceSlice:0 sourceLevel:0 toTexture:b destinationSlice:0
                 destinationLevel:0 sliceCount:cubes * 6 levelCount:1];
        }, faces), "explicit cube range includes every face in order");
        CHECK(checkBlit(q, ^(id<MTLBlitCommandEncoder> blit) {
            [blit copyFromTexture:a sourceSlice:cubes * 6 - 1 sourceLevel:0 toTexture:b destinationSlice:0
                 destinationLevel:0 sliceCount:2 levelCount:1];
        }, {}, @"texture copy range out of bounds"), "refuse entire invalid face range");
    }
    return 0;
}

@protocol CaptureSubmission
- (BOOL)commitAndWaitUntilSubmitted;
@end

int main() {
    @autoreleasepool {
        const bool single = !getenv("NATIVE_METAL_SINGLE_SAMPLE") || strcmp(getenv("NATIVE_METAL_SINGLE_SAMPLE"), "0") != 0;
        const bool honest = !getenv("METAL2VULKAN_HONEST_SAMPLES") || strcmp(getenv("METAL2VULKAN_HONEST_SAMPLES"), "0") != 0;
        const bool macOn = mockMacFamily();
        const bool waitSurf = !getenv("METAL2VULKAN_WAIT_SCHED_SURFACE") || strcmp(getenv("METAL2VULKAN_WAIT_SCHED_SURFACE"), "0") != 0;

        id<MTLDevice> dev = native_bridge_metal_open("mock", "/tmp", 0x4d3438, onMissing);
        CHECK(dev != nil, "device open");
        id<MTLCommandQueue> q = [dev newCommandQueue];
        CHECK(q != nil, "queue open");
        CHECK(testTextureCopies(dev, q) == 0, "texture copy regressions");

        // 1. 3D-3 (GAP-3 + GAP-1): family, featureSet, honest-samples
        CHECK([dev supportsFamily:(MTLGPUFamily)2001] == macOn, "Mac1 family");
        CHECK([dev supportsFamily:(MTLGPUFamily)2002] == macOn, "Mac2 family");
        CHECK([dev supportsFamily:(MTLGPUFamily)3003] == macOn, "Common3 family");
        CHECK(![dev supportsFamily:(MTLGPUFamily)1004], "Apple4 withheld");
        for (NSUInteger fs : {10000u, 10001u, 10003u, 10004u, 10005u})
            CHECK([dev supportsFeatureSet:(MTLFeatureSet)fs] == macOn, "macOS feature set");
        CHECK([dev supportsFeatureSet:(MTLFeatureSet)10002] == YES, "ReadWriteTextureTier2 feature set");

        CHECK([dev supportsTextureSampleCount:0] == NO, "0x sample count refused");
        CHECK([dev supportsTextureSampleCount:1] == YES, "1x sample count");
        const bool expect4x = !(single && honest);
        CHECK([dev supportsTextureSampleCount:2] == expect4x, "2x sample count honesty");
        CHECK([dev supportsTextureSampleCount:4] == expect4x, "4x sample count honesty");
        CHECK([dev supportsTextureSampleCount:8] == NO, "8x sample count unsupported");
        CHECK([(id)dev supportsTexture2DMultisampleArray] == expect4x, "2DMultisampleArray honesty");

        // 2. 3D-1: setDepthClipMode: forwarding + dedup + invalid refusal
        {
            id<MTLTexture> t = makeTex(dev, 1);
            id<MTLCommandBuffer> cb = [q commandBuffer];
            auto *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = t;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            gDepthClipModes.clear();
            [enc setDepthClipMode:MTLDepthClipModeClip];   // deduped against zero-init Clip
            [enc setDepthClipMode:MTLDepthClipModeClamp];  // forwarded: 1
            [enc setDepthClipMode:MTLDepthClipModeClamp];  // deduped
            [enc setDepthClipMode:MTLDepthClipModeClip];   // forwarded: 0
            [enc endEncoding];
            [cb commit]; [cb waitUntilCompleted];
            CHECK(cb.status == MTLCommandBufferStatusCompleted, "depth clip CB completed");
            CHECK(gDepthClipModes.size() == 2 && gDepthClipModes[0] == 1 && gDepthClipModes[1] == 0,
                  "depth clip mode dedup + forwarding");
        }
        {
            id<MTLTexture> t = makeTex(dev, 1);
            id<MTLCommandBuffer> cb = [q commandBuffer];
            auto *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = t;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            gDepthClipModes.clear();
            [enc setDepthClipMode:(MTLDepthClipMode)99]; // invalid: bypasses dedup, fails CB
            [enc endEncoding];
            [cb commit]; [cb waitUntilCompleted];
            CHECK(gDepthClipModes.size() == 1 && gDepthClipModes[0] == 99, "invalid depth clip forwarded");
            CHECK(cb.status == MTLCommandBufferStatusError, "invalid depth clip fails CB");
        }

        // 3. 3D-2 (GAP-2): StoreActionUnknown + setColorStoreAction:atIndex: (slot 0 + slot 1 with slot 0 nil!)
        {
            id<MTLTexture> src = makeTex(dev, 4), dst = makeTex(dev, 1);
            CHECK(src.sampleCount == (single ? 1u : 4u), "sampleCount matches single/msaa mode");

            // Case A: slot 1 (slot 0 nil!) + StoreActionUnknown -> setColorStoreAction:MultisampleResolve atIndex:1
            gColorStoreActions.clear(); gDepthStoreActions.clear(); gStencilStoreActions.clear();
            gBlitEncoders.store(0); gBlitCopies.store(0); gPassResolveTexNonNull.store(0);
            {
                id<MTLCommandBuffer> cb = [q commandBuffer];
                auto *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[1].texture = src;
                rp.colorAttachments[1].resolveTexture = dst;
                rp.colorAttachments[1].loadAction = MTLLoadActionClear;
                rp.colorAttachments[1].storeAction = MTLStoreActionUnknown;
                id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
                [enc setColorStoreAction:MTLStoreActionMultisampleResolve atIndex:1];
                [enc setDepthStoreAction:MTLStoreActionDontCare];
                [enc setStencilStoreAction:MTLStoreActionDontCare];
                [enc setColorStoreActionOptions:MTLStoreActionOptionNone atIndex:1];
                [enc setDepthStoreActionOptions:MTLStoreActionOptionNone];
                [enc setStencilStoreActionOptions:MTLStoreActionOptionNone];
                [enc endEncoding];
                [cb commit]; [cb waitUntilCompleted];
                CHECK(cb.status == MTLCommandBufferStatusCompleted, "slot1 Unknown->Resolve completed");
            }
            CHECK(gColorStoreActions.size() == 1 && gColorStoreActions[0].first == 1, "slot1 store action index");
            CHECK(gDepthStoreActions.size() == 1 && gDepthStoreActions[0] == MTLStoreActionDontCare, "depth store action");
            CHECK(gStencilStoreActions.size() == 1 && gStencilStoreActions[0] == MTLStoreActionDontCare, "stencil store action");
            if (single) {
                CHECK(gColorStoreActions[0].second == MTLStoreActionStore, "single-sample translates resolve to Store");
                CHECK(gBlitEncoders.load() == 1 && gBlitCopies.load() == 1, "single-sample slot1 blit emitted");
                CHECK(gPassResolveTexNonNull.load() == 0, "single-sample pass has no Vulkan resolve_texture");
            } else {
                CHECK(gColorStoreActions[0].second == MTLStoreActionMultisampleResolve, "MSAA forwards raw MultisampleResolve");
                CHECK(gBlitEncoders.load() == 0 && gBlitCopies.load() == 0, "MSAA uses hardware resolve, 0 blits");
                CHECK(gPassResolveTexNonNull.load() == 1, "MSAA pass passes resolve_texture");
            }

            // Case B: slot 1 + StoreActionUnknown -> setColorStoreAction:DontCare atIndex:1 (cancels blit under single-sample!)
            gColorStoreActions.clear(); gBlitEncoders.store(0); gBlitCopies.store(0);
            {
                id<MTLCommandBuffer> cb = [q commandBuffer];
                auto *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[1].texture = src;
                rp.colorAttachments[1].resolveTexture = dst;
                rp.colorAttachments[1].loadAction = MTLLoadActionClear;
                rp.colorAttachments[1].storeAction = MTLStoreActionUnknown;
                id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
                [enc setColorStoreAction:MTLStoreActionDontCare atIndex:1];
                [enc endEncoding];
                [cb commit]; [cb waitUntilCompleted];
            }
            CHECK(gColorStoreActions.size() == 1 && gColorStoreActions[0].first == 1 &&
                  gColorStoreActions[0].second == MTLStoreActionDontCare, "DontCare forwarded");
            CHECK(gBlitEncoders.load() == 0 && gBlitCopies.load() == 0, "DontCare suppresses blit encoder");
        }

        // 4. 3D-5 (GAP-5): waitUntilScheduled surface wait (non-WS, without deadlocking on blocked completedHandler)
        {
            IOSurfaceRef surf = IOSurfaceCreate((__bridge CFDictionaryRef)@{
                (id)kIOSurfaceWidth: @16, (id)kIOSurfaceHeight: @16,
                (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfaceBytesPerRow: @64,
                (id)kIOSurfacePixelFormat: @((uint32_t)0x42475241),
            });
            auto *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:16 height:16 mipmapped:NO];
            sd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            id<MTLTexture> surfTex = [dev newTextureWithDescriptor:sd iosurface:surf plane:0];
            CHECK(surfTex != nil, "IOSurface texture");

            auto entered = dispatch_semaphore_create(0), release = dispatch_semaphore_create(0);
            auto returned = dispatch_semaphore_create(0);
            gWaitCalls.store(0); gWaitScheduledCalls.store(0);

            id<MTLCommandBuffer> cb = [q commandBuffer];
            [cb addCompletedHandler:^(id<MTLCommandBuffer>) {
                dispatch_semaphore_signal(entered);
                dispatch_semaphore_wait(release, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
            }];
            auto *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = surfTex;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            [enc endEncoding];
            [cb commit];
            CHECK(dispatch_semaphore_wait(entered, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0, "completedHandler entered");
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                [cb waitUntilScheduled];
                dispatch_semaphore_signal(returned);
            });
            const bool noDeadlock = dispatch_semaphore_wait(returned, dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC)) == 0;
            dispatch_semaphore_signal(release);
            CHECK(noDeadlock, "waitUntilScheduled must NOT deadlock on blocked completedHandler");
            CHECK(gWaitScheduledCalls.load() == 1, "wait_scheduled called");
            const bool isWS = strcmp(getprogname(), "WindowServer") == 0;
            CHECK(gWaitCalls.load() == ((waitSurf && !isWS) ? 1u : 0u), "waitUntilScheduled surface GPU wait matches toggle + non-WS guard");
            [cb waitUntilCompleted];

            // Only captured writes require completion in WindowServer. Use the same
            // surface for both roles so a stale name cannot choose the wait policy.
            const struct { NSString *name; bool capture; bool fail; } cases[] = {
                {@"CA Framebuffer", false, false},
                {@"SL.987:CaptureSurface", true, false},
                {@"SL.987:CaptureSurfacePreview", false, false},
                {@"Other:CaptureSurface", false, false},
                {@"SL.42:CaptureSurface", true, true},
            };
            for (const auto &test : cases) {
                IOSurfaceSetValue(surf, kIOSurfaceName, (__bridge CFStringRef)test.name);
                id<MTLCommandBuffer> snapshot = [q commandBuffer];
                id<MTLRenderCommandEncoder> pass = [snapshot renderCommandEncoderWithDescriptor:rp];
                [pass endEncoding];
                gWaitCalls.store(0);
                gWaitScheduledCalls.store(0);
                const bool failWait = isWS && waitSurf && test.fail;
                gWaitResult.store(failWait ? -1 : 0);
                BOOL success = [(id<CaptureSubmission>)snapshot commitAndWaitUntilSubmitted];
                gWaitResult.store(0);
                CHECK(success == !failWait, "capture propagates a GPU wait failure");
                CHECK(gWaitScheduledCalls.load() == 1, "submission must wait for scheduling once");
                const bool needsWait = waitSurf && (!isWS || test.capture);
                CHECK(gWaitCalls.load() == (needsWait ? 1u : 0u), "capture completion and display scheduling");
                [snapshot waitUntilCompleted];
            }
            CFRelease(surf);

            // 4b. M3-4A: kernel kAGXParamsSurfaceLockWaits + "IOSurfID" + Guardrails A1/A2/A3
            if (waitSurf && !isWS) {
                native_bridge_metal_set_surface_lock_waits_for_test(true, mockSetSurfaceId);
                native_bridge_metal_set_wait_sched_surface_mode_for_test(1);
                gManifestIncomplete.store(false);
                gSetSurfaceIdReturn.store(1);
                gSetSurfaceIdCalls.store(0);

                // (i) Single-plane registered IOSurface + complete manifest => skips waitUntilCompleted
                IOSurfaceRef sp = IOSurfaceCreate((__bridge CFDictionaryRef)@{
                    (id)kIOSurfaceWidth: @16, (id)kIOSurfaceHeight: @16,
                    (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfaceBytesPerRow: @64,
                    (id)kIOSurfacePixelFormat: @((uint32_t)0x42475241),
                });
                const uint32_t spId = IOSurfaceGetID(sp);
                id<MTLTexture> spTex = [dev newTextureWithDescriptor:sd iosurface:sp plane:0];
                CHECK(spTex != nil, "M3-4A single-plane IOSurface texture");
                CHECK(gSetSurfaceIdCalls.load() == 1 && gLastSetSurfaceMem.load() == gHostImportMemHandle.load() &&
                      gLastSetSurfaceId.load() == spId && spId != 0,
                      "M3-4A registered IOSurfID on import before first submit");
                {
                    auto *rpSp = [MTLRenderPassDescriptor renderPassDescriptor];
                    rpSp.colorAttachments[0].texture = spTex;
                    rpSp.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rpSp.colorAttachments[0].storeAction = MTLStoreActionStore;
                    id<MTLCommandBuffer> cbSp = [q commandBuffer];
                    id<MTLRenderCommandEncoder> encSp = [cbSp renderCommandEncoderWithDescriptor:rpSp];
                    [encSp endEncoding];
                    gWaitCalls.store(0); gWaitScheduledCalls.store(0);
                    [cbSp commit];
                    [cbSp waitUntilScheduled];
                    CHECK(gWaitScheduledCalls.load() == 1, "M3-4A wait_scheduled called");
                    CHECK(gWaitCalls.load() == 0, "M3-4A single-plane SurfaceLockWaits skips sync waitUntilCompleted");
                    [cbSp waitUntilCompleted];
                }

                // (ii) Kill-switch mode=2 forces legacy sync wait even with SurfaceLockWaits=1
                native_bridge_metal_set_wait_sched_surface_mode_for_test(2);
                {
                    auto *rpSp = [MTLRenderPassDescriptor renderPassDescriptor];
                    rpSp.colorAttachments[0].texture = spTex;
                    rpSp.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rpSp.colorAttachments[0].storeAction = MTLStoreActionStore;
                    id<MTLCommandBuffer> cb2 = [q commandBuffer];
                    id<MTLRenderCommandEncoder> enc2 = [cb2 renderCommandEncoderWithDescriptor:rpSp];
                    [enc2 endEncoding];
                    gWaitCalls.store(0);
                    [cb2 commit]; [cb2 waitUntilScheduled];
                    CHECK(gWaitCalls.load() == 1, "M3-4A mode=2 kill-switch forces sync wait");
                    [cb2 waitUntilCompleted];
                }
                native_bridge_metal_set_wait_sched_surface_mode_for_test(1);

                // (iii) Guardrail A1: incomplete manifest conservatively falls back to sync wait
                gManifestIncomplete.store(true);
                {
                    auto *rpSp = [MTLRenderPassDescriptor renderPassDescriptor];
                    rpSp.colorAttachments[0].texture = spTex;
                    rpSp.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rpSp.colorAttachments[0].storeAction = MTLStoreActionStore;
                    id<MTLCommandBuffer> cbInc = [q commandBuffer];
                    id<MTLRenderCommandEncoder> encInc = [cbInc renderCommandEncoderWithDescriptor:rpSp];
                    [encInc endEncoding];
                    gWaitCalls.store(0);
                    [cbInc commit]; [cbInc waitUntilScheduled];
                    CHECK(gWaitCalls.load() == 1, "M3-4A incomplete manifest falls back to sync wait");
                    [cbInc waitUntilCompleted];
                }
                gManifestIncomplete.store(false);

                // (iv) Guardrail A2: failed SetMetadata (setSurfaceId returns 0) falls back to sync wait
                gSetSurfaceIdReturn.store(0);
                IOSurfaceRef spFail = IOSurfaceCreate((__bridge CFDictionaryRef)@{
                    (id)kIOSurfaceWidth: @16, (id)kIOSurfaceHeight: @16,
                    (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfaceBytesPerRow: @64,
                    (id)kIOSurfacePixelFormat: @((uint32_t)0x42475241),
                });
                id<MTLTexture> spFailTex = [dev newTextureWithDescriptor:sd iosurface:spFail plane:0];
                {
                    auto *rpF = [MTLRenderPassDescriptor renderPassDescriptor];
                    rpF.colorAttachments[0].texture = spFailTex;
                    rpF.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rpF.colorAttachments[0].storeAction = MTLStoreActionStore;
                    id<MTLCommandBuffer> cbF = [q commandBuffer];
                    id<MTLRenderCommandEncoder> encF = [cbF renderCommandEncoderWithDescriptor:rpF];
                    [encF endEncoding];
                    gWaitCalls.store(0);
                    [cbF commit]; [cbF waitUntilScheduled];
                    CHECK(gWaitCalls.load() == 1, "M3-4A unregistered IOSurfID falls back to sync wait");
                    [cbF waitUntilCompleted];
                }
                gSetSurfaceIdReturn.store(1);

                // (v) Guardrail A3 + OPEN-1: multi-plane YCbCr IOSurface MUST NOT register IOSurfID,
                //     preserves sync wait, and advances seed on 6 consecutive GPU writes!
                const uint32_t setCallsBeforeYuv = gSetSurfaceIdCalls.load();
                IOSurfaceRef yuv = IOSurfaceCreate((__bridge CFDictionaryRef)@{
                    (id)kIOSurfaceWidth: @16, (id)kIOSurfaceHeight: @16,
                    (id)kIOSurfacePixelFormat: @((uint32_t)0x34323076), // '420v'
                    (id)kIOSurfacePlaneInfo: @[
                        @{ (id)kIOSurfacePlaneWidth: @16, (id)kIOSurfacePlaneHeight: @16,
                           (id)kIOSurfacePlaneBytesPerElement: @1, (id)kIOSurfacePlaneBytesPerRow: @64,
                           (id)kIOSurfacePlaneOffset: @0, (id)kIOSurfacePlaneSize: @1024 },
                        @{ (id)kIOSurfacePlaneWidth: @8, (id)kIOSurfacePlaneHeight: @8,
                           (id)kIOSurfacePlaneBytesPerElement: @2, (id)kIOSurfacePlaneBytesPerRow: @64,
                           (id)kIOSurfacePlaneOffset: @1024, (id)kIOSurfacePlaneSize: @512 },
                    ],
                });
                CHECK(yuv != nullptr && IOSurfaceGetPlaneCount(yuv) >= 2, "M3-4A multi-plane 420v IOSurface created");
                auto *yd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:16 height:16 mipmapped:NO];
                yd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
                id<MTLTexture> yTex = [dev newTextureWithDescriptor:yd iosurface:yuv plane:0];
                CHECK(yTex != nil, "M3-4A multi-plane YCbCr texture created");
                CHECK(gSetSurfaceIdCalls.load() == setCallsBeforeYuv,
                      "OPEN-1 multi-plane YCbCr must NOT register IOSurfID (keeps AvoidSync seed bump fast)");
                const uint32_t yuvSeed0 = IOSurfaceGetSeed(yuv);
                for (int round = 0; round < 6; ++round) {
                    auto *rpY = [MTLRenderPassDescriptor renderPassDescriptor];
                    rpY.colorAttachments[0].texture = yTex;
                    rpY.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rpY.colorAttachments[0].storeAction = MTLStoreActionStore;
                    id<MTLCommandBuffer> cbY = [q commandBuffer];
                    id<MTLRenderCommandEncoder> encY = [cbY renderCommandEncoderWithDescriptor:rpY];
                    [encY endEncoding];
                    gWaitCalls.store(0);
                    [cbY commit]; [cbY waitUntilScheduled];
                    CHECK(gWaitCalls.load() == 1, "M3-4A multi-plane YCbCr preserves sync wait");
                    [cbY waitUntilCompleted];
                }
                CHECK(IOSurfaceGetSeed(yuv) == yuvSeed0 + 6, "OPEN-1 6 consecutive YCbCr writes advance seed 6 times");
                CFRelease(yuv);

                // (vi) OPEN-1 Red->Green: single-plane registered IOSurface under kernel Opd2515AgxSurface
                //      model (AvoidSync refused with kIOReturnCannotLock while GPU cache is current) MUST
                //      fall back to plain write lock post-completion, advance seed 6 times, and NEVER call
                //      IOSurfaceUnlock after a failed IOSurfaceLock!
                gSimCurrentSurf.store(sp, std::memory_order_release);
                gSimAvoidSyncRefused.store(0);
                gSimPlainLockOk.store(0);
                gSimActiveLocks.store(0);
                gSimBadUnlocks.store(0);
                native_bridge_metal_set_surface_lock_hooks_for_test(simSurfaceLock, simSurfaceUnlock);
                const uint32_t spSeed0 = IOSurfaceGetSeed(sp);
                for (int round = 0; round < 6; ++round) {
                    gSimCacheCurrent.store(true, std::memory_order_release);
                    auto *rpSp = [MTLRenderPassDescriptor renderPassDescriptor];
                    rpSp.colorAttachments[0].texture = spTex;
                    rpSp.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rpSp.colorAttachments[0].storeAction = MTLStoreActionStore;
                    id<MTLCommandBuffer> cbSp = [q commandBuffer];
                    id<MTLRenderCommandEncoder> encSp = [cbSp renderCommandEncoderWithDescriptor:rpSp];
                    [encSp endEncoding];
                    gWaitCalls.store(0);
                    [cbSp commit];
                    [cbSp waitUntilScheduled];
                    CHECK(gWaitCalls.load() == 0, "OPEN-1 single-plane still skips waitUntilCompleted on waitUntilScheduled");
                    [cbSp waitUntilCompleted];
                }
                CHECK(gSimAvoidSyncRefused.load() == 6, "OPEN-1 mock kernel refused AvoidSync 6 times");
                CHECK(gSimPlainLockOk.load() == 6, "OPEN-1 fallback plain write lock succeeded 6 times");
                CHECK(gSimBadUnlocks.load() == 0, "OPEN-1 zero mismatched IOSurfaceUnlock calls on failed lock");
                CHECK(IOSurfaceGetSeed(sp) == spSeed0 + 6, "OPEN-1 registered single-plane seed advanced 6 times");
                native_bridge_metal_set_surface_lock_hooks_for_test(nullptr, nullptr);
                gSimCurrentSurf.store(nullptr, std::memory_order_release);

                // (vii) Texture view inherits surfaceIdRegistered; blit write skips sync wait; useHeap: falls back to sync wait
                id<MTLTexture> spView = [spTex newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm];
                CHECK(spView != nil, "M3-4A texture view created");
                {
                    auto *rpV = [MTLRenderPassDescriptor renderPassDescriptor];
                    rpV.colorAttachments[0].texture = spView;
                    rpV.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rpV.colorAttachments[0].storeAction = MTLStoreActionStore;
                    id<MTLCommandBuffer> cbV = [q commandBuffer];
                    id<MTLRenderCommandEncoder> encV = [cbV renderCommandEncoderWithDescriptor:rpV];
                    [encV endEncoding];
                    gWaitCalls.store(0);
                    [cbV commit]; [cbV waitUntilScheduled];
                    CHECK(gWaitCalls.load() == 0, "M3-4A texture view inherits surfaceIdRegistered and skips sync wait");
                    [cbV waitUntilCompleted];
                }
                {
                    id<MTLTexture> srcTex = makeTex(dev, 1);
                    id<MTLCommandBuffer> cbBlit = [q commandBuffer];
                    id<MTLBlitCommandEncoder> blit = [cbBlit blitCommandEncoder];
                    [blit copyFromTexture:srcTex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
                               sourceSize:MTLSizeMake(16,16,1) toTexture:spTex destinationSlice:0 destinationLevel:0
                        destinationOrigin:MTLOriginMake(0,0,0)];
                    [blit endEncoding];
                    gWaitCalls.store(0);
                    [cbBlit commit]; [cbBlit waitUntilScheduled];
                    CHECK(gWaitCalls.load() == 0, "M3-4A registered blit write skips sync wait");
                    [cbBlit waitUntilCompleted];
                }
                {
                    MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
                    hd.size = 4096;
                    hd.storageMode = MTLStorageModePrivate;
                    id<MTLHeap> heap = [dev newHeapWithDescriptor:hd];
                    CHECK(heap != nil, "M3-4A heap created");
                    auto *rpH = [MTLRenderPassDescriptor renderPassDescriptor];
                    rpH.colorAttachments[0].texture = spTex;
                    rpH.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rpH.colorAttachments[0].storeAction = MTLStoreActionStore;
                    id<MTLCommandBuffer> cbH = [q commandBuffer];
                    id<MTLRenderCommandEncoder> encH = [cbH renderCommandEncoderWithDescriptor:rpH];
                    [encH useHeap:heap];
                    [encH endEncoding];
                    gWaitCalls.store(0);
                    [cbH commit]; [cbH waitUntilScheduled];
                    CHECK(gWaitCalls.load() == 1, "M3-4A useHeap: conservatively falls back to sync wait");
                    [cbH waitUntilCompleted];
                }

                // (viii) M3-4B + Phase 2 Guardrail B1: completion throttle + 128-entry cap + pendingBytes cap + zero-prune hit path
                // Run the 8-CB completion throttle check FIRST with grace_ms=2500 on an empty held map
                // BEFORE any 500 ms background timer is armed, so ASan runs are 100% deterministic.
                native_bridge_metal_set_hold_grace_ms(2500);
                native_bridge_metal_relieve_memory();
                CHECK(native_bridge_metal_held_import_count_for_test() == 0, "M3-4B baseline held imports empty");
                // Non-render-server host test defaults to 128 MiB client pending cap.
                CHECK(native_bridge_metal_held_bytes_cap_for_test() == 128ULL * 1024ULL * 1024ULL,
                      "Phase 2 default client pendingBytes cap is 128 MiB");
                {
                    const uint64_t prunesBeforeCbBurst = native_bridge_metal_prune_count_for_test();
                    for (int i = 0; i < 8; ++i) {
                        id<MTLCommandBuffer> cbBurst = [q commandBuffer];
                        [cbBurst commit];
                        [cbBurst waitUntilCompleted];
                    }
                    const uint64_t prunesDuringBurst = native_bridge_metal_prune_count_for_test() - prunesBeforeCbBurst;
                    CHECK(prunesDuringBurst <= 1, "Phase 2 completion prune throttled to <=1 during 8-CB burst");
                }
                native_bridge_metal_set_hold_grace_ms(500);
                @autoreleasepool {
                    for (int i = 0; i < 134; ++i) {
                        IOSurfaceRef sTmp = IOSurfaceCreate((__bridge CFDictionaryRef)@{
                            (id)kIOSurfaceWidth: @16, (id)kIOSurfaceHeight: @16,
                            (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfaceBytesPerRow: @64,
                            (id)kIOSurfacePixelFormat: @((uint32_t)0x42475241),
                        });
                        id<MTLTexture> tTmp = [dev newTextureWithDescriptor:sd iosurface:sTmp plane:0];
                        CHECK(tTmp != nil, "M3-4B held import texture");
                        CFRelease(sTmp);
                    }
                }
                native_bridge_metal_trim_surface_imports();
                const size_t heldAfter134 = native_bridge_metal_held_import_count_for_test();
                CHECK(heldAfter134 == 128, "M3-4B 134 idle imports capped at exactly 128");
                // Phase 2: surfaceBuffer() cache HIT must NOT trigger full-map pruneHeldImports() scan.
                @autoreleasepool {
                    id<MTLTexture> tHit0 = [dev newTextureWithDescriptor:sd iosurface:sp plane:0];
                    CHECK(tHit0 != nil, "Phase 2 prime hit surface");
                    const uint64_t prunesBeforeHits = native_bridge_metal_prune_count_for_test();
                    for (int i = 0; i < 16; ++i) {
                        id<MTLTexture> tHitN = [dev newTextureWithDescriptor:sd iosurface:sp plane:0];
                        CHECK(tHitN != nil, "Phase 2 repeat hit surface");
                    }
                    CHECK(native_bridge_metal_prune_count_for_test() == prunesBeforeHits,
                          "Phase 2 surfaceBuffer cache hits perform 0 full-map prunes");
                }
                // Tighten bytes cap to 4096 bytes and trigger explicit trim: must evict down to <= 4096 B immediately.
                native_bridge_metal_set_held_bytes_cap_for_test(4096);
                native_bridge_metal_trim_surface_imports();
                CHECK(native_bridge_metal_held_import_count_for_test() <= 4, "M3-4B pendingBytes cap evicted excess idle imports");
                native_bridge_metal_set_held_bytes_cap_for_test(0);
                native_bridge_metal_relieve_memory();
                CHECK(native_bridge_metal_held_import_count_for_test() == 0, "M3-4B memory pressure flushes ALL held imports");
                native_bridge_metal_set_hold_grace_ms(0);
                // Phase 2: supportsFamily: wait-free cache consistency across repeated queries.
                {
                    const MTLGPUFamily fams[] = {
                        MTLGPUFamilyApple1, MTLGPUFamilyApple2, MTLGPUFamilyApple3,
                        MTLGPUFamilyApple4, MTLGPUFamilyMac2, MTLGPUFamilyCommon3,
                    };
                    for (MTLGPUFamily f : fams) {
                        const BOOL first = [dev supportsFamily:f];
                        const BOOL second = [dev supportsFamily:f];
                        CHECK(first == second, "Phase 2 supportsFamily wait-free cache matches first answer");
                    }
                }

                CFRelease(spFail);
                CFRelease(sp);
                native_bridge_metal_set_wait_sched_surface_mode_for_test(-1);
                native_bridge_metal_set_surface_lock_waits_for_test(false, nullptr);
            }
        }

        // 5. GAP-4 Tier 4A: intra-process MTLSharedEventHandle round-trip + dealloc weak invalidation
        CHECK(gMissingCalls.load() == 0, "zero missing calls before shared-event stale check");
        MTLSharedEventHandle *staleHandle = nil;
        @autoreleasepool {
            id<MTLSharedEvent> ev = [dev newSharedEvent];
            CHECK(ev != nil, "newSharedEvent");
            ev.label = @"m48-tier4a";
            ev.signaledValue = 42;
            MTLSharedEventHandle *h = [ev newSharedEventHandle];
            CHECK(h != nil, "newSharedEventHandle non-nil");
            CHECK([h.label isEqualToString:@"m48-tier4a"], "handle copied label");
            id<MTLSharedEvent> imp = [dev newSharedEventWithHandle:h];
            CHECK(imp == ev, "intra-process import returns exact NBSharedEvent");
            CHECK(imp.signaledValue == 42, "shared signaledValue matches");
            imp.signaledValue = 99;
            CHECK(ev.signaledValue == 99, "signaledValue mutation shared");
            CHECK(gMissingCalls.load() == 0, "intra-process handle has zero gMissing");
            staleHandle = h;
        }
        // Original event is now deallocated; stale handle must safely miss without UAF and log gMissing once.
        id<MTLSharedEvent> afterDealloc = [dev newSharedEventWithHandle:staleHandle];
        CHECK(afterDealloc == nil, "stale handle returns nil after owner dealloc");
        CHECK(gMissingCalls.load() == 1, "stale/foreign handle logs gMissing once");
        staleHandle = nil;

        // 6. P0-B1: surfaceBuffer registers live IOSurfaceGetSeed callback (raw no-copy does NOT),
        // and [NBTexture replaceRegion:] bumps kernel-global IOSurfaceGetSeed() strictly AFTER nmb_texture_replace().
        {
            const uint32_t regsBefore = gSeedSourceRegistrations.load();
            void *rawPages = nullptr;
            CHECK(posix_memalign(&rawPages, 4096, 4096) == 0 && rawPages != nullptr, "alloc raw pages");
            id<MTLBuffer> rawBuf = [dev newBufferWithBytesNoCopy:rawPages length:4096 options:MTLResourceStorageModeShared deallocator:^(void *p, NSUInteger){ free(p); }];
            CHECK(rawBuf != nil, "raw no-copy buffer");
            CHECK(gSeedSourceRegistrations.load() == regsBefore, "non-IOSurface no-copy buffer must NOT register seed source");

            IOSurfaceRef surf = IOSurfaceCreate((__bridge CFDictionaryRef)@{
                (id)kIOSurfaceWidth: @16, (id)kIOSurfaceHeight: @16,
                (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfaceBytesPerRow: @64,
                (id)kIOSurfacePixelFormat: @((uint32_t)0x42475241),
            });
            auto *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:16 height:16 mipmapped:NO];
            sd.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
            id<MTLTexture> surfTex = [dev newTextureWithDescriptor:sd iosurface:surf plane:0];
            CHECK(surfTex != nil, "P0-B1 IOSurface texture");
            CHECK(gSeedSourceRegistrations.load() == regsBefore + 1 && gLastSeedFn != nullptr && gLastSeedCtx != nullptr,
                  "IOSurface buffer registered live seed callback");
            const uint32_t seedBefore = IOSurfaceGetSeed(surf);
            CHECK(gLastSeedFn(gLastSeedCtx) == seedBefore, "live seed callback returns exact IOSurfaceGetSeed");

            uint32_t px[16 * 16] = {};
            gReplaceCalls.store(0);
            gSeedDuringReplace.store(UINT32_MAX);
            [surfTex replaceRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0 withBytes:px bytesPerRow:64];
            const uint32_t seedAfter = IOSurfaceGetSeed(surf);
            CHECK(gReplaceCalls.load() == 1, "nmb_texture_replace called");
            CHECK(gSeedDuringReplace.load() == seedBefore, "IOSurface seed must NOT be bumped before copy completes");
            CHECK(seedAfter != seedBefore, "replaceRegion on IOSurface bumps kernel-global IOSurfaceGetSeed post-copy");
            CHECK(gLastSeedFn(gLastSeedCtx) == seedAfter, "live seed callback reflects post-replaceRegion seed");
            surfTex = nil;
            rawBuf = nil;
            CFRelease(surf);
        }

        // 7. GPU-written IOSurface seed coherence (e.g. VTMetalTransferSession -> WindowServer YCbCr):
        //    - Render store / Blit dst bump IOSurfaceGetSeed once per distinct IOSurface on completion.
        //    - Render DontCare, fragment-sampled MTLTextureUsageUnknown, and uncommitted CBs do NOT bump seed.
        {
            IOSurfaceRef dstSurf = IOSurfaceCreate((__bridge CFDictionaryRef)@{
                (id)kIOSurfaceWidth: @16, (id)kIOSurfaceHeight: @16,
                (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfaceBytesPerRow: @64,
                (id)kIOSurfacePixelFormat: @((uint32_t)0x42475241),
            });
            IOSurfaceRef srcSurf = IOSurfaceCreate((__bridge CFDictionaryRef)@{
                (id)kIOSurfaceWidth: @16, (id)kIOSurfaceHeight: @16,
                (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfaceBytesPerRow: @64,
                (id)kIOSurfacePixelFormat: @((uint32_t)0x42475241),
            });
            auto *dstDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:16 height:16 mipmapped:NO];
            dstDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            id<MTLTexture> dstTex0 = [dev newTextureWithDescriptor:dstDesc iosurface:dstSurf plane:0];
            id<MTLTexture> dstTex1 = [dev newTextureWithDescriptor:dstDesc iosurface:dstSurf plane:0];
            auto *srcDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:16 height:16 mipmapped:NO];
            srcDesc.usage = MTLTextureUsageUnknown;
            id<MTLTexture> srcTex = [dev newTextureWithDescriptor:srcDesc iosurface:srcSurf plane:0];
            CHECK(dstTex0 != nil && dstTex1 != nil && srcTex != nil, "seed-coherence IOSurface textures");

            // 7a. Render pass storing to two textures on the SAME IOSurface + sampling srcTex(Unknown):
            //     dstSurf bumps by exactly 1; srcSurf does NOT bump.
            const uint32_t dstSeed0 = IOSurfaceGetSeed(dstSurf);
            const uint32_t srcSeed0 = IOSurfaceGetSeed(srcSurf);
            {
                id<MTLCommandBuffer> cb = [q commandBuffer];
                auto *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = dstTex0;
                rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                rp.colorAttachments[1].texture = dstTex1;
                rp.colorAttachments[1].loadAction = MTLLoadActionClear;
                rp.colorAttachments[1].storeAction = MTLStoreActionStore;
                id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
                [enc setFragmentTexture:srcTex atIndex:0];
                [enc endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
            }
            const uint32_t dstSeed1 = IOSurfaceGetSeed(dstSurf);
            const uint32_t srcSeed1 = IOSurfaceGetSeed(srcSurf);
            CHECK(dstSeed1 == dstSeed0 + 1, "render store bumps written IOSurface seed exactly once (deduped)");
            CHECK(srcSeed1 == srcSeed0, "fragment-sampled MTLTextureUsageUnknown IOSurface must NOT bump seed");

            // 7a-view. Texture view derived from MTLTextureUsageUnknown IOSurface inherits usageWasUnknown:
            //          fragment sampling must NOT bump seed; compute binding MUST bump seed; explicit ShaderWrite
            //          at fragment stage MUST bump seed (guards PR #15 0x17 normalization vs seed coherence).
            {
                id<MTLTexture> srcView = [srcTex newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm];
                CHECK(srcView != nil, "usageWasUnknown texture view");
                const uint32_t viewSeed0 = IOSurfaceGetSeed(srcSurf);
                {
                    id<MTLCommandBuffer> cb = [q commandBuffer];
                    auto *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                    rp.colorAttachments[0].texture = dstTex0;
                    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rp.colorAttachments[0].storeAction = MTLStoreActionDontCare;
                    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
                    [enc setFragmentTexture:srcView atIndex:0];
                    [enc endEncoding];
                    [cb commit];
                    [cb waitUntilCompleted];
                }
                CHECK(IOSurfaceGetSeed(srcSurf) == viewSeed0,
                      "fragment-sampled view of MTLTextureUsageUnknown IOSurface must NOT bump seed");
                {
                    id<MTLCommandBuffer> cb = [q commandBuffer];
                    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
                    CHECK(ce != nil, "computeCommandEncoder for usageWasUnknown test");
                    [ce setTexture:srcView atIndex:0];
                    [ce endEncoding];
                    [cb commit];
                    [cb waitUntilCompleted];
                }
                CHECK(IOSurfaceGetSeed(srcSurf) == viewSeed0 + 1,
                      "compute-bound view of MTLTextureUsageUnknown IOSurface MUST bump seed");

                auto *wrDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:16 height:16 mipmapped:NO];
                wrDesc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                id<MTLTexture> wrTex = [dev newTextureWithDescriptor:wrDesc iosurface:srcSurf plane:0];
                CHECK(wrTex != nil, "explicit ShaderWrite IOSurface texture");
                const uint32_t wrSeed0 = IOSurfaceGetSeed(srcSurf);
                {
                    id<MTLCommandBuffer> cb = [q commandBuffer];
                    auto *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                    rp.colorAttachments[0].texture = dstTex0;
                    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rp.colorAttachments[0].storeAction = MTLStoreActionDontCare;
                    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
                    [enc setFragmentTexture:wrTex atIndex:0];
                    [enc endEncoding];
                    [cb commit];
                    [cb waitUntilCompleted];
                }
                CHECK(IOSurfaceGetSeed(srcSurf) == wrSeed0 + 1,
                      "explicit ShaderWrite IOSurface bound at fragment stage MUST bump seed");
            }

            // 7b. Blit copy into dstSurf bumps dstSurf seed (and not srcSurf).
            const uint32_t srcSeedBeforeBlit = IOSurfaceGetSeed(srcSurf);
            {
                id<MTLCommandBuffer> cb = [q commandBuffer];
                id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
                [blit copyFromTexture:srcTex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                           sourceSize:MTLSizeMake(16, 16, 1) toTexture:dstTex0 destinationSlice:0
                     destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                [blit endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
            }
            const uint32_t dstSeed2 = IOSurfaceGetSeed(dstSurf);
            CHECK(dstSeed2 == dstSeed1 + 1, "blit destination IOSurface bumps seed on completion");
            CHECK(IOSurfaceGetSeed(srcSurf) == srcSeedBeforeBlit, "blit source IOSurface must NOT bump seed");

            auto *rgba = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                           width:16 height:16 mipmapped:NO];
            id<MTLTexture> srcRGBA = [dev newTextureWithDescriptor:rgba iosurface:srcSurf plane:0];
            id<MTLTexture> dstRGBA = [dev newTextureWithDescriptor:rgba iosurface:dstSurf plane:0];
            CHECK(checkRegion(q, srcRGBA, dstRGBA, {{1,1,0}}, {1,1,1}), "2D zero depth becomes one");
            CHECK(IOSurfaceGetSeed(dstSurf) == dstSeed2 + 1, "normalized 2D copy bumps destination seed");
            CHECK(checkRegion(q, srcRGBA, dstRGBA, {{17,1,0}}, {16,1,1}), "normalize 2D depth before clipping");
            const uint32_t dstSeed3 = IOSurfaceGetSeed(dstSurf);
            CHECK(dstSeed3 == dstSeed2 + 2, "clipped 2D copy bumps destination seed");
            const TextureCopy emptyCopies[] = {{{0,1,1}}, {{0,17,1}}, {{17,0,1}}, {{0,1,1}, 0,0,0,0, {16,0,0}, {16,0,0}}};
            for (const auto &empty : emptyCopies) {
                CHECK(checkRegion(q, srcRGBA, dstRGBA, empty, empty.size), "empty copy reaches bridge unclipped");
                CHECK(IOSurfaceGetSeed(dstSurf) == dstSeed3, "empty copy leaves destination seed unchanged");
            }
            CHECK(checkRegion(q, srcRGBA, dstRGBA, {{0,1,1}, 0,0,0,0, {17,0,0}}, {}, @"texture copy argument out of bounds"),
                  "empty copy past the mip boundary is refused");
            CHECK(IOSurfaceGetSeed(dstSurf) == dstSeed3, "refused empty copy leaves destination seed unchanged");

            // 7c. Render pass with MTLStoreActionDontCare does NOT bump seed.
            {
                id<MTLCommandBuffer> cb = [q commandBuffer];
                auto *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = dstTex0;
                rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                rp.colorAttachments[0].storeAction = MTLStoreActionDontCare;
                id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
                [enc endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
            }
            CHECK(IOSurfaceGetSeed(dstSurf) == dstSeed3, "MTLStoreActionDontCare does NOT bump IOSurface seed");

            // 7d. Uncommitted command buffer dropped without commit does NOT bump seed and leaks zero refs.
            @autoreleasepool {
                id<MTLCommandBuffer> cb = [q commandBuffer];
                auto *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = dstTex0;
                rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
                [enc endEncoding];
            }
            CHECK(IOSurfaceGetSeed(dstSurf) == dstSeed3, "uncommitted CB drop does NOT bump IOSurface seed");

            dstTex0 = nil; dstTex1 = nil; srcTex = nil;
            CFRelease(dstSurf);
            CFRelease(srcSurf);
        }

        // --- Test 8: Locally refused CB advances encoded MTLSharedEvent signals and fires listeners ---
        {
            id<MTLSharedEvent> shared = [dev newSharedEvent];
            CHECK(shared != nil && shared.signaledValue == 0, "newSharedEvent starts at 0");
            dispatch_queue_t lq = dispatch_queue_create("m48.refused.event.listener", DISPATCH_QUEUE_SERIAL);
            MTLSharedEventListener *listener = [[MTLSharedEventListener alloc] initWithDispatchQueue:lq];
            dispatch_semaphore_t notifiedSem = dispatch_semaphore_create(0);
            __block uint64_t notifiedVal = 0;
            [shared notifyListener:listener atValue:7 block:^(id<MTLSharedEvent> ev, uint64_t value) {
                (void)ev;
                notifiedVal = value;
                dispatch_semaphore_signal(notifiedSem);
            }];

            id<MTLCommandBuffer> cb = [q commandBuffer];
            auto *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            auto *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:8 height:8 mipmapped:NO];
            td.usage = MTLTextureUsageRenderTarget;
            rp.colorAttachments[0].texture = [dev newTextureWithDescriptor:td];
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            // Trigger a local encode refusal via invalid depth clip mode (mode > 1).
            [enc setDepthClipMode:(MTLDepthClipMode)99];
            [enc endEncoding];
            [cb encodeSignalEvent:shared value:7];

            __block uint64_t valAtScheduled = UINT64_MAX;
            __block uint64_t valAtCompleted = 0;
            [cb addScheduledHandler:^(id<MTLCommandBuffer> b) {
                (void)b;
                valAtScheduled = shared.signaledValue;
            }];
            [cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
                (void)b;
                valAtCompleted = shared.signaledValue;
            }];
            [cb commit];
            [cb waitUntilCompleted];

            CHECK(cb.status == MTLCommandBufferStatusError, "locally refused CB reports Error status");
            CHECK(valAtScheduled == 0, "refused CB shared event not yet signaled inside scheduledHandler");
            CHECK(valAtCompleted >= 7, "refused CB shared event already signaled before completedHandler");
            CHECK(shared.signaledValue == 7, "refused CB advances shared event signaledValue to 7");
            CHECK(dispatch_semaphore_wait(notifiedSem, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0,
                  "refused CB shared event fires MTLSharedEventListener notification");
            CHECK(notifiedVal >= 7, "listener received signaled value >= 7");

            // Uncommitted CB with encodeSignalEvent must NOT advance the shared event on drop.
            @autoreleasepool {
                id<MTLCommandBuffer> uncommitted = [q commandBuffer];
                [uncommitted encodeSignalEvent:shared value:99];
            }
            CHECK(shared.signaledValue == 7, "uncommitted CB drop must NOT advance shared event");

            // A refused encodeSignalEvent: call itself (e.g. open encoder or foreign device)
            // must NOT spuriously advance the shared event when the CB completes with error.
            {
                // The uncommitted signal above may still be on the encoding thread.
                gRejectedSignalValue.store(42);
                id<MTLCommandBuffer> badSigCb = [q commandBuffer];
                [badSigCb encodeSignalEvent:shared value:42];
                [badSigCb commit];
                [badSigCb waitUntilCompleted];
                gRejectedSignalValue.store(0);
                CHECK(badSigCb.status == MTLCommandBufferStatusError, "refused encodeSignalEvent CB reports Error");
                CHECK(shared.signaledValue == 7, "refused encodeSignalEvent itself must NOT advance shared event");
            }
        }

        std::printf("PASS: m48_wave1_host (single=%d honest=%d mac=%d waitSurf=%d)\n",
                    single, honest, macOn, waitSurf);
    }
    return 0;
}
