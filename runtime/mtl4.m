// The Metal 4 command layer of the renderer (mtl4.h).
#import "mtl4.h"
#include "rt.h"
#include <pthread.h>
#include <stdatomic.h>
#include <string.h>

#define M4_BUFS 31u                // the largest argument tables (MTL4ArgumentTableDescriptor)
#define M4_TEXS 128u
#define M4_SMPS 16u
#define M4_CHUNK (64u << 10)       // the memory of set*Bytes: chunks of this size per command buffer
#define M4_ALIGN 256u

// the stages of the work before an encoder that it waits for (all work of the queue), and of its own commands
static const MTLStages ALL_STAGES = MTLStageAll;
static const MTLStages RENDER_STAGES = MTLStageVertex | MTLStageFragment;
static const MTLStages COMPUTE_STAGES = MTLStageDispatch | MTLStageBlit | MTLStageAccelerationStructure;

// the keep set of a command buffer: retained objects, compared and hashed by address
static const void *keep_retain(CFAllocatorRef a, const void *v) { (void)a; return CFRetain(v); }
static void keep_release(CFAllocatorRef a, const void *v) { (void)a; CFRelease(v); }
static const CFSetCallBacks keep_cb = {0, keep_retain, keep_release, NULL, NULL, NULL};

@interface M4Queue () {
@public
    id<MTLDevice> _dev;
    id<MTL4CommandQueue> _q;
    id<MTLFence> _fence;
    id<MTL4ArgumentTable> _tv, _tf, _tc;   // vertex, fragment, compute (the encoders use one at a time)
    NSMutableArray<M4Cmd *> *_all;
    NSUInteger _max;
    uint64_t _stamp;                       // command buffers recorded
    pthread_mutex_t _mu;
    pthread_cond_t _cv;
    NSMutableArray *_layer_sets;           // the residency sets of the drawables (CAMetalLayer) on the queue
}
- (void)addLayerSet:(id<MTLResidencySet>)s;
@end

@interface M4Cmd () {
@public
    __unsafe_unretained M4Queue *_q;       // the queue outlives its command buffers
    id<MTL4CommandBuffer> _cb;
    id<MTL4CommandAllocator> _alloc;
    id<MTLResidencySet> _rs;
    CFMutableSetRef _keep, _prev_keep;     // _prev_keep: the last use; released after the commit of this use
    CFMutableSetRef _keep_c;               // the drawables and their textures: released at completion (a kept drawable
                                           // does not go back to its layer)
    uint64_t _stamp;                       // the recording count of the queue at the last begin (the oldest is reused first)
    NSMutableArray *_handlers;
    NSMutableArray<id<CAMetalDrawable>> *_drawables;
    NSMutableArray<NSNumber *> *_durations;   // -1: present at once
    NSMutableArray<id<MTLResidencySet>> *_extra_sets;
    NSMutableArray<id<MTLBuffer>> *_chunks;
    NSUInteger _ci, _co;                   // the chunk of set*Bytes and the offset in it
    id _open;                              // the open encoder of this layer (M4Render or M4Compute)
    int _recording;
    _Atomic int _free;                     // 1: completed and its handlers ran (the queue can record it again)
    MTLCommandBufferStatus _status;
    NSError *_error;
    CFTimeInterval _t0, _t1;
}
- (void)encoderEnded:(id)e;
@end

static void m4_fatal_nil(id o, const char *what) { if (!o) rt_fatal("[mtl4] Metal did not create %s", what); }

// the command buffer keeps `o` (any object)
static inline int keep_obj(M4Cmd *c, __unsafe_unretained id o) {
    if (!o || CFSetContainsValue(c->_keep, (__bridge const void *)o)) return 0;
    CFSetAddValue(c->_keep, (__bridge const void *)o);
    return 1;
}
// a buffer or acceleration structure: kept and resident
static inline void keep_alloc(M4Cmd *c, __unsafe_unretained id<MTLAllocation> a) {
    if (keep_obj(c, a)) [c->_rs addAllocation:a];
}
// a texture: kept, and its allocation resident (a view shares the allocation of its parent; a texture of a buffer the
// allocation of the buffer; a texture placed in a heap the heap; the drawables (IOSurface)
// are in the residency set of their layer)
static inline void keep_tex(M4Cmd *c, __unsafe_unretained id<MTLTexture> t) {
    if (!t || CFSetContainsValue(c->_keep, (__bridge const void *)t) || CFSetContainsValue(c->_keep_c, (__bridge const void *)t)) return;
    id<MTLTexture> r = t;
    while (r.parentTexture) r = r.parentTexture;
    if (r.iosurface) { CFSetAddValue(c->_keep_c, (__bridge const void *)t); return; }
    CFSetAddValue(c->_keep, (__bridge const void *)t);
    id<MTLBuffer> b = r.buffer;
    id<MTLHeap> h = b ? b.heap : r.heap;
    [c->_rs addAllocation:h ? (id<MTLAllocation>)h : b ? (id<MTLAllocation>)b : (id<MTLAllocation>)r];
}
// a copy of `n` bytes in memory of the command buffer: its GPU address
static MTLGPUAddress cmd_bytes(M4Cmd *c, const void *p, NSUInteger n) {
    NSUInteger need = (n + M4_ALIGN - 1) & ~(NSUInteger)(M4_ALIGN - 1);
    if (!need) need = M4_ALIGN;
    if (need > M4_CHUNK) {
        id<MTLBuffer> b = [c->_q->_dev newBufferWithLength:need options:MTLResourceStorageModeShared];
        if (!b) rt_fatal("[mtl4] out of GPU memory for %lu bytes of constants", (unsigned long)n);
        memcpy(b.contents, p, n);
        keep_alloc(c, b);
        return b.gpuAddress;
    }
    if (c->_ci >= c->_chunks.count || c->_co + need > M4_CHUNK) {
        if (c->_ci < c->_chunks.count) { c->_ci++; c->_co = 0; }
        if (c->_ci >= c->_chunks.count) {
            id<MTLBuffer> b = [c->_q->_dev newBufferWithLength:M4_CHUNK options:MTLResourceStorageModeShared];
            if (!b) rt_fatal("[mtl4] out of GPU memory for the constants of a command buffer");
            [c->_chunks addObject:b];
        }
    }
    id<MTLBuffer> b = c->_chunks[c->_ci];
    keep_alloc(c, b);
    memcpy((uint8_t *)b.contents + c->_co, p, n);
    MTLGPUAddress a = b.gpuAddress + c->_co;
    c->_co += need;
    return a;
}

// ---------------- render encoder ----------------
@implementation M4Render {
    __unsafe_unretained M4Cmd *_c;
    id<MTL4RenderCommandEncoder> _e;
    __unsafe_unretained id<MTL4ArgumentTable> _tv, _tf;
    MTLGPUAddress _vbase[M4_BUFS], _fbase[M4_BUFS];
}
- (instancetype)initWithCmd:(M4Cmd *)c encoder:(id<MTL4RenderCommandEncoder>)e {
    if (!(self = [super init])) return nil;
    _c = c; _e = e; _tv = c->_q->_tv; _tf = c->_q->_tf;
    [e barrierAfterQueueStages:ALL_STAGES beforeStages:RENDER_STAGES visibilityOptions:MTL4VisibilityOptionDevice];
    [e setArgumentTable:_tv atStages:MTLRenderStageVertex];
    [e setArgumentTable:_tf atStages:MTLRenderStageFragment];
    return self;
}
- (NSString *)label { return _e.label; }
- (void)setLabel:(NSString *)l { _e.label = l; }
- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)s { keep_obj(_c, s); [_e setRenderPipelineState:s]; }
- (void)setDepthStencilState:(id<MTLDepthStencilState>)s { keep_obj(_c, s); [_e setDepthStencilState:s]; }
- (void)setViewport:(MTLViewport)v { [_e setViewport:v]; }
- (void)setScissorRect:(MTLScissorRect)r { [_e setScissorRect:r]; }
- (void)setCullMode:(MTLCullMode)m { [_e setCullMode:m]; }
- (void)setFrontFacingWinding:(MTLWinding)w { [_e setFrontFacingWinding:w]; }
- (void)setTriangleFillMode:(MTLTriangleFillMode)m { [_e setTriangleFillMode:m]; }
- (void)setDepthBias:(float)bias slopeScale:(float)slope clamp:(float)clamp { [_e setDepthBias:bias slopeScale:slope clamp:clamp]; }
- (void)setBlendColorRed:(float)r green:(float)g blue:(float)b alpha:(float)a { [_e setBlendColorRed:r green:g blue:b alpha:a]; }
- (void)setStencilReferenceValue:(uint32_t)v { [_e setStencilReferenceValue:v]; }
- (void)setVisibilityResultMode:(MTLVisibilityResultMode)m offset:(NSUInteger)off { [_e setVisibilityResultMode:m offset:off]; }
static void tab_buf(M4Cmd *c, id<MTL4ArgumentTable> t, MTLGPUAddress *base, id<MTLBuffer> b, NSUInteger off, NSUInteger i) {
    if (i >= M4_BUFS) rt_fatal("[mtl4] buffer index %lu", (unsigned long)i);
    if (!b) { base[i] = 0; return; }
    keep_alloc(c, b);
    base[i] = b.gpuAddress;
    [t setAddress:base[i] + off atIndex:i];
}
static void tab_off(id<MTL4ArgumentTable> t, const MTLGPUAddress *base, NSUInteger off, NSUInteger i) {
    if (i >= M4_BUFS || !base[i]) rt_fatal("[mtl4] buffer offset at index %lu without a buffer", (unsigned long)i);
    [t setAddress:base[i] + off atIndex:i];
}
static void tab_bytes(M4Cmd *c, id<MTL4ArgumentTable> t, MTLGPUAddress *base, const void *p, NSUInteger n, NSUInteger i) {
    if (i >= M4_BUFS) rt_fatal("[mtl4] buffer index %lu", (unsigned long)i);
    base[i] = 0;
    [t setAddress:cmd_bytes(c, p, n) atIndex:i];
}
static void tab_tex(M4Cmd *c, id<MTL4ArgumentTable> t, id<MTLTexture> x, NSUInteger i) {
    if (i >= M4_TEXS) rt_fatal("[mtl4] texture index %lu", (unsigned long)i);
    MTLResourceID r = {0};
    if (x) { keep_tex(c, x); r = x.gpuResourceID; }
    [t setTexture:r atIndex:i];
}
static void tab_smp(M4Cmd *c, id<MTL4ArgumentTable> t, id<MTLSamplerState> s, NSUInteger i) {
    if (i >= M4_SMPS) rt_fatal("[mtl4] sampler index %lu", (unsigned long)i);
    MTLResourceID r = {0};
    if (s) { keep_obj(c, s); r = s.gpuResourceID; }
    [t setSamplerState:r atIndex:i];
}
static void tab_as(M4Cmd *c, id<MTL4ArgumentTable> t, id<MTLAccelerationStructure> a, NSUInteger i) {
    if (i >= M4_BUFS) rt_fatal("[mtl4] buffer index %lu", (unsigned long)i);
    MTLResourceID r = {0};
    if (a) { keep_alloc(c, a); r = a.gpuResourceID; }
    [t setResource:r atBufferIndex:i];
}
- (void)setVertexBuffer:(id<MTLBuffer>)b offset:(NSUInteger)off atIndex:(NSUInteger)i { tab_buf(_c, _tv, _vbase, b, off, i); }
- (void)setVertexBufferOffset:(NSUInteger)off atIndex:(NSUInteger)i { tab_off(_tv, _vbase, off, i); }
- (void)setVertexBytes:(const void *)p length:(NSUInteger)n atIndex:(NSUInteger)i { tab_bytes(_c, _tv, _vbase, p, n, i); }
- (void)setVertexTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i { tab_tex(_c, _tv, t, i); }
- (void)setVertexSamplerState:(id<MTLSamplerState>)s atIndex:(NSUInteger)i { tab_smp(_c, _tv, s, i); }
- (void)setFragmentBuffer:(id<MTLBuffer>)b offset:(NSUInteger)off atIndex:(NSUInteger)i { tab_buf(_c, _tf, _fbase, b, off, i); }
- (void)setFragmentBufferOffset:(NSUInteger)off atIndex:(NSUInteger)i { tab_off(_tf, _fbase, off, i); }
- (void)setFragmentBytes:(const void *)p length:(NSUInteger)n atIndex:(NSUInteger)i { tab_bytes(_c, _tf, _fbase, p, n, i); }
- (void)setFragmentTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i { tab_tex(_c, _tf, t, i); }
- (void)setFragmentSamplerState:(id<MTLSamplerState>)s atIndex:(NSUInteger)i { tab_smp(_c, _tf, s, i); }
- (void)setFragmentAccelerationStructure:(id<MTLAccelerationStructure>)a atBufferIndex:(NSUInteger)i {
    if (i < M4_BUFS) _fbase[i] = 0;
    tab_as(_c, _tf, a, i);
}
- (void)useResource:(id<MTLResource>)r usage:(MTLResourceUsage)u stages:(MTLRenderStages)s {
    if ([r conformsToProtocol:@protocol(MTLTexture)]) keep_tex(_c, (id<MTLTexture>)r);
    else keep_alloc(_c, (id<MTLAllocation>)r);
}
- (void)drawPrimitives:(MTLPrimitiveType)t vertexStart:(NSUInteger)start vertexCount:(NSUInteger)n {
    [_e drawPrimitives:t vertexStart:start vertexCount:n];
}
- (void)drawPrimitives:(MTLPrimitiveType)t vertexStart:(NSUInteger)start vertexCount:(NSUInteger)n instanceCount:(NSUInteger)inst {
    [_e drawPrimitives:t vertexStart:start vertexCount:n instanceCount:inst];
}
- (void)drawPrimitives:(MTLPrimitiveType)t vertexStart:(NSUInteger)start vertexCount:(NSUInteger)n instanceCount:(NSUInteger)inst
          baseInstance:(NSUInteger)base {
    [_e drawPrimitives:t vertexStart:start vertexCount:n instanceCount:inst baseInstance:base];
}
static void index_range(M4Cmd *c, id<MTLBuffer> ib, NSUInteger off, MTLGPUAddress *a, NSUInteger *len) {
    NSUInteger l = ib.length;
    if (off > l) rt_fatal("[mtl4] index buffer offset %lu past the end (%lu bytes)", (unsigned long)off, (unsigned long)l);
    keep_alloc(c, ib);
    *a = ib.gpuAddress + off; *len = l - off;
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)t indexCount:(NSUInteger)n indexType:(MTLIndexType)it
                  indexBuffer:(id<MTLBuffer>)ib indexBufferOffset:(NSUInteger)off {
    MTLGPUAddress a; NSUInteger len; index_range(_c, ib, off, &a, &len);
    [_e drawIndexedPrimitives:t indexCount:n indexType:it indexBuffer:a indexBufferLength:len];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)t indexCount:(NSUInteger)n indexType:(MTLIndexType)it
                  indexBuffer:(id<MTLBuffer>)ib indexBufferOffset:(NSUInteger)off instanceCount:(NSUInteger)inst {
    MTLGPUAddress a; NSUInteger len; index_range(_c, ib, off, &a, &len);
    [_e drawIndexedPrimitives:t indexCount:n indexType:it indexBuffer:a indexBufferLength:len instanceCount:inst];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)t indexCount:(NSUInteger)n indexType:(MTLIndexType)it
                  indexBuffer:(id<MTLBuffer>)ib indexBufferOffset:(NSUInteger)off instanceCount:(NSUInteger)inst
                   baseVertex:(NSInteger)bv baseInstance:(NSUInteger)bi {
    MTLGPUAddress a; NSUInteger len; index_range(_c, ib, off, &a, &len);
    [_e drawIndexedPrimitives:t indexCount:n indexType:it indexBuffer:a indexBufferLength:len instanceCount:inst
                   baseVertex:bv baseInstance:bi];
}
- (void)endEncoding {
    if (!_e) rt_fatal("[mtl4] a render encoder ended twice");
    [_e updateFence:_c->_q->_fence afterEncoderStages:RENDER_STAGES];
    [_e endEncoding];
    _e = nil;
    [_c encoderEnded:self];
}
@end

// ---------------- compute encoder ----------------
@implementation M4Compute {
    __unsafe_unretained M4Cmd *_c;
    id<MTL4ComputeCommandEncoder> _e;
    __unsafe_unretained id<MTL4ArgumentTable> _t;
    MTLGPUAddress _base[M4_BUFS];
    int _serial, _ops;
}
- (instancetype)initWithCmd:(M4Cmd *)c encoder:(id<MTL4ComputeCommandEncoder>)e serial:(int)serial {
    if (!(self = [super init])) return nil;
    _c = c; _e = e; _t = c->_q->_tc; _serial = serial;
    [e barrierAfterQueueStages:ALL_STAGES beforeStages:COMPUTE_STAGES visibilityOptions:MTL4VisibilityOptionDevice];
    [e setArgumentTable:_t];
    return self;
}
- (NSString *)label { return _e.label; }
- (void)setLabel:(NSString *)l { _e.label = l; }
// a command of a serial encoder waits for the commands before it (the order of Metal 3)
static inline void op(M4Compute *s) {
    if (s->_serial && s->_ops)
        [s->_e barrierAfterEncoderStages:COMPUTE_STAGES beforeEncoderStages:COMPUTE_STAGES visibilityOptions:MTL4VisibilityOptionDevice];
    s->_ops++;
}
- (void)setComputePipelineState:(id<MTLComputePipelineState>)s { keep_obj(_c, s); [_e setComputePipelineState:s]; }
- (void)setBuffer:(id<MTLBuffer>)b offset:(NSUInteger)off atIndex:(NSUInteger)i { tab_buf(_c, _t, _base, b, off, i); }
- (void)setBufferOffset:(NSUInteger)off atIndex:(NSUInteger)i { tab_off(_t, _base, off, i); }
- (void)setBytes:(const void *)p length:(NSUInteger)n atIndex:(NSUInteger)i { tab_bytes(_c, _t, _base, p, n, i); }
- (void)setTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i { tab_tex(_c, _t, t, i); }
- (void)setTextures:(const __strong id<MTLTexture> [])t withRange:(NSRange)r {
    for (NSUInteger k = 0; k < r.length; k++) tab_tex(_c, _t, t[k], r.location + k);
}
- (void)setSamplerState:(id<MTLSamplerState>)s atIndex:(NSUInteger)i { tab_smp(_c, _t, s, i); }
- (void)setAccelerationStructure:(id<MTLAccelerationStructure>)a atBufferIndex:(NSUInteger)i {
    if (i < M4_BUFS) _base[i] = 0;
    tab_as(_c, _t, a, i);
}
- (void)setThreadgroupMemoryLength:(NSUInteger)n atIndex:(NSUInteger)i { [_e setThreadgroupMemoryLength:n atIndex:i]; }
- (void)useResource:(id<MTLResource>)r usage:(MTLResourceUsage)u {
    if ([r conformsToProtocol:@protocol(MTLTexture)]) keep_tex(_c, (id<MTLTexture>)r);
    else keep_alloc(_c, (id<MTLAllocation>)r);
}
- (void)memoryBarrierWithScope:(MTLBarrierScope)scope {
    [_e barrierAfterEncoderStages:COMPUTE_STAGES beforeEncoderStages:COMPUTE_STAGES visibilityOptions:MTL4VisibilityOptionDevice];
}
- (void)dispatchThreads:(MTLSize)grid threadsPerThreadgroup:(MTLSize)tg { op(self); [_e dispatchThreads:grid threadsPerThreadgroup:tg]; }
- (void)dispatchThreadgroups:(MTLSize)groups threadsPerThreadgroup:(MTLSize)tg {
    op(self); [_e dispatchThreadgroups:groups threadsPerThreadgroup:tg];
}
- (void)dispatchThreadgroupsWithIndirectBuffer:(id<MTLBuffer>)b indirectBufferOffset:(NSUInteger)off threadsPerThreadgroup:(MTLSize)tg {
    keep_alloc(_c, b);
    op(self); [_e dispatchThreadgroupsWithIndirectBuffer:b.gpuAddress + off threadsPerThreadgroup:tg];
}
- (void)copyFromTexture:(id<MTLTexture>)src sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl sourceOrigin:(MTLOrigin)so
             sourceSize:(MTLSize)size toTexture:(id<MTLTexture>)dst destinationSlice:(NSUInteger)ds
       destinationLevel:(NSUInteger)dl destinationOrigin:(MTLOrigin)dorg {
    keep_tex(_c, src); keep_tex(_c, dst); op(self);
    [_e copyFromTexture:src sourceSlice:ss sourceLevel:sl sourceOrigin:so sourceSize:size toTexture:dst destinationSlice:ds
       destinationLevel:dl destinationOrigin:dorg];
}
- (void)copyFromTexture:(id<MTLTexture>)src sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl toTexture:(id<MTLTexture>)dst
       destinationSlice:(NSUInteger)ds destinationLevel:(NSUInteger)dl sliceCount:(NSUInteger)nsl levelCount:(NSUInteger)nl {
    keep_tex(_c, src); keep_tex(_c, dst); op(self);
    [_e copyFromTexture:src sourceSlice:ss sourceLevel:sl toTexture:dst destinationSlice:ds destinationLevel:dl sliceCount:nsl
             levelCount:nl];
}
- (void)copyFromTexture:(id<MTLTexture>)src toTexture:(id<MTLTexture>)dst {
    keep_tex(_c, src); keep_tex(_c, dst); op(self);
    [_e copyFromTexture:src toTexture:dst];
}
- (void)copyFromBuffer:(id<MTLBuffer>)src sourceOffset:(NSUInteger)so sourceBytesPerRow:(NSUInteger)row
   sourceBytesPerImage:(NSUInteger)img sourceSize:(MTLSize)size toTexture:(id<MTLTexture>)dst
      destinationSlice:(NSUInteger)ds destinationLevel:(NSUInteger)dl destinationOrigin:(MTLOrigin)dorg {
    keep_alloc(_c, src); keep_tex(_c, dst); op(self);
    [_e copyFromBuffer:src sourceOffset:so sourceBytesPerRow:row sourceBytesPerImage:img sourceSize:size toTexture:dst
      destinationSlice:ds destinationLevel:dl destinationOrigin:dorg];
}
- (void)copyFromTexture:(id<MTLTexture>)src sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl sourceOrigin:(MTLOrigin)so
             sourceSize:(MTLSize)size toBuffer:(id<MTLBuffer>)dst destinationOffset:(NSUInteger)doff
 destinationBytesPerRow:(NSUInteger)row destinationBytesPerImage:(NSUInteger)img {
    keep_tex(_c, src); keep_alloc(_c, dst); op(self);
    [_e copyFromTexture:src sourceSlice:ss sourceLevel:sl sourceOrigin:so sourceSize:size toBuffer:dst destinationOffset:doff
 destinationBytesPerRow:row destinationBytesPerImage:img];
}
- (void)copyFromTexture:(id<MTLTexture>)src sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl sourceOrigin:(MTLOrigin)so
             sourceSize:(MTLSize)size toBuffer:(id<MTLBuffer>)dst destinationOffset:(NSUInteger)doff
 destinationBytesPerRow:(NSUInteger)row destinationBytesPerImage:(NSUInteger)img options:(MTLBlitOption)opt {
    keep_tex(_c, src); keep_alloc(_c, dst); op(self);
    [_e copyFromTexture:src sourceSlice:ss sourceLevel:sl sourceOrigin:so sourceSize:size toBuffer:dst destinationOffset:doff
 destinationBytesPerRow:row destinationBytesPerImage:img options:opt];
}
- (void)copyFromBuffer:(id<MTLBuffer>)src sourceOffset:(NSUInteger)so toBuffer:(id<MTLBuffer>)dst destinationOffset:(NSUInteger)doff
                  size:(NSUInteger)n {
    keep_alloc(_c, src); keep_alloc(_c, dst); op(self);
    [_e copyFromBuffer:src sourceOffset:so toBuffer:dst destinationOffset:doff size:n];
}
- (void)generateMipmapsForTexture:(id<MTLTexture>)t { keep_tex(_c, t); op(self); [_e generateMipmapsForTexture:t]; }
- (void)fillBuffer:(id<MTLBuffer>)b range:(NSRange)r value:(uint8_t)v { keep_alloc(_c, b); op(self); [_e fillBuffer:b range:r value:v]; }
- (void)buildAccelerationStructure:(id<MTLAccelerationStructure>)as descriptor:(MTL4AccelerationStructureDescriptor *)desc
                     scratchBuffer:(id<MTLBuffer>)scratch scratchBufferOffset:(NSUInteger)off {
    NSUInteger l = scratch.length;
    if (off > l) rt_fatal("[mtl4] scratch offset %lu past the end (%lu bytes)", (unsigned long)off, (unsigned long)l);
    keep_alloc(_c, as); keep_alloc(_c, scratch); keep_obj(_c, desc); op(self);
    [_e buildAccelerationStructure:as descriptor:desc scratchBuffer:MTL4BufferRangeMake(scratch.gpuAddress + off, l - off)];
}
- (void)endEncoding {
    if (!_e) rt_fatal("[mtl4] a compute encoder ended twice");
    [_e updateFence:_c->_q->_fence afterEncoderStages:COMPUTE_STAGES];
    [_e endEncoding];
    _e = nil;
    [_c encoderEnded:self];
}
@end

// ---------------- command buffer ----------------
@implementation M4Cmd
- (instancetype)initWithQueue:(M4Queue *)q {
    if (!(self = [super init])) return nil;
    _q = q;
    _cb = [q->_dev newCommandBuffer]; m4_fatal_nil(_cb, "a command buffer");
    _alloc = [q->_dev newCommandAllocator]; m4_fatal_nil(_alloc, "a command allocator");
    MTLResidencySetDescriptor *rd = [MTLResidencySetDescriptor new];
    rd.initialCapacity = 1024;
    NSError *err = nil;
    _rs = [q->_dev newResidencySetWithDescriptor:rd error:&err];
    if (!_rs) rt_fatal("[mtl4] Metal did not create a residency set (%s)", err ? err.localizedDescription.UTF8String : "no error");
    _keep = CFSetCreateMutable(NULL, 0, &keep_cb);
    _keep_c = CFSetCreateMutable(NULL, 0, &keep_cb);
    if (!_keep || !_keep_c) rt_fatal("[mtl4] out of memory");
    _handlers = [NSMutableArray new]; _drawables = [NSMutableArray new]; _durations = [NSMutableArray new];
    _extra_sets = [NSMutableArray new]; _chunks = [NSMutableArray new];
    return self;
}
- (void)dealloc {
    if (_keep) CFRelease(_keep);
    if (_prev_keep) CFRelease(_prev_keep);
    if (_keep_c) CFRelease(_keep_c);
}
// recording starts (the queue checked that the last use completed)
- (void)begin {
    [_alloc reset];
    [_cb beginCommandBufferWithAllocator:_alloc];
    [_rs removeAllAllocations];   // committed with the allocations of this use (commit)
    if (_prev_keep) CFRelease(_prev_keep);
    _prev_keep = _keep;
    _keep = CFSetCreateMutable(NULL, 0, &keep_cb);
    if (!_keep) rt_fatal("[mtl4] out of memory");
    [_handlers removeAllObjects]; [_drawables removeAllObjects]; [_durations removeAllObjects]; [_extra_sets removeAllObjects];
    _ci = 0; _co = 0;
    _open = nil; _status = MTLCommandBufferStatusNotEnqueued; _error = nil; _t0 = _t1 = 0;
    _cb.label = nil;
    _recording = 1;
    atomic_store(&_free, 0);
}
- (NSString *)label { return _cb.label; }
- (void)setLabel:(NSString *)l { _cb.label = l; }
- (MTLCommandBufferStatus)status { return _status; }
- (NSError *)error { return _error; }
- (CFTimeInterval)GPUStartTime { return _t0; }
- (CFTimeInterval)GPUEndTime { return _t1; }
- (id<MTLFence>)fence { return _q->_fence; }
- (void)check_new_encoder {
    if (!_recording) rt_fatal("[mtl4] an encoder on a committed command buffer");
    if (_open) rt_fatal("[mtl4] a new encoder while an encoder is open");
}
- (void)encoderEnded:(id)e { if (_open == e) _open = nil; }
- (M4Render *)renderCommandEncoderWithDescriptor:(MTL4RenderPassDescriptor *)p {
    [self check_new_encoder];
    for (NSUInteger i = 0; i < 8; i++) {
        MTLRenderPassColorAttachmentDescriptor *a = p.colorAttachments[i];
        if (a.texture) keep_tex(self, a.texture);
        if (a.resolveTexture) keep_tex(self, a.resolveTexture);
    }
    MTLRenderPassDepthAttachmentDescriptor *da = p.depthAttachment;
    if (da.texture) keep_tex(self, da.texture);
    if (da.resolveTexture) keep_tex(self, da.resolveTexture);
    MTLRenderPassStencilAttachmentDescriptor *sa = p.stencilAttachment;
    if (sa.texture) keep_tex(self, sa.texture);
    if (sa.resolveTexture) keep_tex(self, sa.resolveTexture);
    if (p.visibilityResultBuffer) keep_alloc(self, p.visibilityResultBuffer);
    id<MTL4RenderCommandEncoder> e = [_cb renderCommandEncoderWithDescriptor:p];
    m4_fatal_nil(e, "a render encoder");
    M4Render *r = [[M4Render alloc] initWithCmd:self encoder:e];
    _open = r;
    return r;
}
- (M4Compute *)compute:(int)serial {
    [self check_new_encoder];
    id<MTL4ComputeCommandEncoder> e = [_cb computeCommandEncoder];
    m4_fatal_nil(e, "a compute encoder");
    M4Compute *c = [[M4Compute alloc] initWithCmd:self encoder:e serial:serial];
    _open = c;
    return c;
}
- (M4Compute *)computeCommandEncoder { return [self compute:1]; }
- (M4Compute *)computeCommandEncoderWithDispatchType:(MTLDispatchType)t { return [self compute:t == MTLDispatchTypeSerial]; }
- (M4Compute *)blitCommandEncoder { return [self compute:1]; }
- (M4Compute *)accelerationStructureCommandEncoder { return [self compute:1]; }
- (void)keep:(id)o {
    if ([o conformsToProtocol:@protocol(MTLTexture)]) keep_tex(self, o);
    else if ([o conformsToProtocol:@protocol(MTLAllocation)]) keep_alloc(self, o);
    else keep_obj(self, o);
}
- (void)useResidencySet:(id<MTLResidencySet>)s {
    for (id<MTLResidencySet> x in _extra_sets) if (x == s) return;
    [_extra_sets addObject:s];
}
- (id<MTL4CommandBuffer>)external {
    if (!_recording) rt_fatal("[mtl4] external encoding on a committed command buffer");
    if (_open) rt_fatal("[mtl4] external encoding while an encoder is open");
    return _cb;
}
- (void)addCompletedHandler:(void (^)(M4Cmd *))h { [_handlers addObject:[h copy]]; }
- (void)presentDrawable:(id<CAMetalDrawable>)d { [self presentDrawable:d afterMinimumDuration:-1.0]; }
- (void)presentDrawable:(id<CAMetalDrawable>)d afterMinimumDuration:(CFTimeInterval)t {
    CFSetAddValue(_keep_c, (__bridge const void *)d);
    [_drawables addObject:d];
    [_durations addObject:@(t)];
    id<MTLResidencySet> ls = d.layer.residencySet;
    if (ls) [_q addLayerSet:ls];
}
- (void)commit {
    if (!_recording) rt_fatal("[mtl4] a command buffer committed twice");
    if (_open) rt_fatal("[mtl4] commit with an open encoder");
    [_rs commit];
    if (_prev_keep) { CFRelease(_prev_keep); _prev_keep = NULL; }   // not in the committed set any more (begin)
    [_cb useResidencySet:_rs];
    for (id<MTLResidencySet> s in _extra_sets) [_cb useResidencySet:s];
    [_cb endCommandBuffer];
    _recording = 0;
    id<MTL4CommandQueue> q = _q->_q;
    // local copies: the feedback handler can run before the presents below
    NSArray<id<CAMetalDrawable>> *drs = [_drawables copy];
    NSArray<NSNumber *> *durs = [_durations copy];
    [_drawables removeAllObjects]; [_durations removeAllObjects];
    for (id<CAMetalDrawable> d in drs) [q waitForDrawable:d];
    MTL4CommitOptions *o = [MTL4CommitOptions new];
    __unsafe_unretained M4Cmd *me = self;   // the queue keeps its command buffers (M4Queue._all)
    __unsafe_unretained M4Queue *mq = _q;
    [o addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
        me->_error = fb.error;
        me->_status = fb.error ? MTLCommandBufferStatusError : MTLCommandBufferStatusCompleted;
        me->_t0 = fb.GPUStartTime; me->_t1 = fb.GPUEndTime;
        for (void (^h)(M4Cmd *) in me->_handlers) h(me);
        [me->_handlers removeAllObjects];   // the objects of the handlers go now
        CFSetRemoveAllValues(me->_keep_c);   // the drawables go back to their layers
        pthread_mutex_lock(&mq->_mu);
        atomic_store(&me->_free, 1);
        pthread_cond_broadcast(&mq->_cv);
        pthread_mutex_unlock(&mq->_mu);
    }];
    id<MTL4CommandBuffer> cbs[1] = {_cb};
    [q commit:cbs count:1 options:o];
    NSUInteger n = drs.count;
    for (NSUInteger i = 0; i < n; i++) {
        id<CAMetalDrawable> d = drs[i];
        [q signalDrawable:d];
        double t = durs[i].doubleValue;
        if (t >= 0.0) [d presentAfterMinimumDuration:t]; else [d present];
    }
}
@end

// ---------------- queue ----------------
@implementation M4Queue
- (instancetype)initWithDevice:(id<MTLDevice>)dev maxCommandBufferCount:(NSUInteger)n {
    if (!(self = [super init])) return nil;
    if (![dev supportsFamily:MTLGPUFamilyMetal4]) return nil;
    _dev = dev; _max = n ? n : 1;
    _q = [dev newMTL4CommandQueue];
    if (!_q) return nil;
    _fence = [dev newFence];
    if (!_fence) return nil;
    MTL4ArgumentTableDescriptor *td = [MTL4ArgumentTableDescriptor new];
    td.maxBufferBindCount = M4_BUFS; td.maxTextureBindCount = M4_TEXS; td.maxSamplerStateBindCount = M4_SMPS;
    td.initializeBindings = YES;
    NSError *err = nil;
    _tv = [dev newArgumentTableWithDescriptor:td error:&err];
    _tf = _tv ? [dev newArgumentTableWithDescriptor:td error:&err] : nil;
    _tc = _tf ? [dev newArgumentTableWithDescriptor:td error:&err] : nil;
    if (!_tc) { rt_graphics_error(NULL, "[mtl4] Metal did not create the argument tables (%s)", err ? err.localizedDescription.UTF8String : "no error"); return nil; }
    _all = [NSMutableArray new];
    _layer_sets = [NSMutableArray new];
    pthread_mutex_init(&_mu, NULL);
    pthread_cond_init(&_cv, NULL);
    return self;
}
- (id<MTLDevice>)device { return _dev; }
- (id<MTL4CommandQueue>)queue { return _q; }
- (void)addLayerSet:(id<MTLResidencySet>)s {
    for (id<MTLResidencySet> x in _layer_sets) if (x == s) return;
    [_layer_sets addObject:s];
    [_q addResidencySet:s];
}
- (M4Cmd *)commandBuffer {
    M4Cmd *pick = nil;
    pthread_mutex_lock(&_mu);
    for (;;) {
        for (M4Cmd *c in _all) if (atomic_load(&c->_free) && (!pick || c->_stamp < pick->_stamp)) pick = c;
        if (pick || _all.count < _max) break;
        pthread_cond_wait(&_cv, &_mu);
    }
    pthread_mutex_unlock(&_mu);
    if (!pick) {
        pick = [[M4Cmd alloc] initWithQueue:self];
        [_all addObject:pick];
    }
    pick->_stamp = ++_stamp;
    [pick begin];
    return pick;
}
@end

id<MTL4Compiler> m4_compiler(id<MTLDevice> dev) {
    static id<MTL4Compiler> c;
    static int tried;
    if (!tried) {
        tried = 1;
        NSError *err = nil;
        c = [dev newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&err];
        if (!c) rt_graphics_error(NULL, "[mtl4] Metal did not create a Metal 4 compiler (%s)", err ? err.localizedDescription.UTF8String : "no error");
    }
    return c;
}
