@_exported import UIKit
@_exported import Metal
@_exported import QuartzCore
public protocol MTKViewDelegate: AnyObject { func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize); func draw(in view: MTKView) }
open class MTKView: UIView {
  public init(frame: CGRect, device: MTLDevice?) { super.init(frame: frame) }
  public required init(coder: NSCoder) { super.init(frame: .zero) }
  public weak var delegate: MTKViewDelegate?
  public var colorPixelFormat: MTLPixelFormat = .bgra8Unorm; public var framebufferOnly = true; public var preferredFramesPerSecond = 60
  public var enableSetNeedsDisplay = false; public var isPaused = false; public var autoResizeDrawable = true
  public var clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1); public var drawableSize: CGSize = .zero
  public var currentRenderPassDescriptor: MTLRenderPassDescriptor? { nil }; public var currentDrawable: CAMetalDrawable? { nil } }
