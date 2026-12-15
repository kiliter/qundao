import QundaoCore
import SwiftUI

struct AttentionPage: View {
  var body: some View { AttentionBrowser() }
}

struct AttentionBrowser: View {
  static let pinnedTodosThreadID = "__qundao_special_todos__"
  static let pinnedMailThreadID = "__qundao_mail_focus__"

  @Environment(AppStore.self) var store
  var compact = false
  @State private var showHistory = false
  @State private var search = ""
  @State private var showListPicker = true

  private var threads: [AttentionThread] {
    if !showHistory { return store.pendingAttention.threads }
    return AttentionFeed.threads(
      attentions: store.allAttentions,
      digests: store.allDigests,
      account: store.preferences.accountID,
      includeHistory: showHistory
    )
  }

  private var watchedCalendars: [ReminderCalendarItem] {
    let watchedIDs = store.remindersStore.watchedCalendarIDs
    return store.remindersStore.calendars.filter { watchedIDs.contains($0.id) }
  }

  private func buildRows(wechatThreads: [AttentionThread]) -> [ConversationRow] {
    let remindersStore = store.remindersStore
    let watchedTodos = remindersStore.watchedIncompleteReminders
    let todayTodos = remindersStore.watchedTodayReminders
    let upcomingTodos = remindersStore.watchedUpcomingReminders
    let watchedCalCount = watchedCalendars.count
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
      )
    ]

    let mailPreview: String
    if let firstMail = notchMails.first {
      let sender = firstMail.senderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? firstMail.senderEmail
        : firstMail.senderName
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

    let wechatRows = wechatThreads.map { thread in
      let latest = thread.entries[0]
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
    let wechatThreads = self.threads
    let digestGroups = Set(store.digests.map(\.groupID))
    let watchedTodos = store.remindersStore.watchedIncompleteReminders
    let todayCount = store.remindersStore.watchedTodayCount
    let watchedCalCount = watchedCalendars.count

    VStack(spacing: 0) {
      P5PageHeader(
        title: "需要关注",
        subtitle: "统一汇聚新邮件内容摘要、白名单微信群动向，以及所选多个提醒列表的今日必做与后续待处理事项。",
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
            .help("将当前账号所有微信待关注内容标记已阅；不改变微信未读，也不影响未确认邮件")
          }
        }
      }

      if showListPicker && !compact {
        watchedListPickerBar
      }

      ConversationBrowser(
        rows: buildRows(wechatThreads: wechatThreads),
        selection: Bindable(store).attentionGroupID,
        search: $search,
        emptyTitle: "暂无待关注内容",
        compact: compact,
        searchPlaceholder: compact ? "搜索" : "搜索待办、邮件或群聊…",
        matchPreviewInSearch: true,
        footerUnit: "个关注线程",
        rowContextMenu: { row in
          AnyView(attentionRowContextMenu(for: row, wechatThreads: wechatThreads, digestGroups: digestGroups))
        }
      ) { id in
        if id == Self.pinnedTodosThreadID {
          pinnedTodosDetailView
        } else if id == Self.pinnedMailThreadID {
          pinnedMailDetailView
        } else {
          wechatThreadDetailView(id: id, threads: wechatThreads, digestGroups: digestGroups)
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
        Text("授权读取本机「提醒事项」后，可多选列表实时汇总未完成项至 待(n)：")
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
                    .fill(isOn ? Color.white : Color(hexString: cal.colorHex))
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
    .background(Color(red: 0.922, green: 0.910, blue: 0.878))
    .overlay(alignment: .bottom) {
      Rectangle().fill(P5.ink.opacity(0.16)).frame(height: 1)
    }
  }

  // MARK: - Detail 1: Pinned Multi-List Incomplete Todos (2-Tier Today vs Upcoming)

  private var pinnedTodosDetailView: some View {
    let remindersStore = store.remindersStore
    let watchedTodos = remindersStore.watchedIncompleteReminders
    let todayTodos = remindersStore.watchedTodayReminders
    let upcomingTodos = remindersStore.watchedUpcomingReminders
    let overdueCount = remindersStore.watchedOverdueCount
    let watchedNames = watchedCalendars.map(\.title).joined(separator: "、")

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
          P5PaperCard {
            HStack(spacing: 10) {
              P5Badge(text: "EventKit 提醒事项", color: P5.red)
              Text("授权读取提醒事项列表以启用 [今 N | 待 M]")
                .font(.system(size: 15, weight: .black))
            }
            Text("群岛仅读取并同步你指定的提醒事项列表，在顶部刘海和「需要关注」实时呈现「今天就要处理完」与「后续待处理」双层待办，并支持将邮件摘要与微信消息默认按今天（当天）写入提醒事项。")
              .font(.system(size: 12.5))
              .lineSpacing(4)
              .foregroundStyle(P5.secondary)
            HStack(spacing: 10) {
              if remindersStore.authState == .notDetermined {
                Button("授权读取提醒事项列表") {
                  Task { await remindersStore.requestAccess() }
                }
                .buttonStyle(P5ButtonStyle(kind: .primary))
              } else {
                Button("前往系统设置开启提醒事项权限") {
                  remindersStore.openSystemRemindersPrivacySettings()
                }
                .buttonStyle(P5ButtonStyle(kind: .primary))

                Button("重新检查权限") {
                  Task { await remindersStore.refreshIncompleteBadgeIfAuthorized() }
                }
                .buttonStyle(P5ButtonStyle())
              }
            }
          }
          .frame(maxWidth: 560)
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
          Text(watchedCalendars.isEmpty ? "请在上方工具条勾选至少一个提醒事项列表。" : "所选提醒事项列表中没有未完成的事项。")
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
                  todayTodos.isEmpty ? Color(red: 0.086, green: 0.639, blue: 0.290) : P5.red,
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
                .foregroundStyle(todayTodos.isEmpty ? Color(red: 0.086, green: 0.639, blue: 0.290) : P5.red)
            }

            if todayTodos.isEmpty {
              HStack(spacing: 10) {
                Text("✓")
                  .font(.system(size: 13, weight: .black))
                  .foregroundStyle(.white)
                  .frame(width: 24, height: 24)
                  .background(Color(red: 0.086, green: 0.639, blue: 0.290))
                Text("今日必做已全部清零！以下为明天及后续待处理事项。")
                  .font(.system(size: 12, weight: .bold))
                  .foregroundStyle(Color(red: 0.086, green: 0.514, blue: 0.250))
                Spacer(minLength: 0)
              }
              .padding(.horizontal, 14)
              .padding(.vertical, 10)
              .background(Color(red: 0.902, green: 0.965, blue: 0.922))
              .overlay(Rectangle().stroke(Color(red: 0.086, green: 0.639, blue: 0.290).opacity(0.45), lineWidth: 1.2))
            } else {
              ForEach(todayTodos) { item in
                AttentionWatchedReminderRow(
                  item: item,
                  displayInfo: remindersStore.rowDisplayInfo(for: item.id),
                  urgentTier: true,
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
        HStack(spacing: 10) {
          Text("邮件探活 · \(mailIssue.shortStatus)")
            .font(.system(size: 10.5, weight: .black))
            .foregroundStyle(.black)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(P5.warn, in: P5Slant(slant: 0.08))
          Text(mailIssue.reason)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .truncationMode(.tail)
          Spacer(minLength: 6)
          Button(store.upstreamHealth.probingMail ? "启动探活中…" : "启动 Apple Mail") {
            Task { await store.launchMailAndReconnect() }
          }
          .buttonStyle(.plain)
          .font(.system(size: 10.5, weight: .heavy))
          .foregroundStyle(.black)
          .padding(.horizontal, 9)
          .padding(.vertical, 4.5)
          .background(P5.warn, in: P5Slant(slant: 0.06))
          .disabled(store.upstreamHealth.probingMail)

          Button("立即探活") {
            Task { await store.probeMail() }
          }
          .buttonStyle(.plain)
          .font(.system(size: 10.5, weight: .heavy))
          .foregroundStyle(.white)
          .padding(.horizontal, 9)
          .padding(.vertical, 4.5)
          .background(Color(white: 0.2), in: P5Slant(slant: 0.06))
          .disabled(store.upstreamHealth.probingMail)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(P5.ink)
        .overlay(alignment: .top) {
          P5HazardStripe(stripeWidth: 7, gapWidth: 7, background: P5.ink).frame(height: 3.5)
        }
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
    threads: [AttentionThread],
    digestGroups: Set<String>
  ) -> some View {
    let thread = threads.first(where: { $0.id == id })
    let entries = thread?.entries ?? []
    return VStack(spacing: 0) {
      HStack(spacing: 12) {
        if !compact { GroupAvatar(name: entries.first?.groupName ?? "群", size: 34) }
        VStack(alignment: .leading, spacing: 6) {
          Text(entries.first?.groupName ?? "群聊")
            .font(compact ? .caption.bold() : .headline).lineLimit(1)
          Text("\(entries.count) 条关注 · \(thread?.pendingCount ?? 0) 条待阅")
            .font(.system(size: 10)).foregroundStyle(P5.secondary)
        }
        Spacer(minLength: 4)
        if !compact {
          Menu {
            Button("查看群聊摘要") { store.summaryGroupID = id; store.page = .summary }
              .disabled(!digestGroups.contains(id))
          } label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).fixedSize()
            .accessibilityLabel("群聊操作")
          Button("本群已阅", systemImage: "checkmark") { store.readFocusEntries(entries.filter(\.isPending)) }
            .buttonStyle(P5ButtonStyle(compact: true)).disabled((thread?.pendingCount ?? 0) == 0)
            .help("仅将本群当前待关注内容标记已阅，不改变微信未读")
        }
      }.padding(compact ? 10 : 18)
      Divider()
      ScrollView {
        LazyVStack(alignment: .leading, spacing: compact ? 10 : 18) {
          ForEach(entries) { entry in
            FocusReadingCard(entry: entry, compact: compact, tags: thread?.tags(for: entry) ?? [])
          }
        }.padding(compact ? 10 : 20)
      }
    }.background(P5ReadingBackground())
  }

  @ViewBuilder
  private func attentionRowContextMenu(
    for row: ConversationRow,
    wechatThreads: [AttentionThread],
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
    } else if let thread = wechatThreads.first(where: { $0.id == row.id }),
              let latest = thread.entries.first {
      let latestSeed = store.memoSeed(for: latest, tags: thread.tags(for: latest))
      if let linked = store.remindersStore.linkedReminder(forWeChatRecordID: latestSeed.recordID) {
        Button("✓ 查看最新关注关联的备忘") {
          store.inspectReminder(linked.id)
        }
      } else {
        let inferred = latestSeed.inferredDue
        if let inferred, inferred.isMoreSpecificThanToday() {
          Button("＋ 将本群最新关注加入备忘（\(inferred.smartBadgeLabel())）") {
            Task { await store.addWeChatMemo(latestSeed) }
          }
        } else {
          Button("＋ 将本群最新关注加入今日备忘") {
            Task { await store.addWeChatMemo(latestSeed) }
          }
        }
        Menu("指定时间加入备忘") {
          ForEach([ReminderDuePreset.today, .today18, .tomorrow09, .friday18, .nextMonday09, .noDate]) { preset in
            Button(preset.displayName) {
              Task { await store.addWeChatMemo(latestSeed, duePreset: preset) }
            }
          }
        }
      }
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
  let onToggleComplete: () -> Void
  let onOpenURL: (String) -> Void
  let onInspect: () -> Void

  @State private var checkHovering = false

  var body: some View {
    let accentColor = urgentTier ? P5.red : (displayInfo?.listColor ?? P5.red)
    let isOverdue = displayInfo?.isOverdue ?? item.isOverdue()
    let isToday = displayInfo?.isToday ?? item.isDueToday()
    let dueText = displayInfo?.dueBadgeText ?? item.compactDueBadgeText()
    let calendarTitle = displayInfo?.calendarTitle ?? "提醒事项"
    let calColor = displayInfo?.listColor ?? P5.red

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

        HStack(spacing: 6) {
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

          if item.isMailLink {
            Button {
              onOpenURL(item.urlString)
            } label: {
              Text("✉️ 点击打开对应邮件")
                .font(.system(size: 10.5, weight: .heavy))
                .foregroundStyle(Color(red: 0.043, green: 0.420, blue: 0.796))
                .padding(.horizontal, 8)
                .padding(.vertical, 2.5)
                .background(Color(red: 0.906, green: 0.945, blue: 0.984))
                .overlay(Rectangle().stroke(Color(red: 0.043, green: 0.420, blue: 0.796).opacity(0.35), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("通过 message:// 深度链接在 Apple Mail 中打开原邮件")
          } else if item.isWeChatLink {
            Button {
              onOpenURL(item.urlString)
            } label: {
              Text("💬 点击查看对应微信摘要")
                .font(.system(size: 10.5, weight: .heavy))
                .foregroundStyle(Color(red: 0.114, green: 0.514, blue: 0.282))
                .padding(.horizontal, 8)
                .padding(.vertical, 2.5)
                .background(Color(red: 0.902, green: 0.957, blue: 0.925))
                .overlay(Rectangle().stroke(Color(red: 0.114, green: 0.514, blue: 0.282).opacity(0.35), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("在群岛主窗口定位对应微信群聊摘要或原文")
          } else if displayInfo?.hasURL == true {
            Button {
              onOpenURL(item.urlString)
            } label: {
              Text("🔗 打开链接")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(Color(red: 0.043, green: 0.420, blue: 0.796))
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(Color(red: 0.906, green: 0.945, blue: 0.984))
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
      Button("✓ 标记为已完成", action: onToggleComplete)
      Button("在「待办事项」中打开详情检查器", action: onInspect)
      Divider()
      Menu("快速改期") {
        ForEach([ReminderDuePreset.today, .today18, .tomorrow09, .friday18, .nextMonday09]) { preset in
          Button(preset.displayName) {
            Task { await store.remindersStore.applyDuePreset(preset, to: item.id) }
          }
        }
        Divider()
        Button("清除提醒日期") {
          Task { await store.remindersStore.applyDuePreset(.noDate, to: item.id) }
        }
      }
      Menu("设置优先级") {
        ForEach([ReminderPriority.high, .medium, .low, .none]) { p in
          Button(p.filterDisplayName) {
            Task { await store.remindersStore.setPriority(p, for: item.id) }
          }
        }
      }
      if !store.remindersStore.calendars.isEmpty {
        Menu("移动到列表") {
          ForEach(store.remindersStore.calendars.filter(\.allowsModifications)) { cal in
            Button(cal.title) {
              Task { await store.remindersStore.moveReminder(item.id, toCalendar: cal.id) }
            }
            .disabled(cal.id == item.calendarId)
          }
        }
      }
      if item.isMailLink {
        Button("✉️ 在 Apple Mail 中打开原邮件") {
          onOpenURL(item.urlString)
        }
      } else if item.isWeChatLink {
        Button("💬 在主窗口定位对应微信摘要") {
          onOpenURL(item.urlString)
        }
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

// MARK: - Actionable Mail Card in AttentionPage (Pure Summary + Default-Today Time Selector + Context Menu)

private struct AttentionNotchMailReadingCard: View {
  let mail: MailRecord
  let remindersStore: RemindersStore
  let onAddTodo: (ReminderDuePreset?) -> Void
  let onDefer: () -> Void
  let onIgnore: () -> Void
  let onOpenMail: () -> Void
  var onOpenInMailPage: () -> Void = {}

  @State private var selectedPreset: ReminderDuePreset? = nil

  private var inferredDue: InferredReminderDue? {
    mail.inferredDue()
  }

  private var hasSpecificInferredDue: Bool {
    inferredDue?.isMoreSpecificThanToday() == true
  }

  private var effectiveScheduleBadge: String {
    if let selectedPreset {
      return selectedPreset.shortBadge
    }
    if let inferred = inferredDue, inferred.isMoreSpecificThanToday() {
      return inferred.smartBadgeLabel()
    }
    return ReminderDuePreset.today.shortBadge
  }

  private var senderLabel: String {
    let name = mail.senderName.trimmingCharacters(in: .whitespacesAndNewlines)
    let email = mail.senderEmail.trimmingCharacters(in: .whitespacesAndNewlines)
    if !name.isEmpty && !email.isEmpty && name != email {
      return "\(name) <\(email)>"
    }
    return name.isEmpty ? email : name
  }

  private func targetCalendarName(for todo: MailExtractedTodo) -> String {
    if let resolved = remindersStore.resolvedMailTargetCalendarID(explicit: todo.targetCalendarID),
       let cal = remindersStore.calendar(for: resolved) {
      return cal.title
    }
    return "邮件待办"
  }

  var body: some View {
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
        VStack(alignment: .leading, spacing: 4) {
          Text("AI 提取待办草稿 → 目标列表：\(targetCalendarName(for: todo))")
            .font(.system(size: 11, weight: .heavy))
            .foregroundStyle(P5.red)
          Text(todo.title)
            .font(.system(size: 13, weight: .heavy))
            .foregroundStyle(P5.ink)
          let prio = ReminderPriority(mailPriorityString: todo.priority)
          Text("优先级：\(prio.filterDisplayName) · 写入提醒时间：\(effectiveScheduleBadge)")
            .font(.system(size: 11))
            .foregroundStyle(P5.secondary)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(P5.paper)
        .overlay(Rectangle().stroke(P5.ink, lineWidth: 1.2))
      }

      // 智能推断时间（优先）+ 快捷预设选择条
      HStack(spacing: 6) {
        Text("⏰ 提醒时间：")
          .font(.system(size: 11, weight: .heavy))
          .foregroundStyle(P5.ink)
          .fixedSize()

        if let inferred = inferredDue, inferred.isMoreSpecificThanToday() {
          let isSelected = selectedPreset == nil
          Button {
            selectedPreset = nil
          } label: {
            Text(inferred.smartBadgeLabel())
              .font(.system(size: 10.5, weight: isSelected ? .black : .bold))
              .foregroundStyle(isSelected ? Color.white : P5.red)
              .padding(.horizontal, 8)
              .padding(.vertical, 3.5)
              .background(isSelected ? P5.red : P5.paper)
              .overlay(Rectangle().stroke(isSelected ? P5.ink : P5.red, lineWidth: 1))
          }
          .buttonStyle(.plain)
          .help("根据邮件内容自动推断的提醒时间")
        }

        ForEach([ReminderDuePreset.today, .today18, .tomorrow09, .friday18, .nextMonday09, .noDate]) { preset in
          let isSelected = hasSpecificInferredDue
            ? (selectedPreset == preset)
            : ((selectedPreset ?? .today) == preset)
          Button {
            selectedPreset = preset
          } label: {
            Text(preset.shortBadge)
              .font(.system(size: 10.5, weight: isSelected ? .black : .bold))
              .foregroundStyle(isSelected ? Color.white : P5.ink)
              .padding(.horizontal, 8)
              .padding(.vertical, 3.5)
              .background(isSelected ? P5.red : P5.paper)
              .overlay(Rectangle().stroke(isSelected ? P5.ink : P5.ink.opacity(0.28), lineWidth: 1))
          }
          .buttonStyle(.plain)
        }

        Spacer(minLength: 0)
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
    .padding(20)
    .background(Color.white)
    .overlay(Rectangle().stroke(P5.ink, lineWidth: 1.4))
    .background(P5.red.offset(x: 5, y: 5))
    .overlay(alignment: .topLeading) {
      Rectangle()
        .fill(P5.ink)
        .frame(width: 36, height: 7)
        .rotationEffect(.degrees(-4))
        .offset(x: 22, y: -3)
        .accessibilityHidden(true)
    }
    .padding(.trailing, 5)
    .padding(.top, 4)
    .padding(.bottom, 5)
    .contextMenu {
      if let inferred = inferredDue, inferred.isMoreSpecificThanToday() {
        Button("＋ 添加到待办（\(inferred.smartBadgeLabel())）") {
          onAddTodo(nil)
        }
      } else {
        Button("＋ 添加到今日待办（默认今天）") {
          onAddTodo(nil)
        }
      }
      Menu("指定时间添加到待办") {
        ForEach([ReminderDuePreset.today, .today18, .tomorrow09, .friday18, .nextMonday09, .noDate]) { preset in
          Button(preset.displayName) {
            onAddTodo(preset)
          }
        }
      }
      Divider()
      Button("暂不处理（收起到邮件待办页）", action: onDefer)
      Button("设为已忽略", action: onIgnore)
      Divider()
      Button("↗ 在 Apple Mail 中打开原邮件", action: onOpenMail)
      Button("在「邮件待办」页查看详情", action: onOpenInMailPage)
      Button("复制 message:// 跳转链接") {
        P5Clipboard.copy(mail.messageURLString)
      }
      Button("复制邮件摘要") {
        P5Clipboard.copy(mail.summary)
      }
    }
  }
}
