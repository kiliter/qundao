import Darwin
import Foundation
import Observation
import QundaoCore

/// 刘海机能实时监控状态存储（无 Timer，仅在展开期间按需启动每秒双环采样，收起即停）。
@MainActor @Observable final class SystemPulseStore {
  private(set) var live: PulseLiveMetrics?
  private(set) var cpuHistory = PulseRing()
  private(set) var diskWriteHistory = PulseRing()
  private(set) var netRxHistory = PulseRing()
  private(set) var netTxHistory = PulseRing()
  private(set) var top: PulseTop?
  private(set) var isRunning = false
  private(set) var isPaused = false
  private(set) var lastCostMs: Double = 0
  private(set) var networkInterface: String?
  private(set) var networkInterfaceMissing = false

  @ObservationIgnored private let sampler: any SystemPulseSampling
  @ObservationIgnored private let tickInterval: UInt64
  @ObservationIgnored private let topEveryTicks: Int

  @ObservationIgnored private var topActive = false
  @ObservationIgnored private var ticksSinceTopActive = 0
  @ObservationIgnored private var prevHost: PulseHostSample?
  @ObservationIgnored private var prevProc: PulseProcessSample?
  @ObservationIgnored private var loopTask: Task<Void, Never>?
  @ObservationIgnored private var generation: UInt64 = 0

  init(
    sampler: any SystemPulseSampling = SystemPulseSampler(),
    tickInterval: UInt64 = 1_000_000_000,
    topEveryTicks: Int = 2
  ) {
    self.sampler = sampler
    self.tickInterval = tickInterval
    self.topEveryTicks = max(1, topEveryTicks)
  }

  /// 刘海展开时启动每秒监控循环；已在运行时保持幂等，仅对齐网卡配置。
  func start(networkInterface: String?) {
    let normalized = Self.normalizeInterface(networkInterface)
    if isRunning {
      if self.networkInterface != normalized {
        setNetworkInterface(normalized)
      }
      return
    }

    generation &+= 1
    let currentGeneration = generation
    loopTask?.cancel()
    loopTask = nil

    self.networkInterface = normalized
    networkInterfaceMissing = false
    live = nil
    top = nil
    lastCostMs = 0
    cpuHistory.removeAll()
    diskWriteHistory.removeAll()
    netRxHistory.removeAll()
    netTxHistory.removeAll()
    prevHost = nil
    prevProc = nil
    ticksSinceTopActive = 0
    isPaused = false
    isRunning = true

    loopTask = Task { @MainActor [weak self] in
      await self?.runLoop(generation: currentGeneration)
    }
  }

  /// 刘海收起或退出时彻底停止采样并清空实时数据与基线。
  func stop() {
    generation &+= 1
    loopTask?.cancel()
    loopTask = nil
    isRunning = false
    isPaused = false
    live = nil
    top = nil
    networkInterfaceMissing = false
    lastCostMs = 0
    cpuHistory.removeAll()
    diskWriteHistory.removeAll()
    netRxHistory.removeAll()
    netTxHistory.removeAll()
    prevHost = nil
    prevProc = nil
    ticksSinceTopActive = 0
  }

  /// 切换监控网卡：仅重置网卡基线与网速历史，保留 CPU 与磁盘基线不被打断。
  func setNetworkInterface(_ name: String?) {
    let normalized = Self.normalizeInterface(name)
    guard networkInterface != normalized else { return }
    networkInterface = normalized
    prevHost?.net = nil
    if var currentLive = live {
      currentLive.netRxBps = nil
      currentLive.netTxBps = nil
      live = currentLive
    }
    netRxHistory.removeAll()
    netTxHistory.removeAll()
    networkInterfaceMissing = false
  }

  /// 控制是否启用进程 Top 榜采样；关闭时清空进程基线但保留最后一份 `top` 展示。
  func setTopActive(_ active: Bool) {
    guard topActive != active else { return }
    topActive = active
    ticksSinceTopActive = 0
    if !active {
      prevProc = nil
    }
  }

  /// 切换暂停状态；恢复时重置差分基线，避免跨暂停期间隔产生尖峰速率。
  func togglePause() {
    isPaused.toggle()
    if !isPaused {
      prevHost = nil
      prevProc = nil
      ticksSinceTopActive = 0
    }
  }

  // MARK: - 内部采样循环

  private func runLoop(generation: UInt64) async {
    defer {
      if self.generation == generation {
        self.loopTask = nil
      }
    }

    while !Task.isCancelled, isRunning, self.generation == generation {
      if !isPaused {
        let sampledInterface = networkInterface
        let sampler = self.sampler

        let (host, hostCostMs) = await Task.detached(priority: .utility) {
          let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
          let sample = sampler.sampleHost(networkInterface: sampledInterface)
          let t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
          return (sample, Self.elapsedMs(start: t0, end: t1))
        }.value

        guard !Task.isCancelled, isRunning, self.generation == generation else { break }

        if !isPaused {
          var alignedHost = host
          let currentInterface = networkInterface
          let interfaceChangedMidSample = (currentInterface != sampledInterface)
          if interfaceChangedMidSample {
            alignedHost.net = nil
          }

          let nextLive = PulseLive.compute(previous: prevHost, current: alignedHost)
          live = nextLive
          if !interfaceChangedMidSample {
            networkInterfaceMissing = (currentInterface != nil && host.net == nil)
          }

          if let cpuPercent = nextLive.cpu?.totalPercent, cpuPercent.isFinite {
            cpuHistory.append(cpuPercent)
          }
          if let writeBps = nextLive.diskWriteBps, writeBps.isFinite {
            diskWriteHistory.append(writeBps)
          }
          if !interfaceChangedMidSample {
            if let rxBps = nextLive.netRxBps, rxBps.isFinite {
              netRxHistory.append(rxBps)
            }
            if let txBps = nextLive.netTxBps, txBps.isFinite {
              netTxHistory.append(txBps)
            }
          }

          prevHost = alignedHost
          lastCostMs = hostCostMs

          if topActive {
            let shouldSampleTop = (ticksSinceTopActive == 0) || (ticksSinceTopActive % topEveryTicks == 0)
            ticksSinceTopActive += 1

            if shouldSampleTop {
              let (procSample, procCostMs) = await Task.detached(priority: .utility) {
                let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                let sample = sampler.sampleProcesses()
                let t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                return (sample, Self.elapsedMs(start: t0, end: t1))
              }.value

              guard !Task.isCancelled, isRunning, self.generation == generation else { break }

              if !isPaused, topActive {
                top = PulseTopBuilder.build(
                  previous: prevProc,
                  current: procSample,
                  hostCPU: live?.cpu
                )
                prevProc = procSample
                lastCostMs = hostCostMs + procCostMs
              }
            }
          }
        }
      }

      do {
        if tickInterval > 0 {
          try await Task.sleep(nanoseconds: tickInterval)
        } else {
          await Task.yield()
          if Task.isCancelled { break }
        }
      } catch {
        break
      }
    }
  }

  private static func normalizeInterface(_ name: String?) -> String? {
    guard let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines),
          !trimmed.isEmpty
    else {
      return nil
    }
    return trimmed
  }

  nonisolated private static func elapsedMs(start: UInt64, end: UInt64) -> Double {
    guard end >= start else { return 0 }
    return Double(end - start) / 1_000_000.0
  }
}
