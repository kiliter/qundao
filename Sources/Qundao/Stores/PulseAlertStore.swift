import Darwin
import Foundation
import Observation
import QundaoCore

/// 后台周期性机能巡检与异常关注三态管理存储。
///
/// 核心职责：
/// - 在后台按可配置周期（`intervalSeconds`）采样整机 CPU、内存与指定网卡上传流量；
/// - 平时正常周期仅调用一次极轻量 `sampleHost`（无子进程、无进程表扫描），命中超阈值时才按需补采 Top 进程；
/// - 超阈值时自动生成机能异常记录推入顶部刘海与主窗口「需要关注」；
/// - 同一活跃未处理异常持续超标时原地合并刷新，用户执行「添加到待办事项 / 暂不处理 / 忽略」后进入冷却窗口并在指标回落后自动解除冷却；
/// - 严格维护应用内唯一三态（`暂不处理` / `已添加待办事项` / `已忽略`）并与 `RemindersStore` 实时对账。
@MainActor
@Observable
final class PulseAlertStore {
  private final class TaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    func replace(with newTask: Task<Void, Never>?) {
      let old: Task<Void, Never>? = lock.withLock {
        let previous = task
        task = newTask
        return previous
      }
      old?.cancel()
    }

    func cancel() {
      replace(with: nil)
    }
  }

  // MARK: - Injectable Dependencies

  let persistence: PulseAlertPersistence
  let sampler: any SystemPulseSampling
  let sampleWindowNanoseconds: UInt64
  let processWindowNanoseconds: UInt64
  /// 识别到高负载后继续监控确认的持续时长（默认 10 秒 = 10_000_000_000 ns），过滤短期瞬时波峰防误判。
  let sustainConfirmNanoseconds: UInt64
  let cooldownDurationProvider: (Int) -> TimeInterval
  let nowProvider: () -> Date
  let onLog: ((String, String, String) -> Void)?

  // MARK: - Observable State (Strict 3-State Lifecycle & Single-Pass Derived Caches)

  private(set) var configuration: PulseAlertConfiguration
  private(set) var records: [PulseAlertRecord] = []
  private(set) var recordsRevision: Int = 0

  /// 当前仍展示在顶部刘海与「需要关注 → 待决策」中的活跃机能异常（`.deferred` 且 `dismissedFromNotch == false`）。
  private(set) var notchAlerts: [PulseAlertRecord] = []

  /// 状态 1：暂不处理（包含刘海待决策异常以及从刘海收起暂存的异常）。
  private(set) var deferredAlerts: [PulseAlertRecord] = []

  /// 状态 2：已添加待办事项（存在有效关联的本机提醒事项）。
  private(set) var addedAlerts: [PulseAlertRecord] = []

  /// 状态 3：已忽略（无关联提醒事项且用户明确忽略）。
  private(set) var ignoredAlerts: [PulseAlertRecord] = []

  /// 从刘海收起后保留在暂不处理区的记录（供主窗口分段查看）。
  private(set) var archivedDeferredAlerts: [PulseAlertRecord] = []

  private(set) var isMonitoringLoopActive = false
  private(set) var isChecking = false
  private(set) var isVerifyingSustainedLoad = false
  private(set) var lastCheckAt: Date?
  private(set) var lastCheckSummary: String = "尚未执行后台巡检"
  private(set) var lastMetrics: PulseLiveMetrics?
  var lastError: String?
  var selectedAlertID: String?
  @ObservationIgnored var onNewNotchAlert: ((PulseAlertRecord) -> Void)?

  // MARK: - Internal Scheduling & Cooldown State

  @ObservationIgnored private let pollingTaskBox = TaskBox()
  @ObservationIgnored private var loopGeneration: UInt64 = 0
  @ObservationIgnored private var prevHostSample: PulseHostSample?
  @ObservationIgnored private var prevSampledInterface: String?
  @ObservationIgnored private var cooldownUntilByKind: [PulseAnomalyKind: Date] = [:]
  @ObservationIgnored private var checkWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
  @ObservationIgnored private var inFlightReminderAddAlertIDs: Set<String> = []
  private static let maxRetainedIgnoredRecords = 200

  init(
    persistence: PulseAlertPersistence,
    configuration: PulseAlertConfiguration = PulseAlertConfiguration(),
    sampler: any SystemPulseSampling = SystemPulseSampler(),
    sampleWindowNanoseconds: UInt64 = 1_000_000_000,
    processWindowNanoseconds: UInt64? = nil,
    sustainConfirmNanoseconds: UInt64 = 10_000_000_000,
    cooldownDurationProvider: @escaping (Int) -> TimeInterval = { intervalSeconds in
      max(TimeInterval(intervalSeconds) * 3.0, 300.0)
    },
    nowProvider: @escaping () -> Date = { Date() },
    onLog: ((String, String, String) -> Void)? = nil
  ) {
    self.persistence = persistence
    self.configuration = configuration
    self.sampler = sampler
    self.sampleWindowNanoseconds = sampleWindowNanoseconds
    self.processWindowNanoseconds = processWindowNanoseconds ?? min(sampleWindowNanoseconds, 600_000_000)
    self.sustainConfirmNanoseconds = sustainConfirmNanoseconds
    self.cooldownDurationProvider = cooldownDurationProvider
    self.nowProvider = nowProvider
    self.onLog = onLog

    loadFromDisk()
  }

  deinit {
    pollingTaskBox.cancel()
  }

  // MARK: - Configuration Sync & Background Loop

  func applyConfiguration(_ next: PulseAlertConfiguration) {
    let previous = configuration
    guard previous != next else { return }
    configuration = next

    if previous.normalizedNetworkInterface != next.normalizedNetworkInterface {
      prevHostSample?.net = nil
      prevSampledInterface = next.normalizedNetworkInterface
    }
    if !next.cpuEnabled { cooldownUntilByKind.removeValue(forKey: .cpu) }
    if !next.memoryEnabled { cooldownUntilByKind.removeValue(forKey: .memory) }
    if !next.uploadEnabled { cooldownUntilByKind.removeValue(forKey: .upload) }

    if isMonitoringLoopActive,
       previous.enabled != next.enabled || previous.intervalSeconds != next.intervalSeconds
    {
      restartPollingLoop()
    }
  }

  func startBackgroundMonitoring() {
    isMonitoringLoopActive = true
    restartPollingLoop()
  }

  func stopBackgroundMonitoring() {
    isMonitoringLoopActive = false
    loopGeneration &+= 1
    pollingTaskBox.cancel()
    prevHostSample = nil
    prevSampledInterface = nil
  }

  /// 系统休眠唤醒后重置上一周期差分基线，防止跨休眠时间差或网卡计数器波动误算。
  func handleSystemWake() {
    prevHostSample = nil
    prevSampledInterface = nil
    if isMonitoringLoopActive && configuration.enabled {
      restartPollingLoop()
    }
  }

  private func restartPollingLoop() {
    loopGeneration &+= 1
    let gen = loopGeneration

    guard isMonitoringLoopActive, configuration.enabled else {
      pollingTaskBox.cancel()
      if !configuration.enabled {
        lastCheckSummary = "后台定时巡检已关闭"
      }
      return
    }

    let intervalSeconds = PulseAlertConfiguration.clampIntervalSeconds(configuration.intervalSeconds)
    let sleepNanos = UInt64(intervalSeconds) * 1_000_000_000

    let task = Task { @MainActor [weak self] in
      guard let self else { return }
      // 启动首轮巡检（内部无基线时自动执行短窗口双帧热采样）。
      await self.checkOnce(manual: false)
      while !Task.isCancelled,
            self.isMonitoringLoopActive,
            self.configuration.enabled,
            self.loopGeneration == gen
      {
        do {
          try await Task.sleep(nanoseconds: sleepNanos)
        } catch {
          break
        }
        guard !Task.isCancelled,
              self.isMonitoringLoopActive,
              self.configuration.enabled,
              self.loopGeneration == gen
        else {
          break
        }
        await self.checkOnce(manual: false)
      }
    }
    pollingTaskBox.replace(with: task)
  }

  // MARK: - Single Periodic / Manual Inspection

  /// 执行一次机能采样与阈值评估。
  /// - Parameter manual: 为 `true` 时执行即时短窗口双帧测量并忽略冷却静默期（即使总开关关闭也可按当前阈值诊断一次）。
  func checkOnce(manual: Bool = false) async {
    if isChecking {
      await waitForCurrentCheck()
      guard manual else { return }
    }
    guard !isChecking else { return }
    if !manual && !configuration.enabled {
      return
    }

    isChecking = true
    defer {
      isChecking = false
      if !checkWaiters.isEmpty {
        let waiters = Array(checkWaiters.values)
        checkWaiters.removeAll()
        for waiter in waiters {
          waiter.resume()
        }
      }
    }

    let snapshotConfig = configuration
    let targetInterface = snapshotConfig.normalizedNetworkInterface
    let samplerRef = sampler
    let windowNanos = sampleWindowNanoseconds

    let existingBaseline: PulseHostSample? = {
      guard !manual,
            prevSampledInterface == targetInterface,
            let prev = prevHostSample
      else {
        return nil
      }
      return prev
    }()

    let sampleOutcome = await Self.captureHostMetricsOffMain(
      sampler: samplerRef,
      networkInterface: targetInterface,
      baseline: existingBaseline,
      windowNanoseconds: windowNanos
    )

    guard let sampleOutcome else {
      return
    }

    prevHostSample = sampleOutcome.latestSample
    prevSampledInterface = targetInterface
    var now = nowProvider()
    lastCheckAt = now
    lastMetrics = sampleOutcome.metrics

    let initialMatched = PulseAlertEvaluator.matchedTriggers(
      metrics: sampleOutcome.metrics,
      config: snapshotConfig,
      deltaTxBytes: sampleOutcome.deltaTxBytes,
      windowSeconds: sampleOutcome.windowSeconds
    )

    let initialMatchedKinds = Set(initialMatched.map(\.kind))
    // 滞回恢复：初检已回落至阈值以下的维度立即解除冷却。
    for kind in PulseAnomalyKind.allCases where !initialMatchedKinds.contains(kind) {
      cooldownUntilByKind.removeValue(forKey: kind)
    }

    guard !initialMatched.isEmpty else {
      // 未超阈值：平时后台零进程表扫描，直接返回正常状态。
      lastCheckSummary = Self.formatNormalSummary(metrics: sampleOutcome.metrics, interface: targetInterface)
      return
    }

    // 若当前无活跃刘海卡片、非手动触发且所有初检命中项均处于用户刚处理后的冷却静默期，直接跳过 10 秒观察与进程扫描。
    if !manual && notchAlerts.isEmpty {
      let uncooledInitial = initialMatched.filter { trigger in
        guard let cooldownUntil = cooldownUntilByKind[trigger.kind] else { return true }
        return now >= cooldownUntil
      }
      if uncooledInitial.isEmpty {
        let names = initialMatched.map { $0.kind.displayName }.joined(separator: "、")
        lastCheckSummary = "\(names)持续超阈值（已处理冷却静默中）"
        return
      }
    }

    // 识别到高负载：往后持续监控 10 秒（sustainConfirmNanoseconds）并同窗采集进程 CPU / 内存增量，过滤短期瞬时波峰误判。
    isVerifyingSustainedLoad = true
    let confirmSecondsDisplay = max(1, Int((Double(sustainConfirmNanoseconds) / 1_000_000_000.0).rounded()))
    lastCheckSummary = "检测到高负载，正在持续观察 \(confirmSecondsDisplay) 秒防误判确认中…"
    let sustained = await Self.verifySustainedHighLoadOffMain(
      sampler: samplerRef,
      networkInterface: targetInterface,
      config: snapshotConfig,
      startHost: sampleOutcome.latestSample,
      sustainNanoseconds: sustainConfirmNanoseconds,
      fallbackWindowNanoseconds: processWindowNanoseconds
    )
    isVerifyingSustainedLoad = false

    guard let sustained else {
      return
    }

    prevHostSample = sustained.endHost
    now = nowProvider()
    lastCheckAt = now
    lastMetrics = sustained.windowMetrics

    let matched = sustained.confirmedTriggers
    let matchedKinds = Set(matched.map(\.kind))

    // 滞回恢复：经过 10 秒复核后已回落至阈值以下的指标立即解除冷却。
    for kind in PulseAnomalyKind.allCases where !matchedKinds.contains(kind) {
      cooldownUntilByKind.removeValue(forKey: kind)
    }

    guard !matched.isEmpty else {
      lastCheckSummary = "短期高负载已在 \(confirmSecondsDisplay) 秒观察期内回落（\(Self.formatNormalSummary(metrics: sustained.tailMetrics, interface: targetInterface))）"
      return
    }

    // 情况 A：当前已有未从刘海收起的活跃机能异常卡片 -> 原地合并刷新，不堆叠重复卡片。
    if var active = notchAlerts.first {
      let previousKinds = active.kinds
      let addedNewKind = !matchedKinds.isSubset(of: previousKinds)
      guard let evaluation = PulseAlertEvaluator.buildEvaluation(triggers: matched, top: sustained.windowTop) else {
        return
      }

      let previousDefaultTodoTitle = active.suggestedTodoTitle
      active.updatedAt = now
      active.occurrenceCount += 1
      active.triggers = evaluation.triggers
      if !evaluation.topOffenders.isEmpty {
        active.topOffenders = evaluation.topOffenders
      }
      active.title = evaluation.title
      active.summary = evaluation.summary
      if previousDefaultTodoTitle.hasPrefix("【机能异常】") {
        active.suggestedTodoTitle = evaluation.suggestedTodoTitle
      }

      persistSingleRecordUpdate(active, reSort: true)
      lastCheckSummary = "持续异常确认：\(evaluation.title)（连续 \(active.occurrenceCount) 次）"

      if addedNewKind || manual {
        onLog?("警告", "机能巡检持续异常升级", evaluation.title)
        onNewNotchAlert?(active)
      }
      return
    }

    // 情况 B：无活跃刘海卡片 -> 检查刚被用户处理过的指标冷却期（手动立即检测跳过冷却限制）。
    if !manual {
      let uncooledTriggers = matched.filter { trigger in
        guard let cooldownUntil = cooldownUntilByKind[trigger.kind] else { return true }
        return now >= cooldownUntil
      }
      if uncooledTriggers.isEmpty {
        let names = matched.map { $0.kind.displayName }.joined(separator: "、")
        lastCheckSummary = "\(names)持续超阈值（已处理冷却静默中）"
        return
      }
    }

    guard let evaluation = PulseAlertEvaluator.buildEvaluation(triggers: matched, top: sustained.windowTop) else {
      return
    }

    let newRecord = evaluation.makeRecord(now: now)
    insertNewAlertRecord(newRecord)
    lastCheckSummary = "触发关注告警：\(newRecord.title)"
    onLog?("警告", "后台机能巡检发现异常", newRecord.title)
    onNewNotchAlert?(newRecord)
  }

  private func waitForCurrentCheck() async {
    let token = UUID()
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      if isChecking {
        checkWaiters[token] = continuation
      } else {
        continuation.resume()
      }
    }
  }

  private struct HostCaptureOutcome: Sendable {
    let latestSample: PulseHostSample
    let metrics: PulseLiveMetrics
    let deltaTxBytes: UInt64?
    let windowSeconds: Double?
    let isInstantWindow: Bool
  }

  /// 轻量整机初检采样：平时正常周期仅读取 host 级指标（零进程表扫描），命中高负载后再进入 10 秒同窗进程确认。
  nonisolated private static func captureHostMetricsOffMain(
    sampler: any SystemPulseSampling,
    networkInterface: String?,
    baseline: PulseHostSample?,
    windowNanoseconds: UInt64
  ) async -> HostCaptureOutcome? {
    await Task.detached(priority: .utility) { () -> HostCaptureOutcome? in
      guard !Task.isCancelled else { return nil }
      if let baseline {
        let currentHost = sampler.sampleHost(networkInterface: networkInterface)
        if currentHost.monotonicNanos > baseline.monotonicNanos {
          let metrics = PulseLive.compute(previous: baseline, current: currentHost)
          let dt = Double(currentHost.monotonicNanos - baseline.monotonicNanos) / 1_000_000_000.0
          let dTx: UInt64? = {
            guard let prevTx = baseline.net?.txBytes,
                  let currTx = currentHost.net?.txBytes,
                  currTx >= prevTx
            else {
              return nil
            }
            return currTx - prevTx
          }()
          return HostCaptureOutcome(
            latestSample: currentHost,
            metrics: metrics,
            deltaTxBytes: dTx,
            windowSeconds: dt,
            isInstantWindow: false
          )
        }
      }

      let firstHost = sampler.sampleHost(networkInterface: networkInterface)
      if windowNanoseconds > 0 {
        do {
          try await Task.sleep(nanoseconds: windowNanoseconds)
        } catch {
          return nil
        }
      } else {
        await Task.yield()
      }
      guard !Task.isCancelled else { return nil }
      let secondHost = sampler.sampleHost(networkInterface: networkInterface)
      let metrics = PulseLive.compute(previous: firstHost, current: secondHost)
      let dt: Double? = secondHost.monotonicNanos > firstHost.monotonicNanos
        ? Double(secondHost.monotonicNanos - firstHost.monotonicNanos) / 1_000_000_000.0
        : nil
      let dTx: UInt64? = {
        guard let prevTx = firstHost.net?.txBytes,
              let currTx = secondHost.net?.txBytes,
              currTx >= prevTx
        else {
          return nil
        }
        return currTx - prevTx
      }()
      return HostCaptureOutcome(
        latestSample: secondHost,
        metrics: metrics,
        deltaTxBytes: dTx,
        windowSeconds: dt,
        isInstantWindow: true
      )
    }.value
  }

  private struct SustainedVerifyOutcome: Sendable {
    let endHost: PulseHostSample
    let windowMetrics: PulseLiveMetrics
    let tailMetrics: PulseLiveMetrics
    let windowTop: PulseTop
    let confirmedTriggers: [PulseAnomalyTrigger]
  }

  /// 10 秒持续高负载二次复核（前 80% 时长 + 末尾 20% 收尾双校验）：
  /// - 在高负载初检命中瞬间立即抓取 `startProc`，与 `startHost` 对齐同一时间起点；
  /// - 仅当某项指标在完整 10 秒复核期内平均仍超阈值，且在最后收尾阶段仍未回落至阈值以下时，才确认为持续异常；
  /// - 确认异常时直接返回这 10 秒持续高负载区间 `[startProc -> endProc]` 同窗统计的 `PulseTop` 应用排行，精准锁定真凶应用（含窗口内新派生进程）。
  nonisolated private static func verifySustainedHighLoadOffMain(
    sampler: any SystemPulseSampling,
    networkInterface: String?,
    config: PulseAlertConfiguration,
    startHost: PulseHostSample,
    sustainNanoseconds: UInt64,
    fallbackWindowNanoseconds: UInt64
  ) async -> SustainedVerifyOutcome? {
    await Task.detached(priority: .utility) { () -> SustainedVerifyOutcome? in
      guard !Task.isCancelled else { return nil }
      let startProc = sampler.sampleProcesses()

      if sustainNanoseconds == 0 {
        if fallbackWindowNanoseconds > 0 {
          try? await Task.sleep(nanoseconds: fallbackWindowNanoseconds)
        }
        guard !Task.isCancelled else { return nil }
        let nextHost = sampler.sampleHost(networkInterface: networkInterface)
        let nextProc = sampler.sampleProcesses()
        let metrics = PulseLive.compute(previous: startHost, current: nextHost)
        let top = PulseTopBuilder.build(previous: startProc, current: nextProc, hostCPU: metrics.cpu)
        let dTx: UInt64? = {
          guard let p = startHost.net?.txBytes, let c = nextHost.net?.txBytes, c >= p else { return nil }
          return c - p
        }()
        let dt = nextHost.monotonicNanos > startHost.monotonicNanos
          ? Double(nextHost.monotonicNanos - startHost.monotonicNanos) / 1_000_000_000.0
          : nil
        let confirmed = PulseAlertEvaluator.matchedTriggers(
          metrics: metrics,
          config: config,
          deltaTxBytes: dTx,
          windowSeconds: dt
        )
        return SustainedVerifyOutcome(
          endHost: nextHost,
          windowMetrics: metrics,
          tailMetrics: metrics,
          windowTop: top,
          confirmedTriggers: confirmed
        )
      }

      // 拆分为前 80%（如 8 秒）与后 20%（如 2 秒）两段观察，确保既满足 10 秒持续高负载，又在 10 秒结束时刻仍未回落。
      let tailNanos = max(1, sustainNanoseconds / 5)
      let leadNanos = sustainNanoseconds > tailNanos ? (sustainNanoseconds - tailNanos) : 0

      if leadNanos > 0 {
        do {
          try await Task.sleep(nanoseconds: leadNanos)
        } catch {
          return nil
        }
      }
      guard !Task.isCancelled else { return nil }
      let midHost = sampler.sampleHost(networkInterface: networkInterface)

      do {
        try await Task.sleep(nanoseconds: tailNanos)
      } catch {
        return nil
      }
      guard !Task.isCancelled else { return nil }
      let endHost = sampler.sampleHost(networkInterface: networkInterface)
      let endProc = sampler.sampleProcesses()

      let fullWindowMetrics = PulseLive.compute(previous: startHost, current: endHost)
      let tailMetrics = (endHost.monotonicNanos > midHost.monotonicNanos)
        ? PulseLive.compute(previous: midHost, current: endHost)
        : fullWindowMetrics

      let fullTop = PulseTopBuilder.build(
        previous: startProc,
        current: endProc,
        hostCPU: fullWindowMetrics.cpu
      )
      let fullDT: Double? = endHost.monotonicNanos > startHost.monotonicNanos
        ? Double(endHost.monotonicNanos - startHost.monotonicNanos) / 1_000_000_000.0
        : nil
      let fullDeltaTx: UInt64? = {
        guard let prevTx = startHost.net?.txBytes,
              let currTx = endHost.net?.txBytes,
              currTx >= prevTx
        else {
          return nil
        }
        return currTx - prevTx
      }()

      let fullTriggers = PulseAlertEvaluator.matchedTriggers(
        metrics: fullWindowMetrics,
        config: config,
        deltaTxBytes: fullDeltaTx,
        windowSeconds: fullDT
      )
      let tailTriggerKinds = Set(
        PulseAlertEvaluator.matchedTriggers(
          metrics: tailMetrics,
          config: config
        ).map(\.kind)
      )

      // 只有 10 秒完整窗口平均达标 且 第 10 秒收尾窗口依然达标的维度才确认为真正的持续高负载！
      let confirmed = fullTriggers.filter { tailTriggerKinds.contains($0.kind) }

      return SustainedVerifyOutcome(
        endHost: endHost,
        windowMetrics: fullWindowMetrics,
        tailMetrics: tailMetrics,
        windowTop: fullTop,
        confirmedTriggers: confirmed
      )
    }.value
  }

  private static func formatNormalSummary(metrics: PulseLiveMetrics, interface: String?) -> String {
    let cpuStr = PulseFormat.percent(metrics.cpu?.totalPercent)
    let memStr = PulseFormat.percent(metrics.memoryUsedFraction * 100.0)
    if let interface {
      let txStr = PulseFormat.rate(metrics.netTxBps)
      let txDisplay = txStr == "--" ? "--" : "\(txStr)/s"
      return "一切正常 · CPU \(cpuStr) · 内存 \(memStr) · \(interface) ↑ \(txDisplay)"
    }
    return "一切正常 · CPU \(cpuStr) · 内存 \(memStr)"
  }

  // MARK: - Persistence & Invariant Enforcement

  func loadFromDisk() {
    do {
      var loaded = try persistence.loadAll()
      var normalizedChanges: [PulseAlertRecord] = []
      for idx in loaded.indices {
        let before = loaded[idx]
        Self.enforceLocalRecordInvariant(&loaded[idx])
        if loaded[idx] != before {
          normalizedChanges.append(loaded[idx])
        }
      }
      if !normalizedChanges.isEmpty {
        try? persistence.upsertBatch(normalizedChanges)
      }
      applySortedRecords(loaded)
    } catch {
      lastError = "读取本地机能异常记录失败：\(error.localizedDescription)"
    }
  }

  static func hasLinkedReminder(_ record: PulseAlertRecord) -> Bool {
    nonEmptyOrNil(record.addedReminderID) != nil
  }

  private static func enforceLocalRecordInvariant(_ record: inout PulseAlertRecord) {
    if hasLinkedReminder(record) {
      record.lifecycleState = .added
      record.dismissedFromNotch = true
    } else if record.lifecycleState == .added {
      record.lifecycleState = .deferred
      record.dismissedFromNotch = true
    } else if record.lifecycleState == .ignored {
      record.dismissedFromNotch = true
    }
  }

  // MARK: - 3-State Transitions & Reminders Bridge

  func addAlertToReminders(
    alertID: String,
    customTodoTitle: String? = nil,
    duePreset: ReminderDuePreset? = nil,
    customDueDate: Date? = nil,
    customHasTime: Bool? = nil,
    customHour: Int? = nil,
    customMinute: Int? = nil,
    targetCalendarID: String? = nil,
    remindersStore: RemindersStore
  ) async {
    guard !inFlightReminderAddAlertIDs.contains(alertID) else { return }
    guard let idx = records.firstIndex(where: { $0.id == alertID }) else { return }
    inFlightReminderAddAlertIDs.insert(alertID)
    defer { inFlightReminderAddAlertIDs.remove(alertID) }

    var record = records[idx]
    if Self.hasLinkedReminder(record) {
      Self.enforceLocalRecordInvariant(&record)
      persistSingleRecordUpdate(record)
      return
    }

    if let customTodoTitle = Self.nonEmptyOrNil(customTodoTitle) {
      record.suggestedTodoTitle = customTodoTitle
    }

    let resolvedCalID = remindersStore.resolvedMailTargetCalendarID(
      explicit: Self.nonEmptyOrNil(targetCalendarID) ?? Self.nonEmptyOrNil(record.targetCalendarID)
    )
    let triggerLines = record.triggers.map { "\($0.badgeText)（\($0.detailText)）" }
    let offenderLines = record.topOffenders.map(\.compactDescription)

    do {
      let created = try await remindersStore.createReminderFromPulseAlert(
        alertID: record.id,
        title: record.suggestedTodoTitle,
        alertTitle: record.title,
        summaryDetail: record.summary,
        triggerLines: triggerLines,
        offenderLines: offenderLines,
        detectedAt: record.updatedAt,
        priority: .high,
        targetCalendarID: resolvedCalID,
        duePreset: customDueDate == nil ? duePreset : nil,
        explicitDueDate: customDueDate,
        explicitHasTime: customHasTime,
        explicitHour: customHour,
        explicitMinute: customMinute
      )
      let storedID = (created.externalId?.isEmpty == false) ? created.externalId! : created.id
      record.addedReminderID = storedID
      record.targetCalendarID = created.calendarId
      record.lifecycleState = .added
      record.dismissedFromNotch = true
      armCooldown(for: record.kinds)
      Self.enforceLocalRecordInvariant(&record)
      persistSingleRecordUpdate(record)
      lastError = nil
    } catch {
      lastError = "写入系统提醒事项失败：\(error.localizedDescription)"
    }
  }

  /// 撤销该机能异常关联的提醒事项，并原子退回 `暂不处理`（`.deferred`）。
  func revokeAlertTodoAndReturnToDeferred(
    alertID: String,
    remindersStore: RemindersStore
  ) async {
    guard !inFlightReminderAddAlertIDs.contains(alertID) else { return }
    guard let initialIdx = records.firstIndex(where: { $0.id == alertID }) else { return }
    inFlightReminderAddAlertIDs.insert(alertID)
    defer { inFlightReminderAddAlertIDs.remove(alertID) }

    if let rid = Self.nonEmptyOrNil(records[initialIdx].addedReminderID) {
      await remindersStore.deleteReminderIfPresent(matchingIDOrExternalID: rid)
    }

    guard let currentIdx = records.firstIndex(where: { $0.id == alertID }) else { return }
    var record = records[currentIdx]
    record.addedReminderID = nil
    record.lifecycleState = .deferred
    record.dismissedFromNotch = true
    persistSingleRecordUpdate(record)
  }

  func deferAlert(_ alertID: String) {
    guard let idx = records.firstIndex(where: { $0.id == alertID }) else { return }
    var record = records[idx]
    let original = record
    let wasInNotch = record.isVisibleInNotch
    record.dismissedFromNotch = true
    if !Self.hasLinkedReminder(record) {
      record.lifecycleState = .deferred
    }
    Self.enforceLocalRecordInvariant(&record)
    if wasInNotch {
      armCooldown(for: record.kinds)
    }
    guard record != original else { return }
    persistSingleRecordUpdate(record)
  }

  func ignoreAlert(_ alertID: String) {
    guard let idx = records.firstIndex(where: { $0.id == alertID }) else { return }
    var record = records[idx]
    let original = record
    if Self.hasLinkedReminder(record) {
      Self.enforceLocalRecordInvariant(&record)
      if record != original {
        persistSingleRecordUpdate(record)
      }
      return
    }
    let wasInNotch = record.isVisibleInNotch
    record.lifecycleState = .ignored
    record.dismissedFromNotch = true
    if wasInNotch {
      armCooldown(for: record.kinds)
    }
    guard record != original else { return }
    persistSingleRecordUpdate(record)
  }

  func ignoreAllNotchAlerts() {
    guard !notchAlerts.isEmpty else { return }
    var updatedList = records
    var changed: [PulseAlertRecord] = []
    for idx in updatedList.indices where updatedList[idx].isVisibleInNotch {
      var rec = updatedList[idx]
      guard !Self.hasLinkedReminder(rec) else { continue }
      armCooldown(for: rec.kinds)
      rec.lifecycleState = .ignored
      rec.dismissedFromNotch = true
      updatedList[idx] = rec
      changed.append(rec)
    }
    guard !changed.isEmpty else { return }
    do {
      try persistence.upsertBatch(changed)
      replaceRecords(updatedList)
    } catch {
      lastError = "批量忽略机能异常失败：\(error.localizedDescription)"
    }
  }

  func restoreAlert(_ alertID: String) {
    deferAlert(alertID)
  }

  func updateSuggestedTodoTitle(alertID: String, title: String) {
    guard let idx = records.firstIndex(where: { $0.id == alertID }) else { return }
    var record = records[idx]
    guard record.suggestedTodoTitle != title else { return }
    record.suggestedTodoTitle = title
    persistSingleRecordUpdate(record)
  }

  func clearIgnoredAlerts() {
    let ignoredIDs = ignoredAlerts.map(\.id)
    guard !ignoredIDs.isEmpty else { return }
    let removeSet = Set(ignoredIDs)
    do {
      try persistence.deleteBatch(ids: ignoredIDs)
      let remaining = records.filter { !removeSet.contains($0.id) }
      applySortedRecords(remaining)
    } catch {
      lastError = "清理已忽略机能异常失败：\(error.localizedDescription)"
    }
  }

  /// 与 `RemindersStore` 实时双向对账：已删待办自动解除绑定退回 `暂不处理`，外部撤销恢复的待办自动重新认领为 `已添加待办事项`。
  func reconcileWithReminders(_ remindersStore: RemindersStore) {
    guard remindersStore.hasLoadedRemindersAtLeastOnce else { return }
    guard !records.isEmpty else { return }

    let hasFullLoad = remindersStore.hasFullLoadSucceeded
    var updatedList = records
    var changedRecords: [PulseAlertRecord] = []

    for idx in updatedList.indices {
      var rec = updatedList[idx]
      let original = rec

      if let rid = Self.nonEmptyOrNil(rec.addedReminderID),
         remindersStore.liveReminder(matchingIDOrExternalID: rid) == nil,
         (hasFullLoad || remindersStore.wasExplicitlyDeleted(rid))
      {
        rec.addedReminderID = nil
      }

      if let matchedReminder = remindersStore.livePulseReminder(forAlertID: rec.id) {
        let matchedExt = Self.nonEmptyOrNil(matchedReminder.externalId)
        let storedID = matchedExt ?? matchedReminder.id
        if rec.addedReminderID != matchedReminder.id && rec.addedReminderID != matchedExt {
          rec.addedReminderID = storedID
          rec.targetCalendarID = matchedReminder.calendarId
        }
      }

      Self.enforceLocalRecordInvariant(&rec)

      if rec != original {
        updatedList[idx] = rec
        changedRecords.append(rec)
      }
    }

    guard !changedRecords.isEmpty else { return }
    do {
      try persistence.upsertBatch(changedRecords)
      replaceRecords(updatedList)
    } catch {
      lastError = "同步机能异常待办状态失败：\(error.localizedDescription)"
    }
  }

  // MARK: - Internal Record Storage Helpers

  private func armCooldown(for kinds: Set<PulseAnomalyKind>) {
    let now = nowProvider()
    let cooldown = max(0, cooldownDurationProvider(configuration.intervalSeconds))
    guard cooldown > 0 else { return }
    let deadline = now.addingTimeInterval(cooldown)
    for kind in kinds {
      cooldownUntilByKind[kind] = deadline
    }
  }

  private func insertNewAlertRecord(_ record: PulseAlertRecord) {
    do {
      try persistence.upsert(record)
      var updated = records
      updated.removeAll { $0.id == record.id }
      updated.insert(record, at: 0)
      updated = trimExcessIgnoredRecords(in: updated)
      applySortedRecords(updated, preferSelectID: record.id)
    } catch {
      lastError = "保存机能异常记录失败：\(error.localizedDescription)"
    }
  }

  private func trimExcessIgnoredRecords(in list: [PulseAlertRecord]) -> [PulseAlertRecord] {
    let ignored = list.filter { $0.lifecycleState == .ignored }
    guard ignored.count > Self.maxRetainedIgnoredRecords else { return list }
    let sortedIgnored = ignored.sorted { $0.updatedAt > $1.updatedAt }
    let overflowIDs = sortedIgnored.dropFirst(Self.maxRetainedIgnoredRecords).map(\.id)
    guard !overflowIDs.isEmpty else { return list }
    try? persistence.deleteBatch(ids: overflowIDs)
    let overflowSet = Set(overflowIDs)
    return list.filter { !overflowSet.contains($0.id) }
  }

  private func persistSingleRecordUpdate(_ record: PulseAlertRecord, reSort: Bool = false) {
    do {
      try persistence.upsert(record)
      if let idx = records.firstIndex(where: { $0.id == record.id }) {
        var updated = records
        updated[idx] = record
        if reSort {
          applySortedRecords(updated)
        } else {
          replaceRecords(updated)
        }
      } else {
        var updated = records
        updated.insert(record, at: 0)
        applySortedRecords(updated)
      }
    } catch {
      lastError = "保存机能异常状态失败：\(error.localizedDescription)"
    }
  }

  private func applySortedRecords(_ list: [PulseAlertRecord], preferSelectID: String? = nil) {
    let sorted = list.sorted { lhs, rhs in
      if lhs.updatedAt != rhs.updatedAt {
        return lhs.updatedAt > rhs.updatedAt
      }
      return lhs.id < rhs.id
    }
    replaceRecords(sorted)

    if let preferSelectID, sorted.contains(where: { $0.id == preferSelectID }) {
      selectedAlertID = preferSelectID
    } else if selectedAlertID == nil || !sorted.contains(where: { $0.id == selectedAlertID }) {
      selectedAlertID = notchAlerts.first?.id ?? deferredAlerts.first?.id ?? addedAlerts.first?.id ?? sorted.first?.id
    }
  }

  private func replaceRecords(_ updated: [PulseAlertRecord]) {
    if records != updated {
      records = updated
      recordsRevision &+= 1
    }

    var nextNotch: [PulseAlertRecord] = []
    var nextDeferred: [PulseAlertRecord] = []
    var nextArchivedDeferred: [PulseAlertRecord] = []
    var nextAdded: [PulseAlertRecord] = []
    var nextIgnored: [PulseAlertRecord] = []

    for rec in updated {
      switch rec.lifecycleState {
      case .deferred:
        nextDeferred.append(rec)
        if !rec.dismissedFromNotch {
          nextNotch.append(rec)
        } else {
          nextArchivedDeferred.append(rec)
        }
      case .added:
        nextAdded.append(rec)
      case .ignored:
        nextIgnored.append(rec)
      }
    }

    if notchAlerts != nextNotch { notchAlerts = nextNotch }
    if deferredAlerts != nextDeferred { deferredAlerts = nextDeferred }
    if archivedDeferredAlerts != nextArchivedDeferred { archivedDeferredAlerts = nextArchivedDeferred }
    if addedAlerts != nextAdded { addedAlerts = nextAdded }
    if ignoredAlerts != nextIgnored { ignoredAlerts = nextIgnored }
  }

  private static func nonEmptyOrNil(_ value: String?) -> String? {
    guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
      return nil
    }
    return trimmed
  }
}
