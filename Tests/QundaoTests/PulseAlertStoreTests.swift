import Foundation
import QundaoCore
import XCTest
@testable import Qundao

private final class ScriptedPulseSampler: SystemPulseSampling, @unchecked Sendable {
  private let lock = NSLock()
  private var hostQueue: [PulseHostSample]
  private var fallbackHost: PulseHostSample
  private var procQueue: [PulseProcessSample]
  private var fallbackProc: PulseProcessSample

  private(set) var hostCallCount = 0
  private(set) var processCallCount = 0

  init(
    hosts: [PulseHostSample],
    processes: [PulseProcessSample] = []
  ) {
    self.hostQueue = hosts
    self.fallbackHost = hosts.last ?? PulseHostSample()
    self.procQueue = processes
    self.fallbackProc = processes.last ?? PulseProcessSample()
  }

  func enqueueHosts(_ samples: [PulseHostSample]) {
    lock.lock()
    hostQueue.append(contentsOf: samples)
    if let last = samples.last {
      fallbackHost = last
    }
    lock.unlock()
  }

  func enqueueProcesses(_ samples: [PulseProcessSample]) {
    lock.lock()
    procQueue.append(contentsOf: samples)
    if let last = samples.last {
      fallbackProc = last
    }
    lock.unlock()
  }

  func sampleHost(networkInterface: String?) -> PulseHostSample {
    lock.lock()
    hostCallCount += 1
    var sample = hostQueue.isEmpty ? fallbackHost : hostQueue.removeFirst()
    lock.unlock()
    if networkInterface == nil || networkInterface?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
      sample.net = nil
    }
    return sample
  }

  func sampleProcesses() -> PulseProcessSample {
    lock.lock()
    processCallCount += 1
    let sample = procQueue.isEmpty ? fallbackProc : procQueue.removeFirst()
    lock.unlock()
    return sample
  }
}

final class PulseAlertStoreTests: XCTestCase {
  private let mb: UInt64 = 1_048_576
  private var gb: UInt64 { 1_024 * mb }
  private var tempDir: URL!
  private var suiteName: String!
  private var testDefaults: UserDefaults!

  override func setUpWithError() throws {
    try super.setUpWithError()
    tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("qundao-pulse-alert-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    suiteName = "cn.kiliter.qundao.pulsealert.tests.\(UUID().uuidString)"
    testDefaults = UserDefaults(suiteName: suiteName)!
    testDefaults.removePersistentDomain(forName: suiteName)
  }

  override func tearDownWithError() throws {
    if let suiteName {
      testDefaults?.removePersistentDomain(forName: suiteName)
    }
    if let tempDir {
      try? FileManager.default.removeItem(at: tempDir)
    }
    try super.tearDownWithError()
  }

  private func makeHost(
    sec: UInt64,
    cpuPercent: UInt64,
    prevTicks: PulseHostCPUTicks,
    memUsedGB: UInt64 = 8,
    totalMemGB: UInt64 = 16,
    txBytes: UInt64 = 0
  ) -> PulseHostSample {
    let clampedCPU = min(100, cpuPercent)
    let nextTicks = PulseHostCPUTicks(
      user: prevTicks.user + clampedCPU,
      system: prevTicks.system,
      idle: prevTicks.idle + (100 - clampedCPU),
      nice: prevTicks.nice
    )
    return PulseHostSample(
      monotonicNanos: sec * 1_000_000_000,
      hostTicks: nextTicks,
      memory: PulseMemory(
        totalBytes: totalMemGB * gb,
        appBytes: memUsedGB * gb,
        wiredBytes: 0,
        compressedBytes: 0,
        swapUsedBytes: 0,
        swapTotalBytes: 2 * gb,
        pressure: memUsedGB * 100 / max(1, totalMemGB) >= 90 ? .warning : .normal
      ),
      load1: Double(clampedCPU) / 10.0,
      coreCount: 8,
      disk: PulseDisk(totalBytes: 500 * gb, availableBytes: 250 * gb),
      net: PulseNetCounters(rxBytes: sec * 1_000, txBytes: txBytes)
    )
  }

  @MainActor
  func testDefaultSustainedConfirmationDurationIsTenSeconds() {
    let store = PulseAlertStore(persistence: PulseAlertPersistence(directory: tempDir))
    XCTAssertEqual(store.sustainConfirmNanoseconds, 10_000_000_000)
  }

  @MainActor
  func testTenSecondSustainedHighLoadVerificationFiltersShortSpikesAndConfirmsSustainedAnomaly() async throws {
    let cfg = PulseAlertConfiguration(
      enabled: true,
      intervalSeconds: 30,
      networkInterface: "en0",
      cpuEnabled: true,
      cpuThresholdPercent: 80,
      memoryEnabled: false,
      uploadEnabled: false
    )

    let t0 = PulseHostCPUTicks(user: 1_000, system: 200, idle: 8_800, nice: 0)
    // 首轮建立正常基线（sec 1 -> sec 2，CPU 20%）
    let hBase1 = makeHost(sec: 1, cpuPercent: 0, prevTicks: t0)
    let hBase2 = makeHost(sec: 2, cpuPercent: 20, prevTicks: hBase1.hostTicks)

    // 场景 A：初检命中 96%（sec 32），但在随后的 10 秒持续观察期内迅速回落至 15%（sec 40 -> sec 42） -> 应判定为瞬时波动，0 误报！
    let hSpikeStart = makeHost(sec: 32, cpuPercent: 96, prevTicks: hBase2.hostTicks)
    let hSpikeMid = makeHost(sec: 40, cpuPercent: 18, prevTicks: hSpikeStart.hostTicks)
    let hSpikeEnd = makeHost(sec: 42, cpuPercent: 12, prevTicks: hSpikeMid.hostTicks)

    // 场景 B：初检命中 95%（sec 72），前 8 秒高达 98%（使 10 秒均值仍超 80%），但最后 2 秒已回落至 25% -> 收尾已恢复，同样过滤不报！
    let hRecoverStart = makeHost(sec: 72, cpuPercent: 95, prevTicks: hSpikeEnd.hostTicks)
    let hRecoverMid = makeHost(sec: 80, cpuPercent: 98, prevTicks: hRecoverStart.hostTicks)
    let hRecoverEnd = makeHost(sec: 82, cpuPercent: 25, prevTicks: hRecoverMid.hostTicks)

    // 场景 C：初检命中 94%（sec 112），且在完整 10 秒观察期（sec 120、sec 122）始终保持 >= 90% -> 确认真实持续高负载并锁定新派生编译进程的应用！
    let hSustainedStart = makeHost(sec: 112, cpuPercent: 94, prevTicks: hRecoverEnd.hostTicks)
    let hSustainedMid = makeHost(sec: 120, cpuPercent: 92, prevTicks: hSustainedStart.hostTicks)
    let hSustainedEnd = makeHost(sec: 122, cpuPercent: 95, prevTicks: hSustainedMid.hostTicks)

    let idleProc1 = PulseProcessSample(monotonicNanos: 32_000_000_000, coreCount: 4, processes: [])
    let idleProc2 = PulseProcessSample(monotonicNanos: 42_000_000_000, coreCount: 4, processes: [])
    let recoverProc1 = PulseProcessSample(monotonicNanos: 72_000_000_000, coreCount: 4, processes: [])
    let recoverProc2 = PulseProcessSample(monotonicNanos: 82_000_000_000, coreCount: 4, processes: [])

    // 10 秒窗口 [112s -> 122s]（4 核共 40s 容量）：窗口内（113s）新派生的 clang 消耗 28s CPU = 70%！
    let sustainedProcStart = PulseProcessSample(
      monotonicNanos: 112_000_000_000,
      coreCount: 4,
      processes: [
        PulseRawProcess(
          pid: 500,
          startAbsTime: 10,
          path: "/Applications/Xcode.app/Contents/MacOS/Xcode",
          name: "Xcode",
          cpuTimeNanos: 2_000_000_000,
          physFootprint: 2 * gb,
          startUptimeNanos: 5_000_000_000
        ),
      ]
    )
    let sustainedProcEnd = PulseProcessSample(
      monotonicNanos: 122_000_000_000,
      coreCount: 4,
      processes: [
        PulseRawProcess(
          pid: 500,
          startAbsTime: 10,
          path: "/Applications/Xcode.app/Contents/MacOS/Xcode",
          name: "Xcode",
          cpuTimeNanos: 4_000_000_000,
          physFootprint: 2 * gb,
          startUptimeNanos: 5_000_000_000
        ),
        PulseRawProcess(
          pid: 601,
          startAbsTime: 500,
          path: "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/clang",
          name: "clang",
          cpuTimeNanos: 28_000_000_000,
          physFootprint: 1 * gb,
          startUptimeNanos: 113_000_000_000
        ),
      ]
    )

    let sampler = ScriptedPulseSampler(
      hosts: [
        hBase1, hBase2,
        hSpikeStart, hSpikeMid, hSpikeEnd,
        hRecoverStart, hRecoverMid, hRecoverEnd,
        hSustainedStart, hSustainedMid, hSustainedEnd,
      ],
      processes: [
        idleProc1, idleProc2,
        recoverProc1, recoverProc2,
        sustainedProcStart, sustainedProcEnd,
      ]
    )

    let store = PulseAlertStore(
      persistence: PulseAlertPersistence(directory: tempDir),
      configuration: cfg,
      sampler: sampler,
      sampleWindowNanoseconds: 1_000_000,
      processWindowNanoseconds: 1_000_000,
      sustainConfirmNanoseconds: 2_000_000
    )

    // 基线轮：正常无告警
    await store.checkOnce()
    XCTAssertTrue(store.notchAlerts.isEmpty)

    // 场景 A：瞬时冲高回落 -> 过滤不告警
    await store.checkOnce()
    XCTAssertTrue(store.notchAlerts.isEmpty)
    XCTAssertTrue(store.lastCheckSummary.contains("回落"))

    // 场景 B：前段冲高但收尾已恢复 -> 过滤不告警
    await store.checkOnce()
    XCTAssertTrue(store.notchAlerts.isEmpty)
    XCTAssertTrue(store.lastCheckSummary.contains("回落"))

    // 场景 C：持续 10 秒超标 -> 正式触发告警并精准列出高 CPU 应用 Xcode（含派生 clang，合计 75% CPU）
    await store.checkOnce()
    XCTAssertEqual(store.notchAlerts.count, 1)
    let confirmedAlert = try XCTUnwrap(store.notchAlerts.first)
    XCTAssertEqual(confirmedAlert.kinds, [.cpu])
    let topXcode = try XCTUnwrap(confirmedAlert.topOffenders.first)
    XCTAssertEqual(topXcode.displayName, "Xcode")
    XCTAssertEqual(topXcode.bundlePath, "/Applications/Xcode.app")
    XCTAssertEqual(topXcode.processCount, 2)
    XCTAssertEqual(topXcode.cpuPercent ?? 0, 75.0, accuracy: 0.5)
  }

  @MainActor
  func testPeriodicCheckZeroProcessScanWhenNormalAndMergesActiveAlertThenCoolsDownAndRecovers() async throws {
    var clock = Date(timeIntervalSince1970: 1_765_000_000)
    let t0 = PulseHostCPUTicks(user: 1_000, system: 200, idle: 8_800, nice: 0)
    // 1. 首轮双帧采样：sec 1 -> sec 2，CPU = 20%（正常，零进程表扫描）
    let h1 = makeHost(sec: 1, cpuPercent: 0, prevTicks: t0, memUsedGB: 8, txBytes: 1_000)
    let h2 = makeHost(sec: 2, cpuPercent: 20, prevTicks: h1.hostTicks, memUsedGB: 8, txBytes: 2_000)

    // 2. 第二轮：初检 sec 32 CPU = 90% -> 10 秒确认期 sec 40 (90%) -> sec 42 (91%)
    let h3 = makeHost(sec: 32, cpuPercent: 90, prevTicks: h2.hostTicks, memUsedGB: 8, txBytes: 3_000)
    let h3Mid = makeHost(sec: 40, cpuPercent: 90, prevTicks: h3.hostTicks, memUsedGB: 8, txBytes: 4_000)
    let h3End = makeHost(sec: 42, cpuPercent: 91, prevTicks: h3Mid.hostTicks, memUsedGB: 8, txBytes: 5_000)

    // 3. 第三轮：初检 sec 72 CPU = 92% + 上传 180MB/30s = 6MB/s -> 10 秒确认期 sec 80 -> sec 82（持续上传 60MB/10s = 6MB/s）
    let h4 = makeHost(sec: 72, cpuPercent: 92, prevTicks: h3End.hostTicks, memUsedGB: 8, txBytes: 5_000 + 180 * mb)
    let h4Mid = makeHost(sec: 80, cpuPercent: 93, prevTicks: h4.hostTicks, memUsedGB: 8, txBytes: 5_000 + 228 * mb)
    let h4End = makeHost(sec: 82, cpuPercent: 93, prevTicks: h4Mid.hostTicks, memUsedGB: 8, txBytes: 5_000 + 240 * mb)

    // 4. 第四轮（用户忽略后仍在冷却期内）：sec 112，CPU = 88%（冷却静默跳过 10s 观察与进程扫描）
    let h5 = makeHost(sec: 112, cpuPercent: 88, prevTicks: h4End.hostTicks, memUsedGB: 8, txBytes: 5_000 + 240 * mb)

    // 5. 第五轮（指标回落正常）：sec 142，CPU = 15%（自动解除冷却）
    let h6 = makeHost(sec: 142, cpuPercent: 15, prevTicks: h5.hostTicks, memUsedGB: 8, txBytes: 5_000 + 240 * mb)

    // 6. 第六轮（回落后再次持续飙高）：sec 172 -> 180 -> 182，CPU = 95%（因已解除冷却，立即确认并重新告警）
    let h7 = makeHost(sec: 172, cpuPercent: 95, prevTicks: h6.hostTicks, memUsedGB: 8, txBytes: 5_000 + 240 * mb)
    let h7Mid = makeHost(sec: 180, cpuPercent: 95, prevTicks: h7.hostTicks, memUsedGB: 8, txBytes: 5_000 + 240 * mb)
    let h7End = makeHost(sec: 182, cpuPercent: 96, prevTicks: h7Mid.hostTicks, memUsedGB: 8, txBytes: 5_000 + 240 * mb)

    let p1 = PulseProcessSample(
      monotonicNanos: 1_000_000_000,
      coreCount: 4,
      processes: [
        PulseRawProcess(pid: 88, startAbsTime: 10, path: "/Applications/Xcode.app/Contents/MacOS/Xcode", name: "Xcode", cpuTimeNanos: 1_000_000_000, physFootprint: 3 * gb),
      ]
    )
    let p2 = PulseProcessSample(
      monotonicNanos: 2_000_000_000,
      coreCount: 4,
      processes: [
        PulseRawProcess(pid: 88, startAbsTime: 10, path: "/Applications/Xcode.app/Contents/MacOS/Xcode", name: "Xcode", cpuTimeNanos: 3_400_000_000, physFootprint: 3 * gb),
      ]
    )

    let sampler = ScriptedPulseSampler(
      hosts: [h1, h2, h3, h3Mid, h3End, h4, h4Mid, h4End, h5, h6, h7, h7Mid, h7End],
      processes: [p1, p2, p1, p2, p1, p2]
    )
    let cfg = PulseAlertConfiguration(
      enabled: true,
      intervalSeconds: 30,
      networkInterface: "en0",
      cpuEnabled: true,
      cpuThresholdPercent: 80,
      memoryEnabled: true,
      memoryThresholdPercent: 90,
      uploadEnabled: true,
      uploadThresholdMBps: 5.0
    )
    var firedAlerts: [PulseAlertRecord] = []
    let store = PulseAlertStore(
      persistence: PulseAlertPersistence(directory: tempDir),
      configuration: cfg,
      sampler: sampler,
      sampleWindowNanoseconds: 1_000_000,
      processWindowNanoseconds: 1_000_000,
      sustainConfirmNanoseconds: 1_000_000,
      cooldownDurationProvider: { _ in 300 },
      nowProvider: { clock }
    )
    store.onNewNotchAlert = { firedAlerts.append($0) }

    // 1. 首轮正常：双帧 host 采样，零进程扫描，无告警
    await store.checkOnce()
    XCTAssertEqual(sampler.hostCallCount, 2)
    XCTAssertEqual(sampler.processCallCount, 0)
    XCTAssertTrue(store.notchAlerts.isEmpty)

    // 2. 第二轮 CPU 90% 持续 10 秒：初检 1 次 host + 10 秒复核 2 次 host + 同窗双帧进程 -> 生成 1 条活跃刘海告警
    clock.addTimeInterval(30)
    await store.checkOnce()
    XCTAssertEqual(sampler.hostCallCount, 5)
    XCTAssertEqual(sampler.processCallCount, 2)
    XCTAssertEqual(store.notchAlerts.count, 1)
    XCTAssertEqual(firedAlerts.count, 1)
    let firstID = try XCTUnwrap(store.notchAlerts.first?.id)
    XCTAssertEqual(store.notchAlerts.first?.kinds, [.cpu])
    XCTAssertEqual(store.notchAlerts.first?.topOffenders.first?.displayName, "Xcode")

    // 3. 第三轮 CPU + 上传持续超标：原地合并到同一张活跃卡片（occurrenceCount = 2，新增 upload 维度）
    clock.addTimeInterval(30)
    await store.checkOnce()
    XCTAssertEqual(store.notchAlerts.count, 1)
    XCTAssertEqual(store.notchAlerts.first?.id, firstID)
    XCTAssertEqual(store.notchAlerts.first?.occurrenceCount, 2)
    XCTAssertEqual(store.notchAlerts.first?.kinds, [.cpu, .upload])
    XCTAssertEqual(firedAlerts.count, 2)

    // 4. 用户点击「忽略」：移入 ignoredAlerts，刘海清零，启动 300s 冷却
    store.ignoreAlert(firstID)
    XCTAssertTrue(store.notchAlerts.isEmpty)
    XCTAssertEqual(store.ignoredAlerts.count, 1)

    // 5. 第四轮（+30s < 300s 冷却期，CPU 仍 88%）：冷却静默跳过，不进入 10 秒复核，零进程扫描
    let procCallsBeforeCooled = sampler.processCallCount
    let hostCallsBeforeCooled = sampler.hostCallCount
    clock.addTimeInterval(30)
    await store.checkOnce()
    XCTAssertTrue(store.notchAlerts.isEmpty)
    XCTAssertEqual(sampler.hostCallCount, hostCallsBeforeCooled + 1)
    XCTAssertEqual(sampler.processCallCount, procCallsBeforeCooled)

    // 6. 第五轮（CPU 回落至 15%）：自动清除 CPU 冷却！
    clock.addTimeInterval(30)
    await store.checkOnce()
    XCTAssertTrue(store.notchAlerts.isEmpty)

    // 7. 第六轮（仅再过 30s，CPU 再次持续飙到 95%）：立即经过确认并生成新告警！
    clock.addTimeInterval(30)
    await store.checkOnce()
    XCTAssertEqual(store.notchAlerts.count, 1)
    XCTAssertNotEqual(store.notchAlerts.first?.id, firstID)
    XCTAssertEqual(store.records.count, 2)
  }

  @MainActor
  func testAddToRemindersReconciliationRevokeAndAppStoreFocusCountAndDeepLink() async throws {
    let t0 = PulseHostCPUTicks(user: 100, system: 20, idle: 880, nice: 0)
    let h1 = makeHost(sec: 1, cpuPercent: 0, prevTicks: t0, memUsedGB: 15, totalMemGB: 16)
    let h2 = makeHost(sec: 2, cpuPercent: 10, prevTicks: h1.hostTicks, memUsedGB: 15, totalMemGB: 16)
    let h3 = makeHost(sec: 10, cpuPercent: 12, prevTicks: h2.hostTicks, memUsedGB: 15, totalMemGB: 16)
    let h4 = makeHost(sec: 12, cpuPercent: 12, prevTicks: h3.hostTicks, memUsedGB: 15, totalMemGB: 16)
    let proc1 = PulseProcessSample(
      monotonicNanos: 2_000_000_000,
      coreCount: 4,
      processes: [
        PulseRawProcess(pid: 99, startAbsTime: 1, path: "/Applications/Chrome.app/Contents/MacOS/Chrome", name: "Chrome", cpuTimeNanos: 0, physFootprint: 5 * gb),
      ]
    )
    let proc2 = PulseProcessSample(
      monotonicNanos: 12_000_000_000,
      coreCount: 4,
      processes: [
        PulseRawProcess(pid: 99, startAbsTime: 1, path: "/Applications/Chrome.app/Contents/MacOS/Chrome", name: "Chrome", cpuTimeNanos: 400_000_000, physFootprint: 5 * gb),
      ]
    )
    let sampler = ScriptedPulseSampler(hosts: [h1, h2, h3, h4], processes: [proc1, proc2])

    let remindersBackend = TestMockRemindersBackend.withDefaultMailCalendar()
    let remindersStore = RemindersStore(backend: remindersBackend, defaults: testDefaults)
    await remindersStore.refresh(showToast: false)

    let pulseStore = PulseAlertStore(
      persistence: PulseAlertPersistence(directory: tempDir),
      sampler: sampler,
      sampleWindowNanoseconds: 1_000_000,
      processWindowNanoseconds: 1_000_000,
      sustainConfirmNanoseconds: 1_000_000
    )

    let disk = DiskStore(directory: tempDir)
    let configFile = AppConfigFile(url: tempDir.appendingPathComponent("config.toml"))
    let log = EventLog(directory: tempDir)
    let appStore = AppStore(
      disk: disk,
      configFile: configFile,
      log: log,
      urlSession: AppTestURLProtocol.makeSession(),
      remindersStore: remindersStore,
      mailSource: TestMockMailSource(isRunning: false),
      pulseAlertStore: pulseStore,
      userDefaults: testDefaults
    )

    // 修改偏好设置中的内存阈值与周期，验证实时同步至 pulseAlertStore
    appStore.update {
      $0.pulseMonitorIntervalSeconds = 45
      $0.pulseMemoryThresholdPercent = 88
    }
    XCTAssertEqual(pulseStore.configuration.intervalSeconds, 45)
    XCTAssertEqual(pulseStore.configuration.memoryThresholdPercent, 88)

    // 执行巡检：内存 15/16 = 93.75% >= 88% 且持续超标 -> 推入关注流，totalNotchFocusCount 变为 1
    await pulseStore.checkOnce(manual: true)
    XCTAssertEqual(pulseStore.notchAlerts.count, 1)
    XCTAssertEqual(appStore.totalNotchFocusCount, 1)
    let alert = try XCTUnwrap(pulseStore.notchAlerts.first)

    // 添加到待办事项（预设明天 09:00）
    await pulseStore.addAlertToReminders(
      alertID: alert.id,
      customTodoTitle: "【机能异常】排查 Chrome 内存泄漏",
      duePreset: .tomorrow09,
      remindersStore: remindersStore
    )

    XCTAssertTrue(pulseStore.notchAlerts.isEmpty)
    XCTAssertEqual(appStore.totalNotchFocusCount, 0)
    XCTAssertEqual(pulseStore.addedAlerts.count, 1)
    let createdReminder = try XCTUnwrap(remindersStore.reminders.first)
    XCTAssertEqual(createdReminder.title, "【机能异常】排查 Chrome 内存泄漏")
    XCTAssertTrue(createdReminder.isPulseLink)
    XCTAssertEqual(createdReminder.urlString, "qundao://pulse?alert=\(alert.id)")

    // 验证点击提醒事项上的机能异常深链能自动路由至主窗口「需要关注 → 系统机能 · 异常监控」并选中该记录
    appStore.page = .summary
    appStore.attentionGroupID = nil
    pulseStore.selectedAlertID = nil
    remindersStore.openURL(for: createdReminder.urlString)
    XCTAssertEqual(appStore.page, .attention)
    XCTAssertEqual(appStore.attentionGroupID, AttentionBrowser.pinnedPulseThreadID)
    XCTAssertEqual(pulseStore.selectedAlertID, alert.id)

    // 验证在系统提醒事项中删除该待办后，实时双向对账自动将机能异常退回「暂不处理」（且不重新弹回刘海）
    await remindersStore.deleteReminder(createdReminder.id)
    XCTAssertTrue(pulseStore.addedAlerts.isEmpty)
    XCTAssertEqual(pulseStore.archivedDeferredAlerts.count, 1)
    XCTAssertTrue(pulseStore.notchAlerts.isEmpty)
  }

  @MainActor
  func testBackgroundTimerLoopRunsPeriodicallyAndStopsCleanly() async throws {
    let t0 = PulseHostCPUTicks(user: 100, system: 10, idle: 890, nice: 0)
    let h1 = makeHost(sec: 1, cpuPercent: 0, prevTicks: t0, memUsedGB: 6)
    let h2 = makeHost(sec: 2, cpuPercent: 25, prevTicks: h1.hostTicks, memUsedGB: 6)
    let h3 = makeHost(sec: 12, cpuPercent: 90, prevTicks: h2.hostTicks, memUsedGB: 6)
    let sampler = ScriptedPulseSampler(hosts: [h1, h2, h3])

    let store = PulseAlertStore(
      persistence: PulseAlertPersistence(directory: tempDir),
      configuration: PulseAlertConfiguration(
        enabled: true,
        intervalSeconds: 10,
        cpuEnabled: true,
        cpuThresholdPercent: 80
      ),
      sampler: sampler,
      sampleWindowNanoseconds: 1_000_000,
      processWindowNanoseconds: 1_000_000,
      sustainConfirmNanoseconds: 1_000_000
    )

    store.startBackgroundMonitoring()
    XCTAssertTrue(store.isMonitoringLoopActive)

    let deadline = Date().addingTimeInterval(2.0)
    while store.lastCheckAt == nil && Date() < deadline {
      try await Task.sleep(nanoseconds: 15_000_000)
    }
    XCTAssertNotNil(store.lastCheckAt)

    store.stopBackgroundMonitoring()
    XCTAssertFalse(store.isMonitoringLoopActive)
  }

  @MainActor
  func testSettingsPageHostPinsHeaderAtTopAndScrollsBodyIndependently() throws {
    let remindersBackend = TestMockRemindersBackend.withDefaultMailCalendar()
    let remindersStore = RemindersStore(backend: remindersBackend, defaults: testDefaults)
    let appStore = AppStore(
      disk: DiskStore(directory: tempDir),
      configFile: AppConfigFile(url: tempDir.appendingPathComponent("config.toml")),
      log: EventLog(directory: tempDir),
      urlSession: AppTestURLProtocol.makeSession(),
      remindersStore: remindersStore,
      mailSource: TestMockMailSource(isRunning: false),
      userDefaults: testDefaults
    )

    let container = PageContainerView(store: appStore)
    container.frame = NSRect(x: 0, y: 0, width: 1080, height: 720)
    container.show(.appearance)
    container.layoutSubtreeIfNeeded()

    let mounted = try XCTUnwrap(container.subviews.first as? SettingsPageHostView)
    XCTAssertTrue(mounted.isFlipped)
    XCTAssertEqual(mounted.subviews.count, 2)

    let scrollView = try XCTUnwrap(mounted.subviews.first { $0 is SettingsScrollView } as? SettingsScrollView)
    let headerView = try XCTUnwrap(mounted.subviews.first { !($0 is SettingsScrollView) })

    XCTAssertEqual(headerView.frame.origin.y, 0, accuracy: 0.5)
    XCTAssertGreaterThan(headerView.frame.height, 70)
    XCTAssertEqual(scrollView.frame.origin.y, headerView.frame.maxY, accuracy: 0.5)
    XCTAssertEqual(headerView.frame.height + scrollView.frame.height, 720, accuracy: 0.5)
  }
}
