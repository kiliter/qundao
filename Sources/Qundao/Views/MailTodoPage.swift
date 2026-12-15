import AppKit
import QundaoCore
import SwiftUI

struct MailTodoPage: View {
  @Bindable var mailStore: MailStore
  @Bindable var remindersStore: RemindersStore
  var onInspectReminder: ((String) -> Void)? = nil

  @State private var scanDays: Int = 7
  @State private var activeState: MailLifecycleState = .deferred
  @State private var accountFilter: String? = nil
  @State private var searchQuery: String = ""
  @State private var showingSettingsSheet: Bool = false
  @State private var addingExtraForMailID: String? = nil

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

  private var filteredMails: [MailRecord] {
    let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    return statePool.filter { record in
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

  private var selectedRecord: MailRecord? {
    let visible = filteredMails
    if let currentID = mailStore.selectedMailID,
       let matched = visible.first(where: { $0.id == currentID })
    {
      return matched
    }
    return visible.first
  }

  var body: some View {
    VStack(spacing: 0) {
      headerBar
      if let issue = mailStore.mailIssue {
        mailHazardBanner(issue)
      }
      if mailStore.isScanning {
        scanProgressStrip
      } else if let errorText = mailStore.lastError, !errorText.isEmpty {
        errorBannerStrip(errorText)
      }
      stateAndAccountScrollBar
      readerWorkspace
    }
    .background(P5.mainPaper)
    .onAppear {
      mailStore.reconcileWithReminders(remindersStore)
      reconcileSelection()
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
    .onChange(of: mailStore.records.map { "\($0.id):\($0.lifecycleState.rawValue)" }) { _, _ in
      reconcileSelection()
    }
    .onChange(of: remindersStore.reminders.count) { _, _ in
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

  // MARK: - Apple Mail Active Liveness Hazard Banner

  private func mailHazardBanner(_ issue: UpstreamIssue) -> some View {
    VStack(spacing: 0) {
      P5HazardStripe(stripeWidth: 7, gapWidth: 7)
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
        .background(P5.warn, in: P5Slant(slant: 0.05))
        .fixedSize(horizontal: true, vertical: false)

        Text(issue.reason)
          .font(.system(size: 11.5, weight: .semibold))
          .foregroundStyle(.white)
          .lineLimit(1)
          .truncationMode(.tail)

        Spacer(minLength: 8)

        Button {
          Task { await mailStore.launchMailAndReconnect() }
        } label: {
          Text(mailStore.isProbingMail ? "正在连接…" : "启动 Apple Mail")
            .font(.system(size: 11, weight: .black))
            .lineLimit(1)
            .foregroundStyle(P5.ink)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(P5.warn)
            .overlay(Rectangle().stroke(.black, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(mailStore.isProbingMail)

        Button {
          Task { await mailStore.probeMailNow() }
        } label: {
          Text("立即探活")
            .font(.system(size: 11, weight: .heavy))
            .lineLimit(1)
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color(white: 0.18))
            .overlay(Rectangle().stroke(Color.white.opacity(0.28), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(mailStore.isProbingMail)
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 8)
      .background(Color(red: 0.09, green: 0.082, blue: 0.055))
    }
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
    .background(Color(red: 1.0, green: 0.957, blue: 0.84))
    .overlay(alignment: .bottom) {
      Rectangle().fill(P5.ink.opacity(0.2)).frame(height: 1)
    }
  }

  // MARK: - Horizontally Scrollable 3-State + Account Bar (showsIndicators: true)

  private var stateAndAccountScrollBar: some View {
    let stateItems: [(MailLifecycleState, String, Int)] = [
      (.deferred, "暂不处理", mailStore.deferredMails.count),
      (.added, "已添加待办事项", mailStore.addedMails.count),
      (.ignored, "已忽略", mailStore.ignoredMails.count),
    ]
    let currentPool = statePool
    let accounts = discoveredAccounts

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
            let cnt = currentPool.reduce(into: 0) { sum, r in
              if r.accountName == acc { sum += 1 }
            }
            accountFilterPill(
              title: "✉️ \(acc)",
              count: cnt,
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
    .background(Color(red: 0.929, green: 0.918, blue: 0.886))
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

  // MARK: - 2-Pane Reader Workspace

  private var readerWorkspace: some View {
    let visible = filteredMails
    return HStack(spacing: 0) {
      leftMailListPane(visible: visible)
        .frame(width: 276)
        .background(Color(red: 0.918, green: 0.906, blue: 0.875))
        .overlay(alignment: .trailing) {
          Rectangle().fill(P5.ink.opacity(0.22)).frame(width: 1)
        }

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
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(P5ReadingBackground())
    }
  }

  private func leftMailListPane(visible: [MailRecord]) -> some View {
    VStack(spacing: 0) {
      SearchBox(placeholder: "搜索邮件主题、发件人或内容摘要…", text: $searchQuery)
        .padding(10)
        .background(Color(red: 0.965, green: 0.957, blue: 0.937))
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
        ScrollView {
          LazyVStack(spacing: 6) {
            ForEach(visible) { record in
              let isSelected = selectedRecord?.id == record.id
              Button {
                mailStore.selectedMailID = record.id
              } label: {
                MailListRowView(record: record, isSelected: isSelected)
              }
              .buttonStyle(.plain)
              .contextMenu {
                mailContextMenuItems(for: record)
              }
              .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
          }
          .padding(8)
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
    let senderMeta = formatSenderLine(record)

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
          // 已添加待办事项状态下严禁展示误导性的「忽略邮件」，改为提供原子撤销并退回暂不处理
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

    return VStack(alignment: .leading, spacing: 13) {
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
          Self.copyToPasteboard(record.messageURLString)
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
          calendars: remindersStore.calendars,
          resolvedDefaultCalendarID: remindersStore.resolvedMailTargetCalendarID(
            explicit: record.todos.first?.targetCalendarID
          ),
          submitTitle: "＋ 添加到待办事项",
          onCommitDraftTodo: { updatedTodo in
            if record.todos.contains(where: { $0.id == updatedTodo.id }) {
              mailStore.updateTodo(mailID: record.id, todo: updatedTodo)
            }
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
              .foregroundStyle(Color(red: 0.086, green: 0.475, blue: 0.259))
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
              calendars: remindersStore.calendars,
              resolvedDefaultCalendarID: remindersStore.resolvedMailTargetCalendarID(explicit: nil),
              submitTitle: "＋ 确认追加待办",
              onCommitDraftTodo: { _ in },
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
    .padding(20)
    .background(.white)
    .overlay(Rectangle().stroke(P5.ink, lineWidth: 1.5))
    .background(P5.red.offset(x: 5, y: 5))
    .overlay(alignment: .topLeading) {
      Rectangle()
        .fill(P5.ink)
        .frame(width: 36, height: 7)
        .rotationEffect(.degrees(-3))
        .offset(x: 20, y: -4)
        .accessibilityHidden(true)
    }
    .padding(.trailing, 5)
    .padding(.top, 4)
    .padding(.bottom, 5)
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
        color: Color(red: 0.086, green: 0.475, blue: 0.259)
      )
    case .ignored:
      P5Badge(text: "状态：已忽略", color: P5.grey)
    }
  }

  private func linkedReminderCard(todo: MailExtractedTodo, liveReminder: ReminderItem?) -> some View {
    let green = Color(red: 0.086, green: 0.475, blue: 0.259)
    let isDone = liveReminder?.isCompleted ?? false
    let titleText = liveReminder?.title ?? todo.title
    let calTitle: String = {
      let cid = liveReminder?.calendarId ?? todo.targetCalendarID
      if let cid, let cal = remindersStore.calendars.first(where: { $0.id == cid }) {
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
    .background(Color(red: 0.945, green: 0.98, blue: 0.957))
    .overlay(Rectangle().stroke(green, lineWidth: 1.4))
    .background(green.opacity(0.24).offset(x: 3, y: 3))
    .padding(.trailing, 3)
    .padding(.bottom, 3)
  }

  private func originalBodyCard(for record: MailRecord) -> some View {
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
      Text(record.bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "（无正文内容）" : record.bodyText)
        .font(.system(size: 12.5))
        .foregroundStyle(P5.ink)
        .lineSpacing(5)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(20)
    .background(.white)
    .overlay(Rectangle().stroke(P5.ink, lineWidth: 1.5))
    .background(P5.ink.offset(x: 5, y: 5))
    .overlay(alignment: .topLeading) {
      Rectangle()
        .fill(P5.ink)
        .frame(width: 36, height: 7)
        .rotationEffect(.degrees(-3))
        .offset(x: 20, y: -4)
        .accessibilityHidden(true)
    }
    .padding(.trailing, 5)
    .padding(.top, 4)
    .padding(.bottom, 5)
  }

  // MARK: - Rich Context Menu for Every Mail Row & Detail Card

  @ViewBuilder
  private func mailContextMenuItems(for record: MailRecord) -> some View {
    if record.lifecycleState != .added {
      let inferred = record.inferredDue()
      if let inferred, inferred.isMoreSpecificThanToday() {
        Button("＋ 添加到待办（\(inferred.smartBadgeLabel())）") {
          Task {
            await mailStore.addMailToReminders(
              mailID: record.id,
              duePreset: nil,
              remindersStore: remindersStore
            )
          }
        }
      } else {
        Button("＋ 添加到今日待办") {
          Task {
            await mailStore.addMailToReminders(
              mailID: record.id,
              duePreset: nil,
              remindersStore: remindersStore
            )
          }
        }
      }

      Menu("指定时间添加到待办") {
        Button("今天（当天）") {
          Task {
            await mailStore.addMailToReminders(
              mailID: record.id,
              duePreset: .today,
              remindersStore: remindersStore
            )
          }
        }
        Button("今天 18:00") {
          Task {
            await mailStore.addMailToReminders(
              mailID: record.id,
              duePreset: .today18,
              remindersStore: remindersStore
            )
          }
        }
        Button("明天 09:00") {
          Task {
            await mailStore.addMailToReminders(
              mailID: record.id,
              duePreset: .tomorrow09,
              remindersStore: remindersStore
            )
          }
        }
        Button("周五 18:00") {
          Task {
            await mailStore.addMailToReminders(
              mailID: record.id,
              duePreset: .friday18,
              remindersStore: remindersStore
            )
          }
        }
        Button("下周一 09:00") {
          Task {
            await mailStore.addMailToReminders(
              mailID: record.id,
              duePreset: .nextMonday09,
              remindersStore: remindersStore
            )
          }
        }
      }

      Divider()
    }

    switch record.lifecycleState {
    case .deferred:
      Button("设为已忽略") {
        mailStore.ignoreMail(record.id)
      }
    case .ignored:
      Button("恢复到暂不处理") {
        mailStore.restoreMail(record.id)
      }
    case .added:
      Button("撤销待办并退回暂不处理") {
        Task {
          await mailStore.revokeMailTodosAndReturnToDeferred(
            mailID: record.id,
            remindersStore: remindersStore
          )
        }
      }
    }

    Divider()

    Button("在 Apple Mail 中打开原邮件") {
      mailStore.openOriginalMail(record)
    }

    Button("复制 message:// 跳转链接") {
      Self.copyToPasteboard(record.messageURLString)
    }

    Button("复制邮件摘要") {
      Self.copyToPasteboard(record.summary)
    }

    Button("复制主题与发件人") {
      Self.copyToPasteboard("\(record.subject) — \(formatSenderLine(record))")
    }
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

  private func reconcileSelection() {
    let visible = filteredMails
    if let current = mailStore.selectedMailID, visible.contains(where: { $0.id == current }) {
      return
    }
    mailStore.selectedMailID = visible.first?.id
  }

  private func formatSenderLine(_ record: MailRecord) -> String {
    if !record.senderName.isEmpty && !record.senderEmail.isEmpty && record.senderName != record.senderEmail {
      return "\(record.senderName) <\(record.senderEmail)>"
    }
    return record.senderName.isEmpty ? record.senderEmail : record.senderName
  }

  private static func copyToPasteboard(_ text: String) {
    let pb = NSPasteboard.general
    pb.clearContents()
    pb.setString(text, forType: .string)
  }

  static func lifecycleTitle(_ state: MailLifecycleState) -> String {
    switch state {
    case .deferred: return "暂不处理"
    case .added: return "已添加待办事项"
    case .ignored: return "已忽略"
    }
  }

  static func statusBadgeLabel(for record: MailRecord) -> String {
    switch record.lifecycleState {
    case .deferred: return "暂不处理"
    case .added: return "已加待办"
    case .ignored: return "已忽略"
    }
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

// MARK: - Left Pane Mail List Row (Pure Subject, No Category Badges)

private struct MailListRowView: View {
  let record: MailRecord
  let isSelected: Bool

  var body: some View {
    let baseSender = record.senderName.isEmpty
      ? (record.senderEmail.isEmpty ? "未知发件人" : record.senderEmail)
      : record.senderName
    let senderDisplay = record.isVisibleInNotch ? "\(baseSender) · 刘海新到" : baseSender
    let badgeText = MailTodoPage.statusBadgeLabel(for: record)
    let badgeColor: Color = {
      if isSelected { return .white }
      switch record.lifecycleState {
      case .deferred: return P5.red
      case .added: return Color(red: 0.086, green: 0.475, blue: 0.259)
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

// MARK: - Default-Today Reminder Time & Draft Composer

private struct MailDefaultTodayScheduleComposer: View {
  let record: MailRecord
  var forceBlankExtraDraft: Bool = false
  let calendars: [ReminderCalendarItem]
  let resolvedDefaultCalendarID: String?
  let submitTitle: String
  let onCommitDraftTodo: (MailExtractedTodo) -> Void
  let onSubmit: (
    _ title: String,
    _ detail: String,
    _ priority: String,
    _ preset: ReminderDuePreset?,
    _ customDate: Date?,
    _ customHasTime: Bool?,
    _ customHour: Int?,
    _ customMinute: Int?,
    _ targetCalendarID: String?
  ) -> Void

  @State private var loadedRecordID: String = ""
  @State private var draftTodoID: String = ""
  @State private var draftTitle: String = ""
  @State private var draftDetail: String = ""
  @State private var priority: String = "medium"
  @State private var selectedPreset: ReminderDuePreset? = nil
  @State private var useCustomDateTime: Bool = false

  private var inferredDue: InferredReminderDue? {
    record.inferredDue(forTodoID: draftTodoID.isEmpty ? nil : draftTodoID)
  }

  private var hasSpecificInferredDue: Bool {
    inferredDue?.isMoreSpecificThanToday() == true
  }
  @State private var customDate: Date = Date()
  @State private var customIncludeTime: Bool = true
  @State private var customTimeDate: Date = {
    var comps = Calendar.current.dateComponents([.year, .month, .day], from: Date())
    comps.hour = 18
    comps.minute = 0
    return Calendar.current.date(from: comps) ?? Date()
  }()
  @State private var showingCustomPopover: Bool = false
  @State private var selectedCalendarID: String = ""

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 6) {
        Text(
          hasSpecificInferredDue
            ? "提醒时间（已自动推断）："
            : "提醒时间（默认今天）："
        )
          .font(.system(size: 11.5, weight: .black))
          .foregroundStyle(P5.ink)

        Spacer()

        Picker(
          "目标提醒列表",
          selection: Binding(
            get: {
              if !selectedCalendarID.isEmpty,
                 calendars.contains(where: { $0.id == selectedCalendarID })
              {
                return selectedCalendarID
              }
              return resolvedDefaultCalendarID ?? ""
            },
            set: { newVal in
              selectedCalendarID = newVal
              pushDraftChangeIfApplicable()
            }
          )
        ) {
          if calendars.isEmpty {
            Text("列表：邮件待办（自动创建）").tag("")
          } else {
            ForEach(calendars) { cal in
              Text("列表：\(cal.title)").tag(cal.id)
            }
          }
        }
        .labelsHidden()
        .frame(minWidth: 145, maxWidth: 200)
      }

      // Smart Inferred + Preset Chips + Custom Date/Time Popover Trigger
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 6) {
          if let inferred = inferredDue, inferred.isMoreSpecificThanToday() {
            let isSelected = !useCustomDateTime && selectedPreset == nil
            Button {
              useCustomDateTime = false
              selectedPreset = nil
            } label: {
              Text(inferred.smartBadgeLabel())
                .font(.system(size: 11, weight: .heavy))
                .lineLimit(1)
                .foregroundStyle(isSelected ? .white : P5.red)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background {
                  Rectangle()
                    .fill(isSelected ? P5.red : P5.paper)
                    .shadow(
                      color: isSelected ? P5.ink : .clear,
                      radius: 0,
                      x: 2,
                      y: 2
                    )
                  Rectangle()
                    .stroke(isSelected ? P5.ink : P5.red, lineWidth: 1.2)
                }
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("根据邮件内容自动推断的提醒时间")
          }

          ForEach(ReminderDuePreset.quickAddPresets) { preset in
            let isSelected = !useCustomDateTime && (
              hasSpecificInferredDue
                ? (selectedPreset == preset)
                : ((selectedPreset ?? .today) == preset)
            )
            let isTodayDefault = (preset == .today && !hasSpecificInferredDue)
            Button {
              useCustomDateTime = false
              selectedPreset = preset
            } label: {
              Text(preset.shortBadge)
                .font(.system(size: 11, weight: .heavy))
                .lineLimit(1)
                .foregroundStyle(isSelected ? .white : P5.ink)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background {
                  Rectangle()
                    .fill(isSelected ? (isTodayDefault ? P5.red : P5.ink) : P5.paper)
                    .shadow(
                      color: isSelected ? (isTodayDefault ? P5.ink : P5.red) : .clear,
                      radius: 0,
                      x: 2,
                      y: 2
                    )
                  Rectangle()
                    .stroke(isSelected ? P5.ink : P5.ink.opacity(0.28), lineWidth: 1.2)
                }
            }
            .buttonStyle(.plain)
            .fixedSize()
          }

          Button {
            showingCustomPopover = true
          } label: {
            Text(useCustomDateTime ? "📅 \(customSummaryLabel)" : "自定义日期时间…")
              .font(.system(size: 11, weight: .heavy))
              .lineLimit(1)
              .foregroundStyle(useCustomDateTime ? .white : P5.ink)
              .padding(.horizontal, 9)
              .padding(.vertical, 5)
              .background {
                Rectangle()
                  .fill(useCustomDateTime ? P5.ink : .white)
                  .shadow(color: useCustomDateTime ? P5.red : .clear, radius: 0, x: 2, y: 2)
                Rectangle()
                  .stroke(P5.ink.opacity(useCustomDateTime ? 1 : 0.28), lineWidth: 1.2)
              }
          }
          .buttonStyle(.plain)
          .fixedSize()
          .popover(isPresented: $showingCustomPopover, arrowEdge: .bottom) {
            customDateTimePopoverContent
          }
        }
        .padding(.bottom, 2)
      }

      // Editable Todo Title, Detail & Priority + Primary Add Button
      HStack(spacing: 8) {
        TextField("待办事项标题（回车或点击右侧添加）", text: $draftTitle)
          .textFieldStyle(.plain)
          .font(.system(size: 12.5, weight: .bold))
          .padding(.horizontal, 9)
          .padding(.vertical, 6)
          .background(.white)
          .overlay(Rectangle().stroke(P5.ink.opacity(0.32), lineWidth: 1.1))
          .onChange(of: draftTitle) { _, _ in
            pushDraftChangeIfApplicable()
          }
          .onSubmit {
            triggerSubmit()
          }

        Picker("优先级", selection: $priority) {
          Text("高优先 (!!!)").tag("high")
          Text("中优先 (!!)").tag("medium")
          Text("低优先 (!)").tag("low")
          Text("无优先级").tag("none")
        }
        .labelsHidden()
        .frame(width: 118)
        .onChange(of: priority) { _, _ in
          pushDraftChangeIfApplicable()
        }

        Button {
          triggerSubmit()
        } label: {
          Text(submitTitle)
            .font(.system(size: 11.5, weight: .black))
            .lineLimit(1)
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background {
              P5Slant(slant: 0.04)
                .fill(P5.red)
                .shadow(color: P5.ink, radius: 0, x: 2.5, y: 2.5)
              P5Slant(slant: 0.04)
                .stroke(P5.ink, lineWidth: 1.2)
            }
        }
        .buttonStyle(.plain)
        .fixedSize()
      }

      TextField("待办备注说明（自动附带邮件摘要与 message:// 原邮件直达链接）", text: $draftDetail)
        .textFieldStyle(.plain)
        .font(.system(size: 11.5))
        .foregroundStyle(P5.secondary)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(.white)
        .overlay(Rectangle().stroke(P5.ink.opacity(0.18), lineWidth: 1))
        .onChange(of: draftDetail) { _, _ in
          pushDraftChangeIfApplicable()
        }
    }
    .padding(12)
    .background(Color(red: 0.98, green: 0.976, blue: 0.961))
    .overlay(Rectangle().stroke(P5.ink, lineWidth: 1.4))
    .background(P5.ink.opacity(0.16).offset(x: 3, y: 3))
    .padding(.trailing, 3)
    .padding(.bottom, 3)
    .onAppear {
      syncFromRecordIfNeeded(force: true)
    }
    .onChange(of: record.id) { _, _ in
      syncFromRecordIfNeeded(force: true)
    }
  }

  private var customDateTimePopoverContent: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("自定义提醒日期与时刻")
        .font(.system(size: 12.5, weight: .black))
        .foregroundStyle(P5.ink)

      DatePicker("提醒日期", selection: $customDate, displayedComponents: .date)
        .datePickerStyle(.graphical)

      Toggle("指定具体时刻", isOn: $customIncludeTime)
        .font(.system(size: 12, weight: .bold))

      if customIncludeTime {
        DatePicker("提醒时刻", selection: $customTimeDate, displayedComponents: .hourAndMinute)
      }

      HStack {
        Button(hasSpecificInferredDue ? "恢复智能推断" : "恢复今天 [默认]") {
          useCustomDateTime = false
          selectedPreset = nil
          showingCustomPopover = false
        }
        .buttonStyle(P5ButtonStyle(kind: .secondary, compact: true))

        Spacer()

        Button("应用自定义时间") {
          useCustomDateTime = true
          showingCustomPopover = false
        }
        .buttonStyle(P5ButtonStyle(kind: .primary, compact: true))
      }
    }
    .padding(14)
    .frame(width: 290)
    .background(P5.paper)
  }

  private var customSummaryLabel: String {
    let dayText = customDate.formatted(.dateTime.month(.twoDigits).day(.twoDigits))
    if customIncludeTime {
      let hm = customTimeDate.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
      return "\(dayText) \(hm)"
    }
    return "\(dayText) 当天"
  }

  private func syncFromRecordIfNeeded(force: Bool) {
    guard force || loadedRecordID != record.id else { return }
    loadedRecordID = record.id
    selectedPreset = nil
    useCustomDateTime = false

    if !forceBlankExtraDraft,
       let seed = record.todos.first(where: { ($0.addedReminderID ?? "").isEmpty }) ?? record.todos.first
    {
      draftTodoID = seed.id
      draftTitle = seed.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? record.subject : seed.title
      draftDetail = seed.detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? record.summary : seed.detail
      priority = Self.normalizedPriority(seed.priority)
      selectedCalendarID = seed.targetCalendarID ?? resolvedDefaultCalendarID ?? ""
    } else {
      draftTodoID = ""
      draftTitle = record.subject
      draftDetail = record.summary
      priority = "medium"
      selectedCalendarID = resolvedDefaultCalendarID ?? ""
    }
  }

  private func pushDraftChangeIfApplicable() {
    guard !forceBlankExtraDraft, !draftTodoID.isEmpty else { return }
    guard let existing = record.todos.first(where: { $0.id == draftTodoID }),
          (existing.addedReminderID ?? "").isEmpty else { return }
    var updated = existing
    updated.title = draftTitle
    updated.detail = draftDetail
    updated.priority = priority
    updated.targetCalendarID = selectedCalendarID.isEmpty ? nil : selectedCalendarID
    onCommitDraftTodo(updated)
  }

  private func triggerSubmit() {
    let finalTitle = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? record.subject
      : draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    let finalDetail = draftDetail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? record.summary
      : draftDetail.trimmingCharacters(in: .whitespacesAndNewlines)
    let calID = selectedCalendarID.isEmpty ? resolvedDefaultCalendarID : selectedCalendarID

    if useCustomDateTime {
      let comps = Calendar.current.dateComponents([.hour, .minute], from: customTimeDate)
      onSubmit(
        finalTitle,
        finalDetail,
        priority,
        .today,
        customDate,
        customIncludeTime,
        comps.hour ?? 9,
        comps.minute ?? 0,
        calID
      )
    } else {
      onSubmit(
        finalTitle,
        finalDetail,
        priority,
        selectedPreset,
        nil,
        nil,
        nil,
        nil,
        calID
      )
    }
  }

  private static func normalizedPriority(_ raw: String) -> String {
    switch raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) {
    case "high": return "high"
    case "medium": return "medium"
    case "low": return "low"
    default: return "none"
    }
  }
}

// MARK: - Mail & Reminders Settings Sheet (Pure Summary, Active Probe, No Categories)

struct MailSettingsSheet: View {
  @Bindable var mailStore: MailStore
  @Bindable var remindersStore: RemindersStore
  @Environment(\.dismiss) private var dismiss

  @State private var promptDraft: String = ""
  @State private var promptLoaded: Bool = false
  @State private var saveNotice: String = ""

  private var knownAccounts: [String] {
    var seen = Set<String>()
    var list: [String] = []
    for name in mailStore.availableAccounts where !name.isEmpty && seen.insert(name).inserted {
      list.append(name)
    }
    for rec in mailStore.records where !rec.accountName.isEmpty && seen.insert(rec.accountName).inserted {
      list.append(rec.accountName)
    }
    for sel in mailStore.selectedAccounts.sorted() where !sel.isEmpty && seen.insert(sel).inserted {
      list.append(sel)
    }
    return list
  }

  private var effectiveSavedPrompt: String {
    let trimmed = mailStore.customSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? MailAnalyzerClient.defaultSystemPrompt : mailStore.customSystemPrompt
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        VStack(alignment: .leading, spacing: 4) {
          P5Ransom(text: "邮件与提醒", scale: 1.05)
          Text("配置 Apple Mail 主动探活与监听范围、默认今日待办目标列表、「今 / 待」监控列表及纯内容摘要提示词。")
            .font(.system(size: 11))
            .foregroundStyle(P5.secondary)
        }
        Spacer()
        Button("完成", systemImage: "checkmark") {
          dismiss()
        }
        .keyboardShortcut(.cancelAction)
        .buttonStyle(P5ButtonStyle(kind: .primary, compact: true))
      }
      .padding(.horizontal, 22)
      .padding(.vertical, 16)
      .background(P5.paper)

      Rectangle().fill(P5.ink).frame(height: 2)

      ScrollView {
        VStack(alignment: .leading, spacing: 18) {
          P5SettingsColumns(minimum: 320, spacing: 18) {
            appleMailSettingsCard
            remindersAndNotchTodoCard
          }
          promptEditorCard
        }
        .padding(22)
      }
    }
    .frame(minWidth: 740, idealWidth: 780, minHeight: 600, idealHeight: 650)
    .background(P5.mainPaper)
    .foregroundStyle(P5.ink)
    .tint(P5.red)
    .preferredColorScheme(.light)
    .onAppear {
      if !promptLoaded {
        promptDraft = effectiveSavedPrompt
        promptLoaded = true
      }
      Task { await mailStore.probeMailNow() }
    }
  }

  private var appleMailSettingsCard: some View {
    P5PaperCard {
      P5SectionTitle("Apple Mail 主动探活与读取范围")

      Text("通过 macOS Apple Events 增量读取 Mail.app 收件箱新邮件，支持本机进程主动探活；新邮件与近 N 天拉取按 Message-ID 全局去重。")
        .font(.caption)
        .foregroundStyle(P5.secondary)

      Toggle("开启 Apple Mail 后台监听与主动探活", isOn: $mailStore.realtimeEnabled)
        .font(.system(size: 12.5, weight: .bold))

      HStack(spacing: 8) {
        Text("Mail.app 探活状态")
          .font(.system(size: 12, weight: .semibold))
        Spacer()
        HStack(spacing: 6) {
          Circle()
            .fill(mailStore.mailIssue == nil && mailStore.isMailAppRunning ? P5.ok : P5.warn)
            .frame(width: 8, height: 8)
          Text(
            mailStore.mailIssue == nil && mailStore.isMailAppRunning
              ? "运行中 · 已授权"
              : (mailStore.mailIssue?.shortStatus ?? "未运行")
          )
          .font(.system(size: 11.5, weight: .bold))
        }
        if mailStore.mailIssue != nil || !mailStore.isMailAppRunning {
          Button("启动 Mail") {
            Task { await mailStore.launchMailAndReconnect() }
          }
          .buttonStyle(P5ButtonStyle(kind: .primary, compact: true))
          .disabled(mailStore.isProbingMail)
        }
        Button("立即探活") {
          Task { await mailStore.probeMailNow() }
        }
        .buttonStyle(P5ButtonStyle(kind: .secondary, compact: true))
        .disabled(mailStore.isProbingMail)
      }

      HStack {
        Text("后台增量轮询间隔")
          .font(.system(size: 12, weight: .semibold))
        Spacer()
        Picker("轮询间隔", selection: $mailStore.pollIntervalSeconds) {
          ForEach(pollIntervalOptions, id: \.self) { sec in
            Text("每 \(sec) 秒").tag(sec)
          }
        }
        .labelsHidden()
        .frame(width: 120)
      }

      Divider()

      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Text("监听邮箱账户过滤")
            .font(.system(size: 12, weight: .bold))
          Spacer()
          if !mailStore.selectedAccounts.isEmpty {
            Button("不限（监听全部）") {
              mailStore.selectedAccounts = []
            }
            .buttonStyle(P5ButtonStyle(kind: .quiet, compact: true))
          }
        }

        if knownAccounts.isEmpty {
          Text("当前默认监听全部收件箱账户（启动 Mail.app 后点击「立即探活」可按账户勾选过滤）。")
            .font(.caption)
            .foregroundStyle(P5.secondary)
        } else {
          Text(mailStore.selectedAccounts.isEmpty ? "当前未勾选特定账户：默认监听全部邮箱。" : "仅读取已勾选的邮箱账户收件箱：")
            .font(.caption)
            .foregroundStyle(P5.secondary)

          ForEach(knownAccounts, id: \.self) { account in
            Toggle(
              isOn: Binding(
                get: { mailStore.selectedAccounts.isEmpty || mailStore.selectedAccounts.contains(account) },
                set: { enabled in
                  if mailStore.selectedAccounts.isEmpty {
                    if !enabled {
                      mailStore.selectedAccounts = Set(knownAccounts.filter { $0 != account })
                    }
                  } else {
                    if enabled {
                      mailStore.selectedAccounts.insert(account)
                      if mailStore.selectedAccounts.count == knownAccounts.count {
                        mailStore.selectedAccounts = []
                      }
                    } else {
                      mailStore.selectedAccounts.remove(account)
                    }
                  }
                }
              )
            ) {
              Text(account)
                .font(.system(size: 12))
            }
          }
        }
      }
    }
  }

  private var pollIntervalOptions: [Int] {
    var base = [30, 45, 60, 120]
    if !base.contains(mailStore.pollIntervalSeconds) {
      base.append(mailStore.pollIntervalSeconds)
      base.sort()
    }
    return base
  }

  private var remindersAndNotchTodoCard: some View {
    P5PaperCard {
      P5SectionTitle("提醒事项 (EventKit) 与 [今 / 待]")

      Text("添加邮件待办默认提醒时间为「今天（当天）」，可配置默认目标列表及纳入刘海 [今 \(remindersStore.watchedTodayCount) | 待 \(remindersStore.watchedIncompleteCount)] 的多个列表。")
        .font(.caption)
        .foregroundStyle(P5.secondary)

      HStack {
        Text("邮件待办默认目标列表")
          .font(.system(size: 12, weight: .semibold))
        Spacer()
        Picker(
          "默认目标列表",
          selection: Binding(
            get: { remindersStore.preferredMailTargetCalendarID ?? "" },
            set: { newVal in
              remindersStore.preferredMailTargetCalendarID = newVal.isEmpty ? nil : newVal
            }
          )
        ) {
          Text("自动（优先「邮件待办」）").tag("")
          ForEach(remindersStore.calendars) { cal in
            Text("\(cal.title) (\(cal.sourceTitle))").tag(cal.id)
          }
        }
        .labelsHidden()
        .frame(maxWidth: 200)
      }

      Toggle("收起态刘海右翼显示 [今 / 待] 待办徽章", isOn: $remindersStore.showTodoInCompactNotch)
        .font(.system(size: 12.5, weight: .bold))

      Divider()

      VStack(alignment: .leading, spacing: 8) {
        Text("勾选纳入刘海与需要关注 [今 \(remindersStore.watchedTodayCount) | 待 \(remindersStore.watchedIncompleteCount)] 的提醒列表：")
          .font(.system(size: 12, weight: .bold))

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
                    .fill(Self.colorFromHex(cal.colorHex))
                    .frame(width: 8, height: 8)
                  Text(cal.title)
                    .font(.system(size: 12, weight: watched ? .bold : .regular))
                    .foregroundStyle(P5.ink)
                  Text("(\(cal.sourceTitle))")
                    .font(.system(size: 10.5))
                    .foregroundStyle(P5.secondary)
                  Spacer()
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
  }

  private var promptEditorCard: some View {
    P5PaperCard {
      HStack {
        P5SectionTitle("邮件纯内容摘要与待办提炼提示词")
        Spacer()
        Button("恢复默认") {
          promptDraft = MailAnalyzerClient.defaultSystemPrompt
          mailStore.customSystemPrompt = ""
          saveNotice = "已恢复默认邮件内容摘要提示词。"
        }
        .buttonStyle(P5ButtonStyle(kind: .secondary, compact: true))
        .disabled(
          promptDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            == MailAnalyzerClient.defaultSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            && mailStore.customSystemPrompt.isEmpty
        )
      }

      Text("复用「连接与模型」中的 OpenAI Responses 模型配置。LLM 仅提炼纯内容摘要与可执行待办草案（不做任何邮件类别划分），邮件正文始终作为不可信文本隔离处理。")
        .font(.caption)
        .foregroundStyle(P5.secondary)

      TextEditor(text: $promptDraft)
        .font(.system(size: 12))
        .scrollContentBackground(.hidden)
        .padding(8)
        .frame(minHeight: 130, maxHeight: 170)
        .background(.white)
        .overlay(Rectangle().stroke(P5.ink.opacity(0.32), lineWidth: 1))

      HStack(spacing: 12) {
        Button("保存") {
          let trimmed = promptDraft.trimmingCharacters(in: .whitespacesAndNewlines)
          let defaultTrimmed = MailAnalyzerClient.defaultSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
          if trimmed.isEmpty || trimmed == defaultTrimmed {
            mailStore.customSystemPrompt = ""
            promptDraft = MailAnalyzerClient.defaultSystemPrompt
            saveNotice = "已保存（使用内置默认提示词）。"
          } else {
            mailStore.customSystemPrompt = trimmed
            saveNotice = "邮件内容摘要系统提示词已保存。"
          }
        }
        .buttonStyle(P5ButtonStyle(kind: .primary))

        if !saveNotice.isEmpty {
          Text(saveNotice)
            .font(.caption)
            .foregroundStyle(P5.secondary)
        }
        Spacer()
      }
    }
  }

  private static func colorFromHex(_ rawHex: String) -> Color {
    var hex = rawHex.trimmingCharacters(in: .whitespacesAndNewlines)
    if hex.hasPrefix("#") { hex.removeFirst() }
    guard hex.count == 6, let val = UInt64(hex, radix: 16) else {
      return P5.red
    }
    let r = Double((val >> 16) & 0xFF) / 255.0
    let g = Double((val >> 8) & 0xFF) / 255.0
    let b = Double(val & 0xFF) / 255.0
    return Color(red: r, green: g, blue: b)
  }
}
