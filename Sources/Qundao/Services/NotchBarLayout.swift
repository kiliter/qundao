import AppKit
import Foundation

/// 工具条、窗口宿主与宽度设置共用的尺寸，摄像头区域始终位于两翼正中。
struct NotchBarLayout: Equatable {
  let centerWidth: CGFloat
  let minimumCompactWidth: CGFloat
  let idleWidth: CGFloat
  let compactWidth: CGFloat
  let expandedWidth: CGFloat

  private static let countFont = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .heavy)
  private static let todoFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .black)
  private static let widthCacheLock = NSLock()
  private static var countTextWidthCache: [String: CGFloat] = [:]
  private static var todoTextWidthCache: [String: CGFloat] = [:]

  private static func measuredCountWidth(for text: String) -> CGFloat {
    widthCacheLock.lock()
    if let cached = countTextWidthCache[text] {
      widthCacheLock.unlock()
      return cached
    }
    widthCacheLock.unlock()

    let measured = (text as NSString).size(withAttributes: [.font: countFont]).width

    widthCacheLock.lock()
    if countTextWidthCache.count >= 64 { countTextWidthCache.removeAll(keepingCapacity: true) }
    countTextWidthCache[text] = measured
    widthCacheLock.unlock()
    return measured
  }

  private static func measuredTodoWidth(for text: String) -> CGFloat {
    widthCacheLock.lock()
    if let cached = todoTextWidthCache[text] {
      widthCacheLock.unlock()
      return cached
    }
    widthCacheLock.unlock()

    let measured = (text as NSString).size(withAttributes: [.font: todoFont]).width

    widthCacheLock.lock()
    if todoTextWidthCache.count >= 64 { todoTextWidthCache.removeAll(keepingCapacity: true) }
    todoTextWidthCache[text] = measured
    widthCacheLock.unlock()
    return measured
  }

  init(centerWidth: CGFloat, screenWidth: CGFloat, hasNotch: Bool,
       preferredCompactWidth: Double?, preferredExpandedWidth: Double?,
       active: Bool, count: Int, hasIssue: Bool = false,
       todoCount: Int? = nil, todayTodoCount: Int? = nil,
       hasMirror: Bool = false) {
    self.centerWidth = centerWidth
    // 字体与右侧计数一致，并预留斜体外伸、新关注放大和固定图标的位置。
    let text = count == 0 ? "—" : String(count)
    let countWidth = Self.measuredCountWidth(for: text)
    var todoExtra: CGFloat = 0
    if let resolvedTotal = todoCount ?? todayTodoCount {
      let resolvedToday = todayTodoCount ?? 0
      let leftText = P5SplitTodoBadge.leftLabel(todayCount: resolvedToday, totalCount: resolvedTotal)
      let rightText = P5SplitTodoBadge.rightLabel(totalCount: resolvedTotal)
      let leftWidth = Self.measuredTodoWidth(for: leftText)
      let rightWidth = Self.measuredTodoWidth(for: rightText)
      todoExtra = ceil(leftWidth + rightWidth) + 40
    }
    let idleWing = max(36, ceil(countWidth * 1.35) + 4 + 12 + 16 + todoExtra)
    let limit = screenWidth - 24
    minimumCompactWidth = min(max(centerWidth + idleWing * 2, hasNotch ? 0 : 140), limit)
    idleWidth = min(max(minimumCompactWidth, preferredCompactWidth ?? minimumCompactWidth + 16), limit)
    // 活跃、存在上游断连或存在活跃投屏小窗时对称加宽两翼，确保左翼标签完整展示且不遮挡摄像头。
    let widened = active || hasIssue || hasMirror
    let activeWing = max(108, idleWing + (active && hasIssue ? 20 : 0))
    compactWidth = min(max(idleWidth + (widened ? 52 : 0), centerWidth + (widened ? activeWing : idleWing) * 2), limit)
    // 保证展开态宽度不小于 minimumCompactWidth，避免开启 [今 N | 待 M] 时右翼在展开态被裁切。
    expandedWidth = min(max(max(360, minimumCompactWidth), preferredExpandedWidth ?? 440), limit)
  }

  /// 展开时没有阶段标签，使用空闲宽度且不能超出展开遮罩。
  func barWidth(expanded: Bool) -> CGFloat {
    expanded ? min(idleWidth, expandedWidth) : compactWidth
  }

  func wingWidth(expanded: Bool) -> CGFloat {
    max(0, (barWidth(expanded: expanded) - centerWidth) / 2)
  }
}
