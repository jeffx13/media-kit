#if canImport(Flutter)
  import AVFoundation
  import AVKit
  import CoreMedia
  import Flutter
  import UIKit

  /// Bridges `AVPictureInPictureController` with a `media_kit_video`
  /// `VideoOutput` frame source. Requires iOS 15+ to compile-guard access to
  /// `AVSampleBufferDisplayLayer`-based PiP APIs.
  @available(iOS 15.0, *)
  final class MediaKitPictureInPictureController: NSObject {
    typealias EventCallback = ([String: Any]) -> Void

    private let outputManager: VideoOutputManager
    private let eventCallback: EventCallback
    private let displayLayer: AVSampleBufferDisplayLayer
    private let source: PictureInPictureSourceView
    // The player's clock as the PiP window shows it: its time is the
    // position and its rate the playback rate, 0 while paused. Dart keeps it
    // in step with the player (setPlaybackState).
    private let timebase: CMTimebase
    private var pipController: AVPictureInPictureController?
    private let enqueueQueue = DispatchQueue(
      label: "com.alexmercerind.media_kit_video.pip.enqueue",
      qos: .userInteractive
    )

    private var handle: Int64?
    private var isPlayingState: Bool = true
    private var rate: Double = 1
    private var duration: Double = 0
    private var startRequested: Bool = false
    private var firstFrameEnqueued: Bool = false
    private var startAttempts: Int = 0
    private var didRestoreInterface: Bool = false
    private var wasInBackground: Bool = false
    // Read and written on enqueueQueue only. While the window shows, or is
    // about to, every frame goes to it; else one now and then keeps a picture
    // ready for it to start from, without the cost of every frame.
    private var feeding: Bool = false
    private var lastEnqueue: CFTimeInterval = 0
    private var lastSize: CGSize = .zero
    // The last frame the player drew, put back on the layer while live
    // frames stop (see holdLastPicture). enqueueQueue only.
    private var lastPixelBuffer: CVPixelBuffer?
    private var holdUntil: CFTimeInterval = 0

    init(
      window: UIWindow,
      outputManager: VideoOutputManager,
      videoSize: CGSize,
      eventCallback: @escaping EventCallback
    ) {
      self.outputManager = outputManager
      self.eventCallback = eventCallback
      self.displayLayer = AVSampleBufferDisplayLayer()
      self.source = PictureInPictureSourceView(
        displayLayer: displayLayer,
        videoSize: videoSize
      )
      var timebase: CMTimebase?
      CMTimebaseCreateWithSourceClock(
        allocator: kCFAllocatorDefault,
        sourceClock: CMClockGetHostTimeClock(),
        timebaseOut: &timebase
      )
      self.timebase = timebase!
      super.init()

      CMTimebaseSetTime(self.timebase, time: .zero)
      CMTimebaseSetRate(self.timebase, rate: 1)
      displayLayer.controlTimebase = self.timebase
      displayLayer.videoGravity = .resizeAspect
      displayLayer.isOpaque = false
      displayLayer.backgroundColor = UIColor.clear.cgColor
      source.frame = window.bounds
      window.insertSubview(source, at: 0)

      NotificationCenter.default.addObserver(
        self,
        selector: #selector(appWillResignActive),
        name: UIApplication.willResignActiveNotification,
        object: nil
      )
      NotificationCenter.default.addObserver(
        self,
        selector: #selector(appDidEnterBackground),
        name: UIApplication.didEnterBackgroundNotification,
        object: nil
      )
      NotificationCenter.default.addObserver(
        self,
        selector: #selector(appDidBecomeActive),
        name: UIApplication.didBecomeActiveNotification,
        object: nil
      )
    }

    deinit {
      NotificationCenter.default.removeObserver(self)
      teardown()
    }

    // The app may be leaving, and the window with the live video open next.
    @objc private func appWillResignActive() {
      if pipController?.canStartPictureInPictureAutomaticallyFromInline == true {
        setFeeding(true)
      }
    }

    @objc private func appDidEnterBackground() {
      wasInBackground = true
      if isActive || startRequested { holdLastPicture() }
    }

    // Back in the app, the video is on its screen again. A window started
    // from inside the app stays when the app only lost focus for a moment
    // (Control Center, a notification).
    @objc private func appDidBecomeActive() {
      let back = wasInBackground
      wasInBackground = false
      if !isActive && !startRequested { setFeeding(false) }
      guard back, let controller = pipController,
        controller.isPictureInPictureActive
      else { return }
      DispatchQueue.main.async {
        controller.stopPictureInPicture()
      }
    }

    var isActive: Bool {
      return pipController?.isPictureInPictureActive ?? false
    }

    @discardableResult
    func start(
      handle: Int64,
      autoEnter: Bool,
      startImmediately: Bool
    ) -> Bool {
      self.handle = handle

      let contentSource = AVPictureInPictureController.ContentSource(
        sampleBufferDisplayLayer: displayLayer,
        playbackDelegate: self
      )
      let controller = AVPictureInPictureController(contentSource: contentSource)
      controller.delegate = self
      controller.canStartPictureInPictureAutomaticallyFromInline = autoEnter
      self.pipController = controller

      outputManager.setOnFrameRendered(handle: handle) { [weak self] pixelBuffer in
        self?.enqueue(pixelBuffer: pixelBuffer)
      }

      self.startRequested = startImmediately
      self.firstFrameEnqueued = false
      self.startAttempts = 0
      return true
    }

    // Starts the window now, from inside the app.
    func enter() {
      startRequested = true
      startAttempts = 0
      setFeeding(true)
      attemptStart()
    }

    private func attemptStart() {
      guard let controller = pipController else { return }
      if controller.isPictureInPictureActive { return }
      if controller.isPictureInPicturePossible {
        controller.startPictureInPicture()
        return
      }
      startAttempts += 1
      if startAttempts >= 20 {
        setFeeding(false)
        eventCallback(["event": "failed", "reason": "pip_not_possible"])
        return
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
        self?.attemptStart()
      }
    }

    func stop() {
      if let controller = pipController, controller.isPictureInPictureActive {
        DispatchQueue.main.async { controller.stopPictureInPicture() }
      }
      teardown()
    }

    func setAutoEnter(_ enabled: Bool) {
      pipController?.canStartPictureInPictureAutomaticallyFromInline = enabled
    }

    // The player's state, which the window's play button, progress and skip
    // buttons show. Seconds; a duration of 0 is a live stream.
    func setPlaybackState(
      position: Double,
      duration: Double,
      rate: Double,
      playing: Bool
    ) {
      self.duration = duration
      self.rate = rate
      isPlayingState = playing
      CMTimebaseSetTime(
        timebase,
        time: CMTime(seconds: position, preferredTimescale: 1000)
      )
      CMTimebaseSetRate(timebase, rate: playing ? rate : 0)
      pipController?.invalidatePlaybackState()
    }

    private func teardown() {
      if let handle = handle {
        outputManager.setOnFrameRendered(handle: handle, nil)
        self.handle = nil
      }
      pipController = nil
      displayLayer.flushAndRemoveImage()
      source.removeFromSuperview()
    }

    private func setFeeding(_ on: Bool) {
      enqueueQueue.async { [weak self] in
        self?.feeding = on
      }
    }

    private func enqueue(pixelBuffer: CVPixelBuffer) {
      let retained = pixelBuffer
      enqueueQueue.async { [weak self] in
        guard let self = self else { return }
        let now = CACurrentMediaTime()
        if !self.feeding && now - self.lastEnqueue < 0.5 { return }
        guard self.show(retained) else { return }
        let gap = now - self.lastEnqueue
        if self.feeding && self.lastEnqueue > 0 && gap > 0.25 {
          self.log("live video back after \(Int(gap * 1000)) ms without frames")
        }
        self.lastPixelBuffer = retained
        self.lastEnqueue = now
        let size = CGSize(
          width: CVPixelBufferGetWidth(retained),
          height: CVPixelBufferGetHeight(retained)
        )
        if size != self.lastSize {
          self.lastSize = size
          DispatchQueue.main.async { [weak self] in
            self?.source.videoSize = size
          }
        }
        if !self.firstFrameEnqueued {
          self.firstFrameEnqueued = true
          if self.startRequested {
            DispatchQueue.main.async { [weak self] in
              self?.attemptStart()
            }
          }
        }
      }
    }

    // enqueueQueue only. Puts the frame on the layer, flushing it first when
    // an interruption (the app leaving the screen) has stopped it.
    @discardableResult
    private func show(_ pixelBuffer: CVPixelBuffer) -> Bool {
      if displayLayer.status == .failed
        || displayLayer.requiresFlushToResumeDecoding
      {
        displayLayer.flush()
      }
      guard displayLayer.isReadyForMoreMediaData,
        let sample = makeSampleBuffer(from: pixelBuffer)
      else { return false }
      displayLayer.enqueue(sample)
      return true
    }

    // As the app leaves the screen iOS clears the layer, and live frames
    // stop for a moment while the player swaps to drawing on the CPU; for the
    // next few seconds the window shows the last one then, instead of black.
    private func holdLastPicture() {
      enqueueQueue.async { [weak self] in
        guard let self = self else { return }
        let start = self.holdUntil < CACurrentMediaTime()
        self.holdUntil = CACurrentMediaTime() + 4
        if start { self.reshowLastPicture() }
      }
    }

    private func reshowLastPicture() {
      let now = CACurrentMediaTime()
      guard now < holdUntil else { return }
      if let last = lastPixelBuffer,
        displayLayer.requiresFlushToResumeDecoding || now - lastEnqueue > 0.1
      {
        show(last)
      }
      enqueueQueue.asyncAfter(deadline: .now() + 0.05) { [weak self] in
        self?.reshowLastPicture()
      }
    }

    private func log(_ message: String) {
      DispatchQueue.main.async { [weak self] in
        self?.eventCallback(["event": "log", "message": message])
      }
    }

    private func makeSampleBuffer(from pixelBuffer: CVPixelBuffer) -> CMSampleBuffer? {
      var formatDescription: CMVideoFormatDescription?
      let fdStatus = CMVideoFormatDescriptionCreateForImageBuffer(
        allocator: kCFAllocatorDefault,
        imageBuffer: pixelBuffer,
        formatDescriptionOut: &formatDescription
      )
      guard fdStatus == noErr, let description = formatDescription else { return nil }

      // On the layer's clock, shown at once whatever it reads.
      let presentationTime = CMTimebaseGetTime(timebase)
      var timingInfo = CMSampleTimingInfo(
        duration: .invalid,
        presentationTimeStamp: presentationTime,
        decodeTimeStamp: .invalid
      )

      var sampleBuffer: CMSampleBuffer?
      let status = CMSampleBufferCreateReadyWithImageBuffer(
        allocator: kCFAllocatorDefault,
        imageBuffer: pixelBuffer,
        formatDescription: description,
        sampleTiming: &timingInfo,
        sampleBufferOut: &sampleBuffer
      )
      guard status == noErr, let buffer = sampleBuffer else { return nil }

      if let attachments = CMSampleBufferGetSampleAttachmentsArray(
        buffer,
        createIfNecessary: true
      ) as? [NSMutableDictionary],
        let first = attachments.first
      {
        first[kCMSampleAttachmentKey_DisplayImmediately as NSString] = kCFBooleanTrue
      }
      return buffer
    }
  }

  /// Behind the app's own view, which hides it, with the layer where the
  /// picture is on the screen (whole and centered): the window grows out of
  /// the picture and shrinks back into it.
  private final class PictureInPictureSourceView: UIView {
    private let displayLayer: CALayer
    var videoSize: CGSize {
      didSet { setNeedsLayout() }
    }

    init(displayLayer: CALayer, videoSize: CGSize) {
      self.displayLayer = displayLayer
      self.videoSize = videoSize
      super.init(frame: .zero)
      isUserInteractionEnabled = false
      autoresizingMask = [.flexibleWidth, .flexibleHeight]
      layer.addSublayer(displayLayer)
    }

    required init?(coder: NSCoder) {
      return nil
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      // A layer animates to its new frame unless told not to
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      displayLayer.frame = AVMakeRect(aspectRatio: videoSize, insideRect: bounds)
      CATransaction.commit()
    }
  }

  @available(iOS 15.0, *)
  extension MediaKitPictureInPictureController: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerWillStartPictureInPicture(
      _ controller: AVPictureInPictureController
    ) {
      setFeeding(true)
      holdLastPicture()
      // Started from inside the app, the app stays on the screen.
      if UIApplication.shared.applicationState != .active, let handle = handle {
        outputManager.videoOutput(forHandle: handle)?.appLeaves()
      }
      eventCallback(["event": "willStart"])
    }

    func pictureInPictureControllerDidStartPictureInPicture(
      _ controller: AVPictureInPictureController
    ) {
      eventCallback(["event": "didStart"])
    }

    func pictureInPictureController(
      _ controller: AVPictureInPictureController,
      failedToStartPictureInPictureWithError error: Error
    ) {
      setFeeding(false)
      eventCallback(["event": "failed", "reason": error.localizedDescription])
    }

    func pictureInPictureControllerWillStopPictureInPicture(
      _ controller: AVPictureInPictureController
    ) {
      didRestoreInterface = false
      eventCallback(["event": "willStop"])
    }

    func pictureInPictureControllerDidStopPictureInPicture(
      _ controller: AVPictureInPictureController
    ) {
      setFeeding(false)
      startRequested = false
      if didRestoreInterface {
        eventCallback(["event": "didStop"])
      } else {
        eventCallback(["event": "closed"])
      }
      didRestoreInterface = false
    }

    func pictureInPictureController(
      _ controller: AVPictureInPictureController,
      restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler:
        @escaping (Bool) -> Void
    ) {
      didRestoreInterface = true
      eventCallback(["event": "restore"])
      completionHandler(true)
    }
  }

  @available(iOS 15.0, *)
  extension MediaKitPictureInPictureController: AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(
      _ pipController: AVPictureInPictureController,
      setPlaying playing: Bool
    ) {
      isPlayingState = playing
      CMTimebaseSetRate(timebase, rate: playing ? rate : 0)
      eventCallback(["event": "setPlaying", "playing": playing])
    }

    // A live stream (no duration) has no progress to show.
    func pictureInPictureControllerTimeRangeForPlayback(
      _ pipController: AVPictureInPictureController
    ) -> CMTimeRange {
      if duration > 0 {
        return CMTimeRange(
          start: .zero,
          duration: CMTime(seconds: duration, preferredTimescale: 1000)
        )
      }
      return CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(
      _ pipController: AVPictureInPictureController
    ) -> Bool {
      return !isPlayingState
    }

    func pictureInPictureController(
      _ pipController: AVPictureInPictureController,
      didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {
    }

    // Dart seeks, and its new position comes back through setPlaybackState.
    func pictureInPictureController(
      _ pipController: AVPictureInPictureController,
      skipByInterval skipInterval: CMTime,
      completion completionHandler: @escaping () -> Void
    ) {
      eventCallback(["event": "skip", "seconds": CMTimeGetSeconds(skipInterval)])
      completionHandler()
    }
  }
#endif
