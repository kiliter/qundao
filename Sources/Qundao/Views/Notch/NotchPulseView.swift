import AppKit
import QundaoCore
import SwiftUI

/// 刘海「实时机能监控」看板（纯只读）：
/// - 元信息行（实时状态点、采集耗时、暂停/继续开关）；
/// - 2×2 等宽指标卡（CPU / 内存 / 磁盘 / 网络，含 22pt 历史曲线与分段条）；
/// - 固定 5 行 Top 榜（CPU / 内存 / 磁盘），保证展开态高度全程零跳变。
struct NotchPulseView: View {
  let pulse: SystemPulseStore
  var onMeasure: (CGFloat) -> Void = { _ in }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 9) {
        PulseMetaRow(pulse: pulse)
        PulseMetricsGrid(pulse: pulse)
        PulseTopCard(pulse: pulse)
      }
      .padding(.horizontal, 14)
      .padding(.top, 10)
      .padding(.bottom, 12)
      // 直接在测量视图内回报内容高度，且内部各区块高度恒定，杜绝每秒刷新触发外框弹簧重算。
      .background(GeometryReader { proxy in
        Color.clear
          .onAppear { onMeasure(proxy.size.height) }
          .onChange(of: proxy.size.height) { _, height in onMeasure(height) }
      })
    }
    .scrollIndicators(.never)
  }
}

// MARK: - 1. 元信息行

private struct PulseMetaRow: View {
  let pulse: SystemPulseStore
  @State private var pauseHover = false

  var body: some View {
    let isRunning = pulse.isRunning
    let isPaused = pulse.isPaused
    let costText = String(format: "%.1f", pulse.lastCostMs)

    HStack(spacing: 8) {
      HStack(spacing: 5) {
        PulseMetaDot(active: isRunning && !isPaused)
        Text(isPaused ? "已暂停" : "实时 · 每秒")
          .font(.system(size: 10.5, weight: .heavy))
          .foregroundStyle(Color.white.opacity(0.84))
          .lineLimit(1)
      }

      Text("采集 \(costText)ms")
        .font(P5.mono(10, weight: .regular))
        .foregroundStyle(Color.white.opacity(0.48))
        .lineLimit(1)

      Spacer(minLength: 4)

      Button {
        pulse.togglePause()
      } label: {
        HStack(spacing: 4) {
          Image(systemName: isPaused ? "play.fill" : "pause.fill")
            .font(.system(size: 8.5, weight: .bold))
          Text(isPaused ? "继续" : "暂停")
            .font(P5.heavy(10))
        }
        .foregroundStyle(pauseHover ? Color.black : .white)
        .padding(.horizontal, 9)
        .frame(height: 22)
        .background(
          pauseHover ? Color.white : Color.white.opacity(0.11),
          in: P5Slant(slant: 0.08)
        )
        .overlay(
          P5Slant(slant: 0.08)
            .stroke(Color.white.opacity(0.20), lineWidth: 1)
        )
      }
      .buttonStyle(.plain)
      .fixedSize()
      .onHover { pauseHover = $0 }
      .help(isPaused ? "继续每秒采样" : "暂停实时采样（保留当前画面）")
    }
    .frame(height: 22)
  }
}

private struct PulseMetaDot: View {
  let active: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var dimmed = false

  var body: some View {
    Circle()
      .fill(active ? P5.red : Color(white: 0.42))
      .frame(width: 6.5, height: 6.5)
      .opacity(active && !reduceMotion && dimmed ? 0.25 : 1.0)
      .onAppear { syncAnimation() }
      .onChange(of: active) { _, _ in syncAnimation() }
      .onChange(of: reduceMotion) { _, _ in syncAnimation() }
  }

  private func syncAnimation() {
    var tx = Transaction()
    tx.disablesAnimations = true
    withTransaction(tx) { dimmed = false }
    guard active, !reduceMotion else { return }
    withAnimation(.easeInOut(duration: 0.5).repeatForever(autoreverses: true)) {
      dimmed = true
    }
  }
}

// MARK: - 2. 2×2 指标卡网格

private struct PulseMetricsGrid: View {
  let pulse: SystemPulseStore

  var body: some View {
    VStack(spacing: 7) {
      HStack(spacing: 7) {
        PulseCPUCard(pulse: pulse)
        PulseMemoryCard(pulse: pulse)
      }
      HStack(spacing: 7) {
        PulseDiskCard(pulse: pulse)
        PulseNetworkCard(pulse: pulse)
      }
    }
  }
}

private struct PulseStatCard<Badge: View, Value: View, Chart: View, Foot: View>: View {
  let symbol: String
  let title: String
  @ViewBuilder let badge: () -> Badge
  @ViewBuilder let value: () -> Value
  @ViewBuilder let chart: () -> Chart
  @ViewBuilder let foot: () -> Foot

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 4) {
        Image(systemName: symbol)
          .font(.system(size: 10.5, weight: .bold))
          .foregroundStyle(Color.white.opacity(0.80))
        Text(title)
          .font(P5.heavy(10.5))
          .foregroundStyle(Color.white.opacity(0.80))
          .lineLimit(1)
          .layoutPriority(1)
        Spacer(minLength: 4)
        badge()
      }
      .frame(height: 17)

      value()
        .frame(height: 29, alignment: .leading)

      chart()
        .frame(height: 22)

      foot()
        .frame(height: 14, alignment: .leading)
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 8)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color(white: 0.09), in: P5CardShape(inset: 6))
    .overlay(
      P5CardShape(inset: 6)
        .stroke(Color.white.opacity(0.13), lineWidth: 1)
    )
  }
}

private struct PulseCardBadge: View {
  let text: String
  var foreground: Color = Color.white.opacity(0.85)
  var background: Color = Color.white.opacity(0.12)

  var body: some View {
    Text(text)
      .font(P5.mono(9, weight: .black))
      .foregroundStyle(foreground)
      .lineLimit(1)
      .truncationMode(.middle)
      .padding(.horizontal, 5.5)
      .padding(.vertical, 2)
      .background(background, in: P5Slant(slant: 0.08))
  }
}

private struct PulseCPUCard: View {
  let pulse: SystemPulseStore
  @Environment(AppStore.self) private var store

  var body: some View {
    let live = pulse.live
    let cpu = live?.cpu
    let cpuThreshold = store.preferences.isPulseCPUAlertEnabled
      ? store.preferences.effectivePulseCPUThresholdPercent
      : PulseThresholds.cpuWarnPercent
    let cpuWarn = (cpu?.totalPercent ?? 0) >= cpuThreshold
    let cores = max(1, live?.coreCount ?? 1)
    let loadWarn = (live?.load1 ?? 0) > Double(cores) * PulseThresholds.loadWarnFactor
    let coreBadge = live.map { "\($0.coreCount)核" } ?? "--核"

    PulseStatCard(symbol: "cpu", title: "CPU") {
      PulseCardBadge(text: coreBadge)
    } value: {
      HStack(alignment: .firstTextBaseline, spacing: 4) {
        Text(live == nil ? "--" : PulseFormat.percent(cpu?.totalPercent))
          .font(P5.numeral(20))
          .foregroundStyle(cpuWarn ? P5.warn : (cpu == nil ? Color.white.opacity(0.45) : .white))
          .lineLimit(1)
          .minimumScaleFactor(0.75)
      }
    } chart: {
      PulseSparkline(
        series: [
          PulseSparkSeries(values: pulse.cpuHistory.values, stroke: P5.red, fill: P5.red.opacity(0.16), lineWidth: 1.6),
        ],
        capacity: pulse.cpuHistory.capacity,
        minPeak: 100.0
      )
    } foot: {
      HStack(spacing: 8) {
        PulseFootItem(symbol: "person.fill", text: PulseFormat.percent(cpu?.userPercent))
        PulseFootItem(symbol: "gearshape.fill", text: PulseFormat.percent(cpu?.systemPercent))
        PulseFootItem(
          symbol: "gauge.medium",
          text: live.map { String(format: "%.1f", $0.load1) } ?? "--",
          color: loadWarn ? P5.warn : Color.white.opacity(0.62)
        )
      }
    }
  }
}

private struct PulseMemoryCard: View {
  let pulse: SystemPulseStore
  @Environment(AppStore.self) private var store

  var body: some View {
    let live = pulse.live
    let memory = live?.memory
    let memThresholdFraction = store.preferences.isPulseMemoryAlertEnabled
      ? (store.preferences.effectivePulseMemoryThresholdPercent / 100.0)
      : PulseThresholds.memoryWarnFraction
    let memWarn = (live?.memoryUsedFraction ?? 0) >= memThresholdFraction

    let pressureBadge: (text: String, fg: Color, bg: Color) = {
      guard let memory else {
        return ("--", Color.white.opacity(0.65), Color.white.opacity(0.12))
      }
      switch memory.pressure {
      case .normal:
        return ("正常", Color(red: 0.431, green: 0.906, blue: 0.604), P5.ok.opacity(0.20))
      case .warning:
        return ("紧张", .black, P5.warn)
      case .critical:
        return ("严重", .white, P5.red)
      }
    }()

    PulseStatCard(symbol: "memorychip", title: "内存") {
      PulseCardBadge(text: pressureBadge.text, foreground: pressureBadge.fg, background: pressureBadge.bg)
    } value: {
      HStack(alignment: .firstTextBaseline, spacing: 3) {
        Text(memory.map { PulseFormat.bytes($0.usedBytes) } ?? "--")
          .font(P5.numeral(20))
          .foregroundStyle(memWarn ? P5.warn : (memory == nil ? Color.white.opacity(0.45) : .white))
          .lineLimit(1)
          .minimumScaleFactor(0.75)
        if let memory {
          Text("/\(PulseFormat.bytes(memory.totalBytes))")
            .font(.system(size: 10, weight: .bold).monospacedDigit())
            .foregroundStyle(Color.white.opacity(0.52))
            .lineLimit(1)
            .minimumScaleFactor(0.75)
        }
      }
    } chart: {
      PulseMemorySegmentedBar(memory: memory)
    } foot: {
      HStack(spacing: 8) {
        PulseFootItem(
          symbol: "archivebox.fill",
          text: memory.map { PulseFormat.bytes($0.compressedBytes) } ?? "--"
        )
        PulseFootItem(
          symbol: "arrow.left.arrow.right",
          text: memory.map { PulseFormat.bytes($0.swapUsedBytes) } ?? "--"
        )
      }
    }
  }
}

private struct PulseMemorySegmentedBar: View {
  let memory: PulseMemory?

  var body: some View {
    GeometryReader { proxy in
      let total = Double(memory?.totalBytes ?? 0)
      let appFrac = total > 0 ? min(1.0, max(0.0, Double(memory?.appBytes ?? 0) / total)) : 0
      let wiredFrac = total > 0 ? min(max(0.0, 1.0 - appFrac), max(0.0, Double(memory?.wiredBytes ?? 0) / total)) : 0
      let compFrac = total > 0 ? min(max(0.0, 1.0 - appFrac - wiredFrac), max(0.0, Double(memory?.compressedBytes ?? 0) / total)) : 0

      ZStack(alignment: .leading) {
        Color.white.opacity(0.10)
        HStack(spacing: 0) {
          if appFrac > 0 {
            Color.white.frame(width: proxy.size.width * appFrac)
          }
          if wiredFrac > 0 {
            Color(red: 0.431, green: 0.431, blue: 0.451).frame(width: proxy.size.width * wiredFrac)
          }
          if compFrac > 0 {
            P5.warn.frame(width: proxy.size.width * compFrac)
          }
        }
      }
    }
    .frame(height: 7)
    .clipShape(P5Slant(slant: 0.03))
    .frame(maxHeight: .infinity, alignment: .center)
  }
}

private struct PulseDiskCard: View {
  let pulse: SystemPulseStore

  var body: some View {
    let live = pulse.live
    let diskUsedPct: Double? = live.flatMap { m in
      guard m.disk.totalBytes > 0 else { return nil }
      let used = m.disk.totalBytes >= m.disk.availableBytes ? (m.disk.totalBytes - m.disk.availableBytes) : 0
      return Double(used) / Double(m.disk.totalBytes) * 100.0
    }
    let readRate = PulseFormat.rate(live?.diskReadBps)
    let writeRate = PulseFormat.rate(live?.diskWriteBps)
    let readText = readRate == "--" ? "读 --" : "读 \(readRate)/s"
    let writeText = writeRate == "--" ? "写 --" : "写 \(writeRate)/s"

    PulseStatCard(symbol: "internaldrive", title: "磁盘") {
      PulseCardBadge(text: PulseFormat.percent(diskUsedPct))
    } value: {
      HStack(alignment: .firstTextBaseline, spacing: 3) {
        Text(live.map { PulseFormat.bytes($0.disk.availableBytes) } ?? "--")
          .font(P5.numeral(20))
          .foregroundStyle(live == nil ? Color.white.opacity(0.45) : .white)
          .lineLimit(1)
          .minimumScaleFactor(0.75)
        Text("可用")
          .font(.system(size: 10, weight: .bold))
          .foregroundStyle(Color.white.opacity(0.52))
          .lineLimit(1)
      }
    } chart: {
      PulseSparkline(
        series: [
          PulseSparkSeries(values: pulse.diskWriteHistory.values, stroke: P5.warn, fill: P5.warn.opacity(0.14), lineWidth: 1.5),
        ],
        capacity: pulse.diskWriteHistory.capacity,
        minPeak: 512 * 1024
      )
    } foot: {
      HStack(spacing: 8) {
        PulseFootItem(symbol: "arrow.down.doc", text: readText)
        PulseFootItem(symbol: "arrow.up.doc", text: writeText)
      }
    }
  }
}

private struct PulseNetworkCard: View {
  let pulse: SystemPulseStore
  @Environment(AppStore.self) private var store

  private static let netUpColor = Color(red: 1.0, green: 0.278, blue: 0.341)

  var body: some View {
    let live = pulse.live
    let selectedIf = pulse.networkInterface.flatMap { $0.isEmpty ? nil : $0 }
    let rxRate = PulseFormat.rate(live?.netRxBps)
    let txRate = PulseFormat.rate(live?.netTxBps)
    let uploadWarn = store.preferences.isPulseUploadAlertEnabled
      && selectedIf != nil
      && (live?.netTxBps ?? 0) >= store.preferences.effectivePulseUploadThresholdBps
    let rxText = rxRate == "--" ? "↓ --" : "↓ \(rxRate)/s"
    let txText = txRate == "--" ? "↑ --" : "↑ \(txRate)/s"

    let footText: String
    let isMissing: Bool
    if let selectedIf {
      if pulse.networkInterfaceMissing {
        footText = "\(selectedIf) · 网卡未连接"
        isMissing = true
      } else {
        footText = "\(selectedIf) · 只采所选网卡"
        isMissing = false
      }
    } else {
      footText = "未选择网卡 · 在 刘海与通知 → 机能监控 中选择"
      isMissing = false
    }

    return PulseStatCard(symbol: "network", title: "网络") {
      PulseCardBadge(text: selectedIf ?? "未选")
    } value: {
      VStack(alignment: .leading, spacing: 1) {
        Text(rxText)
          .font(P5.numeral(13.5))
          .foregroundStyle(rxRate == "--" ? Color.white.opacity(0.45) : .white)
          .lineLimit(1)
          .minimumScaleFactor(0.8)
        Text(txText)
          .font(P5.numeral(11.5))
          .foregroundStyle(txRate == "--" ? Self.netUpColor.opacity(0.55) : (uploadWarn ? P5.warn : Self.netUpColor))
          .lineLimit(1)
          .minimumScaleFactor(0.8)
      }
    } chart: {
      PulseSparkline(
        series: [
          PulseSparkSeries(values: pulse.netRxHistory.values, stroke: .white, fill: Color.white.opacity(0.10), lineWidth: 1.5),
          PulseSparkSeries(values: pulse.netTxHistory.values, stroke: P5.red, fill: nil, lineWidth: 1.3),
        ],
        capacity: pulse.netRxHistory.capacity,
        minPeak: 256 * 1024
      )
    } foot: {
      PulseFootItem(
        symbol: "wifi",
        text: footText,
        color: isMissing ? P5.warn : Color.white.opacity(0.62),
        truncate: true
      )
    }
  }
}

private struct PulseFootItem: View {
  let symbol: String
  let text: String
  var color: Color = Color.white.opacity(0.62)
  var truncate: Bool = false

  var body: some View {
    HStack(spacing: 2.5) {
      Image(systemName: symbol)
        .font(.system(size: 8.5, weight: .bold))
      Text(text)
        .font(.system(size: 9.6, weight: .bold).monospacedDigit())
        .lineLimit(1)
        .truncationMode(truncate ? .tail : .middle)
    }
    .foregroundStyle(color)
    .if(!truncate) { $0.fixedSize(horizontal: true, vertical: false) }
  }
}

private extension View {
  @ViewBuilder
  func `if`<Transformed: View>(_ condition: Bool, transform: (Self) -> Transformed) -> some View {
    if condition {
      transform(self)
    } else {
      self
    }
  }
}

// MARK: - 22pt 迷你历史曲线

private struct PulseSparkSeries {
  let values: [Double]
  let stroke: Color
  let fill: Color?
  let lineWidth: CGFloat
}

private struct PulseSparkline: View {
  let series: [PulseSparkSeries]
  let capacity: Int
  let minPeak: Double

  var body: some View {
    Canvas { context, size in
      let w = size.width
      let h = size.height
      guard w > 1, h > 4 else { return }

      var baseline = Path()
      baseline.move(to: CGPoint(x: 0, y: h - 0.5))
      baseline.addLine(to: CGPoint(x: w, y: h - 0.5))
      context.stroke(baseline, with: .color(Color.white.opacity(0.08)), lineWidth: 1)

      var peak = max(1e-6, minPeak)
      for s in series {
        for v in s.values where v.isFinite && v > peak {
          peak = v
        }
      }

      let slots = max(2, capacity)
      let step = w / CGFloat(slots - 1)

      for s in series {
        let count = s.values.count
        guard count > 0 else { continue }

        let startX = w - CGFloat(count - 1) * step
        var points: [CGPoint] = []
        points.reserveCapacity(count)

        for (idx, raw) in s.values.enumerated() {
          let clamped = raw.isFinite ? min(1.0, max(0.0, raw / peak)) : 0.0
          let x = startX + CGFloat(idx) * step
          let y = (h - 2.0) - CGFloat(clamped) * (h - 4.0)
          points.append(CGPoint(x: x, y: y))
        }

        if points.count == 1 {
          let pt = points[0]
          var tick = Path()
          tick.move(to: CGPoint(x: max(0, pt.x - 2), y: pt.y))
          tick.addLine(to: pt)
          context.stroke(
            tick,
            with: .color(s.stroke),
            style: StrokeStyle(lineWidth: s.lineWidth, lineCap: .round, lineJoin: .round)
          )
          continue
        }

        var linePath = Path()
        linePath.move(to: points[0])
        for pt in points.dropFirst() {
          linePath.addLine(to: pt)
        }

        if let fillColor = s.fill {
          var fillPath = linePath
          fillPath.addLine(to: CGPoint(x: points[points.count - 1].x, y: h))
          fillPath.addLine(to: CGPoint(x: points[0].x, y: h))
          fillPath.closeSubpath()
          context.fill(fillPath, with: .color(fillColor))
        }

        context.stroke(
          linePath,
          with: .color(s.stroke),
          style: StrokeStyle(lineWidth: s.lineWidth, lineCap: .round, lineJoin: .round)
        )
      }
    }
    .frame(height: 22)
  }
}

// MARK: - 3. Top 榜卡片（固定 5 行 + 恒定高度系统进程行）

private enum PulseTopTab: CaseIterable {
  case cpu
  case memory
  case disk

  var symbol: String {
    switch self {
    case .cpu: return "cpu"
    case .memory: return "memorychip"
    case .disk: return "internaldrive"
    }
  }

  var title: String {
    switch self {
    case .cpu: return "CPU"
    case .memory: return "内存"
    case .disk: return "磁盘"
    }
  }

  var scopeNote: String {
    switch self {
    case .cpu: return "占整机"
    case .memory: return "物理足迹"
    case .disk: return "读写速率"
    }
  }
}

private struct PulseTopCard: View {
  let pulse: SystemPulseStore
  @State private var tab: PulseTopTab = .cpu

  var body: some View {
    let top = pulse.top

    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 6) {
        HStack(spacing: 4) {
          ForEach(PulseTopTab.allCases, id: \.self) { item in
            PulseTopTabButton(
              symbol: item.symbol,
              title: item.title,
              selected: tab == item
            ) {
              tab = item
            }
          }
        }
        Spacer(minLength: 4)
        Text(tab.scopeNote)
          .font(.system(size: 9.5, weight: .bold))
          .foregroundStyle(Color.white.opacity(0.45))
          .lineLimit(1)
      }
      .padding(.bottom, 7)

      rowsSection(top: top)

      let invisibleCPU = (tab == .cpu) ? top?.invisibleCPUPercent : nil
      HStack(spacing: 5) {
        Image(systemName: "lock.shield")
          .font(.system(size: 9.5, weight: .semibold))
        Text(invisibleCPU.map { "系统进程 ≈ \(PulseFormat.percent($0))（权限受限）" } ?? "系统进程 ≈ 0%（权限受限）")
          .font(.system(size: 10, weight: .semibold).monospacedDigit())
          .lineLimit(1)
        Spacer(minLength: 0)
      }
      .foregroundStyle(Color.white.opacity(0.52))
      .frame(height: 14)
      .padding(.top, 6)
      .opacity(invisibleCPU == nil ? 0 : 1)
      .accessibilityHidden(invisibleCPU == nil)
    }
    .padding(.horizontal, 10)
    .padding(.top, 8)
    .padding(.bottom, 9)
    .background(Color(white: 0.08), in: P5CardShape(inset: 6))
    .overlay(
      P5CardShape(inset: 6)
        .stroke(Color.white.opacity(0.12), lineWidth: 1)
    )
  }

  @ViewBuilder
  private func rowsSection(top: PulseTop?) -> some View {
    let items: [PulseAppStat] = switch tab {
    case .cpu: top?.cpu ?? []
    case .memory: top?.memory ?? []
    case .disk: top?.disk ?? []
    }

    let emptyFirstLabel: String = {
      if top == nil { return "测量中…" }
      switch tab {
      case .cpu:
        return "测量中…"
      case .memory:
        return "暂无数据"
      case .disk:
        return (top?.cpu.isEmpty ?? true) ? "测量中…" : "暂无读写"
      }
    }()

    let maxMetric: Double = switch tab {
    case .cpu:
      max(1.0, items.compactMap(\.cpuPercent).max() ?? 1.0)
    case .memory:
      max(1.0, Double(items.map(\.footprintBytes).max() ?? 1))
    case .disk:
      max(1.0, items.map { ($0.readBps ?? 0) + ($0.writeBps ?? 0) }.max() ?? 1.0)
    }

    VStack(spacing: 4.5) {
      ForEach(0..<5, id: \.self) { index in
        if index < items.count {
          let item = items[index]
          let fraction: Double = switch tab {
          case .cpu:
            min(1.0, max(0.06, (item.cpuPercent ?? 0) / maxMetric))
          case .memory:
            min(1.0, max(0.08, Double(item.footprintBytes) / maxMetric))
          case .disk:
            min(1.0, max(0.08, ((item.readBps ?? 0) + (item.writeBps ?? 0)) / maxMetric))
          }
          PulseTopPopulatedRow(
            rank: index + 1,
            item: item,
            tab: tab,
            fraction: fraction
          )
        } else {
          PulseTopPlaceholderRow(
            rank: index + 1,
            label: index == 0 ? emptyFirstLabel : "—"
          )
        }
      }
    }
  }
}

private struct PulseTopTabButton: View {
  let symbol: String
  let title: String
  let selected: Bool
  let action: () -> Void
  @State private var hovering = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: 4) {
        Image(systemName: symbol)
          .font(.system(size: 8.5, weight: .bold))
        Text(title)
          .font(P5.heavy(10))
          .lineLimit(1)
      }
      .foregroundStyle(selected ? Color.black : (hovering ? Color.white : Color.white.opacity(0.72)))
      .padding(.horizontal, 8)
      .frame(height: 21)
      .background(
        selected ? Color.white : (hovering ? Color.white.opacity(0.18) : Color.white.opacity(0.09)),
        in: P5Slant(slant: 0.08)
      )
    }
    .buttonStyle(.plain)
    .fixedSize()
    .onHover { hovering = $0 }
  }
}

private struct PulseTopPopulatedRow: View {
  let rank: Int
  let item: PulseAppStat
  let tab: PulseTopTab
  let fraction: Double

  var body: some View {
    let isFirst = rank == 1

    HStack(spacing: 6) {
      Text("\(rank)")
        .font(P5.numeral(9.5))
        .foregroundStyle(isFirst ? .white : Color.white.opacity(0.78))
        .frame(width: 17, height: 15)
        .background(isFirst ? P5.red : Color.white.opacity(0.13), in: P5Slant(slant: 0.14))
        .fixedSize()

      PulseAppIconView(bundlePath: item.bundlePath, kind: item.kind)

      Text(item.displayName)
        .font(.system(size: 11, weight: .bold))
        .foregroundStyle(.white)
        .lineLimit(1)
        .truncationMode(.middle)

      if item.processCount > 1 {
        Text("×\(item.processCount)")
          .font(.system(size: 9.2, weight: .bold).monospacedDigit())
          .foregroundStyle(Color.white.opacity(0.65))
          .padding(.horizontal, 4.5)
          .padding(.vertical, 1)
          .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 3))
          .fixedSize()
      }

      Spacer(minLength: 4)

      valueColumn
    }
    .padding(.horizontal, 8)
    .frame(height: 26)
    .background {
      GeometryReader { proxy in
        ZStack(alignment: .leading) {
          Color.black.opacity(0.54)
          (isFirst ? P5.red.opacity(0.22) : Color.white.opacity(0.09))
            .frame(width: proxy.size.width * min(1.0, max(0.0, fraction)))
        }
      }
    }
    .clipShape(P5Slant(slant: 0.02))
    .overlay(
      P5Slant(slant: 0.02)
        .stroke(Color.white.opacity(0.09), lineWidth: 1)
    )
  }

  @ViewBuilder
  private var valueColumn: some View {
    switch tab {
    case .cpu:
      let text = item.cpuPercent.map { String(format: "%.1f%%", max(0, $0)) } ?? "--%"
      Text(text)
        .font(P5.mono(10.8, weight: .black))
        .foregroundStyle(.white)
        .lineLimit(1)
        .minimumScaleFactor(0.85)
        .frame(width: 46, alignment: .trailing)

    case .memory:
      Text(PulseFormat.bytes(item.footprintBytes))
        .font(P5.mono(10.8, weight: .black))
        .foregroundStyle(.white)
        .lineLimit(1)
        .minimumScaleFactor(0.85)
        .frame(width: 48, alignment: .trailing)

    case .disk:
      let readRate = PulseFormat.rate(item.readBps)
      let writeRate = PulseFormat.rate(item.writeBps)
      let readText = readRate == "--" ? "--" : "读 \(readRate)/s"
      let writeText = writeRate == "--" ? "--" : "写 \(writeRate)/s"

      HStack(alignment: .firstTextBaseline, spacing: 5) {
        Text(readText)
          .font(P5.mono(9.2, weight: .bold))
          .foregroundStyle(Color.white.opacity(0.52))
          .lineLimit(1)
          .minimumScaleFactor(0.85)
          .frame(width: 56, alignment: .trailing)

        Text(writeText)
          .font(P5.mono(10.8, weight: .black))
          .foregroundStyle(.white)
          .lineLimit(1)
          .minimumScaleFactor(0.85)
          .frame(width: 66, alignment: .trailing)
      }
    }
  }
}

private struct PulseTopPlaceholderRow: View {
  let rank: Int
  let label: String

  var body: some View {
    HStack(spacing: 6) {
      Text("\(rank)")
        .font(P5.numeral(9.5))
        .foregroundStyle(Color.white.opacity(0.55))
        .frame(width: 17, height: 15)
        .background(Color.white.opacity(0.10), in: P5Slant(slant: 0.14))
        .fixedSize()

      Text(label)
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(Color.white.opacity(0.32))
        .lineLimit(1)

      Spacer(minLength: 0)
    }
    .padding(.horizontal, 8)
    .frame(height: 26)
    .background(Color.white.opacity(0.025), in: P5Slant(slant: 0.02))
    .overlay(
      P5Slant(slant: 0.02)
        .stroke(Color.white.opacity(0.04), lineWidth: 1)
    )
  }
}

// MARK: - App 图标加载与缓存

@MainActor
enum PulseAppIconCache {
  private static var cache: [String: NSImage] = [:]

  static func icon(for bundlePath: String) -> NSImage {
    if let hit = cache[bundlePath] {
      return hit
    }
    if cache.count >= 64 {
      cache.removeAll(keepingCapacity: true)
    }
    let image = NSWorkspace.shared.icon(forFile: bundlePath)
    image.size = NSSize(width: 16, height: 16)
    cache[bundlePath] = image
    return image
  }
}

private struct PulseAppIconView: View {
  let bundlePath: String?
  let kind: PulseCoalitionKind

  var body: some View {
    if let bundlePath, !bundlePath.isEmpty {
      Image(nsImage: PulseAppIconCache.icon(for: bundlePath))
        .resizable()
        .interpolation(.high)
        .frame(width: 16, height: 16)
        .clipShape(RoundedRectangle(cornerRadius: 4))
    } else {
      let symbol: String = switch kind {
      case .xpc: "gearshape"
      case .java: "cup.and.saucer"
      case .app, .process: "terminal"
      }
      RoundedRectangle(cornerRadius: 4)
        .fill(Color.white.opacity(0.11))
        .frame(width: 16, height: 16)
        .overlay(
          RoundedRectangle(cornerRadius: 4)
            .stroke(Color.white.opacity(0.14), lineWidth: 0.8)
        )
        .overlay(
          Image(systemName: symbol)
            .font(.system(size: 8.5, weight: .bold))
            .foregroundStyle(Color.white.opacity(0.80))
        )
    }
  }
}
