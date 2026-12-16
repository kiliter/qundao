import QundaoCore
import SwiftUI

extension IslandActivity {
  /// 收起态左翼的短标签；空闲与暂停不显示。
  func compactLabel(now: Date) -> String? {
    switch phase {
    case .idle, .paused:
      return nil
    case .buffering:
      guard let deadline = buffer.deadline else { return "缓冲" }
      return String(format: "%.0fs", max(0, deadline.timeIntervalSince(now)).rounded(.up))
    case .judging:
      return "Jev"
    case .loading:
      return "读取"
    case .summarizing:
      return summaries.count > 1 ? "AI ×\(summaries.count)" : "AI"
    case .waiting:
      return "等 \(immediateWaiting + periodicWaiting)"
    case .retrying:
      guard let retryAt else { return "重试" }
      return "\(Int(max(0, retryAt.timeIntervalSince(now)).rounded(.up)))s"
    case .attention:
      return "+1"
    }
  }

  var needsClock: Bool {
    phase == .buffering || phase == .retrying || !buffer.isEmpty || retryAt != nil
  }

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
    case .paused:
      return ("已暂停", "监听已暂停")
    case .idle:
      if let lastAnalysis {
        return ("空闲", "全部处理完毕 · 上次摘要 \(lastAnalysis.formatted(.dateTime.hour().minute()))")
      }
      return ("空闲", "全部处理完毕")
    case .buffering:
      let left = buffer.deadline.map { max(0, $0.timeIntervalSince(now)) } ?? 0
      return (
        "缓冲中",
        buffer.count >= buffer.capacity
          ? "\(buffer.count) 条 · 容量已满"
          : "\(buffer.count) 条 · \(String(format: "%.1f", left))s 后提交"
      )
    case .judging:
      let rest = judgeBatches > 1 ? " · 余 \(judgeBatches - 1) 批" : ""
      return (usesJev ? "Jev 判断" : "本地识别", "\(judgingGroupName ?? "相关性") 判断中\(rest)")
    case .loading:
      return ("AI摘要", "\(summaries.first?.groupName ?? "群聊") · 读取全部未读")
    case .summarizing:
      if summaries.count > 1 {
        return ("AI摘要", "\(summaries.count)/\(concurrency) 个群同时摘要")
      }
      let first = summaries.first
      return ("AI摘要", "\(first?.groupName ?? "群聊") · \(first?.messages ?? 0) 条未读 · 第 \(max(1, first?.requests ?? 1)) 次请求")
    case .waiting:
      return ("排队中", queue)
    case .retrying:
      let left = retryAt.map { Int(max(0, $0.timeIntervalSince(now)).rounded(.up)) } ?? 0
      return ("失败重试", "\(left)s 后重试 · 进度未推进")
    case .attention:
      return ("新关注", "已生成新的关注内容")
    }
  }

  /// 三段流水线各自是否在进行（可并行点亮）。
  var stages: (buffer: Bool, judge: Bool, summary: Bool) {
    (!buffer.isEmpty, judging || (judgeBatches > 0 && phase == .judging), !summaries.isEmpty)
  }

  var hot: Bool {
    [.buffering, .judging, .loading, .summarizing, .attention].contains(phase)
  }
}

/// 收起态 / 状态牌徽记：四角星；处理中旋转，空闲为灰，失败反向慢转；上游断连主导时警戒黄底黑描边。
struct P5Emblem: View {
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

struct NotchBar: View {
  let controller: NotchController
  @Environment(AppStore.self) var store

  var body: some View {
    NotchBarContent(
      activity: store.activity,
      count: store.totalNotchFocusCount,
      expanded: controller.expanded,
      pinned: controller.pinned,
      layout: controller.barLayout,
      upstreamHealth: store.upstreamHealth,
      toggle: controller.toggle,
      todoCount: controller.compactTodoCount,
      todayTodoCount: controller.compactTodayTodoCount,
      mirrorCount: WindowMirrorManager.shared.activeSessionCount
    )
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
  var mirrorCount: Int = 0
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

  @ViewBuilder
  private var leftStatusCluster: some View {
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
        } else if !expanded, mirrorCount > 0 {
          HStack(spacing: 4) {
            Circle().fill(.white).frame(width: 5, height: 5)
            Text("投屏 \(mirrorCount)").font(P5.heavy(10)).monospacedDigit().foregroundStyle(.white).lineLimit(1)
          }
          .padding(.horizontal, 7).padding(.vertical, 2.5)
          .background(P5.red, in: P5Slant(slant: 0.14))
          .transition(.scale(scale: 0.2, anchor: .leading).combined(with: .opacity))
        }
      }
    }
  }

  @ViewBuilder
  private var rightCountCluster: some View {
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
  }

  var body: some View {
    Button(action: toggle) {
      Group {
        switch layout.style {
        case .centered:
          HStack(spacing: 0) {
            // 只有缓冲倒计时 / 重试倒数需要时钟；空闲或被断连主标替代时暂停。
            leftStatusCluster
              .padding(.horizontal, 8)
              .frame(width: layout.wingWidth(expanded: expanded))
              .clipped()

            Color.clear.frame(width: layout.centerWidth)

            rightCountCluster
              .padding(.horizontal, 8)
              .frame(width: layout.wingWidth(expanded: expanded))
              .clipped()
          }

        case .leftOfPhysicalNotch:
          HStack(spacing: 10) {
            leftStatusCluster
            Spacer(minLength: 0)
            rightCountCluster
          }
          .padding(.leading, 12)
          .padding(.trailing, 8 + layout.trailingJoinOverlap)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .overlay(alignment: .bottom) {
        if !expanded && upstreamHealth.hasIssue {
          NotchHazardBar()
            .padding(.trailing, layout.trailingJoinOverlap)
        }
      }
      .contentShape(Rectangle())
      .animation(reduceMotion ? nil : P5.pop, value: count)
      .animation(reduceMotion ? nil : P5.snap, value: activity.phase)
      .animation(reduceMotion ? nil : P5.snap, value: upstreamHealth.hasIssue)
      .animation(reduceMotion ? nil : P5.snap, value: upstreamHealth.compactLabel)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(barAccessibilityLabel)
    }
    .buttonStyle(.plain)
  }
}
