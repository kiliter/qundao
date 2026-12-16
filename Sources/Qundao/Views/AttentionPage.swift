import QundaoCore
import SwiftUI

struct AttentionPage: View {
  var body: some View { AttentionBrowser() }
}

/// 纯派生记忆化缓存：按 revision 缓存「包含历史」线程与有摘要群集合，避免搜索输入或局部状态刷新时重复全量组装。
@MainActor
private final class AttentionBrowserMemoCache {
  struct HistoryKey: Equatable {
    let accountID: String
    let attentionsRevision: UInt64
    let digestsRevision: UInt64
  }

  struct DigestGroupsKey: Equatable {
    let accountID: String
    let digestsRevision: UInt64
  }

  var historyKey: HistoryKey?
  var historyThreads: [AttentionThread] = []

  var digestGroupsKey: DigestGroupsKey?
  var digestGroupIDs: Set<String> = []
}

struct AttentionBrowser: View {
  static let pinnedTodosThreadID = "__qundao_special_todos__"
  static let pinnedMailThreadID = "__qundao_mail_focus__"
  static let pinnedPulseThreadID = AppStore.pinnedPulseFocusThreadID

  @Environment(AppStore.self) var store
  var compact = false
  @State private var showHistory = false
  @State private var search = ""
  @State private var showListPicker = true
  @State private var memoCache = AttentionBrowserMemoCache()

  private func resolveThreads() -> [AttentionThread] {
    if !showHistory {
      return store.pendingAttention.threads
    }
    let key = AttentionBrowserMemoCache.HistoryKey(
      accountID: store.preferences.accountID,
      attentionsRevision: store.attentionsRevision,
      digestsRevision: store.digestsRevision
    )
    if memoCache.historyKey == key {
      return memoCache.historyThreads
    }
    let built = AttentionFeed.threads(
      attentions: store.allAttentions,
      digests: store.allDigests,
      account: store.preferences.accountID,
      includeHistory: true
    )
    memoCache.historyKey = key
    memoCache.historyThreads = built
    return built
  }

  private func resolveDigestGroupIDs() -> Set<String> {
    let key = AttentionBrowserMemoCache.DigestGroupsKey(
      accountID: store.preferences.accountID,
      digestsRevision: store.digestsRevision
    )
    if memoCache.digestGroupsKey == key {
      return memoCache.digestGroupIDs
    }
    let built = Set(store.digests.map(\.groupID))
    memoCache.digestGroupsKey = key
    memoCache.digestGroupIDs = built
    return built
  }

  private var watchedCalendars: [ReminderCalendarItem] {
    let watchedIDs = store.remindersStore.watchedCalendarIDs
    return store.remindersStore.calendars.filter { watchedIDs.contains($0.id) }
  }

  private func buildRows(
    wechatThreads: [AttentionThread],
    watchedCalCount: Int
  ) -> [ConversationRow] {
    let remindersStore = store.remindersStore
    let watchedTodos = remindersStore.watchedIncompleteReminders
    let todayTodos = remindersStore.watchedTodayReminders
    let upcomingTodos = remindersStore.watchedUpcomingReminders
    let notchMails = store.mailStore.notchMails
    let deferredMails = store.mailStore.deferredMails

    let todoPreview: String
    if !remindersStore.authState.isAuthorized {
      todoPreview = "授权连接本机提醒事项后，按「今天必做 / 后续待处理」聚合展示"
    } else if let firstToday = todayTodos.first {
      todoPreview = "🔥 今日必做 \(todayTodos.count) 项 · \(firstToday.title)"
    } else if let firstUpcoming = upcomingTodos.first {
      todoPreview = "✓ 今日已清 · 后续：\(firstUpcoming.title)"
    } else if watchedCalCount == 0 {
      todoPreview = "请在上方勾选要纳入 今/待 监控的提醒事项列表"
    } else {
      todoPreview = "指定列表中的待办已全部完成"
    }

    var allRows: [ConversationRow] = [
      ConversationRow(
        id: Self.pinnedTodosThreadID,
        name: "未完成待办",
        preview: todoPreview,
        date: watchedTodos.first?.dueDateTime ?? Date(),
        count: watchedTodos.count,
        related: false,
        unreadState: .todoSplit(today: todayTodos.count, total: watchedTodos.count),
        countLabel: "项未完成",
        avatarText: "待",
        timeTextOverride: remindersStore.authState.isAuthorized ? "\(watchedCalCount) 个列表" : "待授权",
        isTodoSpecial: true
      ),
    ]

    let mailPreview: String
    if let firstMail = notchMails.first {
      let sender = WorkMailFormatting.senderDisplay(for: firstMail, includeEmailWhenNamed: false)
      mailPreview = "\(sender)：\(firstMail.subject)"
    } else {
      mailPreview = "刘海新邮件已处理完（暂不处理 \(deferredMails.count) 封）"
    }

    allRows.append(
      ConversationRow(
        id: Self.pinnedMailThreadID,
        name: "Apple Mail · 新到邮件",
        preview: mailPreview,
        date: notchMails.first?.receivedAt ?? deferredMails.first?.receivedAt ?? Date(),
        count: notchMails.count,
        related: !notchMails.isEmpty,
        unreadState: .attention(notchMails.count),
        countLabel: "封待决策",
        avatarText: "✉",
        timeTextOverride: notchMails.first == nil ? (deferredMails.isEmpty ? "实时" : "暂存 \(deferredMails.count)") : nil
      )
    )

    let notchPulseAlerts = store.pulseAlertStore.notchAlerts
    let archivedPulseAlerts = store.pulseAlertStore.archivedDeferredAlerts
    let pulsePreview: String
    if let firstAlert = notchPulseAlerts.first {
      pulsePreview = firstAlert.title
    } else if !store.preferences.isPulseMonitorEnabled {
      pulsePreview = "后台定时机能检查已暂停（点击可手动检测或开启）"
    } else {
      pulsePreview = store.pulseAlertStore.lastCheckSummary
    }
    let pulseTimeOverride: String? = {
      guard notchPulseAlerts.isEmpty else { return nil }
      if !store.preferences.isPulseMonitorEnabled { return "已暂停" }
      if !archivedPulseAlerts.isEmpty { return "暂存 \(archivedPulseAlerts.count)" }
      return "每 \(store.preferences.effectivePulseMonitorIntervalSeconds)s"
    }()
    allRows.append(
      ConversationRow(
        id: Self.pinnedPulseThreadID,
        name: "系统机能 · 异常监控",
        preview: pulsePreview,
        date: notchPulseAlerts.first?.updatedAt ?? store.pulseAlertStore.lastCheckAt ?? Date(),
        count: notchPulseAlerts.count,
        related: !notchPulseAlerts.isEmpty,
        unreadState: .attention(notchPulseAlerts.count),
        countLabel: "项待决策",
        avatarText: "⚡",
        timeTextOverride: pulseTimeOverride
      )
    )

    let wechatRows: [ConversationRow] = wechatThreads.compactMap { thread in
      guard let latest = thread.entries.first else { return nil }
      return ConversationRow(
        id: thread.id,
        name: latest.groupName,
        preview: latest.preview,
        date: latest.date,
        count: thread.entries.count,
        related: false,
        unreadState: .attention(thread.pendingCount),
        countLabel: "条关注"
      )
    }
    allRows.append(contentsOf: wechatRows)
    return allRows
  }

  var body: some View {
    let wechatThreads = resolveThreads()
    let wechatThreadByID = Dictionary(uniqueKeysWithValues: wechatThreads.map { ($0.id, $0) })
    let digestGroups = resolveDigestGroupIDs()
    let watchedTodos = store.remindersStore.watchedIncompleteReminders
    let todayCount = store.remindersStore.watchedTodayCount
    let watchedCals = watchedCalendars
    let watchedCalCount = watchedCals.count

    VStack(spacing: 0) {
      P5PageHeader(
        title: "需要关注",
        subtitle: "统一汇聚系统机能异常、新邮件内容摘要、白名单微信群动向，以及所选提醒列表的今日必做与后续待处理事项。",
        count: store.totalNotchFocusCount
      ) {
        VStack(alignment: .trailing, spacing: 9) {
          if !compact {
            HStack(spacing: 8) {
              AttentionTodoTriggerButton(
                todayCount: todayCount,
                todoCount: watchedTodos.count,
                subtitle: store.remindersStore.authState.isAuthorized ? "\(watchedCalCount) 个列表" : "待授权",
                active: store.attentionGroupID == Self.pinnedTodosThreadID
              ) {
                store.attentionGroupID = Self.pinnedTodosThreadID
              }

              Button(showListPicker ? "收起监控列表" : "选择 今/待 列表") {
                showListPicker.toggle()
              }
              .buttonStyle(P5ButtonStyle(compact: true))

              Button("进入待办事项管理 ▶") {
                store.page = .reminders
              }
              .buttonStyle(P5ButtonStyle(kind: .primary, compact: true))
            }
          }

          HStack(spacing: 12) {
            if !compact {
              Toggle("包含历史", isOn: $showHistory)
                .toggleStyle(.checkbox)
                .font(.caption)
                .help("显示已阅和稍后提醒的微信关注记录")
            }
            Button("一键已阅", systemImage: "checkmark.circle") {
              store.readFocusEntries(store.attentionEntries())
            }
            .buttonStyle(P5ButtonStyle(kind: .primary, compact: !compact))
            .disabled(store.pendingFocusCount == 0)
            .help("将当前账号所有微信待关注内容标记已阅；不改变微信未读，也不影响未确认邮件与机能异常")
          }
        }
      }

      if showListPicker && !compact {
        watchedListPickerBar
      }

      ConversationBrowser(
        rows: buildRows(wechatThreads: wechatThreads, watchedCalCount: watchedCalCount),
        selection: Bindable(store).attentionGroupID,
        search: $search,
        emptyTitle: "暂无待关注内容",
        compact: compact,
        searchPlaceholder: compact ? "搜索" : "搜索待办、邮件或群聊…",
        matchPreviewInSearch: true,
        footerUnit: "个关注线程",
        rowContextMenu: { row in
          attentionRowContextMenu(for: row, wechatThreadByID: wechatThreadByID, digestGroups: digestGroups)
        }
      ) { id in
        if id == Self.pinnedTodosThreadID {
          pinnedTodosDetailView(watchedCals: watchedCals)
        } else if id == Self.pinnedMailThreadID {
          pinnedMailDetailView
        } else if id == Self.pinnedPulseThreadID {
          PulseAlertFocusDetailView(compact: compact)
        } else {
          wechatThreadDetailView(id: id, thread: wechatThreadByID[id], digestGroups: digestGroups)
        }
      }

      Divider()
      Label(
        compact
          ? "小点表示待阅关注"
          : "小点表示待阅关注；一键已阅仅更新群岛本地微信关注状态，不改变微信未读或待确认邮件",
        systemImage: "info.circle"
      )
      .font(.caption2)
      .foregroundStyle(.secondary)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, compact ? 10 : 16)
      .padding(.vertical, compact ? 6 : 9)
    }
    .task {
      await store.remindersStore.refreshIncompleteBadgeIfAuthorized()
    }
  }

  // MARK: - Watched Calendars Multi-Select Bar

  private var watchedListPickerBar: some View {
    let remindersStore = store.remindersStore
    return HStack(spacing: 10) {
      if !remindersStore.authState.isAuthorized {
        Image(systemName: "checklist")
          .font(.system(size: 11, weight: .bold))
          .foregroundStyle(P5.red)
        Text("授权读取本机「提醒事项」后，可多选列表实时汇总未完成项至 [今 / 待]：")
          .font(.system(size: 11, weight: .bold))
          .foregroundStyle(P5.ink)
          .lineLimit(1)

        if remindersStore.authState == .notDetermined {
          Button("授权读取提醒事项列表") {
            Task { await remindersStore.requestAccess() }
          }
          .buttonStyle(P5ButtonStyle(kind: .primary, compact: true))
        } else {
          Button("前往系统设置开启权限") {
            remindersStore.openSystemRemindersPrivacySettings()
          }
          .buttonStyle(P5ButtonStyle(kind: .primary, compact: true))

          Button("重新检查") {
            Task { await remindersStore.refreshIncompleteBadgeIfAuthorized() }
          }
          .buttonStyle(P5ButtonStyle(compact: true))
        }
        Spacer(minLength: 4)
      } else {
        Text("「今 \(remindersStore.watchedTodayCount) | 待 \(remindersStore.watchedIncompleteCount)」读取的提醒事项列表（多选）：")
          .font(.system(size: 11, weight: .heavy))
          .foregroundStyle(P5.ink)
          .fixedSize()

        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 7) {
            ForEach(remindersStore.calendars) { cal in
              let isOn = remindersStore.isCalendarWatched(cal.id)
              let count = remindersStore.incompleteCount(inCalendar: cal.id)
              Button {
                remindersStore.toggleWatchedCalendar(cal.id)
              } label: {
                HStack(spacing: 5) {
                  Circle()
                    .fill(isOn ? Color.white : P5WorkPalette.cachedColor(cal.colorHex))
                    .frame(width: 7, height: 7)
                  Text("\(cal.title) (\(count))")
                    .font(.system(size: 11, weight: .bold))
                    .monospacedDigit()
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .foregroundStyle(isOn ? Color.white : P5.ink)
                .background {
                  if isOn {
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
          .padding(.trailing, 4)
        }

        Spacer(minLength: 6)
        Text("实时同步至顶部刘海")
          .font(.system(size: 10.5))
          .foregroundStyle(P5.secondary)
          .fixedSize()
      }
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 8)
    .background(P5WorkPalette.sidebarPaper)
    .overlay(alignment: .bottom) {
      Rectangle().fill(P5.ink.opacity(0.16)).frame(height: 1)
    }
  }

  // MARK: - Detail 1: Pinned Multi-List Incomplete Todos (2-Tier Today vs Upcoming)

  private func pinnedTodosDetailView(watchedCals: [ReminderCalendarItem]) -> some View {
    let remindersStore = store.remindersStore
    let watchedTodos = remindersStore.watchedIncompleteReminders
    let todayTodos = remindersStore.watchedTodayReminders
    let upcomingTodos = remindersStore.watchedUpcomingReminders
    let overdueCount = remindersStore.watchedOverdueCount
    let watchedNames = watchedCals.map(\.title).joined(separator: "、")
    let writableCalendars = remindersStore.writableCalendars

    return VStack(spacing: 0) {
      HStack(spacing: 12) {
        if !compact {
          Text("待")
            .font(.system(size: 14, weight: .black))
            .foregroundStyle(.white)
            .frame(width: 34, height: 34)
            .background(P5.red, in: P5Shard())
        }
        VStack(alignment: .leading, spacing: 5) {
          HStack(spacing: 8) {
            Text("指定列表未完成待办")
              .font(compact ? .caption.bold() : .headline)
              .lineLimit(1)
            P5SplitTodoBadge(
              todayCount: todayTodos.count,
              totalCount: watchedTodos.count,
              fontSize: 10.2,
              horizontalPadding: 5.5,
              verticalPadding: 2.2,
              onDarkBackground: false
            )
          }
          Text(
            remindersStore.authState.isAuthorized
              ? "实时读取自：\(watchedNames.isEmpty ? "未勾选监控列表" : watchedNames)（双击任意待办可打开详情检查器）"
              : "连接本机 EventKit 提醒事项后即可多列表聚合查看与直接勾选完成"
          )
          .font(.system(size: 10.5))
          .foregroundStyle(P5.secondary)
          .lineLimit(1)
        }
        Spacer(minLength: 4)
        if !compact {
          if remindersStore.authState.isAuthorized {
            Button {
              Task { await remindersStore.refresh(showToast: true) }
            } label: {
              Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(P5ButtonStyle(compact: true))
            .help("立即同步本机提醒事项")
          }

          Button("在待办管理中编辑 / 新建 ▶") {
            store.page = .reminders
          }
          .buttonStyle(P5ButtonStyle(compact: true))
        }
      }
      .padding(compact ? 10 : 18)

      Divider()

      if !remindersStore.authState.isAuthorized {
        VStack(spacing: 14) {
          WorkRemindersAuthGuideCard(
            authState: remindersStore.authState,
            errorBanner: remindersStore.errorBanner,
            showRansomHeader: false,
            onRequestAccess: { Task { await remindersStore.requestAccess() } },
            onOpenSystemSettings: { remindersStore.openSystemRemindersPrivacySettings() },
            onRecheck: { Task { await remindersStore.refreshIncompleteBadgeIfAuthorized() } }
          )
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if watchedTodos.isEmpty {
        VStack(spacing: 12) {
          Text("今 0 · 待 0 全部搞定")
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
          Text(watchedCals.isEmpty ? "请在上方工具条勾选至少一个提醒事项列表。" : "所选提醒事项列表中没有未完成的事项。")
            .font(.system(size: 12))
            .foregroundStyle(P5.secondary)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 11) {
            // 第一层：🔥 今天就要处理完（含逾期）
            HStack(spacing: 8) {
              Text("🔥 今天就要处理完")
                .font(P5.heavy(12))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                  todayTodos.isEmpty ? P5WorkPalette.greenBright : P5.red,
                  in: P5Slant(slant: 0.06)
                )
              if overdueCount > 0 {
                Text("含逾期 \(overdueCount) 项")
                  .font(.system(size: 10.5, weight: .black))
                  .foregroundStyle(P5.warn)
                  .padding(.horizontal, 8)
                  .padding(.vertical, 3)
                  .background(P5.ink)
              }
              Spacer()
              Text("\(todayTodos.count) 项")
                .font(P5.numeral(12))
                .foregroundStyle(todayTodos.isEmpty ? P5WorkPalette.greenBright : P5.red)
            }

            if todayTodos.isEmpty {
              HStack(spacing: 10) {
                Text("✓")
                  .font(.system(size: 13, weight: .black))
                  .foregroundStyle(.white)
                  .frame(width: 24, height: 24)
                  .background(P5WorkPalette.greenBright)
                Text("今日必做已全部清零！以下为明天及后续待处理事项。")
                  .font(.system(size: 12, weight: .bold))
                  .foregroundStyle(P5WorkPalette.green)
                Spacer(minLength: 0)
              }
              .padding(.horizontal, 14)
              .padding(.vertical, 10)
              .background(P5WorkPalette.greenSoft)
              .overlay(Rectangle().stroke(P5WorkPalette.greenBright.opacity(0.45), lineWidth: 1.2))
            } else {
              ForEach(todayTodos) { item in
                AttentionWatchedReminderRow(
                  item: item,
                  displayInfo: remindersStore.rowDisplayInfo(for: item.id),
                  urgentTier: true,
                  writableCalendars: writableCalendars,
                  onToggleComplete: {
                    Task { await remindersStore.toggleComplete(item.id) }
                  },
                  onOpenURL: { urlString in
                    remindersStore.openURL(for: urlString)
                  },
                  onInspect: {
                    store.inspectReminder(item.id)
                  }
                )
              }
            }

            // 第二层：📋 后续待处理（明天及以后 / 无日期）
            if !upcomingTodos.isEmpty {
              HStack(spacing: 8) {
                Text("📋 后续待处理（明天及以后）")
                  .font(P5.heavy(11.5))
                  .foregroundStyle(.white)
                  .padding(.horizontal, 10)
                  .padding(.vertical, 4)
                  .background(P5.ink, in: P5Slant(slant: 0.06))
                Spacer()
                Text("\(upcomingTodos.count) 项")
                  .font(P5.numeral(12))
                  .foregroundStyle(P5.secondary)
              }
              .padding(.top, 8)

              ForEach(upcomingTodos) { item in
                AttentionWatchedReminderRow(
                  item: item,
                  displayInfo: remindersStore.rowDisplayInfo(for: item.id),
                  urgentTier: false,
                  writableCalendars: writableCalendars,
                  onToggleComplete: {
                    Task { await remindersStore.toggleComplete(item.id) }
                  },
                  onOpenURL: { urlString in
                    remindersStore.openURL(for: urlString)
                  },
                  onInspect: {
                    store.inspectReminder(item.id)
                  }
                )
              }
            }
          }
          .padding(compact ? 10 : 20)
        }
      }
    }
    .background(P5ReadingBackground())
  }

  // MARK: - Detail 2: Pinned Apple Mail Incoming Focus Stream

  private var pinnedMailDetailView: some View {
    let notchMails = store.mailStore.notchMails
    let deferredCount = store.mailStore.deferredMails.count
    let mailIssue = store.upstreamHealth.mailEnabled ? store.upstreamHealth.mail : nil

    return VStack(spacing: 0) {
      HStack(spacing: 12) {
        if !compact {
          Text("✉")
            .font(.system(size: 15, weight: .black))
            .foregroundStyle(.white)
            .frame(width: 34, height: 34)
            .background(P5.ink, in: P5Shard())
        }
        VStack(alignment: .leading, spacing: 5) {
          Text("新到邮件关注流（与刘海实时同步 · 纯内容摘要）")
            .font(compact ? .caption.bold() : .headline)
            .lineLimit(1)
          Text("默认按「今天（当天）」写入提醒事项；点击「暂不处理」收起至邮件待办页；点击「忽略」设为已忽略")
            .font(.system(size: 10.5))
            .foregroundStyle(P5.secondary)
            .lineLimit(1)
        }
        Spacer(minLength: 4)
        if !compact {
          Button("打开邮件待办页（暂不处理 \(deferredCount)） ▶") {
            store.page = .mail
          }
          .buttonStyle(P5ButtonStyle(compact: true))
        }
      }
      .padding(compact ? 10 : 18)

      Divider()

      if let mailIssue {
        P5MailLivenessBanner(
          issue: mailIssue,
          isProbing: store.upstreamHealth.probingMail,
          horizontalPadding: 16,
          onLaunchMail: { Task { await store.launchMailAndReconnect() } },
          onProbeNow: { Task { await store.probeMail() } }
        )
      }

      if notchMails.isEmpty {
        VStack(spacing: 12) {
          Text("刘海无待决策新邮件")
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
          Text("新到达的 Apple Mail 收件箱邮件会自动完成内容摘要，并出现在这里与顶部刘海中。")
            .font(.system(size: 12))
            .foregroundStyle(P5.secondary)
          Button("前往邮件待办页（暂不处理 \(deferredCount) 封）") {
            store.page = .mail
          }
          .buttonStyle(P5ButtonStyle(kind: .primary))
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 16) {
            ForEach(notchMails) { mail in
              AttentionNotchMailReadingCard(
                mail: mail,
                remindersStore: store.remindersStore,
                onAddTodo: { preset in
                  Task {
                    await store.mailStore.addMailToReminders(
                      mailID: mail.id,
                      duePreset: preset,
                      remindersStore: store.remindersStore
                    )
                  }
                },
                onDefer: {
                  store.mailStore.deferMail(mail.id)
                },
                onIgnore: {
                  store.mailStore.ignoreMail(mail.id)
                },
                onOpenMail: {
                  store.mailStore.openOriginalMail(mail)
                },
                onOpenInMailPage: {
                  store.mailStore.selectedMailID = mail.id
                  store.page = .mail
                }
              )
            }
          }
          .padding(compact ? 10 : 20)
        }
      }
    }
    .background(P5ReadingBackground())
  }

  // MARK: - Detail 3: Existing WeChat Attention Thread

  private func wechatThreadDetailView(
    id: String,
    thread: AttentionThread?,
    digestGroups: Set<String>
  ) -> some View {
    let entries = thread?.entries ?? []
    return VStack(spacing: 0) {
      HStack(spacing: 12) {
        if !compact { GroupAvatar(name: entries.first?.groupName ?? "群", size: 34) }
        VStack(alignment: .leading, spacing: 6) {
          Text(entries.first?.groupName ?? "群聊")
            .font(compact ? .caption.bold() : .headline)
            .lineLimit(1)
          Text("\(entries.count) 条关注 · \(thread?.pendingCount ?? 0) 条待阅")
            .font(.system(size: 10))
            .foregroundStyle(P5.secondary)
        }
        Spacer(minLength: 4)
        if !compact {
          Menu {
            Button("查看群聊摘要") {
              store.summaryGroupID = id
              store.page = .summary
            }
            .disabled(!digestGroups.contains(id))
          } label: {
            Image(systemName: "ellipsis")
          }
          .menuStyle(.borderlessButton)
          .fixedSize()
          .accessibilityLabel("群聊操作")

          Button("本群已阅", systemImage: "checkmark") {
            store.readFocusEntries(entries.filter(\.isPending))
          }
          .buttonStyle(P5ButtonStyle(compact: true))
          .disabled((thread?.pendingCount ?? 0) == 0)
          .help("仅将本群当前待关注内容标记已阅，不改变微信未读")
        }
      }
      .padding(compact ? 10 : 18)
      Divider()
      ScrollView {
        LazyVStack(alignment: .leading, spacing: compact ? 10 : 18) {
          ForEach(entries) { entry in
            FocusReadingCard(entry: entry, compact: compact, tags: thread?.tags(for: entry) ?? [])
          }
        }
        .padding(compact ? 10 : 20)
      }
    }
    .background(P5ReadingBackground())
  }

  @ViewBuilder
  private func attentionRowContextMenu(
    for row: ConversationRow,
    wechatThreadByID: [String: AttentionThread],
    digestGroups: Set<String>
  ) -> some View {
    if row.id == Self.pinnedTodosThreadID {
      Button("查看双层待办汇总") {
        store.attentionGroupID = Self.pinnedTodosThreadID
      }
      if store.remindersStore.authState.isAuthorized {
        Button("立即同步本机提醒事项") {
          Task { await store.remindersStore.refresh(showToast: true) }
        }
      }
      Button("进入「待办事项」管理 ▶") {
        store.page = .reminders
      }
    } else if row.id == Self.pinnedMailThreadID {
      Button("查看新到邮件关注流") {
        store.attentionGroupID = Self.pinnedMailThreadID
      }
      Button("打开「邮件待办」页 ▶") {
        store.page = .mail
      }
      Button("立即探活 Apple Mail") {
        Task { await store.probeMail() }
      }
    } else if row.id == Self.pinnedPulseThreadID {
      Button("查看系统机能异常关注流") {
        store.attentionGroupID = Self.pinnedPulseThreadID
      }
      Button("立即执行一次机能检查") {
        Task { await store.pulseAlertStore.checkOnce(manual: true) }
      }
      if !store.pulseAlertStore.notchAlerts.isEmpty {
        Button("全部待决策异常设为已忽略") {
          store.pulseAlertStore.ignoreAllNotchAlerts()
        }
      }
      Divider()
      Button("配置巡检周期与异常阈值 ▶") {
        store.page = .appearance
      }
    } else if let thread = wechatThreadByID[row.id],
              let latest = thread.entries.first
    {
      let latestSeed = store.memoSeed(for: latest, tags: thread.tags(for: latest))
      let linked = store.remindersStore.linkedReminder(forWeChatRecordID: latestSeed.recordID)
      let inferred = linked == nil ? latestSeed.inferredDue : nil

      WorkWeChatMemoMenuContent(
        linkedReminder: linked,
        inferredDue: inferred,
        writableCalendars: store.remindersStore.writableCalendars,
        addDefaultTitlePrefix: "＋ 将本群最新关注加入",
        linkedInspectTitle: "✓ 查看最新关注关联的备忘",
        buildSeed: { latestSeed }
      )
      Divider()
      Button("本群已阅（仅更新群岛本地状态）") {
        store.readFocusEntries(thread.entries.filter(\.isPending))
      }
      .disabled(thread.pendingCount == 0)
      Button("前往「群聊摘要」查看本群") {
        store.summaryGroupID = thread.id
        store.page = .summary
      }
      .disabled(!digestGroups.contains(thread.id))
      Button("复制最新关注内容") {
        P5Clipboard.copy(latest.preview)
      }
    }
  }
}

// MARK: - Header P5 Slanted [今 N | 待 M] Trigger Button

private struct AttentionTodoTriggerButton: View {
  let todayCount: Int
  let todoCount: Int
  let subtitle: String
  let active: Bool
  let action: () -> Void
  @State private var hovering = false

  var body: some View {
    let highlighted = active || hovering
    Button(action: action) {
      HStack(spacing: 8) {
        P5SplitTodoBadge(
          todayCount: todayCount,
          totalCount: todoCount,
          fontSize: 10.5,
          horizontalPadding: 5.5,
          verticalPadding: 2.5,
          onDarkBackground: highlighted
        )
        Text("\(subtitle) ▾")
          .font(.system(size: 10.5, weight: .bold))
          .foregroundStyle(highlighted ? Color.white.opacity(0.85) : P5.secondary)
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 5)
      .background {
        ZStack {
          P5Slant(slant: 0.06).fill(P5.red).offset(x: 3, y: 3)
          P5Slant(slant: 0.06).fill(highlighted ? P5.ink : Color.white)
          P5Slant(slant: 0.06).stroke(P5.ink, lineWidth: 1.5)
        }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hovering = $0 }
    .help("点击查看来自指定提醒事项列表的「今天必做」与「后续待处理」事项")
    .accessibilityLabel("今日必做 \(todayCount) 项，全部待办 \(todoCount) 项，来自 \(subtitle)")
  }
}

// MARK: - Watched Incomplete Reminder Card Row

private struct AttentionWatchedReminderRow: View {
  @Environment(AppStore.self) private var store
  let item: ReminderItem
  let displayInfo: ReminderRowDisplayInfo?
  var urgentTier: Bool = false
  let writableCalendars: [ReminderCalendarItem]
  let onToggleComplete: () -> Void
  let onOpenURL: (String) -> Void
  let onInspect: () -> Void

  @State private var checkHovering = false

  var body: some View {
    let calColor: Color = {
      if let hex = displayInfo?.calendarColorHex {
        return P5WorkPalette.cachedColor(hex)
      }
      return displayInfo?.listColor ?? P5.red
    }()
    let accentColor = urgentTier ? P5.red : calColor
    let isOverdue = displayInfo?.isOverdue ?? item.isOverdue()
    let isToday = displayInfo?.isToday ?? item.isDueToday()
    let dueText = displayInfo?.dueBadgeText ?? item.compactDueBadgeText()
    let calendarTitle = displayInfo?.calendarTitle ?? "提醒事项"
    let hasURL = displayInfo?.hasURL ?? !item.urlString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let isMailLink = displayInfo?.isMailLink ?? item.isMailLink
    let isWeChatLink = displayInfo?.isWeChatLink ?? item.isWeChatLink
    let isPulseLink = displayInfo?.isPulseLink ?? item.isPulseLink

    HStack(alignment: .top, spacing: 11) {
      Button(action: onToggleComplete) {
        ZStack {
          Circle()
            .fill(checkHovering ? accentColor.opacity(0.16) : Color.white)
            .frame(width: 18, height: 18)
          Circle()
            .stroke(accentColor, lineWidth: 2)
            .frame(width: 18, height: 18)
          if checkHovering {
            Image(systemName: "checkmark")
              .font(.system(size: 9, weight: .black))
              .foregroundStyle(accentColor)
          }
        }
      }
      .buttonStyle(.plain)
      .padding(.top, 2)
      .onHover { checkHovering = $0 }
      .help("标记为已完成")

      VStack(alignment: .leading, spacing: 5) {
        Text(item.title)
          .font(.system(size: 13, weight: .heavy))
          .foregroundStyle(P5.ink)
          .frame(maxWidth: .infinity, alignment: .leading)

        if let notesLine = displayInfo?.notesPreview {
          Text(notesLine)
            .font(.system(size: 11.5))
            .foregroundStyle(P5.secondary)
            .lineLimit(1)
        }

        TagFlowLayout(spacing: 6) {
          HStack(spacing: 4) {
            Circle().fill(calColor).frame(width: 6, height: 6)
            Text(calendarTitle)
          }
          .font(.system(size: 10.5, weight: .bold))
          .foregroundStyle(P5.ink)
          .padding(.horizontal, 7)
          .padding(.vertical, 2.5)
          .background(P5.paper)
          .overlay(Rectangle().stroke(P5.ink.opacity(0.18), lineWidth: 1))

          if item.isUrgent {
            Text("⏰ 紧急闹钟")
              .font(.system(size: 10.5, weight: .heavy))
              .foregroundStyle(P5.red)
              .padding(.horizontal, 7)
              .padding(.vertical, 2.5)
              .background(P5.red.opacity(0.10))
              .overlay(Rectangle().stroke(P5.red.opacity(0.45), lineWidth: 1))
          }

          if let dueText {
            Text(isOverdue ? "已逾期 · \(dueText)" : dueText)
              .font(.system(size: 10.5, weight: .bold))
              .monospacedDigit()
              .foregroundStyle(isOverdue ? Color.white : (isToday ? P5.red : P5.secondary))
              .padding(.horizontal, 7)
              .padding(.vertical, 2.5)
              .background(
                isOverdue
                  ? P5.red
                  : (isToday ? P5.red.opacity(0.10) : P5.paper)
              )
          }

          if isMailLink {
            Button {
              onOpenURL(item.urlString)
            } label: {
              Text("✉️ 点击打开对应邮件")
                .font(.system(size: 10.5, weight: .heavy))
                .foregroundStyle(P5WorkPalette.blue)
                .padding(.horizontal, 8)
                .padding(.vertical, 2.5)
                .background(P5WorkPalette.blueSoft)
                .overlay(Rectangle().stroke(P5WorkPalette.blue.opacity(0.35), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("通过 message:// 深度链接在 Apple Mail 中打开原邮件")
          } else if isWeChatLink {
            Button {
              onOpenURL(item.urlString)
            } label: {
              Text("💬 点击查看对应微信摘要")
                .font(.system(size: 10.5, weight: .heavy))
                .foregroundStyle(P5WorkPalette.green)
                .padding(.horizontal, 8)
                .padding(.vertical, 2.5)
                .background(P5WorkPalette.greenSoft)
                .overlay(Rectangle().stroke(P5WorkPalette.green.opacity(0.35), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("在群岛主窗口定位对应微信群聊摘要或原文")
          } else if isPulseLink {
            Button {
              onOpenURL(item.urlString)
            } label: {
              Text("⚡ 点击查看对应机能异常")
                .font(.system(size: 10.5, weight: .heavy))
                .foregroundStyle(P5.red)
                .padding(.horizontal, 8)
                .padding(.vertical, 2.5)
                .background(P5WorkPalette.redSoft)
                .overlay(Rectangle().stroke(P5.red.opacity(0.45), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("在群岛主窗口定位对应系统机能异常记录")
          } else if hasURL {
            Button {
              onOpenURL(item.urlString)
            } label: {
              Text("🔗 打开链接")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(P5WorkPalette.blue)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(P5WorkPalette.blueSoft)
            }
            .buttonStyle(.plain)
          }
        }
      }

      if let prioBadge = item.priority.badgeSymbol {
        Text(prioBadge)
          .font(P5.numeral(12))
          .foregroundStyle(item.priority == .high ? P5.red : P5.ink)
          .padding(.top, 2)
      }

      Button("详情", action: onInspect)
        .buttonStyle(P5ButtonStyle(compact: true))
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 12)
    .background(Color.white)
    .overlay(alignment: .leading) {
      Rectangle().fill(accentColor).frame(width: urgentTier ? 5 : 4)
    }
    .overlay(Rectangle().stroke(urgentTier ? P5.ink : P5.ink.opacity(0.24), lineWidth: urgentTier ? 1.3 : 1))
    .background {
      if urgentTier {
        Rectangle().fill(P5.red.opacity(0.85)).offset(x: 3, y: 3)
      }
    }
    .contentShape(Rectangle())
    .onTapGesture(count: 2, perform: onInspect)
    .contextMenu {
      WorkReminderQuickMenuContent(
        item: item,
        hasURL: hasURL,
        isMailLink: isMailLink,
        isWeChatLink: isWeChatLink,
        isPulseLink: isPulseLink,
        writableCalendars: writableCalendars,
        inspectorActionTitle: "在「待办事项」中打开详情检查器",
        onToggleComplete: onToggleComplete,
        onInspectorAction: onInspect,
        onApplyDuePreset: { preset in
          Task { await store.remindersStore.applyDuePreset(preset, to: item.id) }
        },
        onSetPriority: { priority in
          Task { await store.remindersStore.setPriority(priority, for: item.id) }
        },
        onMoveToCalendar: { calID in
          Task { await store.remindersStore.moveReminder(item.id, toCalendar: calID) }
        },
        onOpenURL: { onOpenURL(item.urlString) },
        onCopyTitle: { P5Clipboard.copy(item.title) },
        onDelete: {
          Task { await store.remindersStore.deleteReminder(item.id) }
        }
      )
    }
  }
}

// MARK: - Actionable Mail Card in AttentionPage (Cached InferredDue + Shared Components)

@MainActor
private final class MailReadingCardDueCache {
  struct Key: Equatable {
    let mailID: String
    let todoCount: Int
    let subjectHash: Int
    let summaryHash: Int
  }

  var key: Key?
  var inferredDue: InferredReminderDue?
}

private struct AttentionNotchMailReadingCard: View {
  let mail: MailRecord
  let remindersStore: RemindersStore
  let onAddTodo: (ReminderDuePreset?) -> Void
  let onDefer: () -> Void
  let onIgnore: () -> Void
  let onOpenMail: () -> Void
  var onOpenInMailPage: () -> Void = {}

  @State private var selectedPreset: ReminderDuePreset? = nil
  @State private var dueCache = MailReadingCardDueCache()

  private func resolveInferredDue() -> InferredReminderDue? {
    let key = MailReadingCardDueCache.Key(
      mailID: mail.id,
      todoCount: mail.todos.count,
      subjectHash: mail.subject.hashValue,
      summaryHash: mail.summary.hashValue
    )
    if dueCache.key == key {
      return dueCache.inferredDue
    }
    let computed = mail.inferredDue()
    dueCache.key = key
    dueCache.inferredDue = computed
    return computed
  }

  private func effectiveScheduleBadge(inferred: InferredReminderDue?) -> String {
    if let selectedPreset {
      return selectedPreset.shortBadge
    }
    if let inferred, inferred.isMoreSpecificThanToday() {
      return inferred.smartBadgeLabel()
    }
    return ReminderDuePreset.today.shortBadge
  }

  var body: some View {
    let inferred = resolveInferredDue()
    let scheduleBadge = effectiveScheduleBadge(inferred: inferred)
    let senderLabel = WorkMailFormatting.senderDisplay(for: mail)

    P5WorkTapedCard(paddingAmount: 20, shadowColor: P5.red, tapeRotation: -4, borderWidth: 1.4) {
      VStack(alignment: .leading, spacing: 12) {
        HStack(spacing: 8) {
          P5Badge(text: "✉️ 新邮件", color: P5.red)
          if !mail.accountName.isEmpty {
            Text(mail.accountName)
              .font(.system(size: 10, weight: .heavy))
              .foregroundStyle(P5.ink)
              .padding(.horizontal, 7)
              .padding(.vertical, 3)
              .background(P5.paper)
              .overlay(Rectangle().stroke(P5.ink.opacity(0.28), lineWidth: 1))
          }
          Text(senderLabel)
            .font(.system(size: 12, weight: .heavy))
            .foregroundStyle(P5.ink)
            .lineLimit(1)
          Spacer(minLength: 4)
          Text(mail.receivedAt, format: .dateTime.month().day().hour().minute())
            .font(P5.numeral(11))
            .foregroundStyle(P5.secondary)
        }

        Text(mail.subject)
          .font(.system(size: 15.5, weight: .black))
          .foregroundStyle(P5.ink)
          .lineLimit(2)
          .textSelection(.enabled)

        Text(mail.summary)
          .font(.system(size: 13))
          .lineSpacing(5)
          .foregroundStyle(P5.ink.opacity(0.88))
          .textSelection(.enabled)

        ForEach(mail.todos) { todo in
          let calName = WorkMailFormatting.targetCalendarTitle(
            explicit: todo.targetCalendarID,
            remindersStore: remindersStore
          )
          VStack(alignment: .leading, spacing: 4) {
            Text("AI 提取待办草稿 → 目标列表：\(calName)")
              .font(.system(size: 11, weight: .heavy))
              .foregroundStyle(P5.red)
            Text(todo.title)
              .font(.system(size: 13, weight: .heavy))
              .foregroundStyle(P5.ink)
            let prio = ReminderPriority(mailPriorityString: todo.priority)
            Text("优先级：\(prio.filterDisplayName) · 写入提醒时间：\(scheduleBadge)")
              .font(.system(size: 11))
              .foregroundStyle(P5.secondary)
          }
          .padding(11)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(P5.paper)
          .overlay(Rectangle().stroke(P5.ink, lineWidth: 1.2))
        }

        // 统一复用共享的智能推断 + 快捷预设时间选择条
        HStack(spacing: 6) {
          Text("⏰ 提醒时间：")
            .font(.system(size: 11, weight: .heavy))
            .foregroundStyle(P5.ink)
            .fixedSize()

          WorkMailPresetTimeStrip(
            inferredDue: inferred,
            selectedPreset: $selectedPreset,
            presets: ReminderDuePreset.quickAddPresets
          )
        }

        Divider()

        HStack(spacing: 8) {
          Button {
            onAddTodo(selectedPreset)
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

          Button("暂不处理", action: onDefer)
            .buttonStyle(P5ButtonStyle(kind: .primary, compact: true))
            .help("从刘海收起，保持在「邮件待办 → 暂不处理」供稍后处理")

          Button("忽略", action: onIgnore)
            .buttonStyle(P5ButtonStyle(kind: .secondary, compact: true))
            .help("将该邮件设为已忽略（可在邮件待办 → 已忽略中恢复）")

          Spacer(minLength: 4)

          Button("↗ 打开原邮件", action: onOpenMail)
            .buttonStyle(P5ButtonStyle(kind: .quiet, compact: true))
            .help("通过 message:// 在 Apple Mail 中打开原始邮件")
        }
      }
    }
    .contextMenu {
      WorkMailActionMenuContent(
        record: mail,
        inferredDue: inferred,
        onAddTodo: onAddTodo,
        onDeferFromNotch: onDefer,
        onIgnore: onIgnore,
        onOpenOriginalMail: onOpenMail,
        onOpenInMailPage: onOpenInMailPage
      )
    }
  }
}
