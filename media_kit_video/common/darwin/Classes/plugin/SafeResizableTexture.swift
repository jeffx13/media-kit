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
  // Guards only the references: copyPixelBuffer must not wait for a render.
  private let childLock = NSLock()
  private var _child: ResizableTextureProtocol
  // What a replaced texture showed last, until the new one has a frame
  private var held: CVPixelBuffer?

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
  // same, and shows the old one's last frame until the new one has its first.
  public func replaceChild(
    _ make: (ResizableTextureProtocol) -> ResizableTextureProtocol
  ) {
    locked {
      let old = child
      let last = old.copyPixelBuffer()?.takeRetainedValue()
      childLock.lock()
      held = last ?? held
      childLock.unlock()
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
    childLock.lock()
    defer { childLock.unlock() }
    if let frame = _child.copyPixelBuffer() {
      held = nil
      return frame
    }
    return held.map { Unmanaged.passRetained($0) }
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
