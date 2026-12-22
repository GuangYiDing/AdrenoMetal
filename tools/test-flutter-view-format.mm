// SPDX-License-Identifier: MIT
// macOS host test. Repeat with -UTARGET_OS_OSX -DTARGET_OS_OSX=0 for non-macOS policy.
// xcrun clang++ -std=c++17 -fobjc-arc -Wall -Wextra -Werror -fsanitize=address,undefined tools/test-flutter-view-format.mm -o /tmp/flutter_view_format_test
#include "../MetalFamilyPolicy.h"
#include <cstdio>
#include <cstdlib>
#include <initializer_list>

#define CHECK(condition) do { \
    if (!(condition)) { \
        std::fprintf(stderr, "Check failed on line %d: %s\n", __LINE__, #condition); \
        std::exit(1); \
    } \
} while (0)

int main() {
    using namespace metalfamily;
    constexpr auto flutter = "/Applications/FlClash.app/Contents/Frameworks/FlutterMacOS.framework/Versions/A/FlutterMacOS";
    constexpr auto other = "/Applications/FlClash.app/Contents/MacOS/FlClash";
    constexpr auto flat = "/FlutterMacOS.framework/FlutterMacOS";
    constexpr uintptr_t expected = TARGET_OS_OSX ? 2u : 1u;

    const auto tag = imageTag(flutter);
    std::printf("TARGET_OS_OSX=%d FlutterMacOS.framework Apple3 (1003): %s, tag=%lu\n",
                TARGET_OS_OSX, apple3OrLater(1003) && tag == 2u ? "withhold" : "allow",
                static_cast<unsigned long>(tag));
    CHECK(tag == expected);
    CHECK(imageTag(other) == 1u);
    CHECK(imageTag(flat) == expected);
    CHECK(imageTag("/FlutterMacOS.framework/Versions/B/FlutterMacOS") == expected);
    CHECK(imageTag("/FlutterMacOS.framework/Versions/Current/FlutterMacOS") == expected);
    CHECK(imageTag("/Other.app/Contents/Frameworks/FlutterMacOS.framework/Versions/A/FlutterMacOS") == expected);

    for (auto path : {"", "FlutterMacOS.framework/FlutterMacOS",
                      "/FakeFlutterMacOS.framework/Versions/A/FakeFlutterMacOS",
                      "/FakeFlutterMacOS.framework/FlutterMacOS",
                      "/FlutterMacOS.framework.bak/FlutterMacOS",
                      "/FlutterMacOS.framework/Versions//FlutterMacOS",
                      "/FlutterMacOS.framework/Versions/../FlutterMacOS",
                      "/FlutterMacOS.framework/Versions/A/FlutterMacOSHelper",
                      "/FlutterMacOS.framework/Versions/A/Helpers/FlutterMacOS",
                      "/FlutterMacOS.framework/FlutterMacOS.dylib",
                      "/FlutterMacOS.framework/", "/Applications/Photos.app/Contents/MacOS/Photos",
                      "/System/Library/Frameworks/QuartzCore.framework/QuartzCore", "/usr/libexec/WindowServer"})
        CHECK(imageTag(path) == 1u);
    CHECK(imageTag(nullptr) == 1u);
    CHECK(imageTag("/RenderBox.framework/RenderBox") == 2u);
    CHECK(imageTag("/WeatherUI.framework/WeatherUI") == 2u);
    CHECK(imageTag("/MPSCore.framework/MPSCore") == 3u);

    // Queries outside the Apple3+ range must reach the device unchanged.
    for (auto family : {1001, 1002, 2000, 2001, 2002, 3003})
        CHECK(!apple3OrLater(family));
    for (auto family : {1003, 1004, 1007, 1999})
        CHECK(apple3OrLater(family));
    std::puts("PASS: framework boundaries, caller isolation, legacy tags and family range");
}
