import CoreVideo
import Foundation
import Metal
import MetalFX

/// Turns the world's small pictures into full-size ones for the screen (MetalFX spatial upscaling,
/// or plain scaling) at the game's real shape.
final class FramePainter {
    let width: Int, height: Int
    private let device: MTLDevice, queue: MTLCommandQueue
    private let input: MTLTexture, output: MTLTexture
    private let scaler: MTLFXSpatialScaler?
    private let plain: MTLRenderPipelineState
    private var cache: CVMetalTextureCache?
    private var pool: CVPixelBufferPool?

    init?(sourceWidth sw: Int, sourceHeight sh: Int, aspect: Double, targetHeight: Int, sharp: Bool) {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else { return nil }
        device = d; queue = q
        height = targetHeight & ~1
        width = Int((Double(targetHeight) * aspect).rounded()) & ~1
        let t = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: sw, height: sh, mipmapped: false)
        t.usage = [.shaderRead]; t.storageMode = .shared
        let o = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        o.usage = [.shaderRead, .renderTarget, .shaderWrite]; o.storageMode = .private
        guard let a = d.makeTexture(descriptor: t), let b = d.makeTexture(descriptor: o) else { return nil }
        input = a; output = b
        if sharp {
            let f = MTLFXSpatialScalerDescriptor()
            f.inputWidth = sw; f.inputHeight = sh; f.outputWidth = width; f.outputHeight = height
            f.colorTextureFormat = .bgra8Unorm; f.outputTextureFormat = .bgra8Unorm; f.colorProcessingMode = .perceptual
            scaler = f.makeSpatialScaler(device: d)
        } else { scaler = nil }
        let src = """
        #include <metal_stdlib>
        using namespace metal;
        struct V { float4 p [[position]]; float2 uv; };
        vertex V corner(uint i [[vertex_id]]) { float2 q = float2((i << 1) & 2, i & 2); return { float4(q * float2(2, -2) + float2(-1, 1), 0, 1), q }; }
        fragment float4 paint(V v [[stage_in]], texture2d<float> t [[texture(0)]]) { constexpr sampler s(filter::linear, address::clamp_to_edge); return float4(t.sample(s, v.uv).rgb, 1); }
        """
        let p = MTLRenderPipelineDescriptor()
        guard let lib = try? d.makeLibrary(source: src, options: nil) else { return nil }
        p.vertexFunction = lib.makeFunction(name: "corner"); p.fragmentFunction = lib.makeFunction(name: "paint")
        p.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let ps = try? d.makeRenderPipelineState(descriptor: p) else { return nil }
        plain = ps
        CVMetalTextureCacheCreate(nil, nil, d, nil, &cache)
        let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                                      kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary, kCVPixelBufferMetalCompatibilityKey: true]
        CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 8] as CFDictionary, attrs as CFDictionary, &pool)
    }

    /// `bgra`: one picture at the world's size.
    func paint(_ bgra: UnsafeRawPointer) -> CVPixelBuffer? {
        input.replace(region: MTLRegionMake2D(0, 0, input.width, input.height), mipmapLevel: 0, withBytes: bgra, bytesPerRow: input.width * 4)
        var pb: CVPixelBuffer?
        guard let pool, let cache, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) == kCVReturnSuccess, let pb else { return nil }
        var ct: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm, width, height, 0, &ct)
        guard let ct, let target = CVMetalTextureGetTexture(ct), let cmd = queue.makeCommandBuffer() else { return nil }
        if let scaler {
            scaler.colorTexture = input; scaler.outputTexture = output
            scaler.encode(commandBuffer: cmd)
            if let b = cmd.makeBlitCommandEncoder() {
                b.copy(from: output, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(), sourceSize: MTLSize(width: width, height: height, depth: 1),
                       to: target, destinationSlice: 0, destinationLevel: 0, destinationOrigin: .init())
                b.endEncoding()
            }
        } else {
            let r = MTLRenderPassDescriptor()
            r.colorAttachments[0].texture = target; r.colorAttachments[0].loadAction = .dontCare; r.colorAttachments[0].storeAction = .store
            if let e = cmd.makeRenderCommandEncoder(descriptor: r) {
                e.setRenderPipelineState(plain); e.setFragmentTexture(input, index: 0)
                e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3); e.endEncoding()
            }
        }
        cmd.commit(); cmd.waitUntilCompleted()
        return pb
    }
}
