import AppKit
import Observation
import QundaoCore
import QuartzCore
import SwiftUI

/// 刘海控制器。
///
/// 性能要点：
/// - 黑色形状由 CAShapeLayer 遮罩驱动，使用 CASpringAnimation 在渲染服务器上插值，
///   动画期间主线程不参与逐帧计算，即使主线程短暂繁忙也不掉帧。
/// - 工具条与展开内容是两个独立的 NSHostingView，尺寸在动画期间保持不变，
///   SwiftUI 不会逐帧重新布局；展开内容常驻，展开时不再现场构建视图树。
/// - 内容淡入淡出用图层 alpha 动画，同样不经过 SwiftUI。
/// - 屏幕参数缓存，只在选择、屏幕变化或唤醒时重新计算。
enum NotchTab: Equatable {
  case focus
  case todos
}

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
  @ObservationIgnored private let panel: NSPanel
  @ObservationIgnored private let store: AppStore
  @ObservationIgnored private var container: NotchContainerView!
  @ObservationIgnored private var collapseTask: Task<Void, Never>?
  @ObservationIgnored private var revealTask: Task<Void, Never>?
  @ObservationIgnored private var hoverTask: Task<Void, Never>?
  @ObservationIgnored private var shrinkTask: Task<Void, Never>?
  @ObservationIgnored private var observers: [NSObjectProtocol] = []
  /// 面板外框（窗口）尺寸：动画开始前放大到收起与展开的外包络，动画结束后再收缩。
  @ObservationIgnored private var envelope: CGSize = .zero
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
    NotchBarLayout(centerWidth: metrics.hasNotch ? notchWidth : 50,
                   screenWidth: metrics.frame.width, hasNotch: metrics.hasNotch,
                   preferredCompactWidth: store.preferences.notchCompactWidth,
                   preferredExpandedWidth: store.preferences.notchExpandedWidth,
                   active: store.activity.phase.isActive, count: store.totalNotchFocusCount,
                   hasIssue: store.upstreamHealth.hasIssue,
                   todoCount: compactTodoCount,
                   todayTodoCount: compactTodayTodoCount)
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
  private var activeUpstreamHeight: CGFloat {
    store.upstreamHealth.hasIssue ? upstreamHeight : 0
  }
  var maxListHeight: CGFloat {
    max(120, metrics.visibleHeight - 20 - barHeight - Self.headerHeight - Self.statusHeight - Self.tabsHeight - activeUpstreamHeight - Self.footerHeight)
  }
  /// 标题区 + 状态条 +（可选上游告警区）+ 标签栏 + 列表内容 + 底栏，内容有多少显示多少，只有超过屏幕可用高度才在列表内滚动。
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
        ? store.remindersStore.watchedIncompleteReminders.count
        : 0
      rows = todoRows
      estimate = CGFloat(todoRows) * 66 + 64
    }
    let upstream = activeUpstreamHeight
    let fixedChrome = barHeight + Self.headerHeight + Self.statusHeight + Self.tabsHeight + upstream + Self.footerHeight
    let available = max(90, metrics.visibleHeight - 20 - fixedChrome)
    // 测量值至少保留一行高度，避免列表被压成 0 后再也测不到真实内容。
    let content: CGFloat = rows == 0
      ? min(156, available)
      : min(min(maxListHeight, available), max(90, measuredListHeight ?? estimate))
    return min(fixedChrome + content, metrics.visibleHeight - 20)
  }
  func listMeasured(_ height: CGFloat) {
    // 尚未排版时 preference 会给出默认 0，忽略。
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
      contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
      defer: false)
    panel.title = "群岛 · 刘海"
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.hidesOnDeactivate = false
    panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    panel.isMovable = false
    panel.isReleasedWhenClosed = false
    let bar = NSHostingView(rootView: AnyView(NotchBar(controller: self).environment(store)))
    let content = NSHostingView(rootView: AnyView(NotchExpandedContent(controller: self).environment(store)))
    for host in [bar, content] {
      host.sizingOptions = []
      host.safeAreaRegions = []
      host.wantsLayer = true
      host.layer?.backgroundColor = .clear
      host.appearance = NSAppearance(named: .darkAqua)
    }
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
      let size = self.shapeSize
      return NSRect(x: bounds.midX - size.width / 2, y: bounds.maxY - size.height, width: size.width, height: size.height)
    }
    panel.contentView = container
    observers.append(
      NotificationCenter.default.addObserver(
        forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
      ) { [weak self] _ in Task { @MainActor in self?.screenChanged() } })
    observers.append(
      NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
      ) { [weak self] _ in
        Task { @MainActor in
          guard let self else { return }
          self.screenChanged()
          if self.store.running { self.store.start() }
        }
      })
    layout()
    if currentScreen != nil { panel.orderFrontRegardless() }
    Self.shared = self
    store.onAttention = { [weak self] in self?.flash() }
    observeSizes()
    observeDisplay()
  }

  /// 宽度设置、行数与上游断连状态变化时调整形状；用 Observation 跟踪，不依赖某个视图是否在显示。
  private func observeSizes() {
    let previousTab = notchTab
    let width = withObservationTracking {
      let layout = barLayout
      _ = expanded
      _ = notchTab
      _ = store.pendingAttention.threads.count
      _ = store.mailStore.notchMails.count
      _ = store.mailStore.mailIssue
      _ = store.mailStore.isProbingMail
      _ = store.remindersStore.watchedIncompleteCount
      _ = store.remindersStore.watchedTodayCount
      _ = store.remindersStore.watchedOverdueCount
      _ = store.remindersStore.showTodoInCompactNotch
      _ = store.remindersStore.authState
      _ = store.upstreamHealth.hasIssue
      _ = store.upstreamHealth.compactLabel
      return layout.idleWidth
    } onChange: { [weak self] in
      Task { @MainActor in
        guard let self else { return }
        if !self.store.upstreamHealth.hasIssue {
          self.upstreamHeight = 0
        }
        if self.notchTab != previousTab {
          self.measuredListHeight = nil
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
      notchWidth: notchWidth ?? barLayout.idleWidth))
  }
  private func observeDisplay() {
    let previous = store.preferences.notchDisplayID
    withObservationTracking {
      _ = store.preferences.notchDisplayID
    } onChange: { [weak self] in
      Task { @MainActor in
        guard let self else { return }
        if self.store.preferences.notchDisplayID != previous { self.screenChanged() }
        self.observeDisplay()
      }
    }
  }
  private func screenChanged() {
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
    let size = shapeSize
    setEnvelope(size)
    lastShape = size
    container.setShape(size: size, radius: shapeRadius, animated: false)
  }
  /// 最近一次设定的目标形状尺寸。
  @ObservationIgnored private var lastShape: CGSize = .zero
  private func setEnvelope(_ size: CGSize) {
    envelope = size
    let frame = currentPanelFrame(size)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if panel.frame != frame { panel.setFrame(frame, display: false) }
    container.place(barSize: CGSize(width: barWidth, height: barHeight),
                    contentSize: CGSize(width: expandedWidth, height: max(0, expandedHeight - barHeight)))
    CATransaction.commit()
    container.updateTrackingAreas()
  }
  /// 外框先放大到外包络，再在渲染服务器上做形状动画；收缩在动画结束后进行。
  private func animateShape() {
    let target = shapeSize
    guard !reduceMotion else { layout(); return }
    lastShape = target
    shrinkTask?.cancel()
    setEnvelope(CGSize(width: max(envelope.width, target.width), height: max(envelope.height, target.height)))
    let settle = container.setShape(size: target, radius: shapeRadius, animated: true)
    PerfProbe.notchAnimation(expanded ? "展开" : "收起", duration: settle)
    shrinkTask = Task {
      try? await Task.sleep(nanoseconds: UInt64(settle * 1_000_000_000))
      guard !Task.isCancelled else { return }
      self.setEnvelope(self.shapeSize)
    }
  }
  func expand(pin: Bool = false) {
    collapseTask?.cancel()
    if pin { pinned = true }
    guard !expanded else { return }
    revealTask?.cancel()
    expanded = true
    animateShape()
    container.setContentVisible(true, animated: !reduceMotion, delay: reduceMotion ? 0 : 0.12)
    contentVisible = true
  }
  func toggle() { if pinned { collapse() } else { expand(pin: true) } }
  func togglePin() {
    pinned.toggle()
    if pinned { collapseTask?.cancel() }
    else if !mouseInside { scheduleCollapse() }
  }
  private var mouseInside: Bool {
    let size = shapeSize
    return currentPanelFrame(size).contains(NSEvent.mouseLocation)
  }
  func collapse() {
    collapseTask?.cancel()
    revealTask?.cancel()
    hoverTask?.cancel()
    pinned = false
    guard expanded else { return }
    contentVisible = false
    container.setContentVisible(false, animated: !reduceMotion, delay: 0)
    expanded = false
    animateShape()
  }
  func scheduleCollapse() {
    guard !pinned else { return }
    collapseTask?.cancel()
    collapseTask = Task {
      try? await Task.sleep(nanoseconds: 350_000_000)
      guard !Task.isCancelled, !pinned, !mouseInside else { return }
      collapse()
    }
  }
  func flash() {
    guard !store.isQuiet else { return }
    if notchTab != .focus {
      notchTab = .focus
    }
    expand()
    collapseTask = Task {
      try? await Task.sleep(nanoseconds: 6_000_000_000)
      guard !Task.isCancelled, !pinned, !mouseInside else { return }
      collapse()
    }
  }
  /// 行数、宽度或列表高度变化时平滑调整形状。
  func contentChanged(force: Bool = false) {
    guard expanded || force else { return }
    // 列表高度回报、行数与流水线显隐常在几毫秒内先后变化；合并到下一帧只做一次形状动画，
    // 避免反复重设窗口外框、调整内容宿主尺寸并重启弹簧（会掉帧）。
    guard !shapeUpdatePending else { return }
    shapeUpdatePending = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
      guard let self else { return }
      self.shapeUpdatePending = false
      // 处理状态每次变化都会触发观察；只有形状尺寸真正改变才做动画。
      guard self.shapeSize != self.lastShape else {
        // 展开时调整收起宽度或计数改变，遮罩可不变，但工具条宿主必须同步尺寸。
        self.setEnvelope(self.envelope)
        return
      }
      // 收起态宽度随处理状态变化，同样走遮罩弹簧动画。
      self.animateShape()
    }
  }
  @ObservationIgnored private var shapeUpdatePending = false
}

/// 承载工具条与展开内容，并用形状遮罩裁剪；透明外包络部分不响应点击和悬停。
private final class NotchContainerView: NSView {
  var onEnter: (() -> Void)?, onExit: (() -> Void)?
  var shapeRect: ((NSRect) -> NSRect)?
  private let bar: NSView, content: NSView
  private let shape = CAShapeLayer()
  private var tracking: NSTrackingArea?
  private var inside = false
  init(bar: NSView, content: NSView) {
    self.bar = bar; self.content = content
    super.init(frame: .zero)
    wantsLayer = true
    layer?.backgroundColor = NSColor.black.cgColor
    // 遮罩以顶部中点为原点、y 向下，外包络变化时路径坐标不变。
    shape.isGeometryFlipped = true
    shape.fillColor = NSColor.black.cgColor
    shape.bounds = .zero
    shape.actions = ["position": NSNull(), "bounds": NSNull(), "path": NSNull()]
    layer?.mask = shape
    addSubview(content)
    addSubview(bar)
    // 不用 isHidden：隐藏的宿主不排版也不更新 preference，列表高度会测不到。
    // 收起时 alpha 为 0、命中测试排除内容区，窗口也缩回工具条大小。
    content.alphaValue = 0
  }
  required init?(coder: NSCoder) { fatalError("不使用归档初始化") }
  override var isFlipped: Bool { false }
  /// 宿主尺寸固定，只随外包络重新定位，不重新排版。
  func place(barSize: CGSize, contentSize: CGSize) {
    let top = bounds.maxY
    bar.frame = NSRect(x: (bounds.width - barSize.width) / 2, y: top - barSize.height, width: barSize.width, height: barSize.height)
    content.frame = NSRect(x: (bounds.width - contentSize.width) / 2, y: top - barSize.height - contentSize.height,
                           width: contentSize.width, height: contentSize.height)
  }
  override func layout() {
    super.layout()
    CATransaction.begin(); CATransaction.setDisableActions(true)
    shape.position = CGPoint(x: bounds.midX, y: bounds.maxY)
    CATransaction.commit()
  }
  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    CATransaction.begin(); CATransaction.setDisableActions(true)
    shape.position = CGPoint(x: bounds.midX, y: bounds.maxY)
    CATransaction.commit()
  }
  /// 固定元素结构（直线 + 两段三次曲线）保证不同半径之间可插值。
  private static func path(size: CGSize, radius: CGFloat) -> CGPath {
    let w = size.width / 2, h = size.height, r = min(radius, h, w), k = r * 0.5523
    let p = CGMutablePath()
    p.move(to: CGPoint(x: -w, y: 0))
    p.addLine(to: CGPoint(x: w, y: 0))
    p.addLine(to: CGPoint(x: w, y: h - r))
    p.addCurve(to: CGPoint(x: w - r, y: h), control1: CGPoint(x: w, y: h - r + k), control2: CGPoint(x: w - r + k, y: h))
    p.addLine(to: CGPoint(x: -w + r, y: h))
    p.addCurve(to: CGPoint(x: -w, y: h - r), control1: CGPoint(x: -w + r - k, y: h), control2: CGPoint(x: -w, y: h - r + k))
    p.closeSubpath()
    return p
  }
  /// 返回动画稳定所需时间。
  @discardableResult func setShape(size: CGSize, radius: CGFloat, animated: Bool) -> Double {
    let target = Self.path(size: size, radius: radius)
    guard animated else {
      shape.removeAllAnimations()
      CATransaction.begin(); CATransaction.setDisableActions(true)
      shape.path = target
      CATransaction.commit()
      return 0
    }
    let from = shape.presentation()?.path ?? shape.path
    let spring = CASpringAnimation(perceptualDuration: NotchController.animationDuration, bounce: NotchController.bounce)
    spring.keyPath = "path"
    spring.fromValue = from
    spring.toValue = target
    spring.duration = spring.settlingDuration
    CATransaction.begin(); CATransaction.setDisableActions(true)
    shape.path = target
    CATransaction.commit()
    shape.add(spring, forKey: "path")
    return spring.settlingDuration
  }
  private var fadeToken = 0
  func setContentVisible(_ visible: Bool, animated: Bool, delay: Double) {
    fadeToken += 1
    let token = fadeToken
    guard animated else {
      content.alphaValue = visible ? 1 : 0
      return
    }
    let run = { [weak self] in
      guard let self, self.fadeToken == token else { return }
      NSAnimationContext.runAnimationGroup({ ctx in
        ctx.duration = visible ? 0.16 : 0.08
        ctx.timingFunction = CAMediaTimingFunction(name: visible ? .easeOut : .easeIn)
        self.content.animator().alphaValue = visible ? 1 : 0
      })
    }
    if delay > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: run) } else { run() }
  }
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    let next = NSTrackingArea(
      rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self,
      userInfo: nil)
    addTrackingArea(next)
    tracking = next
  }
  private func update(_ event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    let now = (shapeRect?(bounds) ?? bounds).contains(point)
    guard now != inside else { return }
    inside = now
    if now { onEnter?() } else { onExit?() }
  }
  override func mouseEntered(with event: NSEvent) { update(event) }
  override func mouseMoved(with event: NSEvent) { update(event) }
  override func mouseExited(with event: NSEvent) {
    if inside { inside = false; onExit?() }
  }
  override func hitTest(_ point: NSPoint) -> NSView? {
    let local = convert(point, from: superview)
    guard (shapeRect?(bounds) ?? bounds).contains(local) else { return nil }
    return super.hitTest(point)
  }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - P5 风格视图

extension IslandActivity {
  /// 收起态左翼的短标签；空闲与暂停不显示。
  func compactLabel(now: Date) -> String? {
    switch phase {
    case .idle, .paused: return nil
    case .buffering:
      guard let deadline = buffer.deadline else { return "缓冲" }
      return String(format: "%.0fs", max(0, deadline.timeIntervalSince(now)).rounded(.up))
    case .judging: return "Jev"
    case .loading: return "读取"
    case .summarizing: return summaries.count > 1 ? "AI ×\(summaries.count)" : "AI"
    case .waiting: return "等 \(immediateWaiting + periodicWaiting)"
    case .retrying:
      guard let retryAt else { return "重试" }
      return "\(Int(max(0, retryAt.timeIntervalSince(now)).rounded(.up)))s"
    case .attention: return "+1"
    }
  }
  var needsClock: Bool { phase == .buffering || phase == .retrying || !buffer.isEmpty || retryAt != nil }
  var accessibilityText: String {
    switch phase {
    case .paused: "已暂停"
    case .idle: "空闲"
    case .buffering: "缓冲中，\(buffer.count) 条消息等待提交"
    case .judging: "Jev 正在判断"
    case .loading: "正在读取群未读"
    case .summarizing: "AI 正在摘要 \(summaries.count) 个群"
    case .waiting: "\(immediateWaiting + periodicWaiting) 个摘要任务排队"
    case .retrying: "摘要或判断失败，等待重试"
    case .attention: "有新的关注内容"
    }
  }
  /// 状态牌：标题 + 明细。
  func plate(now: Date, usesJev: Bool, lastAnalysis: Date?, queue: String) -> (title: String, detail: String) {
    switch phase {
    case .paused: return ("已暂停", "监听已暂停")
    case .idle:
      if let lastAnalysis { return ("空闲", "全部处理完毕 · 上次摘要 \(lastAnalysis.formatted(.dateTime.hour().minute()))") }
      return ("空闲", "全部处理完毕")
    case .buffering:
      let left = buffer.deadline.map { max(0, $0.timeIntervalSince(now)) } ?? 0
      return ("缓冲中", buffer.count >= buffer.capacity ? "\(buffer.count) 条 · 容量已满"
        : "\(buffer.count) 条 · \(String(format: "%.1f", left))s 后提交")
    case .judging:
      let rest = judgeBatches > 1 ? " · 余 \(judgeBatches - 1) 批" : ""
      return (usesJev ? "Jev 判断" : "本地识别", "\(judgingGroupName ?? "相关性") 判断中\(rest)")
    case .loading:
      return ("AI摘要", "\(summaries.first?.groupName ?? "群聊") · 读取全部未读")
    case .summarizing:
      if summaries.count > 1 { return ("AI摘要", "\(summaries.count)/\(concurrency) 个群同时摘要") }
      let first = summaries.first
      return ("AI摘要", "\(first?.groupName ?? "群聊") · \(first?.messages ?? 0) 条未读 · 第 \(max(1, first?.requests ?? 1)) 次请求")
    case .waiting: return ("排队中", queue)
    case .retrying:
      let left = retryAt.map { Int(max(0, $0.timeIntervalSince(now)).rounded(.up)) } ?? 0
      return ("失败重试", "\(left)s 后重试 · 进度未推进")
    case .attention: return ("新关注", "已生成新的关注内容")
    }
  }
  /// 三段流水线各自是否在进行（可并行点亮）。
  var stages: (buffer: Bool, judge: Bool, summary: Bool) {
    (!buffer.isEmpty, judging || (judgeBatches > 0 && phase == .judging), !summaries.isEmpty)
  }
  var hot: Bool { [.buffering, .judging, .loading, .summarizing, .attention].contains(phase) }
}

/// 收起态 / 状态牌徽记：四角星；处理中旋转，空闲为灰，失败反向慢转；上游断连主导时警戒黄底黑描边。
private struct P5Emblem: View {
  let phase: IslandPhase
  var size: CGFloat = 16
  var animate = true
  var fault = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  var body: some View {
    let moving = animate && !reduceMotion && (fault ? phase == .retrying : (phase.isActive && phase != .attention))
    let speed: Double = switch phase {
    case .summarizing, .loading: 400
    case .judging: 260
    case .retrying: -120
    default: 150
    }
    TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !moving)) { context in
      let angle = moving ? context.date.timeIntervalSinceReferenceDate * speed : 0
      P5Spark()
        .fill(fill)
        .overlay(P5Spark().stroke(fault ? Color.black : .white, lineWidth: 1))
        .frame(width: size, height: size)
        .rotationEffect(.degrees(angle.truncatingRemainder(dividingBy: 360)))
    }
    .scaleEffect(phase == .attention && !reduceMotion ? 1.25 : 1)
    .animation(reduceMotion ? nil : P5.pop, value: phase)
    .accessibilityHidden(true)
  }
  private var fill: Color {
    if fault { return P5.warn }
    switch phase {
    case .idle: return Color(white: 0.24)
    case .paused, .waiting: return Color(white: 0.4)
    case .retrying: return Color(white: 0.55)
    default: return P5.red
    }
  }
}

/// 运行中叠加断连时的左翼警戒菱形点。
private struct NotchFaultDot: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var dimmed = false
  var body: some View {
    Rectangle()
      .fill(P5.warn)
      .frame(width: 7, height: 7)
      .overlay(Rectangle().stroke(.black, lineWidth: 1.5))
      .rotationEffect(.degrees(45))
      .opacity(reduceMotion ? 1 : (dimmed ? 0.35 : 1))
      .id(reduceMotion)
      .onAppear { startBlink() }
      .onChange(of: reduceMotion) { _, _ in startBlink() }
      .accessibilityHidden(true)
  }
  private func startBlink() {
    var tx = Transaction()
    tx.disablesAnimations = true
    withTransaction(tx) { dimmed = false }
    guard !reduceMotion else { return }
    withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) {
      dimmed = true
    }
  }
}

/// 收起态底边 2.5pt 警戒斜纹条：仅收起且存在上游异常时显示，减少动态效果时静止。
private struct NotchHazardBar: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var dimmed = false
  var body: some View {
    P5HazardStripe(stripeWidth: 6, gapWidth: 5, background: .black)
      .frame(height: 2.5)
      .clipShape(RoundedRectangle(cornerRadius: 1.25))
      .padding(.horizontal, 16)
      .opacity(reduceMotion ? 0.95 : (dimmed ? 0.45 : 0.95))
      .id(reduceMotion)
      .onAppear { startPulse() }
      .onChange(of: reduceMotion) { _, _ in startPulse() }
      .allowsHitTesting(false)
      .accessibilityHidden(true)
  }
  private func startPulse() {
    var tx = Transaction()
    tx.disablesAnimations = true
    withTransaction(tx) { dimmed = false }
    guard !reduceMotion else { return }
    withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
      dimmed = true
    }
  }
}

private struct NotchBar: View {
  let controller: NotchController
  @Environment(AppStore.self) var store
  var body: some View {
    NotchBarContent(activity: store.activity, count: store.totalNotchFocusCount,
                    expanded: controller.expanded, pinned: controller.pinned,
                    layout: controller.barLayout, upstreamHealth: store.upstreamHealth,
                    toggle: controller.toggle,
                    todoCount: controller.compactTodoCount,
                    todayTodoCount: controller.compactTodayTodoCount)
  }
}

/// 收起态右翼的紧凑 P5 双拼 `[今 N | 待 M]` 分裂战术徽章。
private struct NotchCompactTodoChip: View {
  let todayCount: Int
  let totalCount: Int
  var body: some View {
    P5SplitTodoBadge(
      todayCount: todayCount,
      totalCount: totalCount,
      fontSize: 9.5,
      horizontalPadding: 5.0,
      verticalPadding: 2.0,
      onDarkBackground: true
    )
    .accessibilityHidden(true)
  }
}

/// 不读取配置或聊天数据的展示组件，可用合成状态验证真实 SwiftUI 排版。
struct NotchBarContent: View {
  let activity: IslandActivity
  let count: Int
  let expanded: Bool
  let pinned: Bool
  let layout: NotchBarLayout
  var upstreamHealth: UpstreamHealth = UpstreamHealth()
  var toggle: () -> Void = {}
  var todoCount: Int? = nil
  var todayTodoCount: Int? = nil
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  private var showFaultPrimary: Bool {
    !expanded && upstreamHealth.hasIssue && [.idle, .paused, .retrying, .waiting].contains(activity.phase)
  }
  private var showFaultOverlay: Bool {
    !expanded && upstreamHealth.hasIssue && [.buffering, .judging, .loading, .summarizing].contains(activity.phase)
  }
  private var resolvedTodoTotal: Int? {
    todoCount ?? todayTodoCount
  }
  private var barAccessibilityLabel: String {
    let todoSuffix: String = {
      guard let total = resolvedTodoTotal else { return "" }
      let today = todayTodoCount ?? 0
      return "，今日待办 \(today) 项，全部未完成待办 \(total) 项"
    }()
    if upstreamHealth.hasIssue {
      return "群岛，\(activity.accessibilityText)，\(upstreamHealth.accessibilitySummary)，\(count) 条待关注内容\(todoSuffix)。点击固定或收起"
    }
    return "群岛，\(activity.accessibilityText)，\(count) 条待关注内容\(todoSuffix)。点击固定或收起"
  }
  var body: some View {
    Button(action: toggle) {
      HStack(spacing: 0) {
        // 只有缓冲倒计时 / 重试倒数需要时钟；空闲或被断连主标替代时暂停。
        TimelineView(.animation(minimumInterval: 0.25, paused: !activity.needsClock || expanded || showFaultPrimary)) { context in
          HStack(spacing: 6) {
            P5Emblem(phase: activity.phase, animate: !expanded, fault: showFaultPrimary)
            if showFaultPrimary {
              Text(upstreamHealth.compactLabel ?? "上游断开")
                .font(P5.heavy(11)).monospacedDigit().foregroundStyle(.black)
                .lineLimit(1).minimumScaleFactor(0.75)
                .padding(.horizontal, 8).padding(.vertical, 2.5)
                .background(P5.warn, in: P5Slant(slant: 0.12))
                .overlay(P5Slant(slant: 0.12).stroke(Color.black.opacity(0.25), lineWidth: 1))
                .transition(.scale(scale: 0.2, anchor: .leading).combined(with: .opacity))
            } else if !expanded, let label = activity.compactLabel(now: activity.needsClock ? context.date : Date()) {
              Text(label).font(P5.heavy(11)).monospacedDigit().foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.6)
                .padding(.horizontal, 7).padding(.vertical, 2.5)
                .background(activity.phase == .retrying ? Color(white: 0.3) : P5.red, in: P5Slant(slant: 0.16))
                .transition(.scale(scale: 0.2, anchor: .leading).combined(with: .opacity))
              if showFaultOverlay {
                NotchFaultDot()
              }
            }
          }
        }
        .padding(.horizontal, 8)
        .frame(width: layout.wingWidth(expanded: expanded))
        .clipped()
        Color.clear.frame(width: layout.centerWidth)
        HStack(spacing: 5) {
          if pinned { P5Spark().fill(P5.red).frame(width: 8, height: 8) }
          Text(verbatim: count == 0 ? "—" : "\(count)")
            .font(P5.numeral(13))
            .lineLimit(1).minimumScaleFactor(0.5)
            .contentTransition(.numericText(value: Double(count)))
            .foregroundStyle(count == 0 ? Color(white: 0.4) : (activity.phase == .attention ? P5.red : .white))
            .scaleEffect(activity.phase == .attention && !reduceMotion ? 1.35 : 1)
          if let total = resolvedTodoTotal {
            NotchCompactTodoChip(todayCount: todayTodoCount ?? 0, totalCount: total)
          }
          if showFaultOverlay {
            P5AlertTriangle(size: 15)
          }
        }
        .padding(.horizontal, 8)
        .frame(width: layout.wingWidth(expanded: expanded))
        .clipped()
      }.frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .bottom) {
          if !expanded && upstreamHealth.hasIssue {
            NotchHazardBar()
          }
        }
        .contentShape(Rectangle())
        .animation(reduceMotion ? nil : P5.pop, value: count)
        .animation(reduceMotion ? nil : P5.snap, value: activity.phase)
        .animation(reduceMotion ? nil : P5.snap, value: upstreamHealth.hasIssue)
        .animation(reduceMotion ? nil : P5.snap, value: upstreamHealth.compactLabel)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(barAccessibilityLabel)
    }.buttonStyle(.plain)
  }
}

/// 状态条：斜切状态牌（切换时从左侧打出）+ 三段箭头流水线 + 缓冲倒计时条。
private struct P5StatusStrip: View {
  let activity: IslandActivity
  let interval: Double
  let usesJev: Bool
  let lastAnalysis: Date?
  let queue: String
  var upstreamHealth: UpstreamHealth = UpstreamHealth()
  let animate: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  var body: some View {
    TimelineView(.animation(minimumInterval: 0.1, paused: !activity.needsClock || !animate)) { context in
      let now = activity.needsClock ? context.date : Date()
      let plate = activity.plate(now: now, usesJev: usesJev, lastAnalysis: lastAnalysis, queue: queue)
      let stages = activity.stages
      let jevWarn = upstreamHealth.decision != nil && upstreamHealth.decisionEnabled && !stages.judge
      let summaryWarn = upstreamHealth.summary != nil && !stages.summary
      VStack(alignment: .leading, spacing: 5) {
        HStack(spacing: 8) {
          HStack(spacing: 7) {
            Text(plate.title).font(P5.heavy(13)).kerning(1).fixedSize()
            Text(plate.detail).font(.system(size: 10.5, weight: .medium)).monospacedDigit().lineLimit(1)
              .foregroundStyle(activity.hot ? Color.white.opacity(0.82) : Color(white: 0.3))
          }
          .foregroundStyle(activity.hot ? .white : .black)
          .padding(.leading, 10).padding(.trailing, 16).frame(height: 28)
          .background(activity.hot ? P5.red : .white, in: P5Slant(slant: -0.035))
          .id(activity.phase)
          .transition(reduceMotion ? .opacity : .asymmetric(
            insertion: .scale(scale: 0.05, anchor: .leading).combined(with: .opacity), removal: .opacity))
          .layoutPriority(1)
          Spacer(minLength: 0)
          HStack(spacing: 2) {
            chevron("缓冲中", on: stages.buffer, first: true)
            chevron(usesJev ? (jevWarn ? "Jev !" : "Jev 判断") : "本地识别", on: stages.judge, warn: jevWarn, first: false)
            chevron(summaryWarn ? "AI !" : "AI摘要", on: stages.summary, dim: activity.phase == .retrying, warn: summaryWarn, first: false)
          }.fixedSize()
        }.frame(height: 30)
        GeometryReader { proxy in
          let fraction = activity.buffer.deadline.map { max(0, min(1, $0.timeIntervalSince(now) / max(0.1, interval))) } ?? 0
          ZStack(alignment: .leading) {
            Rectangle().fill(Color(white: 0.14))
            Rectangle().fill(P5.red).frame(width: proxy.size.width * fraction)
          }.transformEffect(CGAffineTransform(a: 1, b: 0, c: -0.6, d: 1, tx: 0, ty: 0))
        }.frame(height: 3).opacity(activity.buffer.isEmpty ? 0 : 1)
      }
    }
    .animation(reduceMotion ? nil : P5.snap, value: activity.phase)
    .accessibilityElement(children: .combine)
  }
  private func chevron(_ title: String, on: Bool, dim: Bool = false, warn: Bool = false, first: Bool) -> some View {
    let fg: Color = on ? .white : (warn ? P5.warn : (dim ? Color(white: 0.75) : Color(white: 0.45)))
    let bg: Color = on ? P5.red : (warn ? P5.warn.opacity(0.22) : (dim ? Color(white: 0.24) : Color(white: 0.12)))
    return Text(title).font(P5.heavy(9.5)).lineLimit(1)
      .foregroundStyle(fg)
      .padding(.leading, first ? 9 : 12).padding(.trailing, 11).frame(height: 22)
      .background(bg, in: P5Chevron(first: first))
      .overlay(alignment: .bottom) {
        if warn && !on {
          Rectangle().fill(P5.warn).frame(height: 2)
        }
      }
      .clipShape(P5Chevron(first: first))
  }
}

/// 展开态上游告警按钮：警戒主钮或暗色次钮，悬停反白。
private struct P5UpstreamButton: View {
  let title: String
  var primary = false
  var disabled = false
  let action: () -> Void
  @State private var hovering = false
  var body: some View {
    Button(action: action) {
      Text(title)
        .font(P5.heavy(10)).kerning(0.4).lineLimit(1)
        .foregroundStyle(hovering && !disabled ? Color.black : (primary ? Color.black : .white))
        .padding(.horizontal, 9).padding(.vertical, 5)
        .background(
          hovering && !disabled ? Color.white : (primary ? P5.warn : Color(red: 0.165, green: 0.165, blue: 0.188)),
          in: P5Slant(slant: 0.06)
        )
    }
    .buttonStyle(.plain)
    .fixedSize()
    .disabled(disabled)
    .opacity(disabled ? 0.5 : 1)
    .onHover { hovering = $0 }
  }
}

/// 展开态上游连接异常告警卡（方案 A：警戒黄黑配色）。仅在存在断连时渲染。
struct NotchUpstreamBanner: View {
  let health: UpstreamHealth
  let animate: Bool
  var onProbeAlpha: () -> Void = {}
  var onLaunchMail: () -> Void = {}
  var onProbeMail: () -> Void = {}
  var onOpenConnection: () -> Void = {}
  var onMeasure: (CGFloat) -> Void = { _ in }
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var compact = false
  @State private var toggleHovering = false
  @State private var detailsContentHeight: CGFloat = 0
  @State private var retryClockExpired = false

  private enum LampState { case ok, fault, off }
  private struct RetryClockKey: Equatable {
    let animate: Bool
    let compact: Bool
    let deadline: Date?
  }

  private var issues: [UpstreamIssue] { health.activeIssues }

  private var latestRetryAt: Date? {
    issues.compactMap(\.retryAt).max()
  }

  private var summaryTitle: String {
    if issues.count == 1 {
      return "\(issues[0].kind.displayName) 连接异常"
    }
    let shorts = issues.map(\.kind.shortName).joined(separator: " / ")
    return "\(issues.count) 个上游服务连接异常（\(shorts)）"
  }

  private var needsRetryClock: Bool {
    guard animate, !compact, !retryClockExpired, let latestRetryAt else { return false }
    return latestRetryAt.timeIntervalSinceNow > 0
  }

  var body: some View {
    VStack(spacing: 0) {
      P5HazardStripe(stripeWidth: 7, gapWidth: 7, background: Color(white: 0.07))
        .frame(height: 4)
      headerRow
      if !compact {
        Rectangle().fill(Color(white: 0.14)).frame(height: 1)
        statusMatrix
        detailsSection
      }
    }
    .background(Color(red: 0.067, green: 0.067, blue: 0.075))
    .overlay(Rectangle().stroke(P5.warn.opacity(0.55), lineWidth: 1.5))
    .background(
      Rectangle()
        .fill(P5.warn.opacity(0.92))
        .offset(x: 4, y: 4)
    )
    .padding(.leading, 14).padding(.trailing, 18)
    .padding(.top, 2).padding(.bottom, 10)
    .background(GeometryReader { proxy in
      Color.clear
        .onAppear { onMeasure(proxy.size.height) }
        .onChange(of: proxy.size.height) { _, height in onMeasure(height) }
    })
    .task(id: RetryClockKey(animate: animate, compact: compact, deadline: latestRetryAt)) {
      guard animate, !compact, let deadline = latestRetryAt else {
        retryClockExpired = false
        return
      }
      let remaining = deadline.timeIntervalSinceNow
      guard remaining > 0 else {
        retryClockExpired = true
        return
      }
      retryClockExpired = false
      // 倒计时到点后额外留 0.6s 刷新成最终被动提示，随后停止 TimelineView 避免空转。
      try? await Task.sleep(nanoseconds: UInt64((remaining + 0.6) * 1_000_000_000))
      guard !Task.isCancelled else { return }
      retryClockExpired = true
    }
    .accessibilityElement(children: .contain)
  }

  private var headerRow: some View {
    HStack(spacing: 6) {
      Text("上游断连")
        .font(P5.heavy(10)).kerning(0.6).lineLimit(1)
        .foregroundStyle(.black)
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(P5.warn, in: P5Slant(slant: 0.08))
        .fixedSize()
      Text(summaryTitle)
        .font(P5.heavy(11.5)).foregroundStyle(.white)
        .lineLimit(1).truncationMode(.tail)
        .frame(maxWidth: .infinity, alignment: .leading)
      Button {
        withAnimation(reduceMotion ? nil : P5.snap) { compact.toggle() }
      } label: {
        Text(compact ? "展开详情 ▾" : "收起详情 ▴")
          .font(.system(size: 10, weight: .heavy)).lineLimit(1)
          .foregroundStyle(toggleHovering ? Color.black : Color(white: 0.74))
          .padding(.horizontal, 7).padding(.vertical, 4)
          .background(toggleHovering ? Color.white : Color(red: 0.122, green: 0.122, blue: 0.133), in: P5Slant(slant: 0.08))
      }
      .buttonStyle(.plain)
      .fixedSize()
      .onHover { toggleHovering = $0 }
    }
    .padding(.horizontal, 10)
    .padding(.vertical, compact ? 6 : 7)
  }

  private var statusMatrix: some View {
    let alphaLamp: (LampState, String) = health.alpha.map { (.fault, $0.shortStatus) } ?? (.ok, "在线")
    let mailLamp: (LampState, String) = {
      if !health.mailEnabled { return (.off, "未开启") }
      if let mail = health.mail { return (.fault, mail.shortStatus) }
      return (.ok, "在线")
    }()
    let summaryLamp: (LampState, String) = health.summary.map { (.fault, $0.shortStatus) } ?? (.ok, "正常")
    let decisionLamp: (LampState, String) = {
      if !health.decisionEnabled { return (.off, "本地") }
      if let decision = health.decision { return (.fault, decision.shortStatus) }
      return (.ok, "正常")
    }()
    return HStack(spacing: 3) {
      statusPill(title: "消息", state: alphaLamp.0, status: alphaLamp.1)
      statusPill(title: "邮件", state: mailLamp.0, status: mailLamp.1)
      statusPill(title: "摘要", state: summaryLamp.0, status: summaryLamp.1)
      statusPill(title: "决策", state: decisionLamp.0, status: decisionLamp.1)
    }
    .padding(.horizontal, 10).padding(.top, 7).padding(.bottom, 6)
  }

  private func statusPill(title: String, state: LampState, status: String) -> some View {
    let bg: Color = state == .fault ? P5.warn.opacity(0.12) : Color(red: 0.102, green: 0.102, blue: 0.114)
    let border: Color = state == .fault ? P5.warn.opacity(0.65) : Color(red: 0.165, green: 0.165, blue: 0.180)
    let statusColor: Color = switch state {
    case .fault: P5.warn
    case .ok: Color(red: 0.427, green: 0.851, blue: 0.557)
    case .off: Color(white: 0.55)
    }
    return HStack(spacing: 3) {
      Group {
        switch state {
        case .ok:
          Circle().fill(P5.ok).frame(width: 6.5, height: 6.5)
        case .fault:
          Rectangle().fill(P5.warn).frame(width: 6, height: 6).rotationEffect(.degrees(45))
        case .off:
          Circle().fill(Color(white: 0.4)).frame(width: 6.5, height: 6.5)
        }
      }
      Text(title).font(P5.heavy(10)).foregroundStyle(.white).lineLimit(1).fixedSize()
      Spacer(minLength: 1)
      Text(status).font(.system(size: 9, weight: .heavy)).foregroundStyle(statusColor)
        .lineLimit(1).minimumScaleFactor(0.7)
    }
    .padding(.horizontal, 4.5).padding(.vertical, 5)
    .frame(maxWidth: .infinity)
    .background(bg)
    .overlay(Rectangle().stroke(border, lineWidth: 1))
    .opacity(state == .off ? 0.55 : 1)
  }

  private var detailsSection: some View {
    TimelineView(.animation(minimumInterval: 0.5, paused: !needsRetryClock)) { context in
      let now = needsRetryClock ? context.date : Date()
      let maxDetailsHeight: CGFloat = 180
      let resolvedHeight: CGFloat? = detailsContentHeight > 0 ? min(maxDetailsHeight, detailsContentHeight) : nil
      ScrollView {
        VStack(spacing: 6) {
          ForEach(issues) { issue in
            issueRow(issue, now: now)
          }
        }
        .background(GeometryReader { proxy in
          Color.clear
            .onAppear { detailsContentHeight = proxy.size.height }
            .onChange(of: proxy.size.height) { _, height in detailsContentHeight = height }
        })
      }
      .scrollDisabled(detailsContentHeight <= maxDetailsHeight)
      .scrollIndicators(.automatic)
      .frame(height: resolvedHeight)
      .padding(.horizontal, 10).padding(.top, 2).padding(.bottom, 8)
    }
  }

  private func issueRow(_ issue: UpstreamIssue, now: Date) -> some View {
    let isProbe = issue.kind.detectionPolicy == .activeProbe
    return VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 6) {
        Text(issue.kind.displayName)
          .font(P5.heavy(11)).foregroundStyle(.white)
          .lineLimit(1).truncationMode(.tail)
        Spacer(minLength: 4)
        Text("\(issue.occurredAt.formatted(.dateTime.hour().minute())) 失败")
          .font(.system(size: 9.5, weight: .bold)).monospacedDigit()
          .foregroundStyle(Color(white: 0.48)).lineLimit(1).fixedSize()
      }
      Text(isProbe ? "可主动探活" : "不探活 · 按真实请求感知")
        .font(.system(size: 9, weight: .heavy)).lineLimit(1)
        .foregroundStyle(isProbe ? Color(red: 0.427, green: 0.851, blue: 0.557) : Color(red: 1.0, green: 0.816, blue: 0.337))
        .padding(.horizontal, 5).padding(.vertical, 2)
        .background(isProbe ? P5.ok.opacity(0.14) : P5.warn.opacity(0.14))
        .fixedSize()
      Text(issue.reason)
        .font(.system(size: 10.8)).foregroundStyle(Color(white: 0.84))
        .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
      HStack(spacing: 6) {
        switch issue.kind {
        case .alpha:
          P5UpstreamButton(
            title: health.probingAlpha ? "探测中…" : "立即探活重连",
            primary: true,
            disabled: health.probingAlpha,
            action: onProbeAlpha
          )
          P5UpstreamButton(title: "检查连接", action: onOpenConnection)
          Spacer(minLength: 4)
          Text("同步会话自动检测")
            .font(.system(size: 9.5)).foregroundStyle(Color(white: 0.55))
            .lineLimit(1).minimumScaleFactor(0.85)
        case .mail:
          let notRunning = issue.shortStatus.contains("未运行") || issue.shortStatus.contains("未打开")
          if notRunning {
            P5UpstreamButton(
              title: health.probingMail ? "启动探活中…" : "启动 Apple Mail",
              primary: true,
              disabled: health.probingMail,
              action: onLaunchMail
            )
            P5UpstreamButton(
              title: "立即探活",
              disabled: health.probingMail,
              action: onProbeMail
            )
          } else {
            P5UpstreamButton(
              title: health.probingMail ? "探测中…" : "立即探活",
              primary: true,
              disabled: health.probingMail,
              action: onProbeMail
            )
            P5UpstreamButton(
              title: "启动 Apple Mail",
              disabled: health.probingMail,
              action: onLaunchMail
            )
          }
          Spacer(minLength: 4)
          Text("本机自动化探活")
            .font(.system(size: 9.5)).foregroundStyle(Color(white: 0.55))
            .lineLimit(1).minimumScaleFactor(0.85)
        case .summary:
          P5UpstreamButton(title: "连接设置", action: onOpenConnection)
          Spacer(minLength: 4)
          Text(passiveHint(for: issue, now: now))
            .font(.system(size: 9.5)).monospacedDigit()
            .foregroundStyle(Color(white: 0.55))
            .lineLimit(1).minimumScaleFactor(0.85)
        case .decision:
          P5UpstreamButton(title: "连接设置", action: onOpenConnection)
          Spacer(minLength: 4)
          Text(passiveHint(for: issue, now: now))
            .font(.system(size: 9.5)).monospacedDigit()
            .foregroundStyle(Color(white: 0.55))
            .lineLimit(1).minimumScaleFactor(0.85)
        }
      }
      .padding(.top, 1)
    }
    .padding(.leading, 11).padding(.trailing, 8).padding(.vertical, 7)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color(red: 0.094, green: 0.094, blue: 0.106))
    .overlay(alignment: .leading) {
      Rectangle().fill(P5.warn).frame(width: 3)
    }
  }

  private func passiveHint(for issue: UpstreamIssue, now: Date) -> String {
    if let retryAt = issue.retryAt {
      let left = Int(max(0, retryAt.timeIntervalSince(now)).rounded(.up))
      if left > 0 {
        return issue.kind == .summary ? "\(left)s 后随任务重试" : "\(left)s 后重试 · 本地兜底"
      }
    }
    return issue.kind == .summary ? "下次摘要成功自动恢复" : "已由本地规则兜底"
  }
}

/// 斜切小按钮：黑底白字，悬停反白。
private struct P5Button<Label: View>: View {
  let help: String
  let action: () -> Void
  @ViewBuilder let label: () -> Label
  @State private var hovering = false
  var body: some View {
    Button(action: action) {
      label().foregroundStyle(hovering ? Color.black : .white)
        .background(hovering ? Color.white : .black, in: P5Slant(slant: 0.12))
    }.buttonStyle(.plain).onHover { hovering = $0 }.help(help).accessibilityLabel(help)
  }
}

/// 展开态标题栏内的 P5 `[今 N | 待 M]` 双拼分裂战术按钮。
private struct NotchTodoToggleButton: View {
  let todayCount: Int
  let totalCount: Int
  let active: Bool
  let action: () -> Void
  @State private var hovering = false

  var body: some View {
    let highlighted = active || hovering
    Button(action: action) {
      P5SplitTodoBadge(
        todayCount: todayCount,
        totalCount: totalCount,
        fontSize: 10.5,
        horizontalPadding: 6.0,
        verticalPadding: 3.2,
        onDarkBackground: true,
        highlighted: highlighted
      )
    }
    .buttonStyle(.plain)
    .onHover { hovering = $0 }
    .help("点击在刘海中切换查看「今天就要处理完」与「后续待处理」事项")
    .accessibilityLabel("今日待办 \(todayCount) 项，全部未完成待办 \(totalCount) 项，点击切换")
  }
}

/// 展开态战术栏「今日必做」与「全部待处理」按钮。
private struct NotchTacticalTodayPill: View {
  let todayCount: Int
  let overdueCount: Int
  let totalCount: Int
  let active: Bool
  let action: () -> Void
  @State private var hovering = false

  private var isAllClearToday: Bool {
    todayCount == 0 && totalCount > 0
  }

  private var fillColor: Color {
    if todayCount > 0 { return P5.red }
    if isAllClearToday { return Color(red: 0.086, green: 0.639, blue: 0.290) }
    return Color(white: 0.16)
  }

  var body: some View {
    Button(action: action) {
      HStack(spacing: 4) {
        Text(isAllClearToday ? "✓ 今日已清" : "🔥 今日必做 \(todayCount)")
          .font(P5.heavy(10.2))
          .monospacedDigit()
          .lineLimit(1)
        if overdueCount > 0 {
          Text("逾期\(overdueCount)")
            .font(.system(size: 8.8, weight: .black))
            .monospacedDigit()
            .foregroundStyle(P5.warn)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(Color.black)
        }
      }
      .foregroundStyle(todayCount > 0 || isAllClearToday ? Color.white : Color(white: 0.72))
      .padding(.horizontal, 9)
      .padding(.vertical, 5)
      .background(fillColor, in: P5Slant(slant: 0.08))
      .overlay(
        P5Slant(slant: 0.08)
          .stroke(active || hovering ? Color.white : Color.white.opacity(0.35), lineWidth: active ? 1.5 : 1)
      )
    }
    .buttonStyle(.plain)
    .onHover { hovering = $0 }
    .help("点击在刘海查看今天就要处理完（含逾期）的紧急待办")
  }
}

private struct NotchTacticalAllPendingPill: View {
  let totalCount: Int
  let upcomingCount: Int
  let active: Bool
  let action: () -> Void
  @State private var hovering = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: 4) {
        Text("📋 待办 \(totalCount)")
          .font(P5.heavy(10.2))
          .monospacedDigit()
          .lineLimit(1)
        if upcomingCount > 0 {
          Text("后续\(upcomingCount)")
            .font(.system(size: 9, weight: .bold))
            .monospacedDigit()
            .foregroundStyle(active ? Color.white.opacity(0.82) : Color(white: 0.42))
            .lineLimit(1)
        }
      }
      .foregroundStyle(active ? Color.white : P5.ink)
      .padding(.horizontal, 9)
      .padding(.vertical, 5)
      .background(active ? P5.ink : (hovering ? Color.white : P5.paper), in: P5Slant(slant: 0.08))
      .overlay(
        P5Slant(slant: 0.08)
          .stroke(active ? P5.red : Color.black, lineWidth: 1.2)
      )
    }
    .buttonStyle(.plain)
    .onHover { hovering = $0 }
    .help("点击查看所选监控列表的全部未完成待办事项")
  }
}

/// 展开态内部分页标签按钮。
private struct NotchTabButton: View {
  let title: String
  let badge: String?
  let selected: Bool
  let action: () -> Void
  @State private var hovering = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: 4) {
        Text(title)
          .font(P5.heavy(10.5))
          .lineLimit(1)
        if let badge {
          Text(badge)
            .font(P5.numeral(10.5))
            .lineLimit(1)
        }
      }
      .foregroundStyle(selected || hovering ? Color.white : Color(white: 0.72))
      .padding(.horizontal, 10)
      .padding(.vertical, 5)
      .background(
        selected ? P5.red : (hovering ? Color(white: 0.17) : Color(white: 0.10)),
        in: P5Slant(slant: 0.08)
      )
    }
    .buttonStyle(.plain)
    .onHover { hovering = $0 }
  }
}

/// 展开内容：剪报标题 + 爆炸星计数 + 待(n) 切换、状态条、上游告警区、标签栏、邮件/群卡片或待办列表、底栏，以及新关注插播。
private struct NotchExpandedContent: View {
  let controller: NotchController
  @Environment(AppStore.self) var store
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var bump = false

  var body: some View {
    let threads = store.pendingAttention.threads
    let notchMails = store.mailStore.notchMails
    let watchedTodos = store.remindersStore.watchedIncompleteReminders
    let todayTodos = store.remindersStore.watchedTodayReminders
    let upcomingTodos = store.remindersStore.watchedUpcomingReminders
    let todayCount = todayTodos.count
    let overdueCount = store.remindersStore.watchedOverdueCount
    let todoCount = watchedTodos.count
    let watchedCalCount = store.remindersStore.calendars.filter {
      store.remindersStore.watchedCalendarIDs.contains($0.id)
    }.count
    let activity = store.activity
    let count = store.totalNotchFocusCount
    let upstream = store.upstreamHealth

    VStack(spacing: 0) {
      HStack(alignment: .center, spacing: 6) {
        P5Ransom(text: "需要关注")
        ZStack {
          P5Burst().fill(.black).overlay(P5Burst().stroke(.white, lineWidth: 1.6))
          Text("\(count)").font(P5.numeral(count > 99 ? 11 : 15)).foregroundStyle(.white)
            .shadow(color: .black, radius: 0, x: 2, y: 2)
            .contentTransition(.numericText(value: Double(count)))
        }.frame(width: 38, height: 38)
          .rotationEffect(.degrees(bump ? 18 : 0)).scaleEffect(bump ? 1.18 : 1)
          .accessibilityLabel("\(count) 条待关注")

        NotchTodoToggleButton(
          todayCount: todayCount,
          totalCount: todoCount,
          active: controller.notchTab == .todos
        ) {
          withAnimation(reduceMotion ? nil : P5.snap) {
            controller.notchTab = (controller.notchTab == .todos) ? .focus : .todos
          }
        }

        Spacer(minLength: 4)
        VStack(alignment: .trailing, spacing: 6) {
          HStack(spacing: 4) {
            P5Button(help: controller.pinned ? "取消固定" : "固定刘海", action: { controller.togglePin() }) {
              Image(systemName: controller.pinned ? "pin.fill" : "pin").font(.system(size: 9.5, weight: .bold))
                .frame(width: 24, height: 20)
            }
            P5Button(help: "收起刘海", action: { controller.collapse() }) {
              Image(systemName: "chevron.up").font(.system(size: 9.5, weight: .heavy)).frame(width: 24, height: 20)
            }
          }
          P5Button(help: "将当前账号所有微信待关注内容标记已阅；不改变微信未读，也不影响未确认邮件", action: {
            store.readFocusEntries(store.pendingAttention.entries)
          }) {
            Text("一键已阅").font(P5.heavy(10.5)).kerning(0.8).padding(.horizontal, 11).frame(height: 22)
          }.disabled(threads.isEmpty).opacity(threads.isEmpty ? 0.55 : 1)
        }
      }.padding(.horizontal, 14).frame(height: NotchController.headerHeight)

      P5StatusStrip(activity: activity, interval: store.preferences.bufferInterval, usesJev: store.preferences.usesJev,
                    lastAnalysis: store.lastAnalysis, queue: store.queueDescription,
                    upstreamHealth: upstream, animate: controller.contentVisible)
        .padding(.horizontal, 14).frame(height: NotchController.statusHeight, alignment: .top)

      if upstream.hasIssue {
        NotchUpstreamBanner(
          health: upstream,
          animate: controller.contentVisible,
          onProbeAlpha: { Task { await store.probeAlpha() } },
          onLaunchMail: { Task { await store.launchMailAndReconnect() } },
          onProbeMail: { Task { await store.probeMail() } },
          onOpenConnection: {
            store.page = .connection
            AppDelegate.shared?.showMain()
            controller.collapse()
          },
          onMeasure: { height in controller.upstreamMeasured(height) }
        )
        .onDisappear { controller.upstreamMeasured(0) }
      }

      HStack(spacing: 5) {
        NotchTabButton(
          title: "关注流",
          badge: "\(count)",
          selected: controller.notchTab == .focus
        ) {
          withAnimation(reduceMotion ? nil : P5.snap) { controller.notchTab = .focus }
        }

        NotchTacticalTodayPill(
          todayCount: todayCount,
          overdueCount: overdueCount,
          totalCount: todoCount,
          active: controller.notchTab == .todos
        ) {
          withAnimation(reduceMotion ? nil : P5.snap) { controller.notchTab = .todos }
        }

        NotchTacticalAllPendingPill(
          totalCount: todoCount,
          upcomingCount: upcomingTodos.count,
          active: controller.notchTab == .todos
        ) {
          withAnimation(reduceMotion ? nil : P5.snap) { controller.notchTab = .todos }
        }

        Spacer(minLength: 2)
        if store.remindersStore.authState.isAuthorized && watchedCalCount > 0 {
          Text("\(watchedCalCount)列表")
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(Color(white: 0.52))
            .lineLimit(1)
        }
      }
      .padding(.horizontal, 14)
      .frame(height: NotchController.tabsHeight)
      .overlay(alignment: .bottom) {
        Rectangle().fill(Color.white.opacity(0.12)).frame(height: 1)
      }

      Group {
        switch controller.notchTab {
        case .focus:
          focusTabListView(
            notchMails: notchMails,
            threads: threads,
            todayCount: todayCount,
            todoCount: todoCount,
            activity: activity
          )
        case .todos:
          todosTabListView(
            watchedTodos: watchedTodos,
            todayTodos: todayTodos,
            upcomingTodos: upcomingTodos,
            overdueCount: overdueCount
          )
        }
      }

      HStack(spacing: 6) {
        Text(footerSummaryText(
          count: count,
          mailCount: notchMails.count,
          groupCount: threads.count,
          todayCount: todayCount,
          todoCount: todoCount
        ))
          .font(.system(size: 10.5))
          .foregroundStyle(Color(white: 0.6))
          .lineLimit(1)
        Spacer()
        Button {
          if controller.notchTab == .todos {
            store.attentionGroupID = AttentionBrowser.pinnedTodosThreadID
            store.page = .attention
          } else if !notchMails.isEmpty && threads.isEmpty {
            store.attentionGroupID = AttentionBrowser.pinnedMailThreadID
            store.page = .attention
          } else {
            store.page = .attention
          }
          AppDelegate.shared?.showMain()
          controller.collapse()
        } label: {
          HStack(spacing: 4) { Text("打开主窗口"); Image(systemName: "play.fill").font(.system(size: 7)) }
            .font(P5.heavy(11)).foregroundStyle(.white).padding(.horizontal, 12).frame(height: 22)
            .background(P5.red, in: P5Slant(slant: 0.08))
        }.buttonStyle(.plain)
      }.padding(.horizontal, 16).frame(height: NotchController.footerHeight)
        .overlay(alignment: .top) { Rectangle().fill(Color(white: 0.11)).frame(height: 2) }
    }
    .background(P5Backdrop())
    .overlay {
      P5CutIn(
        active: activity.phase == .attention,
        definite: threads.first.map { thread in
          thread.entries.contains { thread.tags(for: $0).contains(where: \.definite) }
        } ?? false,
        hasNewMail: !notchMails.isEmpty && threads.isEmpty
      )
    }
    .animation(reduceMotion ? nil : .timingCurve(0.7, 0, 0.2, 1, duration: 0.36), value: threads.map(\.id))
    .animation(reduceMotion ? nil : .timingCurve(0.7, 0, 0.2, 1, duration: 0.32), value: notchMails.map(\.id))
    .onChange(of: count) { old, new in
      guard new > old, !reduceMotion else { return }
      withAnimation(P5.pop) { bump = true }
      Task { try? await Task.sleep(nanoseconds: 260_000_000); withAnimation(P5.pop) { bump = false } }
    }
    // 收起时内容仍在排版（以便测量高度），但不暴露给辅助功能、不接收点击。
    .accessibilityHidden(!controller.contentVisible)
    .allowsHitTesting(controller.contentVisible)
  }

  private func footerSummaryText(
    count: Int,
    mailCount: Int,
    groupCount: Int,
    todayCount: Int,
    todoCount: Int
  ) -> String {
    if controller.notchTab == .todos {
      return "今日必做 \(todayCount) · 全部待处理 \(todoCount) · EventKit 实时同步"
    }
    if mailCount > 0 {
      return "新邮件 \(mailCount) · 微信 \(groupCount) 群 · 今 \(todayCount) / 待 \(todoCount)"
    }
    return "待阅 \(count) · \(groupCount) 个群 · 今 \(todayCount) / 待 \(todoCount)"
  }

  @ViewBuilder
  private func focusTabListView(
    notchMails: [MailRecord],
    threads: [AttentionThread],
    todayCount: Int,
    todoCount: Int,
    activity: IslandActivity
  ) -> some View {
    if notchMails.isEmpty && threads.isEmpty {
      VStack(spacing: 10) {
        Text("新消息已清空").font(P5.heavy(20)).foregroundStyle(.black)
          .padding(.horizontal, 14).padding(.vertical, 5)
          .background { ZStack { P5.red.offset(x: 5, y: 5); Color.white } }
          .rotationEffect(.degrees(-3))
        Text(todayCount > 0
             ? "今天还有 \(todayCount) 项必做待办（共 \(todoCount) 项未完成），点击上方「今日必做」可直接处理"
             : "今日待办已清零，全部未完成待办 \(todoCount) 项")
          .font(.system(size: 11))
          .foregroundStyle(Color(white: 0.64))
          .multilineTextAlignment(.center)
          .padding(.horizontal, 18)
      }.frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      let updating = Set(activity.summaries.map(\.group))
      ScrollView {
        LazyVStack(spacing: 13) {
          ForEach(Array(notchMails.enumerated()), id: \.element.id) { index, mail in
            NotchMailCard(mail: mail, index: index) {
              store.attentionGroupID = AttentionBrowser.pinnedMailThreadID
              store.page = .attention
              AppDelegate.shared?.showMain()
              controller.collapse()
            }
            .transition(reduceMotion ? .opacity : .asymmetric(
              insertion: .move(edge: .leading).combined(with: .opacity), removal: .opacity))
          }
          ForEach(Array(threads.enumerated()), id: \.element.id) { index, thread in
            NotchThreadRow(thread: thread, index: index + notchMails.count, updating: updating.contains(thread.id)) {
              store.attentionGroupID = thread.id
              store.page = .attention
              AppDelegate.shared?.showMain()
              controller.collapse()
            }
            .transition(reduceMotion ? .opacity : .asymmetric(
              insertion: .move(edge: .leading).combined(with: .opacity), removal: .opacity))
          }
        }
        .padding(.leading, 16).padding(.trailing, 20).padding(.top, 8).padding(.bottom, 14)
        // 直接在测量视图内回报高度：preference 在这个宿主中不能从 ScrollView 内容向外传递。
        .background(GeometryReader { proxy in
          Color.clear
            .onAppear { controller.listMeasured(proxy.size.height) }
            .onChange(of: proxy.size.height) { _, height in controller.listMeasured(height) }
        })
      }
      .id(NotchTab.focus)
      .scrollIndicators(.never)
    }
  }

  @ViewBuilder
  private func todosTabListView(
    watchedTodos: [ReminderItem],
    todayTodos: [ReminderItem],
    upcomingTodos: [ReminderItem],
    overdueCount: Int
  ) -> some View {
    if !store.remindersStore.authState.isAuthorized {
      VStack(spacing: 10) {
        Text("需授权提醒事项").font(P5.heavy(17)).foregroundStyle(.black)
          .padding(.horizontal, 12).padding(.vertical, 4)
          .background { ZStack { P5.red.offset(x: 4, y: 4); Color.white } }
          .rotationEffect(.degrees(-2))
        Text("授权读取本机提醒事项后，即可在刘海中按「今天就要处理完」与「后续待处理」直接勾选。")
          .font(.system(size: 11))
          .foregroundStyle(Color(white: 0.65))
          .multilineTextAlignment(.center)
          .padding(.horizontal, 18)
        Button {
          if store.remindersStore.authState == .notDetermined {
            Task { await store.remindersStore.requestAccess() }
          } else {
            store.remindersStore.openSystemRemindersPrivacySettings()
          }
        } label: {
          Text(store.remindersStore.authState == .notDetermined ? "授权读取提醒事项" : "打开系统权限设置")
            .font(P5.heavy(11))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(P5.red, in: P5Slant(slant: 0.08))
        }
        .buttonStyle(.plain)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else if watchedTodos.isEmpty {
      VStack(spacing: 10) {
        Text("今 0 · 待 0 全部完成").font(P5.heavy(19)).foregroundStyle(.black)
          .padding(.horizontal, 14).padding(.vertical, 5)
          .background { ZStack { P5.red.offset(x: 5, y: 5); Color.white } }
          .rotationEffect(.degrees(-3))
        Text("所选提醒事项列表中的未完成待办已全部搞定！")
          .font(.system(size: 11))
          .foregroundStyle(Color(white: 0.64))
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 9) {
          // 第一层：🔥 今天就要处理完（含逾期）
          HStack(spacing: 6) {
            Text("🔥 今天就要处理完")
              .font(P5.heavy(10.5))
              .foregroundStyle(.white)
              .padding(.horizontal, 8)
              .padding(.vertical, 3)
              .background(todayTodos.isEmpty ? Color(red: 0.086, green: 0.639, blue: 0.290) : P5.red, in: P5Slant(slant: 0.08))
            if overdueCount > 0 {
              Text("含逾期 \(overdueCount)")
                .font(.system(size: 9.5, weight: .black))
                .foregroundStyle(P5.warn)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.white.opacity(0.12))
            }
            Spacer()
            Text("\(todayTodos.count) 项")
              .font(P5.numeral(10.5))
              .foregroundStyle(todayTodos.isEmpty ? Color(red: 0.427, green: 0.851, blue: 0.557) : .white)
          }

          if todayTodos.isEmpty {
            HStack(spacing: 8) {
              Text("✓")
                .font(.system(size: 12, weight: .black))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(Color(red: 0.086, green: 0.639, blue: 0.290))
              Text("今日必做已清零！以下为明天及后续待处理事项。")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(Color(red: 0.427, green: 0.851, blue: 0.557))
              Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(red: 0.086, green: 0.639, blue: 0.290).opacity(0.14))
            .overlay(Rectangle().stroke(Color(red: 0.086, green: 0.639, blue: 0.290).opacity(0.55), lineWidth: 1))
          } else {
            ForEach(todayTodos) { item in
              NotchTodoRow(
                item: item,
                displayInfo: store.remindersStore.rowDisplayInfo(for: item.id),
                urgentTier: true,
                onToggleComplete: {
                  Task { await store.remindersStore.toggleComplete(item.id) }
                },
                onOpenMailLink: {
                  store.remindersStore.openURL(for: item.urlString)
                },
                onInspectInMain: {
                  store.inspectReminder(item.id)
                  AppDelegate.shared?.showMain()
                  controller.collapse()
                }
              )
            }
          }

          // 第二层：📋 后续待处理（明天及以后 / 无日期）
          if !upcomingTodos.isEmpty {
            HStack(spacing: 6) {
              Text("📋 后续待处理 · 明天及以后")
                .font(P5.heavy(10))
                .foregroundStyle(Color(white: 0.82))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color(white: 0.16), in: P5Slant(slant: 0.08))
              Spacer()
              Text("\(upcomingTodos.count) 项")
                .font(P5.numeral(10.5))
                .foregroundStyle(Color(white: 0.62))
            }
            .padding(.top, 4)

            ForEach(upcomingTodos) { item in
              NotchTodoRow(
                item: item,
                displayInfo: store.remindersStore.rowDisplayInfo(for: item.id),
                urgentTier: false,
                onToggleComplete: {
                  Task { await store.remindersStore.toggleComplete(item.id) }
                },
                onOpenMailLink: {
                  store.remindersStore.openURL(for: item.urlString)
                },
                onInspectInMain: {
                  store.inspectReminder(item.id)
                  AppDelegate.shared?.showMain()
                  controller.collapse()
                }
              )
            }
          }
        }
        .padding(.leading, 16).padding(.trailing, 20).padding(.top, 8).padding(.bottom, 14)
        .background(GeometryReader { proxy in
          Color.clear
            .onAppear { controller.listMeasured(proxy.size.height) }
            .onChange(of: proxy.size.height) { _, height in controller.listMeasured(height) }
        })
      }
      .id(NotchTab.todos)
      .scrollIndicators(.never)
    }
  }
}

/// 刘海内的双层未完成待办紧凑行（今日必做红框强调 / 后续待处理次级纸卡 + 右键菜单）。
private struct NotchTodoRow: View {
  @Environment(AppStore.self) private var store
  let item: ReminderItem
  let displayInfo: ReminderRowDisplayInfo?
  var urgentTier: Bool = true
  let onToggleComplete: () -> Void
  let onOpenMailLink: () -> Void
  let onInspectInMain: () -> Void

  @State private var checkHover = false

  var body: some View {
    let calColor = displayInfo?.listColor ?? P5.red
    let calTitle = displayInfo?.calendarTitle ?? "提醒事项"
    let isOverdue = displayInfo?.isOverdue ?? item.isOverdue()
    let dueText = displayInfo?.dueBadgeText ?? item.compactDueBadgeText()

    HStack(spacing: 9) {
      Button(action: onToggleComplete) {
        ZStack {
          Circle()
            .fill(checkHover ? calColor.opacity(0.18) : Color.white)
            .frame(width: 16, height: 16)
          Circle()
            .stroke(urgentTier ? P5.red : calColor, lineWidth: 2)
            .frame(width: 16, height: 16)
          if checkHover {
            Image(systemName: "checkmark")
              .font(.system(size: 8.5, weight: .black))
              .foregroundStyle(urgentTier ? P5.red : calColor)
          }
        }
      }
      .buttonStyle(.plain)
      .onHover { checkHover = $0 }
      .help("点击直接完成该待办")

      VStack(alignment: .leading, spacing: 3) {
        Text(item.title)
          .font(.system(size: 11.8, weight: .heavy))
          .foregroundStyle(P5.ink)
          .lineLimit(1)

        HStack(spacing: 6) {
          HStack(spacing: 4) {
            Circle().fill(calColor).frame(width: 6, height: 6)
            Text(calTitle)
          }
          if isOverdue {
            Text("已逾期")
              .font(.system(size: 9.5, weight: .black))
              .foregroundStyle(.white)
              .padding(.horizontal, 4.5)
              .padding(.vertical, 0.5)
              .background(P5.red)
          }
          if let dueText {
            Text("📅 \(dueText)")
              .font(.system(size: 10, weight: urgentTier ? .bold : .regular))
              .foregroundStyle(urgentTier ? P5.red : Color(white: 0.38))
              .monospacedDigit()
          }
          if item.priority == .high {
            Text("!!!")
              .font(P5.numeral(10))
              .foregroundStyle(P5.red)
          }
        }
        .font(.system(size: 10))
        .foregroundStyle(Color(white: 0.38))
        .lineLimit(1)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .contentShape(Rectangle())
      .onTapGesture(count: 2, perform: onInspectInMain)
      .onTapGesture(count: 1, perform: onInspectInMain)

      if item.isMailLink {
        Button(action: onOpenMailLink) {
          Text("✉️ 原邮件")
            .font(.system(size: 10, weight: .heavy))
            .foregroundStyle(P5.ink)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(Color.white)
            .overlay(Rectangle().stroke(Color.black, lineWidth: 1.2))
        }
        .buttonStyle(.plain)
        .help("通过 message:// 打开对应 Apple Mail 原邮件")
      } else if item.isWeChatLink {
        Button(action: onOpenMailLink) {
          Text("💬 原消息")
            .font(.system(size: 10, weight: .heavy))
            .foregroundStyle(P5.ink)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(Color.white)
            .overlay(Rectangle().stroke(Color.black, lineWidth: 1.2))
        }
        .buttonStyle(.plain)
        .help("在主窗口定位该备忘对应的微信群聊消息与摘要")
      }
    }
    .padding(.leading, urgentTier ? 13 : 11)
    .padding(.trailing, 11)
    .padding(.vertical, 8)
    .background {
      ZStack {
        Rectangle()
          .fill(urgentTier ? P5.red : Color(white: 0.25))
          .offset(x: 3, y: 3)
        Rectangle()
          .fill(urgentTier ? Color.white : P5.paper)
        if urgentTier {
          HStack(spacing: 0) {
            Rectangle().fill(P5.red).frame(width: 4)
            Spacer(minLength: 0)
          }
        }
        Rectangle().stroke(Color.black, lineWidth: 1.5)
      }
    }
    .contextMenu {
      Button("✓ 标记为已完成", action: onToggleComplete)
      Button("在主窗口打开详情检查器", action: onInspectInMain)
      Divider()
      Menu("快速改期") {
        ForEach([ReminderDuePreset.today, .today18, .tomorrow09, .friday18, .nextMonday09]) { preset in
          Button(preset.displayName) {
            Task { await store.remindersStore.applyDuePreset(preset, to: item.id) }
          }
        }
        Divider()
        Button("清除提醒日期") {
          Task { await store.remindersStore.applyDuePreset(.noDate, to: item.id) }
        }
      }
      Menu("设置优先级") {
        ForEach([ReminderPriority.high, .medium, .low, .none]) { p in
          Button(p.filterDisplayName) {
            Task { await store.remindersStore.setPriority(p, for: item.id) }
          }
        }
      }
      if item.isMailLink {
        Button("✉️ 在 Apple Mail 打开原邮件", action: onOpenMailLink)
      } else if item.isWeChatLink {
        Button("💬 在主窗口定位微信群消息", action: onOpenMailLink)
      }
      Button("复制待办标题") {
        P5Clipboard.copy(item.title)
      }
      Divider()
      Button("删除此待办", role: .destructive) {
        Task { await store.remindersStore.deleteReminder(item.id) }
      }
    }
  }
}

/// 刘海内的新到邮件纯摘要三键决策卡片（无分类标签 + 默认「今天」时间选择器 + 添加/暂不处理/忽略 + 右键菜单）。
private struct NotchMailCard: View {
  @Environment(AppStore.self) var store
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let mail: MailRecord
  let index: Int
  let onOpenInMain: () -> Void

  @State private var selectedPreset: ReminderDuePreset? = nil
  @State private var leaving = false
  @State private var stampLabel = "已处理"
  @State private var addHover = false
  @State private var deferHover = false
  @State private var ignoreHover = false

  private var inferredDue: InferredReminderDue? {
    mail.inferredDue()
  }

  private var hasSpecificInferredDue: Bool {
    inferredDue?.isMoreSpecificThanToday() == true
  }

  private var senderText: String {
    let name = mail.senderName.trimmingCharacters(in: .whitespacesAndNewlines)
    return name.isEmpty ? mail.senderEmail : name
  }

  private var targetCalendarTitle: String {
    let explicit = mail.todos.first?.targetCalendarID
    if let resolved = store.remindersStore.resolvedMailTargetCalendarID(explicit: explicit),
       let cal = store.remindersStore.calendar(for: resolved) {
      return cal.title
    }
    return "邮件待办"
  }

  private func compactPresetLabel(_ preset: ReminderDuePreset) -> String {
    switch preset {
    case .today: return "今天"
    case .today18: return "18:00"
    case .tomorrow09: return "明早"
    case .friday18: return "周五"
    case .nextMonday09: return "下周一"
    case .noDate: return "无日期"
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        Text("✉️ 新邮件")
          .font(P5.heavy(9.5))
          .foregroundStyle(.white)
          .padding(.horizontal, 6)
          .padding(.vertical, 3)
          .background(P5.red, in: P5Slant(slant: 0.10))
          .fixedSize()

        Text(senderText)
          .font(.system(size: 11.5, weight: .heavy))
          .foregroundStyle(P5.ink)
          .lineLimit(1)

        if !mail.accountName.isEmpty {
          Text(mail.accountName)
            .font(.system(size: 9.5, weight: .bold))
            .foregroundStyle(Color(white: 0.45))
            .lineLimit(1)
        }

        Spacer(minLength: 4)

        Text(mail.receivedAt, format: .dateTime.hour().minute())
          .font(P5.numeral(10.5))
          .foregroundStyle(Color(white: 0.4))
          .fixedSize()
      }

      Text(mail.subject)
        .font(.system(size: 12.5, weight: .black))
        .foregroundStyle(P5.ink)
        .lineLimit(2)
        .lineSpacing(2)
        .fixedSize(horizontal: false, vertical: true)
        .onTapGesture(perform: onOpenInMain)

      Text(mail.summary)
        .font(.system(size: 11.5))
        .foregroundStyle(Color(white: 0.2))
        .lineSpacing(2.5)
        .fixedSize(horizontal: false, vertical: true)
        .onTapGesture(perform: onOpenInMain)

      if let firstTodo = mail.todos.first {
        HStack(alignment: .top, spacing: 6) {
          Text("待办")
            .font(.system(size: 10.5, weight: .black))
            .foregroundStyle(P5.red)
            .fixedSize()
          Text(mail.todos.count > 1 ? "\(firstTodo.title)（共 \(mail.todos.count) 项）" : firstTodo.title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(P5.ink)
            .lineLimit(2)
            .frame(maxWidth: .infinity, alignment: .leading)
          Text("→ \(targetCalendarTitle)")
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(Color(white: 0.4))
            .fixedSize()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.white)
        .overlay(
          Rectangle()
            .stroke(style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            .foregroundStyle(Color(white: 0.65))
        )
      }

      // 智能推断时间（优先）+ 快捷提醒时间选择条（无推断时默认今天）
      HStack(spacing: 4) {
        Text("⏰ 提醒")
          .font(.system(size: 9.8, weight: .heavy))
          .foregroundStyle(Color(white: 0.36))
          .fixedSize()

        if let inferred = inferredDue, inferred.isMoreSpecificThanToday() {
          let isSelected = selectedPreset == nil
          Button {
            selectedPreset = nil
          } label: {
            Text(inferred.smartBadgeLabel())
              .font(.system(size: 9.8, weight: isSelected ? .black : .bold))
              .foregroundStyle(isSelected ? Color.white : P5.red)
              .padding(.horizontal, 6.5)
              .padding(.vertical, 2.5)
              .background(isSelected ? P5.red : Color.white)
              .overlay(Rectangle().stroke(isSelected ? Color.black : P5.red, lineWidth: 1))
          }
          .buttonStyle(.plain)
          .help("根据邮件内容自动推断的提醒时间")
        }

        ForEach(ReminderDuePreset.quickAddPresets) { preset in
          let isSelected = hasSpecificInferredDue
            ? (selectedPreset == preset)
            : ((selectedPreset ?? .today) == preset)
          Button {
            selectedPreset = preset
          } label: {
            Text(compactPresetLabel(preset))
              .font(.system(size: 9.8, weight: isSelected ? .black : .bold))
              .foregroundStyle(isSelected ? Color.white : P5.ink)
              .padding(.horizontal, 6.5)
              .padding(.vertical, 2.5)
              .background(isSelected ? P5.red : Color.white)
              .overlay(Rectangle().stroke(isSelected ? Color.black : Color(white: 0.72), lineWidth: 1))
          }
          .buttonStyle(.plain)
        }

        Spacer(minLength: 2)
      }
      .padding(.top, 1)

      Rectangle()
        .fill(Color.black.opacity(0.10))
        .frame(height: 1)
        .padding(.top, 1)

      HStack(spacing: 6) {
        Button {
          handleAddToReminders(preset: selectedPreset)
        } label: {
          Text("＋ 添加到待办事项")
            .font(.system(size: 10.5, weight: .heavy))
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background {
              ZStack {
                Rectangle().fill(addHover ? P5.red : Color.black).offset(x: 2, y: 2)
                Rectangle().fill(addHover ? Color.black : P5.red)
                Rectangle().stroke(Color.black, lineWidth: 1.4)
              }
            }
        }
        .buttonStyle(.plain)
        .onHover { addHover = $0 }

        Button(action: handleDefer) {
          Text("暂不处理")
            .font(.system(size: 10.5, weight: .heavy))
            .foregroundStyle(deferHover ? Color.black : Color.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(deferHover ? Color.white : P5.ink)
            .overlay(Rectangle().stroke(Color.black, lineWidth: 1.4))
        }
        .buttonStyle(.plain)
        .onHover { deferHover = $0 }
        .help("从刘海收起，保持在主窗口「邮件待办 → 暂不处理」")

        Button(action: handleIgnore) {
          Text("忽略")
            .font(.system(size: 10.5, weight: .heavy))
            .foregroundStyle(ignoreHover ? P5.ink : Color(white: 0.4))
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(ignoreHover ? Color(white: 0.9) : Color.clear)
            .overlay(Rectangle().stroke(ignoreHover ? Color.black : Color(white: 0.72), lineWidth: 1.2))
        }
        .buttonStyle(.plain)
        .onHover { ignoreHover = $0 }
        .help("将该邮件设为已忽略")

        Spacer(minLength: 2)

        Button {
          store.mailStore.openOriginalMail(mail)
        } label: {
          Text("↗ 打开邮件")
            .font(.system(size: 10.5, weight: .bold))
            .foregroundStyle(Color(red: 0.043, green: 0.420, blue: 0.796))
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .help("通过 message:// 在 Apple Mail 中打开原始邮件")
      }
    }
    .padding(.leading, 15)
    .padding(.trailing, 13)
    .padding(.vertical, 11)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background {
      ZStack {
        Rectangle().fill(P5.red).offset(x: 4, y: 4)
        Rectangle().fill(P5.paper)
        HStack(spacing: 0) {
          Rectangle().fill(P5.red).frame(width: 5)
          Spacer(minLength: 0)
        }
        Rectangle().stroke(Color.black, lineWidth: 1.5)
      }
      .rotationEffect(.degrees(index.isMultiple(of: 2) ? -0.35 : 0.35))
    }
    .overlay {
      Text(stampLabel)
        .font(P5.heavy(20))
        .foregroundStyle(P5.red)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Color.white.opacity(0.95))
        .overlay(Rectangle().stroke(P5.red, lineWidth: 3))
        .rotationEffect(.degrees(-13))
        .scaleEffect(leaving ? 1 : 1.8)
        .opacity(leaving ? 1 : 0)
        .allowsHitTesting(false)
    }
    .mask {
      GeometryReader { proxy in
        Rectangle()
          .offset(x: leaving ? proxy.size.width + 44 : 0)
          .animation(reduceMotion ? nil : .timingCurve(0.7, 0, 0.2, 1, duration: 0.28).delay(0.18), value: leaving)
      }
      .padding(-10)
    }
    .animation(reduceMotion ? nil : .spring(duration: 0.18, bounce: 0.45), value: leaving)
    .allowsHitTesting(!leaving)
    .contextMenu {
      if let inferred = inferredDue, inferred.isMoreSpecificThanToday() {
        Button("＋ 添加到待办（\(inferred.smartBadgeLabel())）") {
          handleAddToReminders(preset: nil)
        }
      } else {
        Button("＋ 添加到今日待办（默认今天）") {
          handleAddToReminders(preset: nil)
        }
      }
      Menu("指定时间添加到待办") {
        ForEach([ReminderDuePreset.today, .today18, .tomorrow09, .friday18, .nextMonday09, .noDate]) { preset in
          Button(preset.displayName) {
            handleAddToReminders(preset: preset)
          }
        }
      }
      Divider()
      Button("暂不处理（收起到邮件待办页）") {
        handleDefer()
      }
      Button("设为已忽略") {
        handleIgnore()
      }
      Divider()
      Button("↗ 在 Apple Mail 中打开原邮件") {
        store.mailStore.openOriginalMail(mail)
      }
      Button("在主窗口「邮件待办」中打开") {
        store.mailStore.selectedMailID = mail.id
        store.page = .mail
        AppDelegate.shared?.showMain()
        NotchController.shared?.collapse()
      }
      Button("复制 message:// 跳转链接") {
        P5Clipboard.copy(mail.messageURLString)
      }
      Button("复制邮件摘要") {
        P5Clipboard.copy(mail.summary)
      }
    }
    .accessibilityElement(children: .contain)
  }

  private func handleAddToReminders(preset: ReminderDuePreset?) {
    guard !leaving else { return }
    let mailID = mail.id
    Task { @MainActor in
      if store.remindersStore.authState == .notDetermined {
        await store.remindersStore.requestAccess()
      }
      guard store.remindersStore.authState.isAuthorized else {
        store.page = .reminders
        AppDelegate.shared?.showMain()
        NotchController.shared?.collapse()
        return
      }
      if reduceMotion {
        await store.mailStore.addMailToReminders(
          mailID: mailID,
          duePreset: preset,
          remindersStore: store.remindersStore
        )
        return
      }
      stampLabel = "已入待办"
      leaving = true
      try? await Task.sleep(nanoseconds: 440_000_000)
      await store.mailStore.addMailToReminders(
        mailID: mailID,
        duePreset: preset,
        remindersStore: store.remindersStore
      )
      var tx = Transaction()
      tx.disablesAnimations = true
      withTransaction(tx) { leaving = false }
    }
  }

  private func handleDefer() {
    guard !leaving else { return }
    let mailID = mail.id
    guard !reduceMotion else {
      store.mailStore.deferMail(mailID)
      return
    }
    stampLabel = "已收纳"
    leaving = true
    Task { @MainActor in
      try? await Task.sleep(nanoseconds: 440_000_000)
      store.mailStore.deferMail(mailID)
      var tx = Transaction()
      tx.disablesAnimations = true
      withTransaction(tx) { leaving = false }
    }
  }

  private func handleIgnore() {
    guard !leaving else { return }
    let mailID = mail.id
    guard !reduceMotion else {
      store.mailStore.ignoreMail(mailID)
      return
    }
    stampLabel = "已忽略"
    leaving = true
    Task { @MainActor in
      try? await Task.sleep(nanoseconds: 440_000_000)
      store.mailStore.ignoreMail(mailID)
      var tx = Transaction()
      tx.disablesAnimations = true
      withTransaction(tx) { leaving = false }
    }
  }
}

/// 新关注插播：红色斜横幅从左冲入、停留、从右冲出。减少动态效果时不播放。
private struct P5CutIn: View {
  let active: Bool
  let definite: Bool
  var hasNewMail = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var position: CGFloat = -1.3
  @State private var visible = false
  var body: some View {
    GeometryReader { proxy in
      if visible {
        Text(definite ? "有人找你！" : (hasNewMail ? "新邮件待办！" : "新的关注！"))
          .font(P5.heavy(26)).kerning(4).foregroundStyle(.white)
          .shadow(color: .black, radius: 0, x: 3, y: 3)
          .frame(width: proxy.size.width * 1.3, height: 60)
          .background(P5.red)
          .overlay(Rectangle().stroke(.black, lineWidth: 6))
          .padding(6).background(.white)
          .rotationEffect(.degrees(-8))
          .position(x: proxy.size.width / 2 + position * proxy.size.width, y: proxy.size.height * 0.45)
      }
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
    .onChange(of: active) { _, now in if now { play() } }
  }
  private func play() {
    guard !reduceMotion else { return }
    position = -1.3
    visible = true
    Task { @MainActor in
      withAnimation(.timingCurve(0.7, 0, 0.2, 1, duration: 0.26)) { position = 0 }
      try? await Task.sleep(nanoseconds: 900_000_000)
      withAnimation(.timingCurve(0.7, 0, 0.2, 1, duration: 0.26)) { position = 1.3 }
      try? await Task.sleep(nanoseconds: 300_000_000)
      visible = false
    }
  }
}

/// 群头像：黑色不规则块 + 首字；悬停时变红。
private struct NotchAvatar: View {
  let name: String
  let hot: Bool
  var body: some View {
    Text(String(name.prefix(1))).font(P5.heavy(13.5)).foregroundStyle(.white)
      .frame(width: 28, height: 28)
      .background(hot ? P5.red : .black, in: P5Shard())
      .accessibilityHidden(true)
  }
}

/// 一个群一张歪斜白卡：默认只显示最新一条摘要，其余折叠；悬停翻黑并出现「本群已阅」，
/// 点击后盖「已阅」印章、斜切移除。
private struct NotchThreadRow: View {
  @Environment(AppStore.self) var store
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let thread: AttentionThread
  let index: Int
  let updating: Bool
  let open: () -> Void
  @State private var hovering = false
  @State private var unfolded = false
  @State private var leaving = false
  @State private var sweep = false
  var body: some View {
    let latest = thread.entries[0]
    let latestSeed = store.memoSeed(for: latest, tags: thread.tags(for: latest))
    let linkedMemo = store.remindersStore.linkedReminder(forWeChatRecordID: latestSeed.recordID)
    let isAddingMemo = store.remindersStore.isAddingWeChatMemo(latestSeed.recordID)
    let older = thread.entries.count - 1
    let shown = unfolded ? thread.entries : [latest]
    let inverted = hovering && !leaving
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 9) {
        NotchAvatar(name: latest.groupName, hot: inverted)
        Text(latest.groupName).font(P5.heavy(13.5)).lineLimit(1)
        if thread.pendingCount > 1 {
          Text("×\(thread.pendingCount)").font(P5.numeral(11)).foregroundStyle(.white)
            .padding(.horizontal, 7).padding(.vertical, 2.5).background(P5.red, in: P5Slant(slant: 0.16))
        }
        if updating {
          HStack(spacing: 4) {
            Rectangle().fill(P5.red).frame(width: 6, height: 6).rotationEffect(.degrees(45))
              .opacity(sweep ? 0.2 : 1)
            Text("更新中").kerning(1)
          }.font(P5.heavy(10)).foregroundStyle(P5.red).transition(.opacity)
        }
        Spacer(minLength: 4)
        ZStack(alignment: .trailing) {
          HStack(spacing: 5) {
            if linkedMemo != nil {
              Text("已备忘")
                .font(.system(size: 9, weight: .heavy))
                .foregroundStyle(Color(red: 0.114, green: 0.514, blue: 0.282))
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(Color(red: 0.902, green: 0.957, blue: 0.925))
            }
            Text(latest.date, format: .dateTime.hour().minute()).font(P5.numeral(11))
              .foregroundStyle(inverted ? Color(white: 0.6) : Color(white: 0.4))
          }.opacity(inverted ? 0 : 1)

          HStack(spacing: 5) {
            Button {
              if let linkedMemo {
                store.inspectReminder(linkedMemo.id)
                AppDelegate.shared?.showMain()
                NotchController.shared?.collapse()
              } else {
                Task { await store.addWeChatMemo(latestSeed) }
              }
            } label: {
              Text(linkedMemo != nil ? "✓已备忘" : (isAddingMemo ? "备忘中" : "＋备忘"))
                .font(P5.heavy(10.5))
                .foregroundStyle(linkedMemo != nil ? Color(red: 0.153, green: 0.788, blue: 0.373) : Color.black)
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(linkedMemo != nil ? Color(white: 0.14) : Color.white, in: P5Slant(slant: 0.10))
                .overlay(
                  P5Slant(slant: 0.10)
                    .stroke(linkedMemo != nil ? Color(red: 0.153, green: 0.788, blue: 0.373) : Color.white, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .disabled(isAddingMemo)
            .help(linkedMemo != nil ? "在待办事项中查看该备忘并设置提醒时间" : "将本群最新待关注内容加入系统提醒事项备忘（不改变已阅状态）")

            Button(action: markRead) {
              Text("本群已阅").font(P5.heavy(11)).kerning(1).foregroundStyle(.white)
                .padding(.leading, 11).padding(.trailing, 14).frame(height: 22)
                .background(P5.red, in: P5Chevron(first: false))
            }.buttonStyle(.plain)
              .help("本群已阅，不改变微信未读").accessibilityLabel("本群已阅")
          }
          .opacity(inverted ? 1 : 0)
          .offset(x: inverted ? 0 : 8)
          .allowsHitTesting(inverted)
        }.frame(height: 24)
      }.frame(height: 28)
      VStack(alignment: .leading, spacing: 7) {
        ForEach(Array(shown.enumerated()), id: \.element.id) { offset, entry in
          entryView(entry, offset: offset, inverted: inverted)
        }
        if older > 0 {
          Button {
            withAnimation(reduceMotion ? nil : P5.snap) { unfolded.toggle() }
          } label: {
            HStack(spacing: 4) {
              Image(systemName: unfolded ? "arrowtriangle.up.fill" : "arrowtriangle.right.fill").font(.system(size: 7))
              Text(unfolded ? "收起较早摘要" : "还有 \(older) 条较早摘要")
            }.font(P5.heavy(10.5)).foregroundStyle(P5.red).contentShape(Rectangle())
          }.buttonStyle(.plain)
        }
      }
    }
    .foregroundStyle(inverted ? .white : P5.ink)
    .padding(.leading, 18).padding(.trailing, 16).padding(.vertical, 12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background {
      ZStack {
        // 红色错位阴影；悬停时加大并多一层白边。
        P5CardShape().fill(.white).offset(x: -3, y: -3).opacity(inverted ? 1 : 0)
        P5CardShape().fill(P5.red).offset(x: inverted ? 7 : 5, y: inverted ? 7 : 5)
        P5CardShape().fill(inverted ? Color.black : P5.paper)
        if updating && !reduceMotion {
          GeometryReader { proxy in
            LinearGradient(colors: [.clear, P5.red.opacity(0.22), .clear], startPoint: .leading, endPoint: .trailing)
              .frame(width: proxy.size.width * 0.4)
              .offset(x: sweep ? proxy.size.width : -proxy.size.width * 0.4)
          }.clipShape(P5CardShape())
        }
      }
      .rotationEffect(.degrees(index.isMultiple(of: 2) ? -0.5 : 0.6))
    }
    .overlay {
      Text("已阅").font(P5.heavy(22)).foregroundStyle(P5.red)
        .padding(.horizontal, 10).padding(.vertical, 4)
        .overlay(Rectangle().stroke(P5.red, lineWidth: 3))
        .rotationEffect(.degrees(-12))
        .scaleEffect(leaving ? 1 : 2).opacity(leaving ? 1 : 0)
        .allowsHitTesting(false)
    }
    .mask {
      // 斜切移除：遮罩从左向右收走。
      GeometryReader { proxy in
        Rectangle().offset(x: leaving ? proxy.size.width + 40 : 0)
          .animation(reduceMotion ? nil : .timingCurve(0.7, 0, 0.2, 1, duration: 0.3).delay(0.22), value: leaving)
      }.padding(-10)
    }
    .offset(x: hovering && !leaving ? -4 : 0)
    .contentShape(Rectangle())
    .onTapGesture(perform: open)
    .onHover { hovering = $0 }
    .contextMenu {
      if let linkedMemo {
        Button("✓ 在待办事项中查看已关联备忘") {
          store.inspectReminder(linkedMemo.id)
          AppDelegate.shared?.showMain()
          NotchController.shared?.collapse()
        }
        Menu("快速改期此备忘") {
          ForEach([ReminderDuePreset.today, .today18, .tomorrow09, .friday18, .nextMonday09]) { preset in
            Button(preset.displayName) {
              Task { await store.remindersStore.applyDuePreset(preset, to: linkedMemo.id) }
            }
          }
        }
      } else {
        let inferred = latestSeed.inferredDue
        if let inferred, inferred.isMoreSpecificThanToday() {
          Button("＋ 加入备忘（\(inferred.smartBadgeLabel())）") {
            Task { await store.addWeChatMemo(latestSeed) }
          }
        } else {
          Button("＋ 加入今日备忘（默认今天）") {
            Task { await store.addWeChatMemo(latestSeed) }
          }
        }
        Menu("指定时间加入备忘") {
          ForEach([ReminderDuePreset.today, .today18, .tomorrow09, .friday18, .nextMonday09, .noDate]) { preset in
            Button(preset.displayName) {
              Task { await store.addWeChatMemo(latestSeed, duePreset: preset) }
            }
          }
        }
      }
      Divider()
      Button("在主窗口「需要关注」中查看", action: open)
      Button("本群已阅（仅更新本地状态）", action: markRead)
      Button("复制最新摘要内容") {
        P5Clipboard.copy(latest.preview)
      }
    }
    .animation(reduceMotion ? nil : .spring(duration: 0.22, bounce: 0.4), value: hovering)
    .animation(reduceMotion ? nil : .spring(duration: 0.2, bounce: 0.5), value: leaving)
    .onAppear { startSweep() }
    .onChange(of: updating) { _, _ in startSweep() }
    .accessibilityElement(children: .contain)
    .accessibilityAddTraits(.isButton)
    .accessibilityLabel("\(latest.groupName)，\(thread.pendingCount) 条待关注\(updating ? "，正在更新" : "")")
    .accessibilityHint("在主窗口打开本群")
    .accessibilityAction { open() }
    .accessibilityAction(named: linkedMemo == nil ? "加入备忘" : "查看已入备忘") {
      if let linkedMemo {
        store.inspectReminder(linkedMemo.id)
        AppDelegate.shared?.showMain()
        NotchController.shared?.collapse()
      } else {
        Task { await store.addWeChatMemo(latestSeed) }
      }
    }
    .accessibilityAction(named: "本群已阅") { markRead() }
  }

  @ViewBuilder private func entryView(_ entry: AttentionEntry, offset: Int, inverted: Bool) -> some View {
    let tags = thread.tags(for: entry)
    let rail = unfolded && thread.entries.count > 1
    HStack(alignment: .top, spacing: 0) {
      if rail {
        Rectangle().fill(offset == 0 ? P5.red : (inverted ? Color(white: 0.35) : .black)).frame(width: 3).padding(.trailing, 9)
      }
      VStack(alignment: .leading, spacing: 3) {
        if rail {
          HStack(spacing: 6) {
            if offset == 0 {
              Text("NEW").font(P5.heavy(9)).kerning(1).foregroundStyle(.white)
                .padding(.horizontal, 5).padding(.vertical, 1.5)
                .background(inverted ? P5.red : .black, in: P5Slant(slant: 0.16)).rotationEffect(.degrees(-3))
            }
            Text(entry.date, format: .dateTime.hour().minute()).font(P5.numeral(10)).foregroundStyle(Color(white: 0.5))
          }
        }
        Text(entry.preview).font(.system(size: 11.8))
          .foregroundStyle(offset > 0 ? (inverted ? Color(white: 0.62) : Color(white: 0.4)) : (inverted ? Color(white: 0.93) : P5.ink))
          .lineSpacing(3).multilineTextAlignment(.leading)
          .fixedSize(horizontal: false, vertical: true)
        if !tags.isEmpty { P5Tags(tags: tags, inverted: inverted).padding(.top, 3) }
      }
    }.frame(maxWidth: .infinity, alignment: .leading)
  }

  private func markRead() {
    guard !leaving else { return }
    let selection = store.captureFocusSelection(thread.entries)
    guard !reduceMotion else { store.readFocusSelection(selection); return }
    leaving = true
    Task { @MainActor in
      try? await Task.sleep(nanoseconds: 540_000_000)
      store.readFocusSelection(selection)
      // 同群在动画期间可能新增待阅内容，保存失败也会保留原记录；幸存行必须恢复可见。
      var transaction = Transaction()
      transaction.disablesAnimations = true
      withTransaction(transaction) { leaving = false }
    }
  }
  private func startSweep() {
    guard updating, !reduceMotion else { sweep = false; return }
    sweep = false
    withAnimation(.linear(duration: 1.1).repeatForever(autoreverses: false)) { sweep = true }
  }
}
