import QundaoCore
import SwiftUI

/// 刘海卡片热路径轻量同步记忆缓存：避免在悬停动画、扫光或面板重绘时反复执行自然语言时间正则推断与百条证据排序拼接。
@MainActor
private final class NotchCardMemoCache {
  static let shared = NotchCardMemoCache()

  private var mailDueByKey: [String: InferredReminderDue?] = [:]
  private var wechatMemoByKey: [String: (seed: AppStore.WeChatMemoSeed, inferredDue: InferredReminderDue?)] = [:]

  func inferredDue(for mail: MailRecord) -> InferredReminderDue? {
    let firstTodo = mail.todos.first
    let key = "\(mail.id)|\(Int(mail.analyzedAt.timeIntervalSince1970))|\(firstTodo?.dueDateISO ?? "")|\(firstTodo?.dueTimeHHMM ?? "")|\(firstTodo?.title ?? "")"
    if let hit = mailDueByKey[key] {
      return hit
    }
    if mailDueByKey.count >= 256 {
      mailDueByKey.removeAll(keepingCapacity: true)
    }
    let computed = mail.inferredDue()
    mailDueByKey[key] = computed
    return computed
  }

  func wechatMemo(
    for entry: AttentionEntry,
    tags: [Attention],
    accountID: String,
    store: AppStore
  ) -> (seed: AppStore.WeChatMemoSeed, inferredDue: InferredReminderDue?) {
    let tagKey = tags.map(\.id).joined(separator: ",")
    let key = "\(accountID)|\(entry.id)|\(Int(entry.date.timeIntervalSince1970))|\(tagKey)"
    if let hit = wechatMemoByKey[key] {
      return hit
    }
    if wechatMemoByKey.count >= 256 {
      wechatMemoByKey.removeAll(keepingCapacity: true)
    }
    let seed = store.memoSeed(for: entry, tags: tags)
    let inferred = seed.inferredDue
    let pair = (seed, inferred)
    wechatMemoByKey[key] = pair
    return pair
  }
}

// MARK: - 共享刘海斜切按钮与预设菜单原语

/// 斜切小按钮：黑底白字，悬停反白。
private struct P5NotchButton<Label: View>: View {
  let help: String
  let action: () -> Void
  @ViewBuilder let label: () -> Label
  @State private var hovering = false

  var body: some View {
    Button(action: action) {
      label()
        .foregroundStyle(hovering ? Color.black : .white)
        .background(hovering ? Color.white : .black, in: P5Slant(slant: 0.12))
    }
    .buttonStyle(.plain)
    .onHover { hovering = $0 }
    .help(help)
    .accessibilityLabel(help)
  }
}

/// 提醒事项快捷改期子菜单（统一包含 5 个常用预设 +「清除提醒日期」）。
private struct NotchReminderRescheduleMenu: View {
  let title: String
  let onSelect: (ReminderDuePreset) -> Void

  private static let reschedulePresets: [ReminderDuePreset] = [
    .today, .today18, .tomorrow09, .friday18, .nextMonday09,
  ]

  var body: some View {
    Menu(title) {
      ForEach(Self.reschedulePresets) { preset in
        Button(preset.displayName) {
          onSelect(preset)
        }
      }
      Divider()
      Button("清除提醒日期") {
        onSelect(.noDate)
      }
    }
  }
}

/// 指定时间创建待办/备忘子菜单。
private struct NotchScheduleCreateMenu: View {
  let title: String
  let onSelect: (ReminderDuePreset) -> Void

  private static let createPresets: [ReminderDuePreset] = [
    .today, .today18, .tomorrow09, .friday18, .nextMonday09, .noDate,
  ]

  var body: some View {
    Menu(title) {
      ForEach(Self.createPresets) { preset in
        Button(preset.displayName) {
          onSelect(preset)
        }
      }
    }
  }
}

// MARK: - 展开态顶栏与战术栏按钮

/// 展开态标题栏内的 P5 `[今 N | 待 M]` 双拼分裂战术按钮。
private struct NotchTodoToggleButton: View {
  let todayCount: Int
  let totalCount: Int
  let active: Bool
  let action: () -> Void
  @State private var hovering = false

  var body: some View {
    let highlighted = active || hovering
    Button(action: action) {
      P5SplitTodoBadge(
        todayCount: todayCount,
        totalCount: totalCount,
        fontSize: 10.5,
        horizontalPadding: 6.0,
        verticalPadding: 3.2,
        onDarkBackground: true,
        highlighted: highlighted
      )
    }
    .buttonStyle(.plain)
    .onHover { hovering = $0 }
    .help("点击在刘海中切换查看「今天就要处理完」与「后续待处理」事项")
    .accessibilityLabel("今日待办 \(todayCount) 项，全部未完成待办 \(totalCount) 项，点击切换")
  }
}

/// 展开态战术栏合并版「待办」标签按钮：展示总待办数，并以内嵌战术微标直观提示今日必做/逾期或今日已清零。
private struct NotchTacticalTodosPill: View {
  let totalCount: Int
  let todayCount: Int
  let overdueCount: Int
  let selected: Bool
  let action: () -> Void
  @State private var hovering = false

  private var isTodayClearWithUpcoming: Bool {
    todayCount == 0 && totalCount > 0
  }

  var body: some View {
    Button(action: action) {
      HStack(spacing: 4) {
        HStack(spacing: 2.5) {
          Image(systemName: "checklist")
            .font(.system(size: 8.5, weight: .bold))
          Text("待办")
            .font(P5.heavy(9.6))
            .lineLimit(1)
          Text("\(totalCount)")
            .font(P5.numeral(9.6))
            .lineLimit(1)
        }
        .foregroundStyle(selected || hovering ? Color.white : Color(white: 0.82))

        if todayCount > 0 {
          HStack(spacing: 2.5) {
            Image(systemName: "flame.fill")
              .font(.system(size: 7.5, weight: .black))
            Text("\(todayCount)")
              .font(.system(size: 8.5, weight: .black))
              .monospacedDigit()
            if overdueCount > 0 {
              Text("!\(overdueCount)")
                .font(.system(size: 8.0, weight: .black))
                .monospacedDigit()
                .foregroundStyle(P5.warn)
            }
          }
          .foregroundStyle(.white)
          .padding(.horizontal, 4.5)
          .padding(.vertical, 1.5)
          .background(
            selected ? Color.black.opacity(0.78) : P5.red,
            in: P5Slant(slant: 0.08)
          )
        } else if isTodayClearWithUpcoming {
          Text("今✓")
            .font(.system(size: 8.2, weight: .black))
            .foregroundStyle(.white)
            .padding(.horizontal, 4.5)
            .padding(.vertical, 1.5)
            .background(
              selected ? Color.black.opacity(0.65) : P5.okStrong,
              in: P5Slant(slant: 0.08)
            )
        }
      }
      .padding(.horizontal, 6)
      .frame(height: 24)
      .background(
        selected ? P5.red : (hovering ? Color.white.opacity(0.18) : Color.white.opacity(0.10)),
        in: P5Slant(slant: 0.06)
      )
      .overlay(
        P5Slant(slant: 0.06)
          .stroke(
            selected ? Color.white.opacity(0.85) : Color.white.opacity(hovering ? 0.28 : 0.12),
            lineWidth: 1
          )
      )
      .fixedSize()
    }
    .buttonStyle(.plain)
    .fixedSize()
    .onHover { hovering = $0 }
    .help("查看全部待办事项（列表内按「今日必做」与「非今日 · 后续待处理」分区展示）")
    .accessibilityLabel("待办 \(totalCount) 项，其中今日必做 \(todayCount) 项")
  }
}

/// 展开态「关注」分页标签按钮（SF 图标 + 简短文案 + 计数）。
private struct NotchTabButton: View {
  let symbol: String
  let title: String
  let badge: String?
  let selected: Bool
  let action: () -> Void
  @State private var hovering = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: 2.5) {
        Image(systemName: symbol)
          .font(.system(size: 8.5, weight: .bold))
        Text(title)
          .font(P5.heavy(9.6))
          .lineLimit(1)
        if let badge {
          Text(badge)
            .font(P5.numeral(9.6))
            .lineLimit(1)
        }
      }
      .foregroundStyle(selected || hovering ? Color.white : Color(white: 0.78))
      .padding(.horizontal, 5.5)
      .frame(height: 24)
      .background(
        selected ? P5.red : (hovering ? Color.white.opacity(0.18) : Color.white.opacity(0.10)),
        in: P5Slant(slant: 0.06)
      )
      .fixedSize()
    }
    .buttonStyle(.plain)
    .fixedSize()
    .onHover { hovering = $0 }
  }
}

/// 胶囊左侧 6pt 实时呼吸圆点：仅运行且未暂停时亮绿呼吸，reduceMotion 时静止，暂停或收起时变灰并停止动画。
private struct NotchPulseLiveDot: View {
  let active: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var dimmed = false

  var body: some View {
    Circle()
      .fill(active ? P5.ok : Color(white: 0.45))
      .frame(width: 6, height: 6)
      .opacity(active && !reduceMotion && dimmed ? 0.35 : 1.0)
      .scaleEffect(active && !reduceMotion && dimmed ? 0.82 : 1.0)
      .onAppear { syncAnimation() }
      .onChange(of: active) { _, _ in syncAnimation() }
      .onChange(of: reduceMotion) { _, _ in syncAnimation() }
  }

  private func syncAnimation() {
    var tx = Transaction()
    tx.disablesAnimations = true
    withTransaction(tx) { dimmed = false }
    guard active, !reduceMotion else { return }
    withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) {
      dimmed = true
    }
  }
}

/// 标签栏右侧的实时机能监控胶囊：严格定宽数值槽位，独立读取 `pulse` 高频实时指标，不连累外层面板重排。
private struct NotchPulseCapsule: View {
  let pulse: SystemPulseStore
  let selected: Bool
  let action: () -> Void
  @Environment(AppStore.self) private var store
  @State private var hovering = false

  var body: some View {
    let live = pulse.live
    let isLiveRunning = pulse.isRunning && !pulse.isPaused
    let prefs = store.preferences
    let cpuPct = live?.cpu?.totalPercent
    let cpuThreshold = prefs.isPulseCPUAlertEnabled ? prefs.effectivePulseCPUThresholdPercent : PulseThresholds.cpuWarnPercent
    let cpuWarn = (cpuPct ?? 0) >= cpuThreshold
    let memFraction = live?.memoryUsedFraction
    let memThreshold = prefs.isPulseMemoryAlertEnabled ? (prefs.effectivePulseMemoryThresholdPercent / 100.0) : PulseThresholds.memoryWarnFraction
    let memWarn = (memFraction ?? 0) >= memThreshold
    let uploadWarn = prefs.isPulseUploadAlertEnabled
      && (pulse.networkInterface?.isEmpty == false)
      && (live?.netTxBps ?? 0) >= prefs.effectivePulseUploadThresholdBps
    let cpuText = PulseFormat.percent(cpuPct)
    let memText = PulseFormat.percent(memFraction.map { $0 * 100 })
    let netRxText = PulseFormat.rate(live?.netRxBps)
    let netTxText = PulseFormat.rate(live?.netTxBps)

    let background: Color = selected
      ? P5.red
      : (hovering ? Color.white.opacity(0.18) : Color.white.opacity(0.10))
    let border: Color = selected
      ? .white
      : (hovering ? Color.white.opacity(0.50) : Color.white.opacity(0.24))
    let baseForeground: Color = selected ? .white : Color.white.opacity(0.94)

    Button(action: action) {
      HStack(spacing: 2.5) {
        NotchPulseLiveDot(active: isLiveRunning)

        capsuleSlot(
          symbol: "cpu",
          iconSize: 8.2,
          iconSpacing: 1.0,
          text: cpuText,
          width: 23,
          color: cpuWarn ? P5.warn : baseForeground
        )

        capsuleSlot(
          symbol: "memorychip",
          iconSize: 8.2,
          iconSpacing: 1.0,
          text: memText,
          width: 23,
          color: memWarn ? P5.warn : baseForeground
        )

        capsuleSlot(
          symbol: "arrow.down",
          iconSize: 7.5,
          iconSpacing: 0.5,
          text: netRxText,
          width: 25,
          color: baseForeground
        )

        capsuleSlot(
          symbol: "arrow.up",
          iconSize: 7.5,
          iconSpacing: 0.5,
          text: netTxText,
          width: 25,
          color: uploadWarn ? P5.warn : baseForeground
        )
      }
      .padding(.leading, 5.5)
      .padding(.trailing, 6)
      .frame(height: 24)
      .background(background, in: P5Slant(slant: 0.03))
      .overlay(
        P5Slant(slant: 0.03)
          .stroke(border, lineWidth: selected ? 1.5 : 1)
      )
      .fixedSize()
    }
    .buttonStyle(.plain)
    .fixedSize()
    .onHover { hovering = $0 }
    .help("实时机能监控（展开每秒刷新，收起即停）")
    .accessibilityLabel("实时机能监控，CPU \(cpuText)，内存 \(memText)，下行 \(netRxText)，上行 \(netTxText)")
  }

  private func capsuleSlot(
    symbol: String,
    iconSize: CGFloat,
    iconSpacing: CGFloat,
    text: String,
    width: CGFloat,
    color: Color
  ) -> some View {
    HStack(spacing: iconSpacing) {
      Image(systemName: symbol)
        .font(.system(size: iconSize, weight: .bold))
        .foregroundStyle(color.opacity(0.9))
      Text(text)
        .font(.system(size: 9.0, weight: .heavy).monospacedDigit())
        .foregroundStyle(color)
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .frame(width: width, alignment: .trailing)
    }
    .fixedSize()
  }
}

// MARK: - 展开面板主内容

/// 展开内容：剪报标题 + 爆炸星计数 + `[今 N | 待 M]` 切换、状态条、上游告警区、投屏小窗条、标签栏、邮件/群卡片或待办列表、底栏，以及新关注插播。
///
/// 性能保护：
/// - 顶层 `body` 不再订阅每 200ms 变化的 `store.activity`（由 `NotchStatusStripHost` / `NotchCutInHost` 局部承接）；
/// - 收起态（`!controller.isListActive`）冻结列表与卡片子树构建，消除后台隐形排版风暴。
struct NotchExpandedContent: View {
  let controller: NotchController
  @Environment(AppStore.self) var store
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var bump = false
  @State private var bumpTask: Task<Void, Never>?

  var body: some View {
    let listActive = controller.isListActive
    let threads = listActive ? store.pendingAttention.threads : []
    let notchMails = listActive ? store.mailStore.notchMails : []
    let notchPulseAlerts = listActive ? store.pulseAlertStore.notchAlerts : []
    let hasFocusThreads = listActive ? !threads.isEmpty : (store.pendingFocusCount > 0)
    let todayCount = store.remindersStore.watchedTodayCount
    let overdueCount = store.remindersStore.watchedOverdueCount
    let todoCount = store.remindersStore.watchedIncompleteCount
    let count = store.totalNotchFocusCount
    let upstream = store.upstreamHealth

    VStack(spacing: 0) {
      HStack(alignment: .center, spacing: 6) {
        P5Ransom(text: "需要关注")
        ZStack {
          P5Burst().fill(.black).overlay(P5Burst().stroke(.white, lineWidth: 1.6))
          Text("\(count)").font(P5.numeral(count > 99 ? 11 : 15)).foregroundStyle(.white)
            .shadow(color: .black, radius: 0, x: 2, y: 2)
            .contentTransition(.numericText(value: Double(count)))
        }
        .frame(width: 38, height: 38)
        .rotationEffect(.degrees(bump ? 18 : 0))
        .scaleEffect(bump ? 1.18 : 1)
        .accessibilityLabel("\(count) 条待关注")

        NotchTodoToggleButton(
          todayCount: todayCount,
          totalCount: todoCount,
          active: controller.notchTab == .todos
        ) {
          withAnimation(reduceMotion ? nil : P5.snap) {
            controller.notchTab = (controller.notchTab == .todos) ? .focus : .todos
          }
        }

        Spacer(minLength: 2)
        VStack(alignment: .trailing, spacing: 6) {
          HStack(spacing: 4) {
            P5NotchQuickTodoAddButton(
              isOpen: NotchQuickTodoComposerManager.shared.isOpen
            ) {
              NotchQuickTodoComposerManager.shared.toggle(store: store)
            }
            P5CastAddButton(
              activeCount: WindowMirrorManager.shared.activeSessionCount,
              pickerOpen: WindowMirrorManager.shared.isPickerOpen
            ) {
              WindowMirrorManager.shared.openPicker(swapSessionID: nil)
            }
            P5NotchButton(help: controller.pinned ? "取消固定" : "固定刘海", action: { controller.togglePin() }) {
              Image(systemName: controller.pinned ? "pin.fill" : "pin")
                .font(.system(size: 9.5, weight: .bold))
                .frame(width: 24, height: 20)
            }
            P5NotchButton(help: "收起刘海", action: { controller.collapse() }) {
              Image(systemName: "chevron.up")
                .font(.system(size: 9.5, weight: .heavy))
                .frame(width: 24, height: 20)
            }
          }
          P5NotchButton(
            help: "将当前账号所有微信待关注内容标记已阅；不改变微信未读，也不影响未确认邮件与机能异常",
            action: {
              store.readFocusEntries(store.pendingAttention.entries)
            }
          ) {
            Text("一键已阅")
              .font(P5.heavy(10.5))
              .kerning(0.8)
              .padding(.horizontal, 11)
              .frame(height: 22)
          }
          .disabled(!hasFocusThreads)
          .opacity(hasFocusThreads ? 1 : 0.55)
        }
      }
      .padding(.horizontal, 14)
      .frame(height: NotchController.headerHeight)

      NotchStatusStripHost(animate: controller.contentVisible)
        .padding(.horizontal, 14)
        .frame(height: NotchController.statusHeight, alignment: .top)

      if listActive && upstream.hasIssue {
        NotchUpstreamBanner(
          health: upstream,
          animate: controller.contentVisible,
          onProbeAlpha: { Task { await store.probeAlpha() } },
          onLaunchMail: { Task { await store.launchMailAndReconnect() } },
          onProbeMail: { Task { await store.probeMail() } },
          onOpenConnection: {
            store.page = .connection
            AppDelegate.shared?.showMain()
            controller.collapse()
          },
          onMeasure: { height in controller.upstreamMeasured(height) }
        )
        .onDisappear { controller.upstreamMeasured(0) }
      }

      if listActive && !WindowMirrorManager.shared.sessions.isEmpty {
        NotchActiveMirrorsStrip(
          manager: WindowMirrorManager.shared,
          onMeasure: { height in controller.mirrorStripMeasured(height) }
        )
        .onDisappear { controller.mirrorStripMeasured(0) }
      }

      HStack(spacing: 4) {
        NotchTabButton(
          symbol: "bubble.left.and.bubble.right.fill",
          title: "关注",
          badge: "\(count)",
          selected: controller.notchTab == .focus
        ) {
          withAnimation(reduceMotion ? nil : P5.snap) { controller.notchTab = .focus }
        }

        NotchTacticalTodosPill(
          totalCount: todoCount,
          todayCount: todayCount,
          overdueCount: overdueCount,
          selected: controller.notchTab == .todos
        ) {
          withAnimation(reduceMotion ? nil : P5.snap) {
            controller.notchTab = .todos
          }
        }

        Spacer(minLength: 2)

        NotchPulseCapsule(
          pulse: controller.pulse,
          selected: controller.notchTab == .pulse
        ) {
          withAnimation(reduceMotion ? nil : P5.snap) {
            controller.notchTab = .pulse
          }
        }
      }
      .padding(.horizontal, 14)
      .frame(height: NotchController.tabsHeight)
      .overlay(alignment: .bottom) {
        Rectangle().fill(Color.white.opacity(0.12)).frame(height: 1)
      }

      Group {
        if !listActive {
          Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          switch controller.notchTab {
          case .focus:
            focusTabListView(
              notchPulseAlerts: notchPulseAlerts,
              notchMails: notchMails,
              threads: threads,
              todayCount: todayCount,
              todoCount: todoCount
            )
          case .todos:
            todosTabListView(
              watchedTodos: store.remindersStore.watchedIncompleteReminders,
              todayTodos: store.remindersStore.watchedTodayReminders,
              upcomingTodos: store.remindersStore.watchedUpcomingReminders,
              overdueCount: overdueCount
            )
          case .pulse:
            NotchPulseView(
              pulse: controller.pulse,
              onMeasure: { controller.listMeasured($0) }
            )
            .id(NotchTab.pulse)
          }
        }
      }

      HStack(spacing: 6) {
        Text(footerSummaryText(
          count: count,
          pulseCount: listActive ? notchPulseAlerts.count : store.pulseAlertStore.notchAlerts.count,
          mailCount: listActive ? notchMails.count : store.mailStore.notchMails.count,
          groupCount: listActive ? threads.count : store.pendingAttention.threads.count,
          todayCount: todayCount,
          todoCount: todoCount
        ))
        .font(.system(size: 10.5))
        .foregroundStyle(Color(white: 0.6))
        .lineLimit(1)

        Spacer()

        Button {
          if controller.notchTab == .todos {
            store.attentionGroupID = AttentionBrowser.pinnedTodosThreadID
            store.page = .attention
          } else if !notchPulseAlerts.isEmpty && notchMails.isEmpty && threads.isEmpty {
            store.attentionGroupID = AttentionBrowser.pinnedPulseThreadID
            store.page = .attention
          } else if !notchMails.isEmpty && threads.isEmpty {
            store.attentionGroupID = AttentionBrowser.pinnedMailThreadID
            store.page = .attention
          } else {
            store.page = .attention
          }
          AppDelegate.shared?.showMain()
          controller.collapse()
        } label: {
          HStack(spacing: 4) {
            Text("打开主窗口")
            Image(systemName: "play.fill").font(.system(size: 7))
          }
          .font(P5.heavy(11))
          .foregroundStyle(.white)
          .padding(.horizontal, 12)
          .frame(height: 22)
          .background(P5.red, in: P5Slant(slant: 0.08))
        }
        .buttonStyle(.plain)
      }
      .padding(.horizontal, 16)
      .frame(height: NotchController.footerHeight)
      .overlay(alignment: .top) { Rectangle().fill(Color(white: 0.11)).frame(height: 2) }
    }
    .background(P5Backdrop())
    .overlay {
      if listActive {
        let definite = threads.first.map { thread in
          thread.entries.contains { thread.tags(for: $0).contains(where: \.definite) }
        } ?? false
        NotchCutInHost(
          definite: definite,
          hasNewMail: !notchMails.isEmpty && threads.isEmpty && notchPulseAlerts.isEmpty,
          hasPulseAlert: !notchPulseAlerts.isEmpty && threads.isEmpty
        )
      }
    }
    .animation(reduceMotion ? nil : .timingCurve(0.7, 0, 0.2, 1, duration: 0.36), value: threads.map(\.id))
    .animation(reduceMotion ? nil : .timingCurve(0.7, 0, 0.2, 1, duration: 0.32), value: notchMails.map(\.id))
    .animation(reduceMotion ? nil : .timingCurve(0.7, 0, 0.2, 1, duration: 0.32), value: notchPulseAlerts.map(\.id))
    .onChange(of: count) { old, new in
      guard new > old, !reduceMotion, controller.isListActive else { return }
      bumpTask?.cancel()
      withAnimation(P5.pop) { bump = true }
      bumpTask = Task { @MainActor in
        try? await Task.sleep(nanoseconds: 260_000_000)
        guard !Task.isCancelled else { return }
        withAnimation(P5.pop) { bump = false }
      }
    }
    .onDisappear {
      bumpTask?.cancel()
      bumpTask = nil
    }
    .accessibilityHidden(!controller.contentVisible)
    .allowsHitTesting(controller.contentVisible)
  }

  private func footerSummaryText(
    count: Int,
    pulseCount: Int,
    mailCount: Int,
    groupCount: Int,
    todayCount: Int,
    todoCount: Int
  ) -> String {
    if controller.notchTab == .pulse {
      return controller.pulse.isPaused
        ? "实时监控已暂停"
        : "实时监控 · 每秒刷新 · 收起即停"
    }
    if controller.notchTab == .todos {
      let upcomingCount = max(0, todoCount - todayCount)
      return "今日必做 \(todayCount) · 非今日待处理 \(upcomingCount) · 共 \(todoCount) 项 · EventKit 实时同步"
    }
    if pulseCount > 0 || mailCount > 0 {
      var parts: [String] = []
      if pulseCount > 0 { parts.append("机能异常 \(pulseCount)") }
      if mailCount > 0 { parts.append("新邮件 \(mailCount)") }
      parts.append("微信 \(groupCount) 群")
      parts.append("今 \(todayCount) / 待 \(todoCount)")
      return parts.joined(separator: " · ")
    }
    return "待阅 \(count) · \(groupCount) 个群 · 今 \(todayCount) / 待 \(todoCount)"
  }

  @ViewBuilder
  private func focusTabListView(
    notchPulseAlerts: [PulseAlertRecord],
    notchMails: [MailRecord],
    threads: [AttentionThread],
    todayCount: Int,
    todoCount: Int
  ) -> some View {
    if notchPulseAlerts.isEmpty && notchMails.isEmpty && threads.isEmpty {
      VStack(spacing: 10) {
        Text("新消息已清空").font(P5.heavy(20)).foregroundStyle(.black)
          .padding(.horizontal, 14).padding(.vertical, 5)
          .background { ZStack { P5.red.offset(x: 5, y: 5); Color.white } }
          .rotationEffect(.degrees(-3))
        Button {
          if todoCount > 0 {
            withAnimation(reduceMotion ? nil : P5.snap) {
              controller.notchTab = .todos
            }
          }
        } label: {
          Text(todayCount > 0
               ? "今天还有 \(todayCount) 项必做待办（共 \(todoCount) 项未完成），点击上方「待办」可直接处理"
               : "今日待办已清零，全部未完成待办 \(todoCount) 项")
            .font(.system(size: 11))
            .foregroundStyle(Color(white: 0.64))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 18)
        }
        .buttonStyle(.plain)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      ScrollView {
        LazyVStack(spacing: 13) {
          ForEach(Array(notchPulseAlerts.enumerated()), id: \.element.id) { index, alert in
            NotchPulseAlertCard(
              alert: alert,
              index: index,
              onOpenInMain: {
                store.pulseAlertStore.selectedAlertID = alert.id
                store.attentionGroupID = AttentionBrowser.pinnedPulseThreadID
                store.page = .attention
                AppDelegate.shared?.showMain()
                controller.collapse()
              },
              onOpenLivePulse: {
                withAnimation(reduceMotion ? nil : P5.snap) {
                  controller.notchTab = .pulse
                }
              }
            )
            .transition(reduceMotion ? .opacity : .asymmetric(
              insertion: .move(edge: .leading).combined(with: .opacity),
              removal: .opacity
            ))
          }
          ForEach(Array(notchMails.enumerated()), id: \.element.id) { index, mail in
            NotchMailCard(mail: mail, index: index + notchPulseAlerts.count) {
              store.attentionGroupID = AttentionBrowser.pinnedMailThreadID
              store.page = .attention
              AppDelegate.shared?.showMain()
              controller.collapse()
            }
            .transition(reduceMotion ? .opacity : .asymmetric(
              insertion: .move(edge: .leading).combined(with: .opacity),
              removal: .opacity
            ))
          }
          ForEach(Array(threads.enumerated()), id: \.element.id) { index, thread in
            NotchThreadRow(thread: thread, index: index + notchPulseAlerts.count + notchMails.count) {
              store.attentionGroupID = thread.id
              store.page = .attention
              AppDelegate.shared?.showMain()
              controller.collapse()
            }
            .transition(reduceMotion ? .opacity : .asymmetric(
              insertion: .move(edge: .leading).combined(with: .opacity),
              removal: .opacity
            ))
          }
        }
        .padding(.leading, 16).padding(.trailing, 20).padding(.top, 8).padding(.bottom, 14)
        // 直接在测量视图内回报高度：preference 在独立宿主中不能从 ScrollView 内容向外传递。
        .background(GeometryReader { proxy in
          Color.clear
            .onAppear { controller.listMeasured(proxy.size.height) }
            .onChange(of: proxy.size.height) { _, height in controller.listMeasured(height) }
        })
      }
      .id(NotchTab.focus)
      .scrollIndicators(.never)
    }
  }

  @ViewBuilder
  private func todosTabListView(
    watchedTodos: [ReminderItem],
    todayTodos: [ReminderItem],
    upcomingTodos: [ReminderItem],
    overdueCount: Int
  ) -> some View {
    if !store.remindersStore.authState.isAuthorized {
      VStack(spacing: 10) {
        Text("需授权提醒事项").font(P5.heavy(17)).foregroundStyle(.black)
          .padding(.horizontal, 12).padding(.vertical, 4)
          .background { ZStack { P5.red.offset(x: 4, y: 4); Color.white } }
          .rotationEffect(.degrees(-2))
        Text("授权读取本机提醒事项后，即可在刘海中按「今日必做」与「非今日 · 后续待处理」直接勾选。")
          .font(.system(size: 11))
          .foregroundStyle(Color(white: 0.65))
          .multilineTextAlignment(.center)
          .padding(.horizontal, 18)
        Button {
          if store.remindersStore.authState == .notDetermined {
            Task { await store.remindersStore.requestAccess() }
          } else {
            store.remindersStore.openSystemRemindersPrivacySettings()
          }
        } label: {
          Text(store.remindersStore.authState == .notDetermined ? "授权读取提醒事项" : "打开系统权限设置")
            .font(P5.heavy(11))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(P5.red, in: P5Slant(slant: 0.08))
        }
        .buttonStyle(.plain)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else if watchedTodos.isEmpty {
      VStack(spacing: 10) {
        Text("今 0 · 待 0 全部完成").font(P5.heavy(19)).foregroundStyle(.black)
          .padding(.horizontal, 14).padding(.vertical, 5)
          .background { ZStack { P5.red.offset(x: 5, y: 5); Color.white } }
          .rotationEffect(.degrees(-3))
        Text("所选提醒事项列表中的未完成待办已全部搞定！")
          .font(.system(size: 11))
          .foregroundStyle(Color(white: 0.64))
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 9) {
          // 第一层：🔥 今日必做（含逾期）
          HStack(spacing: 6) {
            Text("🔥 今日必做")
              .font(P5.heavy(10.5))
              .foregroundStyle(.white)
              .padding(.horizontal, 8)
              .padding(.vertical, 3)
              .background(todayTodos.isEmpty ? Color(red: 0.086, green: 0.639, blue: 0.290) : P5.red, in: P5Slant(slant: 0.08))
            if overdueCount > 0 {
              Text("含逾期 \(overdueCount)")
                .font(.system(size: 9.5, weight: .black))
                .foregroundStyle(P5.warn)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.white.opacity(0.12))
            }
            Spacer()
            Text("\(todayTodos.count) 项")
              .font(P5.numeral(10.5))
              .foregroundStyle(todayTodos.isEmpty ? Color(red: 0.427, green: 0.851, blue: 0.557) : .white)
          }

          if todayTodos.isEmpty {
            HStack(spacing: 8) {
              Text("✓")
                .font(.system(size: 12, weight: .black))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(Color(red: 0.086, green: 0.639, blue: 0.290))
              Text("今日必做已清零！以下为非今日待处理事项。")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(Color(red: 0.427, green: 0.851, blue: 0.557))
              Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(red: 0.086, green: 0.639, blue: 0.290).opacity(0.14))
            .overlay(Rectangle().stroke(Color(red: 0.086, green: 0.639, blue: 0.290).opacity(0.55), lineWidth: 1))
          } else {
            ForEach(todayTodos) { item in
              NotchTodoRow(
                item: item,
                displayInfo: store.remindersStore.rowDisplayInfo(for: item.id),
                urgentTier: true,
                onToggleComplete: {
                  Task { await store.remindersStore.toggleComplete(item.id) }
                },
                onOpenMailLink: {
                  store.remindersStore.openURL(for: item.urlString)
                },
                onInspectInMain: {
                  store.inspectReminder(item.id)
                  AppDelegate.shared?.showMain()
                  controller.collapse()
                }
              )
            }
          }

          // 第二层：📋 非今日 · 后续待处理（明天及以后 / 未设日期）
          if !upcomingTodos.isEmpty {
            HStack(spacing: 6) {
              Text("📋 非今日 · 后续待处理")
                .font(P5.heavy(10))
                .foregroundStyle(Color(white: 0.86))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color(white: 0.16), in: P5Slant(slant: 0.08))
              Spacer()
              Text("\(upcomingTodos.count) 项")
                .font(P5.numeral(10.5))
                .foregroundStyle(Color(white: 0.65))
            }
            .padding(.top, 4)

            ForEach(upcomingTodos) { item in
              NotchTodoRow(
                item: item,
                displayInfo: store.remindersStore.rowDisplayInfo(for: item.id),
                urgentTier: false,
                onToggleComplete: {
                  Task { await store.remindersStore.toggleComplete(item.id) }
                },
                onOpenMailLink: {
                  store.remindersStore.openURL(for: item.urlString)
                },
                onInspectInMain: {
                  store.inspectReminder(item.id)
                  AppDelegate.shared?.showMain()
                  controller.collapse()
                }
              )
            }
          }
        }
        .padding(.leading, 16).padding(.trailing, 20).padding(.top, 8).padding(.bottom, 14)
        .background(GeometryReader { proxy in
          Color.clear
            .onAppear { controller.listMeasured(proxy.size.height) }
            .onChange(of: proxy.size.height) { _, height in controller.listMeasured(height) }
        })
      }
      .id(NotchTab.todos)
      .scrollIndicators(.never)
    }
  }
}

// MARK: - 双层待办紧凑行

/// 刘海内的双层未完成待办紧凑行（今日必做红框强调 / 后续待处理次级纸卡 + 右键菜单）。
private struct NotchTodoRow: View {
  @Environment(AppStore.self) private var store
  let item: ReminderItem
  let displayInfo: ReminderRowDisplayInfo?
  var urgentTier: Bool = true
  let onToggleComplete: () -> Void
  let onOpenMailLink: () -> Void
  let onInspectInMain: () -> Void

  @State private var checkHover = false

  var body: some View {
    let calColor = displayInfo?.listColor ?? P5.red
    let calTitle = displayInfo?.calendarTitle ?? "提醒事项"
    let isOverdue = displayInfo?.isOverdue ?? item.isOverdue()
    let dueText = displayInfo?.dueBadgeText ?? item.compactDueBadgeText()

    HStack(spacing: 9) {
      Button(action: onToggleComplete) {
        ZStack {
          Circle()
            .fill(checkHover ? calColor.opacity(0.18) : Color.white)
            .frame(width: 16, height: 16)
          Circle()
            .stroke(urgentTier ? P5.red : calColor, lineWidth: 2)
            .frame(width: 16, height: 16)
          if checkHover {
            Image(systemName: "checkmark")
              .font(.system(size: 8.5, weight: .black))
              .foregroundStyle(urgentTier ? P5.red : calColor)
          }
        }
      }
      .buttonStyle(.plain)
      .onHover { checkHover = $0 }
      .help("点击直接完成该待办")

      VStack(alignment: .leading, spacing: 3) {
        Text(item.title)
          .font(.system(size: 11.8, weight: .heavy))
          .foregroundStyle(P5.ink)
          .lineLimit(1)

        HStack(spacing: 6) {
          HStack(spacing: 4) {
            Circle().fill(calColor).frame(width: 6, height: 6)
            Text(calTitle)
          }
          if isOverdue {
            Text("已逾期")
              .font(.system(size: 9.5, weight: .black))
              .foregroundStyle(.white)
              .padding(.horizontal, 4.5)
              .padding(.vertical, 0.5)
              .background(P5.red)
          }
          if let dueText {
            Text("📅 \(dueText)")
              .font(.system(size: 10, weight: urgentTier ? .bold : .regular))
              .foregroundStyle(urgentTier ? P5.red : Color(white: 0.38))
              .monospacedDigit()
          }
          if item.priority == .high {
            Text("!!!")
              .font(P5.numeral(10))
              .foregroundStyle(P5.red)
          }
        }
        .font(.system(size: 10))
        .foregroundStyle(Color(white: 0.38))
        .lineLimit(1)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .contentShape(Rectangle())
      // 单一单击响应（消除与 count: 2 并存导致的 300ms 系统双击等待延迟）。
      .onTapGesture(perform: onInspectInMain)

      if item.isMailLink {
        Button(action: onOpenMailLink) {
          Text("✉️ 原邮件")
            .font(.system(size: 10, weight: .heavy))
            .foregroundStyle(P5.ink)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(Color.white)
            .overlay(Rectangle().stroke(Color.black, lineWidth: 1.2))
        }
        .buttonStyle(.plain)
        .help("通过 message:// 打开对应 Apple Mail 原邮件")
      } else if item.isWeChatLink {
        Button(action: onOpenMailLink) {
          Text("💬 原消息")
            .font(.system(size: 10, weight: .heavy))
            .foregroundStyle(P5.ink)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(Color.white)
            .overlay(Rectangle().stroke(Color.black, lineWidth: 1.2))
        }
        .buttonStyle(.plain)
        .help("在主窗口定位该备忘对应的微信群聊消息与摘要")
      } else if item.isPulseLink {
        Button(action: onOpenMailLink) {
          Text("⚡ 机能记录")
            .font(.system(size: 10, weight: .heavy))
            .foregroundStyle(P5.ink)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(Color.white)
            .overlay(Rectangle().stroke(Color.black, lineWidth: 1.2))
        }
        .buttonStyle(.plain)
        .help("在主窗口定位该待办对应的系统机能异常记录")
      }
    }
    .padding(.leading, urgentTier ? 13 : 11)
    .padding(.trailing, 11)
    .padding(.vertical, 8)
    .background {
      ZStack {
        Rectangle()
          .fill(urgentTier ? P5.red : Color(white: 0.25))
          .offset(x: 3, y: 3)
        Rectangle()
          .fill(urgentTier ? Color.white : P5.paper)
        if urgentTier {
          HStack(spacing: 0) {
            Rectangle().fill(P5.red).frame(width: 4)
            Spacer(minLength: 0)
          }
        }
        Rectangle().stroke(Color.black, lineWidth: 1.5)
      }
    }
    .contextMenu {
      Button("✓ 标记为已完成", action: onToggleComplete)
      Button("在主窗口打开详情检查器", action: onInspectInMain)
      Divider()
      NotchReminderRescheduleMenu(title: "快速改期") { preset in
        Task { await store.remindersStore.applyDuePreset(preset, to: item.id) }
      }
      Menu("设置优先级") {
        ForEach([ReminderPriority.high, .medium, .low, .none]) { p in
          Button(p.filterDisplayName) {
            Task { await store.remindersStore.setPriority(p, for: item.id) }
          }
        }
      }
      if item.isMailLink {
        Button("✉️ 在 Apple Mail 打开原邮件", action: onOpenMailLink)
      } else if item.isWeChatLink {
        Button("💬 在主窗口定位微信群消息", action: onOpenMailLink)
      } else if item.isPulseLink {
        Button("⚡ 在主窗口查看机能异常记录", action: onOpenMailLink)
      }
      Button("复制待办标题") {
        P5Clipboard.copy(item.title)
      }
      Divider()
      Button("删除此待办", role: .destructive) {
        Task { await store.remindersStore.deleteReminder(item.id) }
      }
    }
  }
}

// MARK: - 后台机能异常三键决策卡片

private struct NotchPulseAlertCard: View {
  @Environment(AppStore.self) var store
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let alert: PulseAlertRecord
  let index: Int
  let onOpenInMain: () -> Void
  let onOpenLivePulse: () -> Void

  @State private var selectedPreset: ReminderDuePreset = .today
  @State private var leaving = false
  @State private var stampLabel = "已处理"
  @State private var addHover = false
  @State private var deferHover = false
  @State private var ignoreHover = false

  private var targetCalendarTitle: String {
    if let resolved = store.remindersStore.resolvedMailTargetCalendarID(explicit: alert.targetCalendarID),
       let cal = store.remindersStore.calendar(for: resolved)
    {
      return cal.title
    }
    return "邮件待办"
  }

  private static func compactPresetLabel(_ preset: ReminderDuePreset) -> String {
    switch preset {
    case .today: return "今天"
    case .today18: return "18:00"
    case .tomorrow09: return "明早"
    case .friday18: return "周五"
    case .nextMonday09: return "下周一"
    case .noDate: return "无日期"
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        Text("⚡ 机能异常")
          .font(P5.heavy(9.5))
          .foregroundStyle(.black)
          .padding(.horizontal, 6.5)
          .padding(.vertical, 3)
          .background(P5.warn, in: P5Slant(slant: 0.10))
          .overlay(P5Slant(slant: 0.10).stroke(Color.black, lineWidth: 1))
          .fixedSize()

        if alert.occurrenceCount > 1 {
          Text("连续 \(alert.occurrenceCount) 次")
            .font(.system(size: 9.5, weight: .black))
            .foregroundStyle(.white)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 2)
            .background(P5.red, in: P5Slant(slant: 0.10))
            .fixedSize()
        }

        Spacer(minLength: 4)

        Text(alert.updatedAt, format: .dateTime.hour().minute())
          .font(P5.numeral(10.5))
          .foregroundStyle(Color(white: 0.4))
          .fixedSize()
      }

      Text(alert.title)
        .font(.system(size: 12.5, weight: .black))
        .foregroundStyle(P5.ink)
        .lineLimit(2)
        .lineSpacing(2)
        .fixedSize(horizontal: false, vertical: true)
        .onTapGesture(perform: onOpenInMain)

      TagFlowLayout(spacing: 5) {
        ForEach(alert.triggers) { trigger in
          Text("\(trigger.badgeText) · \(trigger.detailText)")
            .font(.system(size: 9.6, weight: .bold).monospacedDigit())
            .foregroundStyle(P5.red)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(Color.white)
            .overlay(Rectangle().stroke(P5.red.opacity(0.65), lineWidth: 1))
        }
      }

      if !alert.topOffenders.isEmpty {
        PulseOffenderLeaderboardBox(
          offenders: alert.topOffenders,
          isCPUFocused: alert.kinds.contains(.cpu),
          compact: true
        )
        .onTapGesture(perform: onOpenInMain)
      } else {
        Text(alert.summary)
          .font(.system(size: 11.2))
          .foregroundStyle(Color(white: 0.2))
          .lineSpacing(2.2)
          .fixedSize(horizontal: false, vertical: true)
          .onTapGesture(perform: onOpenInMain)
      }

      HStack(alignment: .top, spacing: 6) {
        Text("待办")
          .font(.system(size: 10.5, weight: .black))
          .foregroundStyle(P5.red)
          .fixedSize()
        Text(alert.suggestedTodoTitle)
          .font(.system(size: 10.8, weight: .semibold))
          .foregroundStyle(P5.ink)
          .lineLimit(2)
          .frame(maxWidth: .infinity, alignment: .leading)
        Text("→ \(targetCalendarTitle)")
          .font(.system(size: 10, weight: .bold))
          .foregroundStyle(Color(white: 0.4))
          .fixedSize()
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 5.5)
      .background(Color.white)
      .overlay(
        Rectangle()
          .stroke(style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
          .foregroundStyle(Color(white: 0.65))
      )

      HStack(spacing: 4) {
        Text("⏰ 提醒")
          .font(.system(size: 9.8, weight: .heavy))
          .foregroundStyle(Color(white: 0.36))
          .fixedSize()

        ForEach(ReminderDuePreset.quickAddPresets) { preset in
          let isSelected = selectedPreset == preset
          Button {
            selectedPreset = preset
          } label: {
            Text(Self.compactPresetLabel(preset))
              .font(.system(size: 9.8, weight: isSelected ? .black : .bold))
              .foregroundStyle(isSelected ? Color.white : P5.ink)
              .padding(.horizontal, 6.5)
              .padding(.vertical, 2.5)
              .background(isSelected ? P5.red : Color.white)
              .overlay(Rectangle().stroke(isSelected ? Color.black : Color(white: 0.72), lineWidth: 1))
          }
          .buttonStyle(.plain)
        }

        Spacer(minLength: 2)
      }
      .padding(.top, 1)

      Rectangle()
        .fill(Color.black.opacity(0.10))
        .frame(height: 1)
        .padding(.top, 1)

      HStack(spacing: 6) {
        Button {
          handleAddToReminders(preset: selectedPreset)
        } label: {
          Text("＋ 添加到待办事项")
            .font(.system(size: 10.5, weight: .heavy))
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background {
              ZStack {
                Rectangle().fill(addHover ? P5.red : Color.black).offset(x: 2, y: 2)
                Rectangle().fill(addHover ? Color.black : P5.red)
                Rectangle().stroke(Color.black, lineWidth: 1.4)
              }
            }
        }
        .buttonStyle(.plain)
        .onHover { addHover = $0 }

        Button(action: handleDefer) {
          Text("暂不处理")
            .font(.system(size: 10.5, weight: .heavy))
            .foregroundStyle(deferHover ? Color.black : Color.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(deferHover ? Color.white : P5.ink)
            .overlay(Rectangle().stroke(Color.black, lineWidth: 1.4))
        }
        .buttonStyle(.plain)
        .onHover { deferHover = $0 }
        .help("从刘海收起，保留在主窗口「需要关注 → 系统机能 · 异常监控」暂不处理列表中")

        Button(action: handleIgnore) {
          Text("忽略")
            .font(.system(size: 10.5, weight: .heavy))
            .foregroundStyle(ignoreHover ? P5.ink : Color(white: 0.4))
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(ignoreHover ? Color(white: 0.9) : Color.clear)
            .overlay(Rectangle().stroke(ignoreHover ? Color.black : Color(white: 0.72), lineWidth: 1.2))
        }
        .buttonStyle(.plain)
        .onHover { ignoreHover = $0 }
        .help("将该机能异常设为已忽略")

        Spacer(minLength: 2)

        Button(action: onOpenLivePulse) {
          Text("↗ 实时看板")
            .font(.system(size: 10.5, weight: .bold))
            .foregroundStyle(Color(red: 0.043, green: 0.420, blue: 0.796))
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .help("切换到刘海实时机能监控看板，查看实时曲线与 Top 5 排行榜")
      }
    }
    .padding(.leading, 15)
    .padding(.trailing, 13)
    .padding(.vertical, 11)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background {
      ZStack {
        Rectangle().fill(P5.warn).offset(x: 4, y: 4)
        Rectangle().fill(P5.paper)
        HStack(spacing: 0) {
          Rectangle().fill(P5.red).frame(width: 5)
          Spacer(minLength: 0)
        }
        Rectangle().stroke(Color.black, lineWidth: 1.5)
      }
      .rotationEffect(.degrees(index.isMultiple(of: 2) ? -0.35 : 0.35))
    }
    .overlay {
      Text(stampLabel)
        .font(P5.heavy(20))
        .foregroundStyle(P5.red)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Color.white.opacity(0.95))
        .overlay(Rectangle().stroke(P5.red, lineWidth: 3))
        .rotationEffect(.degrees(-13))
        .scaleEffect(leaving ? 1 : 1.8)
        .opacity(leaving ? 1 : 0)
        .allowsHitTesting(false)
    }
    .mask {
      GeometryReader { proxy in
        Rectangle()
          .offset(x: leaving ? proxy.size.width + 44 : 0)
          .animation(reduceMotion ? nil : .timingCurve(0.7, 0, 0.2, 1, duration: 0.28).delay(0.18), value: leaving)
      }
      .padding(-10)
    }
    .animation(reduceMotion ? nil : .spring(duration: 0.18, bounce: 0.45), value: leaving)
    .allowsHitTesting(!leaving)
    .contextMenu {
      Button("＋ 添加到今日待办（默认今天）") {
        handleAddToReminders(preset: .today)
      }
      NotchScheduleCreateMenu(title: "指定时间添加到待办") { preset in
        handleAddToReminders(preset: preset)
      }
      Divider()
      Button("暂不处理（从刘海收起）", action: handleDefer)
      Button("设为已忽略", action: handleIgnore)
      Divider()
      Button("↗ 切换到刘海实时机能看板", action: onOpenLivePulse)
      Button("在主窗口「需要关注」中打开", action: onOpenInMain)
      Button("配置巡检周期与异常阈值…") {
        store.page = .appearance
        AppDelegate.shared?.showMain()
        NotchController.shared?.collapse()
      }
      Button("复制异常摘要") {
        P5Clipboard.copy("\(alert.title)\n\(alert.summary)")
      }
    }
    .accessibilityElement(children: .contain)
  }

  private func handleAddToReminders(preset: ReminderDuePreset) {
    guard !leaving else { return }
    let alertID = alert.id
    Task { @MainActor in
      if store.remindersStore.authState == .notDetermined {
        await store.remindersStore.requestAccess()
      }
      guard store.remindersStore.authState.isAuthorized else {
        store.page = .reminders
        AppDelegate.shared?.showMain()
        NotchController.shared?.collapse()
        return
      }
      if reduceMotion {
        await store.pulseAlertStore.addAlertToReminders(
          alertID: alertID,
          duePreset: preset,
          remindersStore: store.remindersStore
        )
        return
      }
      stampLabel = "已入待办"
      leaving = true
      try? await Task.sleep(nanoseconds: 440_000_000)
      await store.pulseAlertStore.addAlertToReminders(
        alertID: alertID,
        duePreset: preset,
        remindersStore: store.remindersStore
      )
      var tx = Transaction()
      tx.disablesAnimations = true
      withTransaction(tx) { leaving = false }
    }
  }

  private func handleDefer() {
    animateDismissal(stamp: "已收纳") {
      store.pulseAlertStore.deferAlert(alert.id)
    }
  }

  private func handleIgnore() {
    animateDismissal(stamp: "已忽略") {
      store.pulseAlertStore.ignoreAlert(alert.id)
    }
  }

  private func animateDismissal(stamp: String, commit: @escaping () -> Void) {
    guard !leaving else { return }
    guard !reduceMotion else {
      commit()
      return
    }
    stampLabel = stamp
    leaving = true
    Task { @MainActor in
      try? await Task.sleep(nanoseconds: 440_000_000)
      commit()
      var tx = Transaction()
      tx.disablesAnimations = true
      withTransaction(tx) { leaving = false }
    }
  }
}

// MARK: - 新到邮件纯摘要三键决策卡片

private struct NotchMailCard: View {
  @Environment(AppStore.self) var store
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let mail: MailRecord
  let index: Int
  let onOpenInMain: () -> Void

  @State private var selectedPreset: ReminderDuePreset? = nil
  @State private var leaving = false
  @State private var stampLabel = "已处理"
  @State private var addHover = false
  @State private var deferHover = false
  @State private var ignoreHover = false

  private var senderText: String {
    let name = mail.senderName.trimmingCharacters(in: .whitespacesAndNewlines)
    return name.isEmpty ? mail.senderEmail : name
  }

  private var targetCalendarTitle: String {
    let explicit = mail.todos.first?.targetCalendarID
    if let resolved = store.remindersStore.resolvedMailTargetCalendarID(explicit: explicit),
       let cal = store.remindersStore.calendar(for: resolved) {
      return cal.title
    }
    return "邮件待办"
  }

  private static func compactPresetLabel(_ preset: ReminderDuePreset) -> String {
    switch preset {
    case .today: return "今天"
    case .today18: return "18:00"
    case .tomorrow09: return "明早"
    case .friday18: return "周五"
    case .nextMonday09: return "下周一"
    case .noDate: return "无日期"
    }
  }

  var body: some View {
    // 单次 $O(1)$ 同步缓存读取自然语言时间推断，避免单帧在条件与右键菜单中重复跑正则。
    let inferred = NotchCardMemoCache.shared.inferredDue(for: mail)
    let hasSpecificInferredDue = inferred?.isMoreSpecificThanToday() == true

    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        Text("✉️ 新邮件")
          .font(P5.heavy(9.5))
          .foregroundStyle(.white)
          .padding(.horizontal, 6)
          .padding(.vertical, 3)
          .background(P5.red, in: P5Slant(slant: 0.10))
          .fixedSize()

        Text(senderText)
          .font(.system(size: 11.5, weight: .heavy))
          .foregroundStyle(P5.ink)
          .lineLimit(1)

        if !mail.accountName.isEmpty {
          Text(mail.accountName)
            .font(.system(size: 9.5, weight: .bold))
            .foregroundStyle(Color(white: 0.45))
            .lineLimit(1)
        }

        Spacer(minLength: 4)

        Text(mail.receivedAt, format: .dateTime.hour().minute())
          .font(P5.numeral(10.5))
          .foregroundStyle(Color(white: 0.4))
          .fixedSize()
      }

      Text(mail.subject)
        .font(.system(size: 12.5, weight: .black))
        .foregroundStyle(P5.ink)
        .lineLimit(2)
        .lineSpacing(2)
        .fixedSize(horizontal: false, vertical: true)
        .onTapGesture(perform: onOpenInMain)

      Text(mail.summary)
        .font(.system(size: 11.5))
        .foregroundStyle(Color(white: 0.2))
        .lineSpacing(2.5)
        .fixedSize(horizontal: false, vertical: true)
        .onTapGesture(perform: onOpenInMain)

      if let firstTodo = mail.todos.first {
        HStack(alignment: .top, spacing: 6) {
          Text("待办")
            .font(.system(size: 10.5, weight: .black))
            .foregroundStyle(P5.red)
            .fixedSize()
          Text(mail.todos.count > 1 ? "\(firstTodo.title)（共 \(mail.todos.count) 项）" : firstTodo.title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(P5.ink)
            .lineLimit(2)
            .frame(maxWidth: .infinity, alignment: .leading)
          Text("→ \(targetCalendarTitle)")
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(Color(white: 0.4))
            .fixedSize()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.white)
        .overlay(
          Rectangle()
            .stroke(style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            .foregroundStyle(Color(white: 0.65))
        )
      }

      // 智能推断时间（优先）+ 快捷提醒时间选择条（无推断时默认今天）
      HStack(spacing: 4) {
        Text("⏰ 提醒")
          .font(.system(size: 9.8, weight: .heavy))
          .foregroundStyle(Color(white: 0.36))
          .fixedSize()

        if let inferred, hasSpecificInferredDue {
          let isSelected = selectedPreset == nil
          Button {
            selectedPreset = nil
          } label: {
            Text(inferred.smartBadgeLabel())
              .font(.system(size: 9.8, weight: isSelected ? .black : .bold))
              .foregroundStyle(isSelected ? Color.white : P5.red)
              .padding(.horizontal, 6.5)
              .padding(.vertical, 2.5)
              .background(isSelected ? P5.red : Color.white)
              .overlay(Rectangle().stroke(isSelected ? Color.black : P5.red, lineWidth: 1))
          }
          .buttonStyle(.plain)
          .help("根据邮件内容自动推断的提醒时间")
        }

        ForEach(ReminderDuePreset.quickAddPresets) { preset in
          let isSelected = hasSpecificInferredDue
            ? (selectedPreset == preset)
            : ((selectedPreset ?? .today) == preset)
          Button {
            selectedPreset = preset
          } label: {
            Text(Self.compactPresetLabel(preset))
              .font(.system(size: 9.8, weight: isSelected ? .black : .bold))
              .foregroundStyle(isSelected ? Color.white : P5.ink)
              .padding(.horizontal, 6.5)
              .padding(.vertical, 2.5)
              .background(isSelected ? P5.red : Color.white)
              .overlay(Rectangle().stroke(isSelected ? Color.black : Color(white: 0.72), lineWidth: 1))
          }
          .buttonStyle(.plain)
        }

        Spacer(minLength: 2)
      }
      .padding(.top, 1)

      Rectangle()
        .fill(Color.black.opacity(0.10))
        .frame(height: 1)
        .padding(.top, 1)

      HStack(spacing: 6) {
        Button {
          handleAddToReminders(preset: selectedPreset)
        } label: {
          Text("＋ 添加到待办事项")
            .font(.system(size: 10.5, weight: .heavy))
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background {
              ZStack {
                Rectangle().fill(addHover ? P5.red : Color.black).offset(x: 2, y: 2)
                Rectangle().fill(addHover ? Color.black : P5.red)
                Rectangle().stroke(Color.black, lineWidth: 1.4)
              }
            }
        }
        .buttonStyle(.plain)
        .onHover { addHover = $0 }

        Button(action: handleDefer) {
          Text("暂不处理")
            .font(.system(size: 10.5, weight: .heavy))
            .foregroundStyle(deferHover ? Color.black : Color.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(deferHover ? Color.white : P5.ink)
            .overlay(Rectangle().stroke(Color.black, lineWidth: 1.4))
        }
        .buttonStyle(.plain)
        .onHover { deferHover = $0 }
        .help("从刘海收起，保持在主窗口「邮件待办 → 暂不处理」")

        Button(action: handleIgnore) {
          Text("忽略")
            .font(.system(size: 10.5, weight: .heavy))
            .foregroundStyle(ignoreHover ? P5.ink : Color(white: 0.4))
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(ignoreHover ? Color(white: 0.9) : Color.clear)
            .overlay(Rectangle().stroke(ignoreHover ? Color.black : Color(white: 0.72), lineWidth: 1.2))
        }
        .buttonStyle(.plain)
        .onHover { ignoreHover = $0 }
        .help("将该邮件设为已忽略")

        Spacer(minLength: 2)

        Button {
          store.mailStore.openOriginalMail(mail)
        } label: {
          Text("↗ 打开邮件")
            .font(.system(size: 10.5, weight: .bold))
            .foregroundStyle(Color(red: 0.043, green: 0.420, blue: 0.796))
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .help("通过 message:// 在 Apple Mail 中打开原始邮件")
      }
    }
    .padding(.leading, 15)
    .padding(.trailing, 13)
    .padding(.vertical, 11)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background {
      ZStack {
        Rectangle().fill(P5.red).offset(x: 4, y: 4)
        Rectangle().fill(P5.paper)
        HStack(spacing: 0) {
          Rectangle().fill(P5.red).frame(width: 5)
          Spacer(minLength: 0)
        }
        Rectangle().stroke(Color.black, lineWidth: 1.5)
      }
      .rotationEffect(.degrees(index.isMultiple(of: 2) ? -0.35 : 0.35))
    }
    .overlay {
      Text(stampLabel)
        .font(P5.heavy(20))
        .foregroundStyle(P5.red)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Color.white.opacity(0.95))
        .overlay(Rectangle().stroke(P5.red, lineWidth: 3))
        .rotationEffect(.degrees(-13))
        .scaleEffect(leaving ? 1 : 1.8)
        .opacity(leaving ? 1 : 0)
        .allowsHitTesting(false)
    }
    .mask {
      GeometryReader { proxy in
        Rectangle()
          .offset(x: leaving ? proxy.size.width + 44 : 0)
          .animation(reduceMotion ? nil : .timingCurve(0.7, 0, 0.2, 1, duration: 0.28).delay(0.18), value: leaving)
      }
      .padding(-10)
    }
    .animation(reduceMotion ? nil : .spring(duration: 0.18, bounce: 0.45), value: leaving)
    .allowsHitTesting(!leaving)
    .contextMenu {
      if let inferred, hasSpecificInferredDue {
        Button("＋ 添加到待办（\(inferred.smartBadgeLabel())）") {
          handleAddToReminders(preset: nil)
        }
      } else {
        Button("＋ 添加到今日待办（默认今天）") {
          handleAddToReminders(preset: nil)
        }
      }
      NotchScheduleCreateMenu(title: "指定时间添加到待办") { preset in
        handleAddToReminders(preset: preset)
      }
      Divider()
      Button("暂不处理（收起到邮件待办页）", action: handleDefer)
      Button("设为已忽略", action: handleIgnore)
      Divider()
      Button("↗ 在 Apple Mail 中打开原邮件") {
        store.mailStore.openOriginalMail(mail)
      }
      Button("在主窗口「邮件待办」中打开") {
        store.mailStore.selectedMailID = mail.id
        store.page = .mail
        AppDelegate.shared?.showMain()
        NotchController.shared?.collapse()
      }
      Button("复制 message:// 跳转链接") {
        P5Clipboard.copy(mail.messageURLString)
      }
      Button("复制邮件摘要") {
        P5Clipboard.copy(mail.summary)
      }
    }
    .accessibilityElement(children: .contain)
  }

  private func handleAddToReminders(preset: ReminderDuePreset?) {
    guard !leaving else { return }
    let mailID = mail.id
    Task { @MainActor in
      if store.remindersStore.authState == .notDetermined {
        await store.remindersStore.requestAccess()
      }
      guard store.remindersStore.authState.isAuthorized else {
        store.page = .reminders
        AppDelegate.shared?.showMain()
        NotchController.shared?.collapse()
        return
      }
      if reduceMotion {
        await store.mailStore.addMailToReminders(
          mailID: mailID,
          duePreset: preset,
          remindersStore: store.remindersStore
        )
        return
      }
      stampLabel = "已入待办"
      leaving = true
      try? await Task.sleep(nanoseconds: 440_000_000)
      await store.mailStore.addMailToReminders(
        mailID: mailID,
        duePreset: preset,
        remindersStore: store.remindersStore
      )
      var tx = Transaction()
      tx.disablesAnimations = true
      withTransaction(tx) { leaving = false }
    }
  }

  private func handleDefer() {
    animateMailDismissal(stamp: "已收纳") {
      store.mailStore.deferMail(mail.id)
    }
  }

  private func handleIgnore() {
    animateMailDismissal(stamp: "已忽略") {
      store.mailStore.ignoreMail(mail.id)
    }
  }

  private func animateMailDismissal(stamp: String, commit: @escaping () -> Void) {
    guard !leaving else { return }
    guard !reduceMotion else {
      commit()
      return
    }
    stampLabel = stamp
    leaving = true
    Task { @MainActor in
      try? await Task.sleep(nanoseconds: 440_000_000)
      commit()
      var tx = Transaction()
      tx.disablesAnimations = true
      withTransaction(tx) { leaving = false }
    }
  }
}

// MARK: - 微信群聊关注卡片

/// 群头像：黑色不规则块 + 首字；悬停时变红。
private struct NotchAvatar: View {
  let name: String
  let hot: Bool

  var body: some View {
    Text(String(name.prefix(1)))
      .font(P5.heavy(13.5))
      .foregroundStyle(.white)
      .frame(width: 28, height: 28)
      .background(hot ? P5.red : .black, in: P5Shard())
      .accessibilityHidden(true)
  }
}

/// 一个群一张歪斜白卡：默认只显示最新一条摘要，其余折叠；悬停翻黑并出现「本群已阅」，
/// 点击后盖「已阅」印章、斜切移除。
private struct NotchThreadRow: View {
  @Environment(AppStore.self) var store
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let thread: AttentionThread
  let index: Int
  let open: () -> Void

  @State private var hovering = false
  @State private var unfolded = false
  @State private var leaving = false

  var body: some View {
    if let latest = thread.entries.first {
      rowContent(latest: latest)
    }
  }

  private func rowContent(latest: AttentionEntry) -> some View {
    let latestTags = thread.tags(for: latest)
    let cachedMemo = NotchCardMemoCache.shared.wechatMemo(
      for: latest,
      tags: latestTags,
      accountID: store.preferences.accountID,
      store: store
    )
    let latestSeed = cachedMemo.seed
    let inferredDue = cachedMemo.inferredDue
    let linkedMemo = store.remindersStore.linkedReminder(forWeChatRecordID: latestSeed.recordID)
    let isAddingMemo = store.remindersStore.isAddingWeChatMemo(latestSeed.recordID)
    let older = max(0, thread.entries.count - 1)
    let shown = unfolded ? thread.entries : [latest]
    let inverted = hovering && !leaving
    let accessibilitySummary = "\(latest.groupName)，\(thread.pendingCount) 条待关注"
    let memoActionTitle = linkedMemo == nil ? "加入备忘" : "查看已入备忘"

    let cardVisual = VStack(alignment: .leading, spacing: 8) {
      rowHeaderBar(
        latest: latest,
        linkedMemo: linkedMemo,
        isAddingMemo: isAddingMemo,
        latestSeed: latestSeed,
        inverted: inverted
      )
      rowEntriesSection(shown: shown, older: older, inverted: inverted)
    }
    .foregroundStyle(inverted ? .white : P5.ink)
    .padding(.leading, 18)
    .padding(.trailing, 16)
    .padding(.vertical, 12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background { rowCardBackdrop(inverted: inverted) }
    .overlay { rowReadStampOverlay }
    .mask { rowSwipeMask }
    .offset(x: inverted ? -4 : 0)

    return cardVisual
      .contentShape(Rectangle())
      .onTapGesture(perform: open)
      .onHover { hovering = $0 }
      .contextMenu {
        rowContextMenuContent(
          latest: latest,
          linkedMemo: linkedMemo,
          inferredDue: inferredDue,
          latestSeed: latestSeed
        )
      }
      .animation(reduceMotion ? nil : .spring(duration: 0.22, bounce: 0.4), value: hovering)
      .animation(reduceMotion ? nil : .spring(duration: 0.2, bounce: 0.5), value: leaving)
      .accessibilityElement(children: .contain)
      .accessibilityAddTraits(.isButton)
      .accessibilityLabel(accessibilitySummary)
      .accessibilityHint("在主窗口打开本群")
      .accessibilityAction { open() }
      .accessibilityAction(named: memoActionTitle) {
        activateOrAddMemo(linkedMemo: linkedMemo, latestSeed: latestSeed)
      }
      .accessibilityAction(named: "本群已阅") { markRead() }
  }

  private func activateOrAddMemo(linkedMemo: ReminderItem?, latestSeed: AppStore.WeChatMemoSeed) {
    if let linkedMemo {
      store.inspectReminder(linkedMemo.id)
      AppDelegate.shared?.showMain()
      NotchController.shared?.collapse()
    } else {
      Task { await store.addWeChatMemo(latestSeed) }
    }
  }

  private func rowHeaderBar(
    latest: AttentionEntry,
    linkedMemo: ReminderItem?,
    isAddingMemo: Bool,
    latestSeed: AppStore.WeChatMemoSeed,
    inverted: Bool
  ) -> some View {
    let hasMemo = linkedMemo != nil
    let memoGreen = Color(red: 0.153, green: 0.788, blue: 0.373)

    return HStack(spacing: 9) {
      NotchAvatar(name: latest.groupName, hot: inverted)
      Text(latest.groupName).font(P5.heavy(13.5)).lineLimit(1)
      if thread.pendingCount > 1 {
        Text("×\(thread.pendingCount)")
          .font(P5.numeral(11))
          .foregroundStyle(.white)
          .padding(.horizontal, 7)
          .padding(.vertical, 2.5)
          .background(P5.red, in: P5Slant(slant: 0.16))
      }
      NotchGroupUpdatingIndicator(groupID: thread.id)
      Spacer(minLength: 4)

      ZStack(alignment: .trailing) {
        HStack(spacing: 5) {
          if hasMemo {
            Text("已备忘")
              .font(.system(size: 9, weight: .heavy))
              .foregroundStyle(Color(red: 0.114, green: 0.514, blue: 0.282))
              .padding(.horizontal, 5)
              .padding(.vertical, 1.5)
              .background(Color(red: 0.902, green: 0.957, blue: 0.925))
          }
          Text(latest.date, format: .dateTime.hour().minute())
            .font(P5.numeral(11))
            .foregroundStyle(inverted ? Color(white: 0.6) : Color(white: 0.4))
        }
        .opacity(inverted ? 0 : 1)

        HStack(spacing: 5) {
          Button {
            activateOrAddMemo(linkedMemo: linkedMemo, latestSeed: latestSeed)
          } label: {
            Text(hasMemo ? "✓已备忘" : (isAddingMemo ? "备忘中" : "＋备忘"))
              .font(P5.heavy(10.5))
              .foregroundStyle(hasMemo ? memoGreen : Color.black)
              .padding(.horizontal, 8)
              .frame(height: 22)
              .background(hasMemo ? Color(white: 0.14) : Color.white, in: P5Slant(slant: 0.10))
              .overlay(
                P5Slant(slant: 0.10)
                  .stroke(hasMemo ? memoGreen : Color.white, lineWidth: 1)
              )
          }
          .buttonStyle(.plain)
          .disabled(isAddingMemo)
          .help(hasMemo ? "在待办事项中查看该备忘并设置提醒时间" : "将本群最新待关注内容加入系统提醒事项备忘（不改变已阅状态）")

          Button(action: markRead) {
            Text("本群已阅")
              .font(P5.heavy(11))
              .kerning(1)
              .foregroundStyle(.white)
              .padding(.leading, 11)
              .padding(.trailing, 14)
              .frame(height: 22)
              .background(P5.red, in: P5Chevron(first: false))
          }
          .buttonStyle(.plain)
          .help("本群已阅，不改变微信未读")
          .accessibilityLabel("本群已阅")
        }
        .opacity(inverted ? 1 : 0)
        .offset(x: inverted ? 0 : 8)
        .allowsHitTesting(inverted)
      }
      .frame(height: 24)
    }
    .frame(height: 28)
  }

  private func rowEntriesSection(shown: [AttentionEntry], older: Int, inverted: Bool) -> some View {
    VStack(alignment: .leading, spacing: 7) {
      ForEach(Array(shown.enumerated()), id: \.element.id) { offset, entry in
        entryView(entry, offset: offset, inverted: inverted)
      }
      if older > 0 {
        Button {
          withAnimation(reduceMotion ? nil : P5.snap) { unfolded.toggle() }
        } label: {
          HStack(spacing: 4) {
            Image(systemName: unfolded ? "arrowtriangle.up.fill" : "arrowtriangle.right.fill")
              .font(.system(size: 7))
            Text(unfolded ? "收起较早摘要" : "还有 \(older) 条较早摘要")
          }
          .font(P5.heavy(10.5))
          .foregroundStyle(P5.red)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
      }
    }
  }

  private func rowCardBackdrop(inverted: Bool) -> some View {
    let shadowOffset: CGFloat = inverted ? 7 : 5
    let angle: Double = index.isMultiple(of: 2) ? -0.5 : 0.6
    return ZStack {
      P5CardShape().fill(.white).offset(x: -3, y: -3).opacity(inverted ? 1 : 0)
      P5CardShape().fill(P5.red).offset(x: shadowOffset, y: shadowOffset)
      P5CardShape().fill(inverted ? Color.black : P5.paper)
      NotchGroupUpdatingSweepOverlay(groupID: thread.id)
    }
    .rotationEffect(.degrees(angle))
  }

  private var rowReadStampOverlay: some View {
    Text("已阅")
      .font(P5.heavy(22))
      .foregroundStyle(P5.red)
      .padding(.horizontal, 10)
      .padding(.vertical, 4)
      .overlay(Rectangle().stroke(P5.red, lineWidth: 3))
      .rotationEffect(.degrees(-12))
      .scaleEffect(leaving ? 1 : 2)
      .opacity(leaving ? 1 : 0)
      .allowsHitTesting(false)
  }

  private var rowSwipeMask: some View {
    GeometryReader { proxy in
      Rectangle()
        .offset(x: leaving ? proxy.size.width + 40 : 0)
        .animation(reduceMotion ? nil : .timingCurve(0.7, 0, 0.2, 1, duration: 0.3).delay(0.22), value: leaving)
    }
    .padding(-10)
  }

  @ViewBuilder
  private func rowContextMenuContent(
    latest: AttentionEntry,
    linkedMemo: ReminderItem?,
    inferredDue: InferredReminderDue?,
    latestSeed: AppStore.WeChatMemoSeed
  ) -> some View {
    if let linkedMemo {
      Button("✓ 在待办事项中查看已关联备忘") {
        store.inspectReminder(linkedMemo.id)
        AppDelegate.shared?.showMain()
        NotchController.shared?.collapse()
      }
      NotchReminderRescheduleMenu(title: "快速改期此备忘") { preset in
        Task { await store.remindersStore.applyDuePreset(preset, to: linkedMemo.id) }
      }
    } else {
      if let inferredDue, inferredDue.isMoreSpecificThanToday() {
        Button("＋ 加入备忘（\(inferredDue.smartBadgeLabel())）") {
          Task { await store.addWeChatMemo(latestSeed) }
        }
      } else {
        Button("＋ 加入今日备忘（默认今天）") {
          Task { await store.addWeChatMemo(latestSeed) }
        }
      }
      NotchScheduleCreateMenu(title: "指定时间加入备忘") { preset in
        Task { await store.addWeChatMemo(latestSeed, duePreset: preset) }
      }
    }
    Divider()
    Button("在主窗口「需要关注」中查看", action: open)
    Button("本群已阅（仅更新本地状态）", action: markRead)
    Button("复制最新摘要内容") {
      P5Clipboard.copy(latest.preview)
    }
  }

  @ViewBuilder
  private func entryView(_ entry: AttentionEntry, offset: Int, inverted: Bool) -> some View {
    let tags = thread.tags(for: entry)
    let rail = unfolded && thread.entries.count > 1
    HStack(alignment: .top, spacing: 0) {
      if rail {
        Rectangle()
          .fill(offset == 0 ? P5.red : (inverted ? Color(white: 0.35) : .black))
          .frame(width: 3)
          .padding(.trailing, 9)
      }
      VStack(alignment: .leading, spacing: 3) {
        if rail {
          HStack(spacing: 6) {
            if offset == 0 {
              Text("NEW")
                .font(P5.heavy(9))
                .kerning(1)
                .foregroundStyle(.white)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(inverted ? P5.red : .black, in: P5Slant(slant: 0.16))
                .rotationEffect(.degrees(-3))
            }
            Text(entry.date, format: .dateTime.hour().minute())
              .font(P5.numeral(10))
              .foregroundStyle(Color(white: 0.5))
          }
        }
        Text(entry.preview)
          .font(.system(size: 11.8))
          .foregroundStyle(offset > 0 ? (inverted ? Color(white: 0.62) : Color(white: 0.4)) : (inverted ? Color(white: 0.93) : P5.ink))
          .lineSpacing(3)
          .multilineTextAlignment(.leading)
          .fixedSize(horizontal: false, vertical: true)
        if !tags.isEmpty {
          P5Tags(tags: tags, inverted: inverted).padding(.top, 3)
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func markRead() {
    guard !leaving else { return }
    let selection = store.captureFocusSelection(thread.entries)
    guard !reduceMotion else {
      store.readFocusSelection(selection)
      return
    }
    leaving = true
    Task { @MainActor in
      try? await Task.sleep(nanoseconds: 540_000_000)
      store.readFocusSelection(selection)
      // 同群在动画期间可能新增待阅内容，保存失败也会保留原记录；幸存行必须恢复可见。
      var transaction = Transaction()
      transaction.disablesAnimations = true
      withTransaction(transaction) { leaving = false }
    }
  }
}
