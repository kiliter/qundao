import AppKit
import Observation
import QundaoCore
import QuartzCore
import SwiftUI

enum NotchTab: Equatable {
  case focus
  case todos
  case pulse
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
        pulse.setTopActive(expanded && notchTab == .pulse)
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
  @ObservationIgnored let pulse = SystemPulseStore()
  @ObservationIgnored private var container: NotchContainerView!
  @ObservationIgnored private var collapseTask: Task<Void, Never>?
  @ObservationIgnored private var hoverTask: Task<Void, Never>?
  @ObservationIgnored private var shrinkTask: Task<Void, Never>?
  @ObservationIgnored private var overflowRestoreTask: Task<Void, Never>?
  @ObservationIgnored private var screenObserver: NSObjectProtocol?
  @ObservationIgnored private var wakeObserver: NSObjectProtocol?
  @ObservationIgnored private var statusWindowMoveObserver: NSObjectProtocol?
  @ObservationIgnored private var statusWindowScreenObserver: NSObjectProtocol?
  @ObservationIgnored private var overflowProbeItem: NSStatusItem?
  @ObservationIgnored private var isShutDown = false
  /// 物理刘海屏上系统菜单栏溢出图标组（`«` -> `»`）是否已展开至物理刘海左侧；展开时自动将收起态刘海下移避让。
  private(set) var menuBarOverflowExpanded = false
  /// 面板外框（窗口）当前屏幕坐标镜像；动画开始前放大到起点与终点的并集外包络，动画结束后再收缩。
  @ObservationIgnored private var currentPanelScreenRect: CGRect = .zero
  /// 最近一次设定的目标实心遮罩屏幕矩形（同步供 120Hz `hitTest` / `mouseMoved` 直接零成本读取）。
  @ObservationIgnored private var activeShapeScreenRect: CGRect = .zero
  @ObservationIgnored private var compactTargetScreenRect: CGRect = .zero
  @ObservationIgnored private var expandedTargetScreenRect: CGRect = .zero
  @ObservationIgnored private var physicalNotchScreenRect: CGRect? = nil
  @ObservationIgnored private var hoverBridgeEnabled = false
  @ObservationIgnored private var shapeUpdatePending = false
  @ObservationIgnored private var lastObservedRowSignature: (pulseAlerts: Int, mails: Int, wxThreads: Int, todos: Int, todayTodos: Int) = (-1, -1, -1, -1, -1)

  static let animationDuration = 0.32
  static let bounce = 0.14
  /// 物理刘海屏展开面板下移至菜单栏下方时的顶部圆角留白。
  static let detachedTopPadding: CGFloat = 8
  var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

  var arrangingPlaceholders = false {
    didSet {
      if oldValue != arrangingPlaceholders {
        layout()
        MenuPlaceholders.shared.setArranging(arrangingPlaceholders)
      }
    }
  }

  private var compactVerticalOffset: CGFloat {
    if metrics.hasNotch {
      guard menuBarOverflowExpanded || arrangingPlaceholders else { return 0 }
      return max(metrics.menuBarHeight, metrics.barHeight) + 4
    }
    return arrangingPlaceholders ? max(metrics.menuBarHeight, metrics.barHeight) + 4 : 0
  }

  private var expandedVerticalOffset: CGFloat {
    (!metrics.hasNotch && arrangingPlaceholders) ? max(metrics.menuBarHeight, metrics.barHeight) + 4 : 0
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
    let detachedCompact = metrics.hasNotch && (menuBarOverflowExpanded || arrangingPlaceholders)
    return NotchBarLayout(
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
      hasMirror: WindowMirrorManager.shared.activeSessionCount > 0,
      style: metrics.hasNotch ? .leftOfPhysicalNotch : .centered,
      physicalNotchLeftX: metrics.physicalNotchLeftX,
      trailingJoinOverlap: (metrics.hasNotch && !detachedCompact) ? NotchScreenMetrics.physicalNotchJoinOverlap : 0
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

  private var expandedTopChrome: CGFloat {
    metrics.hasNotch ? Self.detachedTopPadding : barHeight
  }

  private var expandedTopDropAllowance: CGFloat {
    metrics.hasNotch ? metrics.expandedTopDrop : 0
  }

  var maxListHeight: CGFloat {
    max(
      120,
      metrics.visibleHeight - 20 - expandedTopDropAllowance - expandedTopChrome
        - Self.headerHeight - Self.statusHeight - Self.tabsHeight
        - activeUpstreamHeight - activeMirrorStripHeight - Self.footerHeight
    )
  }

  /// 标题区 + 状态条 +（可选上游告警区）+（可选投屏小窗条）+ 标签栏 + 列表内容 + 底栏。
  var expandedHeight: CGFloat {
    let rows: Int
    let estimate: CGFloat
    switch notchTab {
    case .focus:
      let pulseRows = store.pulseAlertStore.notchAlerts.count
      let mailRows = store.mailStore.notchMails.count
      let wxRows = store.pendingAttention.threads.count
      rows = pulseRows + mailRows + wxRows
      estimate = CGFloat(pulseRows) * 192 + CGFloat(mailRows) * 194 + CGFloat(wxRows) * 112 + 24
    case .todos:
      let todoRows = store.remindersStore.authState.isAuthorized
        ? store.remindersStore.watchedIncompleteCount
        : 0
      rows = todoRows
      estimate = CGFloat(todoRows) * 66 + 84
    case .pulse:
      rows = 1
      estimate = 430
    }
    let upstream = activeUpstreamHeight
    let mirror = activeMirrorStripHeight
    let fixedChrome = expandedTopChrome + Self.headerHeight + Self.statusHeight + Self.tabsHeight + upstream + mirror + Self.footerHeight
    let maxAllowed = max(220, metrics.visibleHeight - 20 - expandedTopDropAllowance)
    let available = max(90, maxAllowed - fixedChrome)
    // 测量值至少保留一行高度，避免列表被压成 0 后再也测不到真实内容。
    let content: CGFloat = rows == 0
      ? min(156, available)
      : min(min(maxListHeight, available), max(90, measuredListHeight ?? estimate))
    return min(fixedChrome + content, maxAllowed)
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

  var shapeRadii: NotchCornerRadii {
    if metrics.hasNotch {
      if expanded { return .uniform(22) }
      if menuBarOverflowExpanded || arrangingPlaceholders { return .uniform(14) }
      return .bottomLeftOnly(14)
    }
    return expanded ? .bottomOnly(22) : .bottomOnly(14)
  }

  private func computeTargetRects() -> (
    compact: CGRect,
    expanded: CGRect,
    physicalNotch: CGRect?,
    active: CGRect,
    steadyEnvelope: CGRect
  ) {
    let layout = barLayout
    let detachedCompact = metrics.hasNotch && (menuBarOverflowExpanded || arrangingPlaceholders)
    let compactRect = metrics.compactScreenFrame(
      width: layout.compactWidth,
      verticalOffset: compactVerticalOffset,
      detachedFromNotch: detachedCompact
    )
    let expandedRect = metrics.expandedScreenFrame(
      size: CGSize(width: layout.expandedWidth, height: expandedHeight),
      verticalOffset: expandedVerticalOffset
    )
    let hardwareNotch = metrics.physicalNotchHardwareScreenFrame
    let activeRect = expanded ? expandedRect : compactRect
    // 物理刘海屏包含物理摄像头刘海热区（支持鼠标浮到物理刘海里直接展开），并在展开下移期间保留过桥热区不断触。
    var steadyEnvelope = (metrics.hasNotch && expanded) ? compactRect.union(expandedRect) : activeRect
    if let hardwareNotch {
      steadyEnvelope = steadyEnvelope.union(hardwareNotch)
    }
    return (compactRect, expandedRect, hardwareNotch, activeRect, steadyEnvelope)
  }

  private static func localRect(for screenRect: CGRect, in panelRect: CGRect) -> NSRect {
    NSRect(
      x: screenRect.minX - panelRect.minX,
      y: screenRect.minY - panelRect.minY,
      width: screenRect.width,
      height: screenRect.height
    )
  }

  private static func flippedRect(for screenRect: CGRect, in panelRect: CGRect) -> CGRect {
    CGRect(
      x: screenRect.minX - panelRect.minX,
      y: panelRect.maxY - screenRect.maxY,
      width: screenRect.width,
      height: screenRect.height
    )
  }

  private static func hoverBridgeScreenRect(compact: CGRect, expanded: CGRect, physicalNotch: CGRect?) -> CGRect {
    var minX = min(compact.minX, expanded.minX)
    var maxX = max(compact.maxX, min(expanded.maxX, expanded.minX + 140))
    if let physicalNotch {
      minX = min(minX, physicalNotch.minX)
      maxX = max(maxX, physicalNotch.maxX)
    }
    let topBottomY = physicalNotch?.minY ?? compact.minY
    let lowY = min(topBottomY, expanded.maxY) - 2
    let highY = max(topBottomY, expanded.maxY) + 2
    return CGRect(x: minX, y: lowY, width: max(0, maxX - minX), height: max(0, highY - lowY))
  }

  private func isScreenPointInsideHit(_ screenPoint: NSPoint) -> Bool {
    if activeShapeScreenRect.contains(screenPoint) {
      return true
    }
    if let physicalNotchScreenRect, physicalNotchScreenRect.contains(screenPoint) {
      return true
    }
    return false
  }

  private func isScreenPointInsideHover(_ screenPoint: NSPoint) -> Bool {
    if activeShapeScreenRect.contains(screenPoint) {
      return true
    }
    if let physicalNotchScreenRect, physicalNotchScreenRect.contains(screenPoint) {
      return true
    }
    if hoverBridgeEnabled {
      if compactTargetScreenRect.contains(screenPoint) {
        return true
      }
      if Self.hoverBridgeScreenRect(
        compact: compactTargetScreenRect,
        expanded: expandedTargetScreenRect,
        physicalNotch: physicalNotchScreenRect
      ).contains(screenPoint) {
        return true
      }
    }
    return false
  }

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
    container.onBackgroundZoneClick = { [weak self] in
      guard let self else { return }
      // 仅在点击物理黑刘海挖孔区域（而非展开内容面板的空白背景）时切换展开/固定，避免误收起展开面板。
      if let hw = self.physicalNotchScreenRect, hw.contains(NSEvent.mouseLocation) {
        self.toggle()
      }
    }
    container.hitShapeRect = { [weak self] bounds in
      guard let self else { return bounds }
      guard self.currentPanelScreenRect.width > 0, self.activeShapeScreenRect.width > 0 else { return bounds }
      return Self.localRect(for: self.activeShapeScreenRect, in: self.currentPanelScreenRect)
    }
    container.isHitPointInside = { [weak self] localPoint, bounds in
      guard let self else { return bounds.contains(localPoint) }
      guard self.currentPanelScreenRect.width > 0, self.activeShapeScreenRect.width > 0 else {
        return bounds.contains(localPoint)
      }
      let screenPoint = NSPoint(
        x: self.currentPanelScreenRect.minX + localPoint.x,
        y: self.currentPanelScreenRect.minY + localPoint.y
      )
      return self.isScreenPointInsideHit(screenPoint)
    }
    container.isHoverPointInside = { [weak self] localPoint, bounds in
      guard let self else { return bounds.contains(localPoint) }
      guard self.currentPanelScreenRect.width > 0, self.activeShapeScreenRect.width > 0 else {
        return bounds.contains(localPoint)
      }
      let screenPoint = NSPoint(
        x: self.currentPanelScreenRect.minX + localPoint.x,
        y: self.currentPanelScreenRect.minY + localPoint.y
      )
      return self.isScreenPointInsideHover(screenPoint)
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
    observePulseInterface()
    startObservingMenuBarOverflow()
  }

  deinit {
    if let screenObserver {
      NotificationCenter.default.removeObserver(screenObserver)
    }
    if let wakeObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
    }
    if let statusWindowMoveObserver {
      NotificationCenter.default.removeObserver(statusWindowMoveObserver)
    }
    if let statusWindowScreenObserver {
      NotificationCenter.default.removeObserver(statusWindowScreenObserver)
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
    pulse.stop()
    collapseTask?.cancel()
    collapseTask = nil
    hoverTask?.cancel()
    hoverTask = nil
    shrinkTask?.cancel()
    shrinkTask = nil
    overflowRestoreTask?.cancel()
    overflowRestoreTask = nil
    if let screenObserver {
      NotificationCenter.default.removeObserver(screenObserver)
      self.screenObserver = nil
    }
    if let wakeObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
      self.wakeObserver = nil
    }
    if let statusWindowMoveObserver {
      NotificationCenter.default.removeObserver(statusWindowMoveObserver)
      self.statusWindowMoveObserver = nil
    }
    if let statusWindowScreenObserver {
      NotificationCenter.default.removeObserver(statusWindowScreenObserver)
      self.statusWindowScreenObserver = nil
    }
    removeOverflowProbe()
    NotchQuickTodoComposerManager.shared.close()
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
      _ = menuBarOverflowExpanded
      _ = notchTab
      let wxThreads = store.pendingAttention.threads.count
      let mails = store.mailStore.notchMails.count
      let pulseAlerts = store.pulseAlertStore.notchAlerts.count
      let todos = store.remindersStore.watchedIncompleteCount
      let todayTodos = store.remindersStore.watchedTodayCount
      _ = store.remindersStore.showTodoInCompactNotch
      _ = store.remindersStore.authState
      _ = store.upstreamHealth.hasIssue
      _ = store.upstreamHealth.compactLabel
      _ = WindowMirrorManager.shared.sessions.count
      let sig = (pulseAlerts, mails, wxThreads, todos, todayTodos)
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
      notchWidth: notchWidth ?? barLayout.idleWidth,
      physicalNotchRightX: metrics.physicalNotchRightX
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

  private func observePulseInterface() {
    guard !isShutDown else { return }
    let previous = store.preferences.pulseNetworkInterface
    withObservationTracking {
      _ = store.preferences.pulseNetworkInterface
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self, !self.isShutDown else { return }
        let current = self.store.preferences.pulseNetworkInterface
        if current != previous {
          self.pulse.setNetworkInterface(current)
        }
        self.observePulseInterface()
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
    evaluateMenuBarOverflow(animated: false)
    layout()
    syncPlaceholderTarget()
    panel.orderFrontRegardless()
    if changed, expanded, !pinned, !mouseInside { scheduleCollapse() }
  }

  // MARK: - 系统菜单栏溢出展开（« -> »）零轮询检测

  private static func isAppStatusBarWindow(_ window: NSWindow, excluding notchPanel: NSPanel) -> Bool {
    guard window !== notchPanel else { return false }
    if window.level == .statusBar { return true }
    return NSStringFromClass(type(of: window)).contains("StatusBarWindow")
  }

  private func startObservingMenuBarOverflow() {
    let handler: @Sendable (Notification) -> Void = { [weak self] notification in
      let obj = notification.object as AnyObject?
      Task { @MainActor [weak self] in
        guard let self, !self.isShutDown, self.metrics.hasNotch else { return }
        guard let window = obj as? NSWindow, Self.isAppStatusBarWindow(window, excluding: self.panel) else {
          return
        }
        self.evaluateMenuBarOverflow(animated: true)
      }
    }
    statusWindowMoveObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.didMoveNotification,
      object: nil,
      queue: .main,
      using: handler
    )
    statusWindowScreenObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.didChangeScreenNotification,
      object: nil,
      queue: .main,
      using: handler
    )
    // SwiftUI MenuBarExtra 在首帧之后异步完成 NSStatusBarWindow 挂载，延迟校准一次初始溢出状态与按需探针。
    Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 280_000_000)
      guard let self, !self.isShutDown else { return }
      self.evaluateMenuBarOverflow(animated: false)
    }
  }

  private func ensureOverflowProbeIfNeeded(statusWindows: [NSWindow], currentlyExpanded: Bool) {
    guard metrics.hasNotch else {
      removeOverflowProbe()
      return
    }
    // 溢出已展开期间保持现有探针集合稳定，不在展开态中途增删状态项以免引起系统菜单栏二次重排。
    guard !currentlyExpanded else {
      overflowProbeItem?.button?.window?.ignoresMouseEvents = true
      return
    }
    let probeWindow = overflowProbeItem?.button?.window
    let primaryWindows = statusWindows.filter { $0 !== probeWindow && $0.frame.width > 0 }
    guard !primaryWindows.isEmpty else { return }

    let menuBandMinY = metrics.frame.maxY - max(68, metrics.barHeight + 36)
    let rightEdgeX = metrics.physicalNotchRightX ?? (metrics.frame.midX + metrics.notchWidth / 2)

    // macOS 27 会为单个状态项同时维护若干位于 (0, -33) 的副窗口；
    // 只要没有任何主状态项窗口显示在物理刘海右侧常驻区，就说明群岛自带的 MenuBarExtra 本身已处于溢出折叠组，
    // 单靠自带图标窗口即可 0 额外占用感知 « 展开，无需挂载额外探针。
    let isPrimaryOnRightResidentBar = primaryWindows.contains { win in
      let f = win.frame
      return f.maxY > menuBandMinY && metrics.frame.intersects(f) && f.minX >= rightEdgeX - 4
    }
    if !isPrimaryOnRightResidentBar {
      removeOverflowProbe()
      return
    }
    if overflowProbeItem == nil {
      let item = NSStatusBar.system.statusItem(withLength: 24)
      item.button?.image = nil
      item.button?.title = ""
      item.button?.isEnabled = false
      item.button?.window?.ignoresMouseEvents = true
      overflowProbeItem = item
    } else {
      overflowProbeItem?.button?.window?.ignoresMouseEvents = true
    }
  }

  private func removeOverflowProbe() {
    if let item = overflowProbeItem {
      overflowProbeItem = nil
      NSStatusBar.system.removeStatusItem(item)
    }
  }

  private func evaluateMenuBarOverflow(animated: Bool) {
    guard metrics.hasNotch else {
      overflowRestoreTask?.cancel()
      overflowRestoreTask = nil
      removeOverflowProbe()
      if menuBarOverflowExpanded {
        menuBarOverflowExpanded = false
        if animated { animateShape() } else { layout() }
      }
      return
    }

    let statusWindows = NSApp.windows.filter { Self.isAppStatusBarWindow($0, excluding: panel) }
    let nowExpanded = statusWindows.contains { win in
      metrics.isMenuBarOverflowWindowOnLeft(windowFrame: win.frame)
    }
    ensureOverflowProbeIfNeeded(statusWindows: statusWindows, currentlyExpanded: nowExpanded || menuBarOverflowExpanded)

    if nowExpanded {
      overflowRestoreTask?.cancel()
      overflowRestoreTask = nil
      guard !menuBarOverflowExpanded else { return }
      menuBarOverflowExpanded = true
      if animated { animateShape() } else { layout() }
    } else if menuBarOverflowExpanded {
      guard animated else {
        overflowRestoreTask?.cancel()
        overflowRestoreTask = nil
        menuBarOverflowExpanded = false
        layout()
        return
      }
      // 折叠回弹做 45ms 防抖，过滤系统菜单栏重排瞬间单帧坐标跳变。
      guard overflowRestoreTask == nil else { return }
      overflowRestoreTask = Task { @MainActor [weak self] in
        try? await Task.sleep(nanoseconds: 45_000_000)
        guard let self, !self.isShutDown, !Task.isCancelled else { return }
        self.overflowRestoreTask = nil
        let stillExpanded = NSApp.windows
          .filter { Self.isAppStatusBarWindow($0, excluding: self.panel) }
          .contains { self.metrics.isMenuBarOverflowWindowOnLeft(windowFrame: $0.frame) }
        guard !stillExpanded, self.menuBarOverflowExpanded else { return }
        self.menuBarOverflowExpanded = false
        self.animateShape()
      }
    }
  }

  /// 立即把窗口、宿主与遮罩设置为当前状态，无动画。
  func layout() {
    shrinkTask?.cancel()
    if !expanded { listMounted = false }
    let rects = computeTargetRects()
    compactTargetScreenRect = rects.compact
    expandedTargetScreenRect = rects.expanded
    physicalNotchScreenRect = rects.physicalNotch
    activeShapeScreenRect = rects.active
    hoverBridgeEnabled = metrics.hasNotch && expanded
    applyEnvelope(rects.steadyEnvelope, compactRect: rects.compact, expandedRect: rects.expanded, shiftMask: false)
    container.setBarVisible(!metrics.hasNotch || !expanded, animated: false)
    container.setShape(
      flippedRect: Self.flippedRect(for: rects.active, in: rects.steadyEnvelope),
      radii: shapeRadii,
      animated: false
    )
  }

  /// 判断当前外包络矩形是否完全由实心遮罩与紧邻物理黑刘海无缝填满（无透明镂空角）；全填满时稳态无需监听 120Hz `mouseMoved`。
  private func envelopeNeedsMouseMoveTracking(_ panelRect: CGRect) -> Bool {
    if panelRect == activeShapeScreenRect {
      return false
    }
    if !expanded, !menuBarOverflowExpanded, !arrangingPlaceholders,
       let hw = physicalNotchScreenRect,
       panelRect == activeShapeScreenRect.union(hw),
       abs(activeShapeScreenRect.minY - hw.minY) < 0.5,
       abs(activeShapeScreenRect.height - hw.height) < 0.5,
       activeShapeScreenRect.maxX >= hw.minX
    {
      return false
    }
    return true
  }

  private func applyEnvelope(_ panelRect: CGRect, compactRect: CGRect, expandedRect: CGRect, shiftMask: Bool) {
    let oldPanel = currentPanelScreenRect
    currentPanelScreenRect = panelRect
    container.tracksMouseMovement = envelopeNeedsMouseMoveTracking(panelRect)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if shiftMask, oldPanel.width > 0, oldPanel != panelRect {
      container.shiftExistingMask(
        dx: oldPanel.minX - panelRect.minX,
        dy: panelRect.maxY - oldPanel.maxY
      )
    }
    if panel.frame != panelRect {
      panel.setFrame(panelRect, display: false)
    }
    let barScreenRect: CGRect
    if metrics.hasNotch {
      barScreenRect = compactRect
    } else {
      let currentBarWidth = barWidth
      barScreenRect = CGRect(
        x: activeShapeScreenRect.midX - currentBarWidth / 2,
        y: activeShapeScreenRect.maxY - barHeight,
        width: currentBarWidth,
        height: barHeight
      )
    }
    let topChrome = expandedTopChrome
    let contentHeight = max(0, expandedRect.height - topChrome)
    let contentScreenRect = CGRect(
      x: expandedRect.minX,
      y: expandedRect.minY,
      width: expandedRect.width,
      height: contentHeight
    )
    container.place(
      barFrame: Self.localRect(for: barScreenRect, in: panelRect),
      contentFrame: Self.localRect(for: contentScreenRect, in: panelRect)
    )
    CATransaction.commit()
  }

  /// 外框先放大到包含起点与终点的并集外包络，再在渲染服务器上做形状与位移弹簧动画；收缩在动画结束后进行。
  private func animateShape() {
    guard !reduceMotion else {
      layout()
      return
    }
    let rects = computeTargetRects()
    compactTargetScreenRect = rects.compact
    expandedTargetScreenRect = rects.expanded
    physicalNotchScreenRect = rects.physicalNotch
    activeShapeScreenRect = rects.active
    hoverBridgeEnabled = metrics.hasNotch && expanded
    shrinkTask?.cancel()
    let unionEnvelope = currentPanelScreenRect.width > 0
      ? currentPanelScreenRect.union(rects.steadyEnvelope)
      : rects.steadyEnvelope
    applyEnvelope(unionEnvelope, compactRect: rects.compact, expandedRect: rects.expanded, shiftMask: true)
    let settle = container.setShape(
      flippedRect: Self.flippedRect(for: rects.active, in: unionEnvelope),
      radii: shapeRadii,
      animated: true
    )
    PerfProbe.notchAnimation(expanded ? "展开" : "收起", duration: settle)
    shrinkTask = Task {
      try? await Task.sleep(nanoseconds: UInt64(settle * 1_000_000_000))
      guard !Task.isCancelled else { return }
      if !self.expanded {
        self.listMounted = false
      }
      let settled = self.computeTargetRects()
      self.compactTargetScreenRect = settled.compact
      self.expandedTargetScreenRect = settled.expanded
      self.physicalNotchScreenRect = settled.physicalNotch
      self.activeShapeScreenRect = settled.active
      self.hoverBridgeEnabled = self.metrics.hasNotch && self.expanded
      self.applyEnvelope(settled.steadyEnvelope, compactRect: settled.compact, expandedRect: settled.expanded, shiftMask: false)
      self.container.setShape(
        flippedRect: Self.flippedRect(for: settled.active, in: settled.steadyEnvelope),
        radii: self.shapeRadii,
        animated: false
      )
    }
  }

  func expand(pin: Bool = false) {
    collapseTask?.cancel()
    if pin { pinned = true }
    guard !expanded else { return }
    pulse.start(networkInterface: store.preferences.pulseNetworkInterface)
    pulse.setTopActive(notchTab == .pulse)
    listMounted = true
    expanded = true
    contentVisible = true
    // 激活列表子树后立即排版一次，以便首帧即拿到准确测量高度，避免弹簧中途二次跳变。
    let prelim = computeTargetRects()
    compactTargetScreenRect = prelim.compact
    expandedTargetScreenRect = prelim.expanded
    physicalNotchScreenRect = prelim.physicalNotch
    activeShapeScreenRect = prelim.active
    hoverBridgeEnabled = metrics.hasNotch
    let prelimUnion = currentPanelScreenRect.width > 0
      ? currentPanelScreenRect.union(prelim.steadyEnvelope)
      : prelim.steadyEnvelope
    applyEnvelope(prelimUnion, compactRect: prelim.compact, expandedRect: prelim.expanded, shiftMask: true)
    container.layoutContentImmediately()
    if metrics.hasNotch {
      container.setBarVisible(false, animated: !reduceMotion)
    }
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
    guard activeShapeScreenRect.width > 0 else { return false }
    return isScreenPointInsideHover(NSEvent.mouseLocation)
  }

  func collapse() {
    collapseTask?.cancel()
    hoverTask?.cancel()
    pinned = false
    guard expanded else { return }
    pulse.stop()
    contentVisible = false
    container.setContentVisible(false, animated: !reduceMotion, delay: 0)
    if metrics.hasNotch {
      container.setBarVisible(true, animated: !reduceMotion)
    }
    expanded = false
    animateShape()
  }

  private var hasAuxiliaryPopupOpen: Bool {
    WindowMirrorManager.shared.isPickerOpen || NotchQuickTodoComposerManager.shared.isOpen
  }

  func scheduleCollapse() {
    guard !pinned, !hasAuxiliaryPopupOpen else { return }
    collapseTask?.cancel()
    collapseTask = Task {
      try? await Task.sleep(nanoseconds: 350_000_000)
      guard !Task.isCancelled, !pinned, !hasAuxiliaryPopupOpen, !mouseInside else { return }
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
      guard !Task.isCancelled, !pinned, !hasAuxiliaryPopupOpen, !mouseInside else { return }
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
      let nextRects = self.computeTargetRects()
      guard nextRects.active != self.activeShapeScreenRect else {
        // 展开态下若收起宽度或计数改变，外遮罩不变但需同步工具条宿主尺寸。
        if self.expanded {
          self.compactTargetScreenRect = nextRects.compact
          self.applyEnvelope(self.currentPanelScreenRect, compactRect: nextRects.compact, expandedRect: nextRects.expanded, shiftMask: false)
        }
        return
      }
      self.animateShape()
    }
  }
}
