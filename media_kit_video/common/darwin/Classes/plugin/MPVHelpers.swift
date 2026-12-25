public enum MPVHelpers {
  public static func checkError(_ status: CInt) {
    if status < 0 {
      NSLog("MPVHelpers: error: \(String(cString: mpv_error_string(status)))")
      exit(1)
    }
  }

  // Draws mpv's picture on the CPU, also with a renderer made for the GPU.
  public static func render(
    _ renderContext: OpaquePointer?,
    into pixelBuffer: CVPixelBuffer
  ) {
    CVPixelBufferLockBaseAddress(pixelBuffer, [])
    defer {
      CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
    }

    var size = [
      Int32(CVPixelBufferGetWidth(pixelBuffer)),
      Int32(CVPixelBufferGetHeight(pixelBuffer)),
    ]
    var stride = CVPixelBufferGetBytesPerRow(pixelBuffer)

    size.withUnsafeMutableBytes { size in
      withUnsafeMutableBytes(of: &stride) { stride in
        "bgr0".withCString { format in
          var params = [
            mpv_render_param(
              type: MPV_RENDER_PARAM_SW_SIZE,
              data: size.baseAddress
            ),
            mpv_render_param(
              type: MPV_RENDER_PARAM_SW_FORMAT,
              data: UnsafeMutableRawPointer(mutating: format)
            ),
            mpv_render_param(
              type: MPV_RENDER_PARAM_SW_STRIDE,
              data: stride.baseAddress
            ),
            mpv_render_param(
              type: MPV_RENDER_PARAM_SW_POINTER,
              data: CVPixelBufferGetBaseAddress(pixelBuffer)
            ),
            mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil),
          ]
          mpv_render_context_render(renderContext, &params)
        }
      }
    }
  }

  public static func getVideoOutParams(
    _ handle: OpaquePointer
  ) -> MPVVideoOutParams {
    var node = mpv_node()
    defer {
      mpv_free_node_contents(&node)
    }

    mpv_get_property(handle, "video-out-params", MPV_FORMAT_NODE, &node)

    if node.format != MPV_FORMAT_NODE_MAP {
      return MPVVideoOutParams.empty
    }

    let map: mpv_node_list = node.u.list!.pointee
    if map.num == 0 {
      return MPVVideoOutParams.empty
    }

    return MPVVideoOutParams.fromMPVNodeList(map)
  }
}
