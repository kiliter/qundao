import XCTest
@testable import QundaoCore

final class SystemPulseTests: XCTestCase {

  // MARK: - 辅助构造方法

  private func makeProcess(
    pid: Int32 = 100,
    startAbsTime: UInt64 = 1_000,
    path: String = "/usr/bin/sample",
    name: String = "sample",
    cpuTimeNanos: UInt64 = 0,
    physFootprint: UInt64 = 0,
    diskBytesRead: UInt64 = 0,
    diskBytesWritten: UInt64 = 0,
    javaArguments: [String]? = nil
  ) -> PulseRawProcess {
    PulseRawProcess(
      pid: pid,
      startAbsTime: startAbsTime,
      path: path,
      name: name,
      cpuTimeNanos: cpuTimeNanos,
      physFootprint: physFootprint,
      diskBytesRead: diskBytesRead,
      diskBytesWritten: diskBytesWritten,
      javaArguments: javaArguments
    )
  }

  private func makeHostSample(
    monotonicNanos: UInt64 = 1_000_000_000,
    user: UInt64 = 100,
    system: UInt64 = 50,
    idle: UInt64 = 850,
    nice: UInt64 = 0,
    memory: PulseMemory = PulseMemory(),
    load1: Double = 1.5,
    coreCount: Int = 8,
    disk: PulseDisk = PulseDisk(totalBytes: 500_000_000_000, availableBytes: 200_000_000_000),
    diskIO: PulseIOCounters? = nil,
    net: PulseNetCounters? = nil
  ) -> PulseHostSample {
    PulseHostSample(
      monotonicNanos: monotonicNanos,
      hostTicks: PulseHostCPUTicks(user: user, system: system, idle: idle, nice: nice),
      memory: memory,
      load1: load1,
      coreCount: coreCount,
      disk: disk,
      diskIO: diskIO,
      net: net
    )
  }

  private func makeProcessSample(
    monotonicNanos: UInt64 = 1_000_000_000,
    coreCount: Int = 4,
    processes: [PulseRawProcess] = []
  ) -> PulseProcessSample {
    PulseProcessSample(
      monotonicNanos: monotonicNanos,
      coreCount: coreCount,
      processes: processes
    )
  }

  // MARK: - 基础模型与格式化

  func testPressureInitMemoryUsedBytesAndFraction() {
    XCTAssertEqual(PulsePressure(sysctlLevel: 1), .normal)
    XCTAssertEqual(PulsePressure(sysctlLevel: 2), .warning)
    XCTAssertEqual(PulsePressure(sysctlLevel: 4), .critical)
    XCTAssertEqual(PulsePressure(sysctlLevel: 0), .normal)
    XCTAssertEqual(PulsePressure(sysctlLevel: 99), .normal)

    let mem = PulseMemory(
      totalBytes: 10_000_000_000,
      appBytes: 5_000_000_000,
      wiredBytes: 2_000_000_000,
      compressedBytes: 1_500_000_000,
      swapUsedBytes: 512_000_000,
      swapTotalBytes: 2_147_483_648,
      pressure: .warning
    )
    XCTAssertEqual(mem.usedBytes, 8_500_000_000)

    let metrics = PulseLiveMetrics(memory: mem)
    XCTAssertEqual(metrics.memoryUsedFraction, 0.85, accuracy: 0.0001)

    let zeroMetrics = PulseLiveMetrics(memory: PulseMemory(totalBytes: 0, appBytes: 100))
    XCTAssertEqual(zeroMetrics.memoryUsedFraction, 0)
  }

  func testFormatBytes() {
    XCTAssertEqual(PulseFormat.bytes(0), "0B")
    XCTAssertEqual(PulseFormat.bytes(512), "512B")
    XCTAssertEqual(PulseFormat.bytes(812 * 1_024), "812K")
    XCTAssertEqual(PulseFormat.bytes(4_500_000), "4.3M")
    XCTAssertEqual(PulseFormat.bytes(46 * 1_048_576), "46M")
    XCTAssertEqual(PulseFormat.bytes(UInt64(4.18 * 1_073_741_824)), "4.18G")
    XCTAssertEqual(PulseFormat.bytes(UInt64(1.5 * 1_099_511_627_776)), "1.50T")
    // 边界进位不应显示 1024K / 1024M
    XCTAssertEqual(PulseFormat.bytes(1_048_575), "1.0M")
    XCTAssertEqual(PulseFormat.bytes(1_073_741_823), "1.00G")
  }

  func testFormatRateAndPercent() {
    XCTAssertEqual(PulseFormat.rate(nil), "--")
    XCTAssertEqual(PulseFormat.rate(-1), "--")
    XCTAssertEqual(PulseFormat.rate(.nan), "--")
    XCTAssertEqual(PulseFormat.rate(.infinity), "--")

    XCTAssertEqual(PulseFormat.rate(0), "0B")
    XCTAssertEqual(PulseFormat.rate(512), "512B")
    XCTAssertEqual(PulseFormat.rate(999), "999B")
    XCTAssertEqual(PulseFormat.rate(1_000), "1.0K")
    XCTAssertEqual(PulseFormat.rate(1.2 * 1_024), "1.2K")
    XCTAssertEqual(PulseFormat.rate(9.94 * 1_024), "9.9K")
    XCTAssertEqual(PulseFormat.rate(9.95 * 1_024), "10K")
    XCTAssertEqual(PulseFormat.rate(86 * 1_024), "86K")
    XCTAssertEqual(PulseFormat.rate(999.4 * 1_024), "999K")
    XCTAssertEqual(PulseFormat.rate(999.5 * 1_024), "1.0M")
    XCTAssertEqual(PulseFormat.rate(1.2 * 1_048_576), "1.2M")
    XCTAssertEqual(PulseFormat.rate(18 * 1_048_576), "18M")
    XCTAssertEqual(PulseFormat.rate(999.5 * 1_048_576), "1.0G")
    XCTAssertEqual(PulseFormat.rate(2.4 * 1_073_741_824), "2.4G")
    XCTAssertEqual(PulseFormat.rate(24 * 1_073_741_824), "24G")
    XCTAssertEqual(PulseFormat.rate(999.5 * 1_073_741_824), "1.0T")

    let samples: [Double] = [
      0, 1, 512, 999, 1_000, 1_023, 1_024, 10_188, 10_189, 1_023_488, 1_024_000,
      1_048_575, 1_048_576, 10_433_331, 1_048_051_712, 1_073_741_824, 1_099_511_627_776,
    ]
    for value in samples {
      XCTAssertLessThanOrEqual(PulseFormat.rate(value).count, 4, "超过 4 字符: \(value)")
    }

    XCTAssertEqual(PulseFormat.percent(nil), "--%")
    XCTAssertEqual(PulseFormat.percent(.nan), "--%")
    XCTAssertEqual(PulseFormat.percent(.infinity), "--%")
    XCTAssertEqual(PulseFormat.percent(0), "0%")
    XCTAssertEqual(PulseFormat.percent(12.4), "12%")
    XCTAssertEqual(PulseFormat.percent(12.6), "13%")
    XCTAssertEqual(PulseFormat.percent(99.6), "100%")
  }

  // MARK: - PulseLive.compute 实时差分计算

  func testPulseLiveFirstFrameAndTimeNotAdvancing() {
    let mem = PulseMemory(totalBytes: 16_000, appBytes: 4_000, wiredBytes: 2_000, compressedBytes: 1_000)
    let disk = PulseDisk(totalBytes: 1_000_000, availableBytes: 400_000)
    let current = makeHostSample(
      monotonicNanos: 10_000_000_000,
      user: 500, system: 200, idle: 9_000, nice: 100,
      memory: mem,
      load1: 3.2,
      coreCount: 10,
      disk: disk,
      diskIO: PulseIOCounters(readBytes: 10_000, writeBytes: 20_000),
      net: PulseNetCounters(rxBytes: 30_000, txBytes: 40_000)
    )

    // 首帧 previous == nil：仅保留实时状态字段，CPU 与速率均为空
    let first = PulseLive.compute(previous: nil, current: current)
    XCTAssertNil(first.cpu)
    XCTAssertNil(first.diskReadBps)
    XCTAssertNil(first.diskWriteBps)
    XCTAssertNil(first.netRxBps)
    XCTAssertNil(first.netTxBps)
    XCTAssertEqual(first.memory, mem)
    XCTAssertEqual(first.disk, disk)
    XCTAssertEqual(first.load1, 3.2)
    XCTAssertEqual(first.coreCount, 10)

    // 时间未推进（== 或 <）同样全部速率和 CPU 为 nil
    let sameTime = makeHostSample(
      monotonicNanos: 10_000_000_000,
      user: 600, system: 250, idle: 9_150, nice: 100,
      diskIO: PulseIOCounters(readBytes: 15_000, writeBytes: 25_000),
      net: PulseNetCounters(rxBytes: 35_000, txBytes: 45_000)
    )
    let stalled = PulseLive.compute(previous: current, current: sameTime)
    XCTAssertNil(stalled.cpu)
    XCTAssertNil(stalled.diskReadBps)
    XCTAssertNil(stalled.diskWriteBps)
    XCTAssertNil(stalled.netRxBps)
    XCTAssertNil(stalled.netTxBps)

    let regressedTime = makeHostSample(
      monotonicNanos: 9_000_000_000,
      user: 600, system: 250, idle: 9_150, nice: 100,
      diskIO: PulseIOCounters(readBytes: 15_000, writeBytes: 25_000),
      net: PulseNetCounters(rxBytes: 35_000, txBytes: 45_000)
    )
    let regressed = PulseLive.compute(previous: current, current: regressedTime)
    XCTAssertNil(regressed.cpu)
    XCTAssertNil(regressed.diskReadBps)
    XCTAssertNil(regressed.netRxBps)
  }

  func testPulseLiveCPUAndRatesAndCounterRegression() {
    let prev = makeHostSample(
      monotonicNanos: 10_000_000_000,
      user: 1_000, system: 500, idle: 8_000, nice: 100,
      diskIO: PulseIOCounters(readBytes: 100_000, writeBytes: 50_000),
      net: PulseNetCounters(rxBytes: 200_000, txBytes: 80_000)
    )
    // Δt = 2.0s; Δuser=320, Δnice=80 => 400/2000 = 20%, Δsystem=200/2000 = 10%, Δidle=1400
    let curr = makeHostSample(
      monotonicNanos: 12_000_000_000,
      user: 1_320, system: 700, idle: 9_400, nice: 180,
      diskIO: PulseIOCounters(readBytes: 500_000, writeBytes: 150_000),
      net: PulseNetCounters(rxBytes: 1_200_000, txBytes: 280_000)
    )

    let metrics = PulseLive.compute(previous: prev, current: curr)
    XCTAssertEqual(metrics.cpu?.userPercent ?? -1, 20.0, accuracy: 0.001)
    XCTAssertEqual(metrics.cpu?.systemPercent ?? -1, 10.0, accuracy: 0.001)
    XCTAssertEqual(metrics.cpu?.totalPercent ?? -1, 30.0, accuracy: 0.001)
    XCTAssertEqual(metrics.diskReadBps ?? -1, 200_000, accuracy: 0.001)
    XCTAssertEqual(metrics.diskWriteBps ?? -1, 50_000, accuracy: 0.001)
    XCTAssertEqual(metrics.netRxBps ?? -1, 500_000, accuracy: 0.001)
    XCTAssertEqual(metrics.netTxBps ?? -1, 100_000, accuracy: 0.001)

    // 任一 CPU tick 回退 -> cpu = nil
    let cpuRegressed = makeHostSample(
      monotonicNanos: 12_000_000_000,
      user: 1_320, system: 700, idle: 9_400, nice: 90,
      diskIO: curr.diskIO,
      net: curr.net
    )
    XCTAssertNil(PulseLive.compute(previous: prev, current: cpuRegressed).cpu)

    // CPU ticks 全无变化（Δtotal == 0） -> cpu = nil
    let cpuZero = makeHostSample(
      monotonicNanos: 12_000_000_000,
      user: 1_000, system: 500, idle: 8_000, nice: 100
    )
    XCTAssertNil(PulseLive.compute(previous: prev, current: cpuZero).cpu)

    // 单个磁盘/网卡计数器回退 -> 仅对应速率为 nil
    let partialRegression = makeHostSample(
      monotonicNanos: 12_000_000_000,
      user: 1_100, system: 600, idle: 8_300, nice: 100,
      diskIO: PulseIOCounters(readBytes: 90_000, writeBytes: 90_000),
      net: PulseNetCounters(rxBytes: 300_000, txBytes: 10_000)
    )
    let regMetrics = PulseLive.compute(previous: prev, current: partialRegression)
    XCTAssertNotNil(regMetrics.cpu)
    XCTAssertNil(regMetrics.diskReadBps)
    XCTAssertEqual(regMetrics.diskWriteBps ?? -1, 20_000, accuracy: 0.001)
    XCTAssertEqual(regMetrics.netRxBps ?? -1, 50_000, accuracy: 0.001)
    XCTAssertNil(regMetrics.netTxBps)

    // net 为 nil -> 网速为 nil
    let nilNetCurr = makeHostSample(
      monotonicNanos: 12_000_000_000,
      user: 1_100, system: 600, idle: 8_300, nice: 100,
      diskIO: curr.diskIO,
      net: nil
    )
    let nilNetMetrics = PulseLive.compute(previous: prev, current: nilNetCurr)
    XCTAssertNil(nilNetMetrics.netRxBps)
    XCTAssertNil(nilNetMetrics.netTxBps)
    XCTAssertNotNil(nilNetMetrics.diskReadBps)
    XCTAssertNil(PulseLive.compute(previous: nilNetCurr, current: curr).netRxBps)
  }

  // MARK: - PulseTopBuilder Top 榜与分组归并

  func testTopBuilderPreviousNilReturnsMemoryOnly() {
    let procs = (1...7).map { idx in
      makeProcess(
        pid: Int32(idx),
        path: "/Applications/App\(idx).app/Contents/MacOS/App\(idx)",
        name: "App\(idx)",
        cpuTimeNanos: UInt64(idx) * 100_000_000,
        physFootprint: UInt64(idx) * 100_000_000,
        diskBytesRead: UInt64(idx) * 1_000,
        diskBytesWritten: UInt64(idx) * 2_000
      )
    }
    let current = makeProcessSample(monotonicNanos: 2_000_000_000, coreCount: 4, processes: procs)
    let top = PulseTopBuilder.build(
      previous: nil,
      current: current,
      hostCPU: PulseCPU(userPercent: 20, systemPercent: 10)
    )

    XCTAssertTrue(top.cpu.isEmpty)
    XCTAssertTrue(top.disk.isEmpty)
    XCTAssertNil(top.invisibleCPUPercent)
    XCTAssertEqual(top.visibleProcessCount, 7)
    XCTAssertEqual(top.memory.map(\.displayName), ["App7", "App6", "App5", "App4", "App3"])
    XCTAssertTrue(top.memory.allSatisfy { $0.cpuPercent == nil && $0.readBps == nil && $0.writeBps == nil })
  }

  func testTopBuilderChromeGroupingPidReuseRankingsAndInvisibleCPU() {
    // Δt = 1s, coreCount = 4 => 容量 4s = 4_000_000_000 ns
    let previous = makeProcessSample(
      monotonicNanos: 10_000_000_000,
      coreCount: 4,
      processes: [
        makeProcess(
          pid: 10, startAbsTime: 100,
          path: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
          name: "Google Chrome",
          cpuTimeNanos: 1_000_000_000, physFootprint: 500_000_000,
          diskBytesRead: 1_000, diskBytesWritten: 2_000
        ),
        makeProcess(
          pid: 11, startAbsTime: 101,
          path: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper",
          name: "Google Chrome Helper",
          cpuTimeNanos: 500_000_000, physFootprint: 400_000_000,
          diskBytesRead: 3_000, diskBytesWritten: 4_000
        ),
        // pid 20：复用 PID（startAbsTime 改变），应计 0 增量
        makeProcess(
          pid: 20, startAbsTime: 200,
          path: "/usr/bin/curl", name: "curl",
          cpuTimeNanos: 100_000_000, physFootprint: 50_000_000,
          diskBytesRead: 50_000, diskBytesWritten: 50_000
        ),
        // 其他 5 个应用以测试截断 5 条和过滤 0 写盘项
        makeProcess(pid: 31, startAbsTime: 301, path: "/Applications/AppA.app/Contents/MacOS/AppA", name: "AppA", cpuTimeNanos: 100_000_000, physFootprint: 300_000_000, diskBytesRead: 5_000, diskBytesWritten: 0),
        makeProcess(pid: 32, startAbsTime: 302, path: "/Applications/AppB.app/Contents/MacOS/AppB", name: "AppB", cpuTimeNanos: 100_000_000, physFootprint: 250_000_000, diskBytesRead: 0, diskBytesWritten: 4_000),
        makeProcess(pid: 33, startAbsTime: 303, path: "/Applications/AppC.app/Contents/MacOS/AppC", name: "AppC", cpuTimeNanos: 100_000_000, physFootprint: 200_000_000, diskBytesRead: 1_000, diskBytesWritten: 1_000),
        makeProcess(pid: 34, startAbsTime: 304, path: "/Applications/AppD.app/Contents/MacOS/AppD", name: "AppD", cpuTimeNanos: 100_000_000, physFootprint: 150_000_000, diskBytesRead: 500, diskBytesWritten: 500),
        makeProcess(pid: 35, startAbsTime: 305, path: "/Applications/AppE.app/Contents/MacOS/AppE", name: "AppE", cpuTimeNanos: 100_000_000, physFootprint: 100_000_000, diskBytesRead: 100, diskBytesWritten: 100),
        makeProcess(pid: 36, startAbsTime: 306, path: "/usr/libexec/IdleTool", name: "IdleTool", cpuTimeNanos: 100_000_000, physFootprint: 800_000_000, diskBytesRead: 999, diskBytesWritten: 999),
      ]
    )

    // Chrome: +0.6s + 0.2s = 0.8s / 4s = 20%, read +10_000 B/s, write +20_000 B/s
    // AppA..AppE CPU 依次: 8%, 6%, 4%, 2%, 1% (合计可见 CPU = 20 + 8 + 6 + 4 + 2 + 1 = 41%)
    // curl (PID 复用) 与 IdleTool (无增长) 为 0% 且 0 读写速率
    let current = makeProcessSample(
      monotonicNanos: 11_000_000_000,
      coreCount: 4,
      processes: [
        makeProcess(
          pid: 10, startAbsTime: 100,
          path: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
          name: "Google Chrome",
          cpuTimeNanos: 1_600_000_000, physFootprint: 500_000_000,
          diskBytesRead: 6_000, diskBytesWritten: 12_000
        ),
        makeProcess(
          pid: 11, startAbsTime: 101,
          path: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper",
          name: "Google Chrome Helper",
          cpuTimeNanos: 700_000_000, physFootprint: 400_000_000,
          diskBytesRead: 8_000, diskBytesWritten: 14_000
        ),
        makeProcess(
          pid: 20, startAbsTime: 999,
          path: "/usr/bin/curl", name: "curl",
          cpuTimeNanos: 900_000_000, physFootprint: 50_000_000,
          diskBytesRead: 900_000, diskBytesWritten: 900_000
        ),
        makeProcess(pid: 31, startAbsTime: 301, path: "/Applications/AppA.app/Contents/MacOS/AppA", name: "AppA", cpuTimeNanos: 420_000_000, physFootprint: 300_000_000, diskBytesRead: 10_000, diskBytesWritten: 0),
        makeProcess(pid: 32, startAbsTime: 302, path: "/Applications/AppB.app/Contents/MacOS/AppB", name: "AppB", cpuTimeNanos: 340_000_000, physFootprint: 250_000_000, diskBytesRead: 0, diskBytesWritten: 8_000),
        makeProcess(pid: 33, startAbsTime: 303, path: "/Applications/AppC.app/Contents/MacOS/AppC", name: "AppC", cpuTimeNanos: 260_000_000, physFootprint: 200_000_000, diskBytesRead: 3_000, diskBytesWritten: 3_000),
        makeProcess(pid: 34, startAbsTime: 304, path: "/Applications/AppD.app/Contents/MacOS/AppD", name: "AppD", cpuTimeNanos: 180_000_000, physFootprint: 150_000_000, diskBytesRead: 1_500, diskBytesWritten: 500),
        makeProcess(pid: 35, startAbsTime: 305, path: "/Applications/AppE.app/Contents/MacOS/AppE", name: "AppE", cpuTimeNanos: 140_000_000, physFootprint: 100_000_000, diskBytesRead: 100, diskBytesWritten: 100),
        makeProcess(pid: 36, startAbsTime: 306, path: "/usr/libexec/IdleTool", name: "IdleTool", cpuTimeNanos: 100_000_000, physFootprint: 800_000_000, diskBytesRead: 999, diskBytesWritten: 999),
      ]
    )

    let top = PulseTopBuilder.build(
      previous: previous,
      current: current,
      hostCPU: PulseCPU(userPercent: 30, systemPercent: 17)
    )

    XCTAssertEqual(top.visibleProcessCount, 9)

    // CPU Top 5
    XCTAssertEqual(top.cpu.count, 5)
    XCTAssertEqual(top.cpu.map(\.displayName), ["Google Chrome", "AppA", "AppB", "AppC", "AppD"])
    let chrome = top.cpu[0]
    XCTAssertEqual(chrome.id, "app:/Applications/Google Chrome.app")
    XCTAssertEqual(chrome.bundlePath, "/Applications/Google Chrome.app")
    XCTAssertEqual(chrome.processCount, 2)
    XCTAssertEqual(chrome.cpuPercent ?? -1, 20.0, accuracy: 0.001)
    XCTAssertEqual(chrome.readBps ?? -1, 10_000, accuracy: 0.001)
    XCTAssertEqual(chrome.writeBps ?? -1, 20_000, accuracy: 0.001)

    // Memory Top 5（IdleTool 为 .process，bundlePath 应为 nil）
    XCTAssertEqual(top.memory.count, 5)
    XCTAssertEqual(top.memory.map(\.displayName), ["Google Chrome", "IdleTool", "AppA", "AppB", "AppC"])
    XCTAssertNil(top.memory[1].bundlePath)

    // Disk Top 5：过滤掉 0 速率的 curl 与 IdleTool，剩余 6 个按 read+write 降序取前 5（AppE 速率 0 被排到第 6 截掉）
    XCTAssertEqual(top.disk.count, 5)
    XCTAssertEqual(top.disk.map(\.displayName), ["Google Chrome", "AppA", "AppB", "AppC", "AppD"])

    // 不可见 CPU = 47% - 41% = 6%
    XCTAssertEqual(top.invisibleCPUPercent ?? -1, 6.0, accuracy: 0.001)

    // < 1.0% 归 nil（41.5% - 41% = 0.5%）
    let smallGapTop = PulseTopBuilder.build(
      previous: previous,
      current: current,
      hostCPU: PulseCPU(userPercent: 31.5, systemPercent: 10.0)
    )
    XCTAssertNil(smallGapTop.invisibleCPUPercent)

    // hostCPU == nil -> invisibleCPUPercent = nil
    let noHostTop = PulseTopBuilder.build(previous: previous, current: current, hostCPU: nil)
    XCTAssertNil(noHostTop.invisibleCPUPercent)
  }

  func testTopBuilderFiltersAllZeroDiskEntries() {
    let previous = makeProcessSample(
      monotonicNanos: 1_000_000_000,
      coreCount: 4,
      processes: [
        makeProcess(pid: 1, startAbsTime: 1, path: "/bin/zsh", name: "zsh", diskBytesRead: 100, diskBytesWritten: 200)
      ]
    )
    let current = makeProcessSample(
      monotonicNanos: 2_000_000_000,
      coreCount: 4,
      processes: [
        makeProcess(pid: 1, startAbsTime: 1, path: "/bin/zsh", name: "zsh", diskBytesRead: 100, diskBytesWritten: 200)
      ]
    )
    let top = PulseTopBuilder.build(previous: previous, current: current, hostCPU: nil)
    XCTAssertTrue(top.disk.isEmpty)
    XCTAssertEqual(top.cpu.count, 1)
    XCTAssertEqual(top.cpu[0].cpuPercent ?? -1, 0, accuracy: 0.001)
  }

  // MARK: - PulseRing

  func testPulseRingFIFOAndRemoveAll() {
    var ring = PulseRing()
    XCTAssertEqual(ring.capacity, 60)
    for i in 1...65 {
      ring.append(Double(i))
    }
    XCTAssertEqual(ring.values.count, 60)
    XCTAssertEqual(ring.values.first, 6)
    XCTAssertEqual(ring.values.last, 65)

    ring.removeAll()
    XCTAssertTrue(ring.values.isEmpty)
    XCTAssertEqual(ring.capacity, 60)

    var minRing = PulseRing(capacity: 0)
    XCTAssertEqual(minRing.capacity, 1)
    minRing.append(10)
    minRing.append(20)
    XCTAssertEqual(minRing.values, [20])
  }

  // MARK: - Java 参数解析与服务组归类

  func testJavaArgsParsing() {
    XCTAssertEqual(
      PulseJavaArgs.mainClass([
        "/Library/Java/JavaVirtualMachines/jdk-21.jdk/Contents/Home/bin/java",
        "-Xms512m",
        "-Xmx4g",
        "-cp",
        "/tmp/a.jar:/tmp/b.jar",
        "-Denv=prod",
        "org.gradle.launcher.daemon.bootstrap.GradleDaemon",
        "--foreground",
      ]),
      "org.gradle.launcher.daemon.bootstrap.GradleDaemon"
    )
    XCTAssertEqual(
      PulseJavaArgs.maxHeap(["/usr/bin/java", "-Xmx1g", "-Xmx4g", "com.example.App"]),
      "-Xmx4g"
    )
    XCTAssertNil(PulseJavaArgs.maxHeap(["/usr/bin/java", "-Xms1g", "com.example.App"]))

    XCTAssertEqual(
      PulseJavaArgs.mainClass([
        "java", "-classpath", "lib.jar", "--class-path", "more.jar", "-p", "/mods",
        "--module-path", "/m2", "com.acme.Server",
      ]),
      "com.acme.Server"
    )
    XCTAssertEqual(
      PulseJavaArgs.mainClass(["java", "-Xmx2g", "-jar", "/opt/services/order-worker.jar", "--port", "8080"]),
      "order-worker.jar"
    )
    XCTAssertEqual(
      PulseJavaArgs.mainClass(["java", "-p", "/mods", "-m", "com.acme.mod/com.acme.Main"]),
      "com.acme.Main"
    )
    XCTAssertEqual(
      PulseJavaArgs.mainClass(["java", "-m", "mod/Main"]),
      "Main"
    )
    XCTAssertNil(PulseJavaArgs.mainClass(["/usr/bin/java", "-version"]))
    XCTAssertNil(PulseJavaArgs.mainClass([]))
  }

  func testCoalitionClassificationOrder() {
    // 1. 嵌套 .app 取第一个 .app
    let chromeHelper = PulseCoalition.classify(
      path: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/130/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper",
      name: "Google Chrome Helper",
      javaArguments: nil
    )
    XCTAssertEqual(chromeHelper.id, "app:/Applications/Google Chrome.app")
    XCTAssertEqual(chromeHelper.displayName, "Google Chrome")
    XCTAssertEqual(chromeHelper.kind, .app)
    XCTAssertNil(chromeHelper.detail)

    // .app 内嵌套的 .xpc 仍归属外层 .app
    let appXpc = PulseCoalition.classify(
      path: "/Applications/Xcode.app/Contents/XPCServices/com.apple.dt.SKAgent.xpc/Contents/MacOS/com.apple.dt.SKAgent",
      name: "com.apple.dt.SKAgent",
      javaArguments: nil
    )
    XCTAssertEqual(appXpc.id, "app:/Applications/Xcode.app")
    XCTAssertEqual(appXpc.kind, .app)

    // 2. 无外层 .app 的 .xpc / .appex（取最后一个）
    let nestedXpc = PulseCoalition.classify(
      path: "/System/Library/ExtensionKit/MyExt.appex/Contents/XPCServices/Worker.xpc/Contents/MacOS/Worker",
      name: "Worker",
      javaArguments: nil
    )
    XCTAssertEqual(nestedXpc.id, "xpc:/System/Library/ExtensionKit/MyExt.appex/Contents/XPCServices/Worker.xpc")
    XCTAssertEqual(nestedXpc.displayName, "Worker (.xpc)")
    XCTAssertEqual(nestedXpc.kind, .xpc)

    let appex = PulseCoalition.classify(
      path: "/System/Library/PrivateFrameworks/Foo.appex/Contents/MacOS/Foo",
      name: "Foo",
      javaArguments: nil
    )
    XCTAssertEqual(appex.id, "xpc:/System/Library/PrivateFrameworks/Foo.appex")
    XCTAssertEqual(appex.displayName, "Foo (.appex)")
    XCTAssertEqual(appex.kind, .xpc)

    // 3. Java
    let javaProc = PulseCoalition.classify(
      path: "/opt/homebrew/opt/openjdk/libexec/openjdk.jdk/Contents/Home/bin/java",
      name: "java",
      javaArguments: ["java", "-Xmx4g", "org.apache.kafka.Kafka"]
    )
    XCTAssertEqual(javaProc.id, "java:org.apache.kafka.Kafka")
    XCTAssertEqual(javaProc.displayName, "Java · Kafka")
    XCTAssertEqual(javaProc.kind, .java)
    XCTAssertEqual(javaProc.detail, "-Xmx4g")

    let javaJar = PulseCoalition.classify(
      path: "/usr/bin/java",
      name: "java",
      javaArguments: ["java", "-jar", "/opt/app/gateway.jar"]
    )
    XCTAssertEqual(javaJar.id, "java:gateway.jar")
    XCTAssertEqual(javaJar.displayName, "Java · gateway.jar")
    XCTAssertEqual(javaJar.kind, .java)

    // 无主类的 java 回退普通进程
    let bareJava = PulseCoalition.classify(path: "/usr/bin/java", name: "java", javaArguments: nil)
    XCTAssertEqual(bareJava.kind, .process)
    XCTAssertEqual(bareJava.displayName, "java")

    // 4. 普通进程（有路径 / 无路径）
    let daemon = PulseCoalition.classify(path: "/usr/libexec/mds_stores", name: "mds_stores", javaArguments: nil)
    XCTAssertEqual(daemon.id, "proc:/usr/libexec/mds_stores")
    XCTAssertEqual(daemon.displayName, "mds_stores")
    XCTAssertEqual(daemon.kind, .process)

    let pathless = PulseCoalition.classify(path: "", name: "kernel_task", javaArguments: nil)
    XCTAssertEqual(pathless.id, "proc:kernel_task")
    XCTAssertEqual(pathless.displayName, "kernel_task")
    XCTAssertEqual(pathless.kind, .process)
  }

  // MARK: - Preferences 网卡配置持久化兼容性

  func testPreferencesPulseNetworkInterfaceCodableRoundTripAndLegacyFallback() throws {
    var prefs = Preferences()
    XCTAssertNil(prefs.pulseNetworkInterface)

    prefs.pulseNetworkInterface = "en0"
    let encoded = try JSONEncoder().encode(prefs)
    let decoded = try JSONDecoder().decode(Preferences.self, from: encoded)
    XCTAssertEqual(decoded.pulseNetworkInterface, "en0")

    // 模拟旧版 JSON 缺失 pulseNetworkInterface 字段时应安全解码为 nil
    var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    object.removeValue(forKey: "pulseNetworkInterface")
    let legacyData = try JSONSerialization.data(withJSONObject: object)
    let legacyDecoded = try JSONDecoder().decode(Preferences.self, from: legacyData)
    XCTAssertNil(legacyDecoded.pulseNetworkInterface)
  }
}
