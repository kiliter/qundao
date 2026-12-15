import Foundation
import QundaoCore

extension AppStore {
  // MARK: - 配置文件加载、监听与钥匙串一次性迁移

  func loadCredentials() async {
    guard !loadingCredentials else { return }
    loadingCredentials = true
    defer { loadingCredentials = false }
    if configFile.exists {
      reloadConfig(initial: true)
    } else {
      status = "正在从钥匙串迁移到配置文件；如有系统授权提示请手动完成"
      // 钥匙串可能等待系统授权，不得在主线程中阻塞界面。
      let values = await Task.detached(priority: .userInitiated) {
        (KeychainStore.get("alpha"), KeychainStore.get("cpa"), KeychainStore.get("jev"))
      }.value
      alphaToken = values.0; cpaKey = values.1; jevKey = values.2
      if !cpaKey.isEmpty, snapshot.preferences.cpaBaseURL == nil {
        snapshot.preferences.cpaBaseURL = SummaryConfiguration.legacyCPABaseURL
      }
      if !jevKey.isEmpty, snapshot.preferences.jevBaseURL == nil {
        snapshot.preferences.jevBaseURL = JevConfiguration.typeSafe.baseURL
        snapshot.preferences.jevAPI = .systemOne
        snapshot.preferences.jevModel = snapshot.preferences.jevModel ?? JevConfiguration.typeSafe.model
      }
      do {
        try writeConfig()
        log.write("信息", "配置已迁移到配置文件", configFile.url.path)
      } catch {
        self.error = "配置文件创建失败：\(error.localizedDescription)"
        log.write("错误", "配置文件创建失败", error.localizedDescription)
      }
    }
    syncUpstreamConfigState()
    status = alphaToken.isEmpty ? "请在 \(configFile.url.path) 或连接设置中配置 Alpha 访问令牌" : "凭据已载入"
    ensureGroupStateRefresh()
    ensureAlphaProbeIfNeeded()
    configWatcher = ConfigWatcher(url: configFile.url) { [weak self] in self?.reloadConfig(initial: false) }
  }

  /// 读取配置文件并应用；格式错误时保留当前配置并提示，不清空密钥。
  func reloadConfig(initial: Bool) {
    guard let text = try? String(contentsOf: configFile.url, encoding: .utf8) else { return }
    let config: AppConfig
    do { config = try AppConfig.parse(text) } catch {
      self.error = "配置文件格式错误，已保留当前配置：\(error.localizedDescription)"
      log.write("警告", "配置文件格式错误", error.localizedDescription)
      return
    }
    if error?.hasPrefix("配置文件格式错误") == true { error = nil }
    guard config != lastConfig else { return }
    lastConfig = config
    let oldAlpha = alphaToken, oldCPA = cpaKey, oldPrefs = preferences, oldJev = jevKey
    alphaToken = config.alphaToken; cpaKey = config.cpaKey; jevKey = config.jevKey
    config.apply(to: &snapshot.preferences)
    // 兼容旧版未记录 base_url 的配置：已有 CPA 密钥或模型时保留原默认地址，避免升级后静默切到 api.openai.com。
    if config.cpaBaseURL == nil, (!config.cpaKey.isEmpty || !config.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
      snapshot.preferences.cpaBaseURL = SummaryConfiguration.legacyCPABaseURL
    }
    configNeedsCheck = false
    save()
    syncUpstreamConfigState()
    if initial {
      ensureAlphaProbeIfNeeded()
      return
    }
    log.write("信息", "配置文件已重新加载")
    let summaryEndpointOrKeyChanged = oldPrefs.cpaBaseURL != preferences.cpaBaseURL || oldCPA != cpaKey
    let summaryConfigChanged = summaryEndpointOrKeyChanged
      || oldPrefs.model != preferences.model
      || oldPrefs.reasoning != preferences.reasoning
    if summaryEndpointOrKeyChanged { invalidateCatalog() }
    if summaryConfigChanged { clearUpstreamIssue(.summary) }
    if oldJev != jevKey || oldPrefs.decisionMethod != preferences.decisionMethod
      || oldPrefs.jevConfiguration != preferences.jevConfiguration {
      clearUpstreamIssue(.decision)
    }
    if oldAlpha != alphaToken {
      handleAlphaCredentialReplaced()
    }
    if running && (oldJev != jevKey || oldPrefs.decisionMethod != preferences.decisionMethod
      || oldPrefs.decisionThreshold != preferences.decisionThreshold
      || oldPrefs.jevSystemPrompt != preferences.jevSystemPrompt
      || oldPrefs.names != preferences.names || oldPrefs.keywords != preferences.keywords
      || oldPrefs.jevConfiguration != preferences.jevConfiguration) { jevMonitor.start() }
  }

  /// 把当前密钥和偏好写回配置文件；内容未变时不写。
  func writeConfig() throws {
    let config = AppConfig(preferences: preferences, alpha: alphaToken, cpa: cpaKey, jev: jevKey)
    guard config != lastConfig else {
      configNeedsCheck = false
      return
    }
    try configFile.save(config)
    lastConfig = config
    configNeedsCheck = false
  }

  /// 普通保存（补查进度、缓冲、偏好等）合并到 250ms 后一次写入，补查一轮从每页一次降为少数几次。
  /// 摘要结果与成功标记、已阅状态走 persistSummary / setViewed 的同步原子写入，不经过这里。
  func save() {
    guard persistenceHealthy, pendingSave == nil else { return }
    pendingSave = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 250_000_000)
      guard !Task.isCancelled, let self else { return }
      self.pendingSave = nil
      self.saveNow()
    }
  }

  /// 立即保存；退出应用时调用。仅在偏好或凭据实际改动过时才核对 `writeConfig()`，消除消息缓冲保存时的冗余配置构造。
  func saveNow() {
    pendingSave?.cancel(); pendingSave = nil
    guard persistenceHealthy else { return }
    var persisted = snapshot
    persisted.summaryState = summaries.state
    if lastConfig != nil && configNeedsCheck {
      do { try writeConfig() } catch {
        self.error = "配置文件保存失败：\(error.localizedDescription)"
        log.write("错误", "配置文件保存失败", error.localizedDescription)
      }
    }
    do { try disk.save(persisted) } catch {
      self.error = "本地状态保存失败：\(error.localizedDescription)"
      log.write("错误", "状态保存失败")
    }
  }

  func update(_ f: (inout Preferences) -> Void) {
    let old = preferences
    f(&snapshot.preferences)
    save()
    if old.cpaBaseURL != preferences.cpaBaseURL { invalidateCatalog() }
    if old.cpaBaseURL != preferences.cpaBaseURL || old.model != preferences.model || old.reasoning != preferences.reasoning {
      clearUpstreamIssue(.summary)
    }
    if old.decisionMethod != preferences.decisionMethod || old.jevConfiguration != preferences.jevConfiguration {
      if !preferences.usesJev || old.jevConfiguration != preferences.jevConfiguration {
        clearUpstreamIssue(.decision)
      }
      syncUpstreamConfigState()
    }
    if running && (old.decisionMethod != preferences.decisionMethod || old.decisionThreshold != preferences.decisionThreshold
      || old.jevSystemPrompt != preferences.jevSystemPrompt
      || old.names != preferences.names || old.keywords != preferences.keywords
      || old.jevConfiguration != preferences.jevConfiguration) { jevMonitor.start() }
  }

  // MARK: - 统一配置提交事务与连接保存入口

  /// 先提交配置文件落盘，成功后再原子更新内存运行值与 `lastConfig`；文件写入失败绝不污染当前运行状态。
  private func commitConfigCandidate(
    _ candidate: AppConfig,
    failurePrefix: String?,
    logFailureTitle: String?
  ) throws {
    do {
      try configFile.save(candidate)
    } catch {
      if let failurePrefix {
        self.error = "\(failurePrefix)：\(error.localizedDescription)"
      }
      if let logFailureTitle {
        log.write("错误", logFailureTitle, error.localizedDescription)
      }
      throw error
    }
    lastConfig = candidate
    configNeedsCheck = false
  }

  private func handleAlphaCredentialReplaced() {
    invalidateConnection()
    clearUpstreamIssue(.alpha)
    groupStates.reset(account: preferences.accountID, cachedGroups: snapshot.groups)
    ensureGroupStateRefresh()
    ensureAlphaProbeIfNeeded()
    if running { configured ? start() : stop() }
  }

  /// 草稿只有成功写入配置文件后才生效；失败时保留当前运行配置。
  func saveModelPrompts(summary: String, jev: String) throws {
    try requireLoadedConfiguration()
    try ModelPrompts.validate(summary: summary, jev: jev)
    var candidate = AppConfig(preferences: preferences, alpha: alphaToken, cpa: cpaKey, jev: jevKey)
    candidate.cpaSystemPrompt = ModelPrompts.effectiveSummary(summary) == ModelPrompts.summaryDefault ? nil : summary
    candidate.jevSystemPrompt = ModelPrompts.effectiveJev(jev) == ModelPrompts.jevDefault ? nil : jev
    try commitConfigCandidate(candidate, failurePrefix: nil, logFailureTitle: nil)
    let oldJevPrompt = preferences.jevSystemPrompt
    candidate.apply(to: &snapshot.preferences)
    configNeedsCheck = false
    save()
    if running, oldJevPrompt != preferences.jevSystemPrompt { jevMonitor.start() }
    log.write("信息", "模型提示词已保存")
  }

  func saveDecisionConnection(_ config: JevConfiguration, key: String) throws {
    try requireLoadedConfiguration()
    _ = try config.endpoint()
    jevMonitor.stop()
    var candidatePrefs = snapshot.preferences
    candidatePrefs.jevBaseURL = config.baseURL
    candidatePrefs.jevAPI = config.api
    candidatePrefs.jevModel = config.model
    let candidate = AppConfig(preferences: candidatePrefs, alpha: alphaToken, cpa: cpaKey, jev: key)
    do {
      try commitConfigCandidate(candidate, failurePrefix: nil, logFailureTitle: nil)
    } catch {
      if running { jevMonitor.start() }
      throw error
    }
    jevKey = key
    snapshot.preferences = candidatePrefs
    configNeedsCheck = false
    clearUpstreamIssue(.decision)
    syncUpstreamConfigState()
    save()
    if running { jevMonitor.start() }
    log.write("信息", "决策服务配置已保存")
  }

  func setWhitelist(_ ids: Set<String>) {
    jevMonitor.stop()
    snapshot.preferences.selectedGroups = Set(ids.filter { $0.hasSuffix("@chatroom") })
    snapshot.discardExcludedProcessing(admission: messageAdmission)
    summaries.retainGroups(admission: messageAdmission)
    save()
    if running { jevMonitor.start() }
    log.write("信息", "更新监听白名单", "即时与周期均仅处理 \(preferences.selectedGroups.count) 个白名单群")
  }

  /// 仅保存 Alpha 访问令牌，不影响摘要模型配置草稿或运行值。
  func saveAlphaConnection(token: String) throws {
    try requireLoadedConfiguration()
    let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
    let candidate = AppConfig(preferences: preferences, alpha: trimmed, cpa: cpaKey, jev: jevKey)
    try commitConfigCandidate(candidate, failurePrefix: "Alpha 连接配置保存失败", logFailureTitle: "Alpha 连接配置保存失败")
    let alphaChanged = alphaToken != trimmed
    alphaToken = trimmed
    configNeedsCheck = false
    if alphaChanged {
      handleAlphaCredentialReplaced()
    } else if !trimmed.isEmpty, upstreamHealth.alpha?.shortStatus == "未配置" {
      clearUpstreamIssue(.alpha)
    }
    error = nil
    status = "Alpha 连接信息已保存"
    log.write("信息", "Alpha 连接配置已保存")
  }

  /// 保存摘要模型（标准 OpenAI Responses）配置；只校验并写盘，绝不发送网络探活请求。
  func saveSummaryConnection(_ config: SummaryConfiguration, key: String) throws {
    try requireLoadedConfiguration()
    let trimmedBaseURL = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedModel = config.model.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedReasoning = config.reasoning.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
    let normalized = SummaryConfiguration(baseURL: trimmedBaseURL, model: trimmedModel, reasoning: trimmedReasoning)
    _ = try normalized.responsesEndpoint()
    var candidatePrefs = snapshot.preferences
    candidatePrefs.cpaBaseURL = normalized.baseURL
    candidatePrefs.model = normalized.model
    candidatePrefs.reasoning = normalized.reasoning
    let candidate = AppConfig(preferences: candidatePrefs, alpha: alphaToken, cpa: trimmedKey, jev: jevKey)
    try commitConfigCandidate(candidate, failurePrefix: "摘要配置保存失败", logFailureTitle: "摘要配置保存失败")
    let oldBaseURL = preferences.summaryConfiguration.baseURL
    let oldKey = cpaKey
    cpaKey = trimmedKey
    snapshot.preferences.cpaBaseURL = normalized.baseURL
    snapshot.preferences.model = normalized.model
    snapshot.preferences.reasoning = normalized.reasoning
    configNeedsCheck = false
    if oldBaseURL != normalized.baseURL || oldKey != trimmedKey {
      invalidateCatalog()
    }
    clearUpstreamIssue(.summary)
    error = nil
    save()
    log.write("信息", "摘要模型配置已保存", "模型 \(normalized.model.isEmpty ? "未指定" : normalized.model)")
  }

  func saveCredentials(alpha: String, cpa: String) throws {
    try requireLoadedConfiguration()
    let candidate = AppConfig(preferences: preferences, alpha: alpha, cpa: cpa, jev: jevKey)
    try commitConfigCandidate(candidate, failurePrefix: "连接配置保存失败", logFailureTitle: "连接配置保存失败")
    let alphaChanged = alphaToken != alpha, cpaChanged = cpaKey != cpa
    alphaToken = alpha
    cpaKey = cpa
    configNeedsCheck = false
    if cpaChanged {
      invalidateCatalog()
      clearUpstreamIssue(.summary)
    }
    if alphaChanged {
      handleAlphaCredentialReplaced()
    }
    error = nil
    status = "连接信息已保存"
    log.write("信息", "连接配置已保存")
  }

  func requireLoadedConfiguration() throws {
    guard !loadingCredentials else { throw AppFailure.message("配置正在加载，请稍后保存") }
  }

  func invalidateConnection() {
    connectionRequest = nil
    busy = catalogLoading
    cancelManualAlphaProbe()
  }

  func invalidateCatalog() {
    catalogGeneration = UUID()
    models = []
  }

  func loadCatalog() async {
    guard !busy else { return }
    catalogLoading = true
    busy = true
    defer { catalogLoading = false; busy = connectionRequest != nil }
    do {
      try await fetchCatalog()
      error = nil
    } catch {
      if Self.isCancellation(error) {
        return
      }
      self.error = error.localizedDescription
      if !cpaKey.isEmpty {
        recordUpstreamIssue(.summary, shortStatus: Self.classifySummaryShortStatus(error), reason: error.localizedDescription)
      }
      log.write("错误", "模型目录读取失败", error.localizedDescription)
    }
  }

  private func fetchCatalog() async throws {
    guard !cpaKey.isEmpty else { throw AppFailure.message("请先保存摘要模型 API Key") }
    let current = catalogGeneration
    let baseURL = preferences.summaryConfiguration.baseURL
    let loaded = try await CPAClient(key: cpaKey, baseURL: baseURL, session: urlSession).catalog()
    try Task.checkCancellation()
    guard current == catalogGeneration else { throw CancellationError() }
    models = loaded
    if preferences.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let first = models.first {
      snapshot.preferences.model = first.id
    }
    normalizeReasoning()
    clearUpstreamIssue(.summary)
    save()
    log.write("信息", "模型目录已更新", "\(models.count) 个模型")
  }

  func normalizeReasoning() {
    let current = preferences.reasoning.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !current.isEmpty,
          let m = models.first(where: { $0.id == preferences.model }),
          !m.reasoningLevels.isEmpty,
          !m.reasoningLevels.contains(current) else { return }
    snapshot.preferences.reasoning = m.defaultReasoning ?? ""
  }

  func selectAccount(_ id: String) {
    stop()
    invalidateConnection()
    clearAccountSelection()
    snapshot.preferences.accountID = id
    snapshot.preferences.selectedGroups = []
    snapshot.preferences.groupsInitialized = false
    groupStates.reset(account: id)
    snapshot.discardExcludedProcessing(admission: messageAdmission)
    summaries.retainGroups(admission: messageAdmission)
    save()
    Task { await connect() }
  }

  func clearAccountSelection() {
    detail = nil
    attentionGroupID = nil
    summaryGroupID = nil
  }
}
