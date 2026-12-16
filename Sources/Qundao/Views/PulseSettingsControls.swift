import QundaoCore
import SwiftUI

struct PulseSettingsControls: View {
  private enum UploadUnit: String, CaseIterable, Identifiable {
    case mbps = "MB/s"
    case kbps = "KB/s"
    var id: String { rawValue }
  }

  @Environment(AppStore.self) private var store
  @State private var interfaces: [PulseNetworkInterface] = []
  @State private var uploadDraft: String = ""
  @State private var uploadUnit: UploadUnit = .mbps
  @State private var isSyncingFromStore = false
  @FocusState private var uploadFieldFocused: Bool

  private static let intervalQuickPills: [(label: String, seconds: Int)] = [
    ("15秒", 15),
    ("30秒", 30),
    ("1分钟", 60),
    ("3分钟", 180),
    ("5分钟", 300),
    ("15分钟", 900),
    ("30分钟", 1800),
  ]

  private static let cpuQuickPresets: [Double] = [60, 70, 80, 90, 95]
  private static let memoryQuickPresets: [Double] = [75, 80, 85, 90, 95]
  private static let uploadQuickPresets: [(label: String, mbps: Double)] = [
    ("500K", 500.0 / 1024.0),
    ("1M", 1.0),
    ("5M", 5.0),
    ("10M", 10.0),
    ("20M", 20.0),
  ]

  private var selectedInterface: String? {
    guard let raw = store.preferences.pulseNetworkInterface?.trimmingCharacters(in: .whitespacesAndNewlines),
          !raw.isEmpty
    else {
      return nil
    }
    return raw
  }

  private var physicalInterfaces: [PulseNetworkInterface] {
    interfaces.filter { !$0.isVirtual }
  }

  private var virtualInterfaces: [PulseNetworkInterface] {
    interfaces.filter { $0.isVirtual }
  }

  private var isSelectedMissing: Bool {
    guard let selected = selectedInterface else { return false }
    return !interfaces.contains(where: { $0.id == selected })
  }

  var body: some View {
    let prefs = store.preferences
    let pulseStore = store.pulseAlertStore

    VStack(alignment: .leading, spacing: 14) {
      // 1. 顶栏：模块标题 + 实时巡检状态牌 + 快捷动作
      HStack(alignment: .center, spacing: 10) {
        P5SectionTitle("机能监控与后台巡检")

        HStack(spacing: 6) {
          Circle()
            .fill(
              !prefs.isPulseMonitorEnabled
                ? Color.secondary.opacity(0.45)
                : (pulseStore.isVerifyingSustainedLoad ? P5.warn : P5.ok)
            )
            .frame(width: 7, height: 7)
          Text(statusBadgeText(prefs: prefs, pulseStore: pulseStore))
            .font(.system(size: 11, weight: .semibold).monospacedDigit())
            .foregroundStyle(pulseStore.isVerifyingSustainedLoad ? P5.ink : P5.secondary)
            .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(pulseStore.isVerifyingSustainedLoad ? P5.warn.opacity(0.16) : P5.fieldPaper)
        .overlay(Rectangle().stroke(pulseStore.isVerifyingSustainedLoad ? P5.warn : P5.line, lineWidth: 1))

        Spacer(minLength: 4)

        Button(pulseStore.isChecking ? "检测中…" : "立即检测一次") {
          Task { await store.pulseAlertStore.checkOnce(manual: true) }
        }
        .buttonStyle(P5ButtonStyle(compact: true))
        .disabled(pulseStore.isChecking)

        Button("恢复默认") {
          resetThresholdsAndIntervalToDefaults()
        }
        .buttonStyle(P5ButtonStyle(kind: .quiet, compact: true))
      }

      // 2. 采样网卡与后台定时周期设置框
      P5SettingsGroup {
        P5SettingsControlRow(
          title: "监控网卡",
          subtitle: "仅采集所选网卡的收发字节（同步供刘海实时看板与上传异常巡检使用）；代理 TUN 会重复计数，建议选物理网卡。"
        ) {
          HStack(spacing: 6) {
            Picker(
              "监控网卡",
              selection: Binding<String?>(
                get: { selectedInterface },
                set: { value in store.update { $0.pulseNetworkInterface = value } }
              )
            ) {
              Text("不监控网速").tag(nil as String?)
              ForEach(physicalInterfaces) { item in
                Text(interfaceLabel(item)).tag(Optional(item.id))
              }
              if !virtualInterfaces.isEmpty {
                Section("虚拟 / 代理接口（不建议）") {
                  ForEach(virtualInterfaces) { item in
                    Text(interfaceLabel(item)).tag(Optional(item.id))
                  }
                }
              }
              if isSelectedMissing, let selected = selectedInterface {
                Text("\(selected)（未连接）").tag(Optional(selected))
              }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: 195)
            .accessibilityIdentifier("pulseNetworkInterfacePicker")

            Button {
              refreshInterfaces()
            } label: {
              Image(systemName: "arrow.clockwise")
                .font(.system(size: 11, weight: .bold))
            }
            .buttonStyle(P5ButtonStyle(compact: true))
            .help("刷新本机可用网卡列表")
          }
        }

        P5SettingsDivider()

        VStack(alignment: .leading, spacing: 10) {
          HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
              Text("启用后台定时机能检查")
                .font(.system(size: 12.5, weight: .bold))
                .foregroundStyle(P5.ink)
              Text("后台按设定周期采样；识别到高负载后自动持续观察 10 秒过滤瞬时波动，确认持续超标才推入「需要关注」与顶部刘海，并附上高占用应用排行。")
                .font(.system(size: 11))
                .foregroundStyle(P5.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Toggle(
              "",
              isOn: Binding(
                get: { prefs.isPulseMonitorEnabled },
                set: { enabled in store.update { $0.pulseMonitorEnabled = enabled } }
              )
            )
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .accessibilityLabel("启用后台定时机能检查")
            .accessibilityIdentifier("pulseMonitorEnabledToggle")
          }

          HStack(spacing: 8) {
            Text("巡检周期")
              .font(.system(size: 11.5, weight: .bold))
              .foregroundStyle(prefs.isPulseMonitorEnabled ? P5.ink : P5.secondary)
              .padding(.trailing, 2)

            HStack(spacing: 5) {
              ForEach(Self.intervalQuickPills, id: \.seconds) { item in
                let isSelected = prefs.effectivePulseMonitorIntervalSeconds == item.seconds
                PulseQuickPillButton(
                  title: item.label,
                  selected: isSelected,
                  disabled: !prefs.isPulseMonitorEnabled
                ) {
                  store.update { $0.pulseMonitorIntervalSeconds = item.seconds }
                }
              }
            }

            Spacer(minLength: 6)

            P5CompactNumberStepper(
              value: Binding(
                get: { Double(prefs.effectivePulseMonitorIntervalSeconds) },
                set: { val in
                  let clamped = PulseAlertConfiguration.clampIntervalSeconds(Int(val.rounded()))
                  store.update { $0.pulseMonitorIntervalSeconds = clamped }
                }
              ),
              range: Double(PulseAlertConfiguration.minIntervalSeconds)...Double(PulseAlertConfiguration.maxIntervalSeconds),
              step: 15,
              unit: "秒",
              fieldWidth: 48,
              disabled: !prefs.isPulseMonitorEnabled
            )
          }
          .opacity(prefs.isPulseMonitorEnabled ? 1.0 : 0.55)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
      }

      // 3. 三列等宽战术阈值设定卡（CPU / 内存 / 上传流量）
      PulseThresholdGrid {
        // 卡片 A：CPU 负载阈值
        PulseThresholdTile(
          symbol: "cpu",
          title: "CPU 负载阈值",
          isEnabled: Binding(
            get: { prefs.isPulseCPUAlertEnabled },
            set: { on in store.update { $0.pulseCPUAlertEnabled = on } }
          ),
          valueDisplay: "\(Int(prefs.effectivePulseCPUThresholdPercent.rounded()))%",
          footnote: "周期平均使用率达标时加入关注",
          isWarningFootnote: false
        ) {
          Slider(
            value: Binding(
              get: { prefs.effectivePulseCPUThresholdPercent },
              set: { val in
                let rounded = val.rounded()
                store.update { $0.pulseCPUThresholdPercent = PulseAlertConfiguration.clampCPUThresholdPercent(rounded) }
              }
            ),
            in: PulseAlertConfiguration.minCPUThresholdPercent...PulseAlertConfiguration.maxCPUThresholdPercent
          )
          .frame(height: 22)
          .accessibilityLabel("CPU 负载异常阈值")

          HStack(spacing: 5) {
            ForEach(Self.cpuQuickPresets, id: \.self) { pct in
              let isSelected = abs(prefs.effectivePulseCPUThresholdPercent - pct) < 0.5
              PulseQuickPillButton(
                title: "\(Int(pct))%",
                selected: isSelected,
                disabled: !prefs.isPulseCPUAlertEnabled,
                expandEqually: true
              ) {
                store.update {
                  $0.pulseCPUAlertEnabled = true
                  $0.pulseCPUThresholdPercent = pct
                }
              }
            }
          }
        }

        // 卡片 B：内存占用阈值
        PulseThresholdTile(
          symbol: "memorychip",
          title: "内存占用阈值",
          isEnabled: Binding(
            get: { prefs.isPulseMemoryAlertEnabled },
            set: { on in store.update { $0.pulseMemoryAlertEnabled = on } }
          ),
          valueDisplay: "\(Int(prefs.effectivePulseMemoryThresholdPercent.rounded()))%",
          footnote: "物理内存已用占比达标时加入关注",
          isWarningFootnote: false
        ) {
          Slider(
            value: Binding(
              get: { prefs.effectivePulseMemoryThresholdPercent },
              set: { val in
                let rounded = val.rounded()
                store.update { $0.pulseMemoryThresholdPercent = PulseAlertConfiguration.clampMemoryThresholdPercent(rounded) }
              }
            ),
            in: PulseAlertConfiguration.minMemoryThresholdPercent...PulseAlertConfiguration.maxMemoryThresholdPercent
          )
          .frame(height: 22)
          .accessibilityLabel("内存占用异常阈值")

          HStack(spacing: 5) {
            ForEach(Self.memoryQuickPresets, id: \.self) { pct in
              let isSelected = abs(prefs.effectivePulseMemoryThresholdPercent - pct) < 0.5
              PulseQuickPillButton(
                title: "\(Int(pct))%",
                selected: isSelected,
                disabled: !prefs.isPulseMemoryAlertEnabled,
                expandEqually: true
              ) {
                store.update {
                  $0.pulseMemoryAlertEnabled = true
                  $0.pulseMemoryThresholdPercent = pct
                }
              }
            }
          }
        }

        // 卡片 C：上传流量阈值
        let missingNicWarning = prefs.isPulseUploadAlertEnabled && selectedInterface == nil
        PulseThresholdTile(
          symbol: "arrow.up.circle.fill",
          title: "上传流量阈值",
          isEnabled: Binding(
            get: { prefs.isPulseUploadAlertEnabled },
            set: { on in store.update { $0.pulseUploadAlertEnabled = on } }
          ),
          valueDisplay: formattedUploadHeadline(mbps: prefs.effectivePulseUploadThresholdMBps),
          footnote: missingNicWarning
            ? "请先在上方「监控网卡」选择物理网卡"
            : (selectedInterface.map { "网卡 \($0) 上行速率达标时加入关注" } ?? "所选网卡上行速率达标时加入关注"),
          isWarningFootnote: missingNicWarning
        ) {
          HStack(spacing: 6) {
            TextField("5.0", text: $uploadDraft)
              .textFieldStyle(.plain)
              .font(.system(size: 12, weight: .bold).monospacedDigit())
              .focused($uploadFieldFocused)
              .padding(.horizontal, 8)
              .frame(height: 22)
              .background(Color.white)
              .overlay(
                Rectangle().stroke(
                  uploadFieldFocused ? P5.red : P5.ink.opacity(0.28),
                  lineWidth: uploadFieldFocused ? 1.6 : 1
                )
              )
              .onSubmit { commitUploadDraft(clampAndSync: true) }
              .onChange(of: uploadDraft) { _, newValue in
                guard !isSyncingFromStore else { return }
                liveUpdateUploadIfValid(newValue)
              }
              .onChange(of: uploadFieldFocused) { _, focused in
                if !focused { commitUploadDraft(clampAndSync: true) }
              }

            HStack(spacing: 0) {
              ForEach(UploadUnit.allCases) { unit in
                let active = uploadUnit == unit
                Button {
                  uploadFieldFocused = false
                  uploadUnit = unit
                  syncUploadDraftFromStore()
                } label: {
                  Text(unit.rawValue)
                    .font(.system(size: 10, weight: active ? .black : .semibold))
                    .foregroundStyle(active ? Color.white : P5.ink)
                    .padding(.horizontal, 7)
                    .frame(height: 22)
                    .background(active ? P5.ink : Color.white)
                }
                .buttonStyle(.plain)
              }
            }
            .overlay(Rectangle().stroke(P5.ink, lineWidth: 1))
          }
          .frame(height: 22)

          HStack(spacing: 5) {
            ForEach(Self.uploadQuickPresets, id: \.label) { item in
              let isSelected = abs(prefs.effectivePulseUploadThresholdMBps - item.mbps) < 0.02
              PulseQuickPillButton(
                title: item.label,
                selected: isSelected,
                disabled: !prefs.isPulseUploadAlertEnabled,
                expandEqually: true
              ) {
                uploadFieldFocused = false
                uploadUnit = item.mbps < 1.0 ? .kbps : .mbps
                store.update {
                  $0.pulseUploadAlertEnabled = true
                  $0.pulseUploadThresholdMBps = item.mbps
                }
                syncDraftsFromStore()
              }
            }
          }
        }
      }
    }
    .onAppear {
      refreshInterfaces()
      if store.preferences.effectivePulseUploadThresholdMBps < 1.0 {
        uploadUnit = .kbps
      }
      syncDraftsFromStore()
    }
    .onChange(of: store.preferencesRevision) { _, _ in
      if !uploadFieldFocused {
        syncDraftsFromStore()
      }
    }
  }

  // MARK: - 格式化与实时草稿同步

  private func statusBadgeText(prefs: Preferences, pulseStore: PulseAlertStore) -> String {
    if !prefs.isPulseMonitorEnabled {
      return "后台巡检已暂停（刘海展开实时看板仍可用）"
    }
    if pulseStore.isVerifyingSustainedLoad {
      return pulseStore.lastCheckSummary
    }
    let cadence = formatIntervalLabel(prefs.effectivePulseMonitorIntervalSeconds)
    if let lastAt = pulseStore.lastCheckAt {
      let timeStr = lastAt.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
      return "每 \(cadence) · \(timeStr) \(pulseStore.lastCheckSummary)"
    }
    return "运行中 · 每 \(cadence) 自动巡检（高负载 10 秒确认）"
  }

  private func formattedUploadHeadline(mbps: Double) -> String {
    if mbps < 1.0 {
      let kbps = (mbps * 1024.0).rounded()
      return "\(Int(kbps)) KB/s"
    }
    if abs(mbps.rounded() - mbps) < 0.05 {
      return "\(Int(mbps.rounded())) MB/s"
    }
    return String(format: "%.1f MB/s", mbps)
  }

  private func formatIntervalLabel(_ seconds: Int) -> String {
    if seconds % 60 == 0 && seconds >= 60 {
      return "\(seconds / 60) 分钟"
    }
    return "\(seconds) 秒"
  }

  private func syncDraftsFromStore() {
    isSyncingFromStore = true
    defer { isSyncingFromStore = false }
    syncUploadDraftFromStore()
  }

  private func syncUploadDraftFromStore() {
    let wasSyncing = isSyncingFromStore
    isSyncingFromStore = true
    defer { isSyncingFromStore = wasSyncing }
    let mbps = store.preferences.effectivePulseUploadThresholdMBps
    switch uploadUnit {
    case .mbps:
      uploadDraft = formatNumberDraft(mbps)
    case .kbps:
      uploadDraft = formatNumberDraft(mbps * 1024.0)
    }
  }

  private func formatNumberDraft(_ val: Double) -> String {
    if abs(val.rounded() - val) < 0.01 {
      return "\(Int(val.rounded()))"
    }
    return String(format: "%.1f", val)
  }

  private func liveUpdateUploadIfValid(_ raw: String) {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let parsed = Double(trimmed), parsed.isFinite, parsed > 0 else { return }
    let mbps = (uploadUnit == .kbps) ? (parsed / 1024.0) : parsed
    guard (PulseAlertConfiguration.minUploadThresholdMBps...PulseAlertConfiguration.maxUploadThresholdMBps).contains(mbps),
          abs(mbps - store.preferences.effectivePulseUploadThresholdMBps) > 0.0001
    else {
      return
    }
    store.update { $0.pulseUploadThresholdMBps = mbps }
  }

  private func commitUploadDraft(clampAndSync: Bool) {
    let trimmed = uploadDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    if let parsed = Double(trimmed), parsed.isFinite, parsed > 0 {
      let mbps = (uploadUnit == .kbps) ? (parsed / 1024.0) : parsed
      let clamped = PulseAlertConfiguration.clampUploadThresholdMBps(mbps)
      store.update { $0.pulseUploadThresholdMBps = clamped }
    }
    if clampAndSync {
      syncDraftsFromStore()
    }
  }

  private func resetThresholdsAndIntervalToDefaults() {
    uploadFieldFocused = false
    uploadUnit = .mbps
    store.update {
      $0.pulseMonitorEnabled = true
      $0.pulseMonitorIntervalSeconds = PulseAlertConfiguration.defaultIntervalSeconds
      $0.pulseCPUAlertEnabled = true
      $0.pulseCPUThresholdPercent = PulseAlertConfiguration.defaultCPUThresholdPercent
      $0.pulseMemoryAlertEnabled = true
      $0.pulseMemoryThresholdPercent = PulseAlertConfiguration.defaultMemoryThresholdPercent
      $0.pulseUploadAlertEnabled = true
      $0.pulseUploadThresholdMBps = PulseAlertConfiguration.defaultUploadThresholdMBps
    }
    syncDraftsFromStore()
  }

  private func interfaceLabel(_ item: PulseNetworkInterface) -> String {
    item.displayName == item.id ? item.id : "\(item.displayName)（\(item.id)）"
  }

  private func refreshInterfaces() {
    interfaces = PulseNetworkInterfaces.available()
  }
}

// MARK: - 三列自适应等宽阈值网格与战术卡片组件

private struct PulseThresholdGrid: Layout {
  var minimumColumnWidth: CGFloat = 225
  var spacing: CGFloat = 14

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width = max(minimumColumnWidth, proposal.width ?? 760)
    let count = max(1, subviews.count)
    let columns = width >= (minimumColumnWidth * CGFloat(count) + spacing * CGFloat(count - 1)) ? count : 1
    let colWidth = columns == 1 ? width : (width - spacing * CGFloat(columns - 1)) / CGFloat(columns)

    if columns == 1 {
      let totalHeight = subviews.reduce(CGFloat(0)) { acc, view in
        acc + view.sizeThatFits(ProposedViewSize(width: colWidth, height: nil)).height
      } + spacing * CGFloat(max(0, subviews.count - 1))
      return CGSize(width: width, height: totalHeight)
    } else {
      let maxHeight = subviews.map {
        $0.sizeThatFits(ProposedViewSize(width: colWidth, height: nil)).height
      }.max() ?? 0
      return CGSize(width: width, height: maxHeight)
    }
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    guard !subviews.isEmpty else { return }
    let count = subviews.count
    let columns = bounds.width >= (minimumColumnWidth * CGFloat(count) + spacing * CGFloat(count - 1)) ? count : 1
    let colWidth = columns == 1 ? bounds.width : (bounds.width - spacing * CGFloat(columns - 1)) / CGFloat(columns)

    if columns == 1 {
      var y = bounds.minY
      for view in subviews {
        let h = view.sizeThatFits(ProposedViewSize(width: colWidth, height: nil)).height
        view.place(at: CGPoint(x: bounds.minX, y: y), proposal: ProposedViewSize(width: colWidth, height: h))
        y += h + spacing
      }
    } else {
      let maxHeight = subviews.map {
        $0.sizeThatFits(ProposedViewSize(width: colWidth, height: nil)).height
      }.max() ?? 0
      for (index, view) in subviews.enumerated() {
        let x = bounds.minX + CGFloat(index) * (colWidth + spacing)
        view.place(at: CGPoint(x: x, y: bounds.minY), proposal: ProposedViewSize(width: colWidth, height: maxHeight))
      }
    }
  }
}

private struct PulseThresholdTile<Controls: View>: View {
  let symbol: String
  let title: String
  @Binding var isEnabled: Bool
  let valueDisplay: String
  let footnote: String
  let isWarningFootnote: Bool
  @ViewBuilder var controls: Controls

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 6) {
        Image(systemName: symbol)
          .font(.system(size: 12, weight: .bold))
          .foregroundStyle(isEnabled ? P5.red : P5.secondary)
        Text(title)
          .font(.system(size: 12.5, weight: .heavy))
          .foregroundStyle(P5.ink)
          .lineLimit(1)
        Spacer(minLength: 4)
        Toggle("", isOn: $isEnabled)
          .labelsHidden()
          .toggleStyle(.switch)
          .controlSize(.small)
          .accessibilityLabel("启用\(title)")
      }

      Text(valueDisplay)
        .font(P5.numeral(25))
        .foregroundStyle(isEnabled ? P5.ink : P5.secondary.opacity(0.6))
        .lineLimit(1)
        .minimumScaleFactor(0.8)

      VStack(alignment: .leading, spacing: 8) {
        controls
      }
      .disabled(!isEnabled)
      .opacity(isEnabled ? 1.0 : 0.45)

      Spacer(minLength: 0)

      HStack(spacing: 4) {
        if isWarningFootnote {
          Image(systemName: "exclamationmark.triangle.fill")
            .font(.system(size: 10))
            .foregroundStyle(P5.red)
        }
        Text(footnote)
          .font(.system(size: 10.5, weight: isWarningFootnote ? .semibold : .regular))
          .foregroundStyle(isWarningFootnote ? P5.red : P5.secondary)
          .lineLimit(1)
      }
    }
    .padding(14)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .background(isEnabled ? Color.white : P5.fieldPaper)
    .overlay(alignment: .topLeading) {
      if isEnabled {
        Rectangle()
          .fill(P5.red)
          .frame(width: 28, height: 3)
      }
    }
    .overlay(
      Rectangle().stroke(isEnabled ? P5.ink : P5.line, lineWidth: isEnabled ? 1.2 : 1)
    )
    .background {
      if isEnabled {
        P5.ink.opacity(0.12).offset(x: 3, y: 3)
      }
    }
  }
}

private struct PulseQuickPillButton: View {
  let title: String
  let selected: Bool
  var disabled: Bool = false
  var expandEqually: Bool = false
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      Text(title)
        .font(.system(size: 10.5, weight: selected ? .black : .semibold).monospacedDigit())
        .lineLimit(1)
        .padding(.horizontal, expandEqually ? 4 : 8)
        .padding(.vertical, 4)
        .frame(maxWidth: expandEqually ? .infinity : nil)
        .foregroundStyle(selected ? Color.white : P5.ink)
        .background {
          if selected {
            ZStack {
              P5Slant(slant: 0.05).fill(P5.red).offset(x: 1.5, y: 1.5)
              P5Slant(slant: 0.05).fill(P5.ink)
            }
          } else {
            P5Slant(slant: 0.05).fill(P5.fieldPaper)
          }
        }
        .overlay(
          P5Slant(slant: 0.05).stroke(selected ? P5.ink : P5.ink.opacity(0.24), lineWidth: 1)
        )
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(disabled)
  }
}
