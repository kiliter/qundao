import AppKit
import Observation
import QundaoCore
import QuartzCore
import SwiftUI

enum NotchTab: Equatable {
  case focus
  case todos
}

/// 刘海窗口状态机与屏幕几何控制器（视图层已拆分至 `Views/Notch/`）。
///
/// 性能要点：
/// - 黑色形状由 `CAShapeLayer` 遮罩驱动，使用 `CASpringAnimation` 在渲染服务器上插值，主线程不参与逐帧计算。
/// - 工具条与展开内容是两个独立的 `NSHostingView`；收起态下展开列表子树保持静默冻结，彻底消除后台隐形排版风暴。
/// - `shapeRect` 读取同步缓存的目标形状尺寸 `lastShape`，稳态下禁用 `.mouseMoved`，消除 120Hz 热路径开销。
/// - 屏幕参数缓存，只在选择、屏幕变化或唤醒时重新计算。
@MainActor @Observable final class NotchController {
  @ObservationIgnored static var shared: NotchController?
  private(set) var expanded = false
  var pinned = false
  var notchTab: NotchTab = .focus {
    didSet {
      if oldValue != notchTab {
        measuredListHeight = nil
        contentChanged(force: true)
      }
    }
  }
  private(set) var contentVisible = false
  private(set) var listMounted = false

  /// 仅当刘海处于展开、内容可见或收起过渡动画尚未落定前保持列表卡片子树挂载，稳态收起时静默冻结消除后台排版风暴。
  var isListActive: Bool { expanded || contentVisible || listMounted }

  @ObservationIgnored private let panel: NSPanel
  @ObservationIgnored private let store: AppStore
  @ObservationIgnored private var container: NotchContainerView!
  @ObservationIgnored private var collapseTask: Task<Void, Never>?
  @ObservationIgnored private var hoverTask: Task<Void, Never>?
  @ObservationIgnored private var shrinkTask: Task<Void, Never>?
  @ObservationIgnored private var screenObserver: NSObjectProtocol?
  @ObservationIgnored private var wakeObserver: NSObjectProtocol?
  @ObservationIgnored private var isShutDown = false
  /// 面板外框（窗口）尺寸：动画开始前放大到收起与展开的外包络，动画结束后再收缩。
  @ObservationIgnored private var envelope: CGSize = .zero
  /// 最近一次设定的目标形状尺寸（同步供 120Hz `hitTest` / `mouseMoved` 直接零成本读取）。
  @ObservationIgnored private var lastShape: CGSize = .zero
  @ObservationIgnored private var shapeUpdatePending = false
  @ObservationIgnored private var lastObservedRowSignature: (mails: Int, wxThreads: Int, todos: Int) = (-1, -1, -1)

  static let animationDuration = 0.32
  static let bounce = 0.14
  var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

  var arrangingPlaceholders = false {
    didSet {
      if oldValue != arrangingPlaceholders {
        layout()
        MenuPlaceholders.shared.setArranging(arrangingPlaceholders)
      }
    }
  }

  private func currentPanelFrame(_ size: CGSize) -> CGRect {
    let offset = arrangingPlaceholders ? max(metrics.menuBarHeight, metrics.barHeight) + 4 : 0
    return metrics.panelFrame(size: size).offsetBy(dx: 0, dy: -offset)
  }

  private(set) var availableScreens: [NotchScreen]
  private(set) var currentScreen: NotchScreen?
  private(set) var metrics: NotchScreenMetrics
  var notchWidth: CGFloat { metrics.notchWidth }
  var barHeight: CGFloat { metrics.barHeight }
  var compactTodoCount: Int? {
    store.remindersStore.showTodoInCompactNotch ? store.remindersStore.watchedIncompleteCount : nil
  }
  var compactTodayTodoCount: Int? {
    store.remindersStore.showTodoInCompactNotch ? store.remindersStore.watchedTodayCount : nil
  }
  var barLayout: NotchBarLayout {
    NotchBarLayout(
      centerWidth: metrics.hasNotch ? notchWidth : 50,
      screenWidth: metrics.frame.width,
      hasNotch: metrics.hasNotch,
      preferredCompactWidth: store.preferences.notchCompactWidth,
      preferredExpandedWidth: store.preferences.notchExpandedWidth,
      active: store.activity.phase.isActive,
      count: store.totalNotchFocusCount,
      hasIssue: store.upstreamHealth.hasIssue,
      todoCount: compactTodoCount,
      todayTodoCount: compactTodayTodoCount,
      hasMirror: WindowMirrorManager.shared.activeSessionCount > 0
    )
  }
  var minimumCompactWidth: CGFloat { barLayout.minimumCompactWidth }
  var barWidth: CGFloat { barLayout.barWidth(expanded: expanded) }

  /// 展开面板固定区：剪报标题、状态条、战术分页栏、底栏。
  static let headerHeight: CGFloat = 64
  static let statusHeight: CGFloat = 46
  static let tabsHeight: CGFloat = 38
  static let footerHeight: CGFloat = 38

  var compactWidth: CGFloat { barLayout.compactWidth }
  var expandedWidth: CGFloat { barLayout.expandedWidth }

  /// 列表实测高度（展开某群后会变高）；尚未测量时按行数估算。
  @ObservationIgnored private(set) var measuredListHeight: CGFloat?
  /// 上游告警区实测高度；无断连时清零为 0。
  @ObservationIgnored private(set) var upstreamHeight: CGFloat = 0
  /// 活跃投屏小窗快捷条实测高度；无小窗时清零为 0。
  @ObservationIgnored private(set) var mirrorStripHeight: CGFloat = 0

  private var activeUpstreamHeight: CGFloat {
    guard store.upstreamHealth.hasIssue else { return 0 }
    if upstreamHeight > 0 { return upstreamHeight }
    // 首次展开尚无测量值时给出合理保守预估，随后由 GeometryReader 精确校准。
    return min(240, CGFloat(max(1, store.upstreamHealth.activeIssues.count)) * 96 + 88)
  }

  private var activeMirrorStripHeight: CGFloat {
    let activeCount = WindowMirrorManager.shared.activeSessionCount
    guard activeCount > 0 else { return 0 }
    if mirrorStripHeight > 0 { return mirrorStripHeight }
    return 72
  }

  var maxListHeight: CGFloat {
    max(
      120,
      metrics.visibleHeight - 20 - barHeight - Self.headerHeight - Self.statusHeight - Self.tabsHeight
        - activeUpstreamHeight - activeMirrorStripHeight - Self.footerHeight
    )
  }

  /// 标题区 + 状态条 +（可选上游告警区）+（可选投屏小窗条）+ 标签栏 + 列表内容 + 底栏。
  var expandedHeight: CGFloat {
    let rows: Int
    let estimate: CGFloat
    switch notchTab {
    case .focus:
      let mailRows = store.mailStore.notchMails.count
      let wxRows = store.pendingAttention.threads.count
      rows = mailRows + wxRows
      estimate = CGFloat(mailRows) * 194 + CGFloat(wxRows) * 112 + 24
    case .todos:
      let todoRows = store.remindersStore.authState.isAuthorized
        ? store.remindersStore.watchedIncompleteCount
        : 0
      rows = todoRows
      estimate = CGFloat(todoRows) * 66 + 64
    }
    let upstream = activeUpstreamHeight
    let mirror = activeMirrorStripHeight
    let fixedChrome = barHeight + Self.headerHeight + Self.statusHeight + Self.tabsHeight + upstream + mirror + Self.footerHeight
    let available = max(90, metrics.visibleHeight - 20 - fixedChrome)
    // 测量值至少保留一行高度，避免列表被压成 0 后再也测不到真实内容。
    let content: CGFloat = rows == 0
      ? min(156, available)
      : min(min(maxListHeight, available), max(90, measuredListHeight ?? estimate))
    return min(fixedChrome + content, metrics.visibleHeight - 20)
  }

  func listMeasured(_ height: CGFloat) {
    guard height > 1 else { return }
    guard abs((measuredListHeight ?? -100) - height) > 1 else { return }
    measuredListHeight = height
    contentChanged()
  }

  func upstreamMeasured(_ height: CGFloat) {
    let clamped = store.upstreamHealth.hasIssue ? max(0, height) : 0
    guard abs(upstreamHeight - clamped) > 1 else { return }
    upstreamHeight = clamped
    contentChanged()
  }

  func mirrorStripMeasured(_ height: CGFloat) {
    let clamped = WindowMirrorManager.shared.activeSessionCount > 0 ? max(0, height) : 0
    guard abs(mirrorStripHeight - clamped) > 1 else { return }
    mirrorStripHeight = clamped
    contentChanged()
  }

  var shapeSize: CGSize {
    expanded ? CGSize(width: expandedWidth, height: expandedHeight) : CGSize(width: compactWidth, height: barHeight)
  }

  var shapeRadius: CGFloat { expanded ? 22 : 14 }

  init(store: AppStore) {
    self.store = store
    let screens = NotchScreen.connected()
    let selected = NotchScreen.resolve(preferredID: store.preferences.notchDisplayID, screens: screens)
    availableScreens = screens
    currentScreen = selected
    metrics = selected?.metrics ?? .unavailable
    panel = NSPanel(
      contentRect: .zero,
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    panel.title = "群岛 · 刘海"
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.hidesOnDeactivate = false
    panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    panel.isMovable = false
    panel.isReleasedWhenClosed = false

    let bar = NSHostingView(rootView: NotchBar(controller: self).environment(store))
    let content = NSHostingView(rootView: NotchExpandedContent(controller: self).environment(store))
    bar.sizingOptions = []
    bar.safeAreaRegions = []
    bar.wantsLayer = true
    bar.layer?.backgroundColor = .clear
    bar.appearance = NSAppearance(named: .darkAqua)

    content.sizingOptions = []
    content.safeAreaRegions = []
    content.wantsLayer = true
    content.layer?.backgroundColor = .clear
    content.appearance = NSAppearance(named: .darkAqua)

    container = NotchContainerView(bar: bar, content: content)
    container.onEnter = { [weak self] in
      guard let self, self.store.preferences.hover else { return }
      self.collapseTask?.cancel()
      self.hoverTask?.cancel()
      self.hoverTask = Task {
        try? await Task.sleep(nanoseconds: 120_000_000)
        guard !Task.isCancelled else { return }
        self.expand()
      }
    }
    container.onExit = { [weak self] in
      self?.hoverTask?.cancel()
      self?.scheduleCollapse()
    }
    container.shapeRect = { [weak self] bounds in
      guard let self else { return bounds }
      // 直接读取同步维护的 lastShape，杜绝在 120Hz 鼠标事件路径重算 CoreText 字体与过滤列表。
      let size = (self.lastShape.width > 0 && self.lastShape.height > 0) ? self.lastShape : self.shapeSize
      return NSRect(x: bounds.midX - size.width / 2, y: bounds.maxY - size.height, width: size.width, height: size.height)
    }
    panel.contentView = container

    screenObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.screenChanged()
      }
    }
    // 唤醒仅负责刷新屏幕几何；业务流恢复统一收口于 AppDelegate，UI 控制器不越权重启 Store。
    wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.screenChanged()
      }
    }

    layout()
    if currentScreen != nil { panel.orderFrontRegardless() }
    Self.shared = self
    store.onAttention = { [weak self] in self?.flash() }
    observeSizes()
    observeDisplay()
  }

  deinit {
    if let screenObserver {
      NotificationCenter.default.removeObserver(screenObserver)
    }
    if let wakeObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
    }
  }

  func orderFrontIfAvailable() {
    guard !isShutDown, currentScreen != nil else { return }
    panel.orderFrontRegardless()
    layout()
  }

  func shutdown() {
    guard !isShutDown else { return }
    isShutDown = true
    collapseTask?.cancel()
    collapseTask = nil
    hoverTask?.cancel()
    hoverTask = nil
    shrinkTask?.cancel()
    shrinkTask = nil
    if let screenObserver {
      NotificationCenter.default.removeObserver(screenObserver)
      self.screenObserver = nil
    }
    if let wakeObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
      self.wakeObserver = nil
    }
    panel.orderOut(nil)
    if Self.shared === self {
      Self.shared = nil
    }
  }

  /// 宽度设置、行数与上游断连状态变化时调整形状；用 Observation 跟踪，不依赖某个视图是否在显示。
  private func observeSizes() {
    guard !isShutDown else { return }
    let width = withObservationTracking {
      let layout = barLayout
      _ = expanded
      _ = notchTab
      let wxThreads = store.pendingAttention.threads.count
      let mails = store.mailStore.notchMails.count
      let todos = store.remindersStore.watchedIncompleteCount
      _ = store.remindersStore.watchedTodayCount
      _ = store.remindersStore.showTodoInCompactNotch
      _ = store.remindersStore.authState
      _ = store.upstreamHealth.hasIssue
      _ = store.upstreamHealth.compactLabel
      _ = WindowMirrorManager.shared.sessions.count
      let sig = (mails, wxThreads, todos)
      if sig != lastObservedRowSignature {
        lastObservedRowSignature = sig
        if !expanded {
          // 收起态下条目数变动后失效旧列表高度，下次展开重新按新内容测量。
          measuredListHeight = nil
        }
      }
      return layout.idleWidth
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self, !self.isShutDown else { return }
        if !self.store.upstreamHealth.hasIssue {
          self.upstreamHeight = 0
        }
        if WindowMirrorManager.shared.activeSessionCount == 0 {
          self.mirrorStripHeight = 0
        }
        self.contentChanged(force: true)
        self.observeSizes()
      }
    }
    syncPlaceholderTarget(notchWidth: width)
  }

  private func syncPlaceholderTarget(notchWidth: CGFloat? = nil) {
    guard currentScreen != nil else {
      MenuPlaceholders.shared.updateTarget(nil)
      return
    }
    // 默认锚定常态收起宽度 idleWidth，避免 AI 摘要短时活跃变宽导致菜单栏图标反复横跳。
    MenuPlaceholders.shared.updateTarget(NotchPlaceholderTarget(
      displayID: metrics.displayID,
      screenFrame: metrics.frame,
      hasNotch: metrics.hasNotch,
      notchWidth: notchWidth ?? barLayout.idleWidth
    ))
  }

  private func observeDisplay() {
    guard !isShutDown else { return }
    let previous = store.preferences.notchDisplayID
    withObservationTracking {
      _ = store.preferences.notchDisplayID
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self, !self.isShutDown else { return }
        if self.store.preferences.notchDisplayID != previous { self.screenChanged() }
        self.observeDisplay()
      }
    }
  }

  private func screenChanged() {
    guard !isShutDown else { return }
    let screens = NotchScreen.connected()
    if screens != availableScreens { availableScreens = screens }
    let selected = NotchScreen.resolve(preferredID: store.preferences.notchDisplayID, screens: screens)
    let changed = selected != currentScreen
    currentScreen = selected
    guard let selected else {
      hoverTask?.cancel()
      collapseTask?.cancel()
      panel.orderOut(nil)
      syncPlaceholderTarget()
      return
    }
    if changed {
      hoverTask?.cancel()
      collapseTask?.cancel()
    }
    if selected.metrics != metrics { metrics = selected.metrics }
    layout()
    syncPlaceholderTarget()
    panel.orderFrontRegardless()
    if changed, expanded, !pinned, !mouseInside { scheduleCollapse() }
  }

  /// 立即把窗口、宿主与遮罩设置为当前状态，无动画。
  func layout() {
    shrinkTask?.cancel()
    if !expanded { listMounted = false }
    let size = shapeSize
    lastShape = size
    setEnvelope(size)
    container.setShape(size: size, radius: shapeRadius, animated: false)
  }

  private func setEnvelope(_ size: CGSize) {
    envelope = size
    container.tracksMouseMovement = (size != lastShape)
    let frame = currentPanelFrame(size)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if panel.frame != frame { panel.setFrame(frame, display: false) }
    container.place(
      barSize: CGSize(width: barWidth, height: barHeight),
      contentSize: CGSize(width: expandedWidth, height: max(0, expandedHeight - barHeight))
    )
    CATransaction.commit()
  }

  /// 外框先放大到外包络，再在渲染服务器上做形状动画；收缩在动画结束后进行。
  private func animateShape() {
    let target = shapeSize
    guard !reduceMotion else {
      layout()
      return
    }
    lastShape = target
    shrinkTask?.cancel()
    setEnvelope(CGSize(width: max(envelope.width, target.width), height: max(envelope.height, target.height)))
    let settle = container.setShape(size: target, radius: shapeRadius, animated: true)
    PerfProbe.notchAnimation(expanded ? "展开" : "收起", duration: settle)
    shrinkTask = Task {
      try? await Task.sleep(nanoseconds: UInt64(settle * 1_000_000_000))
      guard !Task.isCancelled else { return }
      if !self.expanded {
        self.listMounted = false
      }
      let settled = self.shapeSize
      self.lastShape = settled
      self.setEnvelope(settled)
    }
  }

  func expand(pin: Bool = false) {
    collapseTask?.cancel()
    if pin { pinned = true }
    guard !expanded else { return }
    listMounted = true
    expanded = true
    contentVisible = true
    // 激活列表子树后立即排版一次，以便首帧即拿到准确测量高度，避免弹簧中途二次跳变。
    let prelimTarget = shapeSize
    lastShape = prelimTarget
    setEnvelope(CGSize(width: max(envelope.width, prelimTarget.width), height: max(envelope.height, prelimTarget.height)))
    container.layoutContentImmediately()
    animateShape()
    container.setContentVisible(true, animated: !reduceMotion, delay: reduceMotion ? 0 : 0.12)
  }

  func toggle() {
    if pinned { collapse() } else { expand(pin: true) }
  }

  func togglePin() {
    pinned.toggle()
    if pinned {
      collapseTask?.cancel()
    } else if !mouseInside {
      scheduleCollapse()
    }
  }

  private var mouseInside: Bool {
    let size = (lastShape.width > 0 && lastShape.height > 0) ? lastShape : shapeSize
    return currentPanelFrame(size).contains(NSEvent.mouseLocation)
  }

  func collapse() {
    collapseTask?.cancel()
    hoverTask?.cancel()
    pinned = false
    guard expanded else { return }
    contentVisible = false
    container.setContentVisible(false, animated: !reduceMotion, delay: 0)
    expanded = false
    animateShape()
  }

  func scheduleCollapse() {
    guard !pinned, !WindowMirrorManager.shared.isPickerOpen else { return }
    collapseTask?.cancel()
    collapseTask = Task {
      try? await Task.sleep(nanoseconds: 350_000_000)
      guard !Task.isCancelled, !pinned, !WindowMirrorManager.shared.isPickerOpen, !mouseInside else { return }
      collapse()
    }
  }

  func flash() {
    guard !store.isQuiet else { return }
    // 固定阅读或鼠标正在刘海内操作待办时，不抢夺用户当前所在的标签页上下文。
    if !pinned && !mouseInside && notchTab != .focus {
      notchTab = .focus
    }
    expand()
    collapseTask?.cancel()
    collapseTask = Task {
      try? await Task.sleep(nanoseconds: 6_000_000_000)
      guard !Task.isCancelled, !pinned, !WindowMirrorManager.shared.isPickerOpen, !mouseInside else { return }
      collapse()
    }
  }

  /// 行数、宽度或列表高度变化时平滑调整形状。
  func contentChanged(force: Bool = false) {
    guard expanded || force else { return }
    guard !shapeUpdatePending else { return }
    shapeUpdatePending = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
      guard let self, !self.isShutDown else { return }
      self.shapeUpdatePending = false
      let nextTarget = self.shapeSize
      guard nextTarget != self.lastShape else {
        // 展开态下若收起宽度或计数改变，外遮罩不变但需同步工具条宿主尺寸。
        if self.expanded {
          self.setEnvelope(self.envelope)
        }
        return
      }
      self.animateShape()
    }
  }
}
