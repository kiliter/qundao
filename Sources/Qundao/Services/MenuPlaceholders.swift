import AppKit
import Combine

/// 刘海在目标屏幕上的避让几何目标。
struct NotchPlaceholderTarget: Equatable {
  let displayID: UInt32?
  let screenFrame: CGRect
  let hasNotch: Bool
  let notchWidth: CGFloat
  let padding: CGFloat

  init(displayID: UInt32?, screenFrame: CGRect, hasNotch: Bool, notchWidth: CGFloat, padding: CGFloat = 6) {
    self.displayID = displayID
    self.screenFrame = screenFrame
    self.hasNotch = hasNotch
    self.notchWidth = notchWidth
    self.padding = padding
  }
}

/// 占位 `NSStatusItem` 所在系统窗口的瞬时位置快照。
struct StatusItemScreenSnapshot: Equatable {
  let itemFrame: CGRect
  let windowDisplayID: UInt32?
  let windowScreenFrame: CGRect
  let windowScreenHasNotch: Bool
  let isVisible: Bool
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
  static let arrangingWidth: CGFloat = 36
  static let hysteresis: CGFloat = 2

  struct Resolution: Equatable {
    let width: CGFloat
    let state: PlaceholderAlignmentState
    let keepPrevious: Bool
  }

  static func resolve(target: NotchPlaceholderTarget, snapshot: StatusItemScreenSnapshot?,
                      previousWidth: CGFloat? = nil) -> Resolution {
    let fallback = max(minWidth, ceil(target.notchWidth))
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

    if effectiveRightEdge <= avoidMinX {
      return Resolution(width: minWidth, state: .passedLeft, keepPrevious: false)
    }

    let leftMenuReserve = min(260, target.screenFrame.width * 0.25)
    let spaceToLeftReserve = max(minWidth, effectiveRightEdge - (target.screenFrame.minX + leftMenuReserve))
    let maxSafeWidth = min(max(target.notchWidth + target.padding * 2, target.screenFrame.width * 0.48),
                           spaceToLeftReserve)

    let needed = ceil(effectiveRightEdge - avoidMinX)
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
                                      hasNotch: existing.hasNotch, notchWidth: width, padding: existing.padding)
    }
    if customWidth == nil { scheduleResize(delayMs: 16) }
  }

  /// 由 `NotchController` 同步目标屏幕几何与常态刘海宽度。
  func updateTarget(_ newTarget: NotchPlaceholderTarget?) {
    let changed = newTarget != target
    target = newTarget
    if let newTarget, compactWidth != newTarget.notchWidth {
      compactWidth = newTarget.notchWidth
    }
    guard changed else { return }
    visibilityBackoffByApp.removeAll()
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
        if let item = items[id], item.length != customWidth {
          item.length = customWidth
        }
      }
      return
    }

    // 摆放模式：临时锁定为紧凑宽度，避免拖动时图标反复伸缩甩手。
    if isArranging {
      let arrangingWidth = NotchPlaceholderGeometry.arrangingWidth
      for id in wideIDs {
        if let item = items[id], item.length != arrangingWidth {
          item.length = arrangingWidth
        }
      }
      return
    }

    // 自动适应模式：根据每个占位图标在屏幕上的实时右边缘反推贴合刘海左边缘所需宽度。
    guard let target else {
      for id in wideIDs {
        if let item = items[id], item.length != compactWidth {
          item.length = compactWidth
        }
      }
      adaptiveWidth = nil
      alignmentState = .idle
      return
    }

    var primaryWidth: CGFloat?
    var primaryState: PlaceholderAlignmentState = .idle

    for id in ids where wideIDs.contains(id) {
      guard let item = items[id] else { continue }
      ensureWindowObserver(for: id, item: item)
      let snapshot = captureSnapshot(for: item)

      // 保护：如果检测到窗口被系统菜单栏隐藏（宽度过长撞到左侧 App 菜单），步进收缩避免消失，并按当前前台 App 记忆上限。
      if let snapshot, !snapshot.isVisible, item.length > NotchPlaceholderGeometry.minWidth {
        let shrunk = max(NotchPlaceholderGeometry.minWidth, floor(item.length * 0.8))
        visibilityBackoffByApp[currentFrontAppKey, default: [:]][id] = shrunk
        if NotchPlaceholderGeometry.shouldApply(current: item.length, target: shrunk) {
          item.length = shrunk
        }
        lastResolvedWidths[id] = shrunk
        if primaryWidth == nil {
          primaryWidth = shrunk
          primaryState = .clampedToMax
        }
        continue
      }

      let resolution = NotchPlaceholderGeometry.resolve(
        target: target, snapshot: snapshot, previousWidth: lastResolvedWidths[id])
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
  }

  private func captureSnapshot(for item: NSStatusItem) -> StatusItemScreenSnapshot? {
    guard let window = item.button?.window, let screen = window.screen ?? NSScreen.main else {
      return nil
    }
    let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    let visible = window.isVisible && window.frame.width > 0
      && window.occlusionState.contains(.visible)
    return StatusItemScreenSnapshot(
      itemFrame: window.frame,
      windowDisplayID: displayID,
      windowScreenFrame: screen.frame,
      windowScreenHasNotch: screen.safeAreaInsets.top > 0,
      isVisible: visible)
  }

  private func updatePlaceholderAppearance() {
    for (id, item) in items {
      applyAppearance(to: item, isWide: wideIDs.contains(id))
    }
  }

  private func applyAppearance(to item: NSStatusItem, isWide: Bool) {
    // 宽占位图标平时隐形（透明可点），避免露在刘海右侧空白菜单栏；摆放模式或旧版小图标复用静态缓存半圆模板图标。
    let shouldShowGlyph = isArranging || !isWide
    item.button?.image = shouldShowGlyph ? Self.placeholderGlyphImage : nil
    item.button?.toolTip = isWide ? "群岛刘海占位（点击可移除）" : "群岛占位图标"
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
