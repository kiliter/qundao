import Darwin
import Foundation
import QundaoCore
import XCTest
@testable import Qundao

private final class MockSystemPulseSampler: SystemPulseSampling, @unchecked Sendable {
  private let lock = NSLock()
  private var queuedHosts: [PulseHostSample]
  private let fallbackHost: PulseHostSample
  private var queuedProcs: [PulseProcessSample]
  private let fallbackProc: PulseProcessSample
  private var netProvider: @Sendable (String?, Int) -> PulseNetCounters?

  private(set) var hostCallCount = 0
  private(set) var processCallCount = 0
  private(set) var recordedInterfaces: [String?] = []

  init(
    hosts: [PulseHostSample],
    fallbackHost: PulseHostSample? = nil,
    processes: [PulseProcessSample] = [],
    fallbackProc: PulseProcessSample? = nil,
    netProvider: @escaping @Sendable (String?, Int) -> PulseNetCounters? = { iface, callIndex in
      guard let iface, !iface.isEmpty else { return nil }
      return PulseNetCounters(
        rxBytes: UInt64(callIndex) * 1_000,
        txBytes: UInt64(callIndex) * 500
      )
    }
  ) {
    self.queuedHosts = hosts
    self.fallbackHost = fallbackHost ?? hosts.last ?? PulseHostSample()
    self.queuedProcs = processes
    self.fallbackProc = fallbackProc ?? processes.last ?? PulseProcessSample()
    self.netProvider = netProvider
  }

  func enqueueHosts(_ samples: [PulseHostSample]) {
    lock.lock()
    queuedHosts.append(contentsOf: samples)
    lock.unlock()
  }

  func enqueueProcesses(_ samples: [PulseProcessSample]) {
    lock.lock()
    queuedProcs.append(contentsOf: samples)
    lock.unlock()
  }

  func setNetProvider(_ provider: @escaping @Sendable (String?, Int) -> PulseNetCounters?) {
    lock.lock()
    netProvider = provider
    lock.unlock()
  }

  func sampleHost(networkInterface: String?) -> PulseHostSample {
    lock.lock()
    hostCallCount += 1
    let idx = hostCallCount
    recordedInterfaces.append(networkInterface)
    var sample = queuedHosts.isEmpty ? fallbackHost : queuedHosts.removeFirst()
    let provider = netProvider
    lock.unlock()

    if sample.net == nil {
      sample.net = provider(networkInterface, idx)
    } else if networkInterface == nil || networkInterface?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
      sample.net = nil
    }
    return sample
  }

  func sampleProcesses() -> PulseProcessSample {
    lock.lock()
    processCallCount += 1
    let sample = queuedProcs.isEmpty ? fallbackProc : queuedProcs.removeFirst()
    lock.unlock()
    return sample
  }
}

final class SystemPulseStoreTests: XCTestCase {
  private let mb: UInt64 = 1_048_576

  @MainActor
  func testFirstFrameHasNilCPUAndRatesSecondFramePopulatesValuesAndRings() async throws {
    let gb: UInt64 = 1024 * mb
    let totalMem: UInt64 = 16 * gb
    let totalDisk: UInt64 = 500 * gb
    let h1 = PulseHostSample(
      monotonicNanos: 1_000_000_000,
      hostTicks: PulseHostCPUTicks(user: 100, system: 50, idle: 850, nice: 0),
      memory: PulseMemory(
        totalBytes: totalMem,
        appBytes: 60 * mb,
        wiredBytes: 30 * mb,
        compressedBytes: 10 * mb,
        swapUsedBytes: 0,
        swapTotalBytes: gb,
        pressure: .normal
      ),
      load1: 1.5,
      coreCount: 8,
      disk: PulseDisk(totalBytes: totalDisk, availableBytes: 200 * gb),
      diskIO: PulseIOCounters(readBytes: 10_000, writeBytes: 20_000),
      net: PulseNetCounters(rxBytes: 5_000, txBytes: 2_000)
    )
    let h2 = PulseHostSample(
      monotonicNanos: 2_000_000_000,
      hostTicks: PulseHostCPUTicks(user: 120, system: 60, idle: 870, nice: 0),
      memory: h1.memory,
      load1: 1.8,
      coreCount: 8,
      disk: h1.disk,
      diskIO: PulseIOCounters(readBytes: 14_000, writeBytes: 28_000),
      net: PulseNetCounters(rxBytes: 15_000, txBytes: 7_000)
    )

    let gatedSampler = MockSystemPulseSampler(hosts: [h1])
    let slowStore = SystemPulseStore(sampler: gatedSampler, tickInterval: 500_000_000, topEveryTicks: 2)
    defer { slowStore.stop() }

    slowStore.start(networkInterface: "en0")
    XCTAssertTrue(slowStore.isRunning)
    await waitUntil { slowStore.live != nil }

    let first = try XCTUnwrap(slowStore.live)
    XCTAssertNil(first.cpu)
    XCTAssertNil(first.diskReadBps)
    XCTAssertNil(first.diskWriteBps)
    XCTAssertNil(first.netRxBps)
    XCTAssertNil(first.netTxBps)
    XCTAssertEqual(first.memory.usedBytes, 100 * mb)
    XCTAssertEqual(first.disk.availableBytes, 200 * gb)
    XCTAssertEqual(first.load1, 1.5, accuracy: 0.01)
    XCTAssertTrue(slowStore.cpuHistory.values.isEmpty)
    XCTAssertTrue(slowStore.diskWriteHistory.values.isEmpty)
    XCTAssertTrue(slowStore.netRxHistory.values.isEmpty)
    XCTAssertTrue(slowStore.netTxHistory.values.isEmpty)
    XCTAssertFalse(slowStore.networkInterfaceMissing)
    XCTAssertEqual(gatedSampler.processCallCount, 0)
    slowStore.stop()

    // 验证第二帧计算全部指标并填充 4 条历史曲线
    let twoFrameSampler = MockSystemPulseSampler(hosts: [h1, h2])
    let fastStore = SystemPulseStore(sampler: twoFrameSampler, tickInterval: 10_000_000, topEveryTicks: 2)
    defer { fastStore.stop() }

    fastStore.start(networkInterface: "en0")
    await waitUntil { fastStore.cpuHistory.values.count >= 1 }

    let second = try XCTUnwrap(fastStore.live)
    let cpu = try XCTUnwrap(second.cpu)
    XCTAssertEqual(cpu.userPercent, 40.0, accuracy: 0.01)
    XCTAssertEqual(cpu.systemPercent, 20.0, accuracy: 0.01)
    XCTAssertEqual(cpu.totalPercent, 60.0, accuracy: 0.01)
    let diskReadBps = try XCTUnwrap(second.diskReadBps)
    let diskWriteBps = try XCTUnwrap(second.diskWriteBps)
    let netRxBps = try XCTUnwrap(second.netRxBps)
    let netTxBps = try XCTUnwrap(second.netTxBps)
    XCTAssertEqual(diskReadBps, 4_000, accuracy: 0.01)
    XCTAssertEqual(diskWriteBps, 8_000, accuracy: 0.01)
    XCTAssertEqual(netRxBps, 10_000, accuracy: 0.01)
    XCTAssertEqual(netTxBps, 5_000, accuracy: 0.01)
    XCTAssertGreaterThanOrEqual(fastStore.cpuHistory.values.count, 1)
    XCTAssertGreaterThanOrEqual(fastStore.diskWriteHistory.values.count, 1)
    XCTAssertGreaterThanOrEqual(fastStore.netRxHistory.values.count, 1)
    XCTAssertGreaterThanOrEqual(fastStore.netTxHistory.values.count, 1)
    XCTAssertEqual(fastStore.cpuHistory.values.first ?? -1, 60.0, accuracy: 0.01)
    XCTAssertEqual(twoFrameSampler.processCallCount, 0)
  }

  @MainActor
  func testStartIsIdempotentAndStopClearsAllStateAndHaltsLoop() async throws {
    let hosts: [PulseHostSample] = (0..<12).map { (idx: Int) -> PulseHostSample in
      let step = UInt64(idx)
      return makeHost(
        nanos: (step + 1) * 1_000_000_000,
        user: 100 + step * 10,
        sys: 50 + step * 5,
        idle: 850 + step * 85,
        read: 1_000 + step * 1_000,
        write: 2_000 + step * 3_000
      )
    }
    let procs: [PulseProcessSample] = (0..<12).map { (idx: Int) -> PulseProcessSample in
      let step = UInt64(idx)
      return makeProcessSample(
        nanos: (step + 1) * 1_000_000_000,
        cpuNanos: 100_000_000 + step * 150_000_000,
        footprint: (200 + step * 10) * mb
      )
    }

    let sampler = MockSystemPulseSampler(hosts: hosts, processes: procs)
    let store = SystemPulseStore(sampler: sampler, tickInterval: 10_000_000, topEveryTicks: 1)

    store.start(networkInterface: "en0")
    store.setTopActive(true)
    await waitUntil { store.cpuHistory.values.count >= 2 && store.top?.cpu.isEmpty == false }

    let historyBeforeDuplicateStart = store.cpuHistory.values.count
    store.start(networkInterface: "en0") // 幂等：不应清空已有历史
    XCTAssertTrue(store.isRunning)
    XCTAssertGreaterThanOrEqual(store.cpuHistory.values.count, historyBeforeDuplicateStart)

    store.stop()
    let callsAfterStop = sampler.hostCallCount

    XCTAssertFalse(store.isRunning)
    XCTAssertFalse(store.isPaused)
    XCTAssertNil(store.live)
    XCTAssertNil(store.top)
    XCTAssertFalse(store.networkInterfaceMissing)
    XCTAssertEqual(store.lastCostMs, 0)
    XCTAssertTrue(store.cpuHistory.values.isEmpty)
    XCTAssertTrue(store.diskWriteHistory.values.isEmpty)
    XCTAssertTrue(store.netRxHistory.values.isEmpty)
    XCTAssertTrue(store.netTxHistory.values.isEmpty)

    try await Task.sleep(nanoseconds: 80_000_000)
    XCTAssertEqual(sampler.hostCallCount, callsAfterStop)
  }

  @MainActor
  func testTopSamplingRespectsSetTopActiveAndTopEveryTicksCadence() async throws {
    let hosts: [PulseHostSample] = (0..<12).map { (idx: Int) -> PulseHostSample in
      let step = UInt64(idx)
      return makeHost(
        nanos: (step + 1) * 1_000_000_000,
        user: 100 + step * 10,
        sys: 50 + step * 5,
        idle: 850 + step * 85,
        read: step * 1_000,
        write: step * 2_000
      )
    }
    let p1 = makeProcessSample(nanos: 4_000_000_000, cpuNanos: 100_000_000, footprint: 200 * mb)
    let p2 = makeProcessSample(nanos: 6_000_000_000, cpuNanos: 500_000_000, footprint: 240 * mb)
    let p3 = makeProcessSample(nanos: 8_000_000_000, cpuNanos: 700_000_000, footprint: 260 * mb)

    let sampler = MockSystemPulseSampler(hosts: hosts, processes: [p1, p2, p3])
    let store = SystemPulseStore(sampler: sampler, tickInterval: 15_000_000, topEveryTicks: 2)
    defer { store.stop() }

    // 初始 topActive 为 false：即使跑了多轮 host 采样，也不应扫描进程
    store.start(networkInterface: nil)
    await waitUntil { sampler.hostCallCount >= 3 }
    XCTAssertEqual(sampler.processCallCount, 0)
    XCTAssertNil(store.top)

    // 激活 top：下一轮立刻扫描首轮进程（得到内存榜），再隔 topEveryTicks=2 轮扫描第二轮（得到 CPU/磁盘榜）
    store.setTopActive(true)
    await waitUntil { sampler.processCallCount >= 2 }

    let top = try XCTUnwrap(store.top)
    XCTAssertEqual(top.memory.first?.displayName, "WeChat")
    XCTAssertEqual(top.cpu.first?.displayName, "WeChat")
    let topCPU = try XCTUnwrap(top.cpu.first?.cpuPercent)
    XCTAssertGreaterThan(topCPU, 0)

    // 切离机能页：保留最后一份 top 不清空，并停止进程扫描
    let callsAtDeactivate = sampler.hostCallCount
    let procCallsAtDeactivate = sampler.processCallCount
    store.setTopActive(false)
    XCTAssertNotNil(store.top)

    await waitUntil { sampler.hostCallCount >= callsAtDeactivate + 3 }
    XCTAssertEqual(sampler.processCallCount, procCallsAtDeactivate)
    XCTAssertNotNil(store.top)
  }

  @MainActor
  func testSetNetworkInterfaceResetsNetHistoryWithoutBreakingCPUAndTracksMissing() async throws {
    let hosts: [PulseHostSample] = (0..<12).map { (idx: Int) -> PulseHostSample in
      let step = UInt64(idx)
      return PulseHostSample(
        monotonicNanos: (step + 1) * 1_000_000_000,
        hostTicks: PulseHostCPUTicks(
          user: 100 + step * 10,
          system: 50 + step * 5,
          idle: 850 + step * 85,
          nice: 0
        ),
        coreCount: 4,
        diskIO: PulseIOCounters(readBytes: step * 500, writeBytes: step * 1_000),
        net: nil
      )
    }

    let sampler = MockSystemPulseSampler(hosts: hosts) { iface, callIndex in
      switch iface {
      case "en0":
        return PulseNetCounters(rxBytes: UInt64(callIndex) * 1_000, txBytes: UInt64(callIndex) * 400)
      case "en9":
        return nil // 模拟网卡拔出/不存在
      default:
        return nil
      }
    }

    let store = SystemPulseStore(sampler: sampler, tickInterval: 15_000_000, topEveryTicks: 2)
    defer { store.stop() }

    store.start(networkInterface: "en0")
    await waitUntil { store.cpuHistory.values.count >= 2 && store.netRxHistory.values.count >= 2 }

    let cpuCountBeforeSwitch = store.cpuHistory.values.count
    XCTAssertFalse(store.networkInterfaceMissing)

    // 切到不存在的网卡 en9：仅清空网速历史与网卡基线，CPU 历史与基线保留
    store.setNetworkInterface("en9")
    XCTAssertEqual(store.networkInterface, "en9")
    XCTAssertTrue(store.netRxHistory.values.isEmpty)
    XCTAssertTrue(store.netTxHistory.values.isEmpty)
    XCTAssertFalse(store.networkInterfaceMissing)
    XCTAssertEqual(store.cpuHistory.values.count, cpuCountBeforeSwitch)
    XCTAssertNotNil(store.live?.cpu)
    XCTAssertNil(store.live?.netRxBps)
    XCTAssertNil(store.live?.netTxBps)

    await waitUntil { store.cpuHistory.values.count >= cpuCountBeforeSwitch + 1 && store.networkInterfaceMissing }
    XCTAssertTrue(store.networkInterfaceMissing)
    XCTAssertTrue(store.netRxHistory.values.isEmpty)
    XCTAssertNotNil(store.live?.cpu)

    // 切回 nil（不监控网速）：清除缺失标志，不再采集网卡
    store.setNetworkInterface(nil)
    XCTAssertNil(store.networkInterface)
    XCTAssertFalse(store.networkInterfaceMissing)
    let callsAtNil = sampler.hostCallCount
    await waitUntil { sampler.hostCallCount >= callsAtNil + 2 }
    XCTAssertFalse(store.networkInterfaceMissing)
    XCTAssertNil(store.live?.netRxBps)
    XCTAssertNil(store.live?.netTxBps)
  }

  @MainActor
  func testTogglePauseFreezesSamplingAndResetsBaselinesOnResume() async throws {
    let h1 = makeHost(nanos: 1_000_000_000, user: 100, sys: 50, idle: 850, read: 1_000, write: 2_000)
    let h2 = makeHost(nanos: 2_000_000_000, user: 120, sys: 60, idle: 870, read: 3_000, write: 6_000)
    let p1 = makeProcessSample(nanos: 1_000_000_000, cpuNanos: 100_000_000, footprint: 180 * mb)
    let p2 = makeProcessSample(nanos: 2_000_000_000, cpuNanos: 250_000_000, footprint: 180 * mb)

    let sampler = MockSystemPulseSampler(hosts: [h1, h2], processes: [p1, p2])
    let store = SystemPulseStore(sampler: sampler, tickInterval: 15_000_000, topEveryTicks: 1)
    defer { store.stop() }

    store.start(networkInterface: "en0")
    store.setTopActive(true)
    await waitUntil { store.cpuHistory.values.count >= 1 && store.top?.cpu.isEmpty == false }

    store.togglePause()
    XCTAssertTrue(store.isPaused)

    let hostCallsWhenPaused = sampler.hostCallCount
    let procCallsWhenPaused = sampler.processCallCount
    let frozenLive = store.live
    let frozenTop = store.top
    let frozenHistoryCount = store.cpuHistory.values.count

    try await Task.sleep(nanoseconds: 80_000_000)
    XCTAssertEqual(sampler.hostCallCount, hostCallsWhenPaused)
    XCTAssertEqual(sampler.processCallCount, procCallsWhenPaused)
    XCTAssertEqual(store.live, frozenLive)
    XCTAssertEqual(store.top, frozenTop)
    XCTAssertEqual(store.cpuHistory.values.count, frozenHistoryCount)

    // 准备恢复后的新样本：第一帧跨度很大，若未重置基线会产生错误差分
    let hResume1 = makeHost(nanos: 100_000_000_000, user: 9_000, sys: 4_000, idle: 20_000, read: 900_000, write: 900_000)
    let hResume2 = makeHost(nanos: 101_000_000_000, user: 9_010, sys: 4_005, idle: 20_085, read: 901_000, write: 902_000)
    sampler.enqueueHosts([hResume1, hResume2])

    store.togglePause()
    XCTAssertFalse(store.isPaused)

    // 恢复后的第一帧基线已清空：cpu 与写盘速率应为 nil
    await waitUntil { sampler.hostCallCount >= hostCallsWhenPaused + 1 && store.live?.cpu == nil }
    XCTAssertNil(store.live?.cpu)
    XCTAssertNil(store.live?.diskWriteBps)
    XCTAssertEqual(store.cpuHistory.values.count, frozenHistoryCount)

    // 恢复后的第二帧重建差分
    await waitUntil { sampler.hostCallCount >= hostCallsWhenPaused + 2 && store.live?.cpu != nil }
    let resumedCPU = try XCTUnwrap(store.live?.cpu)
    let resumedDiskWrite = try XCTUnwrap(store.live?.diskWriteBps)
    XCTAssertEqual(resumedCPU.totalPercent, 15.0, accuracy: 0.01)
    XCTAssertEqual(resumedDiskWrite, 2_000, accuracy: 0.01)
  }

  func testParseRouteInterfaceCountersExtractsRTMIFINFO2AndGuardsInvalidLengths() {
    // 1) 构造前置 RTM_NEWADDR 短消息 + 目标 RTM_IFINFO2 消息
    var addrMsg = if_msghdr()
    addrMsg.ifm_msglen = UInt16(MemoryLayout<if_msghdr>.stride)
    addrMsg.ifm_type = UInt8(RTM_NEWADDR)

    var infoMsg = if_msghdr2()
    infoMsg.ifm_msglen = UInt16(MemoryLayout<if_msghdr2>.stride)
    infoMsg.ifm_type = UInt8(RTM_IFINFO2)
    infoMsg.ifm_index = 7
    infoMsg.ifm_data.ifi_ibytes = 123_456_789
    infoMsg.ifm_data.ifi_obytes = 98_765_432

    var buffer: [UInt8] = []
    withUnsafeBytes(of: &addrMsg) { buffer.append(contentsOf: $0) }
    withUnsafeBytes(of: &infoMsg) { buffer.append(contentsOf: $0) }

    let parsed = buffer.withUnsafeBytes { rawBuf in
      SystemPulseSampler.parseRouteInterfaceCounters(rawBuf, targetIndex: 7)
    }
    XCTAssertEqual(parsed, PulseNetCounters(rxBytes: 123_456_789, txBytes: 98_765_432))

    // 目标索引不匹配时返回 nil
    let wrongIndex = buffer.withUnsafeBytes { rawBuf in
      SystemPulseSampler.parseRouteInterfaceCounters(rawBuf, targetIndex: 99)
    }
    XCTAssertNil(wrongIndex)

    // ifm_msglen == 0 必须安全退出，不能死循环
    var zeroLenMsg = if_msghdr()
    zeroLenMsg.ifm_msglen = 0
    zeroLenMsg.ifm_type = UInt8(RTM_NEWADDR)
    var zeroBuf: [UInt8] = []
    withUnsafeBytes(of: &zeroLenMsg) { zeroBuf.append(contentsOf: $0) }
    let zeroResult = zeroBuf.withUnsafeBytes { rawBuf in
      SystemPulseSampler.parseRouteInterfaceCounters(rawBuf, targetIndex: nil)
    }
    XCTAssertNil(zeroResult)
  }

  func testParseKernelProcArgs2AndMachTicksToNanos() {
    var payload: [UInt8] = []
    var argc: Int32 = 3
    withUnsafeBytes(of: &argc) { payload.append(contentsOf: $0) }
    payload.append(contentsOf: "/Library/Java/bin/java".utf8)
    payload.append(contentsOf: [0, 0, 0, 0])
    payload.append(contentsOf: "java".utf8); payload.append(0)
    payload.append(contentsOf: "-Xmx4g".utf8); payload.append(0)
    payload.append(contentsOf: "com.example.Worker".utf8); payload.append(0)
    payload.append(contentsOf: "SECRET_TOKEN=should_not_appear".utf8); payload.append(0)

    let parsed = payload.withUnsafeBufferPointer { buf in
      SystemPulseSampler.parseKernelProcArgs2(buf)
    }
    XCTAssertEqual(parsed, ["java", "-Xmx4g", "com.example.Worker"])

    let appleSiliconTimebase = mach_timebase_info_data_t(numer: 125, denom: 3)
    XCTAssertEqual(SystemPulseSampler.machTicksToNanos(24, timebase: appleSiliconTimebase), 1_000)

    let identityTimebase = mach_timebase_info_data_t(numer: 1, denom: 1)
    XCTAssertEqual(SystemPulseSampler.machTicksToNanos(12_345, timebase: identityTimebase), 12_345)
  }

  func testLiveSamplerSmokeHostNetworkProcessesAndInterfaces() {
    let sampler = SystemPulseSampler()

    let withoutNet = sampler.sampleHost(networkInterface: nil)
    XCTAssertGreaterThan(withoutNet.monotonicNanos, 0)
    XCTAssertGreaterThanOrEqual(withoutNet.coreCount, 1)
    XCTAssertGreaterThan(withoutNet.memory.totalBytes, 0)
    XCTAssertGreaterThan(withoutNet.memory.usedBytes, 0)
    XCTAssertGreaterThan(withoutNet.disk.totalBytes, 0)
    XCTAssertNil(withoutNet.net)

    let blankNet = sampler.sampleHost(networkInterface: "   ")
    XCTAssertNil(blankNet.net)

    let loopback = sampler.sampleHost(networkInterface: "lo0")
    XCTAssertNotNil(loopback.net)

    let missing = sampler.sampleHost(networkInterface: "qd-not-exist0")
    XCTAssertNil(missing.net)

    let firstProcs = sampler.sampleProcesses()
    let secondProcs = sampler.sampleProcesses()
    let currentPID = getpid()
    XCTAssertFalse(firstProcs.processes.isEmpty)
    XCTAssertTrue(firstProcs.processes.contains(where: { $0.pid == currentPID }))
    XCTAssertTrue(secondProcs.processes.contains(where: { $0.pid == currentPID }))

    let interfaces = PulseNetworkInterfaces.available()
    XCTAssertEqual(Set(interfaces.map(\.id)).count, interfaces.count)
    XCTAssertTrue(interfaces.drop(while: { !$0.isVirtual }).allSatisfy(\.isVirtual))
    XCTAssertTrue(interfaces.contains(where: { $0.id == "lo0" && $0.isVirtual }))
  }

  // MARK: - 测试辅助

  private func makeHost(
    nanos: UInt64,
    user: UInt64,
    sys: UInt64,
    idle: UInt64,
    read: UInt64,
    write: UInt64
  ) -> PulseHostSample {
    let gb: UInt64 = 1024 * mb
    let memTotal: UInt64 = 16 * gb
    let diskTotal: UInt64 = 500 * gb
    let diskAvail: UInt64 = 200 * gb
    return PulseHostSample(
      monotonicNanos: nanos,
      hostTicks: PulseHostCPUTicks(user: user, system: sys, idle: idle, nice: 0),
      memory: PulseMemory(totalBytes: memTotal, appBytes: 512 * mb, wiredBytes: 256 * mb, compressedBytes: 64 * mb),
      load1: 1.2,
      coreCount: 4,
      disk: PulseDisk(totalBytes: diskTotal, availableBytes: diskAvail),
      diskIO: PulseIOCounters(readBytes: read, writeBytes: write),
      net: nil
    )
  }

  private func makeProcessSample(
    nanos: UInt64,
    cpuNanos: UInt64,
    footprint: UInt64
  ) -> PulseProcessSample {
    PulseProcessSample(
      monotonicNanos: nanos,
      coreCount: 4,
      processes: [
        PulseRawProcess(
          pid: 101,
          startAbsTime: 42,
          path: "/Applications/WeChat.app/Contents/MacOS/WeChat",
          name: "WeChat",
          cpuTimeNanos: cpuNanos,
          physFootprint: footprint,
          diskBytesRead: 1 * mb,
          diskBytesWritten: 2 * mb
        )
      ]
    )
  }

  @MainActor
  private func waitUntil(
    timeoutSeconds: TimeInterval = 5,
    condition: @escaping @MainActor () -> Bool
  ) async {
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while !condition() {
      if Date() >= deadline {
        XCTFail("等待条件超时")
        return
      }
      try? await Task.sleep(nanoseconds: 5_000_000)
    }
  }
}
