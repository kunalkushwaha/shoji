// Frames and screenshots drawn by CoreAnimation, the compositor Safari shows.
//
// WebKit's takeSnapshot paints the page in software in the web process and
// flattens 3D: every layer's transform is cut down to 2D, so translateZ does
// nothing and preserve-3d children land on top of each other (a slide with an
// exploded stack of planes shows one plane). The window-server routes
// (ScreenCaptureKit, CGWindowListCreateImage, WebKit's _windowSnapshotInRect:)
// need screen-recording permission or a window that is really on screen.
//
// But WebKit mirrors the page's layer tree into this process (UI-side
// compositing): real CALayers with the page's 3D transforms and IOSurface
// contents. CARenderer (public API) draws such a tree into a Metal texture with
// the real compositor — no permission, nothing on screen, ~10 ms for a Retina
// frame. The tree is copied first: a layer in a window can't be scaled in place,
// and the copy takes presentation values, so a transform or opacity that is
// mid-animation is captured where it is.
#if os(macOS)
import AppKit
import Metal
import QuartzCore

final class LayerCapture {
  private let device: MTLDevice
  private let queue: MTLCommandQueue
  private var texture: MTLTexture?
  private var renderer: CARenderer?
  private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

  /// nil when there is no Metal device (frames then come from takeSnapshot).
  init?() {
    guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else { return nil }
    device = d
    queue = q
  }

  /// RGBA pixels (premultiplied, top row first) of `layer`, which is `size` points,
  /// at `scale` pixels per point. nil if the render can't be set up.
  func render(_ layer: CALayer, size: CGSize, scale: Double) -> (rgba: [UInt8], width: Int, height: Int)? {
    let w = Int(size.width * scale), h = Int(size.height * scale)
    guard w > 0, h > 0, let tex = texture(width: w, height: h), let renderer = renderer else { return nil }

    // the copy, scaled; CARenderer's bounds are the texture's pixels
    let root = CALayer()
    root.bounds = CGRect(x: 0, y: 0, width: w, height: h)
    root.anchorPoint = .zero
    root.position = .zero
    root.sublayerTransform = CATransform3DMakeScale(scale, scale, 1)
    root.addSublayer(LayerCapture.copy(layer))

    renderer.layer = root
    renderer.bounds = root.bounds
    CATransaction.flush()                       // commit the copy into the renderer's context
    renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
    renderer.addUpdate(renderer.bounds)
    renderer.render()
    renderer.endFrame()
    renderer.layer = nil
    // the render is queued on `queue`; an empty command buffer behind it waits for it
    guard let cb = queue.makeCommandBuffer() else { return nil }
    cb.commit()
    cb.waitUntilCompleted()

    let stride = w * 4
    var px = [UInt8](repeating: 0, count: stride * h)
    px.withUnsafeMutableBytes { buf in
      tex.getBytes(buf.baseAddress!, bytesPerRow: stride, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
      // CARenderer draws with the origin at the bottom; rows come out upside down
      var row = [UInt8](repeating: 0, count: stride)
      row.withUnsafeMutableBytes { tmp in
        for y in 0..<(h / 2) {
          let a = buf.baseAddress! + y * stride, b = buf.baseAddress! + (h - 1 - y) * stride
          memcpy(tmp.baseAddress!, a, stride); memcpy(a, b, stride); memcpy(b, tmp.baseAddress!, stride)
        }
      }
    }
    return (px, w, h)
  }

  private func texture(width w: Int, height h: Int) -> MTLTexture? {
    if let t = texture, t.width == w, t.height == h { return t }
    let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
    d.usage = [.renderTarget, .shaderRead]
    d.storageMode = .shared
    guard let t = device.makeTexture(descriptor: d) else { return nil }
    texture = t
    renderer = CARenderer(mtlTexture: t, options: [kCARendererColorSpace as String: colorSpace,
                                                   kCARendererMetalCommandQueue as String: queue])
    return t
  }

  /// A detached copy of a layer tree: geometry, transforms, contents, masks — with
  /// presentation values where the layer is animating. Layer kinds WebKit uses that
  /// CARenderer can't take as plain layers (backdrops, video) copy as empty layers.
  static func copy(_ l: CALayer) -> CALayer {
    let p = l.presentation() ?? l
    let c: CALayer
    if l is CATransformLayer {
      c = CATransformLayer()
    } else if let s = p as? CAShapeLayer {
      let x = CAShapeLayer()
      x.path = s.path; x.fillColor = s.fillColor; x.fillRule = s.fillRule
      x.strokeColor = s.strokeColor; x.lineWidth = s.lineWidth; x.lineCap = s.lineCap; x.lineJoin = s.lineJoin
      x.lineDashPattern = s.lineDashPattern; x.strokeStart = s.strokeStart; x.strokeEnd = s.strokeEnd
      c = x
    } else {
      c = CALayer()
    }
    c.bounds = p.bounds; c.position = p.position; c.anchorPoint = p.anchorPoint; c.anchorPointZ = p.anchorPointZ
    c.zPosition = p.zPosition; c.transform = p.transform; c.sublayerTransform = p.sublayerTransform
    c.isGeometryFlipped = l.isGeometryFlipped; c.isDoubleSided = l.isDoubleSided
    c.isHidden = p.isHidden; c.opacity = p.opacity; c.masksToBounds = p.masksToBounds; c.isOpaque = l.isOpaque
    c.allowsGroupOpacity = l.allowsGroupOpacity; c.allowsEdgeAntialiasing = l.allowsEdgeAntialiasing
    c.edgeAntialiasingMask = l.edgeAntialiasingMask
    c.backgroundColor = p.backgroundColor; c.cornerRadius = p.cornerRadius; c.maskedCorners = l.maskedCorners
    c.borderWidth = p.borderWidth; c.borderColor = p.borderColor
    c.contents = p.contents; c.contentsScale = l.contentsScale; c.contentsRect = p.contentsRect
    c.contentsCenter = p.contentsCenter; c.contentsGravity = l.contentsGravity; c.contentsFormat = l.contentsFormat
    c.minificationFilter = l.minificationFilter; c.magnificationFilter = l.magnificationFilter
    c.shadowOpacity = p.shadowOpacity; c.shadowColor = p.shadowColor; c.shadowOffset = p.shadowOffset
    c.shadowRadius = p.shadowRadius; c.shadowPath = p.shadowPath
    c.compositingFilter = l.compositingFilter; c.filters = l.filters; c.backgroundFilters = l.backgroundFilters
    if let m = l.mask { c.mask = copy(m) }
    for s in l.sublayers ?? [] { c.addSublayer(copy(s)) }
    return c
  }
}
#endif
