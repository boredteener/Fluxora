// Reports what the build host can really do, so test coverage claims rest on evidence.
import Foundation
import Metal
import VideoToolbox
import CoreMedia

guard let device = MTLCreateSystemDefaultDevice() else {
    print("metal: no device")
    exit(2)
}
print("metal device: \(device.name)")
let families: [(String, MTLGPUFamily)] = [
    ("apple2", .apple2), ("apple3", .apple3), ("apple4", .apple4), ("apple5", .apple5),
    ("apple6", .apple6), ("apple7", .apple7), ("apple8", .apple8), ("mac2", .mac2),
    ("metal3", .metal3),
]
for (name, family) in families {
    print("family \(name): \(device.supportsFamily(family))")
}
print("readWriteTextureTier: \(device.readWriteTextureSupport.rawValue)")
print("argumentBuffersTier: \(device.argumentBuffersSupport.rawValue)")
print("maxThreadgroupMemory: \(device.maxThreadgroupMemoryLength)")
print("32-bit float filtering: \(device.supports32BitFloatFiltering)")

let source = """
#include <metal_stdlib>
using namespace metal;
kernel void fill(texture2d<half, access::sample> src [[texture(0)]],
                 texture2d<half, access::write> dst [[texture(1)]],
                 uint2 gid [[thread_position_in_grid]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 uv = (float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height());
    dst.write(src.sample(s, uv) + half4(0.25h), gid);
}
"""

do {
    let library = try device.makeLibrary(source: source, options: nil)
    let pipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "fill")!)
    let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 1920, height: 1080, mipmapped: false)
    d.usage = [.shaderRead, .shaderWrite]
    d.storageMode = .private
    let a = device.makeTexture(descriptor: d)!
    let b = device.makeTexture(descriptor: d)!
    let queue = device.makeCommandQueue()!
    let started = Date()
    var last: MTLCommandBuffer?
    for _ in 0..<60 {
        let cb = queue.makeCommandBuffer()!
        let enc = cb.makeComputeCommandEncoder()!
        enc.setComputePipelineState(pipeline)
        enc.setTexture(a, index: 0)
        enc.setTexture(b, index: 1)
        enc.dispatchThreads(MTLSize(width: 1920, height: 1080, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        enc.endEncoding()
        cb.commit()
        last = cb
    }
    last?.waitUntilCompleted()
    let ms = Date().timeIntervalSince(started) * 1000 / 60
    print("compute 1080p rgba16Float: ok, \(String(format: "%.2f", ms)) ms/pass, error: \(String(describing: last?.error))")
} catch {
    print("compute failed: \(error)")
}

for (name, codec) in [("h264", kCMVideoCodecType_H264), ("hevc", kCMVideoCodecType_HEVC),
                      ("hevcAlpha", kCMVideoCodecType_HEVCWithAlpha), ("prores422", kCMVideoCodecType_AppleProRes422),
                      ("prores4444", kCMVideoCodecType_AppleProRes4444)] {
    var session: VTCompressionSession?
    let status = VTCompressionSessionCreate(allocator: nil, width: 1920, height: 1080, codecType: codec,
                                            encoderSpecification: nil, imageBufferAttributes: nil,
                                            compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                            compressionSessionOut: &session)
    print("encoder \(name): \(status == noErr ? "available" : "status \(status)")")
}
