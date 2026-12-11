#if canImport(Flutter)
  import Flutter
#elseif canImport(FlutterMacOS)
  import FlutterMacOS
#endif

// This class avoids data race when called from a thread
public class SafeResizableTexture:
  NSObject,
  FlutterTexture,
  ResizableTextureProtocol
{
  private let lock = NSRecursiveLock()
  // Guards only the reference: copyPixelBuffer must not wait for a render.
  private let childLock = NSLock()
  private var _child: ResizableTextureProtocol

  private var child: ResizableTextureProtocol {
    childLock.lock()
    defer { childLock.unlock() }
    return _child
  }

  init(_ child: ResizableTextureProtocol) {
    self._child = child
  }

  // Puts the texture [make] returns, given the one it replaces, in that one's
  // place, while no render or resize runs. The Flutter texture stays the
  // same; the new one has no frame until it is resized and renders.
  public func replaceChild(
    _ make: (ResizableTextureProtocol) -> ResizableTextureProtocol
  ) {
    locked {
      let old = child
      let next = make(old)
      next.onFrameRendered = old.onFrameRendered
      childLock.lock()
      _child = next
      childLock.unlock()
    }
  }

  public func resize(_ size: CGSize) {
    return locked {
      return child.resize(size)
    }
  }

  public func render(_ size: CGSize) {
    return locked {
      return child.render(size)
    }
  }

  public func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    return child.copyPixelBuffer()
  }

  public var onFrameRendered: ((CVPixelBuffer) -> Void)? {
    get {
      lock.lock()
      defer { lock.unlock() }
      return child.onFrameRendered
    }
    set {
      lock.lock()
      defer { lock.unlock() }
      child.onFrameRendered = newValue
    }
  }

  private func locked<T>(do block: () -> T) -> T {
    lock.lock()
    defer {
      lock.unlock()
    }

    return block()
  }
}
