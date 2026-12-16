import QundaoCore
import SwiftUI

enum PulseAlertFocusFilter: String, CaseIterable, Identifiable {
  case active = "active"
  case deferred = "deferred"
  case added = "added"
  case ignored = "ignored"

  var id: String { rawValue }

  var title: String {
    switch self {
    case .active: return "待决策"
    case .deferred: return "暂不处理"
    case .added: return "已添加待办"
    case .ignored: return "已忽略"
    }
  }
}

/// 主窗口「需要关注 → 系统机能 · 异常监控」右侧详情工作区。
struct PulseAlertFocusDetailView: View {
  @Environment(AppStore.self) private var store
  var compact: Bool = false

  @State private var filter: PulseAlertFocusFilter = .active

  private func filteredRecords(pulseStore: PulseAlertStore) -> [PulseAlertRecord] {
    switch filter {
    case .active:
      return pulseStore.notchAlerts
    case .deferred:
      return pulseStore.archivedDeferredAlerts
    case .added:
      return pulseStore.addedAlerts
    case .ignored:
      return pulseStore.ignoredAlerts
    }
  }

  private func count(for tab: PulseAlertFocusFilter, pulseStore: PulseAlertStore) -> Int {
    switch tab {
    case .active: return pulseStore.notchAlerts.count
    case .deferred: return pulseStore.archivedDeferredAlerts.count
    case .added: return pulseStore.addedAlerts.count
    case .ignored: return pulseStore.ignoredAlerts.count
    }
  }

  var body: some View {
    let pulseStore = store.pulseAlertStore
    let prefs = store.preferences
    let visibleRecords = filteredRecords(pulseStore: pulseStore)

    VStack(spacing: 0) {
      // 1. 顶栏状态与快捷配置入口
      HStack(spacing: 12) {
        if !compact {
          Text("⚡")
            .font(.system(size: 16, weight: .black))
            .foregroundStyle(P5.ink)
            .frame(width: 34, height: 34)
            .background(P5.warn, in: P5Shard())
            .overlay(P5Shard().stroke(P5.ink, lineWidth: 1.4))
        }
        VStack(alignment: .leading, spacing: 5) {
          HStack(spacing: 8) {
            Text("系统机能后台巡检与异常关注流")
              .font(compact ? .caption.bold() : .headline)
              .lineLimit(1)
            Text(prefs.isPulseMonitorEnabled ? "每 \(prefs.effectivePulseMonitorIntervalSeconds)s 巡检" : "后台巡检已暂停")
              .font(.system(size: 10, weight: .black).monospacedDigit())
              .foregroundStyle(prefs.isPulseMonitorEnabled ? .white : P5.ink)
              .padding(.horizontal, 7)
              .padding(.vertical, 2)
              .background(prefs.isPulseMonitorEnabled ? P5.red : P5WorkPalette.chipBg, in: P5Slant(slant: 0.08))
          }
          Text(thresholdSubtitle(prefs: prefs, pulseStore: pulseStore))
            .font(.system(size: 10.5))
            .foregroundStyle(P5.secondary)
            .lineLimit(1)
        }
        Spacer(minLength: 4)
        if !compact {
          Button(pulseStore.isChecking ? "检测中…" : "立即检测") {
            Task { await store.pulseAlertStore.checkOnce(manual: true) }
          }
          .buttonStyle(P5ButtonStyle(compact: true))
          .disabled(pulseStore.isChecking)

          Button("配置周期与阈值 ▶") {
            store.page = .appearance
          }
          .buttonStyle(P5ButtonStyle(kind: .primary, compact: true))
        }
      }
      .padding(compact ? 10 : 18)

      Divider()

      // 2. 四态筛选胶囊条与批量清理动作
      HStack(spacing: 7) {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 6) {
            ForEach(PulseAlertFocusFilter.allCases) { tab in
              let isSelected = filter == tab
              let c = count(for: tab, pulseStore: pulseStore)
              Button {
                filter = tab
              } label: {
                HStack(spacing: 4) {
                  Text(tab.title)
                    .font(.system(size: 11, weight: isSelected ? .black : .bold))
                  Text("\(c)")
                    .font(P5.numeral(10.5))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4.5)
                .foregroundStyle(isSelected ? Color.white : P5.ink)
                .background {
                  if isSelected {
                    ZStack {
                      Rectangle().fill(P5.red).offset(x: 2, y: 2)
                      Rectangle().fill(P5.ink)
                    }
                  } else {
                    Rectangle().fill(Color.white)
                      .overlay(Rectangle().stroke(P5.ink.opacity(0.24), lineWidth: 1))
                  }
                }
              }
              .buttonStyle(.plain)
            }
          }
          .padding(.vertical, 2)
        }

        Spacer(minLength: 6)

        if filter == .active && !pulseStore.notchAlerts.isEmpty {
          Button("全部忽略") {
            pulseStore.ignoreAllNotchAlerts()
          }
          .buttonStyle(P5ButtonStyle(compact: true))
        } else if filter == .ignored && !pulseStore.ignoredAlerts.isEmpty {
          Button("清空已忽略") {
            pulseStore.clearIgnoredAlerts()
          }
          .buttonStyle(P5ButtonStyle(compact: true))
        }
      }
      .padding(.horizontal, compact ? 10 : 20)
      .padding(.vertical, 8)
      .background(P5WorkPalette.filterBarPaper)
      .overlay(alignment: .bottom) {
        Rectangle().fill(P5.ink.opacity(0.14)).frame(height: 1)
      }

      if let err = pulseStore.lastError, !err.isEmpty {
        HStack(spacing: 8) {
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(P5.red)
          Text(err)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(P5.red)
          Spacer()
          Button("关闭") {
            pulseStore.lastError = nil
          }
          .buttonStyle(.plain)
          .font(.caption.bold())
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(P5WorkPalette.redSoft)
      }

      // 3. 记录列表或空状态
      if visibleRecords.isEmpty {
        emptyStateView(prefs: prefs, pulseStore: pulseStore)
      } else {
        ScrollViewReader { proxy in
          ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
              ForEach(visibleRecords) { record in
                AttentionPulseAlertReadingCard(
                  alert: record,
                  isHighlighted: pulseStore.selectedAlertID == record.id,
                  remindersStore: store.remindersStore,
                  onAddTodo: { customTitle, preset, calID in
                    Task {
                      await store.pulseAlertStore.addAlertToReminders(
                        alertID: record.id,
                        customTodoTitle: customTitle,
                        duePreset: preset,
                        targetCalendarID: calID,
                        remindersStore: store.remindersStore
                      )
                    }
                  },
                  onDefer: {
                    store.pulseAlertStore.deferAlert(record.id)
                  },
                  onIgnore: {
                    store.pulseAlertStore.ignoreAlert(record.id)
                  },
                  onRestore: {
                    store.pulseAlertStore.restoreAlert(record.id)
                  },
                  onRevokeTodo: {
                    Task {
                      await store.pulseAlertStore.revokeAlertTodoAndReturnToDeferred(
                        alertID: record.id,
                        remindersStore: store.remindersStore
                      )
                    }
                  },
                  onInspectReminder: { reminderID in
                    store.inspectReminder(reminderID)
                  }
                )
                .id(record.id)
              }
            }
            .padding(compact ? 10 : 20)
          }
          .onAppear {
            alignFilterToSelectionIfNeeded(scrollProxy: proxy)
          }
          .onChange(of: pulseStore.selectedAlertID) { _, _ in
            alignFilterToSelectionIfNeeded(scrollProxy: proxy)
          }
        }
      }
    }
    .background(P5ReadingBackground())
  }

  private func alignFilterToSelectionIfNeeded(scrollProxy: ScrollViewProxy) {
    guard let selectedID = store.pulseAlertStore.selectedAlertID,
          let target = store.pulseAlertStore.records.first(where: { $0.id == selectedID })
    else {
      return
    }
    let targetFilter: PulseAlertFocusFilter
    switch target.lifecycleState {
    case .deferred:
      targetFilter = target.dismissedFromNotch ? .deferred : .active
    case .added:
      targetFilter = .added
    case .ignored:
      targetFilter = .ignored
    }
    if filter != targetFilter {
      filter = targetFilter
    }
    DispatchQueue.main.async {
      withAnimation(.easeInOut(duration: 0.2)) {
        scrollProxy.scrollTo(selectedID, anchor: .top)
      }
    }
  }

  private func thresholdSubtitle(prefs: Preferences, pulseStore: PulseAlertStore) -> String {
    var rules: [String] = []
    if prefs.isPulseCPUAlertEnabled {
      rules.append("CPU ≥ \(PulseAlertEvaluator.formatPercentThreshold(prefs.effectivePulseCPUThresholdPercent))")
    }
    if prefs.isPulseMemoryAlertEnabled {
      rules.append("内存 ≥ \(PulseAlertEvaluator.formatPercentThreshold(prefs.effectivePulseMemoryThresholdPercent))")
    }
    if prefs.isPulseUploadAlertEnabled {
      if let iface = prefs.pulseNetworkInterface?.trimmingCharacters(in: .whitespacesAndNewlines), !iface.isEmpty {
        rules.append("\(iface) 上传 ≥ \(PulseAlertEvaluator.formatUploadThresholdMBps(prefs.effectivePulseUploadThresholdMBps))")
      } else {
        rules.append("上传 ≥ \(PulseAlertEvaluator.formatUploadThresholdMBps(prefs.effectivePulseUploadThresholdMBps))（未选网卡）")
      }
    }
    let ruleSummary = rules.isEmpty ? "当前未启用任何异常阈值" : "阈值：\(rules.joined(separator: " · "))"
    return "\(ruleSummary) ｜ \(pulseStore.lastCheckSummary)"
  }

  private func emptyStateView(prefs: Preferences, pulseStore: PulseAlertStore) -> some View {
    let heading: String
    let detail: String
    switch filter {
    case .active:
      heading = "当前无待决策机能异常"
      detail = prefs.isPulseMonitorEnabled
        ? "后台每 \(prefs.effectivePulseMonitorIntervalSeconds) 秒自动采样 CPU、内存与指定网卡上传流量；一旦超出设定阈值，会自动推送到这里与顶部刘海中。"
        : "后台定时机能检查当前已关闭，可在「刘海与通知 → 机能监控」中开启并自定义周期与阈值。"
    case .deferred:
      heading = "暂无「暂不处理」的机能异常"
      detail = "在刘海或上方待决策列表中点击「暂不处理」收起的异常记录会保留在此处，方便稍后转为待办事项。"
    case .added:
      heading = "暂无已转为待办事项的机能异常"
      detail = "点击异常卡片上的「＋ 添加到待办事项」后，将写入本机系统提醒事项并在此处实时同步完成状态。"
    case .ignored:
      heading = "暂无已忽略的机能异常"
      detail = "被设为忽略的机能异常记录会归档在此处，可随时恢复或一键清空。"
    }

    return VStack(spacing: 12) {
      Text(heading)
        .font(P5.heavy(16))
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background {
          ZStack {
            P5.red.offset(x: 3, y: 3)
            P5.ink
          }
        }
        .rotationEffect(.degrees(-2))

      Text(detail)
        .font(.system(size: 12))
        .foregroundStyle(P5.secondary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: 460)

      HStack(spacing: 10) {
        Button(pulseStore.isChecking ? "检测中…" : "立即执行一次机能检查") {
          Task { await store.pulseAlertStore.checkOnce(manual: true) }
        }
        .buttonStyle(P5ButtonStyle(compact: false))
        .disabled(pulseStore.isChecking)

        Button("设置检查周期与阈值") {
          store.page = .appearance
        }
        .buttonStyle(P5ButtonStyle(kind: .primary))
      }
    }
    .padding(24)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

// MARK: - 单张机能异常阅读与三态操作纸片

private struct AttentionPulseAlertReadingCard: View {
  let alert: PulseAlertRecord
  let isHighlighted: Bool
  let remindersStore: RemindersStore
  let onAddTodo: (String, ReminderDuePreset, String?) -> Void
  let onDefer: () -> Void
  let onIgnore: () -> Void
  let onRestore: () -> Void
  let onRevokeTodo: () -> Void
  let onInspectReminder: (String) -> Void

  @State private var draftTodoTitle: String = ""
  @State private var selectedPreset: ReminderDuePreset = .today
  @State private var selectedCalendarID: String? = nil

  private var linkedReminder: ReminderItem? {
    remindersStore.liveReminder(matchingIDOrExternalID: alert.addedReminderID)
      ?? remindersStore.livePulseReminder(forAlertID: alert.id)
  }

  private var resolvedCalendarTitle: String {
    let calID = selectedCalendarID ?? alert.targetCalendarID
    return WorkMailFormatting.targetCalendarTitle(explicit: calID, remindersStore: remindersStore)
  }

  var body: some View {
    let shadowColor: Color = isHighlighted
      ? P5.red
      : (alert.lifecycleState == .ignored ? P5WorkPalette.shadowSoft : P5.red)

    P5WorkTapedCard(paddingAmount: 20, shadowColor: shadowColor, tapeRotation: -3.5, borderWidth: isHighlighted ? 2.0 : 1.4) {
      VStack(alignment: .leading, spacing: 12) {
        // 顶栏徽章与时间
        HStack(spacing: 8) {
          P5Badge(text: "⚡ 机能异常", color: P5.red)

          statusBadge

          if alert.occurrenceCount > 1 {
            Text("连续命中 \(alert.occurrenceCount) 次")
              .font(.system(size: 10, weight: .black))
              .foregroundStyle(P5.ink)
              .padding(.horizontal, 7)
              .padding(.vertical, 3)
              .background(P5WorkPalette.warnSoft)
              .overlay(Rectangle().stroke(P5.ink.opacity(0.35), lineWidth: 1))
          }

          Spacer(minLength: 4)

          Text(alert.updatedAt, format: .dateTime.month().day().hour().minute().second())
            .font(P5.numeral(11))
            .foregroundStyle(P5.secondary)
        }

        // 标题与中文摘要
        Text(alert.title)
          .font(.system(size: 15.5, weight: .black))
          .foregroundStyle(P5.ink)
          .textSelection(.enabled)

        Text(alert.summary)
          .font(.system(size: 13))
          .lineSpacing(4.5)
          .foregroundStyle(P5.ink.opacity(0.88))
          .textSelection(.enabled)

        // 触发指标明细列表
        VStack(alignment: .leading, spacing: 6) {
          ForEach(alert.triggers) { trigger in
            HStack(spacing: 8) {
              Image(systemName: trigger.kind.symbolName)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(P5.red)
                .frame(width: 16)
              Text(trigger.badgeText)
                .font(.system(size: 11.5, weight: .black).monospacedDigit())
                .foregroundStyle(P5.red)
              Text("·")
                .foregroundStyle(P5.secondary)
              Text(trigger.detailText)
                .font(.system(size: 11.5))
                .foregroundStyle(P5.ink)
                .lineLimit(1)
              Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(P5WorkPalette.redSoft.opacity(0.55))
            .overlay(Rectangle().stroke(P5.red.opacity(0.35), lineWidth: 1))
          }
        }

        // 异常瞬间高占用应用排行面板（带真实应用图标、占比进度条与精确 CPU% / 内存读数）
        if !alert.topOffenders.isEmpty {
          PulseOffenderLeaderboardBox(
            offenders: alert.topOffenders,
            isCPUFocused: alert.kinds.contains(.cpu),
            compact: false
          )
        }

        Divider()

        // 按三态展示待办创建区或已关联待办状态区
        switch alert.lifecycleState {
        case .deferred:
          deferredActionSection
        case .added:
          addedActionSection
        case .ignored:
          ignoredActionSection
        }
      }
    }
    .onAppear {
      if draftTodoTitle.isEmpty {
        draftTodoTitle = alert.suggestedTodoTitle
      }
    }
    .onChange(of: alert.suggestedTodoTitle) { oldVal, newVal in
      if draftTodoTitle.isEmpty || draftTodoTitle == oldVal {
        draftTodoTitle = newVal
      }
    }
    .contextMenu {
      switch alert.lifecycleState {
      case .deferred:
        Button("＋ 添加到今日待办（默认今天）") {
          onAddTodo(resolvedTodoTitle, .today, selectedCalendarID)
        }
        Menu("指定时间添加到待办") {
          ForEach([ReminderDuePreset.today, .today18, .tomorrow09, .friday18, .nextMonday09, .noDate]) { preset in
            Button(preset.displayName) {
              onAddTodo(resolvedTodoTitle, preset, selectedCalendarID)
            }
          }
        }
        Divider()
        if alert.isVisibleInNotch {
          Button("暂不处理（从刘海收起）", action: onDefer)
        }
        Button("设为已忽略", action: onIgnore)
      case .added:
        if let linked = linkedReminder {
          Button("✓ 在「待办事项」中查看关联待办") {
            onInspectReminder(linked.id)
          }
        }
        Button("撤销待办并退回暂不处理", role: .destructive, action: onRevokeTodo)
      case .ignored:
        Button("恢复至暂不处理", action: onRestore)
      }
      Divider()
      Button("复制异常详情") {
        P5Clipboard.copy("\(alert.title)\n\(alert.summary)")
      }
    }
  }

  private var resolvedTodoTitle: String {
    let trimmed = draftTodoTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? alert.suggestedTodoTitle : trimmed
  }

  @ViewBuilder
  private var statusBadge: some View {
    switch alert.lifecycleState {
    case .deferred:
      Text(alert.isVisibleInNotch ? "刘海待决策" : "暂不处理")
        .font(.system(size: 10, weight: .heavy))
        .foregroundStyle(alert.isVisibleInNotch ? Color.white : P5.ink)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(alert.isVisibleInNotch ? P5.ink : P5.paper)
        .overlay(Rectangle().stroke(P5.ink.opacity(0.32), lineWidth: 1))
    case .added:
      Text("✓ 已添加待办事项")
        .font(.system(size: 10, weight: .heavy))
        .foregroundStyle(P5WorkPalette.green)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(P5WorkPalette.greenSoft)
        .overlay(Rectangle().stroke(P5WorkPalette.green.opacity(0.4), lineWidth: 1))
    case .ignored:
      Text("已忽略")
        .font(.system(size: 10, weight: .bold))
        .foregroundStyle(P5.secondary)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(P5WorkPalette.chipBg)
    }
  }

  private var deferredActionSection: some View {
    VStack(alignment: .leading, spacing: 10) {
      VStack(alignment: .leading, spacing: 5) {
        HStack {
          Text("待办标题草稿 → 写入列表：\(resolvedCalendarTitle)")
            .font(.system(size: 11, weight: .heavy))
            .foregroundStyle(P5.red)
          Spacer()
          if !remindersStore.writableCalendars.isEmpty {
            Menu("目标列表：\(resolvedCalendarTitle)") {
              ForEach(remindersStore.writableCalendars) { cal in
                Button(cal.title) {
                  selectedCalendarID = cal.id
                }
              }
            }
            .font(.caption)
            .fixedSize()
          }
        }
        TextField("输入待办事项标题…", text: $draftTodoTitle)
          .textFieldStyle(P5TextFieldStyle())
      }

      HStack(spacing: 6) {
        Text("⏰ 提醒时间：")
          .font(.system(size: 11, weight: .heavy))
          .foregroundStyle(P5.ink)
          .fixedSize()

        ForEach([ReminderDuePreset.today, .today18, .tomorrow09, .friday18, .nextMonday09, .noDate]) { preset in
          let isSelected = selectedPreset == preset
          Button {
            selectedPreset = preset
          } label: {
            Text(preset == .today ? "今天 [默认]" : preset.displayName)
              .font(.system(size: 10.5, weight: isSelected ? .black : .bold))
              .foregroundStyle(isSelected ? Color.white : P5.ink)
              .padding(.horizontal, 8)
              .padding(.vertical, 3.5)
              .background(isSelected ? P5.red : Color.white)
              .overlay(Rectangle().stroke(isSelected ? P5.ink : P5WorkPalette.border, lineWidth: 1))
          }
          .buttonStyle(.plain)
        }
      }

      HStack(spacing: 8) {
        Button {
          onAddTodo(resolvedTodoTitle, selectedPreset, selectedCalendarID)
        } label: {
          Text("＋ 添加到待办事项")
            .font(.system(size: 12, weight: .heavy))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background {
              ZStack {
                P5Slant(slant: 0.04).fill(P5.ink).offset(x: 3, y: 3)
                P5Slant(slant: 0.04).fill(P5.red)
                P5Slant(slant: 0.04).stroke(P5.ink, lineWidth: 1.3)
              }
            }
        }
        .buttonStyle(.plain)

        if alert.isVisibleInNotch {
          Button("暂不处理", action: onDefer)
            .buttonStyle(P5ButtonStyle(kind: .primary, compact: true))
            .help("从刘海收起，保留在「暂不处理」分组中供稍后处理")
        }

        Button("忽略", action: onIgnore)
          .buttonStyle(P5ButtonStyle(kind: .secondary, compact: true))
          .help("将该机能异常设为已忽略")

        Spacer(minLength: 4)
      }
    }
  }

  private var addedActionSection: some View {
    HStack(spacing: 10) {
      if let linked = linkedReminder {
        VStack(alignment: .leading, spacing: 3) {
          Text(linked.isCompleted ? "✓ 关联待办已完成：\(linked.title)" : "已关联系统提醒事项：\(linked.title)")
            .font(.system(size: 12, weight: .heavy))
            .foregroundStyle(P5WorkPalette.green)
          Text("提醒时间：\(linked.friendlyDateTimeText()) · 列表：\(resolvedCalendarTitle)")
            .font(.system(size: 11))
            .foregroundStyle(P5.secondary)
        }
        Spacer(minLength: 6)
        Button("在待办事项中查看 ▶") {
          onInspectReminder(linked.id)
        }
        .buttonStyle(P5ButtonStyle(kind: .primary, compact: true))
      } else {
        Text("已标记为添加待办事项")
          .font(.system(size: 12, weight: .bold))
          .foregroundStyle(P5WorkPalette.green)
        Spacer(minLength: 6)
      }

      Button("撤销待办并退回暂不处理", action: onRevokeTodo)
        .buttonStyle(P5ButtonStyle(kind: .secondary, compact: true))
    }
    .padding(12)
    .background(P5WorkPalette.greenCardBg)
    .overlay(Rectangle().stroke(P5WorkPalette.green.opacity(0.38), lineWidth: 1))
  }

  private var ignoredActionSection: some View {
    HStack(spacing: 10) {
      Text("此机能异常已设为忽略，不再占用刘海或关注计数。")
        .font(.system(size: 11.5))
        .foregroundStyle(P5.secondary)
      Spacer()
      Button("恢复至暂不处理", action: onRestore)
        .buttonStyle(P5ButtonStyle(compact: true))
    }
  }
}

// MARK: - 共享「异常瞬间高占用应用」可视化排行面板（刘海告警卡与主窗口关注卡共用）

struct PulseOffenderLeaderboardBox: View {
  let offenders: [PulseTopOffender]
  let isCPUFocused: Bool
  var compact: Bool = true

  private var peakScore: Double {
    if isCPUFocused {
      return max(10.0, offenders.compactMap(\.cpuPercent).max() ?? 100.0)
    }
    let maxMem = Double(offenders.compactMap(\.memoryBytes).max() ?? 1)
    return max(1.0, maxMem)
  }

  var body: some View {
    let displayed = Array(offenders.prefix(compact ? 3 : 4))

    VStack(alignment: .leading, spacing: compact ? 4.5 : 6) {
      HStack(spacing: 5) {
        Image(systemName: "flame.fill")
          .font(.system(size: compact ? 9.5 : 10.5, weight: .black))
          .foregroundStyle(P5.red)
        Text(isCPUFocused ? "异常瞬间高 CPU 占用应用" : "异常瞬间高内存占用应用")
          .font(.system(size: compact ? 10 : 11, weight: .black))
          .foregroundStyle(P5.ink)
        Spacer(minLength: 4)
        Text(isCPUFocused ? "占整机算力" : "物理足迹")
          .font(.system(size: compact ? 9.2 : 10, weight: .bold))
          .foregroundStyle(P5.secondary)
      }

      VStack(spacing: compact ? 3.5 : 5) {
        ForEach(Array(displayed.enumerated()), id: \.element.id) { index, item in
          let rank = index + 1
          let isFirst = rank == 1
          let barFraction: Double = {
            if isCPUFocused, let pct = item.cpuPercent {
              return min(1.0, max(0.06, pct / peakScore))
            }
            if let mem = item.memoryBytes {
              return min(1.0, max(0.08, Double(mem) / peakScore))
            }
            return isFirst ? 0.65 : 0.30
          }()

          HStack(spacing: compact ? 6 : 8) {
            Text("\(rank)")
              .font(P5.numeral(compact ? 9.5 : 10))
              .foregroundStyle(.white)
              .frame(width: compact ? 16 : 18, height: compact ? 15 : 16)
              .background(isFirst ? P5.red : P5.ink, in: P5Slant(slant: 0.12))
              .fixedSize()

            PulseOffenderAppIcon(bundlePath: item.bundlePath, kindRaw: item.kindRaw, size: compact ? 15 : 17)

            Text(item.displayName)
              .font(.system(size: compact ? 10.8 : 11.8, weight: isFirst ? .black : .bold))
              .foregroundStyle(P5.ink)
              .lineLimit(1)
              .truncationMode(.middle)

            if item.processCount > 1 {
              Text("×\(item.processCount)")
                .font(.system(size: compact ? 9 : 9.8, weight: .bold).monospacedDigit())
                .foregroundStyle(P5.secondary)
                .padding(.horizontal, 4)
                .padding(.vertical, 0.5)
                .background(P5.fieldPaper)
                .overlay(Rectangle().stroke(P5.line, lineWidth: 0.8))
                .fixedSize()
            }

            Spacer(minLength: 4)

            if !compact, isCPUFocused, let mem = item.memoryBytes, mem > 0 {
              Text("内存 \(PulseFormat.bytes(mem))")
                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                .foregroundStyle(P5.secondary)
                .fixedSize()
            }

            Text(primaryMetricBadge(for: item))
              .font(.system(size: compact ? 10.5 : 11.5, weight: .black, design: .monospaced).monospacedDigit())
              .foregroundStyle(isFirst ? P5.red : P5.ink)
              .fixedSize()
          }
          .padding(.horizontal, compact ? 7 : 9)
          .padding(.vertical, compact ? 4.5 : 5.5)
          .background {
            GeometryReader { proxy in
              ZStack(alignment: .leading) {
                Color.white
                (isFirst ? P5.red.opacity(0.14) : P5.ink.opacity(0.06))
                  .frame(width: proxy.size.width * barFraction)
              }
            }
          }
          .overlay(
            Rectangle().stroke(isFirst ? P5.red.opacity(0.45) : P5.line, lineWidth: 1)
          )
        }
      }
    }
    .padding(compact ? 8 : 11)
    .background(P5.fieldPaper)
    .overlay(Rectangle().stroke(P5.ink.opacity(0.24), lineWidth: 1))
  }

  private func primaryMetricBadge(for item: PulseTopOffender) -> String {
    if isCPUFocused, let pct = item.cpuPercent {
      return String(format: "%.1f%%", max(0, pct))
    }
    if let mem = item.memoryBytes, !isCPUFocused {
      return PulseFormat.bytes(mem)
    }
    return item.metricText
  }
}

private struct PulseOffenderAppIcon: View {
  let bundlePath: String?
  let kindRaw: String
  var size: CGFloat = 16

  var body: some View {
    if let bundlePath, !bundlePath.isEmpty {
      Image(nsImage: PulseAppIconCache.icon(for: bundlePath))
        .resizable()
        .interpolation(.high)
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 3.5))
    } else {
      let symbol: String = switch kindRaw {
      case "system": "lock.shield.fill"
      case "xpc": "gearshape.fill"
      case "java": "cup.and.saucer.fill"
      default: "terminal.fill"
      }
      RoundedRectangle(cornerRadius: 3.5)
        .fill(kindRaw == "system" ? P5.ink : P5.ink.opacity(0.10))
        .frame(width: size, height: size)
        .overlay {
          Image(systemName: symbol)
            .font(.system(size: size * 0.56, weight: .bold))
            .foregroundStyle(kindRaw == "system" ? P5.warn : P5.ink.opacity(0.75))
        }
    }
  }
}
