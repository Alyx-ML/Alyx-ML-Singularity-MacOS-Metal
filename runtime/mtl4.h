// The Metal 4 command layer of the renderer (d3d9_metal.m, d3d9_enhance.m).
//
// Metal 4 has no hazard tracking and its command buffers keep no references to the resources that they use. This
// layer gives the renderer the guarantees that it had on Metal 3:
// - Lifetime: a command buffer keeps every object that its encoders use (bound, attachment, copy source or target,
//   or given to keep:) until the GPU completed it.
// - Residency: those allocations are in the residency set of the command buffer when it is committed.
// - Order: every encoder starts with a barrier after all earlier work of the queue; in a serial compute encoder
//   (blits, dispatches, acceleration structure builds) each command waits for the commands before it. A concurrent
//   compute encoder orders its dispatches only at memoryBarrierWithScope: (as on Metal 3).
// - Binding: the encoder methods have the shapes of Metal 3 (setVertexBuffer:offset:atIndex:, setBytes:length:atIndex:
//   ...) and write argument tables. set*Bytes copies the bytes into memory of the command buffer.
// - Completion: addCompletedHandler: runs after the GPU completed the command buffer, with its status, error and
//   GPU times (from the commit feedback).
// Encoding is single-threaded: one thread records the command buffers of a queue.
#pragma once
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

@class M4Queue, M4Cmd;

@interface M4Render : NSObject
@property (nullable, copy, nonatomic) NSString *label;
- (void)setRenderPipelineState:(nonnull id<MTLRenderPipelineState>)s;
- (void)setDepthStencilState:(nullable id<MTLDepthStencilState>)s;
- (void)setViewport:(MTLViewport)v;
- (void)setScissorRect:(MTLScissorRect)r;
- (void)setCullMode:(MTLCullMode)m;
- (void)setFrontFacingWinding:(MTLWinding)w;
- (void)setTriangleFillMode:(MTLTriangleFillMode)m;
- (void)setDepthBias:(float)bias slopeScale:(float)slope clamp:(float)clamp;
- (void)setBlendColorRed:(float)r green:(float)g blue:(float)b alpha:(float)a;
- (void)setStencilReferenceValue:(uint32_t)v;
- (void)setVisibilityResultMode:(MTLVisibilityResultMode)m offset:(NSUInteger)off;
- (void)setVertexBuffer:(nullable id<MTLBuffer>)b offset:(NSUInteger)off atIndex:(NSUInteger)i;
- (void)setVertexBufferOffset:(NSUInteger)off atIndex:(NSUInteger)i;
- (void)setVertexBytes:(nonnull const void *)p length:(NSUInteger)n atIndex:(NSUInteger)i;
- (void)setVertexTexture:(nullable id<MTLTexture>)t atIndex:(NSUInteger)i;
- (void)setVertexSamplerState:(nullable id<MTLSamplerState>)s atIndex:(NSUInteger)i;
- (void)setFragmentBuffer:(nullable id<MTLBuffer>)b offset:(NSUInteger)off atIndex:(NSUInteger)i;
- (void)setFragmentBufferOffset:(NSUInteger)off atIndex:(NSUInteger)i;
- (void)setFragmentBytes:(nonnull const void *)p length:(NSUInteger)n atIndex:(NSUInteger)i;
- (void)setFragmentTexture:(nullable id<MTLTexture>)t atIndex:(NSUInteger)i;
- (void)setFragmentSamplerState:(nullable id<MTLSamplerState>)s atIndex:(NSUInteger)i;
- (void)setFragmentAccelerationStructure:(nullable id<MTLAccelerationStructure>)a atBufferIndex:(NSUInteger)i;
// the GPU reads `r` in this encoder without a binding (the instances of a bound acceleration structure)
- (void)useResource:(nonnull id<MTLResource>)r usage:(MTLResourceUsage)u stages:(MTLRenderStages)s;
- (void)drawPrimitives:(MTLPrimitiveType)t vertexStart:(NSUInteger)start vertexCount:(NSUInteger)n;
- (void)drawPrimitives:(MTLPrimitiveType)t vertexStart:(NSUInteger)start vertexCount:(NSUInteger)n
         instanceCount:(NSUInteger)inst;
- (void)drawPrimitives:(MTLPrimitiveType)t vertexStart:(NSUInteger)start vertexCount:(NSUInteger)n
         instanceCount:(NSUInteger)inst baseInstance:(NSUInteger)base;
- (void)drawIndexedPrimitives:(MTLPrimitiveType)t indexCount:(NSUInteger)n indexType:(MTLIndexType)it
                  indexBuffer:(nonnull id<MTLBuffer>)ib indexBufferOffset:(NSUInteger)off;
- (void)drawIndexedPrimitives:(MTLPrimitiveType)t indexCount:(NSUInteger)n indexType:(MTLIndexType)it
                  indexBuffer:(nonnull id<MTLBuffer>)ib indexBufferOffset:(NSUInteger)off instanceCount:(NSUInteger)inst;
- (void)drawIndexedPrimitives:(MTLPrimitiveType)t indexCount:(NSUInteger)n indexType:(MTLIndexType)it
                  indexBuffer:(nonnull id<MTLBuffer>)ib indexBufferOffset:(NSUInteger)off instanceCount:(NSUInteger)inst
                   baseVertex:(NSInteger)bv baseInstance:(NSUInteger)bi;
- (void)endEncoding;
@end

// a compute encoder: dispatches, copies (the blit commands of Metal 3) and acceleration structure builds
@interface M4Compute : NSObject
@property (nullable, copy, nonatomic) NSString *label;
- (void)setComputePipelineState:(nonnull id<MTLComputePipelineState>)s;
- (void)setBuffer:(nullable id<MTLBuffer>)b offset:(NSUInteger)off atIndex:(NSUInteger)i;
- (void)setBufferOffset:(NSUInteger)off atIndex:(NSUInteger)i;
- (void)setBytes:(nonnull const void *)p length:(NSUInteger)n atIndex:(NSUInteger)i;
- (void)setTexture:(nullable id<MTLTexture>)t atIndex:(NSUInteger)i;
- (void)setTextures:(const __strong id<MTLTexture> _Nullable [_Nonnull])t withRange:(NSRange)r;
- (void)setSamplerState:(nullable id<MTLSamplerState>)s atIndex:(NSUInteger)i;
- (void)setAccelerationStructure:(nullable id<MTLAccelerationStructure>)a atBufferIndex:(NSUInteger)i;
- (void)setThreadgroupMemoryLength:(NSUInteger)n atIndex:(NSUInteger)i;
- (void)useResource:(nonnull id<MTLResource>)r usage:(MTLResourceUsage)u;
- (void)memoryBarrierWithScope:(MTLBarrierScope)scope;
- (void)dispatchThreads:(MTLSize)grid threadsPerThreadgroup:(MTLSize)tg;
- (void)dispatchThreadgroups:(MTLSize)groups threadsPerThreadgroup:(MTLSize)tg;
- (void)dispatchThreadgroupsWithIndirectBuffer:(nonnull id<MTLBuffer>)b indirectBufferOffset:(NSUInteger)off
                         threadsPerThreadgroup:(MTLSize)tg;
- (void)copyFromTexture:(nonnull id<MTLTexture>)src sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl
           sourceOrigin:(MTLOrigin)so sourceSize:(MTLSize)size toTexture:(nonnull id<MTLTexture>)dst
       destinationSlice:(NSUInteger)ds destinationLevel:(NSUInteger)dl destinationOrigin:(MTLOrigin)dorg;
- (void)copyFromTexture:(nonnull id<MTLTexture>)src sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl
              toTexture:(nonnull id<MTLTexture>)dst destinationSlice:(NSUInteger)ds destinationLevel:(NSUInteger)dl
             sliceCount:(NSUInteger)nsl levelCount:(NSUInteger)nl;
- (void)copyFromTexture:(nonnull id<MTLTexture>)src toTexture:(nonnull id<MTLTexture>)dst;
- (void)copyFromBuffer:(nonnull id<MTLBuffer>)src sourceOffset:(NSUInteger)so sourceBytesPerRow:(NSUInteger)row
     sourceBytesPerImage:(NSUInteger)img sourceSize:(MTLSize)size toTexture:(nonnull id<MTLTexture>)dst
        destinationSlice:(NSUInteger)ds destinationLevel:(NSUInteger)dl destinationOrigin:(MTLOrigin)dorg;
- (void)copyFromTexture:(nonnull id<MTLTexture>)src sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl
           sourceOrigin:(MTLOrigin)so sourceSize:(MTLSize)size toBuffer:(nonnull id<MTLBuffer>)dst
      destinationOffset:(NSUInteger)doff destinationBytesPerRow:(NSUInteger)row destinationBytesPerImage:(NSUInteger)img;
- (void)copyFromTexture:(nonnull id<MTLTexture>)src sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl
           sourceOrigin:(MTLOrigin)so sourceSize:(MTLSize)size toBuffer:(nonnull id<MTLBuffer>)dst
      destinationOffset:(NSUInteger)doff destinationBytesPerRow:(NSUInteger)row destinationBytesPerImage:(NSUInteger)img
                options:(MTLBlitOption)opt;
- (void)copyFromBuffer:(nonnull id<MTLBuffer>)src sourceOffset:(NSUInteger)so toBuffer:(nonnull id<MTLBuffer>)dst
     destinationOffset:(NSUInteger)doff size:(NSUInteger)n;
- (void)generateMipmapsForTexture:(nonnull id<MTLTexture>)t;
- (void)fillBuffer:(nonnull id<MTLBuffer>)b range:(NSRange)r value:(uint8_t)v;
// the scratch range is from `off` to the end of `scratch`; the geometry and instance buffers of `desc` go to keep:
- (void)buildAccelerationStructure:(nonnull id<MTLAccelerationStructure>)as
                        descriptor:(nonnull MTL4AccelerationStructureDescriptor *)desc
                     scratchBuffer:(nonnull id<MTLBuffer>)scratch scratchBufferOffset:(NSUInteger)off;
- (void)endEncoding;
@end

@interface M4Cmd : NSObject
@property (nullable, copy, nonatomic) NSString *label;
// valid in a completed handler: MTLCommandBufferStatusCompleted or MTLCommandBufferStatusError
@property (readonly) MTLCommandBufferStatus status;
@property (readonly, nullable) NSError *error;
@property (readonly) CFTimeInterval GPUStartTime, GPUEndTime;
- (nonnull M4Render *)renderCommandEncoderWithDescriptor:(nonnull MTL4RenderPassDescriptor *)p;
- (nonnull M4Compute *)computeCommandEncoder;   // serial
- (nonnull M4Compute *)computeCommandEncoderWithDispatchType:(MTLDispatchType)t;
- (nonnull M4Compute *)blitCommandEncoder;      // serial
- (nonnull M4Compute *)accelerationStructureCommandEncoder;   // serial
// the command buffer keeps `o` (an MTLResource or any object) until the GPU completed it; MTLResources are resident
- (void)keep:(nonnull id)o;
// a residency set of other code (MTSR) for this command buffer
- (void)useResidencySet:(nonnull id<MTLResidencySet>)s;
// for code that encodes into the Metal 4 command buffer itself (MetalFX, MTSR): no encoder of this layer is open.
// The returned fence is updated by the end of every encoder of this layer: such code waits for it (MetalFX fence)
// before it reads what the earlier encoders wrote. The encoders of this layer after it wait for all earlier work.
- (nonnull id<MTL4CommandBuffer>)external;
@property (readonly, nonnull) id<MTLFence> fence;
- (void)addCompletedHandler:(nonnull void (^)(M4Cmd *_Nonnull cb))h;
- (void)presentDrawable:(nonnull id<CAMetalDrawable>)d;
- (void)presentDrawable:(nonnull id<CAMetalDrawable>)d afterMinimumDuration:(CFTimeInterval)t;
- (void)commit;
@end

// the Metal 4 compiler of the process (MetalFX, MTSR); nil after a log when Metal does not create it
#ifdef __cplusplus
extern "C"
#endif
id<MTL4Compiler> _Nullable m4_compiler(id<MTLDevice> _Nonnull dev);

@interface M4Queue : NSObject
- (nullable instancetype)initWithDevice:(nonnull id<MTLDevice>)dev maxCommandBufferCount:(NSUInteger)n;
@property (readonly, nonnull) id<MTLDevice> device;
@property (readonly, nonnull) id<MTL4CommandQueue> queue;
// a command buffer that is recording (waits when maxCommandBufferCount are in flight)
- (nonnull M4Cmd *)commandBuffer;
@end
