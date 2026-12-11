#if canImport(Flutter)
  import Flutter
#elseif canImport(FlutterMacOS)
  import FlutterMacOS
#endif
#if os(iOS)
  import UIKit
#endif

// This class creates and manipulates the different types of FlutterTexture,
// handles resizing, rendering calls, and notify Flutter when a new frame is
// available to render.
//
// To improve the user experience, a worker is used to execute heavy tasks on a
// dedicated thread.
public class VideoOutput: NSObject {
  // Will be called on the main thread
  public typealias TextureUpdateCallback = (Int64, CGSize) -> Void

  private static let isSimulator: Bool = {
    let isSim: Bool
    #if targetEnvironment(simulator)
      isSim = true
    #else
      isSim = false
    #endif
    return isSim
  }()

  private let handle: OpaquePointer
  private let enableHardwareAcceleration: Bool
  private let registry: FlutterTextureRegistry
  private let textureUpdateCallback: TextureUpdateCallback
  private let worker: Worker = .init()
  private var width: Int64?
  private var height: Int64?
  private var texture: ResizableTextureProtocol!
  private var textureId: Int64 = -1
  private var currentSize: CGSize = CGSize.zero
  private var disposed: Bool = false
  #if os(iOS)
    // Whether mpv renders with OpenGL ES now: never in the background.
    private var hardwareRendering = false
  #endif

  init(
    handle: Int64,
    configuration: VideoOutputConfiguration,
    registry: FlutterTextureRegistry,
    textureUpdateCallback: @escaping TextureUpdateCallback
  ) {
    let handle = OpaquePointer(bitPattern: Int(handle))
    assert(handle != nil, "handle casting")

    self.handle = handle!
    width = configuration.width
    height = configuration.height
    enableHardwareAcceleration = configuration.enableHardwareAcceleration
    self.registry = registry
    self.textureUpdateCallback = textureUpdateCallback

    super.init()

    worker.enqueue {
      self._init()
    }
  }

  deinit {
    worker.cancel()

    disposed = true
    disposeTextureId()
  }

  public func setSize(width: Int64?, height: Int64?) {
    worker.enqueue {
      self.width = width
      self.height = height
    }
  }

  public func setOnFrameRendered(_ callback: ((CVPixelBuffer) -> Void)?) {
    worker.enqueue {
      self.texture?.onFrameRendered = callback
    }
  }

  public var currentTextureId: Int64 {
    return textureId
  }

  private func _init() {
    let enableHardwareAcceleration =
      VideoOutput.isSimulator ? false : enableHardwareAcceleration

    NSLog(
      "VideoOutput: enableHardwareAcceleration: \(enableHardwareAcceleration)"
    )

    if VideoOutput.isSimulator {
      NSLog(
        "VideoOutput: warning: hardware rendering is disabled in the iOS simulator, due to an incompatibility with OpenGL ES"
      )
    }

    #if os(iOS)
      hardwareRendering = enableHardwareAcceleration
    #endif
    if enableHardwareAcceleration {
      texture = SafeResizableTexture(
        TextureHW(
          handle: handle,
          // Use `weak self` to prevent memory leaks
          updateCallback: { [weak self]() in
            guard let that = self else {
              return
            }
            that.updateCallback()
          }
        )
      )
    } else {
      texture = SafeResizableTexture(
        TextureSW(
          handle: handle,
          // Use `weak self` to prevent memory leaks
          updateCallback: { [weak self]() in
            guard let that = self else {
              return
            }
            that.updateCallback()
          }
        )
      )
    }

    DispatchQueue.main.sync { [weak self]() in
      guard let that = self else {
        return
      }
      that.registerTextureId()
      #if os(iOS)
        that.observeAppState()
      #endif
    }
  }

  #if os(iOS)
    // Must be run on the main thread
    private func observeAppState() {
      if !hardwareRendering {
        return
      }
      let center = NotificationCenter.default
      center.addObserver(
        self,
        selector: #selector(appDidEnterBackground),
        name: UIApplication.didEnterBackgroundNotification,
        object: nil
      )
      center.addObserver(
        self,
        selector: #selector(appWillEnterForeground),
        name: UIApplication.willEnterForegroundNotification,
        object: nil
      )
    }

    // iOS ends an app that uses OpenGL ES in the background, where
    // picture-in-picture still wants frames: there mpv renders on the CPU.
    // Swapped before this returns, while OpenGL ES is still allowed.
    @objc private func appDidEnterBackground() {
      setHardwareRendering(false)
    }

    @objc private func appWillEnterForeground() {
      setHardwareRendering(true)
    }

    // Must be run on the main thread
    private func setHardwareRendering(_ on: Bool) {
      guard !disposed, on != hardwareRendering,
        let texture = texture as? SafeResizableTexture
      else {
        return
      }
      hardwareRendering = on

      // Freeing a renderer takes the video track away, so it is selected
      // again once the new renderer is made; a choice left to mpv ("auto")
      // is left to it again, which keeps the same track.
      let track = MPVHelpers.getString(handle, "vid")
      let choice = MPVHelpers.getString(handle, "options/vid")
      let update: () -> Void = { [weak self] in
        self?.updateCallback()
      }
      texture.replaceChild { old in
        // mpv takes one renderer at a time: the old one goes first
        (old as? TextureHW)?.dispose()
        (old as? TextureSW)?.dispose()
        return on
          ? TextureHW(handle: handle, updateCallback: update)
          : TextureSW(handle: handle, updateCallback: update)
      }
      if let track = track, track != "no" {
        // off first: were the track still marked selected, the same track
        // again would be no change to mpv, and the video would stay off
        mpv_set_property_string(handle, "vid", "no")
        mpv_set_property_string(handle, "vid", track)
        if choice == "auto" {
          mpv_set_property_string(handle, "vid", "auto")
        }
        // On a stream mpv brings the video back where its read-ahead is, with
        // nothing to show until playback gets there, seconds later; an exact
        // seek to where playback is brings it back at once, for a short
        // pause of the sound.
        if MPVHelpers.getString(handle, "seekable") == "yes",
          let position = MPVHelpers.getString(handle, "time-pos")
        {
          mpv_command_string(handle, "seek \(position) absolute+exact")
        }
      }

      // The new texture has no buffers yet: the next frame sizes them.
      worker.enqueue {
        self.currentSize = CGSize.zero
        self._updateCallback()
      }
    }
  #endif

  // Must be run on the main thread
  private func registerTextureId() {
    // Textures must be registered on the platform thread.
    textureId = registry.register(texture)
    // textureUpdateCallback must run on the main thread
    textureUpdateCallback(textureId, CGSize(width: 0, height: 0))
  }

  private func disposeTextureId() {
    let registry_ = self.registry
    let textureId_ = self.textureId
    textureId = -1
    DispatchQueue.main.async {
      // Textures must be unregistered on the platform thread
      registry_.unregisterTexture(textureId_)
    }
  }

  public func updateCallback() {
    worker.enqueue {
      self._updateCallback()
    }
  }

  private func _updateCallback() {
    let size = videoSize

    if size.width == 0 || size.height == 0 {
      return
    }

    if currentSize != size {
      currentSize = size

      texture.resize(size)
      DispatchQueue.main.sync { [weak self] in
        guard let that = self else { return }
        // textureUpdateCallback must run on the main thread
        that.textureUpdateCallback(that.textureId, size)
      }
    }

    if disposed {
      return
    }

    texture.render(size)
    DispatchQueue.main.sync { [weak self] in
      guard let that = self else { return }
      // Textures must be marked as available from the main thread
      that.registry.textureFrameAvailable(that.textureId)
    }
  }

    private var videoSize: CGSize {
        // fixed size
        if width != nil && height != nil {
            return CGSize(
                width: Double(width!),
                height: Double(height!)
            )
        }
        
        let params = MPVHelpers.getVideoOutParams(handle)
        return CGSize(
            width: Double(width ?? (params.rotate == 0 || params.rotate == 180
                                    ? params.dw
                                    : params.dh)),
            height: Double(height ?? (params.rotate == 0 || params.rotate == 180
                                      ? params.dh
                                      : params.dw))
        )
  }
}
