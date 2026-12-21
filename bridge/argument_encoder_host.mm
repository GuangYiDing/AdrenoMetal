// SPDX-License-Identifier: MIT
// reflection/argument_buffers.ll and metal-answers.txt in the pinned translator.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "../NativeBridgeMetalFrontend.h"
#include "NativeMetalObjects.h"
#include <cstdio>
#include <cstring>
static unsigned missing=0;
static void onMissing(const char *,const char *) { ++missing; }
#define CHECK(x) do { if(!(x)) {std::fprintf(stderr,"failed line %d: %s\n",__LINE__,#x);return 1;} } while(0)
int main(int argc,char **argv) {@autoreleasepool {
 CHECK(argc==4);
 id<MTLDevice> d=native_bridge_metal_open(argv[1],argv[2],0x6e6d62,onMissing);
 CHECK(d);
 NSData *air=[NSData dataWithContentsOfFile:@(argv[3])];
 CHECK(air);
 id<MTLLibrary> lib=native_bridge_metal_library_with_air(air.bytes,air.length);
 CHECK(lib);
 id<MTLFunction> f=[lib newFunctionWithName:@"reflection_argument_buffers"];
 CHECK(f && [f respondsToSelector:@selector(newArgumentEncoderWithBufferIndex:)]);
 id<MTLArgumentEncoder> e=[f newArgumentEncoderWithBufferIndex:0];
 CHECK(e && e.device==d && e.encodedLength==224 && e.alignment==16);
 CHECK(![f newArgumentEncoderWithBufferIndex:2] && ![f newArgumentEncoderWithBufferIndex:NSUIntegerMax]);
 CHECK(![e constantDataAtIndex:7] && ![e newArgumentEncoderForBufferAtIndex:2]);
 id<MTLArgumentEncoder> nested=[e newArgumentEncoderForBufferAtIndex:15];
 CHECK(nested && nested.encodedLength==8 && nested.alignment==8);
 id<MTLBuffer> b=[d newBufferWithLength:480 options:MTLResourceStorageModeShared];
 CHECK(b && b.contents);
 auto *base=(uint8_t *)b.contents;
 memset(base,0x5a,480);
 [e setArgumentBuffer:b startOffset:16 arrayElement:1];
 auto *p=base+240;
 CHECK([e constantDataAtIndex:7]==p+56 && [e constantDataAtIndex:8]==p+64);
 CHECK([e constantDataAtIndex:20]==p+160 && [e constantDataAtIndex:21]==p+164);
 CHECK(![e constantDataAtIndex:0] && ![e constantDataAtIndex:NSUIntegerMax]);
 auto word=[&](size_t at){uint64_t v;memcpy(&v,p+at,8);return v;};
 const uint64_t blank=0x5a5a5a5a5a5a5a5a;
 [e setTexture:nil atIndex:7];CHECK(word(56)==blank);
 MTLTextureDescriptor *td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:8 height:8 mipmapped:NO];
 id<MTLTexture> texture=[d newTextureWithDescriptor:td];
 MTLSamplerDescriptor *sd=[MTLSamplerDescriptor new];sd.supportArgumentBuffers=YES;
 id<MTLSamplerState> sampler=[d newSamplerStateWithDescriptor:sd];
 CHECK(texture && sampler);
 [e setTexture:texture atIndex:0];[e setSamplerState:sampler atIndex:1];
 const uint64_t tid=word(0),sid=word(8);
 CHECK(tid && sid && tid!=blank && sid!=blank);
 id<MTLTexture> ts[]={texture,nil,texture};
 [e setTextures:ts withRange:NSMakeRange(3,3)];
 CHECK(word(24)==tid && !word(32) && word(40)==tid);
 [e setTexture:texture atIndex:26];[e setSamplerState:sampler atIndex:27];
 CHECK(word(200)==tid && word(208)==sid);
 id<MTLSamplerState> ss[]={nil,sampler};
 [e setSamplerStates:ss withRange:NSMakeRange(16,2)];
 CHECK(!word(128) && word(136)==sid);
 id<MTLBuffer> bs[]={b,b};NSUInteger offsets[]={8,32};
 [e setBuffers:bs offsets:offsets withRange:NSMakeRange(18,2)];
 CHECK(b.gpuAddress && word(144)==b.gpuAddress+8 && word(152)==b.gpuAddress+32);
 [e setBuffer:b offset:SIZE_MAX atIndex:2];CHECK(word(16)==blank);
 [e setBuffer:nil offset:0 atIndex:2];CHECK(!word(16));
 for(unsigned i=0;i<480;++i)if(i<240 || i>=464)CHECK(base[i]==0x5a);
 [e setArgumentBuffer:b offset:272];CHECK(![e constantDataAtIndex:7]);
 [e setArgumentBuffer:b offset:1];CHECK(![e constantDataAtIndex:7]);
 [e setArgumentBuffer:b startOffset:0 arrayElement:NSUIntegerMax];CHECK(![e constantDataAtIndex:7]);
 [e setArgumentBuffer:b offset:0];CHECK([e constantDataAtIndex:7]==base+56);
 [e setArgumentBuffer:nil offset:0];CHECK(![e constantDataAtIndex:7]);
 id<MTLArgumentEncoder> implicit=[f newArgumentEncoderWithBufferIndex:1];
 CHECK(implicit && implicit.encodedLength==32 && implicit.alignment==8);
 [implicit setArgumentBuffer:b offset:0];CHECK([implicit constantDataAtIndex:3]==base+24);
 CHECK(missing==0);
 puts("PASS argument encoder: layouts, IDs, binding ranges, array elements, nested encoder, sentinels, invalid inputs");
 return 0;
}}
