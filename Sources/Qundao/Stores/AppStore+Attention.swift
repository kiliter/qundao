import Foundation
import QundaoCore

extension AppStore {
  func attentionEntries(includeHistory: Bool = false) -> [AttentionEntry] {
    if includeHistory {
      return AttentionFeed.entries(attentions: allAttentions, digests: allDigests,
                                   account: preferences.accountID, includeHistory: true)
    }
    return pendingAttention.entries
  }

  /// 仅待阅记录（含合并标签与群分组）；单次 `AttentionFeed.threads` 组装，快照或账号变化后重新计算。
  var pendingAttentionWithTags: (entries: [AttentionEntry], tags: [String: [Attention]], threads: [AttentionThread]) {
    _ = digestsRevision; _ = attentionsRevision
    let account = preferences.accountID
    if let cache = attentionCache, cache.account == account {
      return (cache.entries, cache.tags, cache.threads)
    }
    let threads = AttentionFeed.threads(attentions: snapshot.attentions, digests: snapshot.digests, account: account)
    var entries: [AttentionEntry] = []
    var tags: [String: [Attention]] = [:]
    for thread in threads {
      entries.append(contentsOf: thread.entries)
      for (entryID, list) in thread.tags {
        tags[entryID] = list
      }
    }
    if entries.count > 1 {
      let keyed: [(entry: AttentionEntry, date: Date, id: String)] = entries.map { ($0, $0.date, $0.id) }
      entries = keyed.sorted { (lhs, rhs) -> Bool in
        lhs.date == rhs.date ? lhs.id < rhs.id : lhs.date > rhs.date
      }.map(\.entry)
    }
    attentionCache = (account, entries, tags, threads)
    return (entries, tags, threads)
  }

  /// 仅待阅记录；快照或账号变化后重新计算。
  var pendingAttention: (entries: [AttentionEntry], threads: [AttentionThread]) {
    let cached = pendingAttentionWithTags
    return (cached.entries, cached.threads)
  }

  func summaryThreads(onlyRelated: Bool) -> [SummaryThread] {
    _ = digestsRevision; _ = groupsRevision
    let account = preferences.accountID, synced = groupStatesSynced
    if let cache = summaryThreadCache[onlyRelated], cache.account == account, cache.synced == synced { return cache.threads }
    let threads = SummaryTimeline.threads(digests: snapshot.digests, groups: snapshot.groups, account: account,
                                          onlyRelated: onlyRelated)
    summaryThreadCache[onlyRelated] = (account, synced, threads)
    return threads
  }

  var pendingFocusCount: Int { pendingAttention.entries.count }
  /// 刘海与主导航「需要关注」汇总待阅数：微信待关注记录 + 刘海待决策新邮件 + 刘海待决策机能异常；不影响「一键已阅」仅作用于微信条目的本地语义。
  var totalNotchFocusCount: Int {
    pendingFocusCount + mailStore.notchMails.count + pulseAlertStore.notchAlerts.count
  }

  func captureFocusSelection(_ entries: [AttentionEntry]) -> ReadingSelection {
    ReadingSelection(entries: entries, attentions: allAttentions, account: preferences.accountID)
  }

  func readFocusSelection(_ selection: ReadingSelection) {
    guard selection.account == preferences.accountID else { return }
    setViewed(digestIDs: selection.digestIDs, attentionIDs: selection.attentionIDs)
  }

  func readFocusEntries(_ entries: [AttentionEntry]) {
    readFocusSelection(captureFocusSelection(entries))
  }

  /// 跳转到「待办事项」页并定位指定提醒事项。
  func inspectReminder(_ reminderIDOrExternalID: String) {
    let target = remindersStore.liveReminder(matchingIDOrExternalID: reminderIDOrExternalID)
    if let target {
      remindersStore.selectSidebar(.list(target.calendarId))
      remindersStore.selectedReminderId = target.id
    } else {
      remindersStore.selectSidebar(.smart(.all))
      remindersStore.selectedReminderId = reminderIDOrExternalID
    }
    remindersStore.inspectorOpen = true
    page = .reminders
  }

  // MARK: - 微信消息/摘要「加入备忘」与 qundao://wechat 深度链接

  struct WeChatMemoSeed: Equatable, Sendable {
    var recordID: String
    var accountID: String
    var groupID: String
    var groupName: String
    var preferredTitle: String?
    var summaryText: String
    var reason: String
    var evidenceLines: [String]
    var suggestedDueDateISO: String? = nil
    var suggestedDueTimeHHMM: String? = nil
    var referenceDate: Date = Date()

    var inferredDue: InferredReminderDue? {
      ReminderTimeInferrer.infer(
        dueDateISO: suggestedDueDateISO,
        dueTimeHHMM: suggestedDueTimeHHMM,
        fallbackTexts: [summaryText] + evidenceLines.reversed(),
        referenceDate: referenceDate
      )
    }

    static func evidenceLines(from messages: [Message], highlightedIDs: Set<String> = [], limit: Int = 5) -> [String] {
      EvidenceExcerptSelector.formatEvidenceLines(
        from: messages,
        highlightedIDs: highlightedIDs,
        maxBodyChars: 120,
        limit: limit
      )
    }
  }

  func memoSeed(for digest: Digest, tags: [Attention] = []) -> WeChatMemoSeed {
    let highlightIDs = Set(tags.map { $0.message.id })
    let refDate = digest.evidence.map(\.date).max() ?? digest.date
    let tagWithDue = tags.first { ($0.suggestedDueDateISO ?? "").isEmpty == false || ($0.suggestedDueTimeHHMM ?? "").isEmpty == false }
    return WeChatMemoSeed(
      recordID: digest.id.uuidString,
      accountID: digest.accountID,
      groupID: digest.groupID,
      groupName: digest.groupName,
      preferredTitle: nil,
      summaryText: digest.text,
      reason: digest.relevanceReason,
      evidenceLines: WeChatMemoSeed.evidenceLines(from: digest.evidence, highlightedIDs: highlightIDs),
      suggestedDueDateISO: digest.suggestedDueDateISO ?? tagWithDue?.suggestedDueDateISO,
      suggestedDueTimeHHMM: digest.suggestedDueTimeHHMM ?? tagWithDue?.suggestedDueTimeHHMM,
      referenceDate: refDate
    )
  }

  func memoSeed(for attention: Attention) -> WeChatMemoSeed {
    let sender = attention.message.sender.trimmingCharacters(in: .whitespacesAndNewlines)
    let rawText = attention.message.text.trimmingCharacters(in: .whitespacesAndNewlines)
    let summary: String
    if !rawText.isEmpty {
      summary = sender.isEmpty ? rawText : "\(sender)：\(rawText)"
    } else {
      summary = attention.title
    }
    return WeChatMemoSeed(
      recordID: attention.id,
      accountID: attention.message.accountID,
      groupID: attention.message.groupID,
      groupName: attention.groupName,
      preferredTitle: attention.title,
      summaryText: summary,
      reason: attention.reason,
      evidenceLines: WeChatMemoSeed.evidenceLines(from: [attention.message], highlightedIDs: [attention.message.id]),
      suggestedDueDateISO: attention.suggestedDueDateISO,
      suggestedDueTimeHHMM: attention.suggestedDueTimeHHMM,
      referenceDate: attention.message.date
    )
  }

  func memoSeed(for entry: AttentionEntry, tags: [Attention] = []) -> WeChatMemoSeed {
    switch entry {
    case .summary(let digest):
      return memoSeed(for: digest, tags: tags)
    case .response(let attention):
      return memoSeed(for: attention)
    }
  }

  /// 为单条微信聊天原文气泡构建「加入备忘」种子（支持在群聊原文弹窗与摘要会话记录中右键单条消息入备忘）。
  func memoSeed(forSingleMessage message: Message, groupName explicitGroupName: String? = nil) -> WeChatMemoSeed {
    let resolvedAccount = message.accountID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? preferences.accountID
      : message.accountID
    let trimmedGroup = explicitGroupName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let resolvedGroupName = trimmedGroup.isEmpty ? groupName(message.groupID) : trimmedGroup
    let sender = message.sender.trimmingCharacters(in: .whitespacesAndNewlines)
    let rawText = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
    let summary: String
    if !rawText.isEmpty {
      summary = sender.isEmpty ? rawText : "\(sender)：\(rawText)"
    } else {
      summary = sender.isEmpty ? "微信单条消息备忘" : "\(sender) 的消息"
    }
    let cleanRecordID = "\(resolvedAccount)|\(message.groupID)|\(message.id)"
    return WeChatMemoSeed(
      recordID: cleanRecordID,
      accountID: resolvedAccount,
      groupID: message.groupID,
      groupName: resolvedGroupName,
      preferredTitle: nil,
      summaryText: summary,
      reason: sender.isEmpty ? "微信单条消息备忘" : "来自 \(sender) 的单条微信消息",
      evidenceLines: WeChatMemoSeed.evidenceLines(from: [message], highlightedIDs: [message.id]),
      referenceDate: message.date
    )
  }

  /// 将微信群聊摘要或单条关注消息写入系统「提醒事项」备忘（未指定预设时自动推断提醒时间，无法推断则默认今天；纯本地/EventKit 操作，绝不改变微信未读状态）。
  @discardableResult
  func addWeChatMemo(
    _ seed: WeChatMemoSeed,
    duePreset: ReminderDuePreset? = nil,
    explicitDueDate: Date? = nil,
    explicitHasTime: Bool? = nil,
    explicitHour: Int? = nil,
    explicitMinute: Int? = nil,
    targetCalendarID: String? = nil
  ) async -> ReminderItem? {
    if remindersStore.authState == .notDetermined {
      await remindersStore.requestAccess()
    }
    guard remindersStore.authState.isAuthorized else {
      let msg = "未获得本机「提醒事项」权限，无法加入备忘；请在系统设置 → 隐私与安全性 → 提醒事项中开启权限。"
      self.error = msg
      remindersStore.errorBanner = msg
      return nil
    }

    let resolvedAccount = seed.accountID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? preferences.accountID
      : seed.accountID
    let inferred = seed.inferredDue

    do {
      let created = try await remindersStore.createReminderFromWeChat(
        recordID: seed.recordID,
        accountID: resolvedAccount,
        groupID: seed.groupID,
        groupName: seed.groupName,
        preferredTitle: seed.preferredTitle,
        summaryText: seed.summaryText,
        reason: seed.reason,
        evidenceLines: seed.evidenceLines,
        dueDateISO: inferred?.dueDateISO,
        dueTimeHHMM: inferred?.dueTimeHHMM,
        targetCalendarID: targetCalendarID,
        duePreset: explicitDueDate == nil ? duePreset : nil,
        explicitDueDate: explicitDueDate,
        explicitHasTime: explicitHasTime,
        explicitHour: explicitHour,
        explicitMinute: explicitMinute
      )
      if self.error?.contains("无法加入备忘") == true || self.error?.contains("加入备忘失败") == true {
        self.error = nil
      }
      log.write("信息", "微信内容已加入备忘", "群 \(EventLog.ref(seed.groupID))；记录 \(EventLog.ref(seed.recordID))")
      return created
    } catch {
      let msg = "加入备忘失败：\(error.localizedDescription)"
      self.error = msg
      return nil
    }
  }

  /// 处理外部或内部打开的 `qundao://` URL。
  @discardableResult
  func handleOpenURL(_ url: URL) -> Bool {
    if let pulseAlertID = PulseDeepLinkBuilder.parse(url.absoluteString) {
      openPulseDeepLink(alertID: pulseAlertID)
      return true
    }
    guard let parsed = WeChatDeepLinkBuilder.parse(url.absoluteString) else {
      return false
    }
    openWeChatDeepLink(accountID: parsed.accountID, groupID: parsed.groupID, recordID: parsed.recordID)
    return true
  }

  /// 在主窗口「需要关注 → 系统机能 · 异常监控」中定位对应机能异常记录。
  func openPulseDeepLink(alertID: String) {
    let trimmed = alertID.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty {
      pulseAlertStore.selectedAlertID = trimmed
    }
    attentionGroupID = Self.pinnedPulseFocusThreadID
    page = .attention
    AppDelegate.shared?.showMain()
    NotchController.shared?.collapse()
  }

  /// 按当前账号隔离规则在主窗口定位微信备忘关联的群聊/记录。
  func openWeChatDeepLink(accountID: String, groupID: String, recordID: String) {
    let currentAccount = preferences.accountID.trimmingCharacters(in: .whitespacesAndNewlines)
    let targetAccount = accountID.trimmingCharacters(in: .whitespacesAndNewlines)
    let targetGroup = groupID.trimmingCharacters(in: .whitespacesAndNewlines)
    let targetRecord = recordID.trimmingCharacters(in: .whitespacesAndNewlines)

    guard !currentAccount.isEmpty else {
      self.error = "当前尚未连接或选择微信账号，无法定位该微信备忘记录"
      AppDelegate.shared?.showMain()
      NotchController.shared?.collapse()
      return
    }

    if !targetAccount.isEmpty && targetAccount != currentAccount {
      self.error = "该备忘关联其他微信账号，已按账号隔离规则阻止跨账号打开原文"
      AppDelegate.shared?.showMain()
      NotchController.shared?.collapse()
      return
    }

    if self.error?.contains("微信备忘") == true || self.error?.contains("阻止跨账号打开原文") == true {
      self.error = nil
    }

    if !targetGroup.isEmpty && pendingAttention.threads.contains(where: { $0.id == targetGroup }) {
      attentionGroupID = targetGroup
      page = .attention
    } else if !targetGroup.isEmpty && digests.contains(where: { $0.groupID == targetGroup }) {
      summaryGroupID = targetGroup
      page = .summary
    } else if let matchedAttention = allAttentions.first(where: {
      $0.message.accountID == currentAccount && ($0.id == targetRecord || (!targetGroup.isEmpty && $0.message.groupID == targetGroup))
    }) {
      detail = matchedAttention
      page = .attention
    } else if !targetGroup.isEmpty {
      summaryGroupID = targetGroup
      page = .summary
    } else {
      page = .attention
    }

    AppDelegate.shared?.showMain()
    NotchController.shared?.collapse()
  }
}
