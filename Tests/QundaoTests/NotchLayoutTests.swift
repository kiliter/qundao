import AppKit
import QundaoCore
import SwiftUI
import XCTest
@testable import Qundao

final class NotchLayoutTests: XCTestCase {
  private struct FastRGBABitmap {
    let width: Int
    let height: Int
    let bytes: [UInt8]
  }

  private var rgbaCache: [ObjectIdentifier: FastRGBABitmap] = [:]

  override func tearDown() {
    rgbaCache.removeAll(keepingCapacity: false)
    super.tearDown()
  }
  @MainActor
  func testCameraGapStaysCenteredForScreenAndWidthSettings() async {
    for (screen, camera, hasNotch) in [(1512.0, 185.0, true), (1728, 220, true), (1920, 50, false)] {
      for active in [false, true] {
        for requested in [nil, 0, 500, 5000] as [Double?] {
          let layout = NotchBarLayout(centerWidth: camera, screenWidth: screen, hasNotch: hasNotch,
                                      preferredCompactWidth: requested, preferredExpandedWidth: 360,
                                      active: active, count: 999)
          for expanded in [false, true] {
            let width = layout.barWidth(expanded: expanded)
            let wing = layout.wingWidth(expanded: expanded)
            XCTAssertEqual(wing + camera / 2, width / 2, accuracy: 0.001)
            XCTAssertLessThanOrEqual(width, screen - 24)
            if expanded { XCTAssertLessThanOrEqual(width, layout.expandedWidth) }
          }
        }
      }
    }
  }

  @MainActor
  func testSliderMinimumMatchesIdleWidthAndExpandedBarDoesNotGrowWithActivity() async {
    for count in [0, 10, 999, 9999] {
      let idle = makeLayout(active: false, count: count, compact: 0)
      XCTAssertEqual(idle.minimumCompactWidth, idle.compactWidth)
      let active = makeLayout(active: true, count: count, compact: 0)
      XCTAssertEqual(idle.barWidth(expanded: true), active.barWidth(expanded: true))
      XCTAssertGreaterThanOrEqual(active.wingWidth(expanded: false), 108)
    }
    let narrow = makeLayout(active: false, count: 999, compact: 0)
    let wider = makeLayout(active: false, count: 999, compact: narrow.minimumCompactWidth + 2)
    XCTAssertEqual(wider.compactWidth - narrow.compactWidth, 2)
  }

  /// 直接渲染生产展示组件；不初始化 AppStore，不读取用户配置、缓存或网络。
  @MainActor
  func testRenderedBarKeepsCameraClearAndCountsVisible() async throws {
    let output = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("qundao-notch-layout", isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    let cases: [(String, IslandPhase, Int, Bool)] = [
      ("空闲三位计数", .idle, 999, false),
      ("重试三位倒计时", .retrying, 12, false),
      ("重试六位倒计时", .retrying, 9999, false),
      ("展开固定三位计数", .retrying, 999, true),
      ("展开固定四位计数", .idle, 9999, true),
      ("新关注四位计数", .attention, 9999, false),
    ]
    for (name, phase, count, expanded) in cases {
      var activity = IslandActivity()
      activity.phase = phase
      activity.retryAt = Date().addingTimeInterval(name.contains("六位") ? 999999 : 269)
      let layout = makeLayout(active: phase.isActive, count: count, compact: 0)
      let width = layout.barWidth(expanded: expanded)
      let view = NotchBarContent(activity: activity, count: count, expanded: expanded,
                                 pinned: expanded, layout: layout)
        .transaction { $0.animation = nil; $0.disablesAnimations = true }
        .frame(width: width, height: 32)
        .background(Color.black)
      let bitmap = try render(view, size: CGSize(width: width, height: 32))
      try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent("\(name).png"))
      let scale = Double(bitmap.pixelsWide) / width
      let centerStart = Int(ceil(layout.wingWidth(expanded: expanded) * scale))
      let centerEnd = Int(floor((layout.wingWidth(expanded: expanded) + layout.centerWidth) * scale))
      XCTAssertEqual(ink(bitmap, from: centerStart, to: centerEnd), 0, "\(name)：内容进入摄像头区域")
      XCTAssertGreaterThan(ink(bitmap, from: 0, to: centerStart), 20, "\(name)：左翼未绘制")
      if !expanded, let label = activity.compactLabel(now: Date()) {
        let labelReference = try render(Text(label).font(P5.heavy(11)).monospacedDigit().foregroundStyle(.white)
          .frame(width: 130, height: 32).background(Color.black), size: CGSize(width: 130, height: 32))
        XCTAssertGreaterThanOrEqual(Double(whiteInk(bitmap, from: 0, to: centerStart)),
          Double(whiteInk(labelReference, from: 0, to: labelReference.pixelsWide)) * 0.9,
          "\(name)：状态标签未完整绘制")
      }
      let reference = try render(Text(String(count)).font(P5.numeral(13)).foregroundStyle(.white)
        .frame(width: 130, height: 32).background(Color.black), size: CGSize(width: 130, height: 32))
      // 裁切或换行会显著减少数字像素；固定图标为红色，不计入白色像素。
      let visibleCount = phase == .attention ? ink(bitmap, from: centerEnd, to: bitmap.pixelsWide)
        : whiteInk(bitmap, from: centerEnd, to: bitmap.pixelsWide)
      let referenceCount = whiteInk(reference, from: 0, to: reference.pixelsWide)
      XCTAssertGreaterThanOrEqual(Double(visibleCount), Double(referenceCount) * 0.9, "\(name)：计数不完整")
    }
    print("刘海合成渲染：\(output.path)")
  }

  @MainActor
  func testUpstreamIssueWidensCompactBarSymmetricallyAndPreservesIdleWidth() async {
    for count in [0, 12, 999, 9999] {
      let idle = makeLayout(active: false, count: count, compact: 0, hasIssue: false)
      let issueOnly = makeLayout(active: false, count: count, compact: 0, hasIssue: true)
      let activeWithIssue = makeLayout(active: true, count: count, compact: 0, hasIssue: true)

      // 无断连时保持空闲宽度。
      XCTAssertEqual(idle.compactWidth, idle.idleWidth)
      XCTAssertEqual(idle.compactWidth, idle.minimumCompactWidth)

      // 有上游断连时收起宽度加宽，两翼至少 108pt 且保持摄像头严格居中。
      XCTAssertGreaterThan(issueOnly.compactWidth, idle.compactWidth)
      XCTAssertGreaterThanOrEqual(issueOnly.wingWidth(expanded: false), 108)
      XCTAssertEqual(issueOnly.wingWidth(expanded: false) + issueOnly.centerWidth / 2,
                     issueOnly.barWidth(expanded: false) / 2, accuracy: 0.001)
      // 展开态工具条不因断连加宽。
      XCTAssertEqual(issueOnly.barWidth(expanded: true), idle.barWidth(expanded: true))

      // 活跃态叠加断连时同样居中对称，且不超出屏幕宽度上限。
      XCTAssertGreaterThanOrEqual(activeWithIssue.wingWidth(expanded: false), 108)
      XCTAssertEqual(activeWithIssue.wingWidth(expanded: false) + activeWithIssue.centerWidth / 2,
                     activeWithIssue.barWidth(expanded: false) / 2, accuracy: 0.001)
      XCTAssertLessThanOrEqual(activeWithIssue.barWidth(expanded: false), 1512 - 24)
    }
  }

  @MainActor
  func testRenderedUpstreamFaultBarFitsLabelsWithoutEnteringCamera() async throws {
    let output = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("qundao-notch-layout", isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

    let alphaIssue = UpstreamIssue(kind: .alpha, shortStatus: "未连接", reason: "无法连接 Alpha")
    let mailIssue = UpstreamIssue(kind: .mail, shortStatus: "未运行", reason: "Apple「邮件」尚未打开")
    let summaryIssue = UpstreamIssue(kind: .summary, shortStatus: "超时", reason: "摘要请求超时")
    let decisionIssue = UpstreamIssue(kind: .decision, shortStatus: "回退本地", reason: "决策不可达")

    let cases: [(String, IslandPhase, Int, Bool, UpstreamHealth)] = [
      ("上游-消息断开", .idle, 12, false, UpstreamHealth(alpha: alphaIssue)),
      ("上游-邮件未开", .idle, 5, false, UpstreamHealth(mail: mailIssue, mailEnabled: true)),
      ("上游-摘要断开", .paused, 0, false, UpstreamHealth(summary: summaryIssue)),
      ("上游-决策断开", .retrying, 99, false, UpstreamHealth(decision: decisionIssue, decisionEnabled: true)),
      ("上游-2项断开", .waiting, 999, false, UpstreamHealth(alpha: alphaIssue, summary: summaryIssue)),
      ("上游-上游全断", .idle, 999, false, UpstreamHealth(alpha: alphaIssue, mail: mailIssue, summary: summaryIssue, decision: decisionIssue, mailEnabled: true, decisionEnabled: true)),
      ("上游-摘要中叠加断连", .summarizing, 999, false, UpstreamHealth(alpha: alphaIssue)),
      ("上游-展开态有断连", .idle, 999, true, UpstreamHealth(alpha: alphaIssue)),
    ]

    for (name, phase, count, expanded, health) in cases {
      var activity = IslandActivity()
      activity.phase = phase
      if phase == .summarizing {
        activity.summaries = [SummaryProgress(group: "g1", groupName: "研发群", loading: false, messages: 20, requests: 1)]
      }
      let layout = makeLayout(active: phase.isActive, count: count, compact: 0, hasIssue: health.hasIssue)
      let width = layout.barWidth(expanded: expanded)
      let view = NotchBarContent(activity: activity, count: count, expanded: expanded,
                                 pinned: expanded, layout: layout, upstreamHealth: health)
        .transaction { $0.animation = nil; $0.disablesAnimations = true }
        .frame(width: width, height: 32)
        .background(Color.black)
      let bitmap = try render(view, size: CGSize(width: width, height: 32))
      try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent("\(name).png"))

      let scale = Double(bitmap.pixelsWide) / width
      let centerStart = Int(ceil(layout.wingWidth(expanded: expanded) * scale))
      let centerEnd = Int(floor((layout.wingWidth(expanded: expanded) + layout.centerWidth) * scale))
      let hazardTop = max(0, bitmap.pixelsHigh - Int(ceil(4.0 * scale)))

      if expanded {
        // 展开态不显示底边警戒线，且摄像头区域完全清空。
        XCTAssertEqual(ink(bitmap, from: centerStart, to: centerEnd), 0, "\(name)：展开态内容进入摄像头区域")
        XCTAssertEqual(warnInk(bitmap, from: 0, to: bitmap.pixelsWide, yFrom: hazardTop, yTo: bitmap.pixelsHigh), 0,
                       "\(name)：展开态不应渲染收起底边警戒条")
      } else {
        // 收起态主内容行（底边 2.5pt 警戒线以上）严禁越界进入摄像头区域。
        XCTAssertEqual(ink(bitmap, from: centerStart, to: centerEnd, yFrom: 0, yTo: hazardTop), 0,
                       "\(name)：收起态标签或徽记越界进入摄像头区域")
        // 左翼应渲染警戒黄内容（主标签或叠加菱形点）。
        XCTAssertGreaterThan(warnInk(bitmap, from: 0, to: centerStart, yFrom: 0, yTo: hazardTop), 15,
                             "\(name)：左翼未呈现警戒黄标识")
        // 底边 2.5pt 警戒斜纹条存在。
        XCTAssertGreaterThan(warnInk(bitmap, from: 0, to: bitmap.pixelsWide, yFrom: hazardTop, yTo: bitmap.pixelsHigh), 20,
                             "\(name)：收起态底边缺少警戒斜纹条")
        // 活跃态叠加断连时，右翼还应绘制警戒黄三角角标。
        if phase == .summarizing {
          XCTAssertGreaterThan(warnInk(bitmap, from: centerEnd, to: bitmap.pixelsWide, yFrom: 0, yTo: hazardTop), 15,
                               "\(name)：运行中叠加断连时右翼缺少警戒三角角标")
        }
      }

      if count > 0 {
        let reference = try render(Text(String(count)).font(P5.numeral(13)).foregroundStyle(.white)
          .frame(width: 130, height: 32).background(Color.black), size: CGSize(width: 130, height: 32))
        let visibleCount = whiteInk(bitmap, from: centerEnd, to: bitmap.pixelsWide, yFrom: 0, yTo: hazardTop)
        let referenceCount = whiteInk(reference, from: 0, to: reference.pixelsWide)
        XCTAssertGreaterThanOrEqual(Double(visibleCount), Double(referenceCount) * 0.9, "\(name)：右翼计数不完整")
      }
    }
  }

  /// 360pt 最小展开宽度回归验证：确保标题徽章、三路状态灯、两行异常头与策略标签、操作按钮完整排版且高度受控。
  @MainActor
  func testUpstreamBannerFitsMinimum360ExpandedWidthWithoutTruncation() async throws {
    let output = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("qundao-notch-layout", isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

    let alphaIssue = UpstreamIssue(kind: .alpha, shortStatus: "推送断开", reason: "实时 SSE 推送已中断，正在退避重连")
    let mailIssue = UpstreamIssue(kind: .mail, shortStatus: "未运行", reason: "Apple「邮件」尚未打开，无法实时读取收件箱新邮件。")
    let summaryIssue = UpstreamIssue(
      kind: .summary,
      shortStatus: "鉴权失败",
      reason: "摘要模型请求失败（401）：请检查 API Key 或模型权限",
      retryAt: Date().addingTimeInterval(24)
    )
    let decisionIssue = UpstreamIssue(
      kind: .decision,
      shortStatus: "回退本地",
      reason: "决策服务不可达，已自动回退本地规则继续识别",
      retryAt: Date().addingTimeInterval(-10)
    )

    let cases: [(String, UpstreamHealth, CGFloat)] = [
      ("上游告警卡-360pt-邮件未开单异常", UpstreamHealth(mail: mailIssue, mailEnabled: true, decisionEnabled: false), 260),
      ("上游告警卡-360pt-摘要单异常", UpstreamHealth(summary: summaryIssue, decisionEnabled: false), 260),
      ("上游告警卡-360pt-四路全断", UpstreamHealth(alpha: alphaIssue, mail: mailIssue, summary: summaryIssue, decision: decisionIssue, mailEnabled: true, decisionEnabled: true), 310),
    ]

    for (name, health, canvasHeight) in cases {
      var measured: CGFloat = 0
      let view = VStack(spacing: 0) {
        NotchUpstreamBanner(health: health, animate: true, onMeasure: { measured = $0 })
        Spacer(minLength: 0)
      }
      .transaction { $0.animation = nil; $0.disablesAnimations = true }
      .frame(width: 360, height: canvasHeight, alignment: .top)
      .background(Color.black)

      let host = NSHostingView(rootView: view)
      host.sizingOptions = []
      host.safeAreaRegions = []
      host.frame = CGRect(origin: .zero, size: CGSize(width: 360, height: canvasHeight))
      host.appearance = NSAppearance(named: .darkAqua)
      host.layoutSubtreeIfNeeded()
      try await Task.sleep(nanoseconds: 50_000_000)
      host.layoutSubtreeIfNeeded()

      let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
      host.cacheDisplay(in: host.bounds, to: bitmap)
      try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent("\(name).png"))

      // 告警卡必须上报有效测量高度，且因明细上限 180pt 总高不会失控撑爆展开面板。
      XCTAssertGreaterThan(measured, 100, "\(name)：未上报有效告警卡高度")
      XCTAssertLessThanOrEqual(measured, 300, "\(name)：告警卡高度未受 180pt 明细上限约束")

      let scale = Double(bitmap.pixelsWide) / 360.0
      // 顶边 4pt 警戒斜纹条存在。
      XCTAssertGreaterThan(warnInk(bitmap, from: Int(14 * scale), to: Int(342 * scale), yFrom: 0, yTo: Int(12 * scale)), 30,
                           "\(name)：缺少顶部警戒斜纹条")
      // 标题行左侧「上游断连」警戒徽章完整绘制。
      XCTAssertGreaterThan(warnInk(bitmap, from: Int(20 * scale), to: Int(90 * scale), yFrom: Int(6 * scale), yTo: Int(36 * scale)), 80,
                           "\(name)：标题行左侧警戒徽章未完整绘制")
      // 四路状态灯矩阵（消息 / 邮件 / 摘要 / 决策）四等分区域均有内容绘制。
      let matrixTop = Int(34 * scale)
      let matrixBottom = Int(72 * scale)
      for col in 0..<4 {
        let colStart = Int((24.0 + Double(col) * 77.0) * scale)
        let colEnd = Int((24.0 + Double(col + 1) * 77.0) * scale)
        XCTAssertGreaterThan(ink(bitmap, from: colStart, to: colEnd, yFrom: matrixTop, yTo: matrixBottom), 25,
                             "\(name)：四路状态灯第 \(col + 1) 列内容异常")
      }
    }
  }

  @MainActor
  func testRenderedBarWithTodoCountKeepsCameraClearAndRendersTodoChip() async throws {
    let output = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("qundao-notch-layout", isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

    let cases: [(String, IslandPhase, Int, Int, Int, Bool)] = [
      ("双拼徽章-收起今日必做", .idle, 3, 3, 12, false),
      ("双拼徽章-收起今日已清", .idle, 3, 0, 12, false),
      ("双拼徽章-收起四位主计数", .attention, 999, 12, 99, false),
      ("双拼徽章-展开固定", .idle, 12, 3, 12, true),
      ("双拼徽章-全清零", .idle, 0, 0, 0, false),
    ]

    for (name, phase, count, todayCount, todoCount, expanded) in cases {
      var activity = IslandActivity()
      activity.phase = phase
      let baseline = NotchBarLayout(
        centerWidth: 185,
        screenWidth: 1512,
        hasNotch: true,
        preferredCompactWidth: 0,
        preferredExpandedWidth: 440,
        active: phase.isActive,
        count: count,
        hasIssue: false,
        todoCount: nil
      )
      let layout = NotchBarLayout(
        centerWidth: 185,
        screenWidth: 1512,
        hasNotch: true,
        preferredCompactWidth: 0,
        preferredExpandedWidth: 440,
        active: phase.isActive,
        count: count,
        hasIssue: false,
        todoCount: todoCount,
        todayTodoCount: todayCount
      )
      XCTAssertGreaterThan(layout.minimumCompactWidth, baseline.minimumCompactWidth)
      XCTAssertEqual(
        layout.wingWidth(expanded: expanded) + layout.centerWidth / 2,
        layout.barWidth(expanded: expanded) / 2,
        accuracy: 0.001
      )

      let width = layout.barWidth(expanded: expanded)
      let view = NotchBarContent(
        activity: activity,
        count: count,
        expanded: expanded,
        pinned: expanded,
        layout: layout,
        todoCount: todoCount,
        todayTodoCount: todayCount
      )
      .transaction { $0.animation = nil; $0.disablesAnimations = true }
      .frame(width: width, height: 32)
      .background(Color.black)

      let bitmap = try render(view, size: CGSize(width: width, height: 32))
      try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent("\(name).png"))

      let scale = Double(bitmap.pixelsWide) / width
      let centerStart = Int(ceil(layout.wingWidth(expanded: expanded) * scale))
      let centerEnd = Int(floor((layout.wingWidth(expanded: expanded) + layout.centerWidth) * scale))
      XCTAssertEqual(ink(bitmap, from: centerStart, to: centerEnd), 0, "\(name)：[今/待] 双拼徽章或计数越界进入摄像头区域")
      XCTAssertGreaterThan(ink(bitmap, from: centerEnd, to: bitmap.pixelsWide), 100, "\(name)：右翼主计数与 [今/待] 徽章未完整绘制")
    }
  }

  @MainActor
  func testLeftOfPhysicalNotchCompactStyleRemovesCenterGapAndKeepsJoinClear() async throws {
    var idleActivity = IslandActivity()
    idleActivity.phase = .idle

    let compactLayout = NotchBarLayout(
      centerWidth: 185,
      screenWidth: 1512,
      hasNotch: true,
      preferredCompactWidth: nil,
      preferredExpandedWidth: 440,
      active: false,
      count: 0,
      hasIssue: false,
      todoCount: 7,
      todayTodoCount: 5,
      style: .leftOfPhysicalNotch,
      physicalNotchLeftX: 663.5,
      trailingJoinOverlap: NotchScreenMetrics.physicalNotchJoinOverlap
    )
    // 去除中间 185pt 摄像头空白后，常态紧凑总宽应显著小于居中双翼模式（< 180pt）
    XCTAssertEqual(compactLayout.centerWidth, 0)
    XCTAssertLessThan(compactLayout.compactWidth, 180)

    let activeLayout = NotchBarLayout(
      centerWidth: 185,
      screenWidth: 1512,
      hasNotch: true,
      preferredCompactWidth: nil,
      preferredExpandedWidth: 440,
      active: true,
      count: 12,
      hasIssue: false,
      todoCount: 7,
      todayTodoCount: 5,
      style: .leftOfPhysicalNotch,
      physicalNotchLeftX: 663.5,
      trailingJoinOverlap: NotchScreenMetrics.physicalNotchJoinOverlap
    )
    XCTAssertGreaterThan(activeLayout.compactWidth, compactLayout.compactWidth)

    let width = compactLayout.barWidth(expanded: false)
    let view = NotchBarContent(
      activity: idleActivity,
      count: 0,
      expanded: false,
      pinned: false,
      layout: compactLayout,
      todoCount: 7,
      todayTodoCount: 5
    )
    .transaction { $0.animation = nil; $0.disablesAnimations = true }
    .frame(width: width, height: 32)
    .background(Color.black)

    let bitmap = try render(view, size: CGSize(width: width, height: 32))
    let scale = Double(bitmap.pixelsWide) / width
    let overlapStart = Int(ceil((width - NotchScreenMetrics.physicalNotchJoinOverlap) * scale))
    // 右侧深入物理刘海内部的 10pt 融合重叠区不应绘制内容像素，避免被物理摄像头边框遮挡
    XCTAssertEqual(ink(bitmap, from: overlapStart, to: bitmap.pixelsWide), 0, "物理刘海融合重叠区内不应有文字或徽章像素")
    // 左侧四角星与右侧 [今 5 | 待 7] 徽章均完整渲染
    XCTAssertGreaterThan(ink(bitmap, from: 0, to: Int(40 * scale)), 20, "左侧四角星未绘制")
    XCTAssertGreaterThan(ink(bitmap, from: Int(40 * scale), to: overlapStart), 120, "计数与 [今 5 | 待 7] 徽章未完整绘制")
  }

  @MainActor
  private func makeLayout(active: Bool, count: Int, compact: Double?, hasIssue: Bool = false) -> NotchBarLayout {
    NotchBarLayout(centerWidth: 185, screenWidth: 1512, hasNotch: true,
                   preferredCompactWidth: compact, preferredExpandedWidth: 360,
                   active: active, count: count, hasIssue: hasIssue)
  }

  @MainActor
  private func render<V: View>(_ view: V, size: CGSize) throws -> NSBitmapImageRep {
    let host = NSHostingView(rootView: view)
    host.sizingOptions = []
    host.safeAreaRegions = []
    host.frame = CGRect(origin: .zero, size: size)
    host.appearance = NSAppearance(named: .darkAqua)
    host.layoutSubtreeIfNeeded()
    let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: bitmap)
    return bitmap
  }

  private func ink(_ bitmap: NSBitmapImageRep, from: Int, to: Int, yFrom: Int = 0, yTo: Int? = nil) -> Int {
    pixels(bitmap, from: from, to: to, yFrom: yFrom, yTo: yTo) { r, g, b in max(r, g, b) > 0.25 }
  }

  private func whiteInk(_ bitmap: NSBitmapImageRep, from: Int, to: Int, yFrom: Int = 0, yTo: Int? = nil) -> Int {
    pixels(bitmap, from: from, to: to, yFrom: yFrom, yTo: yTo) { r, g, b in min(r, g, b) > 0.6 }
  }

  private func warnInk(_ bitmap: NSBitmapImageRep, from: Int, to: Int, yFrom: Int = 0, yTo: Int? = nil) -> Int {
    // 兼容温和脉冲透明度（0.35~0.95）下的警戒黄（#FFB800）像素，同时排除红色与灰白色。
    pixels(bitmap, from: from, to: to, yFrom: yFrom, yTo: yTo) { r, g, b in
      r > 0.28 && g > 0.18 && r > g && (g - b) > 0.12 && b < 0.25
    }
  }

  private func fastBitmap(for bitmap: NSBitmapImageRep) -> FastRGBABitmap? {
    let key = ObjectIdentifier(bitmap)
    if let cached = rgbaCache[key] {
      return cached
    }
    let width = bitmap.pixelsWide
    let height = bitmap.pixelsHigh
    guard width > 0, height > 0, let cgImage = bitmap.cgImage else {
      return nil
    }
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    let drawn = bytes.withUnsafeMutableBytes { rawBuffer -> Bool in
      guard let base = rawBuffer.baseAddress,
            let ctx = CGContext(
              data: base,
              width: width,
              height: height,
              bitsPerComponent: 8,
              bytesPerRow: width * 4,
              space: colorSpace,
              bitmapInfo: bitmapInfo
            )
      else {
        return false
      }
      ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
      return true
    }
    guard drawn else { return nil }
    let converted = FastRGBABitmap(width: width, height: height, bytes: bytes)
    rgbaCache[key] = converted
    return converted
  }

  private func pixels(_ bitmap: NSBitmapImageRep, from: Int, to: Int, yFrom: Int = 0, yTo: Int? = nil,
                      matches: (CGFloat, CGFloat, CGFloat) -> Bool) -> Int {
    let lowerY = max(0, yFrom)
    let upperY = min(yTo ?? bitmap.pixelsHigh, bitmap.pixelsHigh)
    let lowerX = max(0, from)
    let upperX = min(to, bitmap.pixelsWide)
    guard lowerY < upperY, lowerX < upperX else { return 0 }

    if let fast = fastBitmap(for: bitmap) {
      var count = 0
      let width = fast.width
      fast.bytes.withUnsafeBufferPointer { ptr in
        for y in lowerY..<upperY {
          let rowBase = y * width
          for x in lowerX..<upperX {
            let offset = (rowBase + x) << 2
            let a = ptr[offset + 3]
            guard a >= 128 else { continue }
            let invA = 1.0 / CGFloat(a)
            let r = CGFloat(ptr[offset]) * invA
            let g = CGFloat(ptr[offset + 1]) * invA
            let b = CGFloat(ptr[offset + 2]) * invA
            if matches(r, g, b) {
              count += 1
            }
          }
        }
      }
      return count
    }

    var count = 0
    for y in lowerY..<upperY {
      for x in lowerX..<upperX {
        if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
           color.alphaComponent > 0.5, matches(color.redComponent, color.greenComponent, color.blueComponent) {
          count += 1
        }
      }
    }
    return count
  }
}
