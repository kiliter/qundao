import QundaoCore
import SwiftUI

struct MailTodoPage: View {
  @Bindable var mailStore: MailStore
  @Bindable var remindersStore: RemindersStore
  var onInspectReminder: ((String) -> Void)? = nil

  private static let bodyPreviewCharacterLimit = 6000

  @State private var scanDays: Int = 7
  @State private var activeState: MailLifecycleState = .deferred
  @State private var accountFilter: String? = nil
  @State private var searchQuery: String = ""
  @State private var showingSettingsSheet: Bool = false
  @State private var addingExtraForMailID: String? = nil
  @State private var expandedBodyMailID: String? = nil
  @FocusState private var mailListFocused: Bool

  private var clampedScanDays: Int {
    min(90, max(1, scanDays))
  }

  private var discoveredAccounts: [String] {
    var seen = Set<String>()
    var names: [String] = []
    for acc in mailStore.availableAccounts where !acc.isEmpty && seen.insert(acc).inserted {
      names.append(acc)
    }
    for rec in mailStore.records where !rec.accountName.isEmpty && seen.insert(rec.accountName).inserted {
      names.append(rec.accountName)
    }
    return names
  }

  private var statePool: [MailRecord] {
    switch activeState {
    case .deferred:
      return mailStore.deferredMails
    case .added:
      return mailStore.addedMails
    case .ignored:
      return mailStore.ignoredMails
    }
  }

  private func computeFilteredMails(from pool: [MailRecord]) -> [MailRecord] {
    let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    return pool.filter { record in
      if let accountFilter, !accountFilter.isEmpty, record.accountName != accountFilter {
        return false
      }
      guard !query.isEmpty else { return true }
      if record.subject.localizedCaseInsensitiveContains(query)
        || record.senderName.localizedCaseInsensitiveContains(query)
        || record.senderEmail.localizedCaseInsensitiveContains(query)
        || record.summary.localizedCaseInsensitiveContains(query)
        || record.accountName.localizedCaseInsensitiveContains(query)
      {
        return true
      }
      return record.todos.contains { $0.title.localizedCaseInsensitiveContains(query) }
    }
  }

  private func resolveSelectedRecord(in visible: [MailRecord]) -> MailRecord? {
    if let currentID = mailStore.selectedMailID,
       let matched = visible.first(where: { $0.id == currentID })
    {
      return matched
    }
    return visible.first
  }

  var body: some View {
    let currentPool = statePool
    let visibleMails = computeFilteredMails(from: currentPool)
    let activeRecord = resolveSelectedRecord(in: visibleMails)

    VStack(spacing: 0) {
      headerBar
      if let issue = mailStore.mailIssue {
        P5MailLivenessBanner(
          issue: issue,
          isProbing: mailStore.isProbingMail,
          horizontalPadding: 20,
          onLaunchMail: { Task { await mailStore.launchMailAndReconnect() } },
          onProbeNow: { Task { await mailStore.probeMailNow() } }
        )
      }
      if mailStore.isScanning {
        scanProgressStrip
      } else if let errorText = mailStore.lastError, !errorText.isEmpty {
        errorBannerStrip(errorText)
      }
      stateAndAccountScrollBar(currentPool: currentPool)
      readerWorkspace(visible: visibleMails, selectedRecord: activeRecord)
    }
    .background(P5.mainPaper)
    .onAppear {
      mailStore.reconcileWithReminders(remindersStore)
      reconcileSelection(in: visibleMails)
      Task { await mailStore.probeMailNow() }
    }
    .onChange(of: activeState) { _, _ in
      reconcileSelection()
    }
    .onChange(of: accountFilter) { _, _ in
      reconcileSelection()
    }
    .onChange(of: searchQuery) { _, _ in
      reconcileSelection()
    }
    .onChange(of: mailStore.recordsRevision) { _, _ in
      reconcileSelection()
    }
    .onChange(of: remindersStore.reconciliationRevision) { _, _ in
      mailStore.reconcileWithReminders(remindersStore)
    }
    .sheet(isPresented: $showingSettingsSheet) {
      MailSettingsSheet(mailStore: mailStore, remindersStore: remindersStore)
    }
  }

  // MARK: - Header (Single-line non-wrapping actions)

  private var headerBar: some View {
    P5PageHeader(
      title: "邮件待办",
      subtitle: "新邮件与近 N 天历史邮件按 Message-ID 统一去重；仅提炼纯内容摘要，严格维护「暂不处理 / 已添加待办事项 / 已忽略」三态。",
      count: mailStore.deferredMails.count
    ) {
      HStack(spacing: 8) {
        daysRangeBox
          .fixedSize(horizontal: true, vertical: false)

        Button {
          let targetDays = clampedScanDays
          scanDays = targetDays
          Task { await mailStore.scanRecentDays(targetDays) }
        } label: {
          HStack(spacing: 5) {
            Image(systemName: mailStore.isScanning ? "hourglass" : "tray.and.arrow.down.fill")
              .font(.system(size: 11, weight: .bold))
            Text(mailStore.isScanning ? "正在读取摘要…" : "读取近 \(clampedScanDays) 天邮件")
              .font(.system(size: 12, weight: .heavy))
              .lineLimit(1)
          }
          .foregroundStyle(.white)
          .padding(.horizontal, 12)
          .padding(.vertical, 8)
          .background {
            P5Slant(slant: 0.035)
              .fill(P5.red)
              .shadow(color: P5.ink, radius: 0, x: 3, y: 3)
            P5Slant(slant: 0.035)
              .stroke(P5.ink, lineWidth: 1.4)
          }
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(mailStore.isScanning)
        .opacity(mailStore.isScanning ? 0.55 : 1)
        .accessibilityLabel("读取近 \(clampedScanDays) 天邮件")

        Button {
          showingSettingsSheet = true
        } label: {
          Label("邮件设置", systemImage: "gearshape.fill")
            .lineLimit(1)
        }
        .buttonStyle(P5ButtonStyle(kind: .secondary))
        .fixedSize(horizontal: true, vertical: false)
      }
      .fixedSize(horizontal: true, vertical: false)
    }
  }

  private var daysRangeBox: some View {
    HStack(spacing: 5) {
      Text("近")
        .font(.system(size: 11.5, weight: .heavy))
        .foregroundStyle(P5.ink)
        .lineLimit(1)

      TextField(
        "天数",
        value: Binding(
          get: { scanDays },
          set: { scanDays = min(90, max(1, $0)) }
        ),
        format: .number
      )
      .textFieldStyle(.plain)
      .font(P5.numeral(13))
      .multilineTextAlignment(.center)
      .frame(width: 32)
      .padding(.vertical, 2)
      .padding(.horizontal, 3)
      .background(P5.paper)
      .overlay(Rectangle().stroke(P5.ink.opacity(0.28), lineWidth: 1))

      Stepper(
        "",
        value: Binding(
          get: { clampedScanDays },
          set: { scanDays = min(90, max(1, $0)) }
        ),
        in: 1...90
      )
      .labelsHidden()
      .controlSize(.small)

      Text("天")
        .font(.system(size: 11.5, weight: .heavy))
        .foregroundStyle(P5.ink)
        .lineLimit(1)

      Menu {
        ForEach([1, 3, 7, 14, 30], id: \.self) { preset in
          Button {
            scanDays = preset
          } label: {
            if clampedScanDays == preset {
              Label("近 \(preset) 天", systemImage: "checkmark")
            } else {
              Text("近 \(preset) 天")
            }
          }
        }
      } label: {
        Image(systemName: "chevron.down")
          .font(.system(size: 9.5, weight: .bold))
          .foregroundStyle(P5.secondary)
          .padding(.horizontal, 2)
      }
      .menuStyle(.borderlessButton)
      .fixedSize()
    }
    .padding(.horizontal, 9)
    .padding(.vertical, 5)
    .background(.white)
    .overlay(Rectangle().stroke(P5.ink, lineWidth: 1.4))
  }

  // MARK: - Live Scan Progress & Error Strips

  private var scanProgressStrip: some View {
    let pct = Int((min(1, max(0, mailStore.scanProgress)) * 100).rounded())
    return HStack(spacing: 12) {
      P5Badge(text: "LLM 摘要中", color: P5.red)
      Text(mailStore.scanStatusText.isEmpty ? "正在提炼邮件内容摘要…" : mailStore.scanStatusText)
        .font(.system(size: 11.5, weight: .semibold))
        .foregroundStyle(.white)
        .lineLimit(1)
      GeometryReader { proxy in
        let totalW = max(1, proxy.size.width)
        let fillW = totalW * CGFloat(min(1, max(0.03, mailStore.scanProgress)))
        ZStack(alignment: .leading) {
          P5Slant(slant: 0.08)
            .fill(Color.white.opacity(0.18))
          P5Slant(slant: 0.08)
            .fill(P5.red)
            .frame(width: fillW)
        }
      }
      .frame(minWidth: 120, maxWidth: 260, maxHeight: 7)
      Spacer(minLength: 4)
      Text("\(pct)%")
        .font(P5.numeral(12))
        .foregroundStyle(.white)
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 9)
    .background(P5.ink)
  }

  private func errorBannerStrip(_ message: String) -> some View {
    HStack(spacing: 10) {
      P5AlertTriangle(size: 15)
      Text(message)
        .font(.system(size: 11.5, weight: .semibold))
        .foregroundStyle(P5.ink)
        .lineLimit(2)
        .textSelection(.enabled)
      Spacer(minLength: 8)
      Button("关闭") {
        mailStore.lastError = nil
      }
      .buttonStyle(P5ButtonStyle(kind: .secondary, compact: true))
      .fixedSize(horizontal: true, vertical: false)
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 8)
    .background(P5WorkPalette.warnSoft)
    .overlay(alignment: .bottom) {
      Rectangle().fill(P5.ink.opacity(0.2)).frame(height: 1)
    }
  }

  // MARK: - Horizontally Scrollable 3-State + Account Bar (Single-Pass Account Counts)

  private func stateAndAccountScrollBar(currentPool: [MailRecord]) -> some View {
    let stateItems: [(MailLifecycleState, String, Int)] = [
      (.deferred, "暂不处理", mailStore.deferredMails.count),
      (.added, "已添加待办事项", mailStore.addedMails.count),
      (.ignored, "已忽略", mailStore.ignoredMails.count),
    ]
    let accounts = discoveredAccounts
    var countsByAccount: [String: Int] = [:]
    if !accounts.isEmpty {
      countsByAccount.reserveCapacity(accounts.count)
      for rec in currentPool where !rec.accountName.isEmpty {
        countsByAccount[rec.accountName, default: 0] += 1
      }
    }

    return ScrollView(.horizontal, showsIndicators: true) {
      HStack(spacing: 8) {
        ForEach(stateItems, id: \.0) { state, label, count in
          let isActive = activeState == state
          Button {
            activeState = state
          } label: {
            HStack(spacing: 6) {
              Text(label)
                .font(.system(size: 11.5, weight: .heavy))
                .lineLimit(1)
              Text("\(count)")
                .font(P5.numeral(11.5))
                .foregroundStyle(isActive ? .white : P5.red)
            }
            .foregroundStyle(isActive ? .white : P5.ink)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background {
              Rectangle()
                .fill(isActive ? P5.ink : .white)
                .shadow(color: isActive ? P5.red : .clear, radius: 0, x: 3, y: 3)
              Rectangle()
                .stroke(isActive ? P5.ink : P5.ink.opacity(0.28), lineWidth: 1.4)
            }
          }
          .buttonStyle(.plain)
          .fixedSize(horizontal: true, vertical: false)
          .accessibilityAddTraits(isActive ? .isSelected : [])
        }

        if !accounts.isEmpty {
          Rectangle()
            .fill(P5.ink.opacity(0.24))
            .frame(width: 1, height: 18)
            .padding(.horizontal, 3)

          accountFilterPill(
            title: "全部监听邮箱",
            count: currentPool.count,
            isActive: accountFilter == nil
          ) {
            accountFilter = nil
          }

          ForEach(accounts, id: \.self) { acc in
            accountFilterPill(
              title: "✉️ \(acc)",
              count: countsByAccount[acc] ?? 0,
              isActive: accountFilter == acc
            ) {
              accountFilter = (accountFilter == acc) ? nil : acc
            }
          }
        }

        Text("⇄ 已去重监控 \(mailStore.records.count) 封")
          .font(.system(size: 10.5, weight: .bold))
          .foregroundStyle(P5.secondary)
          .lineLimit(1)
          .padding(.leading, 6)
          .fixedSize(horizontal: true, vertical: false)
      }
      .padding(.horizontal, 20)
      .padding(.top, 9)
      .padding(.bottom, 12)
    }
    .background(P5WorkPalette.filterBarPaper)
    .overlay(alignment: .bottom) {
      Rectangle().fill(P5.ink.opacity(0.18)).frame(height: 1)
    }
  }

  private func accountFilterPill(
    title: String,
    count: Int,
    isActive: Bool,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(spacing: 5) {
        Text(title)
          .font(.system(size: 11, weight: .bold))
          .lineLimit(1)
        Text("\(count)")
          .font(P5.numeral(11))
          .foregroundStyle(isActive ? .white : P5.secondary)
      }
      .foregroundStyle(isActive ? .white : P5.ink)
      .padding(.horizontal, 10)
      .padding(.vertical, 5)
      .background {
        Rectangle()
          .fill(isActive ? P5.ink.opacity(0.88) : Color.white.opacity(0.75))
          .shadow(color: isActive ? P5.red : .clear, radius: 0, x: 2, y: 2)
        Rectangle()
          .stroke(isActive ? P5.ink : P5.ink.opacity(0.22), lineWidth: 1.1)
      }
    }
    .buttonStyle(.plain)
    .fixedSize(horizontal: true, vertical: false)
  }

  // MARK: - Resizable 2-Pane Reader Workspace (Zero Per-Row Re-Filtering + Arrow Keys)

  private func readerWorkspace(visible: [MailRecord], selectedRecord: MailRecord?) -> some View {
    HSplitView {
      leftMailListPane(visible: visible, selectedID: selectedRecord?.id)
        .frame(minWidth: 236, idealWidth: 276, maxWidth: 360, maxHeight: .infinity)
        .background(P5WorkPalette.sidebarPaper)

      Group {
        if let record = selectedRecord {
          rightReadingPane(for: record)
        } else {
          P5EmptyState(
            title: visible.isEmpty ? "当前「\(Self.lifecycleTitle(activeState))」暂无邮件" : "选择一封邮件",
            message: visible.isEmpty
              ? "可点击右上角「读取近 \(clampedScanDays) 天邮件」按 Message-ID 去重提炼内容摘要，或切换上方三态筛选查看。"
              : "在左侧选择一封邮件查看纯内容摘要，默认添加至「今天」待办事项。"
          )
        }
      }
      .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
      .background(P5ReadingBackground())
    }
  }

  private func leftMailListPane(visible: [MailRecord], selectedID: String?) -> some View {
    VStack(spacing: 0) {
      SearchBox(placeholder: "搜索邮件主题、发件人或内容摘要…", text: $searchQuery)
        .padding(10)
        .background(P5.paper)
      Rectangle().fill(P5.ink.opacity(0.15)).frame(height: 1)

      if visible.isEmpty {
        VStack(spacing: 8) {
          Text(searchQuery.isEmpty ? "暂无\(Self.lifecycleTitle(activeState))邮件" : "没有找到匹配结果")
            .font(.system(size: 12.5, weight: .heavy))
            .foregroundStyle(P5.ink)
          Text(searchQuery.isEmpty ? "切换状态标签或点击上方读取近 N 天邮件" : "请尝试其他搜索关键词")
            .font(.system(size: 11))
            .foregroundStyle(P5.secondary)
            .multilineTextAlignment(.center)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        ScrollViewReader { proxy in
          ScrollView {
            LazyVStack(spacing: 6) {
              ForEach(visible) { record in
                let isSelected = (selectedID == record.id)
                Button {
                  mailStore.selectedMailID = record.id
                  mailListFocused = true
                } label: {
                  MailListRowView(record: record, isSelected: isSelected)
                }
                .buttonStyle(.plain)
                .id(record.id)
                .contextMenu {
                  mailContextMenuItems(for: record)
                }
                .accessibilityAddTraits(isSelected ? .isSelected : [])
              }
            }
            .padding(8)
          }
          .focusable()
          .focused($mailListFocused)
          .focusEffectDisabled()
          .onMoveCommand { direction in
            guard direction == .up || direction == .down, !visible.isEmpty else { return }
            let nextID: String
            if let selectedID, let index = visible.firstIndex(where: { $0.id == selectedID }) {
              let nextIndex = min(visible.count - 1, max(0, index + (direction == .up ? -1 : 1)))
              nextID = visible[nextIndex].id
            } else {
              nextID = direction == .down ? visible[0].id : visible[visible.count - 1].id
            }
            if mailStore.selectedMailID != nextID {
              mailStore.selectedMailID = nextID
              proxy.scrollTo(nextID)
            }
          }
          .onChange(of: selectedID) { _, id in
            if let id { proxy.scrollTo(id) }
          }
        }
      }

      Rectangle().fill(P5.ink.opacity(0.15)).frame(height: 1)
      HStack(spacing: 6) {
        Circle()
          .fill(mailStore.mailIssue == nil && mailStore.isMailAppRunning ? P5.ok : P5.warn)
          .frame(width: 7, height: 7)
        Text(
          mailStore.mailIssue == nil && mailStore.isMailAppRunning
            ? "Mail.app 已连接"
            : "Mail.app \(mailStore.mailIssue?.shortStatus ?? "未运行")"
        )
        .font(.system(size: 10.5, weight: .semibold))
        .foregroundStyle(mailStore.mailIssue == nil ? P5.secondary : P5.ink)
        .lineLimit(1)
        Spacer()
        Text("\(visible.count) 封")
          .font(P5.numeral(10.5))
          .foregroundStyle(P5.secondary)
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 8)
    }
  }

  private func rightReadingPane(for record: MailRecord) -> some View {
    VStack(spacing: 0) {
      readingHeader(for: record)
      ScrollView {
        VStack(alignment: .leading, spacing: 18) {
          summaryAndTodoCard(for: record)
            .contextMenu {
              mailContextMenuItems(for: record)
            }
          originalBodyCard(for: record)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 18)
      }
    }
  }

  // MARK: - Detail Header (Long-Subject Safe + Strict 3-State Buttons)

  private func readingHeader(for record: MailRecord) -> some View {
    let avatarText = record.senderName.isEmpty
      ? (record.senderEmail.isEmpty ? "✉" : record.senderEmail)
      : record.senderName
    let senderMeta = WorkMailFormatting.senderDisplay(for: record)

    return HStack(spacing: 12) {
      GroupAvatar(name: avatarText, size: 32, selected: false)
        .fixedSize()

      VStack(alignment: .leading, spacing: 3) {
        Text(record.subject)
          .font(.system(size: 14.5, weight: .black))
          .foregroundStyle(P5.ink)
          .lineLimit(1)
          .truncationMode(.tail)
          .frame(maxWidth: .infinity, alignment: .leading)
          .help(record.subject)

        Text("\(senderMeta) · \(record.accountName) · \(Self.formatFullMailTime(record.receivedAt))")
          .font(.system(size: 11))
          .foregroundStyle(P5.secondary)
          .lineLimit(1)
          .truncationMode(.tail)
      }

      HStack(spacing: 8) {
        Button {
          mailStore.openOriginalMail(record)
        } label: {
          Text("↗ 在 Apple Mail 中打开")
            .lineLimit(1)
        }
        .buttonStyle(P5ButtonStyle(kind: .secondary, compact: true))
        .fixedSize()

        switch record.lifecycleState {
        case .deferred:
          if record.isVisibleInNotch {
            Button("从刘海收起") {
              mailStore.deferMail(record.id)
            }
            .buttonStyle(P5ButtonStyle(kind: .secondary, compact: true))
            .fixedSize()
          }
          Button("设为已忽略") {
            mailStore.ignoreMail(record.id)
          }
          .buttonStyle(P5ButtonStyle(kind: .quiet, compact: true))
          .fixedSize()

        case .added:
          Button {
            Task {
              await mailStore.revokeMailTodosAndReturnToDeferred(
                mailID: record.id,
                remindersStore: remindersStore
              )
              addingExtraForMailID = nil
            }
          } label: {
            Text("撤销待办并退回暂不处理")
              .font(.system(size: 11, weight: .heavy))
              .lineLimit(1)
              .foregroundStyle(P5.red)
              .padding(.horizontal, 10)
              .padding(.vertical, 6)
              .background(.white)
              .overlay(Rectangle().stroke(P5.red.opacity(0.65), lineWidth: 1.2))
          }
          .buttonStyle(.plain)
          .fixedSize()
          .help("同时从系统提醒事项中删除已关联的待办，确保邮件状态绝不分裂")

        case .ignored:
          Button("恢复到暂不处理") {
            mailStore.restoreMail(record.id)
            if activeState == .ignored {
              activeState = .deferred
            }
          }
          .buttonStyle(P5ButtonStyle(kind: .primary, compact: true))
          .fixedSize()
        }
      }
      .fixedSize()
    }
    .padding(.horizontal, 22)
    .padding(.vertical, 13)
    .background(P5.paper.opacity(0.92))
    .overlay(alignment: .bottom) {
      Rectangle().fill(P5.ink.opacity(0.18)).frame(height: 1)
    }
  }

  // MARK: - Pure Summary + Default-Today Reminder Card

  private func summaryAndTodoCard(for record: MailRecord) -> some View {
    let linkedPairs: [(todo: MailExtractedTodo, live: ReminderItem?)] = record.todos.compactMap { todo in
      guard let rid = todo.addedReminderID?.trimmingCharacters(in: .whitespacesAndNewlines),
            !rid.isEmpty else { return nil }
      return (todo, remindersStore.liveReminder(matchingIDOrExternalID: rid))
    }
    let writable = remindersStore.writableCalendars

    return P5WorkTapedCard(paddingAmount: 20, shadowColor: P5.red, tapeRotation: -3, borderWidth: 1.5) {
      VStack(alignment: .leading, spacing: 13) {
        HStack(spacing: 8) {
          statusTagView(for: record, linkedCount: linkedPairs.count)

          Text("Message-ID 已记录去重")
            .font(.system(size: 10, weight: .heavy))
            .foregroundStyle(P5.ink)
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(.white)
            .overlay(Rectangle().stroke(P5.ink, lineWidth: 1))

          Spacer()
        }

        VStack(alignment: .leading, spacing: 5) {
          Text("邮件内容摘要")
            .font(.system(size: 11.5, weight: .bold))
            .foregroundStyle(P5.secondary)
          Text(record.summary)
            .font(.system(size: 13.5, weight: .bold))
            .foregroundStyle(P5.ink)
            .lineSpacing(4)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        // Dark monospace message://%3C...%3E deep link bar
        HStack(spacing: 10) {
          Rectangle()
            .fill(P5.red)
            .frame(width: 3)
          Text(record.messageURLString)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(Color(white: 0.91))
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
          Spacer(minLength: 6)

          Button {
            P5Clipboard.copy(record.messageURLString)
          } label: {
            Text("复制链接")
              .font(.system(size: 10.5, weight: .heavy))
              .foregroundStyle(.white)
              .padding(.horizontal, 8)
              .padding(.vertical, 4)
              .background(Color(white: 0.22))
              .overlay(Rectangle().stroke(Color.white.opacity(0.25), lineWidth: 1))
          }
          .buttonStyle(.plain)
          .fixedSize()

          Button {
            mailStore.openOriginalMail(record)
          } label: {
            Text("打开原邮件")
              .font(.system(size: 10.5, weight: .heavy))
              .foregroundStyle(P5.ink)
              .padding(.horizontal, 8)
              .padding(.vertical, 4)
              .background(.white)
          }
          .buttonStyle(.plain)
          .fixedSize()
        }
        .frame(minHeight: 34)
        .padding(.trailing, 10)
        .background(Color(red: 0.078, green: 0.078, blue: 0.086))

        Divider()

        switch record.lifecycleState {
        case .deferred:
          MailDefaultTodayScheduleComposer(
            record: record,
            writableCalendars: writable,
            allCalendars: remindersStore.calendars,
            resolvedDefaultCalendarID: remindersStore.resolvedMailTargetCalendarID(
              explicit: record.todos.first?.targetCalendarID
            ),
            submitTitle: "＋ 添加到待办事项",
            onCommitDraftTodo: { mailID, updatedTodo in
              mailStore.updateTodo(mailID: mailID, todo: updatedTodo)
            },
            onSubmit: { draftTitle, draftDetail, priority, preset, customDate, customHasTime, customHour, customMinute, calID in
              Task {
                await submitNewTodoForMail(
                  record: record,
                  title: draftTitle,
                  detail: draftDetail,
                  priority: priority,
                  preset: preset,
                  customDate: customDate,
                  customHasTime: customHasTime,
                  customHour: customHour,
                  customMinute: customMinute,
                  targetCalendarID: calID
                )
              }
            }
          )

        case .added:
          VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
              Text("✓ 已关联的本机提醒事项")
                .font(.system(size: 12.5, weight: .black))
                .foregroundStyle(P5WorkPalette.green)
              Spacer()
              Button {
                if addingExtraForMailID == record.id {
                  addingExtraForMailID = nil
                } else {
                  addingExtraForMailID = record.id
                }
              } label: {
                Text(addingExtraForMailID == record.id ? "收起补录栏" : "＋ 再补一条待办")
                  .lineLimit(1)
              }
              .buttonStyle(P5ButtonStyle(kind: .secondary, compact: true))
              .fixedSize()
            }

            ForEach(Array(linkedPairs.enumerated()), id: \.element.todo.id) { _, pair in
              linkedReminderCard(todo: pair.todo, liveReminder: pair.live)
            }

            if addingExtraForMailID == record.id {
              MailDefaultTodayScheduleComposer(
                record: record,
                forceBlankExtraDraft: true,
                writableCalendars: writable,
                allCalendars: remindersStore.calendars,
                resolvedDefaultCalendarID: remindersStore.resolvedMailTargetCalendarID(explicit: nil),
                submitTitle: "＋ 确认追加待办",
                onCommitDraftTodo: { _, _ in },
                onSubmit: { draftTitle, draftDetail, priority, preset, customDate, customHasTime, customHour, customMinute, calID in
                  Task {
                    await appendAndSubmitExtraTodo(
                      record: record,
                      title: draftTitle,
                      detail: draftDetail,
                      priority: priority,
                      preset: preset,
                      customDate: customDate,
                      customHasTime: customHasTime,
                      customHour: customHour,
                      customMinute: customMinute,
                      targetCalendarID: calID
                    )
                    addingExtraForMailID = nil
                  }
                }
              )
            }
          }

        case .ignored:
          HStack(spacing: 12) {
            Text("该邮件当前处于「已忽略」状态，不会计入暂不处理，也不会在下次读取时重复调用模型。")
              .font(.system(size: 11.5))
              .foregroundStyle(P5.secondary)
            Spacer(minLength: 8)
            Button("恢复到暂不处理") {
              mailStore.restoreMail(record.id)
              if activeState == .ignored {
                activeState = .deferred
              }
            }
            .buttonStyle(P5ButtonStyle(kind: .secondary, compact: true))
            .fixedSize()

            let inferred = record.inferredDue()
            Button {
              Task {
                await mailStore.addMailToReminders(
                  mailID: record.id,
                  duePreset: nil,
                  remindersStore: remindersStore
                )
                if activeState == .ignored {
                  activeState = .added
                }
              }
            } label: {
              Text(
                inferred?.isMoreSpecificThanToday() == true
                  ? "＋ 直接添加到待办（\(inferred!.smartBadgeLabel())）"
                  : "＋ 直接添加到今日待办"
              )
              .font(.system(size: 11, weight: .heavy))
              .lineLimit(1)
              .foregroundStyle(.white)
              .padding(.horizontal, 10)
              .padding(.vertical, 6)
              .background(P5.red, in: P5Slant(slant: 0.035))
            }
            .buttonStyle(.plain)
            .fixedSize()
          }
          .padding(12)
          .background(P5.paper)
          .overlay(Rectangle().stroke(P5.ink.opacity(0.24), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        }
      }
    }
  }

  @ViewBuilder
  private func statusTagView(for record: MailRecord, linkedCount: Int) -> some View {
    switch record.lifecycleState {
    case .deferred:
      P5Badge(
        text: record.isVisibleInNotch ? "状态：暂不处理（同步在刘海展示）" : "状态：暂不处理",
        color: P5.red
      )
    case .added:
      P5Badge(
        text: "✓ 状态：已添加待办事项（关联 \(max(1, linkedCount)) 条提醒）",
        color: P5WorkPalette.green
      )
    case .ignored:
      P5Badge(text: "状态：已忽略", color: P5.grey)
    }
  }

  private func linkedReminderCard(todo: MailExtractedTodo, liveReminder: ReminderItem?) -> some View {
    let green = P5WorkPalette.green
    let isDone = liveReminder?.isCompleted ?? false
    let titleText = liveReminder?.title ?? todo.title
    let calTitle: String = {
      let cid = liveReminder?.calendarId ?? todo.targetCalendarID
      if let cid, let cal = remindersStore.calendar(for: cid) {
        return cal.title
      }
      return "邮件待办"
    }()
    let dueLabel: String = {
      if let liveReminder {
        if liveReminder.dueDate == nil { return "未设日期" }
        return liveReminder.friendlyDateTimeText()
      }
      return "今天"
    }()
    let tierLabel: String = {
      if isDone { return "✓ 已完成" }
      if let liveReminder, liveReminder.isDueToday() || liveReminder.isOverdue() {
        return "🔥 今日必做"
      }
      return "📋 待处理"
    }()

    return HStack(spacing: 10) {
      if let liveReminder {
        Button {
          Task { await remindersStore.toggleComplete(liveReminder.id) }
        } label: {
          ZStack {
            Circle()
              .stroke(green, lineWidth: 2)
              .frame(width: 18, height: 18)
            if isDone {
              Circle()
                .fill(green)
                .frame(width: 18, height: 18)
              Image(systemName: "checkmark")
                .font(.system(size: 10, weight: .black))
                .foregroundStyle(.white)
            }
          }
        }
        .buttonStyle(.plain)
        .help(isDone ? "取消完成" : "标记该提醒为已完成")
      }

      VStack(alignment: .leading, spacing: 3) {
        Text(titleText)
          .font(.system(size: 12.5, weight: .heavy))
          .strikethrough(isDone)
          .foregroundStyle(isDone ? P5.secondary : P5.ink)
          .lineLimit(1)

        HStack(spacing: 8) {
          Text(tierLabel)
            .font(.system(size: 10.5, weight: .black))
            .foregroundStyle(isDone ? green : P5.red)
          Text("📅 \(dueLabel)")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(P5.secondary)
          Text("列表：\(calTitle)")
            .font(.system(size: 10.5))
            .foregroundStyle(P5.secondary)
        }
      }

      Spacer(minLength: 8)

      if let targetID = liveReminder?.id ?? todo.addedReminderID,
         let onInspectReminder
      {
        Button("在待办事项中查看 ▶") {
          onInspectReminder(targetID)
        }
        .buttonStyle(P5ButtonStyle(kind: .primary, compact: true))
        .fixedSize()
      }
    }
    .padding(11)
    .background(P5WorkPalette.greenCardBg)
    .overlay(Rectangle().stroke(green, lineWidth: 1.4))
    .background(green.opacity(0.24).offset(x: 3, y: 3))
    .padding(.trailing, 3)
    .padding(.bottom, 3)
  }

  private func originalBodyCard(for record: MailRecord) -> some View {
    let trimmedBody = record.bodyText.trimmingCharacters(in: .whitespacesAndNewlines)
    let isOversized = trimmedBody.count > Self.bodyPreviewCharacterLimit
    let isExpanded = (expandedBodyMailID == record.id)
    let displayedBody: String = {
      if trimmedBody.isEmpty { return "（无正文内容）" }
      if isOversized && !isExpanded {
        return String(trimmedBody.prefix(Self.bodyPreviewCharacterLimit)) + "\n\n…（正文较长，已折叠后续内容）"
      }
      return record.bodyText
    }()

    return P5WorkTapedCard(paddingAmount: 20, shadowColor: P5.ink, tapeRotation: -3, borderWidth: 1.5) {
      VStack(alignment: .leading, spacing: 10) {
        HStack {
          Text("APPLE MAIL 原始邮件正文")
            .font(.system(size: 11.5, weight: .black))
            .foregroundStyle(P5.secondary)
          Spacer()
          Text("Message-ID: \(record.messageID)")
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(P5.grey)
            .lineLimit(1)
            .truncationMode(.middle)
        }
        Text(displayedBody)
          .font(.system(size: 12.5))
          .foregroundStyle(P5.ink)
          .lineSpacing(5)
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)

        if isOversized {
          HStack {
            Button(isExpanded ? "收起超长正文" : "展开完整原始正文（共 \(trimmedBody.count) 字）") {
              expandedBodyMailID = isExpanded ? nil : record.id
            }
            .buttonStyle(P5ButtonStyle(kind: .secondary, compact: true))
            Spacer()
          }
          .padding(.top, 4)
        }
      }
    }
  }

  // MARK: - Rich Context Menu (Shared Component)

  @ViewBuilder
  private func mailContextMenuItems(for record: MailRecord) -> some View {
    WorkMailActionMenuContent(
      record: record,
      inferredDue: record.lifecycleState == .added ? nil : record.inferredDue(),
      onAddTodo: { preset in
        Task {
          await mailStore.addMailToReminders(
            mailID: record.id,
            duePreset: preset,
            remindersStore: remindersStore
          )
        }
      },
      onDeferFromNotch: record.isVisibleInNotch
        ? { mailStore.deferMail(record.id) }
        : nil,
      onIgnore: { mailStore.ignoreMail(record.id) },
      onRestoreToDeferred: { mailStore.restoreMail(record.id) },
      onRevokeAndReturnToDeferred: {
        Task {
          await mailStore.revokeMailTodosAndReturnToDeferred(
            mailID: record.id,
            remindersStore: remindersStore
          )
        }
      },
      onOpenOriginalMail: { mailStore.openOriginalMail(record) }
    )
  }

  // MARK: - Submission & Helpers

  private func submitNewTodoForMail(
    record: MailRecord,
    title: String,
    detail: String,
    priority: String,
    preset: ReminderDuePreset?,
    customDate: Date?,
    customHasTime: Bool?,
    customHour: Int?,
    customMinute: Int?,
    targetCalendarID: String?
  ) async {
    let targetTodoID: String?
    if let firstUnadded = record.todos.first(where: { ($0.addedReminderID ?? "").isEmpty }) {
      var edited = firstUnadded
      edited.title = title
      edited.detail = detail
      edited.priority = priority
      edited.targetCalendarID = targetCalendarID
      mailStore.updateTodo(mailID: record.id, todo: edited)
      targetTodoID = edited.id
    } else if let created = mailStore.appendManualTodo(mailID: record.id, defaultCalendarID: targetCalendarID) {
      var edited = created
      edited.title = title
      edited.detail = detail
      edited.priority = priority
      edited.targetCalendarID = targetCalendarID
      mailStore.updateTodo(mailID: record.id, todo: edited)
      targetTodoID = edited.id
    } else {
      targetTodoID = nil
    }

    await mailStore.addMailToReminders(
      mailID: record.id,
      specificTodoID: targetTodoID,
      duePreset: preset,
      customDueDate: customDate,
      customHasTime: customHasTime,
      customHour: customHour,
      customMinute: customMinute,
      targetCalendarID: targetCalendarID,
      remindersStore: remindersStore
    )
  }

  private func appendAndSubmitExtraTodo(
    record: MailRecord,
    title: String,
    detail: String,
    priority: String,
    preset: ReminderDuePreset?,
    customDate: Date?,
    customHasTime: Bool?,
    customHour: Int?,
    customMinute: Int?,
    targetCalendarID: String?
  ) async {
    guard var extra = mailStore.appendManualTodo(mailID: record.id, defaultCalendarID: targetCalendarID) else {
      return
    }
    extra.title = title
    extra.detail = detail
    extra.priority = priority
    extra.targetCalendarID = targetCalendarID
    mailStore.updateTodo(mailID: record.id, todo: extra)

    await mailStore.addMailToReminders(
      mailID: record.id,
      specificTodoID: extra.id,
      duePreset: preset,
      customDueDate: customDate,
      customHasTime: customHasTime,
      customHour: customHour,
      customMinute: customMinute,
      targetCalendarID: targetCalendarID,
      remindersStore: remindersStore
    )
  }

  private func reconcileSelection(in precomputedVisible: [MailRecord]? = nil) {
    let visible = precomputedVisible ?? computeFilteredMails(from: statePool)
    if let current = mailStore.selectedMailID, visible.contains(where: { $0.id == current }) {
      return
    }
    mailStore.selectedMailID = visible.first?.id
  }

  static func lifecycleTitle(_ state: MailLifecycleState) -> String {
    state.displayName
  }

  static func statusBadgeLabel(for record: MailRecord) -> String {
    switch record.lifecycleState {
    case .deferred: return "暂不处理"
    case .added: return "已加待办"
    case .ignored: return "已忽略"
    }
  }

  static func formatShortMailTime(_ date: Date) -> String {
    WorkMailFormatting.formatShortMailTime(date)
  }

  static func formatFullMailTime(_ date: Date) -> String {
    WorkMailFormatting.formatFullMailTime(date)
  }
}

// MARK: - Left Pane Mail List Row (Pure Subject, No Category Badges)

private struct MailListRowView: View {
  let record: MailRecord
  let isSelected: Bool

  var body: some View {
    let baseSender = WorkMailFormatting.senderDisplay(for: record, includeEmailWhenNamed: false)
    let senderDisplay = record.isVisibleInNotch ? "\(baseSender) · 刘海新到" : baseSender
    let badgeText = MailTodoPage.statusBadgeLabel(for: record)
    let badgeColor: Color = {
      if isSelected { return .white }
      switch record.lifecycleState {
      case .deferred: return P5.red
      case .added: return P5WorkPalette.green
      case .ignored: return P5.grey
      }
    }()

    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 8) {
        GroupAvatar(name: baseSender, size: 28, selected: isSelected)
        Text(senderDisplay)
          .font(.system(size: 12.5, weight: .heavy))
          .lineLimit(1)
        Spacer(minLength: 4)
        Text(MailTodoPage.formatShortMailTime(record.receivedAt))
          .font(P5.numeral(10))
          .foregroundStyle(isSelected ? .white.opacity(0.84) : P5.secondary)
      }

      HStack(alignment: .bottom, spacing: 6) {
        Text(record.subject)
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(isSelected ? .white.opacity(0.92) : P5.secondary)
          .lineLimit(2)
          .lineSpacing(2)
          .padding(.leading, 36)

        Spacer(minLength: 4)

        Text(badgeText)
          .font(.system(size: 10, weight: .black))
          .italic()
          .foregroundStyle(isSelected ? P5.red : .white)
          .padding(.horizontal, 6)
          .padding(.vertical, 2)
          .background(badgeColor, in: P5Slant(slant: 0.08))
          .fixedSize()
      }
    }
    .padding(.horizontal, 11)
    .padding(.vertical, 10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .foregroundStyle(isSelected ? .white : P5.ink)
    .background {
      if isSelected {
        P5Slant(slant: 0.02)
          .fill(P5.red)
          .shadow(color: P5.ink, radius: 0, x: 3, y: 3)
      } else {
        Rectangle()
          .fill(Color.white.opacity(0.62))
      }
    }
    .contentShape(Rectangle())
  }
}
