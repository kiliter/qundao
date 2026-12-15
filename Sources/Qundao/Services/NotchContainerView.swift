import AppKit
import QuartzCore

/// 承载刘海工具条与展开内容，并用形状遮罩裁剪；透明外包络部分不响应点击和悬停。
///
/// 性能要点：
/// - 稳态（外包络等于遮罩目标尺寸）仅注册 `.mouseEnteredAndExited`，鼠标在面板内移动零 `mouseMoved` 回调；
/// - 仅在外包络放大过渡动画期间临时启用 `.mouseMoved` 区分透明区与遮罩实心区；
/// - `shapeRect` 读取同步缓存尺寸，避免在高频事件分发路径触发字体测量或业务集合过滤。
@MainActor
final class NotchContainerView: NSView {
  var onEnter: (() -> Void)?
  var onExit: (() -> Void)?
  var shapeRect: ((NSRect) -> NSRect)?
  var tracksMouseMovement = false {
    didSet {
      if oldValue != tracksMouseMovement {
        updateTrackingAreas()
      }
    }
  }

  private let bar: NSView
  private let content: NSView
  private let shape = CAShapeLayer()
  private var tracking: NSTrackingArea?
  private var inside = false
  private var fadeToken = 0

  init(bar: NSView, content: NSView) {
    self.bar = bar
    self.content = content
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
    // 收起时 alpha 为 0、命中测试排除内容区，窗口也缩回工具条大小。
    content.alphaValue = 0
  }

  required init?(coder: NSCoder) { fatalError("不使用归档初始化") }

  override var isFlipped: Bool { false }

  /// 宿主尺寸固定，只随外包络重新定位，不重新排版。
  func place(barSize: CGSize, contentSize: CGSize) {
    let top = bounds.maxY
    bar.frame = NSRect(
      x: (bounds.width - barSize.width) / 2,
      y: top - barSize.height,
      width: barSize.width,
      height: barSize.height
    )
    content.frame = NSRect(
      x: (bounds.width - contentSize.width) / 2,
      y: top - barSize.height - contentSize.height,
      width: contentSize.width,
      height: contentSize.height
    )
  }

  func layoutContentImmediately() {
    content.layoutSubtreeIfNeeded()
  }

  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    shape.position = CGPoint(x: bounds.midX, y: bounds.maxY)
    CATransaction.commit()
  }

  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    shape.position = CGPoint(x: bounds.midX, y: bounds.maxY)
    CATransaction.commit()
  }

  /// 固定元素结构（直线 + 两段三次曲线）保证不同半径之间可插值。
  private static func path(size: CGSize, radius: CGFloat) -> CGPath {
    let w = size.width / 2
    let h = size.height
    let r = min(radius, h, w)
    let k = r * 0.5523
    let p = CGMutablePath()
    p.move(to: CGPoint(x: -w, y: 0))
    p.addLine(to: CGPoint(x: w, y: 0))
    p.addLine(to: CGPoint(x: w, y: h - r))
    p.addCurve(
      to: CGPoint(x: w - r, y: h),
      control1: CGPoint(x: w, y: h - r + k),
      control2: CGPoint(x: w - r + k, y: h)
    )
    p.addLine(to: CGPoint(x: -w + r, y: h))
    p.addCurve(
      to: CGPoint(x: -w, y: h - r),
      control1: CGPoint(x: -w + r - k, y: h),
      control2: CGPoint(x: -w, y: h - r + k)
    )
    p.closeSubpath()
    return p
  }

  /// 返回动画稳定所需时间。
  @discardableResult
  func setShape(size: CGSize, radius: CGFloat, animated: Bool) -> Double {
    let target = Self.path(size: size, radius: radius)
    guard animated else {
      shape.removeAllAnimations()
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      shape.path = target
      CATransaction.commit()
      return 0
    }
    let from = shape.presentation()?.path ?? shape.path
    let spring = CASpringAnimation(
      perceptualDuration: NotchController.animationDuration,
      bounce: NotchController.bounce
    )
    spring.keyPath = "path"
    spring.fromValue = from
    spring.toValue = target
    spring.duration = spring.settlingDuration
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    shape.path = target
    CATransaction.commit()
    shape.add(spring, forKey: "path")
    return spring.settlingDuration
  }

  func setContentVisible(_ visible: Bool, animated: Bool, delay: Double) {
    fadeToken += 1
    let token = fadeToken
    guard animated else {
      content.alphaValue = visible ? 1 : 0
      return
    }
    let run: @MainActor @Sendable () -> Void = { [weak self] in
      guard let self, self.fadeToken == token else { return }
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = visible ? 0.16 : 0.08
        ctx.timingFunction = CAMediaTimingFunction(name: visible ? .easeOut : .easeIn)
        self.content.animator().alphaValue = visible ? 1 : 0
      }
    }
    if delay > 0 {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: run)
    } else {
      run()
    }
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
    if tracksMouseMovement {
      options.insert(.mouseMoved)
    }
    let next = NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil)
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

  override func mouseEntered(with event: NSEvent) {
    if tracksMouseMovement {
      update(event)
    } else if !inside {
      inside = true
      onEnter?()
    }
  }

  override func mouseMoved(with event: NSEvent) {
    guard tracksMouseMovement else { return }
    update(event)
  }

  override func mouseExited(with event: NSEvent) {
    if inside {
      inside = false
      onExit?()
    }
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    let local = convert(point, from: superview)
    guard (shapeRect?(bounds) ?? bounds).contains(local) else { return nil }
    return super.hitTest(point)
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
