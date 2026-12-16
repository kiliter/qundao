import Foundation
import QundaoCore

extension RemindersStore {
  // MARK: - Mail-to-Reminder Bridge API

  func resolvedMailTargetCalendarID(explicit: String? = nil) -> String? {
    let writablePool = writableCalendars
    if let explicit = explicit?.trimmingCharacters(in: .whitespacesAndNewlines),
       !explicit.isEmpty,
       writablePool.contains(where: { $0.id == explicit }) {
      return explicit
    }
    if let pref = preferredMailTargetCalendarID,
       !pref.isEmpty,
       writablePool.contains(where: { $0.id == pref }) {
      return pref
    }
    if let mailCal = writablePool.first(where: { $0.title == "邮件待办" })
      ?? calendars.first(where: { $0.title == "邮件待办" && $0.allowsModifications }) {
      return mailCal.id
    }
    if let defaultCal = writablePool.first(where: \.isDefault) {
      return defaultCal.id
    }
    if let firstWritable = writablePool.first {
      return firstWritable.id
    }
    // 极端兜底：仅当没有任何可写列表时回退只读列表以给出明确后端报错
    if let explicit = explicit?.trimmingCharacters(in: .whitespacesAndNewlines),
       !explicit.isEmpty,
       calendars.contains(where: { $0.id == explicit }) {
      return explicit
    }
    return calendars.first(where: \.isDefault)?.id ?? calendars.first?.id
  }

  func ensureMailTargetCalendar(explicit: String? = nil) async throws -> String {
    if !hasLoadedRemindersAtLeastOnce && backend.authorizationStatus().isAuthorized {
      await refreshInternal(includeCompleted: hasFullLoadSucceeded, showToast: false)
    }
    if let resolved = resolvedMailTargetCalendarID(explicit: explicit) {
      return resolved
    }

    let created = try await withSelfWriteSuppression {
      try await backend.createCalendar(
        title: "邮件待办",
        colorHex: "#E60012",
        sourceIdentifier: nil
      )
    }
    performBatchUpdate {
      if !calendars.contains(where: { $0.id == created.id }) {
        calendars.append(created)
      }
      watchedCalendarIDs.insert(created.id)
    }
    return created.id
  }

  func createReminderFromMail(
    title: String,
    summaryDetail: String,
    senderDisplay: String,
    originalSubject: String,
    messageURLString: String,
    dueDateISO: String? = nil,
    dueTimeHHMM: String? = nil,
    priorityString: String = "medium",
    targetCalendarID: String? = nil,
    duePreset: ReminderDuePreset? = nil,
    explicitDueDate: Date? = nil,
    explicitHasTime: Bool? = nil,
    explicitHour: Int? = nil,
    explicitMinute: Int? = nil
  ) async throws -> ReminderItem {
    let resolvedCalendarID = try await ensureMailTargetCalendar(explicit: targetCalendarID)
    let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let finalTitle = trimmedTitle.isEmpty
      ? (originalSubject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "邮件待办事项" : originalSubject)
      : trimmedTitle

    let trimmedURL = messageURLString.trimmingCharacters(in: .whitespacesAndNewlines)
    var noteLines: [String] = [
      "【邮件待办总结】\(summaryDetail.trimmingCharacters(in: .whitespacesAndNewlines))",
      "发件人：\(senderDisplay.trimmingCharacters(in: .whitespacesAndNewlines))",
      "原主题：\(originalSubject.trimmingCharacters(in: .whitespacesAndNewlines))",
    ]
    if !trimmedURL.isEmpty {
      noteLines.append("原邮件：\(trimmedURL)")
    }
    let notes = noteLines.joined(separator: "\n")

    let schedule = resolveBridgeSchedule(
      dueDateISO: dueDateISO,
      dueTimeHHMM: dueTimeHHMM,
      duePreset: duePreset,
      explicitDueDate: explicitDueDate,
      explicitHasTime: explicitHasTime,
      explicitHour: explicitHour,
      explicitMinute: explicitMinute
    )

    let priority = ReminderPriority(mailPriorityString: priorityString)
    let earlyReminder: EarlyReminderOption = (priority == .high || schedule.hasTime) ? .m15 : .none

    let draft = ReminderDraft(
      calendarId: resolvedCalendarID,
      title: finalTitle,
      notes: notes,
      urlString: trimmedURL,
      dueDate: schedule.dueDate,
      hasTime: schedule.hasTime,
      dueTimeHour: schedule.hour,
      dueTimeMinute: schedule.minute,
      isUrgent: false,
      recurrence: .none,
      earlyReminder: earlyReminder,
      priority: priority
    )

    let created = try await withSelfWriteSuppression {
      try await backend.createReminder(draft)
    }

    if let existingIdx = indexForReminder(id: created.id) {
      applyReminderPatch(created, at: existingIdx)
    } else {
      reminders.insert(created, at: 0)
    }
    selectedReminderId = created.id
    pushUndoAction(.deleteCreated(id: created.id))
    showHud("已添加到提醒事项", tag: "EventKit", canUndo: true)
    return created
  }

  /// 纯 $O(1)$ 查找存活提醒（同时支持 EventKit `id` 与 `externalId` 索引，不再退化为全表遍历）。
  func liveReminder(matchingIDOrExternalID key: String?) -> ReminderItem? {
    guard let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines),
          !trimmed.isEmpty else {
      return nil
    }
    if let direct = cachedReminderById[trimmed] {
      return direct
    }
    return cachedReminderByExternalId[trimmed]
  }

  /// 按标准化邮件 `Message-ID` $O(1)$ 查找当前存活的关联提醒事项（用于撤销删除或外部创建后的三态自动反向认领）。
  func liveMailReminder(forMessageID normalizedMessageID: String) -> ReminderItem? {
    guard !normalizedMessageID.isEmpty else { return nil }
    // 访问 reconciliationRevision 使观察方只登记对账版本号，无需订阅整张 reminders 数组。
    _ = reconciliationRevision
    return cachedMailReminderByMessageID[normalizedMessageID]
  }

  /// 按机能异常 `alertID` $O(1)$ 查找当前存活的关联提醒事项（用于撤销删除或外部恢复后的三态自动反向认领）。
  func livePulseReminder(forAlertID alertID: String) -> ReminderItem? {
    let trimmed = alertID.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    _ = reconciliationRevision
    return cachedPulseReminderByAlertID[trimmed]
  }

  /// 将后台机能异常关注记录写入系统「提醒事项」（默认截止在今天当天，并双写 `qundao://pulse?alert=...` 深度链接）。
  func createReminderFromPulseAlert(
    alertID: String,
    title: String,
    alertTitle: String,
    summaryDetail: String,
    triggerLines: [String],
    offenderLines: [String],
    detectedAt: Date,
    priority: ReminderPriority = .high,
    targetCalendarID: String? = nil,
    duePreset: ReminderDuePreset? = nil,
    explicitDueDate: Date? = nil,
    explicitHasTime: Bool? = nil,
    explicitHour: Int? = nil,
    explicitMinute: Int? = nil
  ) async throws -> ReminderItem {
    let resolvedCalendarID = try await ensureMailTargetCalendar(explicit: targetCalendarID)
    let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let fallbackAlertTitle = alertTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    let finalTitle = trimmedTitle.isEmpty
      ? (fallbackAlertTitle.isEmpty ? "【机能异常】排查系统资源异常" : "【机能异常】\(fallbackAlertTitle)")
      : trimmedTitle

    let deepLink = PulseDeepLinkBuilder.buildURLString(alertID: alertID)
    let timeText = detectedAt.formatted(
      .dateTime.year().month(.twoDigits).day(.twoDigits).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits)
    )
    var noteLines: [String] = [
      "【机能异常摘要】\(summaryDetail.trimmingCharacters(in: .whitespacesAndNewlines))",
      "检测时间：\(timeText)",
    ]
    if !triggerLines.isEmpty {
      noteLines.append("触发指标：")
      for line in triggerLines {
        noteLines.append("- \(line)")
      }
    }
    if !offenderLines.isEmpty {
      noteLines.append("高占用进程：\(offenderLines.joined(separator: "、"))")
    }
    noteLines.append("定位记录：\(deepLink)")
    let notes = noteLines.joined(separator: "\n")

    let schedule = resolveBridgeSchedule(
      dueDateISO: nil,
      dueTimeHHMM: nil,
      duePreset: duePreset,
      explicitDueDate: explicitDueDate,
      explicitHasTime: explicitHasTime,
      explicitHour: explicitHour,
      explicitMinute: explicitMinute
    )

    let earlyReminder: EarlyReminderOption = (priority == .high && schedule.hasTime) ? .m15 : (schedule.hasTime ? .m15 : .none)
    let draft = ReminderDraft(
      calendarId: resolvedCalendarID,
      title: finalTitle,
      notes: notes,
      urlString: deepLink,
      dueDate: schedule.dueDate,
      hasTime: schedule.hasTime,
      dueTimeHour: schedule.hour,
      dueTimeMinute: schedule.minute,
      isUrgent: false,
      recurrence: .none,
      earlyReminder: earlyReminder,
      priority: priority
    )

    let created = try await withSelfWriteSuppression {
      try await backend.createReminder(draft)
    }

    if let existingIdx = indexForReminder(id: created.id) {
      applyReminderPatch(created, at: existingIdx)
    } else {
      reminders.insert(created, at: 0)
    }
    selectedReminderId = created.id
    pushUndoAction(.deleteCreated(id: created.id))
    showHud("已将机能异常加入提醒事项", tag: "EventKit", canUndo: true)
    return created
  }

  /// 判断某个提醒 `id` 或 `externalId` 是否已在当前会话被显式删除（支持在仅加载未完成事项时精准裁剪已删邮件关联）。
  func wasExplicitlyDeleted(_ key: String) -> Bool {
    explicitlyDeletedReminderKeys.contains(key)
  }

  func deleteReminderIfPresent(matchingIDOrExternalID key: String?) async {
    guard let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines),
          !trimmed.isEmpty else {
      return
    }
    if liveReminder(matchingIDOrExternalID: trimmed) == nil,
       hasIncompleteLoadSucceeded && !hasFullLoadSucceeded && authState.isAuthorized {
      await ensureFullLoadedIfAuthorized()
    }
    if let target = liveReminder(matchingIDOrExternalID: trimmed) {
      await deleteReminder(target.id)
    }
  }

  func resolveBridgeSchedule(
    dueDateISO: String?,
    dueTimeHHMM: String?,
    duePreset: ReminderDuePreset?,
    explicitDueDate: Date?,
    explicitHasTime: Bool?,
    explicitHour: Int?,
    explicitMinute: Int?
  ) -> (dueDate: Date?, hasTime: Bool, hour: Int, minute: Int) {
    let cal = ReminderItem.gregorianCalendar
    let now = nowProvider()

    if let explicitDueDate {
      let hasTime = explicitHasTime ?? (explicitHour != nil)
      return (
        dueDate: cal.startOfDay(for: explicitDueDate),
        hasTime: hasTime,
        hour: explicitHour ?? 9,
        minute: explicitMinute ?? 0
      )
    }

    if let duePreset {
      return duePreset.resolve(now: now, calendar: cal)
    }

    let isoDate = FastTimeParser.parseISODate(dueDateISO, calendar: cal)
    let parsedTime = dueTimeHHMM.flatMap { FastTimeParser.parse($0) }

    if let isoDate {
      return (
        dueDate: isoDate,
        hasTime: parsedTime != nil,
        hour: parsedTime?.hour ?? 9,
        minute: parsedTime?.minute ?? 0
      )
    }

    if let parsedTime {
      return (
        dueDate: cal.startOfDay(for: now),
        hasTime: true,
        hour: parsedTime.hour,
        minute: parsedTime.minute
      )
    }

    return ReminderDuePreset.today.resolve(now: now, calendar: cal)
  }

  // MARK: - WeChat-to-Reminder ("加入备忘") Bridge API

  func isAddingWeChatMemo(_ recordID: String) -> Bool {
    guard !recordID.isEmpty else { return false }
    let trimmed = recordID.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    return inFlightWeChatRecordIDs.contains(trimmed)
  }

  /// 纯 $O(1)$ 字典查找微信记录关联的存活提醒事项（彻底消除未命中时的 `reminders` 全表遍历与 `URLComponents` 解析风暴）。
  func linkedReminder(forWeChatRecordID recordID: String) -> ReminderItem? {
    guard !recordID.isEmpty else { return nil }
    let trimmed = recordID.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
          let mappedID = wechatReminderIDByRecordID[trimmed] else {
      return nil
    }
    return cachedReminderById[mappedID] ?? cachedReminderByExternalId[mappedID]
  }

  func createReminderFromWeChat(
    recordID: String,
    accountID: String,
    groupID: String,
    groupName: String,
    preferredTitle: String?,
    summaryText: String,
    reason: String,
    evidenceLines: [String],
    dueDateISO: String? = nil,
    dueTimeHHMM: String? = nil,
    targetCalendarID: String? = nil,
    duePreset: ReminderDuePreset? = nil,
    explicitDueDate: Date? = nil,
    explicitHasTime: Bool? = nil,
    explicitHour: Int? = nil,
    explicitMinute: Int? = nil
  ) async throws -> ReminderItem {
    let trimmedRecordID = recordID.trimmingCharacters(in: .whitespacesAndNewlines)

    if !trimmedRecordID.isEmpty, let existing = linkedReminder(forWeChatRecordID: trimmedRecordID) {
      return existing
    }

    if !trimmedRecordID.isEmpty, inFlightWeChatRecordIDs.contains(trimmedRecordID) {
      return try await withCheckedThrowingContinuation { continuation in
        wechatCreationWaiters[trimmedRecordID, default: []].append(continuation)
      }
    }

    if !trimmedRecordID.isEmpty {
      inFlightWeChatRecordIDs.insert(trimmedRecordID)
    }

    do {
      if !hasLoadedRemindersAtLeastOnce && backend.authorizationStatus().isAuthorized {
        await refreshInternal(includeCompleted: hasFullLoadSucceeded, showToast: false)
        if !trimmedRecordID.isEmpty, let existingAfterLoad = linkedReminder(forWeChatRecordID: trimmedRecordID) {
          finishInFlightWeChatCreation(recordID: trimmedRecordID, result: .success(existingAfterLoad))
          return existingAfterLoad
        }
      }

      let resolvedCalendarID = try await ensureMailTargetCalendar(explicit: targetCalendarID)
      let cleanGroup = Self.normalizedGroupName(groupName)
      let finalTitle = Self.deriveWeChatMemoTitle(
        groupName: cleanGroup,
        preferredTitle: preferredTitle,
        summaryText: summaryText
      )

      let cleanRecordForURL = trimmedRecordID.isEmpty ? UUID().uuidString : trimmedRecordID
      let cleanGroupID = groupID.trimmingCharacters(in: .whitespacesAndNewlines)
      let resolvedGroupIDForURL = cleanGroupID.isEmpty ? cleanGroup : cleanGroupID
      let deepLinkURL = WeChatDeepLinkBuilder.buildURLString(
        accountID: accountID,
        groupID: resolvedGroupIDForURL,
        recordID: cleanRecordForURL
      )

      let notes = Self.buildWeChatMemoNotes(
        groupName: cleanGroup,
        summaryText: summaryText,
        reason: reason,
        evidenceLines: evidenceLines,
        deepLinkURL: deepLinkURL
      )

      let schedule = resolveBridgeSchedule(
        dueDateISO: dueDateISO,
        dueTimeHHMM: dueTimeHHMM,
        duePreset: duePreset,
        explicitDueDate: explicitDueDate,
        explicitHasTime: explicitHasTime,
        explicitHour: explicitHour,
        explicitMinute: explicitMinute
      )

      let draft = ReminderDraft(
        calendarId: resolvedCalendarID,
        title: finalTitle,
        notes: notes,
        urlString: deepLinkURL,
        dueDate: schedule.dueDate,
        hasTime: schedule.hasTime,
        dueTimeHour: schedule.hour,
        dueTimeMinute: schedule.minute,
        isUrgent: false,
        recurrence: .none,
        earlyReminder: schedule.hasTime ? .m15 : .none,
        priority: .medium
      )

      let created = try await withSelfWriteSuppression {
        try await backend.createReminder(draft)
      }

      if let existingIdx = indexForReminder(id: created.id) {
        applyReminderPatch(created, at: existingIdx)
      } else {
        reminders.insert(created, at: 0)
      }
      if !trimmedRecordID.isEmpty {
        wechatReminderIDByRecordID[trimmedRecordID] = created.id
      }
      selectedReminderId = created.id
      pushUndoAction(.deleteCreated(id: created.id))
      showHud("已加入备忘提醒", tag: "EventKit", canUndo: true)

      finishInFlightWeChatCreation(recordID: trimmedRecordID, result: .success(created))
      return created
    } catch {
      finishInFlightWeChatCreation(recordID: trimmedRecordID, result: .failure(error))
      throw error
    }
  }

  private func finishInFlightWeChatCreation(recordID: String, result: Result<ReminderItem, Error>) {
    guard !recordID.isEmpty else { return }
    inFlightWeChatRecordIDs.remove(recordID)
    let waiters = wechatCreationWaiters.removeValue(forKey: recordID) ?? []
    for waiter in waiters {
      waiter.resume(with: result)
    }
  }

  func reconcileWeChatLinks(with remMap: [String: ReminderItem], pruneMissing: Bool) {
    var updated = wechatReminderIDByRecordID
    if pruneMissing {
      updated = updated.filter { remMap[$0.value] != nil }
    }
    for item in remMap.values {
      if let parsed = WeChatDeepLinkBuilder.parse(item.urlString), !parsed.recordID.isEmpty {
        if updated[parsed.recordID] == nil || remMap[updated[parsed.recordID] ?? ""] == nil {
          updated[parsed.recordID] = item.id
        }
      }
    }
    if updated != wechatReminderIDByRecordID {
      wechatReminderIDByRecordID = updated
    }
  }

  func pruneWeChatLinks(deletedReminderIDs: Set<String>) {
    guard !deletedReminderIDs.isEmpty, !wechatReminderIDByRecordID.isEmpty else { return }
    let filtered = wechatReminderIDByRecordID.filter { !deletedReminderIDs.contains($0.value) }
    if filtered != wechatReminderIDByRecordID {
      wechatReminderIDByRecordID = filtered
    }
  }

  private static func normalizedGroupName(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? "微信群" : trimmed
  }

  private static func deriveWeChatMemoTitle(
    groupName: String,
    preferredTitle: String?,
    summaryText: String
  ) -> String {
    let prefix = "【\(groupName)】"
    if let preferred = preferredTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
       !preferred.isEmpty {
      if preferred.hasPrefix(prefix) {
        return preferred
      }
      return "\(prefix)\(preferred)"
    }

    let collapsed = summaryText
      .replacingOccurrences(of: "\r\n", with: "\n")
      .components(separatedBy: .whitespacesAndNewlines)
      .filter { !$0.isEmpty }
      .joined(separator: " ")
      .trimmingCharacters(in: CharacterSet(charactersIn: "•-*· \t"))

    let terminators = CharacterSet(charactersIn: "。！？；\n!?;")
    let firstClause = collapsed
      .components(separatedBy: terminators)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .first(where: { !$0.isEmpty }) ?? ""

    let coreText: String
    if firstClause.isEmpty {
      coreText = "待跟进工作事项"
    } else if firstClause.count > 42 {
      coreText = String(firstClause.prefix(42)) + "…"
    } else {
      coreText = firstClause
    }

    if coreText.hasPrefix(prefix) {
      return coreText
    }
    return "\(prefix)\(coreText)"
  }

  private static func buildWeChatMemoNotes(
    groupName: String,
    summaryText: String,
    reason: String,
    evidenceLines: [String],
    deepLinkURL: String
  ) -> String {
    let cleanSummary = summaryText.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
    let formattedEvidence: [String] = evidenceLines
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .prefix(5)
      .map { line in
        if line.hasPrefix("•") {
          return line
        }
        return "• \(line)"
      }

    var sections: [String] = [
      "【微信工作备忘】\(cleanSummary)",
      "来源群聊：\(groupName)",
    ]
    if !cleanReason.isEmpty {
      sections.append("相关依据：\(cleanReason)")
    }
    if !formattedEvidence.isEmpty {
      sections.append("关键原文：\n" + formattedEvidence.joined(separator: "\n"))
    }
    sections.append("群岛定位：\(deepLinkURL)")
    return sections.joined(separator: "\n")
  }
}
