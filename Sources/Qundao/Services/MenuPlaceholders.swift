import AppKit
import Combine

/// 刘海在目标屏幕上的避让几何目标。
struct NotchPlaceholderTarget: Equatable {
  let displayID: UInt32?
  let screenFrame: CGRect
  let hasNotch: Bool
  let notchWidth: CGFloat
  let padding: CGFloat
  /// 物理刘海右边缘（`NSScreen.auxiliaryTopRightArea.minX`）；无物理刘海屏幕为 `nil`。
  let physicalNotchRightX: CGFloat?

  init(displayID: UInt32?, screenFrame: CGRect, hasNotch: Bool, notchWidth: CGFloat,
       padding: CGFloat = 6, physicalNotchRightX: CGFloat? = nil) {
    self.displayID = displayID
    self.screenFrame = screenFrame
    self.hasNotch = hasNotch
    self.notchWidth = notchWidth
    self.padding = padding
    self.physicalNotchRightX = physicalNotchRightX
  }
}

/// 占位 `NSStatusItem` 所在系统窗口的瞬时位置快照。
struct StatusItemScreenSnapshot: Equatable {
  let itemFrame: CGRect
  let windowDisplayID: UInt32?
  let windowScreenFrame: CGRect
  let windowScreenHasNotch: Bool
  let isVisible: Bool
  /// 系统在 `NSStatusItem.length` 之外附加的 `NSStatusBarWindow` 外框宽度（例如 macOS 26 为 16pt）。
  let chromePadding: CGFloat

  init(itemFrame: CGRect, windowDisplayID: UInt32?, windowScreenFrame: CGRect,
       windowScreenHasNotch: Bool, isVisible: Bool, chromePadding: CGFloat = 0) {
    self.itemFrame = itemFrame
    self.windowDisplayID = windowDisplayID
    self.windowScreenFrame = windowScreenFrame
    self.windowScreenHasNotch = windowScreenHasNotch
    self.isVisible = isVisible
    self.chromePadding = max(0, chromePadding)
  }
}

/// 自动贴合刘海占位的当前几何状态，用于在设置页向用户反馈。
enum PlaceholderAlignmentState: Equatable {
  case idle
  case aligned
  case rightOverlap
  case passedLeft
  case clampedToMax
  case waitingForTargetScreen
}

/// 菜单栏占位宽度的纯几何计算器（无 AppKit 副作用，便于完整单元测试）。
enum NotchPlaceholderGeometry {
  static let minWidth: CGFloat = 24
  static let arrangingWidth: CGFloat = 58
  static let hysteresis: CGFloat = 2
  /// 物理刘海右边缘内缩安全余量，避免 `NSStatusItem` 左边缘触碰物理刘海而被 macOS 直接隐藏。
  static let physicalNotchSafeMargin: CGFloat = 8

  struct Resolution: Equatable {
    let width: CGFloat
    let state: PlaceholderAlignmentState
    let keepPrevious: Bool
  }

  /// 物理刘海屏右侧状态栏可用区的硬左边界；无物理刘海屏返回 `nil`。
  static func physicalNotchLeftBound(for target: NotchPlaceholderTarget) -> CGFloat? {
    guard target.hasNotch else { return nil }
    let rightX = target.physicalNotchRightX ?? (target.screenFrame.midX + 95)
    return rightX + physicalNotchSafeMargin
  }

  /// 无实时快照或跨屏保底时使用的初始宽度。
  /// 物理刘海屏先以 `minWidth` 轻量采样真实右边缘坐标，随后在首轮测量中一步到位撑开，避免启动瞬间撞上物理刘海导致坐标失真。
  static func fallbackWidth(for target: NotchPlaceholderTarget) -> CGFloat {
    if target.hasNotch {
      return minWidth
    }
    return max(minWidth, ceil(target.notchWidth))
  }

  static func resolve(target: NotchPlaceholderTarget, snapshot: StatusItemScreenSnapshot?,
                      previousWidth: CGFloat? = nil) -> Resolution {
    let fallback = fallbackWidth(for: target)
    guard let snapshot, snapshot.windowScreenFrame.width > 0 else {
      return Resolution(width: previousWidth ?? fallback, state: .idle, keepPrevious: false)
    }

    let effectiveRightEdge: CGFloat
    let sameScreen = target.displayID != nil && snapshot.windowDisplayID != nil
      && target.displayID == snapshot.windowDisplayID
    if sameScreen || (target.displayID == nil && target.screenFrame == snapshot.windowScreenFrame) {
      effectiveRightEdge = snapshot.itemFrame.maxX
    } else if !target.hasNotch && !snapshot.windowScreenHasNotch {
      // 两块无物理刘海屏幕上的状态栏图标相对右边缘偏移一致，可安全映射。
      let rightOffset = snapshot.windowScreenFrame.maxX - snapshot.itemFrame.maxX
      effectiveRightEdge = target.screenFrame.maxX - rightOffset
    } else {
      // 跨屏且涉及物理刘海时，系统菜单栏在刘海处会跳格，保留上一次同屏测得的有效宽度。
      return Resolution(width: previousWidth ?? fallback, state: .waitingForTargetScreen, keepPrevious: true)
    }

    let avoidMinX = target.screenFrame.midX - target.notchWidth / 2 - target.padding
    let avoidMaxX = target.screenFrame.midX + target.notchWidth / 2 + target.padding
    let chromeExtra = ceil(snapshot.chromePadding)

    // 物理刘海屏（MacBook 内置屏）：所有 NSStatusItem 仅能在物理刘海右侧（auxiliaryTopRightArea）排布，
    // 单个状态项一旦向左越过物理刘海右边缘会被 macOS 立即隐藏，因此窗口左边界只能贴合到物理刘海右边缘外侧，
    // 占满群岛右翼下方的右侧菜单栏区域，并扣除 NSStatusBarWindow 的系统外框附加边距 chromeExtra。
    if let rightBarMinX = physicalNotchLeftBound(for: target) {
      if effectiveRightEdge <= rightBarMinX {
        return Resolution(width: minWidth, state: .rightOverlap, keepPrevious: false)
      }
      let neededWindowWidth = floor(effectiveRightEdge - rightBarMinX)
      let neededLength = neededWindowWidth - chromeExtra
      let width = max(minWidth, neededLength)
      let state: PlaceholderAlignmentState = effectiveRightEdge < avoidMaxX ? .rightOverlap : .aligned
      return Resolution(width: width, state: state, keepPrevious: false)
    }

    if effectiveRightEdge <= avoidMinX {
      return Resolution(width: minWidth, state: .passedLeft, keepPrevious: false)
    }

    let leftMenuReserve = min(260, target.screenFrame.width * 0.25)
    let spaceToLeftReserve = max(minWidth, effectiveRightEdge - (target.screenFrame.minX + leftMenuReserve) - chromeExtra)
    let maxSafeWidth = min(max(target.notchWidth + target.padding * 2 - chromeExtra, target.screenFrame.width * 0.48),
                           spaceToLeftReserve)

    let needed = ceil(effectiveRightEdge - avoidMinX) - chromeExtra
    if needed > maxSafeWidth {
      return Resolution(width: max(minWidth, floor(maxSafeWidth)), state: .clampedToMax, keepPrevious: false)
    }
    let width = max(minWidth, needed)
    let state: PlaceholderAlignmentState = effectiveRightEdge < avoidMaxX ? .rightOverlap : .aligned
    return Resolution(width: width, state: state, keepPrevious: false)
  }

  /// 带滞后阈值的平滑判定，避免 1pt 抖动触发递归布局。
  static func shouldApply(current: CGFloat, target: CGFloat) -> Bool {
    abs(current - target) >= hysteresis
  }
}

@MainActor final class MenuPlaceholders: NSObject, ObservableObject {
  static let shared = MenuPlaceholders()
  private let key = "群岛.菜单栏占位图标"
  private var items: [String: NSStatusItem] = [:]
  // 旧版已摆好的小图标保持原尺寸，只有新添加的占位项跟随刘海。
  private let wideKey = "群岛.等宽占位图标"
  private var wideIDs: Set<String>
  private let widthKey = "群岛.占位图标自定宽度"
  @Published private(set) var customWidth: CGFloat?
  @Published private var compactWidth: CGFloat = 242
  @Published private(set) var adaptiveWidth: CGFloat?
  @Published private(set) var alignmentState: PlaceholderAlignmentState = .idle
  @Published private(set) var isArranging = false

  var hasWidePlaceholders: Bool { !wideIDs.isEmpty }
  var width: CGFloat { customWidth ?? adaptiveWidth ?? compactWidth }

  private static let placeholderGlyphImage: NSImage? = {
    let image = NSImage(systemSymbolName: "circle.bottomhalf.filled", accessibilityDescription: "群岛占位图标")
    image?.isTemplate = true
    return image
  }()

  private var ids: [String]
  private let defaults: UserDefaults
  private var editingWidth = false
  private var savedWidth: CGFloat?
  private var resizeWorkItem: DispatchWorkItem?
  private var target: NotchPlaceholderTarget?
  private var windowObservers: [String: [NSObjectProtocol]] = [:]
  private var workspaceObserver: NSObjectProtocol?
  private var lastResolvedWidths: [String: CGFloat] = [:]
  private var visibilityBackoffByApp: [String: [String: CGFloat]] = [:]
  private var visibilityRetryCount = 0
  private var currentFrontAppKey: String

  nonisolated private static func resolveFrontAppKey(bundleID: String?, localizedName: String?) -> String {
    if let bundleID, !bundleID.isEmpty {
      return bundleID
    }
    if let localizedName, !localizedName.isEmpty {
      return localizedName
    }
    return "_default_"
  }

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    ids = defaults.stringArray(forKey: key) ?? []
    wideIDs = Set(defaults.stringArray(forKey: wideKey) ?? [])
    customWidth = (defaults.object(forKey: widthKey) as? NSNumber).map { CGFloat($0.doubleValue) }
    let frontApp = NSWorkspace.shared.frontmostApplication
    currentFrontAppKey = Self.resolveFrontAppKey(
      bundleID: frontApp?.bundleIdentifier,
      localizedName: frontApp?.localizedName
    )
    super.init()
    savedWidth = customWidth
    for id in ids { install(id) }
    workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { [weak self] notification in
      let activatedApp = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
      let appKey = Self.resolveFrontAppKey(
        bundleID: activatedApp?.bundleIdentifier,
        localizedName: activatedApp?.localizedName
      )
      Task { @MainActor [weak self] in
        guard let self else { return }
        // 按前台 App 独立记忆菜单栏安全上限：切换到菜单较短的 App 可恢复全宽，切回多菜单 App 直接命中已收敛上限不闪烁。
        self.currentFrontAppKey = appKey
        self.visibilityRetryCount = 0
        self.scheduleResize(delayMs: 120)
      }
    }
  }

  deinit {
    for observers in windowObservers.values {
      for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }
    if let workspaceObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
    }
  }

  func add() {
    let id = UUID().uuidString
    wideIDs.insert(id)
    defaults.set(Array(wideIDs), forKey: wideKey)
    install(id)
    ids.append(id)
    defaults.set(ids, forKey: key)
    scheduleResize(delayMs: 50)
  }

  /// 兼容旧入口：仅更新刘海宽度（用于单测或无屏幕上下文时）。
  func resize(to width: CGFloat) {
    guard compactWidth != width else { return }
    compactWidth = width
    if let existing = target {
      target = NotchPlaceholderTarget(displayID: existing.displayID, screenFrame: existing.screenFrame,
                                      hasNotch: existing.hasNotch, notchWidth: width, padding: existing.padding,
                                      physicalNotchRightX: existing.physicalNotchRightX)
    }
    if customWidth == nil { scheduleResize(delayMs: 16) }
  }

  /// 由 `NotchController` 同步目标屏幕几何与常态刘海宽度。
  func updateTarget(_ newTarget: NotchPlaceholderTarget?) {
    let changed = newTarget != target
    target = newTarget
    if let newTarget {
      let fallback = NotchPlaceholderGeometry.fallbackWidth(for: newTarget)
      if compactWidth != fallback {
        compactWidth = fallback
      }
    }
    guard changed else { return }
    visibilityBackoffByApp.removeAll()
    visibilityRetryCount = 0
    if customWidth == nil { scheduleResize(delayMs: 40) }
  }

  /// 切换「摆放占位图标」模式：摆放时显形并锁定紧凑宽度便于 ⌘ 拖动，关闭后隐形并自动贴合刘海。
  func setArranging(_ arranging: Bool) {
    guard isArranging != arranging else { return }
    isArranging = arranging
    updatePlaceholderAppearance()
    if arranging {
      applyLengthsImmediately()
    } else {
      visibilityBackoffByApp.removeAll()
      visibilityRetryCount = 0
      scheduleResize(delayMs: 60)
    }
  }

  func setCustomWidth(_ value: CGFloat?) {
    let next = value.map { max(NotchPlaceholderGeometry.minWidth, $0.rounded()) }
    guard next != customWidth else { return }
    customWidth = next
    if next != nil {
      adaptiveWidth = nil
      alignmentState = .idle
    }
    visibilityBackoffByApp.removeAll()
    visibilityRetryCount = 0
    scheduleResize(delayMs: 16)
    if !editingWidth { saveWidth() }
  }

  func editingChanged(_ editing: Bool) {
    editingWidth = editing
    if !editing { saveWidth() }
  }

  func saveWidth() {
    guard customWidth != savedWidth else { return }
    if let customWidth { defaults.set(Double(customWidth), forKey: widthKey) }
    else { defaults.removeObject(forKey: widthKey) }
    savedWidth = customWidth
  }

  private var isUserDraggingStatusItem: Bool {
    NSEvent.modifierFlags.contains(.command) && (NSEvent.pressedMouseButtons & 1) != 0
  }

  private func scheduleResize(delayMs: Int = 80) {
    guard !items.isEmpty, !wideIDs.isEmpty else {
      adaptiveWidth = nil
      alignmentState = .idle
      return
    }
    resizeWorkItem?.cancel()
    let work = DispatchWorkItem { [weak self] in
      self?.applyLengthsImmediately()
    }
    resizeWorkItem = work
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
  }

  private func applyLengthsImmediately() {
    guard !items.isEmpty, !wideIDs.isEmpty else {
      adaptiveWidth = nil
      alignmentState = .idle
      return
    }
    if isUserDraggingStatusItem {
      scheduleResize(delayMs: 120)
      return
    }

    // 手动固定宽度模式：所有宽占位图标统一设为 customWidth。
    if let customWidth {
      for id in wideIDs {
        if let item = items[id] {
          if !item.isVisible { item.isVisible = true }
          if item.length != customWidth { item.length = customWidth }
        }
      }
      return
    }

    // 摆放模式：临时锁定为紧凑宽度，避免拖动时图标反复伸缩甩手。
    if isArranging {
      let arrangingWidth = NotchPlaceholderGeometry.arrangingWidth
      for id in wideIDs {
        if let item = items[id] {
          if !item.isVisible { item.isVisible = true }
          if item.length != arrangingWidth { item.length = arrangingWidth }
        }
      }
      return
    }

    // 原生物理刘海屏（MacBook 内置屏）：刘海已停靠在物理刘海左侧、展开态自动下移，右侧状态栏零遮挡；
    // 自动隐藏宽占位图标（占 0pt 且保留排序位置），切回外置无刘海显示器时自动恢复生效。
    if let target, target.hasNotch {
      for id in wideIDs {
        if let item = items[id], item.isVisible {
          item.isVisible = false
        }
      }
      adaptiveWidth = nil
      alignmentState = .idle
      visibilityRetryCount = 0
      return
    }

    // 自动适应模式（外置无刘海屏）：根据每个占位图标在屏幕上的实时右边缘反推贴合刘海左边缘所需宽度。
    guard let target else {
      for id in wideIDs {
        if let item = items[id] {
          if !item.isVisible { item.isVisible = true }
          if item.length != compactWidth { item.length = compactWidth }
        }
      }
      adaptiveWidth = nil
      alignmentState = .idle
      return
    }

    for id in wideIDs {
      if let item = items[id], !item.isVisible {
        item.isVisible = true
      }
    }

    var primaryWidth: CGFloat?
    var primaryState: PlaceholderAlignmentState = .idle
    var needsVisibilityRetry = false

    for id in ids where wideIDs.contains(id) {
      guard let item = items[id] else { continue }
      ensureWindowObserver(for: id, item: item)
      let snapshot = captureSnapshot(for: item)
      let resolution = NotchPlaceholderGeometry.resolve(
        target: target, snapshot: snapshot, previousWidth: lastResolvedWidths[id])

      // 保护：如果检测到窗口被系统菜单栏隐藏（移出屏幕外 y < 0，或在物理刘海屏越界贴死物理刘海），
      // 物理刘海屏先缩回 minWidth 重新采样真实右边缘（撞墙时 maxX 会向右虚增），无刘海屏按 0.8 步进退避。
      if let snapshot, !snapshot.isVisible, item.length > NotchPlaceholderGeometry.minWidth {
        let stepped = max(NotchPlaceholderGeometry.minWidth, floor(item.length * 0.8))
        let shrinkingToGeometry = !target.hasNotch && resolution.width < item.length - NotchPlaceholderGeometry.hysteresis
        let shrunk: CGFloat
        if target.hasNotch {
          visibilityBackoffByApp[currentFrontAppKey, default: [:]][id] = stepped
          shrunk = NotchPlaceholderGeometry.minWidth
          needsVisibilityRetry = true
        } else if shrinkingToGeometry {
          shrunk = max(NotchPlaceholderGeometry.minWidth, min(resolution.width, stepped))
          if shrunk > NotchPlaceholderGeometry.minWidth {
            needsVisibilityRetry = true
          }
        } else {
          shrunk = stepped
          visibilityBackoffByApp[currentFrontAppKey, default: [:]][id] = shrunk
          if shrunk > NotchPlaceholderGeometry.minWidth {
            needsVisibilityRetry = true
          }
        }
        if NotchPlaceholderGeometry.shouldApply(current: item.length, target: shrunk) {
          item.length = shrunk
        }
        lastResolvedWidths[id] = shrunk
        if primaryWidth == nil {
          primaryWidth = shrunk
          primaryState = shrinkingToGeometry ? resolution.state : .clampedToMax
        }
        continue
      }

      var resolvedWidth = resolution.width
      var resolvedState = resolution.state
      if let cap = visibilityBackoffByApp[currentFrontAppKey]?[id], resolvedWidth > cap {
        resolvedWidth = cap
        resolvedState = .clampedToMax
      }

      if !resolution.keepPrevious {
        lastResolvedWidths[id] = resolvedWidth
      }
      if NotchPlaceholderGeometry.shouldApply(current: item.length, target: resolvedWidth) {
        item.length = resolvedWidth
      }

      // 优先展示最活跃的占位图标状态（正在避让刘海的项优先于已被挤到左侧的项）。
      if primaryWidth == nil || (primaryState == .passedLeft && resolvedState != .passedLeft) {
        primaryWidth = resolvedWidth
        primaryState = resolvedState
      }
    }

    adaptiveWidth = primaryWidth
    alignmentState = primaryState

    if needsVisibilityRetry {
      if visibilityRetryCount < 10 {
        visibilityRetryCount += 1
        scheduleResize(delayMs: 100)
      }
    } else {
      visibilityRetryCount = 0
    }
  }

  private func captureSnapshot(for item: NSStatusItem) -> StatusItemScreenSnapshot? {
    guard let window = item.button?.window, let screen = window.screen ?? NSScreen.main else {
      return nil
    }
    let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    let hasNotch = screen.safeAreaInsets.top > 0
    let currentLength = max(0, item.length)
    let chromePadding = currentLength > 0 ? max(0, window.frame.width - currentLength) : 0

    // 注意：在 macOS 26+ 上 NSStatusBarWindow.occlusionState 恒为 0x2000（不含 .visible 位），
    // 不能用 occlusionState.contains(.visible) 判定，否则会误判为永久隐藏并连续退避至 24pt。
    // 系统真正隐藏装不下的状态栏项时，会将 window.frame 移至屏幕外（如 y = -33），
    // 或在物理刘海屏超宽时将左边缘钉死在物理刘海硬边界（导致 frame.maxX 向右虚增）。
    let menuBandMinY = screen.frame.maxY - max(68, screen.safeAreaInsets.top + 36)
    let inMenuBarBand = window.frame.width > 0
      && window.frame.maxY > menuBandMinY
      && screen.frame.intersects(window.frame)
    let pinchedAtNotch: Bool = {
      guard hasNotch, currentLength > NotchPlaceholderGeometry.minWidth else { return false }
      let notchRightX = screen.auxiliaryTopRightArea?.minX ?? (screen.frame.midX + 95)
      return window.frame.minX < notchRightX + 4.0
    }()
    let visible = window.isVisible && inMenuBarBand && !pinchedAtNotch
    return StatusItemScreenSnapshot(
      itemFrame: window.frame,
      windowDisplayID: displayID,
      windowScreenFrame: screen.frame,
      windowScreenHasNotch: hasNotch,
      isVisible: visible,
      chromePadding: chromePadding)
  }

  private func updatePlaceholderAppearance() {
    for (id, item) in items {
      applyAppearance(to: item, isWide: wideIDs.contains(id))
    }
  }

  private func applyAppearance(to item: NSStatusItem, isWide: Bool) {
    // 宽占位图标平时隐形（透明可点），避免露在刘海右侧空白菜单栏；
    // 摆放模式显形「◐ 占位」便于在众多图标中快速定位并按住 ⌘ 拖到刘海右侧，旧版小图标保留半圆模板图标。
    guard let button = item.button else { return }
    if isWide {
      if isArranging {
        button.image = Self.placeholderGlyphImage
        button.title = "占位"
        button.imagePosition = .imageLeading
      } else {
        button.image = nil
        button.title = ""
        button.imagePosition = .imageOnly
      }
      button.toolTip = "群岛刘海占位（按住 ⌘ 拖到刘海右侧边缘；点击可移除）"
    } else {
      button.image = Self.placeholderGlyphImage
      button.title = ""
      button.imagePosition = .imageOnly
      button.toolTip = "群岛占位图标"
    }
  }

  private func ensureWindowObserver(for id: String, item: NSStatusItem) {
    guard windowObservers[id] == nil, let window = item.button?.window else { return }
    let names: [NSNotification.Name] = [
      NSWindow.didMoveNotification,
      NSWindow.didChangeScreenNotification,
      NSWindow.didChangeOcclusionStateNotification
    ]
    windowObservers[id] = names.map { name in
      NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
        Task { @MainActor [weak self] in
          guard let self, self.customWidth == nil, !self.isArranging else { return }
          self.scheduleResize(delayMs: 80)
        }
      }
    }
  }

  private func removeWindowObserver(for id: String) {
    guard let observers = windowObservers.removeValue(forKey: id) else { return }
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
  }

  private func install(_ id: String) {
    let isWide = wideIDs.contains(id)
    let initialLength: CGFloat = {
      guard isWide else { return NSStatusItem.squareLength }
      if let customWidth { return customWidth }
      if isArranging { return NotchPlaceholderGeometry.arrangingWidth }
      return width
    }()
    let item = NSStatusBar.system.statusItem(withLength: initialLength)
    item.autosaveName = "群岛占位." + id
    applyAppearance(to: item, isWide: isWide)
    let menu = NSMenu()
    let remove = menu.addItem(withTitle: "移除此占位图标", action: #selector(removeItem(_:)), keyEquivalent: "")
    remove.target = self
    remove.representedObject = id
    item.menu = menu
    items[id] = item
    if isWide {
      if target?.hasNotch == true, customWidth == nil, !isArranging {
        item.isVisible = false
      }
      ensureWindowObserver(for: id, item: item)
    }
  }

  @objc private func removeItem(_ sender: NSMenuItem) {
    guard let id = sender.representedObject as? String, let item = items.removeValue(forKey: id) else { return }
    removeWindowObserver(for: id)
    lastResolvedWidths.removeValue(forKey: id)
    for appKey in Array(visibilityBackoffByApp.keys) {
      visibilityBackoffByApp[appKey]?.removeValue(forKey: id)
      if visibilityBackoffByApp[appKey]?.isEmpty == true {
        visibilityBackoffByApp.removeValue(forKey: appKey)
      }
    }
    NSStatusBar.system.removeStatusItem(item)
    if wideIDs.remove(id) != nil { defaults.set(Array(wideIDs), forKey: wideKey) }
    ids.removeAll { $0 == id }
    defaults.set(ids, forKey: key)
    scheduleResize(delayMs: 40)
  }
}
