// SPDX-License-Identifier: MIT
// Host unit tests for MslSignatureParser.h (pure C++17, no Metal/macOS dependencies).
//
// Build:
//   clang++ -std=c++17 -Wall -Wextra -Werror -I. tests/msl_signature_parser_test.cpp -o /tmp/msl_signature_parser_test
//   /tmp/msl_signature_parser_test
#include "../MslSignatureParser.h"

#include <cstdio>
#include <cstdlib>
#include <string>

static int gFailures = 0;

static void expect(bool cond, const char *expr, int line) {
    if (!cond) {
        std::fprintf(stderr, "FAIL:%d: %s\n", line, expr);
        ++gFailures;
    }
}

#define EXPECT(cond) expect((cond), #cond, __LINE__)

static void testSanitizer() {
    EXPECT(m31SanitizeAdditionalCompilerArgs(nullptr).empty());
    EXPECT(m31SanitizeAdditionalCompilerArgs("").empty());
    EXPECT(m31SanitizeAdditionalCompilerArgs("  \t\n  ").empty());
    EXPECT(m31SanitizeAdditionalCompilerArgs("  -a   -b\n\t-c ") == "-a -b -c");
    EXPECT(m31SanitizeAdditionalCompilerArgs("-DNAME=\"hello world\" -DX") == "-DNAME=\"hello world\" -DX");
    EXPECT(m31SanitizeAdditionalCompilerArgs("-DSTR=\"a\\\"b\" -DX") == "-DSTR=\"a\\\"b\" -DX");
    EXPECT(m31SanitizeAdditionalCompilerArgs("-DOK=1 -DBAD=\"unterminated") == "-DOK=1");
    EXPECT(m31SanitizeAdditionalCompilerArgs("\"-DBAD").empty());
    EXPECT(m31SanitizeAdditionalCompilerArgs("-DOK=1 -DBAD=\"abc\\") == "-DOK=1");
    std::string controls = "-a";
    controls.push_back('\x01');
    controls.push_back('\x7f');
    controls += "-b";
    EXPECT(m31SanitizeAdditionalCompilerArgs(controls.c_str()) == "-a-b");

    const std::string longArg = std::string(4080, 'a') + " -DBAD=\"" + std::string(100, 'b');
    const std::string cleaned = m31SanitizeAdditionalCompilerArgs(longArg.c_str());
    EXPECT(cleaned.size() <= 4096);
    EXPECT(cleaned == std::string(4080, 'a'));
    // Truncation outside a quoted token keeps the complete tokens that fit.
    const std::string longPlain = std::string(4090, 'a') + " -DBAD=1111111111";
    const std::string plainCleaned = m31SanitizeAdditionalCompilerArgs(longPlain.c_str());
    EXPECT(plainCleaned.size() == 4096);
    EXPECT(plainCleaned == std::string(4090, 'a') + " -DBAD");
}

static void testHalfColorFlag() {
    EXPECT(!m33HasCiHalfColorFlag(nullptr));
    EXPECT(!m33HasCiHalfColorFlag(""));
    EXPECT(m33HasCiHalfColorFlag("-D_CI_HALF_COLOR_"));
    EXPECT(!m33HasCiHalfColorFlag("-D_CI_HALF_COLOR_=0"));
    EXPECT(m33HasCiHalfColorFlag("-D_CI_HALF_COLOR_=1"));
    EXPECT(m33HasCiHalfColorFlag("-D_CI_HALF_COLOR_=1 -D_CI_HALF_COLOR_"));
    EXPECT(m33HasCiHalfColorFlag("-D_CI_HALF_COLOR_=0 -D_CI_HALF_COLOR_=1"));
    // A later definition overrides an earlier one, including turning it back off.
    EXPECT(!m33HasCiHalfColorFlag("-D_CI_HALF_COLOR_ -D_CI_HALF_COLOR_=0"));
    EXPECT(!m33HasCiHalfColorFlag("-D_CI_HALF_COLOR_=1 -D_CI_HALF_COLOR_=0"));
    EXPECT(m33HasCiHalfColorFlag("\"-D_CI_HALF_COLOR_=0\" -D_CI_HALF_COLOR_"));
    EXPECT(!m33HasCiHalfColorFlag("\"-D_CI_HALF_COLOR_\" \"-D_CI_HALF_COLOR_=0\""));
    // A longer macro name is not the flag.
    EXPECT(!m33HasCiHalfColorFlag("-D_CI_HALF_COLOR_EXTRA"));
    EXPECT(!m33HasCiHalfColorFlag("-DNOT_CI_HALF_COLOR_"));
}

static void testUnnamedParameters() {
    const char *src =
        "#include <CoreImage/CoreImage.h>\n"
        "extern \"C\" float4 unnamed(coreimage::sampler, const float4, constant float4, struct Foo) {\n"
        "  return float4(0);\n"
        "}\n";
    const M32ParsedSignature sig = m33ParseMslFunctionSignature(src, "unnamed", 5u, false);
    EXPECT(sig.found);
    EXPECT(sig.returnDataType == 6u);
    EXPECT(sig.params.size() == 4u);
    if (sig.params.size() == 4u) {
        EXPECT(sig.params[0].name == "arg0");
        EXPECT(sig.params[0].dataType == kM32DataTypeStruct);
        EXPECT(sig.params[0].structTypeName == "coreimage::sampler");
        EXPECT(sig.params[0].index == 0u);
        EXPECT(sig.params[1].name == "arg1");
        EXPECT(sig.params[1].dataType == 6u);
        EXPECT(sig.params[1].index == 1u);
        EXPECT(sig.params[2].name == "arg2");
        EXPECT(sig.params[2].dataType == 6u);
        EXPECT(sig.params[2].index == 2u);
        EXPECT(sig.params[3].name == "arg3");
        EXPECT(sig.params[3].dataType == kM32DataTypeStruct);
        EXPECT(sig.params[3].structTypeName == "Foo");
        EXPECT(sig.params[3].index == 3u);
    }

    // Unnamed qualified template and metal::sampler parameters in a compute kernel.
    const char *kSrc =
        "kernel void k(metal::sampler, texture2d<float>) {\n"
        "}\n";
    const M32ParsedSignature ksig = m33ParseMslFunctionSignature(kSrc, "k", 3u, false);
    EXPECT(ksig.found);
    EXPECT(ksig.returnDataType == kM32DataTypeVoid);
    EXPECT(ksig.params.size() == 2u);
    if (ksig.params.size() == 2u) {
        EXPECT(ksig.params[0].name == "arg0");
        EXPECT(ksig.params[0].dataType == kM32DataTypeSampler);
        EXPECT(ksig.params[1].name == "arg1");
        EXPECT(ksig.params[1].argType == kM32ArgTypeTexture);
        EXPECT(ksig.params[1].dataType == kM32DataTypeTexture);
    }

    // Named parameters that carry qualifiers/namespaces must keep their names.
    const char *namedSrc =
        "extern \"C\" float4 named(const float4 color, coreimage::sampler src) {\n"
        "  return color;\n"
        "}\n";
    const M32ParsedSignature nsig = m33ParseMslFunctionSignature(namedSrc, "named", 5u, false);
    EXPECT(nsig.found);
    EXPECT(nsig.params.size() == 2u);
    if (nsig.params.size() == 2u) {
        EXPECT(nsig.params[0].name == "color");
        EXPECT(nsig.params[0].dataType == 6u);
        EXPECT(nsig.params[1].name == "src");
        EXPECT(nsig.params[1].structTypeName == "coreimage::sampler");
    }
}

static void testCoreImageKernelFlavors() {
    // CIColorKernel: returns a color (float4 / vec4) and samples with coreimage::sampler.
    const char *colorSrc =
        "extern \"C\" float4 myColor(coreimage::sampler src, float4 color) {\n"
        "  return src.sample(src.transform(color.xy));\n"
        "}\n";
    const M32ParsedSignature colorSig = m33ParseMslFunctionSignature(colorSrc, "myColor", 5u, false);
    EXPECT(colorSig.found);
    EXPECT(colorSig.returnDataType == 6u);
    EXPECT(colorSig.params.size() == 2u);
    if (colorSig.params.size() == 2u) {
        EXPECT(colorSig.params[0].name == "src");
        EXPECT(colorSig.params[0].structTypeName == "coreimage::sampler");
        EXPECT(colorSig.params[1].name == "color");
        EXPECT(colorSig.params[1].dataType == 6u);
    }

    // CIWarpKernel: returns destination coordinates (float2).
    const char *warpSrc =
        "extern \"C\" float2 myWarp(coreimage::sampler src, float4 dest) {\n"
        "  return dest.xy;\n"
        "}\n";
    const M32ParsedSignature warpSig = m33ParseMslFunctionSignature(warpSrc, "myWarp", 5u, false);
    EXPECT(warpSig.found);
    EXPECT(warpSig.returnDataType == 4u);
    EXPECT(warpSig.params.size() == 2u);
    if (warpSig.params.size() == 2u) {
        EXPECT(warpSig.params[0].structTypeName == "coreimage::sampler");
        EXPECT(warpSig.params[1].dataType == 6u);
    }

    // CIBlendKernel: two samplers, returns a color.
    const char *blendSrc =
        "extern \"C\" float4 myBlend(coreimage::sampler fg, coreimage::sampler bg) {\n"
        "  return fg.sample(fg.transform(float2(0)));\n"
        "}\n";
    const M32ParsedSignature blendSig = m33ParseMslFunctionSignature(blendSrc, "myBlend", 5u, false);
    EXPECT(blendSig.found);
    EXPECT(blendSig.returnDataType == 6u);
    EXPECT(blendSig.params.size() == 2u);
    if (blendSig.params.size() == 2u) {
        EXPECT(blendSig.params[0].name == "fg");
        EXPECT(blendSig.params[0].structTypeName == "coreimage::sampler");
        EXPECT(blendSig.params[1].name == "bg");
        EXPECT(blendSig.params[1].structTypeName == "coreimage::sampler");
    }

    // _CI_HALF_COLOR_ switches vec4 / sampler reflection to half data types and sampler_h.
    const char *halfSrc =
        "extern \"C\" vec4 myHalf(coreimage::sampler) {\n"
        "  return vec4(0);\n"
        "}\n";
    const M32ParsedSignature fullSig = m33ParseMslFunctionSignature(halfSrc, "myHalf", 5u, false);
    EXPECT(fullSig.found);
    EXPECT(fullSig.returnDataType == 6u);
    EXPECT(fullSig.params.size() == 1u);
    if (fullSig.params.size() == 1u) {
        EXPECT(fullSig.params[0].name == "arg0");
        EXPECT(fullSig.params[0].structTypeName == "coreimage::sampler");
    }
    const M32ParsedSignature halfSig = m33ParseMslFunctionSignature(halfSrc, "myHalf", 5u, true);
    EXPECT(halfSig.found);
    EXPECT(halfSig.returnDataType == 19u);
    EXPECT(halfSig.params.size() == 1u);
    if (halfSig.params.size() == 1u) {
        EXPECT(halfSig.params[0].structTypeName == "coreimage::sampler_h");
    }
}

static void testStitchableVsFcikernelLowering() {
    const char *src =
        "extern \"C\" [[stitchable]] float4 stitchKernel(coreimage::sampler src, float4 p) {\n"
        "  return p;\n"
        "}\n";

    const M32ParsedSignature visible = m33ParseMslFunctionSignature(src, "stitchKernel", 5u, false);
    EXPECT(visible.found);
    EXPECT(visible.returnDataType == 6u);
    EXPECT(visible.params.size() == 2u);
    if (visible.params.size() == 2u) {
        EXPECT(visible.params[0].name == "src");
        EXPECT(visible.params[0].argType == kM32ArgTypeValue);
        EXPECT(visible.params[0].dataType == kM32DataTypeStruct);
        EXPECT(visible.params[0].structTypeName == "coreimage::sampler");
        EXPECT(visible.params[1].name == "p");
        EXPECT(visible.params[1].dataType == 6u);
    }

    // Legacy -fcikernel (functionType != 5) lowers coreimage::sampler into four arguments:
    // texture2d (58), metal::sampler (59), constant float4x4& (60), float2 (4).
    const M32ParsedSignature legacy = m33ParseMslFunctionSignature(src, "stitchKernel", 4u, false);
    EXPECT(legacy.found);
    EXPECT(legacy.params.size() == 5u);
    if (legacy.params.size() == 5u) {
        EXPECT(legacy.params[0].name == "src_t");
        EXPECT(legacy.params[0].dataType == kM32DataTypeTexture);
        EXPECT(legacy.params[0].index == 0u);
        EXPECT(legacy.params[1].name == "src_s");
        EXPECT(legacy.params[1].dataType == kM32DataTypeSampler);
        EXPECT(legacy.params[1].index == 1u);
        EXPECT(legacy.params[2].name == "src_m");
        EXPECT(legacy.params[2].dataType == kM32DataTypePointer);
        EXPECT(legacy.params[2].index == 2u);
        EXPECT(legacy.params[3].name == "src_dc");
        EXPECT(legacy.params[3].dataType == 4u);
        EXPECT(legacy.params[3].index == 3u);
        EXPECT(legacy.params[4].name == "p");
        EXPECT(legacy.params[4].dataType == 6u);
        EXPECT(legacy.params[4].index == 4u);
    }

    // Unnamed legacy sampler lowers with generated names and preserves sequential indexes.
    const char *legacyUnnamed =
        "extern \"C\" float4 legacy(coreimage::sampler, float4) {\n"
        "  return float4(0);\n"
        "}\n";
    const M32ParsedSignature lsig = m33ParseMslFunctionSignature(legacyUnnamed, "legacy", 4u, false);
    EXPECT(lsig.found);
    EXPECT(lsig.params.size() == 5u);
    if (lsig.params.size() == 5u) {
        EXPECT(lsig.params[0].name == "arg0_t");
        EXPECT(lsig.params[1].name == "arg0_s");
        EXPECT(lsig.params[2].name == "arg0_m");
        EXPECT(lsig.params[3].name == "arg0_dc");
        EXPECT(lsig.params[4].name == "arg4");
        EXPECT(lsig.params[4].dataType == 6u);
        EXPECT(lsig.params[4].index == 4u);
    }
}

static void testTypeAliases() {
    const char *src =
        "typedef coreimage::sampler CISampler;\n"
        "typedef float4 Color;\n"
        "using ColorAlias = Color;\n"
        "using SamplerAlias = CISampler;\n"
        "extern \"C\" ColorAlias aliasFn(SamplerAlias src, Color color) {\n"
        "  return color;\n"
        "}\n";
    const M32ParsedSignature sig = m33ParseMslFunctionSignature(src, "aliasFn", 5u, false);
    EXPECT(sig.found);
    EXPECT(sig.returnDataType == 6u);
    EXPECT(sig.params.size() == 2u);
    if (sig.params.size() == 2u) {
        EXPECT(sig.params[0].name == "src");
        EXPECT(sig.params[0].dataType == kM32DataTypeStruct);
        EXPECT(sig.params[0].structTypeName == "coreimage::sampler");
        EXPECT(sig.params[1].name == "color");
        EXPECT(sig.params[1].dataType == 6u);
    }
}

int main() {
    testSanitizer();
    testHalfColorFlag();
    testUnnamedParameters();
    testCoreImageKernelFlavors();
    testStitchableVsFcikernelLowering();
    testTypeAliases();
    if (gFailures) {
        std::fprintf(stderr, "%d failure(s)\n", gFailures);
        return 1;
    }
    std::printf("msl_signature_parser_test PASS\n");
    return 0;
}
