import QundaoCore
import SwiftUI

/// 独立子视图订阅高频 `store.activity`，将 200ms 工作循环状态变化隔离在 46pt 状态栏内，
/// 彻底避免触发 `NotchExpandedContent` 列表与卡片树重排。
struct NotchStatusStripHost: View {
  let animate: Bool
  @Environment(AppStore.self) private var store

  var body: some View {
    P5StatusStrip(
      activity: store.activity,
      interval: store.preferences.bufferInterval,
      usesJev: store.preferences.usesJev,
      lastAnalysis: store.lastAnalysis,
      queue: store.queueDescription,
      upstreamHealth: store.upstreamHealth,
      animate: animate
    )
  }
}

/// 独立子视图订阅新关注阶段，并在连续新关注到达时自动取消前一次横幅动画，防止抽搐瞬移。
struct NotchCutInHost: View {
  let definite: Bool
  let hasNewMail: Bool
  var hasPulseAlert = false
  @Environment(AppStore.self) private var store

  var body: some View {
    P5CutIn(
      active: store.activity.phase == .attention,
      definite: definite,
      hasNewMail: hasNewMail,
      hasPulseAlert: hasPulseAlert
    )
  }
}

/// 局部订阅单群是否处于 AI 摘要中的小标签，避免摘要进度微变重刷整张微信群卡片。
struct NotchGroupUpdatingIndicator: View {
  let groupID: String
  @Environment(AppStore.self) private var store
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var sweep = false

  private var isUpdating: Bool {
    store.activity.summaries.contains { $0.group == groupID }
  }

  var body: some View {
    if isUpdating {
      HStack(spacing: 4) {
        Rectangle()
          .fill(P5.red)
          .frame(width: 6, height: 6)
          .rotationEffect(.degrees(45))
          .opacity(sweep ? 0.2 : 1)
        Text("更新中").kerning(1)
      }
      .font(P5.heavy(10))
      .foregroundStyle(P5.red)
      .transition(.opacity)
      .onAppear { startPulse() }
      .onChange(of: reduceMotion) { _, _ in startPulse() }
    }
  }

  private func startPulse() {
    sweep = false
    guard !reduceMotion else { return }
    withAnimation(.linear(duration: 1.1).repeatForever(autoreverses: true)) {
      sweep = true
    }
  }
}

/// 局部订阅单群卡片底板红色扫光动画。
struct NotchGroupUpdatingSweepOverlay: View {
  let groupID: String
  @Environment(AppStore.self) private var store
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var sweep = false

  private var isUpdating: Bool {
    store.activity.summaries.contains { $0.group == groupID }
  }

  var body: some View {
    if isUpdating && !reduceMotion {
      GeometryReader { proxy in
        LinearGradient(colors: [.clear, P5.red.opacity(0.22), .clear], startPoint: .leading, endPoint: .trailing)
          .frame(width: proxy.size.width * 0.4)
          .offset(x: sweep ? proxy.size.width : -proxy.size.width * 0.4)
      }
      .clipShape(P5CardShape())
      .allowsHitTesting(false)
      .onAppear {
        sweep = false
        withAnimation(.linear(duration: 1.1).repeatForever(autoreverses: false)) {
          sweep = true
        }
      }
    }
  }
}

/// 新关注插播：红色斜横幅从左冲入、停留、从右冲出。减少动态效果时不播放。
private struct P5CutIn: View {
  let active: Bool
  let definite: Bool
  var hasNewMail = false
  var hasPulseAlert = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var position: CGFloat = -1.3
  @State private var visible = false
  @State private var playTask: Task<Void, Never>?

  private var bannerTitle: String {
    if definite { return "有人找你！" }
    if hasPulseAlert { return "机能异常告警！" }
    if hasNewMail { return "新邮件待办！" }
    return "新的关注！"
  }

  var body: some View {
    GeometryReader { proxy in
      if visible {
        Text(bannerTitle)
          .font(P5.heavy(26)).kerning(4).foregroundStyle(.white)
          .shadow(color: .black, radius: 0, x: 3, y: 3)
          .frame(width: proxy.size.width * 1.3, height: 60)
          .background(P5.red)
          .overlay(Rectangle().stroke(.black, lineWidth: 6))
          .padding(6).background(.white)
          .rotationEffect(.degrees(-8))
          .position(x: proxy.size.width / 2 + position * proxy.size.width, y: proxy.size.height * 0.45)
      }
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
    .onChange(of: active) { _, now in
      if now { play() }
    }
    .onDisappear {
      playTask?.cancel()
      playTask = nil
    }
  }

  private func play() {
    playTask?.cancel()
    guard !reduceMotion else {
      visible = false
      return
    }
    var tx = Transaction()
    tx.disablesAnimations = true
    withTransaction(tx) {
      position = -1.3
      visible = true
    }
    playTask = Task { @MainActor in
      withAnimation(.timingCurve(0.7, 0, 0.2, 1, duration: 0.26)) { position = 0 }
      try? await Task.sleep(nanoseconds: 900_000_000)
      guard !Task.isCancelled else { return }
      withAnimation(.timingCurve(0.7, 0, 0.2, 1, duration: 0.26)) { position = 1.3 }
      try? await Task.sleep(nanoseconds: 300_000_000)
      guard !Task.isCancelled else { return }
      visible = false
    }
  }
}

/// 状态条：斜切状态牌（切换时从左侧打出）+ 三段箭头流水线 + 缓冲倒计时条。
private struct P5StatusStrip: View {
  let activity: IslandActivity
  let interval: Double
  let usesJev: Bool
  let lastAnalysis: Date?
  let queue: String
  var upstreamHealth: UpstreamHealth = UpstreamHealth()
  let animate: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    TimelineView(.animation(minimumInterval: 0.1, paused: !activity.needsClock || !animate)) { context in
      let now = activity.needsClock ? context.date : Date()
      let plate = activity.plate(now: now, usesJev: usesJev, lastAnalysis: lastAnalysis, queue: queue)
      let stages = activity.stages
      let jevWarn = upstreamHealth.decision != nil && upstreamHealth.decisionEnabled && !stages.judge
      let summaryWarn = upstreamHealth.summary != nil && !stages.summary
      VStack(alignment: .leading, spacing: 5) {
        HStack(spacing: 8) {
          HStack(spacing: 7) {
            Text(plate.title).font(P5.heavy(13)).kerning(1).fixedSize()
            Text(plate.detail).font(.system(size: 10.5, weight: .medium)).monospacedDigit().lineLimit(1)
              .foregroundStyle(activity.hot ? Color.white.opacity(0.82) : Color(white: 0.3))
          }
          .foregroundStyle(activity.hot ? .white : .black)
          .padding(.leading, 10).padding(.trailing, 16).frame(height: 28)
          .background(activity.hot ? P5.red : .white, in: P5Slant(slant: -0.035))
          .id(activity.phase)
          .transition(reduceMotion ? .opacity : .asymmetric(
            insertion: .scale(scale: 0.05, anchor: .leading).combined(with: .opacity),
            removal: .opacity
          ))
          .layoutPriority(1)

          Spacer(minLength: 0)

          HStack(spacing: 2) {
            chevron("缓冲中", on: stages.buffer, first: true)
            chevron(usesJev ? (jevWarn ? "Jev !" : "Jev 判断") : "本地识别", on: stages.judge, warn: jevWarn, first: false)
            chevron(summaryWarn ? "AI !" : "AI摘要", on: stages.summary, dim: activity.phase == .retrying, warn: summaryWarn, first: false)
          }
          .fixedSize()
        }
        .frame(height: 30)

        GeometryReader { proxy in
          let fraction = activity.buffer.deadline.map { max(0, min(1, $0.timeIntervalSince(now) / max(0.1, interval))) } ?? 0
          ZStack(alignment: .leading) {
            Rectangle().fill(Color(white: 0.14))
            Rectangle().fill(P5.red).frame(width: proxy.size.width * fraction)
          }
          .transformEffect(CGAffineTransform(a: 1, b: 0, c: -0.6, d: 1, tx: 0, ty: 0))
        }
        .frame(height: 3)
        .opacity(activity.buffer.isEmpty ? 0 : 1)
      }
    }
    .animation(reduceMotion ? nil : P5.snap, value: activity.phase)
    .accessibilityElement(children: .combine)
  }

  private func chevron(_ title: String, on: Bool, dim: Bool = false, warn: Bool = false, first: Bool) -> some View {
    let fg: Color = on ? .white : (warn ? P5.warn : (dim ? Color(white: 0.75) : Color(white: 0.45)))
    let bg: Color = on ? P5.red : (warn ? P5.warn.opacity(0.22) : (dim ? Color(white: 0.24) : Color(white: 0.12)))
    return Text(title)
      .font(P5.heavy(9.5))
      .lineLimit(1)
      .foregroundStyle(fg)
      .padding(.leading, first ? 9 : 12)
      .padding(.trailing, 11)
      .frame(height: 22)
      .background(bg, in: P5Chevron(first: first))
      .overlay(alignment: .bottom) {
        if warn && !on {
          Rectangle().fill(P5.warn).frame(height: 2)
        }
      }
      .clipShape(P5Chevron(first: first))
  }
}

/// 展开态上游告警按钮：警戒主钮或暗色次钮，悬停反白。
private struct P5UpstreamButton: View {
  let title: String
  var primary = false
  var disabled = false
  let action: () -> Void
  @State private var hovering = false

  var body: some View {
    Button(action: action) {
      Text(title)
        .font(P5.heavy(10)).kerning(0.4).lineLimit(1)
        .foregroundStyle(hovering && !disabled ? Color.black : (primary ? Color.black : .white))
        .padding(.horizontal, 9).padding(.vertical, 5)
        .background(
          hovering && !disabled ? Color.white : (primary ? P5.warn : Color(red: 0.165, green: 0.165, blue: 0.188)),
          in: P5Slant(slant: 0.06)
        )
    }
    .buttonStyle(.plain)
    .fixedSize()
    .disabled(disabled)
    .opacity(disabled ? 0.5 : 1)
    .onHover { hovering = $0 }
  }
}

/// 展开态上游连接异常告警卡（方案 A：警戒黄黑配色）。仅在存在断连时渲染。
struct NotchUpstreamBanner: View {
  let health: UpstreamHealth
  let animate: Bool
  var onProbeAlpha: () -> Void = {}
  var onLaunchMail: () -> Void = {}
  var onProbeMail: () -> Void = {}
  var onOpenConnection: () -> Void = {}
  var onMeasure: (CGFloat) -> Void = { _ in }
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var compact = false
  @State private var toggleHovering = false
  @State private var detailsContentHeight: CGFloat = 0
  @State private var retryClockExpired = false

  private enum LampState { case ok, fault, off }
  private struct RetryClockKey: Equatable {
    let animate: Bool
    let compact: Bool
    let deadline: Date?
  }

  private var issues: [UpstreamIssue] { health.activeIssues }

  private var latestRetryAt: Date? {
    issues.compactMap(\.retryAt).max()
  }

  private var summaryTitle: String {
    if issues.count == 1 {
      return "\(issues[0].kind.displayName) 连接异常"
    }
    let shorts = issues.map(\.kind.shortName).joined(separator: " / ")
    return "\(issues.count) 个上游服务连接异常（\(shorts)）"
  }

  private var needsRetryClock: Bool {
    guard animate, !compact, !retryClockExpired, let latestRetryAt else { return false }
    return latestRetryAt.timeIntervalSinceNow > 0
  }

  var body: some View {
    VStack(spacing: 0) {
      P5HazardStripe(stripeWidth: 7, gapWidth: 7, background: Color(white: 0.07))
        .frame(height: 4)
      headerRow
      if !compact {
        Rectangle().fill(Color(white: 0.14)).frame(height: 1)
        statusMatrix
        detailsSection
      }
    }
    .background(Color(red: 0.067, green: 0.067, blue: 0.075))
    .overlay(Rectangle().stroke(P5.warn.opacity(0.55), lineWidth: 1.5))
    .background(
      Rectangle()
        .fill(P5.warn.opacity(0.92))
        .offset(x: 4, y: 4)
    )
    .padding(.leading, 14).padding(.trailing, 18)
    .padding(.top, 2).padding(.bottom, 10)
    .background(GeometryReader { proxy in
      Color.clear
        .onAppear { onMeasure(proxy.size.height) }
        .onChange(of: proxy.size.height) { _, height in onMeasure(height) }
    })
    .task(id: RetryClockKey(animate: animate, compact: compact, deadline: latestRetryAt)) {
      guard animate, !compact, let deadline = latestRetryAt else {
        retryClockExpired = false
        return
      }
      let remaining = deadline.timeIntervalSinceNow
      guard remaining > 0 else {
        retryClockExpired = true
        return
      }
      retryClockExpired = false
      // 倒计时到点后额外留 0.6s 刷新成最终被动提示，随后停止 TimelineView 避免空转。
      try? await Task.sleep(nanoseconds: UInt64((remaining + 0.6) * 1_000_000_000))
      guard !Task.isCancelled else { return }
      retryClockExpired = true
    }
    .accessibilityElement(children: .contain)
  }

  private var headerRow: some View {
    HStack(spacing: 6) {
      Text("上游断连")
        .font(P5.heavy(10)).kerning(0.6).lineLimit(1)
        .foregroundStyle(.black)
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(P5.warn, in: P5Slant(slant: 0.08))
        .fixedSize()
      Text(summaryTitle)
        .font(P5.heavy(11.5)).foregroundStyle(.white)
        .lineLimit(1).truncationMode(.tail)
        .frame(maxWidth: .infinity, alignment: .leading)
      Button {
        withAnimation(reduceMotion ? nil : P5.snap) { compact.toggle() }
      } label: {
        Text(compact ? "展开详情 ▾" : "收起详情 ▴")
          .font(.system(size: 10, weight: .heavy)).lineLimit(1)
          .foregroundStyle(toggleHovering ? Color.black : Color(white: 0.74))
          .padding(.horizontal, 7).padding(.vertical, 4)
          .background(toggleHovering ? Color.white : Color(red: 0.122, green: 0.122, blue: 0.133), in: P5Slant(slant: 0.08))
      }
      .buttonStyle(.plain)
      .fixedSize()
      .onHover { toggleHovering = $0 }
    }
    .padding(.horizontal, 10)
    .padding(.vertical, compact ? 6 : 7)
  }

  private var statusMatrix: some View {
    let alphaLamp: (LampState, String) = health.alpha.map { (.fault, $0.shortStatus) } ?? (.ok, "在线")
    let mailLamp: (LampState, String) = {
      if !health.mailEnabled { return (.off, "未开启") }
      if let mail = health.mail { return (.fault, mail.shortStatus) }
      return (.ok, "在线")
    }()
    let summaryLamp: (LampState, String) = health.summary.map { (.fault, $0.shortStatus) } ?? (.ok, "正常")
    let decisionLamp: (LampState, String) = {
      if !health.decisionEnabled { return (.off, "本地") }
      if let decision = health.decision { return (.fault, decision.shortStatus) }
      return (.ok, "正常")
    }()
    return HStack(spacing: 3) {
      statusPill(title: "消息", state: alphaLamp.0, status: alphaLamp.1)
      statusPill(title: "邮件", state: mailLamp.0, status: mailLamp.1)
      statusPill(title: "摘要", state: summaryLamp.0, status: summaryLamp.1)
      statusPill(title: "决策", state: decisionLamp.0, status: decisionLamp.1)
    }
    .padding(.horizontal, 10).padding(.top, 7).padding(.bottom, 6)
  }

  private func statusPill(title: String, state: LampState, status: String) -> some View {
    let bg: Color = state == .fault ? P5.warn.opacity(0.12) : Color(red: 0.102, green: 0.102, blue: 0.114)
    let border: Color = state == .fault ? P5.warn.opacity(0.65) : Color(red: 0.165, green: 0.165, blue: 0.180)
    let statusColor: Color = switch state {
    case .fault: P5.warn
    case .ok: Color(red: 0.427, green: 0.851, blue: 0.557)
    case .off: Color(white: 0.55)
    }
    return HStack(spacing: 3) {
      Group {
        switch state {
        case .ok:
          Circle().fill(P5.ok).frame(width: 6.5, height: 6.5)
        case .fault:
          Rectangle().fill(P5.warn).frame(width: 6, height: 6).rotationEffect(.degrees(45))
        case .off:
          Circle().fill(Color(white: 0.4)).frame(width: 6.5, height: 6.5)
        }
      }
      Text(title).font(P5.heavy(10)).foregroundStyle(.white).lineLimit(1).fixedSize()
      Spacer(minLength: 1)
      Text(status).font(.system(size: 9, weight: .heavy)).foregroundStyle(statusColor)
        .lineLimit(1).minimumScaleFactor(0.7)
    }
    .padding(.horizontal, 4.5).padding(.vertical, 5)
    .frame(maxWidth: .infinity)
    .background(bg)
    .overlay(Rectangle().stroke(border, lineWidth: 1))
    .opacity(state == .off ? 0.55 : 1)
  }

  private var detailsSection: some View {
    TimelineView(.animation(minimumInterval: 0.5, paused: !needsRetryClock)) { context in
      let now = needsRetryClock ? context.date : Date()
      let maxDetailsHeight: CGFloat = 180
      let resolvedHeight: CGFloat? = detailsContentHeight > 0 ? min(maxDetailsHeight, detailsContentHeight) : nil
      ScrollView {
        VStack(spacing: 6) {
          ForEach(issues) { issue in
            issueRow(issue, now: now)
          }
        }
        .background(GeometryReader { proxy in
          Color.clear
            .onAppear { detailsContentHeight = proxy.size.height }
            .onChange(of: proxy.size.height) { _, height in detailsContentHeight = height }
        })
      }
      .scrollDisabled(detailsContentHeight <= maxDetailsHeight)
      .scrollIndicators(.automatic)
      .frame(height: resolvedHeight)
      .padding(.horizontal, 10).padding(.top, 2).padding(.bottom, 8)
    }
  }

  private func issueRow(_ issue: UpstreamIssue, now: Date) -> some View {
    let isProbe = issue.kind.detectionPolicy == .activeProbe
    return VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 6) {
        Text(issue.kind.displayName)
          .font(P5.heavy(11)).foregroundStyle(.white)
          .lineLimit(1).truncationMode(.tail)
        Spacer(minLength: 4)
        Text("\(issue.occurredAt.formatted(.dateTime.hour().minute())) 失败")
          .font(.system(size: 9.5, weight: .bold)).monospacedDigit()
          .foregroundStyle(Color(white: 0.48)).lineLimit(1).fixedSize()
      }
      Text(isProbe ? "可主动探活" : "不探活 · 按真实请求感知")
        .font(.system(size: 9, weight: .heavy)).lineLimit(1)
        .foregroundStyle(isProbe ? Color(red: 0.427, green: 0.851, blue: 0.557) : Color(red: 1.0, green: 0.816, blue: 0.337))
        .padding(.horizontal, 5).padding(.vertical, 2)
        .background(isProbe ? P5.ok.opacity(0.14) : P5.warn.opacity(0.14))
        .fixedSize()
      Text(issue.reason)
        .font(.system(size: 10.8)).foregroundStyle(Color(white: 0.84))
        .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
      HStack(spacing: 6) {
        switch issue.kind {
        case .alpha:
          P5UpstreamButton(
            title: health.probingAlpha ? "探测中…" : "立即探活重连",
            primary: true,
            disabled: health.probingAlpha,
            action: onProbeAlpha
          )
          P5UpstreamButton(title: "检查连接", action: onOpenConnection)
          Spacer(minLength: 4)
          Text("同步会话自动检测")
            .font(.system(size: 9.5)).foregroundStyle(Color(white: 0.55))
            .lineLimit(1).minimumScaleFactor(0.85)
        case .mail:
          let notRunning = issue.shortStatus.contains("未运行") || issue.shortStatus.contains("未打开")
          if notRunning {
            P5UpstreamButton(
              title: health.probingMail ? "启动探活中…" : "启动 Apple Mail",
              primary: true,
              disabled: health.probingMail,
              action: onLaunchMail
            )
            P5UpstreamButton(
              title: "立即探活",
              disabled: health.probingMail,
              action: onProbeMail
            )
          } else {
            P5UpstreamButton(
              title: health.probingMail ? "探测中…" : "立即探活",
              primary: true,
              disabled: health.probingMail,
              action: onProbeMail
            )
            P5UpstreamButton(
              title: "启动 Apple Mail",
              disabled: health.probingMail,
              action: onLaunchMail
            )
          }
          Spacer(minLength: 4)
          Text("本机自动化探活")
            .font(.system(size: 9.5)).foregroundStyle(Color(white: 0.55))
            .lineLimit(1).minimumScaleFactor(0.85)
        case .summary:
          P5UpstreamButton(title: "连接设置", action: onOpenConnection)
          Spacer(minLength: 4)
          Text(passiveHint(for: issue, now: now))
            .font(.system(size: 9.5)).monospacedDigit()
            .foregroundStyle(Color(white: 0.55))
            .lineLimit(1).minimumScaleFactor(0.85)
        case .decision:
          P5UpstreamButton(title: "连接设置", action: onOpenConnection)
          Spacer(minLength: 4)
          Text(passiveHint(for: issue, now: now))
            .font(.system(size: 9.5)).monospacedDigit()
            .foregroundStyle(Color(white: 0.55))
            .lineLimit(1).minimumScaleFactor(0.85)
        }
      }
      .padding(.top, 1)
    }
    .padding(.leading, 11).padding(.trailing, 8).padding(.vertical, 7)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color(red: 0.094, green: 0.094, blue: 0.106))
    .overlay(alignment: .leading) {
      Rectangle().fill(P5.warn).frame(width: 3)
    }
  }

  private func passiveHint(for issue: UpstreamIssue, now: Date) -> String {
    if let retryAt = issue.retryAt {
      let left = Int(max(0, retryAt.timeIntervalSince(now)).rounded(.up))
      if left > 0 {
        return issue.kind == .summary ? "\(left)s 后随任务重试" : "\(left)s 后重试 · 本地兜底"
      }
    }
    return issue.kind == .summary ? "下次摘要成功自动恢复" : "已由本地规则兜底"
  }
}
