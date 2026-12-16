import Foundation
import XCTest
@testable import QundaoCore

final class PulseAlertCoreTests: XCTestCase {
  private let mb: UInt64 = 1_048_576
  private var gb: UInt64 { 1_024 * mb }

  func testPreferencesBackwardCompatibilityAndThresholdClamping() throws {
    // 模拟升级前的旧版 Preferences JSON（无任何 pulseMonitor / Threshold 字段）
    let legacyJSON = """
    {
      "accountID": "wx_acc_1",
      "selectedGroups": ["g1@chatroom"],
      "groupsInitialized": true,
      "semanticEnabled": true,
      "names": ["小林"],
      "keywords": ["上线"],
      "model": "gpt-5.4",
      "reasoning": "",
      "intervalMinutes": 15,
      "aiEnabled": true,
      "immediateMentions": true,
      "notifications": false,
      "hideNotificationText": true,
      "hover": true,
      "autoExpand": true,
      "autoStart": false
    }
    """
    let decoded = try JSONDecoder().decode(Preferences.self, from: Data(legacyJSON.utf8))
    XCTAssertTrue(decoded.isPulseMonitorEnabled)
    XCTAssertEqual(decoded.effectivePulseMonitorIntervalSeconds, 60)
    XCTAssertTrue(decoded.isPulseCPUAlertEnabled)
    XCTAssertEqual(decoded.effectivePulseCPUThresholdPercent, 80.0, accuracy: 0.001)
    XCTAssertTrue(decoded.isPulseMemoryAlertEnabled)
    XCTAssertEqual(decoded.effectivePulseMemoryThresholdPercent, 90.0, accuracy: 0.001)
    XCTAssertTrue(decoded.isPulseUploadAlertEnabled)
    XCTAssertEqual(decoded.effectivePulseUploadThresholdMBps, 5.0, accuracy: 0.001)
    XCTAssertEqual(decoded.effectivePulseUploadThresholdBps, 5.0 * 1_048_576.0, accuracy: 1.0)

    // 验证极端配置值自动钳制到合法边界
    var custom = decoded
    custom.pulseMonitorEnabled = false
    custom.pulseMonitorIntervalSeconds = 2
    custom.pulseCPUThresholdPercent = 150
    custom.pulseMemoryThresholdPercent = 10
    custom.pulseUploadThresholdMBps = -3
    custom.pulseNetworkInterface = " en0 "

    let cfg = custom.pulseAlertConfiguration
    XCTAssertFalse(cfg.enabled)
    XCTAssertEqual(cfg.intervalSeconds, 10)
    XCTAssertEqual(cfg.cpuThresholdPercent, 100.0)
    XCTAssertEqual(cfg.memoryThresholdPercent, 30.0)
    XCTAssertEqual(cfg.uploadThresholdMBps, 0.05)
    XCTAssertEqual(cfg.normalizedNetworkInterface, "en0")

    custom.pulseMonitorIntervalSeconds = 99_999
    custom.pulseUploadThresholdMBps = 9_999
    XCTAssertEqual(custom.effectivePulseMonitorIntervalSeconds, 3600)
    XCTAssertEqual(custom.effectivePulseUploadThresholdMBps, 1000.0)
  }

  func testEvaluatorSingleAndCombinedThresholdsAndUnselectedInterfaceGuard() {
    let normalMetrics = PulseLiveMetrics(
      cpu: PulseCPU(userPercent: 25, systemPercent: 10),
      load1: 2.1,
      coreCount: 8,
      memory: PulseMemory(
        totalBytes: 16 * gb,
        appBytes: 6 * gb,
        wiredBytes: 2 * gb,
        compressedBytes: 1 * gb,
        swapUsedBytes: 0,
        swapTotalBytes: 2 * gb,
        pressure: .normal
      ),
      disk: PulseDisk(totalBytes: 500 * gb, availableBytes: 250 * gb),
      netRxBps: 2 * Double(mb),
      netTxBps: 1.5 * Double(mb)
    )

    let defaultCfg = PulseAlertConfiguration(
      enabled: true,
      intervalSeconds: 30,
      networkInterface: "en0",
      cpuEnabled: true,
      cpuThresholdPercent: 80,
      memoryEnabled: true,
      memoryThresholdPercent: 85,
      uploadEnabled: true,
      uploadThresholdMBps: 4.0
    )

    // 1. 全部低于阈值 -> nil
    XCTAssertNil(PulseAlertEvaluator.evaluate(metrics: normalMetrics, config: defaultCfg))

    // 2. 上传超过阈值，但未选择监控网卡 -> 安全跳过不触发
    var highUploadMetrics = normalMetrics
    highUploadMetrics.netTxBps = 12.0 * Double(mb)
    var noIfCfg = defaultCfg
    noIfCfg.networkInterface = nil
    XCTAssertNil(PulseAlertEvaluator.evaluate(metrics: highUploadMetrics, config: noIfCfg))

    // 选择网卡 en0 后上传超阈值正常触发
    let uploadEval = PulseAlertEvaluator.evaluate(
      metrics: highUploadMetrics,
      config: defaultCfg,
      deltaTxBytes: 360 * mb,
      windowSeconds: 30
    )
    XCTAssertNotNil(uploadEval)
    XCTAssertEqual(uploadEval?.kinds, [.upload])
    XCTAssertTrue(uploadEval?.title.contains("上传流量异常") == true)
    XCTAssertTrue(uploadEval?.summary.contains("en0") == true)
    XCTAssertTrue(uploadEval?.summary.contains("360M") == true)

    // 3. CPU + 内存 + 上传三项同时超阈值，且附带 Top 进程信息
    let overloadedMetrics = PulseLiveMetrics(
      cpu: PulseCPU(userPercent: 68, systemPercent: 24),
      load1: 14.5,
      coreCount: 10,
      memory: PulseMemory(
        totalBytes: 16 * gb,
        appBytes: 10 * gb,
        wiredBytes: 3 * gb,
        compressedBytes: 2 * gb,
        swapUsedBytes: 1 * gb,
        swapTotalBytes: 4 * gb,
        pressure: .warning
      ),
      disk: normalMetrics.disk,
      netRxBps: 1 * Double(mb),
      netTxBps: 8.5 * Double(mb)
    )
    let top = PulseTop(
      cpu: [
        PulseAppStat(id: "app:/Applications/Xcode.app", displayName: "Xcode", kind: .app, processCount: 4, cpuPercent: 64.3, footprintBytes: 4 * gb),
      ],
      memory: [
        PulseAppStat(id: "app:/Applications/Docker.app", displayName: "Docker", kind: .app, processCount: 2, cpuPercent: 5.0, footprintBytes: 6 * gb),
      ],
      disk: []
    )
    let combined = PulseAlertEvaluator.evaluate(
      metrics: overloadedMetrics,
      config: defaultCfg,
      top: top,
      deltaTxBytes: 255 * mb,
      windowSeconds: 30
    )
    XCTAssertEqual(combined?.triggers.map(\.kind), [.cpu, .memory, .upload])
    XCTAssertEqual(combined?.topOffenders.map(\.displayName), ["Xcode", "Docker"])
    XCTAssertTrue(combined?.summary.contains("Xcode") == true)
    XCTAssertTrue(combined?.suggestedTodoTitle.hasPrefix("【机能异常】") == true)

    // 4. 单项开关关闭后，不再报告已关闭的维度
    var cpuOnlyCfg = defaultCfg
    cpuOnlyCfg.memoryEnabled = false
    cpuOnlyCfg.uploadEnabled = false
    let cpuOnlyEval = PulseAlertEvaluator.evaluate(metrics: overloadedMetrics, config: cpuOnlyCfg, top: top)
    XCTAssertEqual(cpuOnlyEval?.triggers.map(\.kind), [.cpu])
    XCTAssertTrue(cpuOnlyEval?.suggestedTodoTitle.contains("Xcode") == true)
  }

  func testPulseDeepLinkBuilderAndReminderItemRecognition() {
    let alertID = "alert-2026-12-16_01"
    let urlString = PulseDeepLinkBuilder.buildURLString(alertID: alertID)
    XCTAssertEqual(urlString, "qundao://pulse?alert=alert-2026-12-16_01")
    XCTAssertEqual(PulseDeepLinkBuilder.parse(urlString), alertID)
    XCTAssertNil(PulseDeepLinkBuilder.parse("qundao://wechat?account=a&group=g&record=r"))
    XCTAssertNil(PulseDeepLinkBuilder.parse("qundao://pulse?alert="))
    XCTAssertNil(PulseDeepLinkBuilder.parse("https://example.com"))

    let reminder = ReminderItem(
      id: "rem-1",
      calendarId: "cal-1",
      title: "【机能异常】排查 CPU",
      urlString: urlString
    )
    XCTAssertTrue(reminder.isPulseLink)
    XCTAssertFalse(reminder.isMailLink)
    XCTAssertFalse(reminder.isWeChatLink)
  }

  func testPulseAlertPersistenceRoundTripAndDelete() throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("qundao-pulse-persistence-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let persistence = PulseAlertPersistence(directory: dir)
    let trigger = PulseAnomalyTrigger(
      kind: .cpu,
      measuredValue: 91.0,
      thresholdValue: 80.0,
      formattedMeasured: "91%",
      formattedThreshold: "80%",
      detailText: "用户 70% · 系统 21%"
    )
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)
    let r1 = PulseAlertRecord(
      id: "a1",
      detectedAt: t0,
      updatedAt: t0,
      occurrenceCount: 1,
      triggers: [trigger],
      title: "CPU 负载异常（91%）",
      summary: "CPU 达 91%",
      suggestedTodoTitle: "【机能异常】排查 CPU"
    )
    var r2 = r1
    r2.id = "a2"
    r2.updatedAt = t0.addingTimeInterval(30)
    r2.lifecycleState = .ignored

    try persistence.upsertBatch([r1, r2])
    let loaded = try persistence.loadAll()
    XCTAssertEqual(loaded.map(\.id), ["a2", "a1"])
    XCTAssertTrue(loaded[1].isVisibleInNotch)
    XCTAssertFalse(loaded[0].isVisibleInNotch)
    XCTAssertEqual(loaded[0].lifecycleState, .ignored)

    try persistence.delete(id: "a1")
    let afterDelete = try persistence.loadAll()
    XCTAssertEqual(afterDelete.map(\.id), ["a2"])
  }

  func testPulseTopBuilderCapturesNewlySpawnedProcessesInWindowAndEvaluatorSurfacesSystemDaemons() throws {
    // 窗口起点 t = 10s，终点 t = 20s（dt = 10s，8 核总容量 = 80s CPU 时间）
    let prev = PulseProcessSample(
      monotonicNanos: 10_000_000_000,
      coreCount: 8,
      processes: [
        PulseRawProcess(
          pid: 100,
          startAbsTime: 10,
          path: "/Applications/Xcode.app/Contents/MacOS/Xcode",
          name: "Xcode",
          cpuTimeNanos: 5_000_000_000,
          physFootprint: 2 * gb,
          startUptimeNanos: 2_000_000_000
        ),
      ]
    )

    let curr = PulseProcessSample(
      monotonicNanos: 20_000_000_000,
      coreCount: 8,
      processes: [
        // 原有主进程在 10s 内增加 4s CPU 时间（占 8 核的 5%）
        PulseRawProcess(
          pid: 100,
          startAbsTime: 10,
          path: "/Applications/Xcode.app/Contents/MacOS/Xcode",
          name: "Xcode",
          cpuTimeNanos: 9_000_000_000,
          physFootprint: 2 * gb,
          startUptimeNanos: 2_000_000_000
        ),
        // 窗口内（t = 12s）新派生的 4 个 swift-frontend 编译子进程，各消耗 12s CPU（合计 48s = 8 核的 60%）
        PulseRawProcess(
          pid: 201,
          startAbsTime: 120,
          path: "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend",
          name: "swift-frontend",
          cpuTimeNanos: 12_000_000_000,
          physFootprint: 512 * mb,
          startUptimeNanos: 12_000_000_000
        ),
        PulseRawProcess(
          pid: 202,
          startAbsTime: 121,
          path: "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend",
          name: "swift-frontend",
          cpuTimeNanos: 12_000_000_000,
          physFootprint: 512 * mb,
          startUptimeNanos: 12_000_000_000
        ),
        PulseRawProcess(
          pid: 203,
          startAbsTime: 122,
          path: "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend",
          name: "swift-frontend",
          cpuTimeNanos: 12_000_000_000,
          physFootprint: 512 * mb,
          startUptimeNanos: 12_000_000_000
        ),
        PulseRawProcess(
          pid: 204,
          startAbsTime: 123,
          path: "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend",
          name: "swift-frontend",
          cpuTimeNanos: 12_000_000_000,
          physFootprint: 512 * mb,
          startUptimeNanos: 12_000_000_000
        ),
        // 防护校验：启动时间早于窗口起点（t = 3s < 10s）但未出现在 prev 中的旧进程，绝不能将历史累计 CPU 误算进当前窗口
        PulseRawProcess(
          pid: 305,
          startAbsTime: 30,
          path: "/usr/libexec/old_daemon",
          name: "old_daemon",
          cpuTimeNanos: 40_000_000_000,
          physFootprint: 64 * mb,
          startUptimeNanos: 3_000_000_000
        ),
      ]
    )

    let hostCPU = PulseCPU(userPercent: 70, systemPercent: 25) // 合计 95%
    let top = PulseTopBuilder.build(previous: prev, current: curr, hostCPU: hostCPU)

    let xcodeStat = try XCTUnwrap(top.cpu.first)
    XCTAssertEqual(xcodeStat.displayName, "Xcode")
    XCTAssertEqual(xcodeStat.bundlePath, "/Applications/Xcode.app")
    XCTAssertEqual(xcodeStat.processCount, 5)
    XCTAssertEqual(xcodeStat.cpuPercent ?? 0, 65.0, accuracy: 0.1)
    XCTAssertEqual(top.cpu.first(where: { $0.displayName == "old_daemon" })?.cpuPercent ?? 0, 0.0, accuracy: 0.001)
    XCTAssertEqual(top.invisibleCPUPercent ?? 0, 30.0, accuracy: 0.1)

    let metrics = PulseLiveMetrics(
      cpu: hostCPU,
      load1: 18.4,
      coreCount: 8,
      memory: PulseMemory(
        totalBytes: 16 * gb,
        appBytes: 6 * gb,
        wiredBytes: 2 * gb,
        compressedBytes: 0,
        swapUsedBytes: 0,
        swapTotalBytes: 2 * gb,
        pressure: .normal
      ),
      disk: PulseDisk(totalBytes: 500 * gb, availableBytes: 250 * gb),
      netRxBps: nil,
      netTxBps: nil
    )
    let cfg = PulseAlertConfiguration(
      enabled: true,
      intervalSeconds: 30,
      cpuEnabled: true,
      cpuThresholdPercent: 80,
      memoryEnabled: false,
      uploadEnabled: false
    )
    let eval = PulseAlertEvaluator.evaluate(metrics: metrics, config: cfg, top: top)
    XCTAssertNotNil(eval)
    XCTAssertEqual(eval?.topOffenders.count, 2)
    XCTAssertEqual(eval?.topOffenders.first?.displayName, "Xcode")
    XCTAssertEqual(eval?.topOffenders.first?.bundlePath, "/Applications/Xcode.app")
    XCTAssertEqual(eval?.topOffenders.first?.cpuPercent ?? 0, 65.0, accuracy: 0.1)
    XCTAssertEqual(eval?.topOffenders.last?.displayName, "系统与内核守护进程")
    XCTAssertEqual(eval?.topOffenders.last?.kindRaw, "system")
    XCTAssertEqual(eval?.topOffenders.last?.cpuPercent ?? 0, 30.0, accuracy: 0.1)
  }
}
