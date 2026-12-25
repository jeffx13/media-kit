import Flutter
import OpenGLES
import UIKit

public class TextureHW: NSObject, FlutterTexture, ResizableTextureProtocol {
  public typealias UpdateCallback = () -> Void

  private let handle: OpaquePointer
  private let updateCallback: UpdateCallback
  private let context: EAGLContext
  private let textureCache: CVOpenGLESTextureCache
  private var renderContext: OpaquePointer?
  private var textureContexts = SwappableObjectManager<TextureGLESContext>(
    objects: [],
    skipCheckArgs: true
  )
  private var drawn = false
  // The buffers are new since the last picture was drawn
  private var redraw = false
  // In the background, where iOS ends an app that uses OpenGL ES
  private var away = false
  // Replaced there, and freed with OpenGL ES once the app is back
  private var replaced: [TextureGLESContext] = []

  public var onFrameRendered: ((CVPixelBuffer) -> Void)?

  init(
    handle: OpaquePointer,
    updateCallback: @escaping UpdateCallback
  ) {
    self.handle = handle
    self.updateCallback = updateCallback
    self.context = OpenGLESHelpers.createContext()
    self.textureCache = OpenGLESHelpers.createTextureCache(context)

    super.init()

    self.initMPV()
  }

  deinit {
    if away {
      // What needs OpenGL ES waits for the app to be back. mpv's renderer
      // can't: without a current context its calls do nothing.
      let left: [Any] = replaced + textureContexts.reinit(objects: []) + [
        textureCache, context,
      ]
      var observer: NSObjectProtocol?
      observer = NotificationCenter.default.addObserver(
        forName: UIApplication.didBecomeActiveNotification,
        object: nil,
        queue: .main
      ) { _ in
        withExtendedLifetime(left) {}
        NotificationCenter.default.removeObserver(observer!)
      }
      mpv_render_context_set_update_callback(renderContext, nil, nil)
      mpv_render_context_free(renderContext)
      return
    }
    disposePixelBuffer()
    disposeMPV()
    OpenGLESHelpers.deleteTextureCache(textureCache)

    // Deleting the context may cause potential RAM or VRAM memory leaks, as it
    // is used in the `deinit` method of the `TextureGLESContext`.
    // Potential fix: use a counter, and delete it only when the counter reaches
    // zero
    OpenGLESHelpers.deleteContext(context)
  }

  // Draws on the CPU while the app is away, into the same buffers, so that
  // nothing is missing from the video. On leaving it waits for the GPU.
  public func setAway(_ away: Bool) {
    if away == self.away {
      return
    }
    self.away = away
    if away {
      EAGLContext.setCurrent(context)
      glFinish()
      EAGLContext.setCurrent(nil)
    } else {
      replaced = []
    }
  }

  public func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    let textureContext = textureContexts.current
    if textureContext == nil {
      return nil
    }

    return Unmanaged.passRetained(textureContext!.pixelBuffer)
  }

  private func initMPV() {
    EAGLContext.setCurrent(context)
    defer {
      OpenGLESHelpers.checkError("initMPV")
      EAGLContext.setCurrent(nil)
    }

    let api = UnsafeMutableRawPointer(
      mutating: (MPV_RENDER_API_TYPE_OPENGL as NSString).utf8String
    )
    var procAddress = mpv_opengl_init_params(
      get_proc_address: {
        (ctx, name) in
        return TextureHW.getProcAddress(ctx, name)
      },
      get_proc_address_ctx: nil
    )

    var params: [mpv_render_param] = withUnsafeMutableBytes(of: &procAddress) {
      procAddress in
      return [
        mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: api),
        mpv_render_param(
          type: MPV_RENDER_PARAM_OPENGL_INIT_PARAMS,
          data: procAddress.baseAddress.map {
            UnsafeMutableRawPointer($0)
          }
        ),
        mpv_render_param(),
      ]
    }

    MPVHelpers.checkError(
      mpv_render_context_create(&renderContext, handle, &params)
    )

    mpv_render_context_set_update_callback(
      renderContext,
      { (ctx) in
        let that = unsafeBitCast(ctx, to: TextureHW.self)
        // Not the main thread, which is busy as the app leaves or returns.
        DispatchQueue.global(qos: .userInteractive).async {
          that.updateCallback()
        }
      },
      UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
    )
  }

  private func disposeMPV() {
    EAGLContext.setCurrent(context)
    defer {
      OpenGLESHelpers.checkError("disposeMPV")
      EAGLContext.setCurrent(nil)
    }

    mpv_render_context_set_update_callback(renderContext, nil, nil)
    mpv_render_context_free(renderContext)
  }

  public func resize(_ size: CGSize) {
    if size.width == 0 || size.height == 0 {
      return
    }

    NSLog("TextureGL: resize: \(size.width)x\(size.height)")
    createPixelBuffer(size)
    redraw = drawn
  }

  private func createPixelBuffer(_ size: CGSize) {
    let old = textureContexts.reinit(
      objects: [
        TextureGLESContext(context: context, size: size),
        TextureGLESContext(context: context, size: size),
        TextureGLESContext(context: context, size: size),
      ],
      skipCheckArgs: true
    )
    if away {
      replaced += old
    }
  }

  private func disposePixelBuffer() {
    textureContexts.reinit(objects: [], skipCheckArgs: true)
  }

  public func render(_ size: CGSize) {
    // mpv draws black when it has no picture, as right after it got this
    // renderer: what was shown last stays up instead.
    let new =
      mpv_render_context_update(renderContext)
      & UInt64(MPV_RENDER_UPDATE_FRAME.rawValue) != 0
    if !new && !redraw {
      return
    }
    let textureContext = textureContexts.nextAvailable()
    if textureContext == nil {
      return
    }

    if away {
      MPVHelpers.render(renderContext, into: textureContext!.pixelBuffer)
    } else {
      render(size, textureContext!.getFrameBuffer(textureCache))
    }
    drawn = true
    redraw = false

    textureContexts.pushAsReady(textureContext!)

    onFrameRendered?(textureContext!.pixelBuffer)
  }

  private func render(_ size: CGSize, _ frameBuffer: GLuint) {
    EAGLContext.setCurrent(context)
    defer {
      OpenGLESHelpers.checkError("render")
      EAGLContext.setCurrent(nil)
    }

    glBindFramebuffer(GLenum(GL_FRAMEBUFFER), frameBuffer)
    defer {
      glBindFramebuffer(GLenum(GL_FRAMEBUFFER), 0)
    }

    var fbo = mpv_opengl_fbo(
      fbo: Int32(frameBuffer),
      w: Int32(size.width),
      h: Int32(size.height),
      internal_format: 0
    )
    let fboPtr = withUnsafeMutablePointer(to: &fbo) { $0 }

    var params: [mpv_render_param] = [
      mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_FBO, data: fboPtr),
      mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil),
    ]

    mpv_render_context_render(renderContext, &params)

    glFlush()
  }

  static private func getProcAddress(
    _ ctx: UnsafeMutableRawPointer?,
    _ name: UnsafePointer<Int8>?
  ) -> UnsafeMutableRawPointer? {
    let symbol: CFString = CFStringCreateWithCString(
      kCFAllocatorDefault,
      name,
      kCFStringEncodingASCII
    )
    let indentifier = CFBundleGetBundleWithIdentifier(
      "com.apple.opengles" as CFString
    )
    let addr = CFBundleGetFunctionPointerForName(indentifier, symbol)

    if addr == nil {
      NSLog("Cannot get OpenGLES function pointer!")
    }
    return addr
  }
}
