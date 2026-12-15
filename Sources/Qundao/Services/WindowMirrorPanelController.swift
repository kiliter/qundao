import AppKit
import QundaoCore
import SwiftUI

/// 不抢占前台应用的悬浮投屏小窗 Panel。
private final class MirrorFloatingPanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
}

/// 选窗浮层 Panel：支持搜索框键盘输入与 Esc 快捷关闭。
private final class MirrorPickerPanel: NSPanel {
  var onEscape: (() -> Void)?

  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }

  override func cancelOperation(_ sender: Any?) {
    onEscape?()
  }

  override func keyDown(with event: NSEvent) {
    if event.keyCode == 53 { // Escape
      onEscape?()
      return
    }
    super.keyDown(with: event)
  }
}

/// 悬浮小窗根容器：底层承载 AVSampleBufferDisplayLayer 零拷贝画面，顶层承载毛玻璃 HUD，
/// 并由原生 NSTrackingArea 统一驱动悬停态，彻底避免 NSViewRepresentable 遮挡按钮或丢失悬停。
private final class MirrorPanelContainerView: NSView {
  let surfaceView: MirrorSurfaceNSView
  let hudHostingView: NSView
  var onHoverChanged: ((Bool) -> Void)?
  private var trackingArea: NSTrackingArea?

  init(frame: NSRect, surfaceView: MirrorSurfaceNSView, hudHostingView: NSView) {
    self.surfaceView = surfaceView
    self.hudHostingView = hudHostingView
    super.init(frame: frame)
    wantsLayer = true
    layer?.backgroundColor = NSColor(white: 0.03, alpha: 1).cgColor
    layer?.cornerRadius = 12
    layer?.cornerCurve = .continuous
    layer?.masksToBounds = true

    surfaceView.frame = bounds
    surfaceView.autoresizingMask = [.width, .height]
    addSubview(surfaceView)

    hudHostingView.frame = bounds
    hudHostingView.autoresizingMask = [.width, .height]
    addSubview(hudHostingView)
  }

  required init?(coder: NSCoder) { nil }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let trackingArea { removeTrackingArea(trackingArea) }
    let next = NSTrackingArea(
      rect: bounds,
      options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
      owner: self,
      userInfo: nil
    )
    addTrackingArea(next)
    trackingArea = next
  }

  override func mouseEntered(with event: NSEvent) {
    onHoverChanged?(true)
  }

  override func mouseExited(with event: NSEvent) {
    onHoverChanged?(false)
  }
}

/// 顶层 HUD 宿主视图：当点击落在纯画面空白区（含底部胶囊左右两侧画面，且无暂停或异常交互遮罩）时，
/// 将鼠标事件透明穿透给下层 MirrorSurfaceNSView 处理拖拽与双击。
private final class MirrorHUDHostingView<Content: View>: NSHostingView<Content> {
  var shouldCaptureMiddleArea: (() -> Bool)?
  var isHUDVisible: (() -> Bool)?

  override func hitTest(_ point: NSPoint) -> NSView? {
    let local = convert(point, from: superview)
    guard bounds.contains(local) else { return nil }
    if shouldCaptureMiddleArea?() == true {
      return super.hitTest(point)
    }
    // AppKit 坐标：y=0 在底边，y=bounds.height 在顶边。右下角缩放抓手始终可直接拖拽。
    let inResizeGrip = local.x >= bounds.width - 26 && local.y <= 26
    if inResizeGrip {
      return super.hitTest(point)
    }
    guard isHUDVisible?() == true else {
      return nil
    }
    let inTopHUD = local.y >= bounds.height - 38
    // 仅命中底部居中的控制胶囊区域，胶囊左右两侧与底边空白处透传给下层画面支持拖拽与双击。
    let bottomPillHalfWidth = min(bounds.width * 0.5, 118)
    let inBottomPill = local.y >= 6 && local.y <= 44 && abs(local.x - bounds.midX) <= bottomPillHalfWidth
    if inTopHUD || inBottomPill {
      return super.hitTest(point)
    }
    return nil
  }
}

/// 单个悬浮投屏小窗的 AppKit 控制器：负责层级、跨空间、透明度、拖拽移动与等比缩放。
@MainActor
final class MirrorFloatingPanelController: NSObject, NSWindowDelegate {
  let session: WindowMirrorSession
  unowned let manager: WindowMirrorManager
  private let panel: MirrorFloatingPanel
  private var isHovering = false
  private var resizeStartMouse: NSPoint?
  private var resizeStartFrame: NSRect?

  var currentScreen: NSScreen? { panel.screen }

  init(session: WindowMirrorSession, manager: WindowMirrorManager, initialFrame: NSRect) {
    self.session = session
    self.manager = manager
    self.panel = MirrorFloatingPanel(
      contentRect: initialFrame,
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    super.init()

    panel.title = "群岛 · 投屏 · \(session.target.appName)"
    panel.isFloatingPanel = true
    panel.becomesKeyOnlyIfNeeded = true
    panel.hidesOnDeactivate = false
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.isMovable = true
    panel.isReleasedWhenClosed = false
    panel.delegate = self

    session.surfaceView.onDoubleClick = { [weak manager, weak session] in
      guard let manager, let session else { return }
      manager.activateApplication(pid: session.target.appPID)
    }

    let root = MirrorFloatingWindowView(
      session: session,
      manager: manager,
      onHoverChanged: { [weak self] hovering in
        self?.setHovering(hovering)
      },
      onOpacityChanged: { [weak self] in
        self?.applyOpacity(animated: false)
      },
      onResizeChanged: { [weak self] started in
        self?.handleResize(started: started)
      },
      onResizeEnded: { [weak self] in
        self?.finishResize()
      },
      onSyncPanel: { [weak self] adjustAspect in
        self?.syncWindowProperties(adjustAspect: adjustAspect)
      },
      onCycleSizePreset: { [weak self] in
        self?.cycleSizePreset()
      }
    )
    let hosting = MirrorHUDHostingView(rootView: root)
    hosting.sizingOptions = []
    hosting.safeAreaRegions = []
    hosting.wantsLayer = true
    hosting.layer?.backgroundColor = .clear
    hosting.appearance = NSAppearance(named: .darkAqua)
    hosting.shouldCaptureMiddleArea = { [weak session] in
      guard let session else { return false }
      return session.anomaly != nil || session.paused
    }
    hosting.isHUDVisible = { [weak session] in
      guard let session else { return false }
      return session.isHovering || session.anomaly != nil
    }

    let container = MirrorPanelContainerView(
      frame: NSRect(origin: .zero, size: initialFrame.size),
      surfaceView: session.surfaceView,
      hudHostingView: hosting
    )
    container.onHoverChanged = { [weak self] hovering in
      self?.setHovering(hovering)
    }
    panel.contentView = container

    syncWindowProperties(adjustAspect: false)
  }

  func show() {
    panel.orderFrontRegardless()
    notifyCaptureSize()
  }

  func close() {
    session.surfaceView.onDoubleClick = nil
    session.onRequestPanelSync = nil
    panel.delegate = nil
    panel.orderOut(nil)
    panel.contentView = nil
  }

  func bringToFrontAndFlash() {
    panel.orderFrontRegardless()
  }

  func syncWindowProperties(adjustAspect: Bool) {
    let targetTitle = "群岛 · 投屏 · \(session.target.appName)"
    if panel.title != targetTitle {
      panel.title = targetTitle
    }
    let targetLevel: NSWindow.Level = session.pinned ? .floating : .normal
    if panel.level != targetLevel {
      panel.level = targetLevel
    }
    let targetBehavior: NSWindow.CollectionBehavior = session.allSpaces
      ? [.canJoinAllSpaces, .fullScreenAuxiliary]
      : [.moveToActiveSpace]
    if panel.collectionBehavior != targetBehavior {
      panel.collectionBehavior = targetBehavior
    }
    applyOpacity(animated: false)

    if adjustAspect, session.lockAspect {
      var frame = panel.frame
      let topY = frame.maxY
      let clamped = MirrorWindowCatalog.clampedSize(
        width: frame.width,
        height: frame.height,
        aspectRatio: session.target.aspectRatio,
        lockAspect: true
      )
      frame.size = NSSize(width: clamped.width, height: clamped.height)
      frame.origin.y = topY - frame.size.height
      panel.setFrame(frame, display: true, animate: false)
      notifyCaptureSize()
    }
  }

  private func setHovering(_ hovering: Bool) {
    guard isHovering != hovering else { return }
    isHovering = hovering
    session.isHovering = hovering
    applyOpacity(animated: true)
  }

  private func applyOpacity(animated: Bool) {
    let targetAlpha: CGFloat = (isHovering && session.hoverOpaque)
      ? 1.0
      : CGFloat(max(0.3, min(1.0, session.opacity)))
    if animated {
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = 0.14
        panel.animator().alphaValue = targetAlpha
      }
    } else {
      panel.alphaValue = targetAlpha
    }
  }

  private func handleResize(started: Bool) {
    let mouse = NSEvent.mouseLocation
    if started || resizeStartMouse == nil {
      resizeStartMouse = mouse
      resizeStartFrame = panel.frame
      return
    }
    guard let startMouse = resizeStartMouse, let startFrame = resizeStartFrame else { return }
    let dx = mouse.x - startMouse.x
    // AppKit y 轴向上，向下拖拽意味着高度增大。
    let dy = startMouse.y - mouse.y
    let rawW = startFrame.width + dx
    let rawH = startFrame.height + dy
    let clamped = MirrorWindowCatalog.clampedSize(
      width: rawW,
      height: rawH,
      aspectRatio: session.target.aspectRatio,
      lockAspect: session.lockAspect
    )
    let newFrame = NSRect(
      x: startFrame.origin.x,
      y: startFrame.maxY - clamped.height,
      width: clamped.width,
      height: clamped.height
    )
    panel.setFrame(newFrame, display: true, animate: false)
  }

  private func finishResize() {
    resizeStartMouse = nil
    resizeStartFrame = nil
    notifyCaptureSize()
  }

  private func cycleSizePreset() {
    let frame = panel.frame
    let nextW = MirrorWindowCatalog.nextPresetWidth(currentWidth: frame.width)
    let clamped = MirrorWindowCatalog.clampedSize(
      width: nextW,
      height: nextW / session.target.aspectRatio,
      aspectRatio: session.target.aspectRatio,
      lockAspect: true
    )
    let newFrame = NSRect(
      x: frame.origin.x,
      y: frame.maxY - clamped.height,
      width: clamped.width,
      height: clamped.height
    )
    panel.setFrame(newFrame, display: true, animate: true)
    notifyCaptureSize()
  }

  private func notifyCaptureSize() {
    let targetScreen = panel.screen ?? NSScreen.main ?? NSScreen.screens.first
    let scale = targetScreen?.backingScaleFactor ?? 2.0
    let maxRefreshRate = targetScreen?.maximumFramesPerSecond ?? 60
    session.scheduleConfigurationUpdate(
      logicalSize: panel.frame.size,
      scaleFactor: scale,
      maxRefreshRate: maxRefreshRate
    )
  }

  func windowDidResize(_ notification: Notification) {
    guard resizeStartMouse == nil else { return }
    notifyCaptureSize()
  }

  func windowDidChangeScreen(_ notification: Notification) {
    notifyCaptureSize()
  }

  func windowDidChangeBackingProperties(_ notification: Notification) {
    notifyCaptureSize()
  }
}

typealias WindowMirrorPickerPanelController = WindowMirrorPickerController

/// 点击刘海「+」或小窗「换源」弹出的「选择投屏 App / 窗口」浮层面板控制器。
@MainActor
final class WindowMirrorPickerController: NSObject, NSWindowDelegate {
  unowned let manager: WindowMirrorManager
  let panel: NSPanel
  private var hostingView: NSHostingView<WindowMirrorPickerView>?
  private var localKeyMonitor: Any?

  init(manager: WindowMirrorManager) {
    self.manager = manager
    let pickerPanel = MirrorPickerPanel(
      contentRect: NSRect(x: 0, y: 0, width: 668, height: 548),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    self.panel = pickerPanel
    super.init()

    pickerPanel.title = "群岛 · 选择投屏窗口"
    pickerPanel.isFloatingPanel = true
    pickerPanel.becomesKeyOnlyIfNeeded = false
    pickerPanel.hidesOnDeactivate = false
    pickerPanel.isOpaque = false
    pickerPanel.backgroundColor = .clear
    pickerPanel.hasShadow = true
    pickerPanel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
    pickerPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    pickerPanel.isMovable = true
    pickerPanel.isMovableByWindowBackground = false
    pickerPanel.isReleasedWhenClosed = false
    pickerPanel.delegate = self
    pickerPanel.onEscape = { [weak self] in
      self?.manager.closePicker()
    }
  }

  deinit {
    if let monitor = localKeyMonitor {
      NSEvent.removeMonitor(monitor)
    }
  }

  /// 挂载并展示选窗面板；`activatePanel == false` 时仅完成宿主挂载与布局，不弹窗抢夺真实屏幕焦点（供单元测试无焦点校验）。
  func show(activatePanel: Bool = true, preferredScreen: NSScreen? = nil) {
    let visible: NSRect = {
      if let preferredScreen {
        return preferredScreen.visibleFrame
      }
      if let notchFrame = NotchController.shared?.currentScreen?.metrics.frame,
         let matched = NSScreen.screens.first(where: { $0.frame == notchFrame }) {
        return matched.visibleFrame
      }
      return NSScreen.main?.visibleFrame
        ?? NotchController.shared?.currentScreen?.metrics.frame
        ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }()

    let width = min(668, max(520, visible.width - 48))
    let height = min(560, max(420, visible.height - 92))
    let x = round(visible.midX - width / 2)
    let y = round(max(visible.minY + 24, visible.maxY - height - 68))
    let targetFrame = NSRect(x: x, y: y, width: width, height: height)

    // NSPanel 初始化时会自带一个空 NSView 作为默认 contentView，绝不能用 panel.contentView == nil 判断。
    if hostingView == nil {
      let hosting = NSHostingView(rootView: WindowMirrorPickerView(manager: manager))
      hosting.sizingOptions = []
      hosting.safeAreaRegions = []
      hosting.frame = NSRect(origin: .zero, size: targetFrame.size)
      hosting.autoresizingMask = [.width, .height]
      hosting.wantsLayer = true
      hosting.layer?.backgroundColor = .clear
      hosting.appearance = NSAppearance(named: .darkAqua)
      hostingView = hosting
      panel.contentView = hosting
    }

    guard activatePanel else {
      panel.setFrame(targetFrame, display: false)
      hostingView?.layoutSubtreeIfNeeded()
      return
    }

    // 仅置顶并让非激活面板接管键盘输入，绝不调用 NSApp.activate 以免拉出已关闭的主窗口。
    panel.setFrame(targetFrame, display: true)
    panel.orderFrontRegardless()
    panel.makeKey()

    if localKeyMonitor == nil {
      localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
        guard let self,
              event.keyCode == 53,
              self.manager.isPickerOpen,
              event.window === self.panel
        else {
          return event
        }
        // 中文等输入法正在拼写候选词（markedText）时，Esc 用于取消未上屏拼音，不能误关整个选窗框。
        if let inputClient = self.panel.firstResponder as? NSTextInputClient,
           inputClient.hasMarkedText() {
          return event
        }
        self.manager.closePicker()
        return nil
      }
    }
  }

  func hide() {
    if let monitor = localKeyMonitor {
      NSEvent.removeMonitor(monitor)
      localKeyMonitor = nil
    }
    panel.orderOut(nil)
    // 关闭弹窗后卸载 SwiftUI 宿主，避免后台持续订阅 WindowMirrorManager 状态。
    hostingView = nil
    panel.contentView = nil
  }

  func windowDidResignKey(_ notification: Notification) {
    // 用户点击外部系统设置窗口等时保持选窗体验自然；由关闭按钮或 Esc 显式关闭。
  }
}
