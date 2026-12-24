// SPDX-License-Identifier: MIT
// OPD2515: Photos, PhotosPicker, and other Tungsten PXGView hosts request XR10
// pixel formats (BGR10_XR / BGRA10_XR) on wide-gamut displays without checking
// MTLDevice.supportsExtendedXR10Formats, causing CAMetalLayer to throw
// CAMetalLayerInvalid.
#pragma once
#import <Foundation/Foundation.h>
#import <Metal/MTLPixelFormat.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <atomic>
#include <cstring>

namespace photosview {
using Setter = void (*)(id, SEL, NSUInteger);
static std::atomic<Setter> previous{nullptr};

static inline NSUInteger fallbackFormat(NSUInteger value) {
    switch (value) {
    case MTLPixelFormatBGRA10_XR:
    case MTLPixelFormatBGR10_XR:
        return MTLPixelFormatBGRA8Unorm;
    case MTLPixelFormatBGRA10_XR_sRGB:
    case MTLPixelFormatBGR10_XR_sRGB:
        return MTLPixelFormatBGRA8Unorm_sRGB;
    default:
        return value;
    }
}

static void setFormat(id view, SEL cmd, NSUInteger value) {
    // Pick the format before entering MTKView, so its view and layer see the same request.
    previous.load(std::memory_order_acquire)(view, cmd, fallbackFormat(value));
}

static inline bool deviceSupportsExtendedXR10(id device) {
    if (!device) return false;
    SEL sel = sel_registerName("supportsExtendedXR10Formats");
    if (![device respondsToSelector:sel]) return false;
    return reinterpret_cast<BOOL (*)(id, SEL)>(objc_msgSend)(device, sel) != NO;
}

static bool target(const char *name, NSString *bundle, bool hasTungsten = false) {
    if (!name) return false;
    if (bundle) {
        if (!strcmp(name, "Photos") && [bundle isEqualToString:@"com.apple.Photos"]) return true;
        if (!strcmp(name, "PhotosPicker") && [bundle isEqualToString:@"com.apple.mobileslideshow.photospicker"]) return true;
        if (!strcmp(name, "PhotoPicker") && [bundle isEqualToString:@"com.apple.mobileslideshow.photo-picker"]) return true;
    }
    // Cover any other macOS / Mac Catalyst process embedding Tungsten's PXGView,
    // which derives BGR10_XR / BGRA10_XR solely from displayGamut == P3.
    return hasTungsten;
}

// The plugin calls this once under the deviceForPort lock. Leave unrelated or
// inherited setters alone, including an unexpected future signature.
static bool install(Class cls) {
    SEL sel = sel_registerName("setColorPixelFormat:");
    Method m = cls ? class_getInstanceMethod(cls, sel) : nullptr;
    if (!m || m == class_getInstanceMethod(class_getSuperclass(cls), sel) ||
        method_getNumberOfArguments(m) != 3) return false;
    char ret[16]={}, arg[16]={};
    method_getReturnType(m, ret, sizeof(ret));
    method_getArgumentType(m, 2, arg, sizeof(arg));
    if (strcmp(ret, @encode(void)) || strcmp(arg, @encode(NSUInteger))) return false;
    auto setter = reinterpret_cast<Setter>(method_getImplementation(m));
    Setter none = nullptr;
    if (!setter || setter == setFormat || !previous.compare_exchange_strong(none, setter)) return false;
    method_setImplementation(m, reinterpret_cast<IMP>(setFormat));
    return true;
}

static inline void start(id device = nil) {
    if (deviceSupportsExtendedXR10(device)) return;
    const char *name = getprogname();
    const bool hasTungsten = objc_lookUpClass("PXGView") != Nil;
    if (!target(name, NSBundle.mainBundle.bundleIdentifier, hasTungsten)) return;
    install(objc_lookUpClass("MTKView"));
}
} // namespace photosview
