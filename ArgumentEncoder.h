// SPDX-License-Identifier: MIT
// Included after the buffer, texture and sampler types in NativeBridgeMetalFrontend.mm.
// No copies of the buffer: ImageIO writes constants through the returned pointer.
// As with direct bindings, the caller declares indirect resources with useResource(s).
@interface NBArgumentEncoder : NBObject
- (instancetype)initWithLayout:(NmbArgumentLayout *)layout;
@end

@implementation NBArgumentEncoder {
 NmbArgumentLayout *_layout;
 id<MTLBuffer> _destination;
 NSUInteger _size, _alignment, _base;
}
- (instancetype)initWithLayout:(NmbArgumentLayout *)layout {
 if(!(self=[super init])) { nmb_argument_release(layout); return nil; }
 _layout=layout;
 _size=nmb_argument_length(layout);
 _alignment=nmb_argument_alignment(layout);
 if(!_size || !_alignment || (_alignment & (_alignment-1)))return nil;
 return self;
}
- (void)dealloc {nmb_argument_release(_layout);}
- (NSUInteger)encodedLength {return _size;}
- (NSUInteger)alignment {return _alignment;}
- (void)setArgumentBuffer:(id<MTLBuffer>)buffer startOffset:(NSUInteger)start arrayElement:(NSUInteger)element {
 // Clear the previous binding first, including on invalid rebinding.
 _destination=nil;_base=0;
 if(!buffer)return;
 const NSUInteger length=buffer.length;
 if(start>length || element>=(length-start)/_size)return;
 const NSUInteger base=start+element*_size;
 if(base%_alignment || buffer.storageMode==MTLStorageModePrivate || !buffer.contents)return;
 _destination=buffer;
 _base=base;
}
- (void)setArgumentBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset {
 [self setArgumentBuffer:buffer startOffset:offset arrayElement:0];
}
- (void *)slot:(NSUInteger)index kind:(uint32_t)kind {
 if(!_destination)return nullptr;
 const uint64_t offset=nmb_argument_offset(_layout,index,kind);
 if(offset>=_size || (kind!=NMB_ARG_CONSTANT && _size-offset<sizeof(uint64_t)))return nullptr;
 auto *bytes=static_cast<uint8_t *>(_destination.contents);
 return bytes?bytes+_base+offset:nullptr;
}
- (void *)constantDataAtIndex:(NSUInteger)index {
 return [self slot:index kind:NMB_ARG_CONSTANT];
}
- (void)setTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index {
 void *out=[self slot:index kind:NMB_ARG_TEXTURE];if(!out)return;
 if(texture && ![(id)texture isKindOfClass:[NBTexture class]])return;
 const uint64_t value=texture?nmb_texture_argument_id(((NBTexture *)texture).handle):0;
 memcpy(out,&value,sizeof value);
}
- (void)setSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index {
 void *out=[self slot:index kind:NMB_ARG_SAMPLER];if(!out)return;
 if(sampler && ![(id)sampler isKindOfClass:[NBSampler class]])return;
 const uint64_t value=sampler?nmb_sampler_argument_id(((NBSampler *)sampler).handle):0;
 memcpy(out,&value,sizeof value);
}
- (void)setBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index {
 void *out=[self slot:index kind:NMB_ARG_BUFFER];if(!out)return;
 if(buffer && (![(id)buffer isKindOfClass:[NBBuffer class]] || offset>=buffer.length))return;
 const uint64_t address=buffer?buffer.gpuAddress:0;
 if(address && offset>UINT64_MAX-address)return;
 const uint64_t value=address?address+offset:0;
 memcpy(out,&value,sizeof value);
}
- (void)setBuffers:(const id<MTLBuffer> __unsafe_unretained [])buffers offsets:(const NSUInteger [])offsets withRange:(NSRange)range {
 if(!buffers || !offsets || range.length>NSUIntegerMax-range.location)return;
 for(NSUInteger n=0;n<range.length;n++)[self setBuffer:buffers[n] offset:offsets[n] atIndex:range.location+n];
}
- (void)setTextures:(const id<MTLTexture> __unsafe_unretained [])textures withRange:(NSRange)range {
 if(!textures || range.length>NSUIntegerMax-range.location)return;
 for(NSUInteger n=0;n<range.length;n++)[self setTexture:textures[n] atIndex:range.location+n];
}
- (void)setSamplerStates:(const id<MTLSamplerState> __unsafe_unretained [])samplers withRange:(NSRange)range {
 if(!samplers || range.length>NSUIntegerMax-range.location)return;
 for(NSUInteger n=0;n<range.length;n++)[self setSamplerState:samplers[n] atIndex:range.location+n];
}
- (void)zeroSlotAtIndex:(NSUInteger)index kind:(uint32_t)kind {
 void *out=[self slot:index kind:kind];if(!out)return;
 const uint64_t zero=0;
 memcpy(out,&zero,sizeof zero);
}
- (void)setComputePipelineState:(id<MTLComputePipelineState>)pipeline atIndex:(NSUInteger)index {
 (void)pipeline;[self zeroSlotAtIndex:index kind:NMB_ARG_COMPUTE_PIPELINE];
}
- (void)setComputePipelineStates:(const id<MTLComputePipelineState> __unsafe_unretained [])pipelines withRange:(NSRange)range {
 if(!pipelines || range.length>NSUIntegerMax-range.location)return;
 for(NSUInteger n=0;n<range.length;n++)[self setComputePipelineState:pipelines[n] atIndex:range.location+n];
}
- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)pipeline atIndex:(NSUInteger)index {
 (void)pipeline;[self zeroSlotAtIndex:index kind:NMB_ARG_RENDER_PIPELINE];
}
- (void)setRenderPipelineStates:(const id<MTLRenderPipelineState> __unsafe_unretained [])pipelines withRange:(NSRange)range {
 if(!pipelines || range.length>NSUIntegerMax-range.location)return;
 for(NSUInteger n=0;n<range.length;n++)[self setRenderPipelineState:pipelines[n] atIndex:range.location+n];
}
- (void)setIndirectCommandBuffer:(id<MTLIndirectCommandBuffer>)icb atIndex:(NSUInteger)index {
 (void)icb;[self zeroSlotAtIndex:index kind:NMB_ARG_INDIRECT_COMMAND_BUFFER];
}
- (void)setIndirectCommandBuffers:(const id<MTLIndirectCommandBuffer> __unsafe_unretained [])icbs withRange:(NSRange)range {
 if(!icbs || range.length>NSUIntegerMax-range.location)return;
 for(NSUInteger n=0;n<range.length;n++)[self setIndirectCommandBuffer:icbs[n] atIndex:range.location+n];
}
- (void)setVisibleFunctionTable:(id<MTLVisibleFunctionTable>)table atIndex:(NSUInteger)index {
 (void)table;[self zeroSlotAtIndex:index kind:NMB_ARG_VISIBLE_FUNCTION_TABLE];
}
- (void)setVisibleFunctionTables:(const id<MTLVisibleFunctionTable> __unsafe_unretained [])tables withRange:(NSRange)range {
 if(!tables || range.length>NSUIntegerMax-range.location)return;
 for(NSUInteger n=0;n<range.length;n++)[self setVisibleFunctionTable:tables[n] atIndex:range.location+n];
}
- (void)setIntersectionFunctionTable:(id<MTLIntersectionFunctionTable>)table atIndex:(NSUInteger)index {
 (void)table;[self zeroSlotAtIndex:index kind:NMB_ARG_INTERSECTION_FUNCTION_TABLE];
}
- (void)setIntersectionFunctionTables:(const id<MTLIntersectionFunctionTable> __unsafe_unretained [])tables withRange:(NSRange)range {
 if(!tables || range.length>NSUIntegerMax-range.location)return;
 for(NSUInteger n=0;n<range.length;n++)[self setIntersectionFunctionTable:tables[n] atIndex:range.location+n];
}
- (void)setAccelerationStructure:(id<MTLAccelerationStructure>)as atIndex:(NSUInteger)index {
 (void)as;[self zeroSlotAtIndex:index kind:NMB_ARG_ACCELERATION_STRUCTURE];
}
- (id<MTLArgumentEncoder>)newArgumentEncoderForBufferAtIndex:(NSUInteger)index {
 return nbArgumentEncoder(nmb_argument_child(_layout,index));
}
@end
static id<MTLArgumentEncoder> nbArgumentEncoder(NmbArgumentLayout *layout) {
 if(!layout)return nil;
 return (id<MTLArgumentEncoder>)[[NBArgumentEncoder alloc] initWithLayout:layout];
}
