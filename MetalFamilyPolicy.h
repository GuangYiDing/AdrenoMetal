// SPDX-License-Identifier: MIT
#pragma once
#if defined(__APPLE__) && !defined(TARGET_OS_OSX)
#include <TargetConditionals.h>
#endif
#include <stdint.h>
#include <string.h>

namespace metalfamily {
static inline bool apple3OrLater(uintptr_t family) {
    return family >= 1003 && family < 2000;
}

// The low two bits of a cached return address hold this image's policy.
// 1 delegates to the device, 2 withholds Apple3+, 3 allows the MPS override.
static inline uintptr_t imageTag(const char *path) {
    if (!path) return 1u;
    if (strstr(path, "/RenderBox.framework/") || strstr(path, "/WeatherUI.framework/"))
        return 2u;
    if (strstr(path, "/MPSCore.framework/")) return 3u;
#if TARGET_OS_OSX
    // Flutter uses Apple3 as its wide-gamut probe. Let it select BGRA8 before
    // allocating an unsupported BGRA10_XR IOSurface. Match only the engine image.
    constexpr char framework[] = "/FlutterMacOS.framework/";
    if (const char *image = strstr(path, framework)) {
        image += sizeof(framework) - 1;
        constexpr char versions[] = "Versions/";
        if (!strncmp(image, versions, sizeof(versions) - 1)) {
            const char *version = image + sizeof(versions) - 1;
            const char *slash = strchr(version, '/');
            if (!slash || slash == version || *version == '.') return 1u;
            image = slash + 1;
        }
        if (!strcmp(image, "FlutterMacOS")) return 2u;
    }
#endif
    return 1u;
}
} // namespace metalfamily
