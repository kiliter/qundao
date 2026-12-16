import Foundation

// MARK: - 原始采样数据模型

/// 整机 CPU tick 计数（来自 HOST_CPU_LOAD_INFO）。
public struct PulseHostCPUTicks: Sendable, Equatable {
  public var user: UInt64
  public var system: UInt64
  public var idle: UInt64
  public var nice: UInt64

  public init(user: UInt64 = 0, system: UInt64 = 0, idle: UInt64 = 0, nice: UInt64 = 0) {
    self.user = user
    self.system = system
    self.idle = idle
    self.nice = nice
  }
}

/// 内存压力等级（映射 kern.memorystatus_vm_pressure_level）。
public enum PulsePressure: Sendable, Equatable {
  case normal
  case warning
  case critical

  public init(sysctlLevel: Int32) {
    switch sysctlLevel {
    case 2:
      self = .warning
    case 4:
      self = .critical
    default:
      self = .normal
    }
  }
}

/// 内存与交换空间统计。
public struct PulseMemory: Sendable, Equatable {
  public var totalBytes: UInt64
  public var appBytes: UInt64
  public var wiredBytes: UInt64
  public var compressedBytes: UInt64
  public var swapUsedBytes: UInt64
  public var swapTotalBytes: UInt64
  public var pressure: PulsePressure

  public var usedBytes: UInt64 { appBytes + wiredBytes + compressedBytes }

  public init(
    totalBytes: UInt64 = 0,
    appBytes: UInt64 = 0,
    wiredBytes: UInt64 = 0,
    compressedBytes: UInt64 = 0,
    swapUsedBytes: UInt64 = 0,
    swapTotalBytes: UInt64 = 0,
    pressure: PulsePressure = .normal
  ) {
    self.totalBytes = totalBytes
    self.appBytes = appBytes
    self.wiredBytes = wiredBytes
    self.compressedBytes = compressedBytes
    self.swapUsedBytes = swapUsedBytes
    self.swapTotalBytes = swapTotalBytes
    self.pressure = pressure
  }
}

/// 根卷磁盘容量统计。
public struct PulseDisk: Sendable, Equatable {
  public var totalBytes: UInt64
  public var availableBytes: UInt64

  public init(totalBytes: UInt64 = 0, availableBytes: UInt64 = 0) {
    self.totalBytes = totalBytes
    self.availableBytes = availableBytes
  }
}

/// 整机 CPU 使用率百分比。
public struct PulseCPU: Sendable, Equatable {
  public var userPercent: Double
  public var systemPercent: Double

  public var totalPercent: Double { userPercent + systemPercent }

  public init(userPercent: Double = 0, systemPercent: Double = 0) {
    self.userPercent = userPercent
    self.systemPercent = systemPercent
  }
}

/// 磁盘累计读写字节计数。
public struct PulseIOCounters: Sendable, Equatable {
  public var readBytes: UInt64
  public var writeBytes: UInt64

  public init(readBytes: UInt64 = 0, writeBytes: UInt64 = 0) {
    self.readBytes = readBytes
    self.writeBytes = writeBytes
  }
}

/// 单网卡累计收发字节计数。
public struct PulseNetCounters: Sendable, Equatable {
  public var rxBytes: UInt64
  public var txBytes: UInt64

  public init(rxBytes: UInt64 = 0, txBytes: UInt64 = 0) {
    self.rxBytes = rxBytes
    self.txBytes = txBytes
  }
}

/// 单次整机原始采样快照。
public struct PulseHostSample: Sendable, Equatable {
  public var monotonicNanos: UInt64
  public var hostTicks: PulseHostCPUTicks
  public var memory: PulseMemory
  public var load1: Double
  public var coreCount: Int
  public var disk: PulseDisk
  public var diskIO: PulseIOCounters?
  public var net: PulseNetCounters?

  public init(
    monotonicNanos: UInt64 = 0,
    hostTicks: PulseHostCPUTicks = PulseHostCPUTicks(),
    memory: PulseMemory = PulseMemory(),
    load1: Double = 0,
    coreCount: Int = 1,
    disk: PulseDisk = PulseDisk(),
    diskIO: PulseIOCounters? = nil,
    net: PulseNetCounters? = nil
  ) {
    self.monotonicNanos = monotonicNanos
    self.hostTicks = hostTicks
    self.memory = memory
    self.load1 = load1
    self.coreCount = coreCount
    self.disk = disk
    self.diskIO = diskIO
    self.net = net
  }
}

/// 实时计算后的整机监控指标。
public struct PulseLiveMetrics: Sendable, Equatable {
  public var cpu: PulseCPU?
  public var load1: Double
  public var coreCount: Int
  public var memory: PulseMemory
  public var disk: PulseDisk
  public var diskReadBps: Double?
  public var diskWriteBps: Double?
  public var netRxBps: Double?
  public var netTxBps: Double?

  public var memoryUsedFraction: Double {
    memory.totalBytes == 0 ? 0 : Double(memory.usedBytes) / Double(memory.totalBytes)
  }

  public init(
    cpu: PulseCPU? = nil,
    load1: Double = 0,
    coreCount: Int = 1,
    memory: PulseMemory = PulseMemory(),
    disk: PulseDisk = PulseDisk(),
    diskReadBps: Double? = nil,
    diskWriteBps: Double? = nil,
    netRxBps: Double? = nil,
    netTxBps: Double? = nil
  ) {
    self.cpu = cpu
    self.load1 = load1
    self.coreCount = coreCount
    self.memory = memory
    self.disk = disk
    self.diskReadBps = diskReadBps
    self.diskWriteBps = diskWriteBps
    self.netRxBps = netRxBps
    self.netTxBps = netTxBps
  }
}

/// 实时整机指标差分计算器。
public enum PulseLive {
  public static func compute(
    previous: PulseHostSample?,
    current: PulseHostSample
  ) -> PulseLiveMetrics {
    guard let previous, current.monotonicNanos > previous.monotonicNanos else {
      return PulseLiveMetrics(
        cpu: nil,
        load1: current.load1,
        coreCount: current.coreCount,
        memory: current.memory,
        disk: current.disk,
        diskReadBps: nil,
        diskWriteBps: nil,
        netRxBps: nil,
        netTxBps: nil
      )
    }

    let dtSeconds = Double(current.monotonicNanos - previous.monotonicNanos) / 1_000_000_000.0
    let cpu = computeHostCPU(previous: previous.hostTicks, current: current.hostTicks)
    let diskReadBps = computeRate(
      previous: previous.diskIO?.readBytes,
      current: current.diskIO?.readBytes,
      dtSeconds: dtSeconds
    )
    let diskWriteBps = computeRate(
      previous: previous.diskIO?.writeBytes,
      current: current.diskIO?.writeBytes,
      dtSeconds: dtSeconds
    )
    let netRxBps = computeRate(
      previous: previous.net?.rxBytes,
      current: current.net?.rxBytes,
      dtSeconds: dtSeconds
    )
    let netTxBps = computeRate(
      previous: previous.net?.txBytes,
      current: current.net?.txBytes,
      dtSeconds: dtSeconds
    )

    return PulseLiveMetrics(
      cpu: cpu,
      load1: current.load1,
      coreCount: current.coreCount,
      memory: current.memory,
      disk: current.disk,
      diskReadBps: diskReadBps,
      diskWriteBps: diskWriteBps,
      netRxBps: netRxBps,
      netTxBps: netTxBps
    )
  }

  private static func computeHostCPU(
    previous: PulseHostCPUTicks,
    current: PulseHostCPUTicks
  ) -> PulseCPU? {
    guard
      current.user >= previous.user,
      current.system >= previous.system,
      current.idle >= previous.idle,
      current.nice >= previous.nice
    else {
      return nil
    }

    let dUser = current.user - previous.user
    let dSystem = current.system - previous.system
    let dIdle = current.idle - previous.idle
    let dNice = current.nice - previous.nice
    let dTotal = dUser + dSystem + dIdle + dNice
    guard dTotal > 0 else { return nil }

    let totalF = Double(dTotal)
    return PulseCPU(
      userPercent: Double(dUser + dNice) / totalF * 100.0,
      systemPercent: Double(dSystem) / totalF * 100.0
    )
  }

  private static func computeRate(
    previous: UInt64?,
    current: UInt64?,
    dtSeconds: Double
  ) -> Double? {
    guard let previous, let current, current >= previous, dtSeconds > 0 else { return nil }
    return Double(current - previous) / dtSeconds
  }
}

// MARK: - 进程采样与 Top 榜模型

/// 单进程原始采样信息。
public struct PulseRawProcess: Sendable, Equatable {
  public var pid: Int32
  public var startAbsTime: UInt64
  public var path: String
  public var name: String
  public var cpuTimeNanos: UInt64
  public var physFootprint: UInt64
  public var diskBytesRead: UInt64
  public var diskBytesWritten: UInt64
  public var javaArguments: [String]?
  /// 进程启动时刻换算后的系统单调运行纳秒（与 `CLOCK_UPTIME_RAW` 同源），用于精准捕捉采样窗口内新出生子进程的 CPU 消耗。
  public var startUptimeNanos: UInt64?

  public init(
    pid: Int32 = 0,
    startAbsTime: UInt64 = 0,
    path: String = "",
    name: String = "",
    cpuTimeNanos: UInt64 = 0,
    physFootprint: UInt64 = 0,
    diskBytesRead: UInt64 = 0,
    diskBytesWritten: UInt64 = 0,
    javaArguments: [String]? = nil,
    startUptimeNanos: UInt64? = nil
  ) {
    self.pid = pid
    self.startAbsTime = startAbsTime
    self.path = path
    self.name = name
    self.cpuTimeNanos = cpuTimeNanos
    self.physFootprint = physFootprint
    self.diskBytesRead = diskBytesRead
    self.diskBytesWritten = diskBytesWritten
    self.javaArguments = javaArguments
    self.startUptimeNanos = startUptimeNanos
  }
}

/// 单次全量可见进程采样快照。
public struct PulseProcessSample: Sendable, Equatable {
  public var monotonicNanos: UInt64
  public var coreCount: Int
  public var processes: [PulseRawProcess]

  public init(
    monotonicNanos: UInt64 = 0,
    coreCount: Int = 1,
    processes: [PulseRawProcess] = []
  ) {
    self.monotonicNanos = monotonicNanos
    self.coreCount = coreCount
    self.processes = processes
  }
}

/// 进程服务组分类。
public enum PulseCoalitionKind: Sendable, Equatable {
  case app
  case xpc
  case java
  case process
}

/// 聚合后的应用 / 服务组统计项。
public struct PulseAppStat: Identifiable, Sendable, Equatable {
  public var id: String
  public var displayName: String
  public var kind: PulseCoalitionKind
  public var bundlePath: String?
  public var processCount: Int
  public var cpuPercent: Double?
  public var footprintBytes: UInt64
  public var readBps: Double?
  public var writeBps: Double?
  public var detail: String?

  public init(
    id: String = "",
    displayName: String = "",
    kind: PulseCoalitionKind = .process,
    bundlePath: String? = nil,
    processCount: Int = 0,
    cpuPercent: Double? = nil,
    footprintBytes: UInt64 = 0,
    readBps: Double? = nil,
    writeBps: Double? = nil,
    detail: String? = nil
  ) {
    self.id = id
    self.displayName = displayName
    self.kind = kind
    self.bundlePath = bundlePath
    self.processCount = processCount
    self.cpuPercent = cpuPercent
    self.footprintBytes = footprintBytes
    self.readBps = readBps
    self.writeBps = writeBps
    self.detail = detail
  }
}

/// Top 5 榜单集合。
public struct PulseTop: Sendable, Equatable {
  public var cpu: [PulseAppStat]
  public var memory: [PulseAppStat]
  public var disk: [PulseAppStat]
  public var invisibleCPUPercent: Double?
  public var visibleProcessCount: Int

  public init(
    cpu: [PulseAppStat] = [],
    memory: [PulseAppStat] = [],
    disk: [PulseAppStat] = [],
    invisibleCPUPercent: Double? = nil,
    visibleProcessCount: Int = 0
  ) {
    self.cpu = cpu
    self.memory = memory
    self.disk = disk
    self.invisibleCPUPercent = invisibleCPUPercent
    self.visibleProcessCount = visibleProcessCount
  }
}

/// Top 榜聚合与排序构建器。
public enum PulseTopBuilder {
  private struct ProcessKey: Hashable {
    let pid: Int32
    let startAbsTime: UInt64
  }

  private struct ProcessCounters {
    let cpuTimeNanos: UInt64
    let diskBytesRead: UInt64
    let diskBytesWritten: UInt64
  }

  private struct GroupAccumulator {
    let id: String
    let displayName: String
    let kind: PulseCoalitionKind
    let bundlePath: String?
    var processCount: Int = 0
    var footprintBytes: UInt64 = 0
    var deltaCPUNanos: UInt64 = 0
    var deltaReadBytes: UInt64 = 0
    var deltaWriteBytes: UInt64 = 0
    var detail: String?
  }

  public static func build(
    previous: PulseProcessSample?,
    current: PulseProcessSample,
    hostCPU: PulseCPU?
  ) -> PulseTop {
    let hasValidDelta: Bool
    let dtNanos: UInt64
    let dtSeconds: Double
    var prevByKey: [ProcessKey: ProcessCounters] = [:]

    if let previous, current.monotonicNanos > previous.monotonicNanos {
      hasValidDelta = true
      dtNanos = current.monotonicNanos - previous.monotonicNanos
      dtSeconds = Double(dtNanos) / 1_000_000_000.0
      prevByKey.reserveCapacity(previous.processes.count)
      for proc in previous.processes {
        prevByKey[ProcessKey(pid: proc.pid, startAbsTime: proc.startAbsTime)] = ProcessCounters(
          cpuTimeNanos: proc.cpuTimeNanos,
          diskBytesRead: proc.diskBytesRead,
          diskBytesWritten: proc.diskBytesWritten
        )
      }
    } else {
      hasValidDelta = false
      dtNanos = 0
      dtSeconds = 0
    }

    let effectiveCores = max(1, current.coreCount)
    let cpuDenominator = Double(dtNanos) * Double(effectiveCores)
    var accumulators: [String: GroupAccumulator] = [:]

    for proc in current.processes {
      let classified = PulseCoalition.classify(
        path: proc.path,
        name: proc.name,
        javaArguments: proc.javaArguments
      )
      var acc = accumulators[classified.id] ?? GroupAccumulator(
        id: classified.id,
        displayName: classified.displayName,
        kind: classified.kind,
        bundlePath: classified.kind == .app && classified.id.hasPrefix("app:")
          ? String(classified.id.dropFirst("app:".count))
          : nil,
        detail: classified.detail
      )
      acc.processCount += 1
      acc.footprintBytes = acc.footprintBytes.addingReportingOverflow(proc.physFootprint).partialValue
      if acc.detail == nil, let detail = classified.detail {
        acc.detail = detail
      }

      if hasValidDelta {
        if let prev = prevByKey[ProcessKey(pid: proc.pid, startAbsTime: proc.startAbsTime)] {
          let dCPU = proc.cpuTimeNanos >= prev.cpuTimeNanos ? proc.cpuTimeNanos - prev.cpuTimeNanos : 0
          let dRead = proc.diskBytesRead >= prev.diskBytesRead ? proc.diskBytesRead - prev.diskBytesRead : 0
          let dWrite = proc.diskBytesWritten >= prev.diskBytesWritten ? proc.diskBytesWritten - prev.diskBytesWritten : 0
          acc.deltaCPUNanos = acc.deltaCPUNanos.addingReportingOverflow(dCPU).partialValue
          acc.deltaReadBytes = acc.deltaReadBytes.addingReportingOverflow(dRead).partialValue
          acc.deltaWriteBytes = acc.deltaWriteBytes.addingReportingOverflow(dWrite).partialValue
        } else if let previous,
                  let startUptime = proc.startUptimeNanos,
                  startUptime >= previous.monotonicNanos,
                  startUptime <= current.monotonicNanos
        {
          // 采样窗口 [previous, current] 内新启动的进程：将其自启动以来累计的 CPU 与磁盘读写完整计入本窗口增量。
          let maxWindowCPUNanos = dtNanos.multipliedReportingOverflow(by: UInt64(effectiveCores)).overflow
            ? UInt64.max
            : (dtNanos * UInt64(effectiveCores))
          let dCPU = min(proc.cpuTimeNanos, maxWindowCPUNanos)
          acc.deltaCPUNanos = acc.deltaCPUNanos.addingReportingOverflow(dCPU).partialValue
          acc.deltaReadBytes = acc.deltaReadBytes.addingReportingOverflow(proc.diskBytesRead).partialValue
          acc.deltaWriteBytes = acc.deltaWriteBytes.addingReportingOverflow(proc.diskBytesWritten).partialValue
        }
      }

      accumulators[classified.id] = acc
    }

    var totalVisibleCPU = 0.0
    let stats: [PulseAppStat] = accumulators.values.map { acc in
      let cpuPercent: Double?
      let readBps: Double?
      let writeBps: Double?
      if hasValidDelta, cpuDenominator > 0, dtSeconds > 0 {
        let pct = (Double(acc.deltaCPUNanos) / cpuDenominator) * 100.0
        cpuPercent = pct
        totalVisibleCPU += pct
        readBps = Double(acc.deltaReadBytes) / dtSeconds
        writeBps = Double(acc.deltaWriteBytes) / dtSeconds
      } else {
        cpuPercent = nil
        readBps = nil
        writeBps = nil
      }

      return PulseAppStat(
        id: acc.id,
        displayName: acc.displayName,
        kind: acc.kind,
        bundlePath: acc.bundlePath,
        processCount: acc.processCount,
        cpuPercent: cpuPercent,
        footprintBytes: acc.footprintBytes,
        readBps: readBps,
        writeBps: writeBps,
        detail: acc.detail
      )
    }

    let topMemory = Array(
      stats
        .sorted { lhs, rhs in
          if lhs.footprintBytes != rhs.footprintBytes { return lhs.footprintBytes > rhs.footprintBytes }
          if lhs.processCount != rhs.processCount { return lhs.processCount > rhs.processCount }
          return lhs.id < rhs.id
        }
        .prefix(5)
    )

    let topCPU: [PulseAppStat]
    let topDisk: [PulseAppStat]
    let invisibleCPUPercent: Double?

    if hasValidDelta {
      topCPU = Array(
        stats
          .sorted { lhs, rhs in
            let lcpu = lhs.cpuPercent ?? 0
            let rcpu = rhs.cpuPercent ?? 0
            if lcpu != rcpu { return lcpu > rcpu }
            if lhs.footprintBytes != rhs.footprintBytes { return lhs.footprintBytes > rhs.footprintBytes }
            return lhs.id < rhs.id
          }
          .prefix(5)
      )

      topDisk = Array(
        stats
          .filter { ($0.readBps ?? 0) + ($0.writeBps ?? 0) > 0 }
          .sorted { lhs, rhs in
            let lTotal = (lhs.readBps ?? 0) + (lhs.writeBps ?? 0)
            let rTotal = (rhs.readBps ?? 0) + (rhs.writeBps ?? 0)
            if lTotal != rTotal { return lTotal > rTotal }
            let lWrite = lhs.writeBps ?? 0
            let rWrite = rhs.writeBps ?? 0
            if lWrite != rWrite { return lWrite > rWrite }
            return lhs.id < rhs.id
          }
          .prefix(5)
      )

      if let hostCPU, hostCPU.totalPercent.isFinite {
        let gap = max(0, hostCPU.totalPercent - totalVisibleCPU)
        invisibleCPUPercent = gap < 1.0 ? nil : gap
      } else {
        invisibleCPUPercent = nil
      }
    } else {
      topCPU = []
      topDisk = []
      invisibleCPUPercent = nil
    }

    return PulseTop(
      cpu: topCPU,
      memory: topMemory,
      disk: topDisk,
      invisibleCPUPercent: invisibleCPUPercent,
      visibleProcessCount: current.processes.count
    )
  }
}

// MARK: - 历史环形缓冲区与告警阈值

/// 固定容量的实时曲线环形缓冲区。
public struct PulseRing: Sendable, Equatable {
  public private(set) var values: [Double]
  public let capacity: Int

  public init(capacity: Int = 60) {
    self.capacity = max(1, capacity)
    self.values = []
  }

  public mutating func append(_ v: Double) {
    values.append(v)
    if values.count > capacity {
      values.removeFirst(values.count - capacity)
    }
  }

  public mutating func removeAll() {
    values.removeAll()
  }
}

/// 实时监控视觉告警阈值。
public enum PulseThresholds {
  public static let cpuWarnPercent = 80.0
  public static let memoryWarnFraction = 0.9
  public static let loadWarnFactor = 1.5
}

// MARK: - Java 参数解析与服务组归类

/// Java 启动参数解析辅助。
public enum PulseJavaArgs {
  private static let optionsWithValue: Set<String> = [
    "-cp",
    "-classpath",
    "--class-path",
    "-p",
    "--module-path",
    "--upgrade-module-path",
    "--add-modules",
    "--add-exports",
    "--add-opens",
    "--add-reads",
    "--limit-modules",
    "--patch-module",
  ]

  /// 提取主入口标识：跳过类路径/模块路径参数值，`-jar` 返回 jar 文件名，`-m` 返回主类名。
  public static func mainClass(_ args: [String]) -> String? {
    var index = 0
    while index < args.count {
      let arg = args[index]
      if arg.isEmpty {
        index += 1
        continue
      }
      // 跳过 argv[0]（例如 /usr/bin/java 或 java）
      if index == 0, isJavaExecutableToken(arg) {
        index += 1
        continue
      }
      if arg == "-jar" {
        guard index + 1 < args.count else { return nil }
        let jarPath = args[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !jarPath.isEmpty else { return nil }
        return lastPathComponent(of: jarPath)
      }
      if arg == "-m" || arg == "--module" {
        guard index + 1 < args.count else { return nil }
        return extractModuleMainClass(args[index + 1])
      }
      if arg.hasPrefix("--module=") {
        let value = String(arg.dropFirst("--module=".count))
        return extractModuleMainClass(value)
      }
      if optionsWithValue.contains(arg) {
        index += 2
        continue
      }
      if arg.hasPrefix("-") {
        index += 1
        continue
      }
      return arg
    }
    return nil
  }

  /// 提取 `-Xmx` 最大堆配置（若存在多个则取最后生效的一项）。
  public static func maxHeap(_ args: [String]) -> String? {
    args.last(where: { $0.hasPrefix("-Xmx") && $0.count > 4 })
  }

  private static func isJavaExecutableToken(_ token: String) -> Bool {
    if token.hasPrefix("-") { return false }
    if token.contains("/") { return true }
    return token.lowercased() == "java" || token.lowercased() == "java.exe"
  }

  private static func extractModuleMainClass(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if let slashIndex = trimmed.firstIndex(of: "/") {
      let afterSlash = String(trimmed[trimmed.index(after: slashIndex)...])
      return afterSlash.isEmpty ? trimmed : afterSlash
    }
    return trimmed
  }

  private static func lastPathComponent(of path: String) -> String {
    let parts = path.split(separator: "/", omittingEmptySubsequences: true)
    return parts.last.map(String.init) ?? path
  }
}

/// 进程服务组归类辅助。
public enum PulseCoalition {
  /// 将进程按 `.app/`、`.xpc/`/`.appex/`、`java`、普通进程顺序归类到服务组。
  public static func classify(
    path: String,
    name: String,
    javaArguments: [String]?
  ) -> (id: String, displayName: String, kind: PulseCoalitionKind, detail: String?) {
    let segments = path.split(separator: "/", omittingEmptySubsequences: false)

    // 1. 路径包含 `.app/`：取第一个 `.app` 路径段作为宿主应用组。
    if segments.count > 1 {
      for index in 0..<(segments.count - 1) {
        let seg = segments[index]
        if seg.hasSuffix(".app"), seg.count > 4 {
          let bundlePath = segments[0...index].joined(separator: "/")
          let appName = String(seg.dropLast(4))
          return ("app:\(bundlePath)", appName, .app, nil)
        }
      }

      // 2. 路径包含 `.xpc/` 或 `.appex/`：取最后一个扩展/服务段。
      for index in stride(from: segments.count - 2, through: 0, by: -1) {
        let seg = segments[index]
        if seg.hasSuffix(".xpc"), seg.count > 4 {
          let bundlePath = segments[0...index].joined(separator: "/")
          let serviceName = String(seg.dropLast(4))
          return ("xpc:\(bundlePath)", "\(serviceName) (.xpc)", .xpc, nil)
        }
        if seg.hasSuffix(".appex"), seg.count > 6 {
          let bundlePath = segments[0...index].joined(separator: "/")
          let extName = String(seg.dropLast(6))
          return ("xpc:\(bundlePath)", "\(extName) (.appex)", .xpc, nil)
        }
      }
    }

    // 3. Java 进程：进程名或路径末段为 `java` 且可解析出主入口。
    let lastSegment = path.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? ""
    if isJavaProcessName(lastSegment) || isJavaProcessName(name),
      let args = javaArguments,
      let fqcn = PulseJavaArgs.mainClass(args)
    {
      let shortName = shortJavaDisplayName(from: fqcn)
      let heap = PulseJavaArgs.maxHeap(args)
      return ("java:\(fqcn)", "Java · \(shortName)", .java, heap)
    }

    // 4. 其余独立进程。
    let displayName: String
    if !lastSegment.isEmpty {
      displayName = lastSegment
    } else if !name.isEmpty {
      displayName = name
    } else {
      displayName = "unknown"
    }
    let identifier = path.isEmpty ? displayName : path
    return ("proc:\(identifier)", displayName, .process, nil)
  }

  private static func isJavaProcessName(_ raw: String) -> Bool {
    guard !raw.isEmpty else { return false }
    let base = raw.lowercased().hasSuffix(".exe") ? String(raw.dropLast(4)) : raw
    return base.lowercased() == "java"
  }

  private static func shortJavaDisplayName(from fqcn: String) -> String {
    if fqcn.lowercased().hasSuffix(".jar") {
      return fqcn
    }
    if let last = fqcn.split(separator: ".").last {
      return String(last)
    }
    return fqcn
  }
}

// MARK: - 格式化工具

/// 字节容量、速率与百分比紧凑格式化工具。
public enum PulseFormat {
  private static let posixLocale = Locale(identifier: "en_US_POSIX")
  private static let pib: Double = 1_125_899_906_842_624
  private static let tib: Double = 1_099_511_627_776
  private static let gib: Double = 1_073_741_824
  private static let mib: Double = 1_048_576
  private static let kib: Double = 1_024

  /// 按 1024 进制将字节数格式化为紧凑字符串（如 `"4.18G"` / `"46M"` / `"812K"` / `"512B"`）。
  public static func bytes(_ v: UInt64) -> String {
    let value = Double(v)
    if value >= tib {
      return String(format: "%.2fT", locale: posixLocale, value / tib)
    }
    if value >= gib {
      return String(format: "%.2fG", locale: posixLocale, value / gib)
    }
    if value >= mib {
      let mb = value / mib
      if mb < 10.0 {
        return String(format: "%.1fM", locale: posixLocale, mb)
      }
      let rounded = Int(mb.rounded())
      if rounded >= 1024 {
        return "1.00G"
      }
      return "\(rounded)M"
    }
    if value >= kib {
      let kb = value / kib
      let rounded = Int(kb.rounded())
      if rounded >= 1024 {
        return "1.0M"
      }
      return "\(rounded)K"
    }
    return "\(v)B"
  }

  /// 按 1024 进制将字节速率格式化为最多 4 个字符的紧凑字符串（如 `"1.2M"` / `"86K"` / `"--"`）。
  public static func rate(_ bytesPerSecond: Double?) -> String {
    guard let value = bytesPerSecond, value.isFinite, value >= 0 else { return "--" }
    if value < 1000.0 {
      return "\(Int(value))B"
    }

    let tiers: [(unit: String, scale: Double, nextUnit: String)] = [
      ("K", kib, "M"),
      ("M", mib, "G"),
      ("G", gib, "T"),
      ("T", tib, "P"),
    ]
    for tier in tiers {
      if value < tier.scale * 1024.0 {
        return formatRateTier(value / tier.scale, unit: tier.unit, nextUnit: tier.nextUnit)
      }
    }

    let pb = value / pib
    let tenths = (pb * 10.0).rounded()
    if tenths < 100.0 {
      return String(format: "%.1fP", locale: posixLocale, tenths / 10.0)
    }
    let whole = pb.rounded()
    if whole < 1000.0 {
      return "\(Int(whole))P"
    }
    return "999P"
  }

  /// 将百分比数值格式化为整数百分比（`nil` 或非有限值返回 `"--%"`）。
  public static func percent(_ v: Double?) -> String {
    guard let v, v.isFinite else { return "--%" }
    let rounded = v.rounded()
    guard rounded >= -1e15, rounded <= 1e15 else { return "--%" }
    return "\(Int(rounded))%"
  }

  private static func formatRateTier(_ scaled: Double, unit: String, nextUnit: String) -> String {
    let tenths = (scaled * 10.0).rounded()
    if tenths < 100.0 {
      return String(format: "%.1f%@", locale: posixLocale, tenths / 10.0, unit)
    }
    let whole = Int(scaled.rounded())
    if whole < 1000 {
      return "\(whole)\(unit)"
    }
    return "1.0\(nextUnit)"
  }
}
