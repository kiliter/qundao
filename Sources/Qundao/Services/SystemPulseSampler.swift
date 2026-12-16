import Darwin
import Foundation
import IOKit
import QundaoCore
import SystemConfiguration

/// 可选监控网卡描述（供设置页展示与选择）。
struct PulseNetworkInterface: Identifiable, Hashable, Sendable {
  let id: String // BSD 名
  let displayName: String
  let isVirtual: Bool
}

/// 枚举本机可用的物理网卡与虚拟/代理网络接口（仅用于设置页列表，物理网卡排在前）。
enum PulseNetworkInterfaces {
  static func available() -> [PulseNetworkInterface] {
    var byID: [String: PulseNetworkInterface] = [:]

    if let scInterfaces = (SCNetworkInterfaceCopyAll() as NSArray) as? [SCNetworkInterface] {
      for iface in scInterfaces {
        guard let bsdRef = SCNetworkInterfaceGetBSDName(iface) else { continue }
        let id = (bsdRef as String).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { continue }

        let rawDisplay = SCNetworkInterfaceGetLocalizedDisplayName(iface)
          .map { ($0 as String).trimmingCharacters(in: .whitespacesAndNewlines) }
        let displayName = (rawDisplay?.isEmpty == false) ? rawDisplay! : id
        let typeStr = SCNetworkInterfaceGetInterfaceType(iface).map { $0 as String }
        let isVirtual = (typeStr == "Bridge") || (typeStr == "Loopback")
          || id.hasPrefix("bridge") || id.hasPrefix("lo")

        if let existing = byID[id] {
          // 同名去重时优先保留可读展示名
          if existing.displayName == existing.id && displayName != id {
            byID[id] = PulseNetworkInterface(id: id, displayName: displayName, isVirtual: isVirtual)
          }
        } else {
          byID[id] = PulseNetworkInterface(id: id, displayName: displayName, isVirtual: isVirtual)
        }
      }
    }

    var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
    if getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr {
      defer { freeifaddrs(firstAddr) }
      var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
      while let ifa = cursor {
        cursor = ifa.pointee.ifa_next
        guard let cName = ifa.pointee.ifa_name else { continue }
        let id = String(cString: cName).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, byID[id] == nil else { continue }
        byID[id] = PulseNetworkInterface(id: id, displayName: id, isVirtual: true)
      }
    }

    return byID.values.sorted { lhs, rhs in
      if lhs.isVirtual != rhs.isVirtual {
        return !lhs.isVirtual
      }
      return lhs.id.localizedStandardCompare(rhs.id) == .orderedAscending
    }
  }
}

/// 系统机能只读采样协议（便于测试注入可控采样桩）。
protocol SystemPulseSampling: Sendable {
  func sampleHost(networkInterface: String?) -> PulseHostSample
  func sampleProcesses() -> PulseProcessSample
}

/// 进程唯一键（防止 PID 复用误命中缓存）。
private struct ProcessCacheKey: Hashable {
  let pid: Int32
  let startAbsTime: UInt64
}

/// 进程静态元数据缓存项。
private struct CachedProcessMetadata: Sendable {
  let path: String
  let name: String
  let javaArguments: [String]?
}

/// 线程安全的进程路径、`proc_name` 与 Java 启动参数缓存。
/// 仅在首次见到 `(pid, startAbsTime)` 时查询上述三项，驻留进程后续只调用 `proc_pid_rusage`。
private final class ProcessMetadataCache: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [ProcessCacheKey: CachedProcessMetadata] = [:]
  private let maxEntries = 1024

  func metadata(
    for pid: Int32,
    startAbsTime: UInt64,
    resolve: () -> CachedProcessMetadata
  ) -> CachedProcessMetadata {
    let key = ProcessCacheKey(pid: pid, startAbsTime: startAbsTime)
    lock.lock()
    if let hit = storage[key] {
      lock.unlock()
      return hit
    }
    lock.unlock()

    let loaded = resolve()

    lock.lock()
    if storage.count >= maxEntries {
      storage.removeAll(keepingCapacity: true)
    }
    storage[key] = loaded
    lock.unlock()
    return loaded
  }
}

/// 根卷容量缓存（每 10 秒刷新一次，避免每秒穿透 `URL.resourceValues`）。
private final class RootDiskCapacityCache: @unchecked Sendable {
  private let lock = NSLock()
  private var cachedDisk: PulseDisk?
  private var lastUpdatedNanos: UInt64 = 0
  private let refreshIntervalNanos: UInt64 = 10_000_000_000

  func disk(nowNanos: UInt64, fetch: () -> PulseDisk) -> PulseDisk {
    lock.lock()
    if let cached = cachedDisk,
       nowNanos >= lastUpdatedNanos,
       (nowNanos - lastUpdatedNanos) < refreshIntervalNanos
    {
      lock.unlock()
      return cached
    }
    lock.unlock()

    let fresh = fetch()

    lock.lock()
    cachedDisk = fresh
    lastUpdatedNanos = nowNanos
    lock.unlock()
    return fresh
  }
}

private enum MachTimebase {
  static let info: mach_timebase_info_data_t = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    if info.denom == 0 {
      info.numer = 1
      info.denom = 1
    }
    return info
  }()
}

/// 基于 Darwin / Mach / IOKit / Foundation 原生只读 API 的系统机能采样器。
/// 绝对禁止 fork 子进程，禁止读取无关网卡或外部文件。
struct SystemPulseSampler: SystemPulseSampling {
  private let processCache = ProcessMetadataCache()
  private let rootDiskCache = RootDiskCapacityCache()

  private static let kernelArgMax: Int = {
    var argMax: Int32 = 0
    var size = MemoryLayout<Int32>.stride
    var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
    if sysctl(&mib, 2, &argMax, &size, nil, 0) == 0, argMax > 0 {
      return Int(argMax)
    }
    return 262_144
  }()

  init() {}

  func sampleHost(networkInterface: String?) -> PulseHostSample {
    let monotonicNanos = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    let host = mach_host_self()
    defer { mach_port_deallocate(mach_task_self_, host) }

    let hostTicks = sampleHostCPUTicks(host: host)
    let memory = sampleMemory(host: host)
    let load1 = sampleLoad1()
    let coreCount = max(1, ProcessInfo.processInfo.activeProcessorCount)
    let disk = rootDiskCache.disk(nowNanos: monotonicNanos) {
      sampleRootDisk()
    }
    let diskIO = sampleDiskIO()

    let net: PulseNetCounters?
    if let trimmed = networkInterface?.trimmingCharacters(in: .whitespacesAndNewlines),
       !trimmed.isEmpty
    {
      net = sampleNetCounters(interfaceName: trimmed)
    } else {
      net = nil
    }

    return PulseHostSample(
      monotonicNanos: monotonicNanos,
      hostTicks: hostTicks,
      memory: memory,
      load1: load1,
      coreCount: coreCount,
      disk: disk,
      diskIO: diskIO,
      net: net
    )
  }

  func sampleProcesses() -> PulseProcessSample {
    let monotonicNanos = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    let coreCount = max(1, ProcessInfo.processInfo.activeProcessorCount)

    let estimatedCount = proc_listallpids(nil, 0)
    guard estimatedCount > 0 else {
      return PulseProcessSample(monotonicNanos: monotonicNanos, coreCount: coreCount, processes: [])
    }

    var capacity = max(Int(estimatedCount) + 64, 256)
    var pids = [pid_t](repeating: 0, count: capacity)
    var returnedCount = pids.withUnsafeMutableBytes { buf in
      proc_listallpids(buf.baseAddress, Int32(buf.count))
    }
    if returnedCount >= Int32(capacity) {
      capacity = Int(returnedCount) + 64
      pids = [pid_t](repeating: 0, count: capacity)
      returnedCount = pids.withUnsafeMutableBytes { buf in
        proc_listallpids(buf.baseAddress, Int32(buf.count))
      }
    }
    guard returnedCount > 0 else {
      return PulseProcessSample(monotonicNanos: monotonicNanos, coreCount: coreCount, processes: [])
    }
    let validCount = min(Int(returnedCount), pids.count)

    let timebase = MachTimebase.info
    var pathBuffer = [CChar](repeating: 0, count: 4096)
    var nameBuffer = [CChar](repeating: 0, count: 1024)
    var javaArgsBuffer: [UInt8] = []
    var processes: [PulseRawProcess] = []
    processes.reserveCapacity(validCount)

    for index in 0..<validCount {
      let pid = pids[index]
      guard pid > 0 else { continue }

      var info = rusage_info_v4()
      let rc = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rusagePtr in
          proc_pid_rusage(pid, RUSAGE_INFO_V4, rusagePtr)
        }
      }
      guard rc == 0 else { continue }

      let startAbsTime = info.ri_proc_start_abstime
      let meta = processCache.metadata(for: pid, startAbsTime: startAbsTime) {
        pathBuffer[0] = 0
        let pathLen = pathBuffer.withUnsafeMutableBytes { buf in
          proc_pidpath(pid, buf.baseAddress, UInt32(buf.count))
        }
        let path: String
        if pathLen > 0 {
          pathBuffer[pathBuffer.count - 1] = 0
          path = String(cString: pathBuffer)
        } else {
          path = ""
        }

        nameBuffer[0] = 0
        let nameLen = nameBuffer.withUnsafeMutableBytes { buf in
          proc_name(pid, buf.baseAddress, UInt32(buf.count))
        }
        let name: String
        if nameLen > 0 {
          nameBuffer[nameBuffer.count - 1] = 0
          name = String(cString: nameBuffer)
        } else if !path.isEmpty {
          name = Self.lastPathComponent(of: path)
        } else {
          name = ""
        }

        let javaArguments: [String]?
        if Self.isJavaProcess(name: name, path: path) {
          javaArguments = Self.readJavaArguments(pid: pid, buffer: &javaArgsBuffer)
        } else {
          javaArguments = nil
        }

        return CachedProcessMetadata(
          path: path,
          name: name,
          javaArguments: javaArguments
        )
      }

      let rawTicks = info.ri_user_time &+ info.ri_system_time
      let cpuTimeNanos = Self.machTicksToNanos(rawTicks, timebase: timebase)
      let startUptimeNanos = startAbsTime > 0 ? Self.machTicksToNanos(startAbsTime, timebase: timebase) : nil

      processes.append(
        PulseRawProcess(
          pid: pid,
          startAbsTime: startAbsTime,
          path: meta.path,
          name: meta.name,
          cpuTimeNanos: cpuTimeNanos,
          physFootprint: info.ri_phys_footprint,
          diskBytesRead: info.ri_diskio_bytesread,
          diskBytesWritten: info.ri_diskio_byteswritten,
          javaArguments: meta.javaArguments,
          startUptimeNanos: startUptimeNanos
        )
      )
    }

    return PulseProcessSample(
      monotonicNanos: monotonicNanos,
      coreCount: coreCount,
      processes: processes
    )
  }

  // MARK: - 整机指标采样

  private func sampleHostCPUTicks(host: host_t) -> PulseHostCPUTicks {
    var cpuLoad = host_cpu_load_info_data_t()
    var count = mach_msg_type_number_t(
      MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride
    )
    let result = withUnsafeMutablePointer(to: &cpuLoad) { ptr in
      ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
        host_statistics(host, HOST_CPU_LOAD_INFO, intPtr, &count)
      }
    }
    guard result == KERN_SUCCESS else {
      return PulseHostCPUTicks()
    }
    return PulseHostCPUTicks(
      user: UInt64(cpuLoad.cpu_ticks.0),
      system: UInt64(cpuLoad.cpu_ticks.1),
      idle: UInt64(cpuLoad.cpu_ticks.2),
      nice: UInt64(cpuLoad.cpu_ticks.3)
    )
  }

  private func sampleMemory(host: host_t) -> PulseMemory {
    let totalBytes = ProcessInfo.processInfo.physicalMemory
    var appBytes: UInt64 = 0
    var wiredBytes: UInt64 = 0
    var compressedBytes: UInt64 = 0

    var vmStats = vm_statistics64()
    var count = mach_msg_type_number_t(
      MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride
    )
    let result = withUnsafeMutablePointer(to: &vmStats) { ptr in
      ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
        host_statistics64(host, HOST_VM_INFO64, intPtr, &count)
      }
    }
    if result == KERN_SUCCESS {
      let pageSize = UInt64(vm_kernel_page_size)
      let internalPages = UInt64(vmStats.internal_page_count)
      let purgeablePages = UInt64(vmStats.purgeable_count)
      let appPages = internalPages >= purgeablePages ? (internalPages - purgeablePages) : 0
      appBytes = appPages * pageSize
      wiredBytes = UInt64(vmStats.wire_count) * pageSize
      compressedBytes = UInt64(vmStats.compressor_page_count) * pageSize
    }

    var swapUsedBytes: UInt64 = 0
    var swapTotalBytes: UInt64 = 0
    var swap = xsw_usage()
    var swapSize = MemoryLayout<xsw_usage>.stride
    if sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) == 0 {
      swapUsedBytes = swap.xsu_used
      swapTotalBytes = swap.xsu_total
    }

    var pressureLevel: Int32 = 1
    var pressureSize = MemoryLayout<Int32>.stride
    let pressure: PulsePressure
    if sysctlbyname("kern.memorystatus_vm_pressure_level", &pressureLevel, &pressureSize, nil, 0) == 0 {
      pressure = PulsePressure(sysctlLevel: pressureLevel)
    } else {
      pressure = .normal
    }

    return PulseMemory(
      totalBytes: totalBytes,
      appBytes: appBytes,
      wiredBytes: wiredBytes,
      compressedBytes: compressedBytes,
      swapUsedBytes: swapUsedBytes,
      swapTotalBytes: swapTotalBytes,
      pressure: pressure
    )
  }

  private func sampleLoad1() -> Double {
    var loads = [Double](repeating: 0, count: 3)
    let count = getloadavg(&loads, 3)
    guard count >= 1, loads[0].isFinite else { return 0 }
    return max(0, loads[0])
  }

  private func sampleRootDisk() -> PulseDisk {
    let rootURL = URL(fileURLWithPath: "/")
    guard let values = try? rootURL.resourceValues(
      forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]
    ) else {
      return PulseDisk()
    }
    let totalBytes = values.volumeTotalCapacity.map { UInt64(max(0, $0)) } ?? 0
    let availableBytes = values.volumeAvailableCapacityForImportantUsage.map { UInt64(max(0, $0)) } ?? 0
    return PulseDisk(totalBytes: totalBytes, availableBytes: availableBytes)
  }

  // MARK: - 磁盘 I/O（IOKit）

  private func sampleDiskIO() -> PulseIOCounters? {
    guard let matching = IOServiceMatching("IOBlockStorageDriver") else {
      return nil
    }
    var iterator: io_iterator_t = 0
    let result = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
    guard result == KERN_SUCCESS else {
      return nil
    }
    defer { IOObjectRelease(iterator) }

    var driverCount = 0
    var totalRead: UInt64 = 0
    var totalWrite: UInt64 = 0
    var hasStatistics = false

    while true {
      let service = IOIteratorNext(iterator)
      guard service != 0 else { break }
      defer { IOObjectRelease(service) }
      driverCount += 1

      if let statsRef = IORegistryEntryCreateCFProperty(
        service,
        "Statistics" as CFString,
        kCFAllocatorDefault,
        0
      )?.takeRetainedValue(),
        let stats = statsRef as? [String: Any]
      {
        let readVal = Self.uint64Value(stats["Bytes (Read)"])
        let writeVal = Self.uint64Value(stats["Bytes (Write)"])
        if readVal != nil || writeVal != nil {
          hasStatistics = true
        }
        if let readVal {
          totalRead = totalRead.addingReportingOverflow(readVal).partialValue
        }
        if let writeVal {
          totalWrite = totalWrite.addingReportingOverflow(writeVal).partialValue
        }
      }
    }

    guard driverCount > 0, hasStatistics else {
      return nil
    }
    return PulseIOCounters(readBytes: totalRead, writeBytes: totalWrite)
  }

  private static func uint64Value(_ raw: Any?) -> UInt64? {
    if let val = raw as? UInt64 { return val }
    if let num = raw as? NSNumber { return num.uint64Value }
    return nil
  }

  // MARK: - 单网卡 NET_RT_IFLIST2 采集

  private func sampleNetCounters(interfaceName: String) -> PulseNetCounters? {
    let idx = interfaceName.withCString { if_nametoindex($0) }
    guard idx != 0, idx <= UInt32(Int32.max), let targetIndex = UInt16(exactly: idx) else {
      return nil
    }

    var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, Int32(idx)]
    var requiredLen: size_t = 0
    guard sysctl(&mib, UInt32(mib.count), nil, &requiredLen, nil, 0) == 0, requiredLen > 0 else {
      return nil
    }

    var buffer = [UInt8](repeating: 0, count: requiredLen)
    var actualLen = buffer.count
    var rc = buffer.withUnsafeMutableBytes { rawBuf in
      sysctl(&mib, UInt32(mib.count), rawBuf.baseAddress, &actualLen, nil, 0)
    }
    if rc != 0 && errno == ENOMEM {
      let retryCount = max(actualLen, requiredLen) + 1024
      buffer = [UInt8](repeating: 0, count: retryCount)
      actualLen = buffer.count
      rc = buffer.withUnsafeMutableBytes { rawBuf in
        sysctl(&mib, UInt32(mib.count), rawBuf.baseAddress, &actualLen, nil, 0)
      }
    }
    guard rc == 0, actualLen > 0 else {
      return nil
    }

    let validLen = min(actualLen, buffer.count)
    return buffer.withUnsafeBytes { rawBuf in
      let slice = UnsafeRawBufferPointer(rebasing: rawBuf.prefix(validLen))
      return Self.parseRouteInterfaceCounters(slice, targetIndex: targetIndex)
    }
  }

  /// 遍历 `NET_RT_IFLIST2` 返回缓冲区中的路由消息，仅提取目标 `RTM_IFINFO2` 的 64 位收发字节数。
  static func parseRouteInterfaceCounters(
    _ bytes: UnsafeRawBufferPointer,
    targetIndex: UInt16? = nil
  ) -> PulseNetCounters? {
    let headerSize = MemoryLayout<if_msghdr>.stride
    let header2Size = MemoryLayout<if_msghdr2>.stride
    var offset = 0

    while offset + headerSize <= bytes.count {
      let hdr = bytes.loadUnaligned(fromByteOffset: offset, as: if_msghdr.self)
      let msgLen = Int(hdr.ifm_msglen)
      guard msgLen > 0, offset + msgLen <= bytes.count else { break }

      if Int32(hdr.ifm_type) == RTM_IFINFO2,
         msgLen >= header2Size,
         offset + header2Size <= bytes.count
      {
        let hdr2 = bytes.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
        if targetIndex == nil || hdr2.ifm_index == targetIndex {
          return PulseNetCounters(
            rxBytes: hdr2.ifm_data.ifi_ibytes,
            txBytes: hdr2.ifm_data.ifi_obytes
          )
        }
      }

      offset += msgLen
    }

    return nil
  }

  // MARK: - 时间换算与 Java 参数解析

  static func machTicksToNanos(_ ticks: UInt64, timebase: mach_timebase_info_data_t) -> UInt64 {
    let numer = UInt64(timebase.numer)
    let denom = UInt64(timebase.denom)
    guard denom > 0 else { return ticks }
    if numer == denom { return ticks }
    let (high, low) = ticks.multipliedFullWidth(by: numer)
    if high == 0 {
      return low / denom
    }
    if high < denom {
      return denom.dividingFullWidth((high, low)).quotient
    }
    return UInt64.max
  }

  private static func isJavaProcess(name: String, path: String) -> Bool {
    if name == "java" { return true }
    guard !path.isEmpty else { return false }
    return lastPathComponent(of: path) == "java"
  }

  private static func lastPathComponent(of path: String) -> String {
    path.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? ""
  }

  private static func readJavaArguments(pid: Int32, buffer: inout [UInt8]) -> [String]? {
    if buffer.count < kernelArgMax {
      buffer = [UInt8](repeating: 0, count: kernelArgMax)
    }
    var size = buffer.count
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    let rc = buffer.withUnsafeMutableBytes { rawBuf in
      sysctl(&mib, 3, rawBuf.baseAddress, &size, nil, 0)
    }
    guard rc == 0, size >= MemoryLayout<Int32>.stride else { return nil }
    let parsed = buffer.withUnsafeBufferPointer { bufPtr in
      let sliceCount = min(size, bufPtr.count)
      return parseKernelProcArgs2(UnsafeBufferPointer(rebasing: bufPtr.prefix(sliceCount)))
    }
    guard let parsed else { return nil }
    return Array(parsed.dropFirst())
  }

  /// 解析 `KERN_PROCARGS2` 二进制布局：`argc(Int32)` + 可执行路径 `\0` 结尾 + `\0` 对齐填充 + `argv` 数组。
  static func parseKernelProcArgs2(_ bytes: UnsafeBufferPointer<UInt8>) -> [String]? {
    guard bytes.count >= MemoryLayout<Int32>.stride else { return nil }
    let argc = UnsafeRawBufferPointer(bytes).loadUnaligned(as: Int32.self)
    guard argc > 0, argc <= 65_536 else { return nil }

    var index = MemoryLayout<Int32>.stride
    // 跳过 exec_path
    while index < bytes.count && bytes[index] != 0 {
      index += 1
    }
    guard index < bytes.count else { return nil }

    // 跳过 exec_path 结尾 \0 及对齐填充的连续 \0
    while index < bytes.count && bytes[index] == 0 {
      index += 1
    }

    var args: [String] = []
    args.reserveCapacity(Int(argc))
    while index < bytes.count && args.count < Int(argc) {
      let start = index
      while index < bytes.count && bytes[index] != 0 {
        index += 1
      }
      args.append(String(decoding: bytes[start..<index], as: UTF8.self))
      index += 1
    }
    return args.isEmpty ? nil : args
  }
}
