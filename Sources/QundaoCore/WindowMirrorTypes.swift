import Foundation

/// 捕获粒度：单个窗口（推荐，后台遮挡也可干净输出）或整个 App。
public enum MirrorCaptureMode: String, Codable, Sendable, Equatable {
  case window
  case application
}

/// 选窗弹窗的筛选模式。
public enum MirrorFilterMode: String, CaseIterable, Sendable, Equatable {
  case all
  case casting

  public var title: String {
    switch self {
    case .all: "前台可见"
    case .casting: "正在投屏"
    }
  }
}

/// 可投屏候选窗口元数据（纯值类型，不依赖 AppKit / ScreenCaptureKit）。
public struct MirrorCandidateWindow: Identifiable, Equatable, Sendable {
  public let windowID: UInt32
  public let appPID: Int32
  public let bundleIdentifier: String
  public let appName: String
  public let title: String
  public let width: Int
  public let height: Int
  public let isOnScreen: Bool
  public let isMinimized: Bool
  public let isActiveApp: Bool

  public var id: String { "win-\(windowID)" }

  public var displayTitle: String {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? appName : trimmed
  }

  public var sizeLabel: String { "\(max(1, width)) × \(max(1, height))" }

  /// 安全纵横比（宽/高），限制在合理范围避免极窄窗口变形。
  public var aspectRatio: Double {
    guard width > 0, height > 0 else { return 16.0 / 10.0 }
    return min(max(Double(width) / Double(height), 0.45), 3.0)
  }

  public init(
    windowID: UInt32,
    appPID: Int32,
    bundleIdentifier: String,
    appName: String,
    title: String,
    width: Int,
    height: Int,
    isOnScreen: Bool,
    isMinimized: Bool,
    isActiveApp: Bool
  ) {
    self.windowID = windowID
    self.appPID = appPID
    self.bundleIdentifier = bundleIdentifier
    self.appName = appName
    self.title = title
    self.width = width
    self.height = height
    self.isOnScreen = isOnScreen
    self.isMinimized = isMinimized
    self.isActiveApp = isActiveApp
  }
}

/// 按运行中 App 聚合的候选窗口分组。
public struct MirrorAppGroup: Identifiable, Equatable, Sendable {
  public let appPID: Int32
  public let bundleIdentifier: String
  public let appName: String
  public let windows: [MirrorCandidateWindow]

  public var id: String { "\(appPID)-\(bundleIdentifier)" }

  public init(
    appPID: Int32,
    bundleIdentifier: String,
    appName: String,
    windows: [MirrorCandidateWindow]
  ) {
    self.appPID = appPID
    self.bundleIdentifier = bundleIdentifier
    self.appName = appName
    self.windows = windows
  }
}

/// 新开小窗的默认配置。
public struct MirrorDefaults: Equatable, Codable, Sendable {
  public var pinned: Bool
  public var allSpaces: Bool
  public var hoverOpaque: Bool
  public var lockAspect: Bool

  public init(
    pinned: Bool = true,
    allSpaces: Bool = true,
    hoverOpaque: Bool = true,
    lockAspect: Bool = true
  ) {
    self.pinned = pinned
    self.allSpaces = allSpaces
    self.hoverOpaque = hoverOpaque
    self.lockAspect = lockAspect
  }
}

/// 小窗采集异常态。
public enum MirrorAnomaly: Equatable, Sendable {
  case minimized
  case closed(reason: String)
  case captureFailed(reason: String)

  public var badgeTitle: String {
    switch self {
    case .minimized: "窗口已最小化"
    case .closed: "目标窗口已关闭"
    case .captureFailed: "画面采集中断"
    }
  }

  public var detailMessage: String {
    switch self {
    case .minimized:
      "macOS 在窗口最小化时会停止刷新画面。点击还原窗口并留在后台即可继续实时投屏。"
    case let .closed(reason):
      reason.isEmpty ? "目标窗口或应用已关闭，采集流已自动停止。" : reason
    case let .captureFailed(reason):
      reason.isEmpty ? "未能读取目标窗口画面，请重试或重新选择窗口。" : reason
    }
  }
}

/// 简单的二维矩形，便于 Core 层纯算法计算与单元测试。
public struct MirrorRect: Equatable, Sendable {
  public var x: Double
  public var y: Double
  public var width: Double
  public var height: Double

  public init(x: Double, y: Double, width: Double, height: Double) {
    self.x = x
    self.y = y
    self.width = width
    self.height = height
  }
}

/// 小窗投屏的筛选、分组、排布与像素计算纯逻辑。
public enum MirrorWindowCatalog {
  public static let minWindowWidth: Double = 240
  public static let maxWindowWidth: Double = 960
  public static let minWindowHeight: Double = 150
  public static let maxWindowHeight: Double = 720
  public static let presetWidths: [Double] = [280, 380, 520]

  /// 仅保留前台可见窗口，并清理同 App 下的无标题幽灵辅助窗（若该 App 没有任何带标题窗则保留面积最大的主窗）。
  public static func pruneForegroundCandidates(_ windows: [MirrorCandidateWindow]) -> [MirrorCandidateWindow] {
    let visible = windows.filter { $0.isOnScreen && !$0.isMinimized }
    var grouped: [Int32: [MirrorCandidateWindow]] = [:]
    var order: [Int32] = []
    for win in visible {
      if grouped[win.appPID] == nil { order.append(win.appPID) }
      grouped[win.appPID, default: []].append(win)
    }
    var result: [MirrorCandidateWindow] = []
    for pid in order {
      guard let list = grouped[pid] else { continue }
      let titled = list.filter { !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
      if !titled.isEmpty {
        result.append(contentsOf: titled)
      } else if let largest = list.max(by: { ($0.width * $0.height) < ($1.width * $1.height) }) {
        result.append(largest)
      }
    }
    return result
  }

  /// 按关键词与筛选模式过滤候选窗口。
  public static func filter(
    _ windows: [MirrorCandidateWindow],
    query: String,
    mode: MirrorFilterMode,
    activeWindowIDs: Set<UInt32>
  ) -> [MirrorCandidateWindow] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return windows.filter { win in
      switch mode {
      case .all:
        break
      case .casting:
        if !activeWindowIDs.contains(win.windowID) { return false }
      }
      guard !trimmed.isEmpty else { return true }
      return win.appName.lowercased().contains(trimmed)
        || win.displayTitle.lowercased().contains(trimmed)
        || win.bundleIdentifier.lowercased().contains(trimmed)
    }
  }

  /// 按 App PID 分组，保留输入顺序，并将非最小化窗口排在最小化窗口之前。
  public static func groupByApp(_ windows: [MirrorCandidateWindow]) -> [MirrorAppGroup] {
    var order: [Int32] = []
    var buckets: [Int32: [MirrorCandidateWindow]] = [:]
    for win in windows {
      if buckets[win.appPID] == nil {
        order.append(win.appPID)
      }
      buckets[win.appPID, default: []].append(win)
    }
    return order.compactMap { pid in
      guard let list = buckets[pid], let first = list.first else { return nil }
      let sorted = list.sorted { lhs, rhs in
        if lhs.isMinimized != rhs.isMinimized { return !lhs.isMinimized }
        if lhs.isOnScreen != rhs.isOnScreen { return lhs.isOnScreen }
        return (lhs.width * lhs.height) > (rhs.width * rhs.height)
      }
      return MirrorAppGroup(
        appPID: pid,
        bundleIdentifier: first.bundleIdentifier,
        appName: first.appName,
        windows: sorted
      )
    }
  }

  /// 多开小窗初始坐标（AppKit 屏幕坐标系：左下原点，y 向上增大），从屏幕右上角错位排布。
  public static func nextInitialFrame(
    existingCount: Int,
    aspectRatio: Double,
    visibleFrame: MirrorRect,
    defaultWidth: Double = 360
  ) -> MirrorRect {
    let safeAspect = min(max(aspectRatio, 0.45), 3.0)
    let clamped = clampedSize(
      width: defaultWidth,
      height: defaultWidth / safeAspect,
      aspectRatio: safeAspect,
      lockAspect: true
    )
    let margin: Double = 24
    let slot = max(0, existingCount)
    let col = slot / 3
    let row = slot % 3
    let rawX = visibleFrame.x + visibleFrame.width - clamped.width - margin - Double(col) * 40 - Double(row) * 26
    let rawY = visibleFrame.y + visibleFrame.height - clamped.height - margin - Double(row) * (clamped.height * 0.72 + 24)
    let minX = visibleFrame.x + 12
    let maxX = max(minX, visibleFrame.x + visibleFrame.width - clamped.width - 12)
    let minY = visibleFrame.y + 12
    let maxY = max(minY, visibleFrame.y + visibleFrame.height - clamped.height - 12)
    return MirrorRect(
      x: min(max(rawX, minX), maxX),
      y: min(max(rawY, minY), maxY),
      width: clamped.width,
      height: clamped.height
    )
  }

  /// 限制小窗尺寸并按需锁定原窗口纵横比。
  public static func clampedSize(
    width: Double,
    height: Double,
    aspectRatio: Double,
    lockAspect: Bool
  ) -> (width: Double, height: Double) {
    let safeAspect = min(max(aspectRatio, 0.45), 3.0)
    var w = min(max(width, minWindowWidth), maxWindowWidth)
    var h: Double
    if lockAspect {
      h = w / safeAspect
      if h < minWindowHeight {
        h = minWindowHeight
        w = min(max(h * safeAspect, minWindowWidth), maxWindowWidth)
      } else if h > maxWindowHeight {
        h = maxWindowHeight
        w = min(max(h * safeAspect, minWindowWidth), maxWindowWidth)
      }
    } else {
      h = min(max(height, minWindowHeight), maxWindowHeight)
    }
    return (w.rounded(), h.rounded())
  }

  /// 规范化显示器最大刷新率：未知/异常值回退 60Hz，合理夹逼在 30–240Hz。
  public static func resolvedRefreshRate(screenMaxFPS: Int) -> Int {
    guard screenMaxFPS > 0 else { return 60 }
    return min(max(screenMaxFPS, 30), 240)
  }

  /// 快速尺寸档位切换。
  public static func nextPresetWidth(currentWidth: Double) -> Double {
    if let next = presetWidths.first(where: { $0 > currentWidth + 16 }) {
      return next
    }
    return presetWidths[0]
  }

  /// 为目标窗口匹配所属显示器下标：优先选取相交面积最大的显示器，若无相交则选取中心距离最近的显示器。
  public static func bestMatchingDisplayIndex(
    windowFrame: MirrorRect,
    displayFrames: [MirrorRect]
  ) -> Int? {
    guard !displayFrames.isEmpty else { return nil }
    var bestOverlapIndex: Int?
    var bestOverlapArea: Double = 0
    for (idx, display) in displayFrames.enumerated() {
      let interMinX = max(windowFrame.x, display.x)
      let interMaxX = min(windowFrame.x + windowFrame.width, display.x + display.width)
      let interMinY = max(windowFrame.y, display.y)
      let interMaxY = min(windowFrame.y + windowFrame.height, display.y + display.height)
      let w = interMaxX - interMinX
      let h = interMaxY - interMinY
      if w > 0, h > 0 {
        let area = w * h
        if area > bestOverlapArea {
          bestOverlapArea = area
          bestOverlapIndex = idx
        }
      }
    }
    if let bestOverlapIndex {
      return bestOverlapIndex
    }
    let winMidX = windowFrame.x + windowFrame.width * 0.5
    let winMidY = windowFrame.y + windowFrame.height * 0.5
    var nearestIndex = 0
    var nearestDistSq = Double.greatestFiniteMagnitude
    for (idx, display) in displayFrames.enumerated() {
      let dx = (display.x + display.width * 0.5) - winMidX
      let dy = (display.y + display.height * 0.5) - winMidY
      let distSq = dx * dx + dy * dy
      if distSq < nearestDistSq {
        nearestDistSq = distSq
        nearestIndex = idx
      }
    }
    return nearestIndex
  }

  /// 限制无标题栏悬浮窗拖拽后的原点：严禁顶边钻入系统菜单栏上方卡死，并在左右底边保留至少 56pt 可抓握区域。
  public static func clampedFrameOrigin(
    originX: Double,
    originY: Double,
    windowWidth: Double,
    windowHeight: Double,
    screenVisibleFrame: MirrorRect
  ) -> (x: Double, y: Double) {
    let grip: Double = min(56, max(24, min(windowWidth, windowHeight) * 0.5))
    let minX = screenVisibleFrame.x - windowWidth + grip
    let maxX = screenVisibleFrame.x + screenVisibleFrame.width - grip
    let minY = screenVisibleFrame.y - windowHeight + grip
    let maxY = screenVisibleFrame.y + screenVisibleFrame.height - windowHeight
    let clampedX = min(max(originX, min(minX, maxX)), max(minX, maxX))
    let clampedY = min(max(originY, min(minY, maxY)), max(minY, maxY))
    return (clampedX.rounded(), clampedY.rounded())
  }

  /// 计算 ScreenCaptureKit 动态采集分辨率（保证为正偶数、不超过最大边长且不大于源窗口真实像素，兼顾清晰度与功耗）。
  public static func capturePixelSize(
    logicalWidth: Double,
    logicalHeight: Double,
    scaleFactor: Double,
    sourceWidth: Int? = nil,
    sourceHeight: Int? = nil,
    maxDimension: Int = 1440
  ) -> (width: Int, height: Int) {
    let safeScale = max(1.0, min(scaleFactor, 2.0))
    var rawW = max(64.0, logicalWidth * safeScale)
    var rawH = max(64.0, logicalHeight * safeScale)
    if let sw = sourceWidth, let sh = sourceHeight, sw > 0, sh > 0 {
      let maxSourceW = Double(sw) * safeScale
      let maxSourceH = Double(sh) * safeScale
      let sourceRatio = min(1.0, min(maxSourceW / rawW, maxSourceH / rawH))
      rawW *= sourceRatio
      rawH *= sourceRatio
    }
    let limit = Double(max(128, maxDimension))
    let ratio = min(1.0, limit / max(rawW, rawH))
    let w = max(64, (Int((rawW * ratio).rounded()) / 2) * 2)
    let h = max(64, (Int((rawH * ratio).rounded()) / 2) * 2)
    return (w, h)
  }
}
