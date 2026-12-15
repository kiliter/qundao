import Foundation
import QundaoCore

extension AppStore {
  // MARK: - Alpha 会话状态同步与本机上游探活

  /// 只读同步 Alpha 会话状态，不读取消息，也不触发摘要；暂停监听时仍可调用。
  func refreshGroupStates() async {
    guard configured else { return }
    ensureGroupStateRefresh(skipImmediateIfCallerRefreshing: true)
    do { _ = try await loadGroupStates(account: preferences.accountID) }
    catch { /* 状态协调器保留旧值，并通过 groupStatesError 向界面报告失败。 */ }
  }

  func loadGroupStates(account: String) async throws -> [ChatGroup] {
    guard account == preferences.accountID, configured else { throw CancellationError() }
    return try await groupStates.refresh(account: account)
  }

  func ensureGroupStateRefresh(skipImmediateIfCallerRefreshing: Bool = false) {
    guard configured, groupRefreshTask == nil else { return }
    groupRefreshTask = Task { [weak self] in
      if skipImmediateIfCallerRefreshing {
        do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
      }
      while !Task.isCancelled {
        guard let self, self.configured else { return }
        do { _ = try await self.loadGroupStates(account: self.preferences.accountID) }
        catch { /* 状态协调器保留旧值 */ }
        // 会话读取与慢速消息补查独立，微信已读变化不需要等待新消息推送。
        do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { break }
      }
    }
  }

  func stopGroupStateRefresh() {
    groupRefreshTask?.cancel()
    groupRefreshTask = nil
    stopAlphaProbe()
    suppressingGroupStateFailure = true
    groupStateLastLoadFailed = false
    defer { suppressingGroupStateFailure = false }
    groupStates.cancel()
  }

  /// 仅限 Alpha 的轻量主动探活循环：当已填 token 但尚未选账号，或已有 REST 异常时每 15s 探活；
  /// 摘要模型（OpenAI Responses）与决策模型（Jev）严禁任何主动探活。
  func ensureAlphaProbeIfNeeded() {
    let shouldProbe = !alphaToken.isEmpty && (preferences.accountID.isEmpty || alphaRESTFailure != nil)
    guard shouldProbe else {
      stopAlphaProbe()
      return
    }
    guard alphaProbeTask == nil else { return }
    let probeGen = UUID()
    alphaProbeGeneration = probeGen
    let task = Task { [weak self] in
      defer {
        if let self, self.alphaProbeGeneration == probeGen {
          self.alphaProbeTask = nil
        }
      }
      while !Task.isCancelled {
        guard let self, self.alphaProbeGeneration == probeGen else { return }
        let interval = self.alphaProbeIntervalNanoseconds
        do { try await Task.sleep(nanoseconds: interval) } catch { break }
        guard !Task.isCancelled, self.alphaProbeGeneration == probeGen else { break }
        guard !self.alphaToken.isEmpty, (self.preferences.accountID.isEmpty || self.alphaRESTFailure != nil) else { break }
        if self.upstreamHealth.probingAlpha || self.groupStatesRefreshing || self.connectionRequest != nil {
          continue
        }
        let token = self.alphaToken
        do {
          let loadedAccounts = try await AlphaClient(token: token, session: self.urlSession).accounts()
          guard !Task.isCancelled, self.alphaProbeGeneration == probeGen, self.alphaToken == token else { continue }
          self.accounts = loadedAccounts
          if loadedAccounts.isEmpty {
            self.setAlphaRESTFailureMessage("Alpha 没有已就绪的微信账号", shortStatus: "未连接")
          } else {
            self.setAlphaRESTFailure(nil)
            if self.configured {
              await self.refreshGroupStates()
            }
          }
        } catch {
          guard !Self.isCancellation(error), self.alphaProbeGeneration == probeGen, self.alphaToken == token else { continue }
          self.setAlphaRESTFailure(error)
        }
      }
    }
    alphaProbeTask = task
  }

  func stopAlphaProbe() {
    alphaProbeGeneration = UUID()
    alphaProbeTask?.cancel()
    alphaProbeTask = nil
  }

  func cancelManualAlphaProbe() {
    manualProbeGeneration = UUID()
    manualProbeTask?.cancel()
    manualProbeTask = nil
    if upstreamHealth.probingAlpha {
      upstreamHealth.probingAlpha = false
    }
  }

  /// 供刘海和连接设置页手动触发 Alpha 探活重连；不会请求摘要或决策模型。
  func probeAlpha() async {
    guard !alphaToken.isEmpty else {
      setAlphaRESTFailureMessage("请先在「连接与模型」配置 Alpha 访问令牌", shortStatus: "未配置")
      return
    }
    guard !upstreamHealth.probingAlpha else { return }
    let probeGen = UUID()
    manualProbeGeneration = probeGen
    upstreamHealth.probingAlpha = true
    let token = alphaToken
    let task = Task { [weak self] in
      guard let self else { return }
      defer {
        if self.manualProbeGeneration == probeGen {
          self.manualProbeTask = nil
          if self.upstreamHealth.probingAlpha {
            self.upstreamHealth.probingAlpha = false
          }
        }
      }
      do {
        let loadedAccounts = try await AlphaClient(token: token, session: self.urlSession).accounts()
        try Task.checkCancellation()
        guard self.manualProbeGeneration == probeGen, self.alphaToken == token else { return }
        self.accounts = loadedAccounts
        guard !loadedAccounts.isEmpty else {
          self.setAlphaRESTFailureMessage("Alpha 没有已就绪的微信账号", shortStatus: "未连接")
          return
        }
        self.setAlphaRESTFailure(nil)
        if self.configured {
          _ = try await self.loadGroupStates(account: self.preferences.accountID)
          try Task.checkCancellation()
          guard self.manualProbeGeneration == probeGen, self.alphaToken == token else { return }
          self.ensureGroupStateRefresh(skipImmediateIfCallerRefreshing: true)
        }
        if self.running, self.alphaSSEFailure != nil {
          self.restartStream()
        }
        self.log.write("信息", "Alpha 探活成功", "账号数量 \(loadedAccounts.count)")
      } catch {
        guard !Self.isCancellation(error), self.manualProbeGeneration == probeGen, self.alphaToken == token else { return }
        self.setAlphaRESTFailure(error)
        self.log.write("警告", "Alpha 探活失败", error.localizedDescription)
      }
    }
    manualProbeTask = task
    await task.value
  }

  /// 供刘海和邮件页手动触发 Apple Mail 本机探活；不会请求摘要或决策模型。
  func probeMail() async {
    await mailStore.probeMailNow()
    syncMailHealthState()
  }

  /// 拉起本机 Apple「邮件」并重新探活同步。
  func launchMailAndReconnect() async {
    await mailStore.launchMailAndReconnect()
    syncMailHealthState()
  }

  func connect() async {
    let request = UUID()
    let requestedAccount = preferences.accountID
    connectionRequest = request
    busy = true
    defer {
      if connectionRequest == request {
        connectionRequest = nil
        busy = catalogLoading
      }
    }
    do {
      guard !alphaToken.isEmpty else { throw AppFailure.message("请先保存 Alpha 访问令牌") }
      ensureGroupStateRefresh(skipImmediateIfCallerRefreshing: true)
      let client = AlphaClient(token: alphaToken, session: urlSession)
      let loadedAccounts = try await client.accounts()
      guard connectionRequest == request, preferences.accountID == requestedAccount else { return }
      accounts = loadedAccounts
      guard !accounts.isEmpty else { throw AppFailure.message("Alpha 没有已就绪的微信账号") }
      if !accounts.contains(where: { $0.id == preferences.accountID }) {
        stop()
        clearAccountSelection()
        snapshot.preferences.accountID = accounts[0].id
        snapshot.preferences.selectedGroups = []
        snapshot.preferences.groupsInitialized = false
        groupStates.reset(account: preferences.accountID)
        snapshot.discardExcludedProcessing(admission: messageAdmission)
        summaries.retainGroups(admission: messageAdmission)
      }
      let account = preferences.accountID
      _ = try await loadGroupStates(account: account)
      guard connectionRequest == request, preferences.accountID == account else { return }
      setAlphaRESTFailure(nil)
      ensureGroupStateRefresh(skipImmediateIfCallerRefreshing: true)
      if !preferences.groupsInitialized {
        snapshot.preferences.groupsInitialized = true
      }
      status = "Alpha 已连接"
      error = nil
      save()
      log.write("信息", "Alpha 连接成功", "账号数量 \(accounts.count)，群数量 \(snapshot.groups.count)")
    } catch {
      guard connectionRequest == request, !Self.isCancellation(error) else { return }
      status = "连接失败"
      self.error = error.localizedDescription
      setAlphaRESTFailure(error)
      log.write("错误", "Alpha 连接失败", error.localizedDescription)
    }
  }

  // MARK: - 监听生命周期、SSE 推送、分页补查与周期扫描

  func start() {
    guard persistenceHealthy else {
      error = "本地状态读取失败，修复前停止监听以保护已有进度"
      return
    }
    guard configured else {
      page = .connection
      error = "请先连接 Alpha 并选择微信账号"
      return
    }
    stop()
    running = true
    ensureGroupStateRefresh()
    jevMonitor.start()
    Task { [weak self] in
      await self?.remindersStore.refreshIncompleteBadgeIfAuthorized()
    }
    mailStore.startRealtimePolling()
    status = "正在同步"
    error = nil
    generation = UUID()
    let current = generation
    snapshot.discardExcludedProcessing(admission: messageAdmission)
    summaries.retainGroups(admission: messageAdmission)
    log.write("信息", "开始监听", "即时与周期均仅处理 \(preferences.selectedGroups.count) 个白名单群")
    worker = Task { [weak self] in
      guard let self else { return }
      while !Task.isCancelled && self.generation == current {
        let now = Date()
        self.wakeSnoozed(now: now)
        self.flushRealtime()
        if self.preferences.aiEnabled {
          self.summaries.pump(account: self.preferences.accountID, concurrency: self.preferences.concurrentSummaries)
        }
        self.refreshActivity(now: now)

        let hasActiveWork = self.activity.phase.isActive
          || !self.summaries.active.isEmpty
          || !self.summaries.state.jobs.isEmpty
        let sleepNanoseconds: UInt64 = hasActiveWork ? 200_000_000 : 500_000_000
        try? await Task.sleep(nanoseconds: sleepNanoseconds)
      }
    }
    periodicClock = PeriodicSummaryClock()
    periodicTask = Task { [weak self] in
      guard let self else { return }
      while !Task.isCancelled && self.generation == current {
        if self.preferences.aiEnabled,
           self.periodicClock.tick(intervalMinutes: self.preferences.intervalMinutes) {
          self.requestAllAnalysis()
        }
        try? await Task.sleep(nanoseconds: 1_000_000_000)
      }
    }
    pollTask = Task { [weak self] in
      guard let self else { return }
      while !Task.isCancelled && self.generation == current {
        await self.synchronize()
        try? await Task.sleep(nanoseconds: 30_000_000_000)
      }
    }
    startStreamTask(generation: current)
  }

  private func startStreamTask(generation current: UUID) {
    streamTask?.cancel()
    let streamGen = UUID()
    streamGeneration = streamGen
    streamTask = Task { [weak self] in
      guard let self else { return }
      var delay: UInt64 = 2
      while !Task.isCancelled && self.generation == current && self.streamGeneration == streamGen {
        do {
          try await AlphaClient(token: self.alphaToken, session: self.urlSession).stream(account: self.preferences.accountID)
          { [weak self] event in self?.streamEvent(event, generation: current, streamGeneration: streamGen) }
        } catch {
          guard !Self.isCancellation(error), self.generation == current, self.streamGeneration == streamGen else { break }
          self.streamStatus = error.localizedDescription
          self.setAlphaSSEFailure(error)
          self.log.write("警告", "推送断开", error.localizedDescription)
        }
        try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
        delay = min(delay * 2, 60)
      }
    }
  }

  func restartStream() {
    guard running, configured else { return }
    startStreamTask(generation: generation)
  }

  func stop() {
    jevMonitor.stop()
    mailStore.stopRealtimePolling()
    generation = UUID()
    streamGeneration = UUID()
    syncRequest = nil
    syncing = false
    periodicTask?.cancel()
    periodicTask = nil
    pollTask?.cancel()
    streamTask?.cancel()
    pendingRefresh?.cancel()
    worker?.cancel()
    pollTask = nil
    streamTask = nil
    worker = nil
    pendingRefresh = nil
    scanTask?.cancel(); scanTask = nil
    summaries.stop()
    running = false
    alphaSSEFailure = nil
    reconcileAlphaHealth()
    streamStatus = "已暂停"
    status = "监听已暂停"
    refreshQueueStatus()
    log.write("信息", "停止监听")
  }

  func streamEvent(_ event: SSEEvent, generation current: UUID, streamGeneration streamGen: UUID? = nil) {
    guard current == generation, running else { return }
    if let streamGen, streamGen != streamGeneration { return }
    if event.event == "connected" {
      streamStatus = "实时推送已连接"
      setAlphaSSEFailure(nil)
      log.write("信息", "推送已连接")
    }
    if event.event == "stream.ready" {
      setAlphaSSEFailure(nil)
    }
    if event.event == "stream.error" {
      streamStatus = "推送异常，继续定时补查"
      setAlphaSSEFailureMessage("推送报告缺口，已使用定时补查")
      log.write("警告", "推送报告缺口", "将从持久化进度补查")
    }
    if event.event == "message.new" {
      guard let data = event.data.data(using: .utf8),
            let message = PushMessage.decode(data, account: preferences.accountID, allowedGroups: preferences.selectedGroups),
            messageAdmission.allows(message) else { return }
      let chatGroup = group(for: message.groupID) ?? ChatGroup(id: message.groupID, name: message.groupID, unread: 0)
      ingest([message], group: chatGroup)
      save()
    }
    if ["connected", "stream.ready", "message.new", "stream.error"].contains(event.event),
      pendingRefresh == nil
    {
      pendingRefresh = Task { [weak self] in
        try? await Task.sleep(nanoseconds: 500_000_000)
        guard let self, !Task.isCancelled, self.generation == current else { return }
        self.pendingRefresh = nil
        await self.synchronize()
      }
    }
  }

  func synchronize() async {
    guard running, syncRequest == nil else { return }
    let request = UUID()
    syncRequest = request
    syncing = true
    defer {
      if syncRequest == request { syncRequest = nil; syncing = false }
    }
    let current = generation
    let account = preferences.accountID
    let client = AlphaClient(token: alphaToken, session: urlSession)
    do {
      let groups = try await loadGroupStates(account: account)
      guard current == generation else { return }
      var attemptedGroups = 0
      var failedGroups = 0
      var lastGroupError: Error?
      for group in groups {
        do {
          try Task.checkCancellation()
          guard current == generation else { return }
          guard messageAdmission.allows(account: account, group: group.id) else { continue }
          attemptedGroups += 1
          let scope = "\(account)|\(group.id)"
          if snapshot.checkpoints[scope] == nil {
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            snapshot.checkpoints[scope] = Checkpoint(
              after: now - 60000, upper: group.unread > 0 ? now + 1 : nil,
              baseline: group.unread > 0,
              remaining: group.unread)
          }
          guard var checkpoint = snapshot.checkpoints[scope] else { continue }
          if checkpoint.baseline {
            // 大量首次未读也分页持久化；单群每轮最多 3 页，避免一个活跃群占满补查。
            for _ in 0..<3 {
              let remaining = max(1, checkpoint.remaining ?? group.unread)
              let page = try await client.messages(
                account: account, group: group.id, after: nil, before: checkpoint.upper,
                cursor: checkpoint.cursor, limit: min(200, remaining), order: "desc")
              guard current == generation, messageAdmission.allows(account: account, group: group.id) else { return }
              ingest(page.messages, group: group)
              checkpoint.remaining = max(0, remaining - page.messages.count)
              checkpoint.cursor = page.cursor
              if checkpoint.remaining == 0 || page.cursor == nil || page.messages.isEmpty {
                checkpoint.baseline = false
                checkpoint.cursor = nil
                checkpoint.upper = nil
                checkpoint.remaining = nil
              }
              snapshot.checkpoints[scope] = checkpoint
              save()
              if !checkpoint.baseline { break }
              try Task.checkCancellation()
            }
            if checkpoint.baseline { continue }
          }
          if checkpoint.upper == nil {
            checkpoint.upper = Int64(Date().timeIntervalSince1970 * 1000) + 1
          }
          for _ in 0..<10 {
            let page = try await client.messages(
              account: account, group: group.id, after: checkpoint.after, before: checkpoint.upper,
              cursor: checkpoint.cursor)
            guard current == generation, messageAdmission.allows(account: account, group: group.id) else { return }
            ingest(page.messages, group: group)
            checkpoint.cursor = page.cursor
            if page.cursor == nil {
              checkpoint.after = max(
                checkpoint.after, (checkpoint.upper ?? checkpoint.after) - 60000)
              checkpoint.upper = nil
            }
            snapshot.checkpoints[scope] = checkpoint
            save()
            if page.cursor == nil { break }
            try Task.checkCancellation()
          }
        } catch {
          try Task.checkCancellation()
          guard current == generation else { return }
          failedGroups += 1
          lastGroupError = error
          self.error = "部分群同步失败，已保留进度：\(error.localizedDescription)"
          log.write("错误", "单群补查失败", "群 \(EventLog.ref(group.id))；继续同步其他群")
        }
      }
      guard current == generation else { return }
      if failedGroups == 0 {
        setAlphaRESTFailure(nil)
      } else if attemptedGroups > 0, failedGroups == attemptedGroups, let lastGroupError {
        setAlphaRESTFailure(lastGroupError)
      }
      lastSync = Date()
      status =
        failedGroups == 0
        ? "正在关注 \(preferences.selectedGroups.count) 个群" : "\(failedGroups) 个群等待重试，其他群正常"
      save()
    } catch {
      if current == generation, !Self.isCancellation(error) {
        status = "同步失败，进度已保留"
        self.error = error.localizedDescription
        setAlphaRESTFailure(error)
        log.write("错误", "补查失败", "未推进失败分页进度，请在主窗口查看错误")
      }
    }
  }

  func ingest(_ messages: [Message], group: ChatGroup) {
    guard messageAdmission.allows(account: preferences.accountID, group: group.id) else { return }
    let added = snapshot.ingestRealtime(messages.filter { $0.groupID == group.id }, admission: messageAdmission,
                                       selfID: activeAccount?.subjectID ?? "")
    if added > 0 { log.write("信息", "消息入库", "群 \(EventLog.ref(group.id))；新增 \(added) 条，仅缓存不代表已摘要") }
    flushRealtime()
  }

  func flushRealtime() {
    var drained = snapshot.realtimeBuffer ?? RealtimeBuffer()
    drained.retain(admission: messageAdmission)
    let batches = drained.flush(account: preferences.accountID, capacity: preferences.bufferCapacity,
                                interval: preferences.bufferInterval)
    guard !batches.isEmpty else { return }
    log.record(DiagnosticRecord(category: .runtime, event: "实时缓冲 flush",
      output: DiagnosticRecord.safeText(try? JSONSerialization.data(withJSONObject: batches.map {
        ["账号": $0.scope.account, "群聊": $0.scope.group, "原因": $0.reason, "消息数量": "\($0.messages.count)"]
      }))))
    let messageByKey: [String: Message] = Dictionary(
      snapshot.messages.map { ($0.key, $0) },
      uniquingKeysWith: { _, last in last }
    )
    for batch in batches where messageAdmission.allows(batch.scope) {
      let messages = batch.messages.map { buffered in messageByKey[buffered.key] ?? buffered }
      let usingJev = preferences.usesJev && !jevKey.isEmpty
      let started = Date()
      let decisions = RealtimeDecision.local(messages, preferences: preferences, selfID: activeAccount?.subjectID ?? "",
        semantic: { [self] in !usingJev && semantic.matches($0, keywords: preferences.keywords) })
      var related = false
      let name = group(for: batch.scope.group)?.name ?? batch.scope.group
      for decision in decisions {
        let direct: Bool
        if case .definite(let reason) = decision.match {
          direct = true
          if preferences.immediateMentions {
            addAttention(Attention(message: decision.message, groupName: name, title: "\(decision.message.sender) 找你", reason: reason, definite: true))
          }
        } else { direct = false }
        let triggers = decision.triggersSummary(usingJev: usingJev)
        related = related || triggers
        log.localDecision(decision.message, preferences: preferences, selfID: activeAccount?.subjectID ?? "",
          match: decision.match, semantic: decision.semantic,
          action: triggers ? (usingJev && !direct ? "关键词 / 称呼命中，直接提交即时摘要；Jev 仅判断是否需回应" : "命中，本群提交一次即时摘要") : (usingJev ? "本批交给 Jev" : "无关，不触发即时摘要"),
          elapsed: Date().timeIntervalSince(started))
      }
      // 同批只产生一次群触发。已有明确本地命中时无需再等 Jev 重复触发。
      if related { enqueue(batch.scope.group) }
      if usingJev {
        // 已由本地命中提交摘要时，Jev 仍判断“是否需你回应”，但不重复提交群任务。
        let pending = decisions.filter { decision in
          if case .definite = decision.match { return false }
          return decision.message.senderID.isEmpty || decision.message.senderID != activeAccount?.subjectID
        }.map(\.message)
        if !pending.isEmpty { jevMonitor.receive(pending, scope: batch.scope, summaryTriggered: related) }
      }
    }
    // 先将所有分组的后续任务保存，再移除缓冲消息，崩溃窗口只会复查，不会吞掉后面的群。
    snapshot.realtimeBuffer = drained
    save()
  }

  func requestAllAnalysis() {
    guard running, preferences.aiEnabled, scanTask == nil else { return }
    let account = preferences.accountID, current = generation
    scanTask = Task { [weak self] in
      guard let self else { return }
      defer { if generation == current { scanTask = nil } }
      let client = AlphaClient(token: alphaToken, session: urlSession)
      let loader = UnreadSnapshotLoader(source: client)
      do {
        let groups = try await loadGroupStates(account: account)
        try Task.checkCancellation()
        guard generation == current else { return }

        // 网络读取边界期间不改状态；有未读的白名单群通过 `loader.heads(for:)` 批量共享前后 `/sessions` 边界校验。
        var heads: [(ConversationScope, UnreadHead?)] = []
        var unreadScopes: [ConversationScope] = []
        for group in groups {
          let scope = ConversationScope(account: account, group: group.id)
          guard messageAdmission.allows(scope) else { continue }
          if group.unread == 0 {
            heads.append((scope, nil))
          } else {
            unreadScopes.append(scope)
          }
        }

        var failed: [ConversationScope] = []
        let attemptedHeads = unreadScopes.count
        var lastHeadError: Error?

        if !unreadScopes.isEmpty {
          let batchResults = try await loader.heads(for: unreadScopes)
          try Task.checkCancellation()
          guard generation == current else { return }
          for scope in unreadScopes {
            switch batchResults[scope] {
            case .success(let head):
              heads.append((scope, head))
            case .failure(let error):
              if Self.isCancellation(error) { throw CancellationError() }
              failed.append(scope)
              lastHeadError = error
              log.write("警告", "周期读取失败，入队复查", error.localizedDescription)
            case .none:
              failed.append(scope)
            }
          }
        }

        if failed.isEmpty {
          setAlphaRESTFailure(nil)
        } else if attemptedHeads > 0, failed.count == attemptedHeads, let lastHeadError {
          setAlphaRESTFailure(lastHeadError)
        }
        summaries.batch {
          // 入队前重新校验白名单，扫描期间移出的群不入队。
          for (scope, head) in heads where self.messageAdmission.allows(scope) { self.summaries.consider(scope, head: head) }
          // 单群边界读取失败也成为可恢复任务，不影响其它群扫描。
          for scope in failed where self.messageAdmission.allows(scope) { self.summaries.enqueue(scope, trigger: .periodic) }
        }
        save()
      } catch {
        if !Self.isCancellation(error), generation == current {
          self.error = error.localizedDescription
          setAlphaRESTFailure(error)
          log.write("错误", "周期扫描失败", error.localizedDescription)
        }
      }
    }
  }
}
