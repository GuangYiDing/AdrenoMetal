// SPDX-License-Identifier: MIT
// macOS host test (including real Mach-O dyld rebinding). Run from the repository root with:
// xcrun clang++ -std=c++17 -fobjc-arc -Wall -Wextra -Werror -fsanitize=address,undefined \
//   -framework CoreFoundation -framework IOKit tools/test-angle-prefer-metal.mm -o angle_prefer_metal_test
#include "../AnglePreferMetal.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <string>
#include <unistd.h>

using namespace anglemetal;

#define CHECK(condition) do { \
    if (!(condition)) { \
        std::fprintf(stderr, "Check failed on line %d: %s\n", __LINE__, #condition); \
        std::abort(); \
    } \
} while (0)

static void runUnitChecks() {
    // System path classifier
    CHECK(isSystemExecutablePath(nullptr));
    CHECK(isSystemExecutablePath(""));
    CHECK(isSystemExecutablePath("/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder"));
    CHECK(isSystemExecutablePath("/usr/bin/python3"));
    CHECK(isSystemExecutablePath("/usr/libexec/opendirectoryd"));
    CHECK(isSystemExecutablePath("/usr/sbin/cfprefsd"));
    CHECK(!isSystemExecutablePath("/Applications/SomeElectronApp.app/Contents/MacOS/SomeElectronApp"));
    CHECK(!isSystemExecutablePath("/System/Volumes/Data/Applications/SomeApp.app/Contents/MacOS/SomeApp"));
    CHECK(!isSystemExecutablePath("/opt/homebrew/bin/electron"));
    CHECK(!isSystemExecutablePath("/usr/local/bin/app"));

    CHECK(isSystemDylibId("/System/Library/Frameworks/WebKit.framework/Versions/A/Frameworks/libANGLE-shared.dylib"));
    CHECK(isSystemDylibId("/usr/lib/libSystem.B.dylib"));
    CHECK(!isSystemDylibId("@rpath/libEGL.dylib"));
    CHECK(!isSystemDylibId("/Applications/Foo.app/Contents/Frameworks/libEGL.dylib"));

    // Exact whitespace-delimited token matching
    CHECK(hasExtensionToken("EGL_EXT_client_extensions EGL_ANGLE_platform_angle_metal", kExtAngleMetal));
    CHECK(!hasExtensionToken("EGL_ANGLE_platform_angle_metal_extra", kExtAngleMetal));
    CHECK(!hasExtensionToken("prefix_EGL_ANGLE_platform_angle_metal", kExtAngleMetal));
    CHECK(hasExtensionToken("  EGL_ANGLE_platform_angle_opengl\t", kExtAngleOpenGL));
    CHECK(!hasExtensionToken("EGL_ANGLE_platform_angle_opengl_es", kExtAngleOpenGL));

    // Extension filtering semantics
    CHECK(filterClientExtensions(nullptr) == nullptr);

    // 1. OpenGL without Metal: must stay untouched (older ANGLE without Metal backend)
    const char *glOnly = "EGL_EXT_client_extensions EGL_ANGLE_platform_angle EGL_ANGLE_platform_angle_opengl";
    CHECK(filterClientExtensions(glOnly) == glOnly);

    // 2. Metal without OpenGL: must stay untouched
    const char *mtlOnly = "EGL_EXT_client_extensions EGL_ANGLE_platform_angle EGL_ANGLE_platform_angle_metal";
    CHECK(filterClientExtensions(mtlOnly) == mtlOnly);

    // 3. Prefix collision tokens must NOT be treated as OpenGL/Metal
    const char *prefixOnly = "EGL_ANGLE_platform_angle_metal_foo EGL_ANGLE_platform_angle_opengl";
    CHECK(filterClientExtensions(prefixOnly) == prefixOnly);

    // 4. Both Metal and OpenGL present: remove exact OpenGL token only, preserve all others
    const char *both =
        "EGL_EXT_client_extensions EGL_ANGLE_platform_angle "
        "EGL_ANGLE_platform_angle_opengl EGL_ANGLE_platform_angle_opengl_foo "
        "EGL_ANGLE_platform_angle_metal EGL_ANGLE_platform_angle_device_type_swiftshader";
    const char *filtered = filterClientExtensions(both);
    CHECK(filtered != both);
    CHECK(!hasExtensionToken(filtered, kExtAngleOpenGL));
    CHECK(hasExtensionToken(filtered, kExtAngleMetal));
    CHECK(hasExtensionToken(filtered, "EGL_ANGLE_platform_angle_opengl_foo"));
    CHECK(hasExtensionToken(filtered, "EGL_ANGLE_platform_angle_device_type_swiftshader"));
    CHECK(hasExtensionToken(filtered, "EGL_EXT_client_extensions"));

    // 5. Cache stability across distinct heap copies (simulating dlclose + dlopen at a new address)
    char *copy1 = strdup(both);
    const char *f1 = filterClientExtensions(copy1);
    std::free(copy1);
    char *copy2 = strdup(both);
    const char *f2 = filterClientExtensions(copy2);
    std::free(copy2);
    CHECK(f1 == filtered && f2 == filtered);

    // 6. Env kill-switch check
    CHECK(!envDisabled());
    setenv("NATIVE_METAL_ANGLE_PREFER_METAL", "0", 1);
    CHECK(envDisabled());
    CHECK(!start(0));
    CHECK(!gInstalled.load());
    unsetenv("NATIVE_METAL_ANGLE_PREFER_METAL");
    CHECK(!envDisabled());
}

static bool writeFile(const std::string &path, const char *content) {
    FILE *f = std::fopen(path.c_str(), "w");
    if (!f) return false;
    const size_t n = std::strlen(content);
    const bool ok = (std::fwrite(content, 1, n, f) == n);
    std::fclose(f);
    return ok;
}

static void runMachOEndToEndCheck() {
    char tmpDirTpl[] = "/tmp/angle_prefer_metal_test_XXXXXX";
    char *tmpDir = mkdtemp(tmpDirTpl);
    CHECK(tmpDir != nullptr);
    const std::string dir(tmpDir);

    const std::string glesSrc = dir + "/mock_glesv2.c";
    const std::string glesBin = dir + "/libmock_glesv2.dylib";
    const std::string eglSrc = dir + "/mock_egl.c";
    const std::string eglBin = dir + "/libmock_egl.dylib";

    CHECK(writeFile(glesSrc, R"C(
#include <string.h>
const char *EGL_QueryString(void *dpy, int name) {
    if (dpy == 0 && name == 0x3055) {
        return "EGL_EXT_client_extensions EGL_ANGLE_platform_angle "
               "EGL_ANGLE_platform_angle_opengl EGL_ANGLE_platform_angle_metal "
               "EGL_ANGLE_platform_angle_device_type_swiftshader";
    }
    if (dpy != 0 && name == 0x3055) {
        return "EGL_KHR_image EGL_ANGLE_platform_angle_opengl EGL_ANGLE_platform_angle_metal";
    }
    return "1.5 (ANGLE mock)";
}
void *EGL_GetProcAddress(const char *proc) {
    if (proc && strcmp(proc, "eglQueryString") == 0) return (void *)EGL_QueryString;
    return 0;
}
)C"));

    const std::string eglCode =
        "#include <dlfcn.h>\n"
        "typedef const char *(*QS)(void *, int);\n"
        "typedef void *(*GPA)(const char *);\n"
        "static QS g_qs = 0;\n"
        "static GPA g_gpa = 0;\n"
        "static void ensure_loaded(void) {\n"
        "    if (g_qs) return;\n"
        "    void *h = dlopen(\"" + glesBin + "\", RTLD_NOW | RTLD_LOCAL);\n"
        "    if (!h) return;\n"
        "    g_qs = (QS)dlsym(h, \"EGL_QueryString\");\n"
        "    g_gpa = (GPA)dlsym(h, \"EGL_GetProcAddress\");\n"
        "}\n"
        "const char *eglQueryString(void *dpy, int name) {\n"
        "    ensure_loaded();\n"
        "    return g_qs ? g_qs(dpy, name) : 0;\n"
        "}\n"
        "void *eglGetProcAddress(const char *proc) {\n"
        "    ensure_loaded();\n"
        "    return g_gpa ? g_gpa(proc) : 0;\n"
        "}\n";
    CHECK(writeFile(eglSrc, eglCode.c_str()));

    const std::string cmd1 = "xcrun clang -O2 -shared -arch arm64 " + glesSrc + " -o " + glesBin;
    const std::string cmd2 = "xcrun clang -O2 -shared -arch arm64 " + eglSrc + " -o " + eglBin;
    CHECK(std::system(cmd1.c_str()) == 0);
    CHECK(std::system(cmd2.c_str()) == 0);

    // Install dyld rebind hook (acceleratorPort=0 simulates no IOGLBundleName)
    CHECK(start(0));
    CHECK(!start(0));  // idempotent

    // Load mock libEGL after start(), matching Chromium's dlopen(libEGL.dylib) order
    void *eglHandle = dlopen(eglBin.c_str(), RTLD_NOW | RTLD_LOCAL);
    CHECK(eglHandle != nullptr);
    auto eglQS = reinterpret_cast<EglQueryStringFn>(dlsym(eglHandle, "eglQueryString"));
    auto eglGPA = reinterpret_cast<EglGetProcAddressFn>(dlsym(eglHandle, "eglGetProcAddress"));
    CHECK(eglQS != nullptr && eglGPA != nullptr);

    // 1. Direct eglQueryString(EGL_NO_DISPLAY, EGL_EXTENSIONS): OpenGL stripped, Metal preserved
    const char *ext1 = eglQS(nullptr, kEglExtensions);
    CHECK(ext1 != nullptr);
    CHECK(!hasExtensionToken(ext1, kExtAngleOpenGL));
    CHECK(hasExtensionToken(ext1, kExtAngleMetal));
    CHECK(hasExtensionToken(ext1, "EGL_ANGLE_platform_angle_device_type_swiftshader"));

    // 2. Via eglGetProcAddress("eglQueryString"): OpenGL stripped, Metal preserved
    auto procQS = reinterpret_cast<EglQueryStringFn>(eglGPA("eglQueryString"));
    CHECK(procQS != nullptr);
    const char *ext2 = procQS(nullptr, kEglExtensions);
    CHECK(ext2 != nullptr);
    CHECK(!hasExtensionToken(ext2, kExtAngleOpenGL));
    CHECK(hasExtensionToken(ext2, kExtAngleMetal));

    // 3. Non-null display or non-EGL_EXTENSIONS query must pass through completely untouched
    int dummyDisplay = 1;
    const char *dpyExt = procQS(&dummyDisplay, kEglExtensions);
    CHECK(dpyExt && hasExtensionToken(dpyExt, kExtAngleOpenGL) && hasExtensionToken(dpyExt, kExtAngleMetal));
    const char *ver = procQS(nullptr, 0x3054 /* EGL_VERSION */);
    CHECK(ver && std::strcmp(ver, "1.5 (ANGLE mock)") == 0);

    dlclose(eglHandle);
    unlink(glesSrc.c_str());
    unlink(glesBin.c_str());
    unlink(eglSrc.c_str());
    unlink(eglBin.c_str());
    rmdir(dir.c_str());
}

int main() {
    runUnitChecks();
    runMachOEndToEndCheck();
    std::printf("PASS: AnglePreferMetal unit + Mach-O end-to-end checks 100%% GREEN\n");
    return 0;
}
