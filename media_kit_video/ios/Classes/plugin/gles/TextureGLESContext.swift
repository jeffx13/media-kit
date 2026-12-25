public class TextureGLESContext {
  private let context: EAGLContext
  public private(set) var pixelBuffer: CVPixelBuffer
  private var texture: CVOpenGLESTexture?
  private var frameBuffer: GLuint?

  init(context: EAGLContext, size: CGSize) {
    self.context = context
    self.pixelBuffer = OpenGLESHelpers.createPixelBuffer(size)
  }

  // What OpenGL ES draws into the pixelBuffer with. Made when it first does:
  // in the background, where a new size may come too, it may not be used.
  public func getFrameBuffer(_ textureCache: CVOpenGLESTextureCache) -> GLuint {
    if let frameBuffer = frameBuffer {
      return frameBuffer
    }

    let size = CGSize(
      width: CVPixelBufferGetWidth(pixelBuffer),
      height: CVPixelBufferGetHeight(pixelBuffer)
    )
    // Sometimes the frameBuffer created by `createFrameBuffer` has the status
    // `GL_FRAMEBUFFER_INCOMPLETE_ATTACHMENT`, which makes it unusable.
    // This seems to be because the pixelBuffer created by `createPixelBuffer`
    // appears to be invalid, with no way to prevent or detect this.
    // So we have to try several times to create a frameBuffer valid.
    // This is usually the case after the second attempt.
    for _ in 0...3 {
      let texture = OpenGLESHelpers.createTexture(
        textureCache,
        pixelBuffer,
        size
      )

      if let frameBuffer = try? OpenGLESHelpers.createFrameBuffer(
        context: context,
        texture: texture,
        size: size
      ) {
        self.texture = texture
        self.frameBuffer = frameBuffer
        return frameBuffer
      }

      OpenGLESHelpers.deleteTexture(context, texture)
      pixelBuffer = OpenGLESHelpers.createPixelBuffer(size)
    }

    NSLog("TextureGLESContext: init: unable to create a valid frameBuffer")
    exit(1)
  }

  deinit {
    if let texture = texture, let frameBuffer = frameBuffer {
      OpenGLESHelpers.deleteTexture(context, texture)
      OpenGLESHelpers.deleteFrameBuffer(context, frameBuffer)
    }
  }
}
