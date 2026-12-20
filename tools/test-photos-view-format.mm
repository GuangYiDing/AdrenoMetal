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
        static_assert(MTLPixelFormatBGR10_XR == 554 && MTLPixelFormatBGRA8Unorm == 80);
        CHECK(target("Photos", @"com.apple.Photos"));
        CHECK(!target(nullptr, @"com.apple.Photos"));
        CHECK(!target("Photos", nil) && !target("Photos", @"test.app"));
        for (const char *name : {"PhotosAgent", "PhotosUI", "photolibraryd", "WindowServer", "photos", "Weather", ""})
            CHECK(!target(name, @"com.apple.Photos"));

        start(); // The test executable must not install a hook.
        CHECK(!previous.load());
        CHECK(!install(Nil) && !install([NSObject class]));
        CHECK(!install([Inherits class]) && !install([Incompatible class]));
        MockView *view = [MockView new];
        check(view, 554, 554);
        CHECK(install([MockView class]));
        CHECK(!install([MockView class]));

        for (NSUInteger i = 0; i <= 65535; ++i) check(view, i, i == 554 ? 80 : i);
        check(view, NSUIntegerMax, NSUIntegerMax);
        check(view, 0x10000022aULL, 0x10000022aULL);

        errorToThrow = [NSException exceptionWithName:@"CAMetalLayerInvalid" reason:@"test" userInfo:nil];
        check(view, 554, 80);
        check(view, 555, 555);
        errorToThrow = [NSException exceptionWithName:NSInvalidArgumentException reason:@"test" userInfo:nil];
        check(view, 115, 115);
        CHECK(calls == 65542);
        std::printf("PASS: %u calls, only 554 becomes 80, exceptions and guards preserved\n", calls);
    }
}
