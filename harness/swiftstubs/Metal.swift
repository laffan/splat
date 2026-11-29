// Type-checking stub of the subset of Metal used by the app. Not runnable.
import Foundation
public struct MTLSize { public var width, height, depth: Int; public init(width: Int, height: Int, depth: Int) { self.width = width; self.height = height; self.depth = depth } }
public struct MTLOrigin { public var x, y, z: Int; public init(x: Int = 0, y: Int = 0, z: Int = 0) { self.x = x; self.y = y; self.z = z } }
public struct MTLClearColor { public init(red: Double, green: Double, blue: Double, alpha: Double) {} }
public enum MTLPixelFormat: UInt { case invalid, rgba16Float, rgba32Float, r32Float, rgba8Unorm, bgra8Unorm }
public enum MTLStorageMode: UInt { case shared, managed, `private`, memoryless }
public enum MTLReadWriteTextureTier: UInt { case tierNone, tier1, tier2 }
public enum MTLPrimitiveType: UInt { case point, line, lineStrip, triangle, triangleStrip }
public struct MTLTextureUsage: OptionSet { public let rawValue: UInt; public init(rawValue: UInt) { self.rawValue = rawValue }
  public static let shaderRead = MTLTextureUsage(rawValue: 1); public static let shaderWrite = MTLTextureUsage(rawValue: 2); public static let renderTarget = MTLTextureUsage(rawValue: 4) }
public struct MTLResourceOptions: OptionSet { public let rawValue: UInt; public init(rawValue: UInt) { self.rawValue = rawValue }
  public static let storageModeShared = MTLResourceOptions(rawValue: 64); public static let storageModePrivate = MTLResourceOptions(rawValue: 32) }
public protocol MTLResource: AnyObject {}
public protocol MTLTexture: MTLResource { var pixelFormat: MTLPixelFormat { get }; var width: Int { get }; var height: Int { get } }
public protocol MTLBuffer: MTLResource { func contents() -> UnsafeMutableRawPointer; var length: Int { get } }
public protocol MTLFunction: AnyObject {}
public protocol MTLLibrary: AnyObject { func makeFunction(name: String) -> MTLFunction? }
public protocol MTLComputePipelineState: AnyObject { var maxTotalThreadsPerThreadgroup: Int { get }; var threadExecutionWidth: Int { get } }
public protocol MTLRenderPipelineState: AnyObject {}
public protocol MTLDrawable: AnyObject {
  var presentedTime: Double { get }
  func addPresentedHandler(_ block: @escaping (MTLDrawable) -> Void)
}
public typealias MTLCommandBufferHandler = (MTLCommandBuffer) -> Void
public protocol MTLCommandEncoder: AnyObject { func endEncoding() }
public protocol MTLComputeCommandEncoder: MTLCommandEncoder {
  func setComputePipelineState(_ state: MTLComputePipelineState)
  func setBytes(_ bytes: UnsafeRawPointer, length: Int, index: Int)
  func setBuffer(_ buffer: MTLBuffer?, offset: Int, index: Int)
  func setTexture(_ texture: MTLTexture?, index: Int)
  func dispatchThreads(_ threadsPerGrid: MTLSize, threadsPerThreadgroup: MTLSize)
  func dispatchThreadgroups(_ threadgroupsPerGrid: MTLSize, threadsPerThreadgroup: MTLSize)
}
public protocol MTLBlitCommandEncoder: MTLCommandEncoder {
  func copy(from sourceBuffer: MTLBuffer, sourceOffset: Int, sourceBytesPerRow: Int, sourceBytesPerImage: Int, sourceSize: MTLSize, to destinationTexture: MTLTexture, destinationSlice: Int, destinationLevel: Int, destinationOrigin: MTLOrigin)
  func copy(from sourceTexture: MTLTexture, sourceSlice: Int, sourceLevel: Int, sourceOrigin: MTLOrigin, sourceSize: MTLSize, to destinationBuffer: MTLBuffer, destinationOffset: Int, destinationBytesPerRow: Int, destinationBytesPerImage: Int)
  func copy(from sourceTexture: MTLTexture, to destinationTexture: MTLTexture)
  func copy(from sourceTexture: MTLTexture, sourceSlice: Int, sourceLevel: Int, sourceOrigin: MTLOrigin, sourceSize: MTLSize, to destinationTexture: MTLTexture, destinationSlice: Int, destinationLevel: Int, destinationOrigin: MTLOrigin) }
public protocol MTLRenderCommandEncoder: MTLCommandEncoder {
  func setRenderPipelineState(_ pipelineState: MTLRenderPipelineState)
  func setFragmentBytes(_ bytes: UnsafeRawPointer, length: Int, index: Int)
  func setFragmentTexture(_ texture: MTLTexture?, index: Int)
  func drawPrimitives(type primitiveType: MTLPrimitiveType, vertexStart: Int, vertexCount: Int)
}
public class MTLRenderPassDescriptor {}
public protocol MTLCommandBuffer: AnyObject {
  var gpuStartTime: Double { get }; var gpuEndTime: Double { get }
  func addCompletedHandler(_ block: @escaping MTLCommandBufferHandler)
  func makeComputeCommandEncoder() -> MTLComputeCommandEncoder?
  func makeBlitCommandEncoder() -> MTLBlitCommandEncoder?
  func makeRenderCommandEncoder(descriptor: MTLRenderPassDescriptor) -> MTLRenderCommandEncoder?
  func present(_ drawable: MTLDrawable)
  func commit()
  func waitUntilCompleted()
}
public protocol MTLCommandQueue: AnyObject { func makeCommandBuffer() -> MTLCommandBuffer? }
public class MTLTextureDescriptor {
  public var usage: MTLTextureUsage = []; public var storageMode: MTLStorageMode = .shared
  public class func texture2DDescriptor(pixelFormat: MTLPixelFormat, width: Int, height: Int, mipmapped: Bool) -> MTLTextureDescriptor { MTLTextureDescriptor() }
}
public class MTLRenderPipelineColorAttachmentDescriptor { public var pixelFormat: MTLPixelFormat = .invalid }
public class MTLRenderPipelineColorAttachmentDescriptorArray { public subscript(i: Int) -> MTLRenderPipelineColorAttachmentDescriptor! { get { nil } set {} } }
public class MTLRenderPipelineDescriptor { public init() {}; public var vertexFunction: MTLFunction?; public var fragmentFunction: MTLFunction?
  public var colorAttachments = MTLRenderPipelineColorAttachmentDescriptorArray() }
public protocol MTLDevice: AnyObject {
  var currentAllocatedSize: Int { get }
  func makeCommandQueue() -> MTLCommandQueue?
  func makeDefaultLibrary() -> MTLLibrary?
  func makeComputePipelineState(function: MTLFunction) throws -> MTLComputePipelineState
  func makeRenderPipelineState(descriptor: MTLRenderPipelineDescriptor) throws -> MTLRenderPipelineState
  func makeTexture(descriptor: MTLTextureDescriptor) -> MTLTexture?
  func makeBuffer(length: Int, options: MTLResourceOptions) -> MTLBuffer?
  func makeLibrary(URL: URL) throws -> MTLLibrary
  var name: String { get }
  var readWriteTextureSupport: MTLReadWriteTextureTier { get }
  func supportsFamily(_ f: MTLGPUFamily) -> Bool
}
public enum MTLGPUFamily: Int { case apple1 = 1001, apple2, apple3, apple4, apple5, apple6, apple7 }
public func MTLCreateSystemDefaultDevice() -> MTLDevice? { nil }
