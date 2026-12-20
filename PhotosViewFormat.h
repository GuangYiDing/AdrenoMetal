// SPDX-License-Identifier: MIT
// OPD2515 v0.3.0: Photos requests BGR10_XR on a view whose layer rejects it.
#pragma once
#import <Foundation/Foundation.h>
#import <Metal/MTLPixelFormat.h>
#import <objc/runtime.h>
#include <atomic>

namespace photosview {
using Setter = void (*)(id, SEL, NSUInteger);
static std::atomic<Setter> previous{nullptr};

static void setFormat(id view, SEL cmd, NSUInteger value) {
    // Pick the format before entering MTKView, so its view and layer see the same request.
    if (value == MTLPixelFormatBGR10_XR) value = MTLPixelFormatBGRA8Unorm;
    previous.load(std::memory_order_acquire)(view, cmd, value);
}

static bool target(const char *name, NSString *bundle) {
    return name && !strcmp(name, "Photos") && [bundle isEqualToString:@"com.apple.Photos"];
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

static inline void start() {
    const char *name = getprogname();
    if (!name || strcmp(name, "Photos") || !target(name, NSBundle.mainBundle.bundleIdentifier)) return;
    install(objc_lookUpClass("MTKView"));
}
} // namespace photosview
