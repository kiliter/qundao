import AVFoundation
import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Observation
import QundaoCore
import QuartzCore
import ScreenCaptureKit

/// 统一的无标题栏悬浮面板拖拽跟踪器：支持自由跨屏移动，同时防止窗口顶边钻入系统菜单栏下方卡死或被甩出可见屏幕。
@MainActor
struct MirrorWindowDragTracker {
  private var startMouse: NSPoint?
  private var startOrigin: NSPoint?

  var isDragging: Bool { startMouse != nil }

  mutating func begin(in window: NSWindow?) {
    guard let window else {
      reset()
      return
    }
    startMouse = NSEvent.mouseLocation
    startOrigin = window.frame.origin
  }

  mutating func drag(in window: NSWindow?) {
    guard let window, let startMouse, let startOrigin else { return }
    let current = NSEvent.mouseLocation
    let rawX = Double(startOrigin.x + (current.x - startMouse.x))
    let rawY = Double(startOrigin.y + (current.y - startMouse.y))

    // 以当前鼠标所在屏幕为准做可见区顶边与握把夹逼，兼顾丝滑跨屏拖拽与防菜单栏遮挡卡死。
    let targetScreen = NSScreen.screens.first(where: { NSMouseInRect(current, $0.frame, false) })
      ?? window.screen
      ?? NSScreen.main
    if let visible = targetScreen?.visibleFrame {
      let clamped = MirrorWindowCatalog.clampedFrameOrigin(
        originX: rawX,
        originY: rawY,
        windowWidth: Double(window.frame.width),
        windowHeight: Double(window.frame.height),
        screenVisibleFrame: MirrorRect(
          x: Double(visible.origin.x),
          y: Double(visible.origin.y),
          width: Double(visible.width),
          height: Double(visible.height)
        )
      )
      window.setFrameOrigin(NSPoint(x: clamped.x, y: clamped.y))
    } else {
      window.setFrameOrigin(NSPoint(x: rawX.rounded(), y: rawY.rounded()))
    }
  }

  mutating func reset() {
    startMouse = nil
    startOrigin = nil
  }
}

/// 原生 AVSampleBufferDisplayLayer 零拷贝显示视图：
/// - 帧数据直接在后台采集队列送入 sampleBufferRenderer，完全不占用主线程；
/// - 由系统自动归还 ScreenCaptureKit 缓冲池，避免锁死 IOSurface 导致目标 App 或群岛卡顿；
/// - AppKit 层原生处理窗口拖拽移动与双击跳回原 App。
@MainActor
final class MirrorSurfaceNSView: NSView {
  let displayLayer = AVSampleBufferDisplayLayer()
  var onDoubleClick: (() -> Void)?
  private var dragTracker = MirrorWindowDragTracker()

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.backgroundColor = NSColor(white: 0.03, alpha: 1).cgColor
    displayLayer.videoGravity = .resizeAspect
    displayLayer.backgroundColor = NSColor(white: 0.03, alpha: 1).cgColor
    layer?.addSublayer(displayLayer)
  }

  required init?(coder: NSCoder) { nil }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func mouseDown(with event: NSEvent) {
    if event.clickCount == 2 {
      dragTracker.reset()
      onDoubleClick?()
      return
    }
    dragTracker.begin(in: window)
  }

  override func mouseDragged(with event: NSEvent) {
    dragTracker.drag(in: window)
  }

  override func mouseUp(with event: NSEvent) {
    dragTracker.reset()
  }

  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    displayLayer.frame = bounds
    CATransaction.commit()
  }

  func clearFrame() {
    displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true)
  }
}

/// 在专用后台串行队列接收 ScreenCaptureKit 帧并直接喂给 AVSampleBufferVideoRenderer（不回主线程）。
/// 内部可变状态由 `stateLock` 严格保护，消除跨 Actor 与采集队列的数据竞争。
private final class MirrorStreamBridge: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
  private let renderer: AVSampleBufferVideoRenderer
  private let onFirstFrame: @Sendable () -> Void
  private let onStopped: @Sendable (Error?) -> Void
  private let stateLock = NSLock()
  private var deliveredFirstFrame = false
  private var paused = false

  init(
    renderer: AVSampleBufferVideoRenderer,
    onFirstFrame: @escaping @Sendable () -> Void,
    onStopped: @escaping @Sendable (Error?) -> Void
  ) {
    self.renderer = renderer
    self.onFirstFrame = onFirstFrame
    self.onStopped = onStopped
    super.init()
  }

  func setPaused(_ value: Bool) {
    stateLock.lock()
    paused = value
    stateLock.unlock()
  }

  private var isPaused: Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    return paused
  }

  private func markFirstFrameDeliveredIfNeeded() -> Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    guard !deliveredFirstFrame else { return false }
    deliveredFirstFrame = true
    return true
  }

  private static let statusKey: CFString = SCStreamFrameInfo.status.rawValue as CFString
  private static let statusKeyRaw = UnsafeRawPointer(Unmanaged.passUnretained(statusKey).toOpaque())
  private static let displayImmediatelyKeyRaw = UnsafeRawPointer(
    Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque()
  )

  func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
    guard type == .screen, !isPaused, sampleBuffer.isValid else { return }
    guard let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false),
          CFArrayGetCount(attachmentsArray) > 0,
          let rawDict = CFArrayGetValueAtIndex(attachmentsArray, 0)
    else {
      return
    }
    let dict = unsafeBitCast(rawDict, to: CFMutableDictionary.self)
    guard let rawStatus = CFDictionaryGetValue(dict, Self.statusKeyRaw) else { return }
    let statusNumber = unsafeBitCast(rawStatus, to: CFNumber.self)
    var statusValue: Int = 0
    guard CFNumberGetValue(statusNumber, .intType, &statusValue),
          let status = SCFrameStatus(rawValue: statusValue),
          status == .complete || status == .started
    else {
      return
    }

    // 标记立即显示，避免时间基排队延迟；纯 CF 操作避免每帧 Swift 字典桥接分配。
    CFDictionarySetValue(
      dict,
      Self.displayImmediatelyKeyRaw,
      Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
    )

    if renderer.status == .failed {
      renderer.flush()
    }
    guard renderer.isReadyForMoreMediaData else { return }
    renderer.enqueue(sampleBuffer)

    if markFirstFrameDeliveredIfNeeded() {
      onFirstFrame()
    }
  }

  func stream(_ stream: SCStream, didStopWithError error: Error) {
    onStopped(error)
  }
}

/// 包装 SCStream 的非主线程生命周期操作，确保 XPC 握手绝不阻塞主线程 UI。
private actor MirrorStreamWorker {
  private var stream: SCStream?
  private var bridge: MirrorStreamBridge?

  func start(
    scWindow: SCWindow,
    scDisplay: SCDisplay?,
    scApp: SCRunningApplication?,
    captureMode: MirrorCaptureMode,
    config: SCStreamConfiguration,
    renderer: AVSampleBufferVideoRenderer,
    sampleQueue: DispatchQueue,
    onFirstFrame: @escaping @Sendable () -> Void,
    onStopped: @escaping @Sendable (Error?) -> Void
  ) async throws {
    await stop()

    let filter: SCContentFilter
    switch captureMode {
    case .window:
      filter = SCContentFilter(desktopIndependentWindow: scWindow)
    case .application:
      if let scDisplay, let scApp {
        filter = SCContentFilter(display: scDisplay, including: [scApp], exceptingWindows: [])
      } else {
        filter = SCContentFilter(desktopIndependentWindow: scWindow)
      }
    }

    let bridge = MirrorStreamBridge(renderer: renderer, onFirstFrame: onFirstFrame, onStopped: onStopped)
    let stream = SCStream(filter: filter, configuration: config, delegate: bridge)
    try stream.addStreamOutput(bridge, type: .screen, sampleHandlerQueue: sampleQueue)
    try await stream.startCapture()
    self.bridge = bridge
    self.stream = stream
  }

  func updateConfiguration(_ config: SCStreamConfiguration) async {
    guard let stream else { return }
    try? await stream.updateConfiguration(config)
  }

  func stop() async {
    guard let current = stream else { return }
    bridge?.setPaused(true)
    stream = nil
    bridge = nil
    try? await current.stopCapture()
  }
}

/// 单个悬浮投屏小窗的运行时会话状态与 SCStream 生命周期。
@MainActor @Observable final class WindowMirrorSession: Identifiable {
  let id: UUID
  private(set) var target: MirrorCandidateWindow
  private(set) var captureMode: MirrorCaptureMode
  var pinned: Bool
  var allSpaces: Bool
  var opacity: Double
  var hoverOpaque: Bool
  var lockAspect: Bool
  private(set) var targetRefreshRate: Int
  var paused: Bool = false
  var anomaly: MirrorAnomaly?
  private(set) var hasReceivedFrame: Bool = false
  private(set) var appIcon: NSImage?
  var isHovering: Bool = false
  var flashToken: Int = 0

  @ObservationIgnored let surfaceView = MirrorSurfaceNSView(frame: .zero)
  @ObservationIgnored private let worker = MirrorStreamWorker()
  @ObservationIgnored private let sampleQueue: DispatchQueue
  @ObservationIgnored private var configUpdateTask: Task<Void, Never>?
  @ObservationIgnored private var lastLogicalSize: CGSize
  @ObservationIgnored private var lastScaleFactor: CGFloat = 2.0
  @ObservationIgnored private var lastAppliedConfigKey: (Int, Int, Int)?
  @ObservationIgnored private var isStoppingIntentionally = false
  @ObservationIgnored private var generation: Int = 0
  @ObservationIgnored var onRequestPanelSync: (() -> Void)?

  init(
    target: MirrorCandidateWindow,
    captureMode: MirrorCaptureMode,
    defaults: MirrorDefaults,
    initialSize: CGSize,
    maxRefreshRate: Int,
    cachedIcon: NSImage? = nil
  ) {
    self.id = UUID()
    self.target = target
    self.captureMode = captureMode
    self.pinned = defaults.pinned
    self.allSpaces = defaults.allSpaces
    self.opacity = 1.0
    self.hoverOpaque = defaults.hoverOpaque
    self.lockAspect = defaults.lockAspect
    self.targetRefreshRate = MirrorWindowCatalog.resolvedRefreshRate(screenMaxFPS: maxRefreshRate)
    self.lastLogicalSize = initialSize
    self.sampleQueue = DispatchQueue(label: "cn.kiliter.qundao.mirror.\(id.uuidString)", qos: .userInteractive)
    self.appIcon = cachedIcon ?? Self.resolveIcon(pid: target.appPID, bundleID: target.bundleIdentifier)
  }

  static func resolveIcon(pid: Int32, bundleID: String) -> NSImage? {
    if let app = NSRunningApplication(processIdentifier: pid), let icon = app.icon {
      return icon
    }
    if !bundleID.isEmpty,
       let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
      return NSWorkspace.shared.icon(forFile: url.path)
    }
    return NSImage(systemSymbolName: "macwindow", accessibilityDescription: nil)
  }

  func updateTargetMetadataIfChanged(from refreshed: MirrorCandidateWindow) {
    guard refreshed.windowID == target.windowID else { return }
    if refreshed != target {
      let dimensionsChanged = refreshed.width != target.width || refreshed.height != target.height
      target = refreshed
      if dimensionsChanged {
        scheduleConfigurationUpdate(logicalSize: lastLogicalSize, scaleFactor: lastScaleFactor)
      }
    }
  }

  /// 在后台 Actor 启动或重启底层 ScreenCaptureKit 采集流（绝不阻塞主线程）。
  func startCapture(
    scWindow: SCWindow,
    scDisplay: SCDisplay?,
    scApp: SCRunningApplication?,
    log: EventLog = .shared
  ) async {
    generation += 1
    let currentGen = generation
    anomaly = nil
    isStoppingIntentionally = false

    let config = makeStreamConfiguration()
    lastAppliedConfigKey = (config.width, config.height, targetRefreshRate)
    let renderer = surfaceView.displayLayer.sampleBufferRenderer
    let mode = captureMode
    let queue = sampleQueue

    do {
      try await worker.start(
        scWindow: scWindow,
        scDisplay: scDisplay,
        scApp: scApp,
        captureMode: mode,
        config: config,
        renderer: renderer,
        sampleQueue: queue,
        onFirstFrame: { [weak self] in
          DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == currentGen else { return }
            self.hasReceivedFrame = true
            if self.anomaly == .minimized {
              self.anomaly = nil
            }
          }
        },
        onStopped: { [weak self] error in
          DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == currentGen else { return }
            if self.isStoppingIntentionally || self.paused { return }
            let running = NSRunningApplication(processIdentifier: self.target.appPID) != nil
            if !running {
              self.anomaly = .closed(reason: "\(self.target.appName) 已退出，采集流已自动停止。")
            } else if let error {
              let desc = error.localizedDescription
              if desc.lowercased().contains("stop") || desc.lowercased().contains("window") {
                self.anomaly = .closed(reason: "目标窗口已关闭，请重新选择窗口。")
              } else {
                self.anomaly = .captureFailed(reason: desc)
              }
            } else {
              self.anomaly = .closed(reason: "目标窗口采集已结束，请重新选择窗口。")
            }
          }
        }
      )
      guard generation == currentGen else { return }
      if (target.isMinimized || !scWindow.isOnScreen) && !hasReceivedFrame {
        self.anomaly = .minimized
      }
    } catch {
      guard generation == currentGen else { return }
      self.anomaly = .captureFailed(reason: error.localizedDescription)
      log.write("警告", "小窗投屏启动失败", "\(target.appName) - \(error.localizedDescription)")
    }
  }

  /// 原地更换当前小窗的投屏目标，无需关闭窗口。
  func replaceTarget(
    _ newTarget: MirrorCandidateWindow,
    captureMode: MirrorCaptureMode,
    scWindow: SCWindow,
    scDisplay: SCDisplay?,
    scApp: SCRunningApplication?,
    cachedIcon: NSImage? = nil,
    log: EventLog = .shared
  ) async {
    self.target = newTarget
    self.captureMode = captureMode
    self.paused = false
    self.anomaly = nil
    self.hasReceivedFrame = false
    self.appIcon = cachedIcon ?? Self.resolveIcon(pid: newTarget.appPID, bundleID: newTarget.bundleIdentifier)
    surfaceView.clearFrame()
    await startCapture(scWindow: scWindow, scDisplay: scDisplay, scApp: scApp, log: log)
    onRequestPanelSync?()
  }

  /// 暂停（释放采集流省电，displayLayer 自动保留最后一帧定格）或恢复采集。
  func setPaused(_ shouldPause: Bool, restartProvider: @escaping () async -> Void) async {
    guard paused != shouldPause else { return }
    paused = shouldPause
    if shouldPause {
      await stopStreamOnly(clearFrame: false)
    } else {
      await restartProvider()
    }
  }

  /// 小窗缩放或切换到不同刷新率显示器时防抖更新采集配置（在后台 Actor 执行，相同参数直接跳过）。
  func scheduleConfigurationUpdate(logicalSize: CGSize, scaleFactor: CGFloat, maxRefreshRate: Int? = nil) {
    lastLogicalSize = logicalSize
    lastScaleFactor = max(1, scaleFactor)
    if let maxRefreshRate {
      targetRefreshRate = MirrorWindowCatalog.resolvedRefreshRate(screenMaxFPS: maxRefreshRate)
    }
    guard !paused, anomaly == nil else { return }
    let preview = MirrorWindowCatalog.capturePixelSize(
      logicalWidth: Double(logicalSize.width),
      logicalHeight: Double(logicalSize.height),
      scaleFactor: Double(lastScaleFactor),
      sourceWidth: target.width,
      sourceHeight: target.height,
      maxDimension: 1440
    )
    let nextKey = (preview.width, preview.height, targetRefreshRate)
    if let lastAppliedConfigKey, lastAppliedConfigKey == nextKey { return }
    configUpdateTask?.cancel()
    configUpdateTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 220_000_000)
      guard !Task.isCancelled, let self else { return }
      let config = self.makeStreamConfiguration()
      self.lastAppliedConfigKey = (config.width, config.height, self.targetRefreshRate)
      await self.worker.updateConfiguration(config)
    }
  }

  func markAppTerminated() {
    anomaly = .closed(reason: "\(target.appName) 已退出，采集流已自动停止。")
    Task { await stopStreamOnly(clearFrame: false) }
  }

  func shutdown() async {
    configUpdateTask?.cancel()
    configUpdateTask = nil
    await stopStreamOnly(clearFrame: true)
  }

  private func stopStreamOnly(clearFrame: Bool) async {
    generation += 1
    configUpdateTask?.cancel()
    configUpdateTask = nil
    isStoppingIntentionally = true
    await worker.stop()
    if clearFrame {
      surfaceView.clearFrame()
      hasReceivedFrame = false
    }
  }

  private func makeStreamConfiguration() -> SCStreamConfiguration {
    let config = SCStreamConfiguration()
    let pixels = MirrorWindowCatalog.capturePixelSize(
      logicalWidth: Double(lastLogicalSize.width),
      logicalHeight: Double(lastLogicalSize.height),
      scaleFactor: Double(lastScaleFactor),
      sourceWidth: target.width,
      sourceHeight: target.height,
      maxDimension: 1440
    )
    config.width = pixels.width
    config.height = pixels.height
    config.pixelFormat = kCVPixelFormatType_32BGRA
    config.capturesAudio = false
    config.showsCursor = false
    config.queueDepth = 4
    config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(targetRefreshRate))
    config.scalesToFit = true
    return config
  }
}

/// 统一管理权限状态、可投屏窗口列表、缩略图/图标缓存与全部活跃投屏小窗。
@MainActor @Observable final class WindowMirrorManager {
  static let shared = WindowMirrorManager()
  private static let defaultsStorageKey = "qundao.windowMirror.defaults"

  private(set) var hasPermission: Bool = CGPreflightScreenCaptureAccess()
  private(set) var isLoadingWindows: Bool = false
  private(set) var lastError: String?
  private(set) var candidates: [MirrorCandidateWindow] = []
  private(set) var thumbnails: [UInt32: NSImage] = [:]
  private(set) var appIconsByPID: [Int32: NSImage] = [:]
  private(set) var sessions: [WindowMirrorSession] = []
  var defaults: MirrorDefaults {
    didSet {
      if oldValue != defaults {
        persistDefaults()
      }
    }
  }
  var isPickerOpen: Bool = false
  var swapTargetSessionID: UUID?

  @ObservationIgnored private let defaultsStore: UserDefaults
  @ObservationIgnored private let log: EventLog
  @ObservationIgnored private var scWindowsByID: [UInt32: SCWindow] = [:]
  @ObservationIgnored private var scDisplays: [SCDisplay] = []
  @ObservationIgnored private var scAppsByPID: [Int32: SCRunningApplication] = [:]
  @ObservationIgnored private var panelControllers: [UUID: MirrorFloatingPanelController] = [:]
  @ObservationIgnored private var pickerController: WindowMirrorPickerController?
  @ObservationIgnored private var thumbnailTask: Task<Void, Never>?
  @ObservationIgnored private var activeRefreshTask: Task<Void, Never>?
  @ObservationIgnored private var refreshGeneration: Int = 0
  @ObservationIgnored private var terminateObserver: NSObjectProtocol?

  private static let excludedBundlePrefixes: [String] = [
    "com.apple.dock",
    "com.apple.controlcenter",
    "com.apple.notificationcenterui",
    "com.apple.WindowManager",
    "com.apple.Spotlight",
    "com.apple.SystemUIServer",
  ]

  init(defaultsStore: UserDefaults = .standard, log: EventLog = .shared) {
    self.defaultsStore = defaultsStore
    self.log = log
    if let data = defaultsStore.data(forKey: Self.defaultsStorageKey),
       let decoded = try? JSONDecoder().decode(MirrorDefaults.self, from: data) {
      self.defaults = decoded
    } else {
      self.defaults = MirrorDefaults()
    }
    terminateObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didTerminateApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak self] notification in
      let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
      guard let pid else { return }
      Task { @MainActor [weak self] in
        self?.handleAppTerminated(pid: pid)
      }
    }
  }

  deinit {
    if let terminateObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(terminateObserver)
    }
  }

  private func persistDefaults() {
    guard let data = try? JSONEncoder().encode(defaults) else { return }
    defaultsStore.set(data, forKey: Self.defaultsStorageKey)
  }

  var activeWindowIDs: Set<UInt32> {
    Set(sessions.map(\.target.windowID))
  }

  var activeSessionCount: Int { sessions.count }

  private static func resolveMatchingDisplay(for scWindow: SCWindow, in displays: [SCDisplay]) -> SCDisplay? {
    guard !displays.isEmpty else { return nil }
    let winRect = MirrorRect(
      x: Double(scWindow.frame.origin.x),
      y: Double(scWindow.frame.origin.y),
      width: Double(scWindow.frame.width),
      height: Double(scWindow.frame.height)
    )
    let displayRects = displays.map {
      MirrorRect(
        x: Double($0.frame.origin.x),
        y: Double($0.frame.origin.y),
        width: Double($0.frame.width),
        height: Double($0.frame.height)
      )
    }
    if let index = MirrorWindowCatalog.bestMatchingDisplayIndex(windowFrame: winRect, displayFrames: displayRects) {
      return displays[index]
    }
    return displays.first
  }

  // MARK: - 选窗弹窗入口（唯一由刘海或已有小窗「换源」触发）

  func openPicker(swapSessionID: UUID? = nil) {
    if NotchQuickTodoComposerManager.shared.isOpen {
      NotchQuickTodoComposerManager.shared.close()
    }
    swapTargetSessionID = swapSessionID
    isPickerOpen = true
    if pickerController == nil {
      pickerController = WindowMirrorPickerController(manager: self)
    }
    // 若由副屏上的悬浮小窗触发「换源」，优先在该小窗所在屏幕就近弹出选窗框。
    let preferredScreen = swapSessionID.flatMap { panelControllers[$0]?.currentScreen }
    pickerController?.show(activatePanel: true, preferredScreen: preferredScreen)
    log.write("信息", swapSessionID == nil ? "打开小窗投屏选窗框" : "打开小窗换源选窗框")
    triggerWindowsRefresh(loadThumbnails: true)
  }

  func closePicker() {
    activeRefreshTask?.cancel()
    activeRefreshTask = nil
    thumbnailTask?.cancel()
    thumbnailTask = nil
    thumbnails.removeAll(keepingCapacity: false)
    isPickerOpen = false
    swapTargetSessionID = nil
    pickerController?.hide()
  }

  func requestPermissionAndOpenSettings() {
    _ = CGRequestScreenCaptureAccess()
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
      NSWorkspace.shared.open(url)
    }
    triggerWindowsRefresh(loadThumbnails: true)
  }

  private func triggerWindowsRefresh(loadThumbnails: Bool) {
    activeRefreshTask?.cancel()
    activeRefreshTask = Task { [weak self] in
      await self?.refreshWindows(loadThumbnails: loadThumbnails)
    }
  }

  // MARK: - 枚举运行中 App 与窗口（Single-flight 代次保护，脱离 MainActor 执行 XPC）

  func refreshWindows(loadThumbnails shouldLoadThumbnails: Bool = true) async {
    refreshGeneration += 1
    let currentGen = refreshGeneration
    isLoadingWindows = true
    lastError = nil
    let preflight = CGPreflightScreenCaptureAccess()
    let selfPID = ProcessInfo.processInfo.processIdentifier
    let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
    let excluded = Self.excludedBundlePrefixes

    do {
      // 仅枚举当前屏幕前台可见窗口（排除桌面、隐藏、最小化及离屏窗口），避免阻塞主线程。
      let content = try await Task.detached(priority: .userInitiated) {
        try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
      }.value

      guard !Task.isCancelled, currentGen == refreshGeneration else { return }

      hasPermission = true
      scDisplays = content.displays
      scAppsByPID = Dictionary(uniqueKeysWithValues: content.applications.map { ($0.processID, $0) })

      var newMap: [UInt32: SCWindow] = [:]
      var rawList: [MirrorCandidateWindow] = []
      var activePIDs = Set(sessions.map(\.target.appPID))
      var icons: [Int32: NSImage] = appIconsByPID

      for win in content.windows {
        guard let app = win.owningApplication else { continue }
        if app.processID == selfPID { continue }
        if win.windowLayer != 0 || !win.isOnScreen { continue }
        let w = Int(win.frame.width.rounded())
        let h = Int(win.frame.height.rounded())
        if w < 160 || h < 120 { continue }
        let bundleID = app.bundleIdentifier
        if excluded.contains(where: { bundleID.hasPrefix($0) }) { continue }
        // 只保留普通前台桌面应用，过滤掉菜单栏常驻配件、后台代理与已隐藏 App。
        guard let runningApp = NSRunningApplication(processIdentifier: app.processID),
              runningApp.activationPolicy == .regular,
              !runningApp.isHidden
        else {
          continue
        }
        let title = (win.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let appName = app.applicationName.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty && appName.isEmpty { continue }

        activePIDs.insert(app.processID)
        if icons[app.processID] == nil,
           let resolvedIcon = WindowMirrorSession.resolveIcon(pid: app.processID, bundleID: bundleID) {
          icons[app.processID] = resolvedIcon
        }

        let candidate = MirrorCandidateWindow(
          windowID: win.windowID,
          appPID: app.processID,
          bundleIdentifier: bundleID,
          appName: appName.isEmpty ? bundleID : appName,
          title: title,
          width: w,
          height: h,
          isOnScreen: true,
          isMinimized: false,
          isActiveApp: app.processID == frontPID
        )
        newMap[win.windowID] = win
        rawList.append(candidate)
      }

      var list = MirrorWindowCatalog.pruneForegroundCandidates(rawList)
      list.sort { lhs, rhs in
        if lhs.isActiveApp != rhs.isActiveApp { return lhs.isActiveApp }
        if lhs.appName != rhs.appName { return lhs.appName.localizedCompare(rhs.appName) == .orderedAscending }
        return (lhs.width * lhs.height) > (rhs.width * rhs.height)
      }

      // 若已投屏的源窗口尺寸发生变化，顺带同步最新尺寸元数据。
      let byID = Dictionary(uniqueKeysWithValues: list.map { ($0.windowID, $0) })
      for session in sessions {
        if let updated = byID[session.target.windowID] {
          session.updateTargetMetadataIfChanged(from: updated)
        }
      }

      // 清理已退出 App 图标与无效窗口缩略图，防止长期常驻内存增长。
      let keptWindowIDs = Set(list.map(\.windowID))
      newMap = newMap.filter { keptWindowIDs.contains($0.key) }
      icons = icons.filter { activePIDs.contains($0.key) }
      thumbnails = thumbnails.filter { keptWindowIDs.contains($0.key) }

      appIconsByPID = icons
      scWindowsByID = newMap
      candidates = list
      isLoadingWindows = false
      if shouldLoadThumbnails && isPickerOpen {
        loadThumbnails(for: list)
      }
    } catch {
      guard !Task.isCancelled, currentGen == refreshGeneration else { return }
      isLoadingWindows = false
      hasPermission = preflight && !Self.isPermissionError(error)
      if !hasPermission {
        candidates = []
        scWindowsByID = [:]
      } else {
        lastError = error.localizedDescription
      }
      log.write("警告", "枚举可投屏窗口失败", error.localizedDescription)
    }
  }

  private static func isPermissionError(_ error: Error) -> Bool {
    let nsErr = error as NSError
    if nsErr.domain == SCStreamErrorDomain,
       nsErr.code == SCStreamError.userDeclined.rawValue {
      return true
    }
    let msg = error.localizedDescription.lowercased()
    return msg.contains("declined") || msg.contains("permission") || msg.contains("tcc") || msg.contains("录屏")
  }

  /// 在低优先级后台任务中按需抓取缩略图，并按批合并回写主线程，减少选窗网格重排次数。
  private func loadThumbnails(for list: [MirrorCandidateWindow]) {
    thumbnailTask?.cancel()
    let targets: [(UInt32, SCWindow)] = list
      .filter { !$0.isMinimized }
      .prefix(8)
      .compactMap { item in
        guard let scWin = scWindowsByID[item.windowID] else { return nil }
        return (item.windowID, scWin)
      }
    guard !targets.isEmpty else { return }

    thumbnailTask = Task.detached(priority: .utility) { [weak self] in
      // 稍等 120ms 让弹窗展开动画稳定再拉缩略图。
      try? await Task.sleep(nanoseconds: 120_000_000)
      var pendingBatch: [UInt32: NSImage] = [:]

      for (index, (windowID, scWin)) in targets.enumerated() {
        guard !Task.isCancelled else { return }
        let filter = SCContentFilter(desktopIndependentWindow: scWin)
        let config = SCStreamConfiguration()
        config.width = 280
        config.height = 176
        config.scalesToFit = true
        config.showsCursor = false
        if let cgImage = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) {
          guard !Task.isCancelled else { return }
          let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
          pendingBatch[windowID] = image
        }

        let isBatchFull = pendingBatch.count >= 3
        let isLast = index == targets.count - 1
        if !pendingBatch.isEmpty && (isBatchFull || isLast) {
          let snapshot = pendingBatch
          pendingBatch.removeAll(keepingCapacity: true)
          await MainActor.run { [weak self] in
            guard let self, self.isPickerOpen else { return }
            self.thumbnails.merge(snapshot) { _, new in new }
          }
        }
      }
    }
  }

  // MARK: - 启动 / 换源 / 管理小窗会话

  func selectCandidate(_ candidate: MirrorCandidateWindow, mode: MirrorCaptureMode = .window) {
    // 立刻取消所有缩略图后台抓取，避免与 SCStream.startCapture 争抢 screencapturekitd！
    thumbnailTask?.cancel()
    thumbnailTask = nil

    guard let scWin = scWindowsByID[candidate.windowID] else {
      lastError = "未找到该窗口，请点击刷新后重试。"
      return
    }
    let scApp = scAppsByPID[candidate.appPID]
    let scDisplay = Self.resolveMatchingDisplay(for: scWin, in: scDisplays)
    let cachedIcon = appIconsByPID[candidate.appPID]
    // 普通运行日志只记录应用名与窗口 ID 哈希引用，严禁记录可能包含聊天联系人/敏感信息的窗口标题明文。
    let safeTargetSummary = "\(candidate.appName)（窗口 \(EventLog.ref(String(candidate.windowID)))）"

    if let swapID = swapTargetSessionID,
       let session = sessions.first(where: { $0.id == swapID }) {
      closePicker()
      let eventLog = self.log
      Task {
        await session.replaceTarget(
          candidate,
          captureMode: mode,
          scWindow: scWin,
          scDisplay: scDisplay,
          scApp: scApp,
          cachedIcon: cachedIcon,
          log: eventLog
        )
        panelControllers[session.id]?.syncWindowProperties(adjustAspect: session.lockAspect)
        eventLog.write("信息", "小窗投屏已切换目标", safeTargetSummary)
      }
      return
    }

    let pickerScreen = pickerController?.panel.screen
    let activeScreen = pickerScreen ?? NSScreen.main ?? NSScreen.screens.first
    let screenFrame = activeScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    let maxRefreshRate = activeScreen?.maximumFramesPerSecond ?? 60
    let initialRect = MirrorWindowCatalog.nextInitialFrame(
      existingCount: sessions.count,
      aspectRatio: candidate.aspectRatio,
      visibleFrame: MirrorRect(
        x: screenFrame.origin.x,
        y: screenFrame.origin.y,
        width: screenFrame.width,
        height: screenFrame.height
      )
    )
    let initialNSRect = NSRect(x: initialRect.x, y: initialRect.y, width: initialRect.width, height: initialRect.height)

    let session = WindowMirrorSession(
      target: candidate,
      captureMode: mode,
      defaults: defaults,
      initialSize: initialNSRect.size,
      maxRefreshRate: maxRefreshRate,
      cachedIcon: cachedIcon
    )
    let controller = MirrorFloatingPanelController(session: session, manager: self, initialFrame: initialNSRect)
    session.onRequestPanelSync = { [weak controller] in
      controller?.syncWindowProperties(adjustAspect: false)
    }
    sessions.append(session)
    panelControllers[session.id] = controller
    controller.show()
    closePicker()

    // 若刘海未固定，新开小窗后自然收起刘海以便看清桌面。
    if let notch = NotchController.shared, notch.expanded, !notch.pinned {
      notch.collapse()
    }

    let eventLog = self.log
    Task {
      await session.startCapture(scWindow: scWin, scDisplay: scDisplay, scApp: scApp, log: eventLog)
      eventLog.write("信息", "已开启小窗投屏", safeTargetSummary)
    }
  }

  /// 独立静默查询单个目标窗口（支持离屏/恢复动画中窗口，绝不污染选窗面板的 `candidates` 与 `isLoadingWindows`）。
  private func lookupTargetForRestart(
    windowID: UInt32,
    appPID: Int32
  ) async -> (window: SCWindow?, display: SCDisplay?, app: SCRunningApplication?) {
    guard let content = try? await Task.detached(priority: .userInitiated, operation: {
      try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
    }).value else {
      return (nil, nil, nil)
    }
    guard let scWin = content.windows.first(where: { $0.windowID == windowID }) else {
      return (nil, nil, nil)
    }
    let scDisplay = Self.resolveMatchingDisplay(for: scWin, in: content.displays)
    let scApp = content.applications.first(where: { $0.processID == appPID })
    return (scWin, scDisplay, scApp)
  }

  func restartSessionCapture(_ session: WindowMirrorSession) async {
    let resolved = await lookupTargetForRestart(windowID: session.target.windowID, appPID: session.target.appPID)
    guard let scWin = resolved.window else {
      session.anomaly = .closed(reason: "目标窗口已不存在，请重新选择窗口。")
      return
    }
    let w = Int(scWin.frame.width.rounded())
    let h = Int(scWin.frame.height.rounded())
    if w > 0, h > 0 {
      let refreshed = MirrorCandidateWindow(
        windowID: session.target.windowID,
        appPID: session.target.appPID,
        bundleIdentifier: session.target.bundleIdentifier,
        appName: session.target.appName,
        title: (scWin.title ?? session.target.title).trimmingCharacters(in: .whitespacesAndNewlines),
        width: w,
        height: h,
        isOnScreen: scWin.isOnScreen,
        isMinimized: !scWin.isOnScreen,
        isActiveApp: NSWorkspace.shared.frontmostApplication?.processIdentifier == session.target.appPID
      )
      session.updateTargetMetadataIfChanged(from: refreshed)
    }
    await session.startCapture(scWindow: scWin, scDisplay: resolved.display, scApp: resolved.app, log: log)
  }

  func restoreMinimizedAndResume(_ session: WindowMirrorSession) {
    activateApplication(pid: session.target.appPID, reopenMinimized: true)
    Task {
      try? await Task.sleep(nanoseconds: 340_000_000)
      await restartSessionCapture(session)
    }
  }

  func focusSessionPanel(_ id: UUID) {
    guard let session = sessions.first(where: { $0.id == id }),
          let controller = panelControllers[id]
    else {
      return
    }
    session.flashToken += 1
    controller.bringToFrontAndFlash()
  }

  func closeSession(_ id: UUID) {
    guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
    let session = sessions.remove(at: idx)
    let controller = panelControllers.removeValue(forKey: id)
    controller?.close()
    Task { await session.shutdown() }
    log.write("信息", "已关闭小窗投屏", session.target.appName)
  }

  func closeAllSessions() {
    guard !sessions.isEmpty || !panelControllers.isEmpty else { return }
    let active = sessions
    sessions.removeAll()
    let controllers = Array(panelControllers.values)
    panelControllers.removeAll()
    controllers.forEach { $0.close() }
    Task {
      for session in active {
        await session.shutdown()
      }
    }
    log.write("信息", "已关闭全部投屏小窗")
  }

  func activateApplication(pid: Int32, reopenMinimized: Bool = false) {
    guard let app = NSRunningApplication(processIdentifier: pid) else { return }
    if app.isHidden {
      app.unhide()
    }
    if reopenMinimized, let appURL = app.bundleURL {
      let configuration = NSWorkspace.OpenConfiguration()
      configuration.activates = true
      NSWorkspace.shared.openApplication(at: appURL, configuration: configuration, completionHandler: nil)
    }
    app.activate(options: [.activateAllWindows])
  }

  /// 切换 Dock ActivationPolicy 后仅恢复已置顶（`pinned == true`）的小窗与正在打开的选窗面板层级，避免把普通层级小窗误提到最前。
  func restorePinnedPanelsOrder() {
    for session in sessions where session.pinned {
      panelControllers[session.id]?.bringToFrontAndFlash()
    }
    if isPickerOpen {
      pickerController?.panel.orderFrontRegardless()
    }
  }

  func shutdownAll() {
    closePicker()
    closeAllSessions()
  }

  private func handleAppTerminated(pid: Int32) {
    for session in sessions where session.target.appPID == pid {
      session.markAppTerminated()
    }
  }
}
