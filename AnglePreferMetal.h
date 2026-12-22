// SPDX-License-Identifier: MIT
// macOS desktop OpenGL fallback guard for ANGLE clients (e.g. Electron <=25 / Chromium <=114 / CEF):
// When the accelerator publishes hardware Metal (NativeAdrenoMetal) without a desktop OpenGL driver
// (no IOGLBundleName on the accelerator service), legacy ANGLE builds still statically advertise
// EGL_ANGLE_platform_angle_opengl alongside EGL_ANGLE_platform_angle_metal. Clients whose default
// backend prefers OpenGL over Metal then initialize DisplayCGL against Apple Software Renderer,
// trip Chromium's software-renderer blocklist, and fall back to CPU SwiftShader with GPU compositing
// disabled.
//
// In any non-system arm64 process that loads an EGL loader library (a Mach-O image exporting
// _eglQueryString), this module intercepts EGL client-extension queries (dpy == NULL,
// name == EGL_EXTENSIONS) and omits the exact token EGL_ANGLE_platform_angle_opengl ONLY when
// EGL_ANGLE_platform_angle_metal is also present. Clients then take their built-in Metal backend
// path natively without per-app patches, hardcoded process names, or text-segment modification.
//
// Automatically disabled when:
//   - the accelerator service advertises IOGLBundleName (hardware OpenGL present),
//   - the boot-arg `angle-prefer-metal=0` is set (checked by NativeAdrenoMetalPlugin.mm), or
//   - the environment variable `NATIVE_METAL_ANGLE_PREFER_METAL=0` is set.
#pragma once

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <atomic>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <mach/mach.h>
#include <os/lock.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

namespace anglemetal {

constexpr int kEglExtensions = 0x3055;
constexpr uint32_t kMhDylibInCache = 0x80000000u;
constexpr cpu_subtype_t kCpuSubtypeArm64e = 2;
constexpr const char *kExtAngleMetal = "EGL_ANGLE_platform_angle_metal";
constexpr const char *kExtAngleOpenGL = "EGL_ANGLE_platform_angle_opengl";

using EglQueryStringFn = const char *(*)(void *dpy, int name);
using EglGetProcAddressFn = void *(*)(const char *procname);

inline std::atomic<uintptr_t> gRealAngleQueryString{0};
inline std::atomic<uintptr_t> gRealAngleGetProcAddress{0};
inline std::atomic<const struct mach_header *> gSelfHeader{nullptr};
inline std::atomic<bool> gInstalled{false};
inline os_unfair_lock gProtectLock = OS_UNFAIR_LOCK_INIT;
inline os_unfair_lock gCacheLock = OS_UNFAIR_LOCK_INIT;

struct FilteredCacheEntry {
    char *origCopy;
    char *filtered;
};
constexpr size_t kFilteredCacheCap = 8;
inline FilteredCacheEntry gFilteredCache[kFilteredCacheCap] = {};
inline size_t gFilteredCacheCount = 0;

static inline bool hasPrefix(const char *s, const char *prefix) {
    return s && prefix && std::strncmp(s, prefix, std::strlen(prefix)) == 0;
}

static inline bool isSystemExecutablePath(const char *path) {
    if (!path || !path[0]) return true;
    if (hasPrefix(path, "/System/Volumes/Data/")) return false;
    return hasPrefix(path, "/System/") ||
           hasPrefix(path, "/usr/bin/") ||
           hasPrefix(path, "/usr/libexec/") ||
           hasPrefix(path, "/usr/sbin/");
}

static inline bool isSystemDylibId(const char *name) {
    if (!name || !name[0]) return false;
    return hasPrefix(name, "/System/") ||
           hasPrefix(name, "/usr/lib/");
}

static inline bool hasExtensionToken(const char *exts, const char *token) {
    if (!exts || !token) return false;
    const size_t tlen = std::strlen(token);
    if (tlen == 0) return false;
    for (const char *p = exts; *p;) {
        while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') ++p;
        if (!*p) break;
        const char *start = p;
        while (*p && *p != ' ' && *p != '\t' && *p != '\n' && *p != '\r') ++p;
        if (static_cast<size_t>(p - start) == tlen && std::memcmp(start, token, tlen) == 0) {
            return true;
        }
    }
    return false;
}

// Removes the exact whitespace-delimited token EGL_ANGLE_platform_angle_opengl iff
// EGL_ANGLE_platform_angle_metal is also present. Cached strings live for the process
// lifetime so callers holding the returned const char* never observe a UAF.
static inline const char *filterClientExtensions(const char *orig) {
    if (!orig) return nullptr;
    if (!hasExtensionToken(orig, kExtAngleMetal) || !hasExtensionToken(orig, kExtAngleOpenGL)) {
        return orig;
    }
    os_unfair_lock_lock(&gCacheLock);
    for (size_t i = 0; i < gFilteredCacheCount; ++i) {
        if (std::strcmp(gFilteredCache[i].origCopy, orig) == 0) {
            const char *res = gFilteredCache[i].filtered;
            os_unfair_lock_unlock(&gCacheLock);
            return res;
        }
    }
    if (gFilteredCacheCount >= kFilteredCacheCap) {
        os_unfair_lock_unlock(&gCacheLock);
        return orig;
    }
    const size_t len = std::strlen(orig);
    char *origCopy = static_cast<char *>(std::malloc(len + 1));
    char *out = static_cast<char *>(std::malloc(len + 1));
    if (!origCopy || !out) {
        std::free(origCopy);
        std::free(out);
        os_unfair_lock_unlock(&gCacheLock);
        return orig;
    }
    std::memcpy(origCopy, orig, len + 1);
    char *dst = out;
    const size_t glLen = std::strlen(kExtAngleOpenGL);
    for (const char *p = orig; *p;) {
        while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') ++p;
        if (!*p) break;
        const char *start = p;
        while (*p && *p != ' ' && *p != '\t' && *p != '\n' && *p != '\r') ++p;
        const size_t tl = static_cast<size_t>(p - start);
        if (tl == glLen && std::memcmp(start, kExtAngleOpenGL, tl) == 0) continue;
        if (dst != out) *dst++ = ' ';
        std::memcpy(dst, start, tl);
        dst += tl;
    }
    *dst = '\0';
    gFilteredCache[gFilteredCacheCount++] = {origCopy, out};
    os_unfair_lock_unlock(&gCacheLock);
    return out;
}

static inline void *stripCodePtr(void *p) {
#if __has_feature(ptrauth_calls)
    return p ? ptrauth_strip(p, ptrauth_key_function_pointer) : nullptr;
#else
    return p;
#endif
}

static inline void *toCallablePtr(void *raw) {
#if __has_feature(ptrauth_calls)
    if (!raw) return nullptr;
    void *stripped = ptrauth_strip(raw, ptrauth_key_function_pointer);
    return ptrauth_sign_unauthenticated(stripped, ptrauth_key_function_pointer, 0);
#else
    return raw;
#endif
}

static inline void *matchCallerAbi(void *ourFn, void *sampleFromCaller) {
#if __has_feature(ptrauth_calls)
    void *stripped = ptrauth_strip(ourFn, ptrauth_key_function_pointer);
    const bool callerSigned = sampleFromCaller &&
        ptrauth_strip(sampleFromCaller, ptrauth_key_function_pointer) != sampleFromCaller;
    return callerSigned
        ? ptrauth_sign_unauthenticated(stripped, ptrauth_key_function_pointer, 0)
        : stripped;
#else
    (void)sampleFromCaller;
    return ourFn;
#endif
}

static const char *wrappedAngleQueryString(void *dpy, int name) {
    auto real = reinterpret_cast<EglQueryStringFn>(
        toCallablePtr(reinterpret_cast<void *>(gRealAngleQueryString.load(std::memory_order_acquire))));
    const char *res = real ? real(dpy, name) : nullptr;
    if (dpy == nullptr && name == kEglExtensions) {
        return filterClientExtensions(res);
    }
    return res;
}

static void *wrappedAngleGetProcAddress(const char *procname) {
    auto real = reinterpret_cast<EglGetProcAddressFn>(
        toCallablePtr(reinterpret_cast<void *>(gRealAngleGetProcAddress.load(std::memory_order_acquire))));
    void *fn = real ? real(procname) : nullptr;
    if (fn && procname && std::strcmp(procname, "eglQueryString") == 0) {
        void *stripped = stripCodePtr(fn);
        if (stripped != stripCodePtr(reinterpret_cast<void *>(wrappedAngleQueryString))) {
            gRealAngleQueryString.store(reinterpret_cast<uintptr_t>(stripped), std::memory_order_release);
            return matchCallerAbi(reinterpret_cast<void *>(wrappedAngleQueryString), fn);
        }
    }
    return fn;
}

static inline bool isOurWrapper(void *fn) {
    void *s = stripCodePtr(fn);
    return s == stripCodePtr(reinterpret_cast<void *>(wrappedAngleQueryString)) ||
           s == stripCodePtr(reinterpret_cast<void *>(wrappedAngleGetProcAddress));
}

static void *hookedDlsym(void *handle, const char *symbol) {
    void *fn = ::dlsym(handle, symbol);
    if (!fn || !symbol || symbol[0] != 'E') return fn;
    if (std::strcmp(symbol, "EGL_QueryString") == 0 && !isOurWrapper(fn)) {
        gRealAngleQueryString.store(reinterpret_cast<uintptr_t>(stripCodePtr(fn)), std::memory_order_release);
        return matchCallerAbi(reinterpret_cast<void *>(wrappedAngleQueryString), fn);
    }
    if (std::strcmp(symbol, "EGL_GetProcAddress") == 0 && !isOurWrapper(fn)) {
        gRealAngleGetProcAddress.store(reinterpret_cast<uintptr_t>(stripCodePtr(fn)), std::memory_order_release);
        return matchCallerAbi(reinterpret_cast<void *>(wrappedAngleGetProcAddress), fn);
    }
    return fn;
}

static inline bool writePointerSlot(void **slot, void *replacement, bool isConstSegment) {
    if (!slot) return false;
    void *cur = __atomic_load_n(slot, __ATOMIC_RELAXED);
    if (cur == replacement) return true;
    if (!isConstSegment) {
        __atomic_store_n(slot, replacement, __ATOMIC_RELEASE);
        return true;
    }
    const vm_size_t pageSize = vm_page_size ? vm_page_size : 4096;
    const vm_address_t page = reinterpret_cast<vm_address_t>(slot) & ~(pageSize - 1);
    os_unfair_lock_lock(&gProtectLock);
    const kern_return_t kr = vm_protect(mach_task_self(), page, pageSize, FALSE, VM_PROT_READ | VM_PROT_WRITE);
    bool ok = false;
    if (kr == KERN_SUCCESS) {
        __atomic_store_n(slot, replacement, __ATOMIC_RELEASE);
        (void)vm_protect(mach_task_self(), page, pageSize, FALSE, VM_PROT_READ);
        ok = true;
    }
    os_unfair_lock_unlock(&gProtectLock);
    return ok;
}

static inline bool symNameEquals(const char *strtab, uint32_t strsize, uint32_t strx, const char *target) {
    if (strx >= strsize) return false;
    const size_t tlen = std::strlen(target);
    if (tlen + 1 > static_cast<size_t>(strsize - strx)) return false;
    return std::memcmp(strtab + strx, target, tlen + 1) == 0;
}

// Rebinds _dlsym (and non-lazy _EGL_QueryString/_EGL_GetProcAddress imports, if any)
// ONLY inside non-system arm64 Mach-O images that define and export _eglQueryString.
static bool rebindEglLoaderImage(const struct mach_header *mh, intptr_t slide) {
    if (!mh || mh->magic != MH_MAGIC_64) return false;
    if (mh == gSelfHeader.load(std::memory_order_acquire)) return false;
    if (mh->flags & kMhDylibInCache) return false;
    if (mh->cputype != CPU_TYPE_ARM64) return false;
    if ((mh->cpusubtype & ~CPU_SUBTYPE_MASK) == kCpuSubtypeArm64e) return false;

    const auto *mh64 = reinterpret_cast<const struct mach_header_64 *>(mh);
    const struct segment_command_64 *linkedit = nullptr;
    const struct symtab_command *symtab = nullptr;
    const struct dysymtab_command *dysymtab = nullptr;
    const uint8_t *lc = reinterpret_cast<const uint8_t *>(mh64 + 1);
    for (uint32_t i = 0; i < mh64->ncmds; ++i) {
        const auto *cmd = reinterpret_cast<const struct load_command *>(lc);
        if (cmd->cmdsize < sizeof(struct load_command)) return false;
        if (cmd->cmd == LC_ID_DYLIB && cmd->cmdsize >= sizeof(struct dylib_command)) {
            const auto *dc = reinterpret_cast<const struct dylib_command *>(lc);
            const uint32_t off = dc->dylib.name.offset;
            if (off < cmd->cmdsize) {
                const char *idName = reinterpret_cast<const char *>(lc + off);
                if (isSystemDylibId(idName)) return false;
            }
        } else if (cmd->cmd == LC_SEGMENT_64 && cmd->cmdsize >= sizeof(struct segment_command_64)) {
            const auto *seg = reinterpret_cast<const struct segment_command_64 *>(lc);
            if (std::strcmp(seg->segname, SEG_LINKEDIT) == 0) linkedit = seg;
        } else if (cmd->cmd == LC_SYMTAB && cmd->cmdsize >= sizeof(struct symtab_command)) {
            symtab = reinterpret_cast<const struct symtab_command *>(lc);
        } else if (cmd->cmd == LC_DYSYMTAB && cmd->cmdsize >= sizeof(struct dysymtab_command)) {
            dysymtab = reinterpret_cast<const struct dysymtab_command *>(lc);
        }
        lc += cmd->cmdsize;
    }
    if (!linkedit || !symtab || !dysymtab || dysymtab->nindirectsyms == 0 ||
        symtab->nsyms == 0 || symtab->strsize == 0 || linkedit->vmaddr < linkedit->fileoff) {
        return false;
    }

    const uintptr_t linkeditBase = static_cast<uintptr_t>(slide) + linkedit->vmaddr - linkedit->fileoff;
    const auto *syms = reinterpret_cast<const struct nlist_64 *>(linkeditBase + symtab->symoff);
    const char *strtab = reinterpret_cast<const char *>(linkeditBase + symtab->stroff);
    const auto *indSyms = reinterpret_cast<const uint32_t *>(linkeditBase + dysymtab->indirectsymoff);

    // Narrow match: ONLY touch images that export _eglQueryString (ANGLE libEGL loader).
    bool exportsEglQueryString = false;
    const uint64_t extStart = dysymtab->iextdefsym;
    const uint64_t extEnd = extStart + dysymtab->nextdefsym;
    if (extEnd <= symtab->nsyms) {
        for (uint64_t i = extStart; i < extEnd; ++i) {
            if (symNameEquals(strtab, symtab->strsize, syms[i].n_un.n_strx, "_eglQueryString")) {
                exportsEglQueryString = true;
                break;
            }
        }
    }
    if (!exportsEglQueryString) return false;

    bool reboundAny = false;
    void *const hookedDlsymRaw = stripCodePtr(reinterpret_cast<void *>(hookedDlsym));
    void *const wrappedQueryRaw = stripCodePtr(reinterpret_cast<void *>(wrappedAngleQueryString));
    void *const wrappedProcRaw = stripCodePtr(reinterpret_cast<void *>(wrappedAngleGetProcAddress));

    lc = reinterpret_cast<const uint8_t *>(mh64 + 1);
    for (uint32_t i = 0; i < mh64->ncmds; ++i) {
        const auto *cmd = reinterpret_cast<const struct load_command *>(lc);
        if (cmd->cmd == LC_SEGMENT_64 && cmd->cmdsize >= sizeof(struct segment_command_64)) {
            const auto *seg = reinterpret_cast<const struct segment_command_64 *>(lc);
            const bool isData = (std::strcmp(seg->segname, SEG_DATA) == 0);
            const bool isDataConst = (std::strcmp(seg->segname, "__DATA_CONST") == 0);
            if ((isData || isDataConst) &&
                seg->cmdsize >= sizeof(struct segment_command_64) +
                                    static_cast<uint64_t>(seg->nsects) * sizeof(struct section_64)) {
                const auto *sects = reinterpret_cast<const struct section_64 *>(seg + 1);
                for (uint32_t s = 0; s < seg->nsects; ++s) {
                    const uint32_t stype = sects[s].flags & SECTION_TYPE;
                    if (stype != S_LAZY_SYMBOL_POINTERS && stype != S_NON_LAZY_SYMBOL_POINTERS) continue;
                    if (std::strncmp(sects[s].sectname, "__auth", 6) == 0) continue;
                    const uint32_t count = static_cast<uint32_t>(sects[s].size / sizeof(void *));
                    const uint32_t indOff = sects[s].reserved1;
                    auto **ptrs = reinterpret_cast<void **>(
                        static_cast<uintptr_t>(sects[s].addr) + static_cast<uintptr_t>(slide));
                    for (uint32_t k = 0; k < count && indOff + k < dysymtab->nindirectsyms; ++k) {
                        const uint32_t symIdx = indSyms[indOff + k];
                        if (symIdx == INDIRECT_SYMBOL_ABS || symIdx == INDIRECT_SYMBOL_LOCAL ||
                            symIdx == (INDIRECT_SYMBOL_LOCAL | INDIRECT_SYMBOL_ABS) ||
                            symIdx >= symtab->nsyms) {
                            continue;
                        }
                        const uint32_t strx = syms[symIdx].n_un.n_strx;
                        if (symNameEquals(strtab, symtab->strsize, strx, "_dlsym")) {
                            if (writePointerSlot(&ptrs[k], hookedDlsymRaw, isDataConst)) reboundAny = true;
                        } else if (stype == S_NON_LAZY_SYMBOL_POINTERS &&
                                   symNameEquals(strtab, symtab->strsize, strx, "_EGL_QueryString")) {
                            void *orig = __atomic_load_n(&ptrs[k], __ATOMIC_RELAXED);
                            if (orig && !isOurWrapper(orig)) {
                                gRealAngleQueryString.store(
                                    reinterpret_cast<uintptr_t>(stripCodePtr(orig)), std::memory_order_release);
                                if (writePointerSlot(&ptrs[k], wrappedQueryRaw, isDataConst)) reboundAny = true;
                            }
                        } else if (stype == S_NON_LAZY_SYMBOL_POINTERS &&
                                   symNameEquals(strtab, symtab->strsize, strx, "_EGL_GetProcAddress")) {
                            void *orig = __atomic_load_n(&ptrs[k], __ATOMIC_RELAXED);
                            if (orig && !isOurWrapper(orig)) {
                                gRealAngleGetProcAddress.store(
                                    reinterpret_cast<uintptr_t>(stripCodePtr(orig)), std::memory_order_release);
                                if (writePointerSlot(&ptrs[k], wrappedProcRaw, isDataConst)) reboundAny = true;
                            }
                        }
                    }
                }
            }
        }
        lc += cmd->cmdsize;
    }
    return reboundAny;
}

static void onAddImage(const struct mach_header *mh, intptr_t slide) {
    (void)rebindEglLoaderImage(mh, slide);
}

static inline bool acceleratorHasDesktopOpenGL(unsigned acceleratorPort) {
    if (!acceleratorPort) return false;
    CFTypeRef prop = IORegistryEntryCreateCFProperty(
        static_cast<io_registry_entry_t>(acceleratorPort),
        CFSTR("IOGLBundleName"), kCFAllocatorDefault, 0);
    if (!prop) return false;
    bool present = false;
    if (CFGetTypeID(prop) == CFStringGetTypeID()) {
        present = CFStringGetLength(static_cast<CFStringRef>(prop)) > 0;
    }
    CFRelease(prop);
    return present;
}

static inline bool envDisabled() {
    const char *v = std::getenv("NATIVE_METAL_ANGLE_PREFER_METAL");
    return v && v[0] == '0' && v[1] == '\0';
}

static inline bool start(unsigned acceleratorPort) {
    if (envDisabled()) return false;
    if (acceleratorHasDesktopOpenGL(acceleratorPort)) return false;

    char exePath[1024] = {};
    uint32_t exeSize = sizeof(exePath);
    if (_NSGetExecutablePath(exePath, &exeSize) == 0 && isSystemExecutablePath(exePath)) {
        return false;
    }

    bool expected = false;
    if (!gInstalled.compare_exchange_strong(expected, true, std::memory_order_acq_rel)) {
        return false;
    }

    Dl_info selfInfo = {};
    if (dladdr(reinterpret_cast<const void *>(&start), &selfInfo) && selfInfo.dli_fbase) {
        gSelfHeader.store(reinterpret_cast<const struct mach_header *>(selfInfo.dli_fbase),
                          std::memory_order_release);
    }
    _dyld_register_func_for_add_image(onAddImage);
    return true;
}

}  // namespace anglemetal
