import SwiftUI

/// 标签按文字实际宽度从左向右换行，不使用等宽网格。
/// 缓存各子视图固有尺寸及上一次布局宽度结果，消除 `sizeThatFits` 与 `placeSubviews` 的双倍测量。
struct TagFlowLayout: Layout {
  var spacing: CGFloat = 8

  struct CacheData {
    var measuredSizes: [CGSize] = []
    var lastLimitWidth: CGFloat?
    var arrangedSize: CGSize = .zero
    var frames: [CGRect] = []
  }

  func makeCache(subviews: Subviews) -> CacheData {
    CacheData()
  }

  func updateCache(_ cache: inout CacheData, subviews: Subviews) {
    cache = CacheData()
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> CGSize {
    arrange(proposalWidth: proposal.width, subviews: subviews, cache: &cache).size
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) {
    let result = arrange(proposalWidth: bounds.width, subviews: subviews, cache: &cache)
    for (index, item) in result.frames.enumerated() where index < subviews.count {
      subviews[index].place(
        at: CGPoint(x: bounds.minX + item.minX, y: bounds.minY + item.minY),
        proposal: ProposedViewSize(item.size)
      )
    }
  }

  private func arrange(
    proposalWidth: CGFloat?,
    subviews: Subviews,
    cache: inout CacheData
  ) -> (size: CGSize, frames: [CGRect]) {
    guard !subviews.isEmpty else { return (.zero, []) }
    let hasFiniteLimit = proposalWidth.map { $0.isFinite && $0 > 0 } ?? false
    let limitWidth = hasFiniteLimit ? (proposalWidth ?? .greatestFiniteMagnitude) : .greatestFiniteMagnitude

    if cache.lastLimitWidth == limitWidth, cache.frames.count == subviews.count {
      return (cache.arrangedSize, cache.frames)
    }

    if cache.measuredSizes.count != subviews.count {
      cache.measuredSizes = subviews.map { $0.sizeThatFits(.unspecified) }
    }

    var x: CGFloat = 0
    var y: CGFloat = 0
    var rowHeight: CGFloat = 0
    var maxRowWidth: CGFloat = 0
    var frames: [CGRect] = []
    frames.reserveCapacity(subviews.count)

    for rawSize in cache.measuredSizes {
      var size = rawSize
      if hasFiniteLimit {
        size.width = min(limitWidth, size.width)
      }
      if x > 0 && x + size.width > limitWidth {
        maxRowWidth = max(maxRowWidth, max(0, x - spacing))
        x = 0
        y += rowHeight + spacing
        rowHeight = 0
      }
      frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
      rowHeight = max(rowHeight, size.height)
      x += size.width + spacing
    }
    maxRowWidth = max(maxRowWidth, max(0, x - spacing))

    let finalWidth = hasFiniteLimit ? limitWidth : maxRowWidth
    let finalSize = CGSize(width: finalWidth, height: y + rowHeight)
    cache.lastLimitWidth = limitWidth
    cache.arrangedSize = finalSize
    cache.frames = frames
    return (finalSize, frames)
  }
}
