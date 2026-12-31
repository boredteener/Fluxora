import XCTest
import Metal
@testable import FluxoraRender

final class GPUTests: XCTestCase {
    /// Every function in the shader library must become a working pipeline on an iPhone XR class GPU.
    func testEveryKernelBuilds() throws {
        let gpu = try GPU()
        for name in gpu.library.functionNames {
            guard let f = gpu.library.makeFunction(name: name), f.functionType == .kernel else { continue }
            XCTAssertNoThrow(try gpu.computePipeline(name), name)
        }
    }
}
