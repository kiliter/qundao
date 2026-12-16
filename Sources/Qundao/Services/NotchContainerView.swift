import AppKit
import QuartzCore

/// 刘海遮罩四角独立圆角半径（保持固定路径拓扑以便 `CASpringAnimation` 硬件插值）。
struct NotchCornerRadii: Equatable {
  var topLeft: CGFloat
  var topRight: CGFloat
  var bottomRight: CGFloat
  var bottomLeft: CGFloat

  static func bottomOnly(_ r: CGFloat) -> NotchCornerRadii {
    NotchCornerRadii(topLeft: 0, topRight: 0, bottomRight: r, bottomLeft: r)
  }

  static func bottomLeftOnly(_ r: CGFloat) -> NotchCornerRadii {
    NotchCornerRadii(topLeft: 0, topRight: 0, bottomRight: 0, bottomLeft: r)
  }

  static func uniform(_ r: CGFloat) -> NotchCornerRadii {
    NotchCornerRadii(topLeft: r, topRight: r, bottomRight: r, bottomLeft: r)
  }
}

/// 承载刘海工具条与展开内容，并用形状遮罩裁剪；透明外包络部分不响应点击和悬停。
///
/// 性能要点：
/// - 稳态（收起无过渡外包络时）仅注册 `.mouseEnteredAndExited`，鼠标在面板内移动零 `mouseMoved` 回调；
/// - 仅在外包络包含透明过桥区域或放大过渡动画期间启用 `.mouseMoved` 区分透明区与有效热区；
/// - `hitShapeRect` 与 `isHoverPointInside` 读取同步缓存几何框，避免在高频事件分发路径触发字体测量或业务集合过滤。
@MainActor
final class NotchContainerView: NSView {
  var onEnter: (() -> Void)?
  var onExit: (() -> Void)?
  var onBackgroundZoneClick: (() -> Void)?
  var hitShapeRect: ((NSRect) -> NSRect)?
  var isHitPointInside: ((NSPoint, NSRect) -> Bool)?
  var isHoverPointInside: ((NSPoint, NSRect) -> Bool)?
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
  private var barFadeToken = 0
  /// 当外包络窗口在动画启动前瞬间移动/扩大时，暂存平移对齐后的上一帧可见遮罩路径作为弹簧起点。
  private var pendingShiftedFromPath: CGPath?

  init(bar: NSView, content: NSView) {
    self.bar = bar
    self.content = content
    super.init(frame: .zero)
    wantsLayer = true
    layer?.backgroundColor = NSColor.black.cgColor
    // 遮罩以容器左上角 (0, bounds.maxY) 为原点、x 向右、y 向下。
    shape.isGeometryFlipped = true
    shape.fillColor = NSColor.black.cgColor
    shape.bounds = .zero
    shape.anchorPoint = .zero
    shape.actions = ["position": NSNull(), "bounds": NSNull(), "path": NSNull()]
    layer?.mask = shape
    addSubview(content)
    addSubview(bar)
    // 收起时 alpha 为 0、命中测试排除内容区，窗口也缩回工具条大小。
    content.alphaValue = 0
  }

  required init?(coder: NSCoder) { fatalError("不使用归档初始化") }

  override var isFlipped: Bool { false }

  /// 按容器局部坐标（AppKit 左下原点）直接定位工具条与展开内容宿主。
  func place(barFrame: NSRect, contentFrame: NSRect) {
    if bar.frame != barFrame {
      bar.frame = barFrame
    }
    if content.frame != contentFrame {
      content.frame = contentFrame
    }
  }

  func layoutContentImmediately() {
    content.layoutSubtreeIfNeeded()
  }

  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    shape.position = CGPoint(x: 0, y: bounds.maxY)
    CATransaction.commit()
  }

  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    shape.position = CGPoint(x: 0, y: bounds.maxY)
    CATransaction.commit()
  }

  /// 外包络窗口 `frame` 改变时，将当前屏幕上可见的遮罩路径同步平移到新窗口局部坐标系，保证 0 像素跳变。
  func shiftExistingMask(dx: CGFloat, dy: CGFloat) {
    guard abs(dx) > 0.01 || abs(dy) > 0.01 else { return }
    guard let current = shape.presentation()?.path ?? shape.path else { return }
    var transform = CGAffineTransform(translationX: dx, y: dy)
    guard let shifted = current.copy(using: &transform) else { return }
    pendingShiftedFromPath = shifted
    shape.removeAnimation(forKey: "path")
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    shape.path = shifted
    CATransaction.commit()
  }

  /// 固定元素拓扑（4 条边 + 4 段角三次贝塞尔曲线），保证任意圆角组合与位置偏移之间均可平滑硬件插值。
  private static func path(flippedRect rect: CGRect, radii: NotchCornerRadii) -> CGPath {
    let maxR = max(0, min(rect.width / 2, rect.height / 2))
    let tl = min(max(0, radii.topLeft), maxR)
    let tr = min(max(0, radii.topRight), maxR)
    let br = min(max(0, radii.bottomRight), maxR)
    let bl = min(max(0, radii.bottomLeft), maxR)
    let k: CGFloat = 0.55228475

    let minX = rect.minX
    let maxX = rect.maxX
    let minY = rect.minY
    let maxY = rect.maxY

    let p = CGMutablePath()
    p.move(to: CGPoint(x: minX + tl, y: minY))
    p.addLine(to: CGPoint(x: maxX - tr, y: minY))
    p.addCurve(
      to: CGPoint(x: maxX, y: minY + tr),
      control1: CGPoint(x: maxX - tr + tr * k, y: minY),
      control2: CGPoint(x: maxX, y: minY + tr - tr * k)
    )
    p.addLine(to: CGPoint(x: maxX, y: maxY - br))
    p.addCurve(
      to: CGPoint(x: maxX - br, y: maxY),
      control1: CGPoint(x: maxX, y: maxY - br + br * k),
      control2: CGPoint(x: maxX - br + br * k, y: maxY)
    )
    p.addLine(to: CGPoint(x: minX + bl, y: maxY))
    p.addCurve(
      to: CGPoint(x: minX, y: maxY - bl),
      control1: CGPoint(x: minX + bl - bl * k, y: maxY),
      control2: CGPoint(x: minX, y: maxY - bl + bl * k)
    )
    p.addLine(to: CGPoint(x: minX, y: minY + tl))
    p.addCurve(
      to: CGPoint(x: minX + tl, y: minY),
      control1: CGPoint(x: minX, y: minY + tl - tl * k),
      control2: CGPoint(x: minX + tl - tl * k, y: minY)
    )
    p.closeSubpath()
    return p
  }

  /// 返回动画稳定所需时间。`flippedRect` 以容器左上角为 `(0, 0)`、y 向下。
  @discardableResult
  func setShape(flippedRect: CGRect, radii: NotchCornerRadii, animated: Bool) -> Double {
    let target = Self.path(flippedRect: flippedRect, radii: radii)
    let shiftedFrom = pendingShiftedFromPath
    pendingShiftedFromPath = nil
    guard animated else {
      shape.removeAllAnimations()
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      shape.path = target
      CATransaction.commit()
      return 0
    }
    let from = shiftedFrom ?? shape.presentation()?.path ?? shape.path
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

  func setBarVisible(_ visible: Bool, animated: Bool) {
    barFadeToken += 1
    let token = barFadeToken
    bar.isHidden = false
    guard animated else {
      bar.alphaValue = visible ? 1 : 0
      return
    }
    guard barFadeToken == token else { return }
    NSAnimationContext.runAnimationGroup { ctx in
      ctx.duration = visible ? 0.16 : 0.10
      ctx.timingFunction = CAMediaTimingFunction(name: visible ? .easeOut : .easeIn)
      self.bar.animator().alphaValue = visible ? 1 : 0
    }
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

  private func evaluateHover(_ point: NSPoint) -> Bool {
    if let isHoverPointInside {
      return isHoverPointInside(point, bounds)
    }
    return (hitShapeRect?(bounds) ?? bounds).contains(point)
  }

  private func update(_ event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    let now = evaluateHover(point)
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

  override func mouseDown(with event: NSEvent) {
    let local = convert(event.locationInWindow, from: nil)
    if evaluateHit(local) {
      onBackgroundZoneClick?()
    } else {
      super.mouseDown(with: event)
    }
  }

  private func evaluateHit(_ point: NSPoint) -> Bool {
    if let isHitPointInside {
      return isHitPointInside(point, bounds)
    }
    return (hitShapeRect?(bounds) ?? bounds).contains(point)
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    let local = convert(point, from: superview)
    guard evaluateHit(local) else { return nil }
    return super.hitTest(point) ?? self
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
