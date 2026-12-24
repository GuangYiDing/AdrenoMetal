// SPDX-License-Identifier: MIT
// macOS host test. Run from the repository root with:
// xcrun clang++ -std=c++17 -fobjc-arc -Wall -Wextra -Werror -fsanitize=address,undefined -framework Foundation tools/test-photos-view-format.mm -o photos_view_format_test
#include "../PhotosViewFormat.h"
#include <cstdio>
#include <cstdlib>
#include <initializer_list>

using namespace photosview;

// Keep checks and their side effects when compiled with NDEBUG.
#define CHECK(condition) do { \
    if (!(condition)) { \
        std::fprintf(stderr, "Check failed on line %d: %s\n", __LINE__, #condition); \
        std::abort(); \
    } \
} while (0)

static NSException *errorToThrow;
static NSUInteger last;
static unsigned calls;

@interface MockView : NSObject
- (void)setColorPixelFormat:(NSUInteger)format;
@end

@implementation MockView
- (void)setColorPixelFormat:(NSUInteger)format {
    CHECK(_cmd == @selector(setColorPixelFormat:));
    last = format;
    ++calls;
    if (errorToThrow) @throw errorToThrow;
}
@end

@interface Inherits : MockView
@end
@implementation Inherits
@end

@interface Incompatible : NSObject
- (void)setColorPixelFormat:(float)format;
@end
@implementation Incompatible
- (void)setColorPixelFormat:(float)format { (void)format; }
@end

@interface MockXR10YesDevice : NSObject
- (BOOL)supportsExtendedXR10Formats;
@end
@implementation MockXR10YesDevice
- (BOOL)supportsExtendedXR10Formats { return YES; }
@end

@interface MockXR10NoDevice : NSObject
- (BOOL)supportsExtendedXR10Formats;
@end
@implementation MockXR10NoDevice
- (BOOL)supportsExtendedXR10Formats { return NO; }
@end

static NSUInteger expectedFormat(NSUInteger value) {
    switch (value) {
    case 552: // MTLPixelFormatBGRA10_XR
    case 554: // MTLPixelFormatBGR10_XR
        return 80; // MTLPixelFormatBGRA8Unorm
    case 553: // MTLPixelFormatBGRA10_XR_sRGB
    case 555: // MTLPixelFormatBGR10_XR_sRGB
        return 81; // MTLPixelFormatBGRA8Unorm_sRGB
    default:
        return value;
    }
}

static void check(MockView *view, NSUInteger value, NSUInteger expected) {
    const auto before = calls;
    bool caught = false;
    @try {
        [view setColorPixelFormat:value];
    } @catch (NSException *exception) {
        CHECK(exception == errorToThrow);
        caught = true;
    }
    CHECK(bool(errorToThrow) == caught && calls == before + 1 && last == expected);
}

int main() {
    @autoreleasepool {
        static_assert(MTLPixelFormatBGRA10_XR == 552 && MTLPixelFormatBGRA10_XR_sRGB == 553);
        static_assert(MTLPixelFormatBGR10_XR == 554 && MTLPixelFormatBGR10_XR_sRGB == 555);
        static_assert(MTLPixelFormatBGRA8Unorm == 80 && MTLPixelFormatBGRA8Unorm_sRGB == 81);

        // Explicit Apple Photos and ExtensionKit picker allowlist.
        CHECK(target("Photos", @"com.apple.Photos"));
        CHECK(target("PhotosPicker", @"com.apple.mobileslideshow.photospicker"));
        CHECK(target("PhotoPicker", @"com.apple.mobileslideshow.photo-picker"));

        // Tungsten PXGView fallback covers any other host embedding Tungsten.
        CHECK(target("CustomHost", @"com.example.host", true));
        CHECK(target("CustomHost", nil, true));
        CHECK(!target(nullptr, @"com.apple.Photos", true));

        // Mismatched or unrelated processes without Tungsten must not be hooked.
        CHECK(!target(nullptr, @"com.apple.Photos"));
        CHECK(!target("Photos", nil) && !target("Photos", @"test.app"));
        CHECK(!target("PhotosPicker", nil) && !target("PhotosPicker", @"com.apple.Photos"));
        CHECK(!target("PhotoPicker", @"com.apple.mobileslideshow.photospicker"));
        for (const char *name : {"PhotosAgent", "PhotosUI", "photolibraryd", "WindowServer", "photos", "Weather", ""})
            CHECK(!target(name, @"com.apple.Photos"));
        CHECK(!target("CustomHost", @"com.example.host", false));

        // Device XR10 capability check.
        CHECK(!deviceSupportsExtendedXR10(nil));
        CHECK(!deviceSupportsExtendedXR10([NSObject new]));
        CHECK(!deviceSupportsExtendedXR10([MockXR10NoDevice new]));
        CHECK(deviceSupportsExtendedXR10([MockXR10YesDevice new]));

        start(); // The test executable must not install a hook.
        start([MockXR10YesDevice new]);
        start([MockXR10NoDevice new]);
        CHECK(!previous.load());
        CHECK(!install(Nil) && !install([NSObject class]));
        CHECK(!install([Inherits class]) && !install([Incompatible class]));

        MockView *view = [MockView new];
        for (NSUInteger fmt : {552u, 553u, 554u, 555u}) check(view, fmt, fmt);
        CHECK(install([MockView class]));
        CHECK(!install([MockView class]));

        for (NSUInteger i = 0; i <= 65535; ++i) check(view, i, expectedFormat(i));
        check(view, NSUIntegerMax, NSUIntegerMax);
        check(view, 0x100000228ULL, 0x100000228ULL);
        check(view, 0x10000022aULL, 0x10000022aULL);

        errorToThrow = [NSException exceptionWithName:@"CAMetalLayerInvalid" reason:@"test" userInfo:nil];
        check(view, 552, 80);
        check(view, 553, 81);
        check(view, 554, 80);
        check(view, 555, 81);
        errorToThrow = [NSException exceptionWithName:NSInvalidArgumentException reason:@"test" userInfo:nil];
        check(view, 115, 115);
        check(view, 94, 94);
        CHECK(calls == 65549);
        std::printf("PASS: %u calls, XR10 (552/554->80, 553/555->81), Photos/PhotosPicker/PhotoPicker/Tungsten & XR10 device guards verified\n", calls);
    }
}
