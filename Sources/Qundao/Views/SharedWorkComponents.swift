import AppKit
import QundaoCore
import SwiftUI

// MARK: - Unified P5 Workspace Palette & Color Cache

@MainActor
enum P5WorkPalette {
  static let toolbarHeight: CGFloat = 46

  static let sidebarPaper = Color(red: 0.918, green: 0.906, blue: 0.875)     // #EAE7DF
  static let filterBarPaper = Color(red: 0.929, green: 0.918, blue: 0.886)   // #EDEAE2
  static let inspectorPaper = Color(red: 0.925, green: 0.914, blue: 0.882)   // #ECE9E1
  static let fieldPaper = Color(red: 0.980, green: 0.976, blue: 0.965)       // #FAF9F6
  static let chipBg = Color(red: 0.937, green: 0.929, blue: 0.902)           // #EFEDE6
  static let line = Color(red: 0.839, green: 0.827, blue: 0.796)             // #D6D3CB
  static let border = Color(red: 0.784, green: 0.773, blue: 0.741)           // #C8C5BD
  static let shadowSoft = Color(red: 0.812, green: 0.796, blue: 0.761)       // #CFCBC2

  static let redSoft = Color(red: 0.992, green: 0.910, blue: 0.918)          // #FDE8EA
  static let warnSoft = Color(red: 1.0, green: 0.957, blue: 0.840)

  static let blue = Color(red: 0.043, green: 0.420, blue: 0.796)             // #0B6BCB
  static let blueSoft = Color(red: 0.906, green: 0.945, blue: 0.984)         // #E7F1FB

  static let green = Color(red: 0.114, green: 0.514, blue: 0.282)            // #1D8348
  static let greenBright = Color(red: 0.086, green: 0.639, blue: 0.290)
  static let greenSoft = Color(red: 0.902, green: 0.957, blue: 0.925)        // #E6F4EC
  static let greenCardBg = Color(red: 0.945, green: 0.980, blue: 0.957)

  static let muted = Color(red: 0.439, green: 0.435, blue: 0.416)            // #706F6A

  private static var colorCache: [String: Color] = [:]

  static func cachedColor(_ hex: String) -> Color {
    if let hit = colorCache[hex] {
      return hit
    }
    let parsed = Color(hexString: hex)
    if colorCache.count >= 256 {
      colorCache.removeAll(keepingCapacity: true)
    }
    colorCache[hex] = parsed
    return parsed
  }

  static func mono(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
    .system(size: size, weight: weight, design: .monospaced).monospacedDigit()
  }
}

// MARK: - Taped Reading Paper Card Container

/// 统一带左上角黑色斜贴胶带与错位硬阴影的阅读纸片容器（收敛 SummaryReadingCard、关注新邮件卡与邮件待办详情卡）。
struct P5WorkTapedCard<Content: View>: View {
  var paddingAmount: CGFloat = 20
  var shadowColor: Color = P5.red
  var tapeRotation: Double = -3.5
  var borderWidth: CGFloat = 1.4
  @ViewBuilder var content: () -> Content

  var body: some View {
    content()
      .padding(paddingAmount)
      .background(Color.white)
      .overlay(Rectangle().stroke(P5.ink, lineWidth: borderWidth))
      .background(shadowColor.offset(x: 5, y: 5))
      .overlay(alignment: .topLeading) {
        Rectangle()
          .fill(P5.ink)
          .frame(width: 36, height: 7)
          .rotationEffect(.degrees(tapeRotation))
          .offset(x: 21, y: -3.5)
          .accessibilityHidden(true)
      }
      .padding(.trailing, 5)
      .padding(.top, 4)
      .padding(.bottom, 5)
  }
}

// MARK: - Unified Apple Mail Active Liveness Hazard Banner

/// 需要关注页与邮件待办页共享的 Apple Mail 本机探活黄黑警戒条（仅针对本机 Mail.app，绝不探测外部 LLM）。
struct P5MailLivenessBanner: View {
  let issue: UpstreamIssue
  let isProbing: Bool
  var horizontalPadding: CGFloat = 20
  let onLaunchMail: () -> Void
  let onProbeNow: () -> Void

  var body: some View {
    VStack(spacing: 0) {
      P5HazardStripe(stripeWidth: 7, gapWidth: 7, background: P5.ink)
        .frame(height: 3.5)

      HStack(spacing: 10) {
        HStack(spacing: 5) {
          P5AlertTriangle(size: 14)
          Text("邮件探活告警 · \(issue.shortStatus)")
            .font(.system(size: 11, weight: .black))
            .foregroundStyle(P5.ink)
            .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(P5.warn, in: P5Slant(slant: 0.06))
        .fixedSize(horizontal: true, vertical: false)

        Text(issue.reason)
          .font(.system(size: 11.5, weight: .semibold))
          .foregroundStyle(.white)
          .lineLimit(1)
          .truncationMode(.tail)

        Spacer(minLength: 8)

        Button(action: onLaunchMail) {
          Text(isProbing ? "启动探活中…" : "启动 Apple Mail")
            .font(.system(size: 11, weight: .black))
            .lineLimit(1)
            .foregroundStyle(P5.ink)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(P5.warn, in: P5Slant(slant: 0.05))
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(isProbing)

        Button(action: onProbeNow) {
          Text("立即探活")
            .font(.system(size: 11, weight: .heavy))
            .lineLimit(1)
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color(white: 0.20), in: P5Slant(slant: 0.05))
            .overlay(P5Slant(slant: 0.05).stroke(Color.white.opacity(0.24), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(isProbing)
      }
      .padding(.horizontal, horizontalPadding)
      .padding(.vertical, 8.5)
      .background(Color(red: 0.09, green: 0.082, blue: 0.055))
    }
  }
}

// MARK: - Shared Mail Formatting & Calendar Resolution

@MainActor
enum WorkMailFormatting {
  static func senderDisplay(for record: MailRecord, includeEmailWhenNamed: Bool = true) -> String {
    let name = record.senderName.trimmingCharacters(in: .whitespacesAndNewlines)
    let email = record.senderEmail.trimmingCharacters(in: .whitespacesAndNewlines)
    if includeEmailWhenNamed, !name.isEmpty, !email.isEmpty, name != email {
      return "\(name) <\(email)>"
    }
    if !name.isEmpty {
      return name
    }
    return email.isEmpty ? "未知发件人" : email
  }

  static func targetCalendarTitle(explicit: String?, remindersStore: RemindersStore) -> String {
    if let resolved = remindersStore.resolvedMailTargetCalendarID(explicit: explicit),
       let cal = remindersStore.calendar(for: resolved)
    {
      return cal.title
    }
    return "邮件待办"
  }

  static func formatShortMailTime(_ date: Date) -> String {
    let cal = Calendar.current
    if cal.isDateInToday(date) {
      return date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
    }
    if cal.isDateInYesterday(date) {
      let hm = date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
      return "昨天 \(hm)"
    }
    return date.formatted(
      .dateTime.month(.twoDigits).day(.twoDigits).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)
    )
  }

  static func formatFullMailTime(_ date: Date) -> String {
    date.formatted(
      .dateTime
        .year()
        .month(.twoDigits)
        .day(.twoDigits)
        .hour(.twoDigits(amPM: .omitted))
        .minute(.twoDigits)
    )
  }
}

// MARK: - Unified WeChat Memo Context Menu Items

/// 收敛阅读卡片、左侧群行与单条微信聊天原文气泡的「加入备忘 / 查看关联备忘 / 快速改期」菜单项。
struct WorkWeChatMemoMenuContent: View {
  @Environment(AppStore.self) private var store
  let linkedReminder: ReminderItem?
  let inferredDue: InferredReminderDue?
  let writableCalendars: [ReminderCalendarItem]
  var addDefaultTitlePrefix: String = "＋ 加入"
  var linkedInspectTitle: String = "✓ 在「待办事项」中查看已关联备忘"
  var includeCalendarSubmenu: Bool = false
  var onBeforeInspect: (() -> Void)? = nil
  let buildSeed: () -> AppStore.WeChatMemoSeed

  private static let reschedulePresets: [ReminderDuePreset] = [
    .today, .today18, .tomorrow09, .friday18, .nextMonday09,
  ]
  private static let explicitCreatePresets: [ReminderDuePreset] = [
    .today, .today18, .tomorrow09, .friday18, .nextMonday09, .noDate,
  ]

  var body: some View {
    if let linkedReminder {
      Button(linkedInspectTitle) {
        onBeforeInspect?()
        store.inspectReminder(linkedReminder.id)
      }
      Menu("快速改期此备忘") {
        ForEach(Self.reschedulePresets) { preset in
          Button(preset.displayName) {
            Task { await store.remindersStore.applyDuePreset(preset, to: linkedReminder.id) }
          }
        }
        Divider()
        Button("清除提醒日期") {
          Task { await store.remindersStore.applyDuePreset(.noDate, to: linkedReminder.id) }
        }
        .disabled(linkedReminder.dueDate == nil)
      }
    } else {
      if let inferredDue, inferredDue.isMoreSpecificThanToday() {
        Button("\(addDefaultTitlePrefix)备忘（\(inferredDue.smartBadgeLabel())）") {
          let seed = buildSeed()
          Task { await store.addWeChatMemo(seed) }
        }
      } else {
        Button("\(addDefaultTitlePrefix)今日备忘（默认今天）") {
          let seed = buildSeed()
          Task { await store.addWeChatMemo(seed) }
        }
      }

      Menu("指定时间加入备忘") {
        ForEach(Self.explicitCreatePresets) { preset in
          Button(preset.displayName) {
            let seed = buildSeed()
            Task { await store.addWeChatMemo(seed, duePreset: preset) }
          }
        }
      }

      if includeCalendarSubmenu && store.remindersStore.authState.isAuthorized && !writableCalendars.isEmpty {
        Menu(
          inferredDue?.isMoreSpecificThanToday() == true
            ? "写入指定提醒事项列表（\(inferredDue!.smartBadgeLabel())）"
            : "写入指定提醒事项列表（今天）"
        ) {
          ForEach(writableCalendars) { cal in
            Button("加入「\(cal.title)」") {
              let seed = buildSeed()
              Task { await store.addWeChatMemo(seed, targetCalendarID: cal.id) }
            }
          }
        }
      }
    }
  }
}

// MARK: - Unified Reminder Row Quick Context Menu Items

/// 收敛「需要关注 · 双层待办行」与「待办事项 · 主列表行」共享的右键快捷菜单。
struct WorkReminderQuickMenuContent: View {
  let item: ReminderItem
  let hasURL: Bool
  let isMailLink: Bool
  let isWeChatLink: Bool
  var isPulseLink: Bool = false
  let writableCalendars: [ReminderCalendarItem]
  var inspectorActionTitle: String = "在「待办事项」中打开详情检查器"
  let onToggleComplete: () -> Void
  let onInspectorAction: () -> Void
  var onRenameTitle: (() -> Void)? = nil
  let onApplyDuePreset: (ReminderDuePreset) -> Void
  let onSetPriority: (ReminderPriority) -> Void
  let onMoveToCalendar: (String) -> Void
  let onOpenURL: () -> Void
  let onCopyTitle: () -> Void
  var onCopyTitleAndNotes: (() -> Void)? = nil
  let onDelete: () -> Void

  private static let duePresets: [ReminderDuePreset] = [
    .today, .today18, .tomorrow09, .friday18, .nextMonday09,
  ]
  private static let priorityOptions: [ReminderPriority] = [
    .high, .medium, .low, .none,
  ]

  var body: some View {
    Button(item.isCompleted ? "取消完成" : "✓ 标记为已完成", action: onToggleComplete)
    Button(inspectorActionTitle, action: onInspectorAction)
    if let onRenameTitle {
      Button("重命名标题", action: onRenameTitle)
    }

    Divider()

    Menu("快速改期") {
      ForEach(Self.duePresets) { preset in
        Button(preset.displayName) {
          onApplyDuePreset(preset)
        }
      }
      Divider()
      Button("清除提醒日期") {
        onApplyDuePreset(.noDate)
      }
      .disabled(item.dueDate == nil)
    }

    Menu("优先级") {
      ForEach(Self.priorityOptions) { prio in
        Button {
          onSetPriority(prio)
        } label: {
          HStack {
            Text(prio.filterDisplayName)
            if item.priority == prio {
              Image(systemName: "checkmark")
            }
          }
        }
      }
    }

    if !writableCalendars.isEmpty {
      Menu("移动到列表") {
        ForEach(writableCalendars) { cal in
          Button {
            onMoveToCalendar(cal.id)
          } label: {
            HStack {
              Text(cal.title)
              if item.calendarId == cal.id {
                Image(systemName: "checkmark")
              }
            }
          }
          .disabled(cal.id == item.calendarId)
        }
      }
    }

    if hasURL {
      Button(
        isMailLink
          ? "✉️ 在 Apple Mail 中打开原邮件"
          : (isWeChatLink
            ? "💬 在主窗口定位对应微信摘要"
            : (isPulseLink ? "⚡ 在主窗口查看对应机能异常" : "🔗 打开关联链接")),
        action: onOpenURL
      )
    }

    Button("复制待办标题", action: onCopyTitle)
    if let onCopyTitleAndNotes {
      Button("复制标题与备注", action: onCopyTitleAndNotes)
    }

    Divider()
    Button("删除提醒", role: .destructive, action: onDelete)
  }
}

// MARK: - Unified Mail Schedule Preset Strip & Strict 3-State Context Menu

/// 统一的邮件「智能推断时间（优先）+ 默认今天快捷预设 + 可选自定义时间」胶囊条。
struct WorkMailPresetTimeStrip<Trailing: View>: View {
  let inferredDue: InferredReminderDue?
  @Binding var selectedPreset: ReminderDuePreset?
  var useCustomDateTime: Bool = false
  var presets: [ReminderDuePreset] = ReminderDuePreset.quickAddPresets
  var onSelectSmartInferred: (() -> Void)? = nil
  var onSelectPreset: ((ReminderDuePreset) -> Void)? = nil
  @ViewBuilder var trailing: () -> Trailing

  private var hasSpecificInferredDue: Bool {
    inferredDue?.isMoreSpecificThanToday() == true
  }

  var body: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 6) {
        if let inferred = inferredDue, inferred.isMoreSpecificThanToday() {
          let isSelected = !useCustomDateTime && selectedPreset == nil
          Button {
            if let onSelectSmartInferred {
              onSelectSmartInferred()
            } else {
              selectedPreset = nil
            }
          } label: {
            Text(inferred.smartBadgeLabel())
              .font(.system(size: 10.8, weight: isSelected ? .black : .bold))
              .lineLimit(1)
              .foregroundStyle(isSelected ? Color.white : P5.red)
              .padding(.horizontal, 8.5)
              .padding(.vertical, 4.5)
              .background {
                Rectangle()
                  .fill(isSelected ? P5.red : P5.paper)
                  .shadow(color: isSelected ? P5.ink : .clear, radius: 0, x: 2, y: 2)
                Rectangle()
                  .stroke(isSelected ? P5.ink : P5.red, lineWidth: 1.2)
              }
          }
          .buttonStyle(.plain)
          .fixedSize()
          .help("根据邮件内容自动推断的提醒时间")
        }

        ForEach(presets) { preset in
          let isSelected = !useCustomDateTime && (
            hasSpecificInferredDue
              ? (selectedPreset == preset)
              : ((selectedPreset ?? .today) == preset)
          )
          let isTodayDefault = (preset == .today && !hasSpecificInferredDue)
          Button {
            if let onSelectPreset {
              onSelectPreset(preset)
            } else {
              selectedPreset = preset
            }
          } label: {
            Text(preset.shortBadge)
              .font(.system(size: 10.8, weight: isSelected ? .black : .bold))
              .lineLimit(1)
              .foregroundStyle(isSelected ? Color.white : P5.ink)
              .padding(.horizontal, 8.5)
              .padding(.vertical, 4.5)
              .background {
                Rectangle()
                  .fill(isSelected ? (isTodayDefault ? P5.red : P5.ink) : P5.paper)
                  .shadow(color: isSelected ? (isTodayDefault ? P5.ink : P5.red) : .clear, radius: 0, x: 2, y: 2)
                Rectangle()
                  .stroke(isSelected ? P5.ink : P5.ink.opacity(0.28), lineWidth: 1.2)
              }
          }
          .buttonStyle(.plain)
          .fixedSize()
        }

        trailing()
      }
      .padding(.bottom, 2)
    }
  }
}

extension WorkMailPresetTimeStrip where Trailing == EmptyView {
  init(
    inferredDue: InferredReminderDue?,
    selectedPreset: Binding<ReminderDuePreset?>,
    presets: [ReminderDuePreset] = ReminderDuePreset.quickAddPresets
  ) {
    self.inferredDue = inferredDue
    self._selectedPreset = selectedPreset
    self.useCustomDateTime = false
    self.presets = presets
    self.onSelectSmartInferred = nil
    self.onSelectPreset = nil
    self.trailing = { EmptyView() }
  }
}

/// 统一的邮件严格三态右键菜单（供需要关注页新邮件卡片与邮件待办页列表/详情卡共用）。
struct WorkMailActionMenuContent: View {
  let record: MailRecord
  let inferredDue: InferredReminderDue?
  let onAddTodo: (ReminderDuePreset?) -> Void
  var onDeferFromNotch: (() -> Void)? = nil
  var onIgnore: (() -> Void)? = nil
  var onRestoreToDeferred: (() -> Void)? = nil
  var onRevokeAndReturnToDeferred: (() -> Void)? = nil
  let onOpenOriginalMail: () -> Void
  var onOpenInMailPage: (() -> Void)? = nil

  private static let menuPresets: [ReminderDuePreset] = [
    .today, .today18, .tomorrow09, .friday18, .nextMonday09, .noDate,
  ]

  var body: some View {
    if record.lifecycleState != .added {
      if let inferredDue, inferredDue.isMoreSpecificThanToday() {
        Button("＋ 添加到待办（\(inferredDue.smartBadgeLabel())）") {
          onAddTodo(nil)
        }
      } else {
        Button("＋ 添加到今日待办（默认今天）") {
          onAddTodo(nil)
        }
      }

      Menu("指定时间添加到待办") {
        ForEach(Self.menuPresets) { preset in
          Button(preset.displayName) {
            onAddTodo(preset)
          }
        }
      }

      Divider()
    }

    switch record.lifecycleState {
    case .deferred:
      if let onDeferFromNotch, record.isVisibleInNotch {
        Button("暂不处理（收起到邮件待办页）", action: onDeferFromNotch)
      }
      if let onIgnore {
        Button("设为已忽略", action: onIgnore)
      }
    case .ignored:
      if let onRestoreToDeferred {
        Button("恢复到暂不处理", action: onRestoreToDeferred)
      }
    case .added:
      if let onRevokeAndReturnToDeferred {
        Button("撤销待办并退回暂不处理", action: onRevokeAndReturnToDeferred)
      }
    }

    Divider()

    Button("↗ 在 Apple Mail 中打开原邮件", action: onOpenOriginalMail)
    if let onOpenInMailPage {
      Button("在「邮件待办」页查看详情", action: onOpenInMailPage)
    }
    Button("复制 message:// 跳转链接") {
      P5Clipboard.copy(record.messageURLString)
    }
    Button("复制邮件摘要") {
      P5Clipboard.copy(record.summary)
    }
    Button("复制主题与发件人") {
      P5Clipboard.copy("\(record.subject) — \(WorkMailFormatting.senderDisplay(for: record))")
    }
  }
}

// MARK: - Shared EventKit Authorization & Watched Calendars Checklist

/// EventKit 提醒事项授权引导卡片（收敛需要关注页与待办事项页的未授权引导）。
struct WorkRemindersAuthGuideCard: View {
  let authState: RemindersAuthState
  var errorBanner: String? = nil
  var showRansomHeader: Bool = false
  let onRequestAccess: () -> Void
  let onOpenSystemSettings: () -> Void
  let onRecheck: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 15) {
      if showRansomHeader {
        HStack(spacing: 14) {
          P5Ransom(text: "待办事项", scale: 1.25)
          Spacer()
          P5Badge(
            text: authState == .notDetermined ? "EventKit 原生同步" : "需要系统授权",
            color: authState == .notDetermined ? P5.ink : P5.red
          )
        }
      } else {
        HStack(spacing: 10) {
          P5Badge(text: "EventKit 提醒事项", color: P5.red)
          Text("授权读取提醒事项列表以启用 [今 N | 待 M]")
            .font(.system(size: 15, weight: .black))
            .foregroundStyle(P5.ink)
        }
      }

      if authState == .notDetermined {
        if showRansomHeader {
          Text("连接本机「提醒事项」与 iCloud")
            .font(.system(size: 16, weight: .black))
            .foregroundStyle(P5.ink)
        }

        Text("群岛通过 macOS 原生 EventKit 框架直接读写本机提醒事项，实时呈现「今天就要处理完」与「后续待处理」双层待办，并支持将邮件摘要与微信消息默认按今天（当天）写入提醒事项。")
          .font(.system(size: 12.5))
          .foregroundStyle(P5.secondary)
          .lineSpacing(3.5)

        if showRansomHeader {
          VStack(alignment: .leading, spacing: 8) {
            featureLine("数据 100% 留存本机与您的 iCloud，不经过任何第三方服务器")
            featureLine("支持勾选多个列表（★）汇总至顶部刘海与需要关注的 [今 N | 待 M] 计数")
            featureLine("邮件与微信摘要转入的待办自动携带直达链接，点击即可回跳原邮件或原群聊")
          }
          .padding(12)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(P5WorkPalette.fieldPaper)
          .overlay(Rectangle().stroke(P5WorkPalette.line, lineWidth: 1))
        }

        HStack {
          if showRansomHeader { Spacer() }
          Button(action: onRequestAccess) {
            Label("授权访问本机提醒事项", systemImage: "checklist.checked")
          }
          .buttonStyle(P5ButtonStyle(kind: .primary))
        }
      } else {
        Text("尚未获得「提醒事项」完全访问权限")
          .font(.system(size: 15.5, weight: .black))
          .foregroundStyle(P5.red)

        Text("请前往 macOS「系统设置 → 隐私与安全性 → 提醒事项」开启「群岛」开关，随后点击重新检测。")
          .font(.system(size: 12.5))
          .foregroundStyle(P5.secondary)
          .lineSpacing(3.5)

        if let errorBanner, !errorBanner.isEmpty {
          Text(errorBanner)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(P5.red)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(P5WorkPalette.redSoft)
            .overlay(Rectangle().stroke(P5.red, lineWidth: 1))
        }

        HStack(spacing: 10) {
          if showRansomHeader { Spacer() }
          Button("重新检测权限", action: onRecheck)
            .buttonStyle(P5ButtonStyle(kind: .secondary))
          Button("前往系统设置…", action: onOpenSystemSettings)
            .buttonStyle(P5ButtonStyle(kind: .primary))
        }
      }
    }
    .padding(22)
    .frame(maxWidth: showRansomHeader ? 480 : 560)
    .background(Color.white)
    .overlay(Rectangle().stroke(P5.ink, lineWidth: 1.5))
    .background((showRansomHeader ? P5.red : P5.ink).offset(x: 5, y: 5))
  }

  private func featureLine(_ text: String) -> some View {
    HStack(alignment: .top, spacing: 8) {
      Text("★")
        .font(.system(size: 10.5, weight: .black))
        .foregroundStyle(P5.red)
        .padding(.top, 1)
      Text(text)
        .font(.system(size: 12))
        .foregroundStyle(P5.ink)
    }
  }
}

/// 纳入 `[今 N | 待 M]` 监控的提醒事项列表纵向多选清单（供邮件设置弹窗等复用）。
struct WorkWatchedCalendarsChecklist: View {
  let remindersStore: RemindersStore

  var body: some View {
    if remindersStore.calendars.isEmpty {
      Text("尚未读取到系统提醒事项列表（授权 EventKit 后将自动列出所有列表）。")
        .font(.caption)
        .foregroundStyle(P5.secondary)
    } else {
      VStack(alignment: .leading, spacing: 6) {
        ForEach(remindersStore.calendars) { cal in
          let watched = remindersStore.isCalendarWatched(cal.id)
          Button {
            remindersStore.toggleWatchedCalendar(cal.id)
          } label: {
            HStack(spacing: 8) {
              Image(systemName: watched ? "checkmark.square.fill" : "square")
                .foregroundStyle(watched ? P5.red : P5.secondary)
              Circle()
                .fill(P5WorkPalette.cachedColor(cal.colorHex))
                .frame(width: 8, height: 8)
              Text(cal.title)
                .font(.system(size: 12, weight: watched ? .bold : .regular))
                .foregroundStyle(P5.ink)
              Text("(\(cal.sourceTitle))")
                .font(.system(size: 10.5))
                .foregroundStyle(P5.secondary)
              Spacer()
              Text("\(remindersStore.incompleteCount(inCalendar: cal.id))")
                .font(P5.numeral(10.5))
                .foregroundStyle(watched ? P5.red : P5.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(watched ? P5.paper : Color.clear)
            .overlay(
              Rectangle().stroke(watched ? P5.ink : P5.ink.opacity(0.16), lineWidth: 1)
            )
          }
          .buttonStyle(.plain)
        }
      }
    }
  }
}
