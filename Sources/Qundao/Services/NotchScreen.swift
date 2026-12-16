import AppKit
import ColorSync

/// 一次屏幕配置快照；设置列表和刘海定位共用，窗口焦点变化不会改变选择。
struct NotchScreen: Identifiable, Equatable {
  let id: String
  let name: String
  let number: Int
  let isBuiltIn: Bool
  let isPrimary: Bool
  let metrics: NotchScreenMetrics

  var label: String {
    let traits = [isBuiltIn ? "内置" : nil, isPrimary ? "主显示器" : nil].compactMap { $0 }
    let suffix = traits.isEmpty ? "" : "（\(traits.joined(separator: "，"))）"
    return "\(number). \(name)\(suffix)"
  }

  /// 指定屏幕优先；断开时临时使用自动选择，调用方保留原偏好以便接回后恢复。
  static func resolve(preferredID: String?, screens: [NotchScreen]) -> NotchScreen? {
    if let preferredID, let selected = screens.first(where: { $0.id == preferredID }) { return selected }
    return screens.first(where: { $0.metrics.hasNotch })
      ?? screens.first(where: { $0.isPrimary }) ?? screens.first
  }

  @MainActor
  static func connected() -> [NotchScreen] {
    var seenIDs: Set<String> = []
    return NSScreen.screens.enumerated().compactMap { index, screen in
      guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
      let displayID = number.uint32Value
      // 使用显示器 UUID，避免重启、排列调整后按数组下标选错屏幕；若镜像/虚拟屏偶发重复则附加 displayID 保证唯一。
      let baseID: String
      if let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() {
        baseID = CFUUIDCreateString(nil, uuid) as String
      } else {
        baseID = "display-\(displayID)"
      }
      let id = seenIDs.insert(baseID).inserted ? baseID : "\(baseID)-\(displayID)"
      seenIDs.insert(id)
      var cameraWidth: CGFloat = 90
      let hasNotch = screen.safeAreaInsets.top > 0
      var physicalNotchLeftX: CGFloat? = nil
      var physicalNotchRightX: CGFloat? = nil
      if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
        cameraWidth = max(160, right.minX - left.maxX)
        if hasNotch {
          physicalNotchLeftX = left.maxX
          physicalNotchRightX = right.minX
        }
      } else if hasNotch {
        physicalNotchLeftX = screen.frame.midX - cameraWidth / 2
        physicalNotchRightX = screen.frame.midX + cameraWidth / 2
      }
      return NotchScreen(id: id, name: screen.localizedName, number: index + 1,
        isBuiltIn: CGDisplayIsBuiltin(displayID) != 0, isPrimary: index == 0,
        metrics: NotchScreenMetrics(frame: screen.frame, visibleHeight: screen.visibleFrame.height,
          hasNotch: hasNotch, notchWidth: cameraWidth,
          barHeight: max(32, screen.safeAreaInsets.top),
          menuBarHeight: max(NSStatusBar.system.thickness, screen.frame.maxY - screen.visibleFrame.maxY),
          displayID: displayID,
          physicalNotchLeftX: physicalNotchLeftX,
          physicalNotchRightX: physicalNotchRightX))
    }
  }
}

struct NotchScreenMetrics: Equatable {
  /// 物理刘海左侧收起胶囊向右深入物理黑刘海内部的融合宽度，填平硬件刘海左下倒角避免露白缝。
  static let physicalNotchJoinOverlap: CGFloat = 10
  /// 物理刘海屏展开态下移至菜单栏下方的悬浮间距。
  static let expandedMenuBarGap: CGFloat = 6

  var frame: CGRect
  var visibleHeight: CGFloat
  var hasNotch: Bool
  var notchWidth: CGFloat
  var barHeight: CGFloat
  var menuBarHeight: CGFloat = 0
  var displayID: UInt32? = nil
  var physicalNotchLeftX: CGFloat? = nil
  var physicalNotchRightX: CGFloat? = nil

  /// 无屏幕时仅用于宿主初始化，窗口保持隐藏，连接屏幕后立即替换。
  static let unavailable = NotchScreenMetrics(frame: CGRect(x: 0, y: 0, width: 800, height: 600),
    visibleHeight: 600, hasNotch: false, notchWidth: 90, barHeight: 32)

  /// 物理刘海屏展开时顶部下移距离（避开物理刘海与系统菜单栏）。
  var expandedTopDrop: CGFloat {
    guard hasNotch else { return 0 }
    return max(menuBarHeight, barHeight) + Self.expandedMenuBarGap
  }

  /// 物理刘海左边缘屏幕 X 坐标。
  var resolvedPhysicalNotchLeftX: CGFloat {
    physicalNotchLeftX ?? (frame.midX - notchWidth / 2)
  }

  /// 物理摄像头刘海硬件区域在屏幕顶部的矩形（仅在 `hasNotch == true` 的物理刘海屏上返回，支持鼠标浮入物理刘海直接展开）。
  var physicalNotchHardwareScreenFrame: CGRect? {
    guard hasNotch else { return nil }
    let leftX = resolvedPhysicalNotchLeftX
    let rightX = physicalNotchRightX ?? (frame.midX + notchWidth / 2)
    guard rightX > leftX else { return nil }
    return CGRect(
      x: leftX,
      y: frame.maxY - barHeight,
      width: rightX - leftX,
      height: barHeight
    )
  }

  func panelFrame(size: CGSize) -> CGRect {
    CGRect(x: frame.midX - size.width / 2, y: frame.maxY - size.height,
      width: size.width, height: size.height)
  }

  /// 收起态在屏幕上的目标几何框：
  /// - 物理刘海屏常态紧贴物理刘海左侧；当系统菜单栏隐藏图标展开（`detachedFromNotch == true`）时自动下移至菜单栏下方；
  /// - 无物理刘海屏顶部水平居中。
  func compactScreenFrame(width: CGFloat, verticalOffset: CGFloat = 0, detachedFromNotch: Bool = false) -> CGRect {
    if hasNotch {
      let overlap = detachedFromNotch ? 0 : Self.physicalNotchJoinOverlap
      let rightAnchor = resolvedPhysicalNotchLeftX + overlap
      let clampedX = max(frame.minX + 8, rightAnchor - width)
      return CGRect(
        x: clampedX,
        y: frame.maxY - barHeight - verticalOffset,
        width: max(40, rightAnchor - clampedX),
        height: barHeight
      )
    }
    return panelFrame(size: CGSize(width: width, height: barHeight)).offsetBy(dx: 0, dy: -verticalOffset)
  }

  /// 判断本进程某个 `NSStatusBarWindow` 是否因系统菜单栏溢出组展开（点击 `«` 变为 `»`）而出现在物理刘海左侧菜单栏带内。
  func isMenuBarOverflowWindowOnLeft(windowFrame: CGRect) -> Bool {
    guard hasNotch, windowFrame.width > 0, windowFrame.height > 0 else { return false }
    let menuBandMinY = frame.maxY - max(68, barHeight + 36)
    let inMenuBarBand = windowFrame.maxY > menuBandMinY && frame.intersects(windowFrame)
    guard inMenuBarBand else { return false }
    return windowFrame.minX < resolvedPhysicalNotchLeftX - 4
  }

  /// 展开态在屏幕上的目标几何框：物理刘海屏自动下移至菜单栏下方居中展开，无物理刘海屏顶部居中贴顶展开。
  func expandedScreenFrame(size: CGSize, verticalOffset: CGFloat = 0) -> CGRect {
    let drop = hasNotch ? expandedTopDrop : verticalOffset
    return CGRect(
      x: frame.midX - size.width / 2,
      y: frame.maxY - drop - size.height,
      width: size.width,
      height: size.height
    )
  }
}
