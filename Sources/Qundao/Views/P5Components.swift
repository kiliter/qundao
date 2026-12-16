import AppKit
import QundaoCore
import SwiftUI

/// 主窗口的纸片控件。正文保持正向，倾斜只用于标题、标签和选中态。
struct P5ButtonStyle: ButtonStyle {
  enum Kind { case primary, secondary, quiet }
  var kind: Kind = .secondary
  var compact = false
  @Environment(\.isEnabled) private var enabled
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.system(size: compact ? 11 : 12, weight: .semibold))
      .lineLimit(1).padding(.horizontal, compact ? 9 : 13).padding(.vertical, compact ? 6 : 8)
      .foregroundStyle(kind == .primary ? Color.white : P5.ink)
      .background {
        if kind != .quiet {
          P5Slant(slant: 0.035).fill(kind == .primary ? P5.ink : .white)
            .shadow(color: kind == .primary ? P5.red : .clear, radius: 0, x: 3, y: 3)
          P5Slant(slant: 0.035).stroke(P5.ink, lineWidth: 1.2)
        }
      }
      .contentShape(Rectangle())
      .opacity(enabled ? (configuration.isPressed ? 0.72 : 1) : 0.4)
      .offset(y: configuration.isPressed && !reduceMotion ? 1 : 0)
  }
}

struct P5TextFieldStyle: TextFieldStyle {
  func _body(configuration: TextField<Self._Label>) -> some View {
    P5FieldSurface { configuration.textFieldStyle(.plain) }
  }
}

private struct P5FieldSurface<Content: View>: View {
  @ViewBuilder var content: Content
  @FocusState private var focused: Bool
  var body: some View {
    content.focused($focused).padding(.horizontal, 10).padding(.vertical, 9)
      .background(.white)
      .overlay(Rectangle().stroke(focused ? P5.red : P5.ink.opacity(0.3), lineWidth: focused ? 2 : 1))
  }
}

/// 带聚焦红框的多行文本编辑器，视觉与 `P5TextFieldStyle` 一致。
struct P5TextEditor: View {
  @Binding var text: String
  var height: CGFloat = 180
  var font: Font = .system(size: 12)
  @FocusState private var focused: Bool

  var body: some View {
    TextEditor(text: $text)
      .font(font)
      .scrollContentBackground(.hidden)
      .focused($focused)
      .padding(8)
      .frame(height: height)
      .background(.white)
      .overlay(Rectangle().stroke(focused ? P5.red : P5.ink.opacity(0.3), lineWidth: focused ? 2 : 1))
  }
}

struct P5PaperCard<Content: View>: View {
  @ViewBuilder var content: Content
  var body: some View {
    VStack(alignment: .leading, spacing: 16) { content }
      .frame(maxWidth: .infinity, alignment: .leading).padding(20)
      .background(.white)
      .overlay(Rectangle().stroke(P5.ink, lineWidth: 1.2))
      .background(P5.ink.offset(x: 4, y: 4))
      .padding(.trailing, 4).padding(.bottom, 4)
  }
}

/// 带左上角斜贴黑胶带与红/黑错位硬阴影的阅读纸卡容器。
struct P5TapedPaperCard<Content: View>: View {
  var shadowColor: Color = P5.red
  var compact = false
  @ViewBuilder var content: Content

  var body: some View {
    VStack(alignment: .leading, spacing: compact ? 9 : 14) { content }
      .padding(compact ? 12 : 22)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(.white)
      .overlay(Rectangle().stroke(P5.ink, lineWidth: 1.4))
      .background(shadowColor.offset(x: 5, y: 5))
      .overlay(alignment: .topLeading) {
        Rectangle().fill(P5.ink).frame(width: 36, height: 7).rotationEffect(.degrees(-4))
          .offset(x: 22, y: -3).accessibilityHidden(true)
      }
      .padding(.trailing, 5).padding(.top, 4).padding(.bottom, 5)
  }
}

struct P5SectionTitle: View {
  let text: String
  init(_ text: String) { self.text = text }
  var body: some View {
    Text(text).font(P5.heavy(13.5)).foregroundStyle(.white)
      .padding(.horizontal, 10).padding(.vertical, 5.5)
      .background(P5.ink, in: P5Slant(slant: 0.04))
      .accessibilityAddTraits(.isHeader)
  }
}

/// 偏好设置分组底框：浅暖纸色底 + 1pt 细线描边，将同组设置行整齐收纳。
struct P5SettingsGroup<Content: View>: View {
  @ViewBuilder var content: Content

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      content
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(P5.fieldPaper)
    .overlay(Rectangle().stroke(P5.line, lineWidth: 1))
  }
}

/// 组内细分割线（带左侧内缩，保持阅读节奏清晰）。
struct P5SettingsDivider: View {
  var inset: CGFloat = 14
  var body: some View {
    Rectangle()
      .fill(P5.line)
      .frame(height: 1)
      .padding(.horizontal, inset)
  }
}

/// 标准左右对齐开关行：左侧标题与说明，右侧固定对齐 Switch 开关。
struct P5SettingsToggleRow: View {
  let title: String
  var subtitle: String? = nil
  @Binding var isOn: Bool
  var disabled: Bool = false

  var body: some View {
    HStack(alignment: .center, spacing: 14) {
      VStack(alignment: .leading, spacing: 3) {
        Text(title)
          .font(.system(size: 12.5, weight: .bold))
          .foregroundStyle(disabled ? P5.secondary : P5.ink)
        if let subtitle, !subtitle.isEmpty {
          Text(subtitle)
            .font(.system(size: 11))
            .foregroundStyle(P5.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      Spacer(minLength: 8)
      Toggle("", isOn: $isOn)
        .labelsHidden()
        .toggleStyle(.switch)
        .controlSize(.small)
        .disabled(disabled)
        .accessibilityLabel(title)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10.5)
  }
}

/// 标准左右对齐自定义控件行：左侧标题与说明，右侧放置紧凑选择器或按钮。
struct P5SettingsControlRow<Accessory: View>: View {
  let title: String
  var subtitle: String? = nil
  @ViewBuilder var accessory: Accessory

  var body: some View {
    HStack(alignment: .center, spacing: 14) {
      VStack(alignment: .leading, spacing: 3) {
        Text(title)
          .font(.system(size: 12.5, weight: .bold))
          .foregroundStyle(P5.ink)
        if let subtitle, !subtitle.isEmpty {
          Text(subtitle)
            .font(.system(size: 11))
            .foregroundStyle(P5.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      Spacer(minLength: 8)
      accessory
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10.5)
  }
}

struct P5Badge: View {
  let text: String
  var color: Color = P5.red
  var body: some View {
    Text(text).font(.system(size: 10, weight: .bold)).lineLimit(1)
      .foregroundStyle(.white).padding(.horizontal, 7).padding(.vertical, 4)
      .background(color, in: P5Slant(slant: 0.035))
  }
}

/// P5 顶部黄黑警戒横幅（用于主窗口全局错误提示或探活告警条）。
struct P5HazardBanner<Actions: View>: View {
  let tag: String
  let message: String
  @ViewBuilder var actions: Actions

  var body: some View {
    VStack(spacing: 0) {
      P5HazardStripe(stripeWidth: 7, gapWidth: 7, background: P5.ink)
        .frame(height: 3.5)
      HStack(alignment: .center, spacing: 10) {
        HStack(spacing: 5) {
          P5AlertTriangle(size: 13)
          Text(tag)
            .font(.system(size: 10.5, weight: .black))
            .foregroundStyle(P5.ink)
            .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(P5.warn, in: P5Slant(slant: 0.06))
        .fixedSize()

        Text(message)
          .font(.caption.weight(.medium))
          .foregroundStyle(.white)
          .lineLimit(2)
          .help(message)

        Spacer(minLength: 6)
        actions
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 9)
      .background(P5.ink)
    }
  }
}

/// 连接与模型设置卡片内的上游异常提示框（统一 Alpha / Summary / Jev 三处告警样式）。
struct P5UpstreamIssueCallout: View {
  let issue: UpstreamIssue
  var recoveryHint: String? = nil
  var probeTitle: String? = nil
  var isProbing = false
  var isProbeDisabled = false
  var onProbe: (() -> Void)? = nil

  private var formattedHeading: String {
    "\(issue.shortStatus) · \(issue.occurredAt.formatted(date: .omitted, time: .shortened))"
  }

  private var passiveDescription: String {
    let time = issue.occurredAt.formatted(date: .omitted, time: .shortened)
    let reason = issue.reason.trimmingCharacters(in: .whitespacesAndNewlines)
    let detail = reason.isEmpty ? issue.shortStatus : "\(issue.shortStatus)（\(reason)）"
    let suffix = recoveryHint ?? "下次请求成功或重新保存后自动清除。"
    return "最近一次真实请求异常（\(time)）：\(detail)。\(suffix)"
  }

  var body: some View {
    HStack(alignment: .top, spacing: 10) {
      Image(systemName: "exclamationmark.triangle.fill")
        .foregroundStyle(.orange)
        .padding(.top, 1)

      if onProbe != nil {
        VStack(alignment: .leading, spacing: 3) {
          Text(formattedHeading)
            .font(.caption.weight(.semibold))
          if !issue.reason.isEmpty {
            Text(issue.reason)
              .font(.caption)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        Spacer(minLength: 8)
        if let onProbe, let probeTitle {
          Button(probeTitle, action: onProbe)
            .disabled(isProbing || isProbeDisabled)
        }
      } else {
        Text(passiveDescription)
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(10)
    .background(Color.orange.opacity(0.08))
    .overlay(Rectangle().stroke(Color.orange.opacity(0.4), lineWidth: 1))
  }
}

/// 表单保存或测试连接后的状态反馈文本（自动区分错误红字与常规说明灰字）。
struct P5StatusNotice: View {
  let text: String
  var isError = false

  var body: some View {
    if !text.isEmpty {
      Text(text)
        .font(.caption)
        .foregroundStyle(isError ? P5.red : Color.secondary)
        .textSelection(.enabled)
    }
  }
}

/// Base URL 实时端点预览与无效地址提示。
struct P5EndpointPreview: View {
  let endpoint: URL?
  var prefix = "请求地址："
  let invalidMessage: String

  var body: some View {
    if let endpoint {
      Text("\(prefix)\(endpoint.absoluteString)")
        .font(.caption.monospaced())
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
    } else {
      Text(invalidMessage)
        .font(.caption)
        .foregroundStyle(.orange)
    }
  }
}

/// 无刻度步进滑杆行：在写入时按 `step` 取整，规避 macOS 原生 `Slider(step:)` 绘制大量刻度导致切页掉帧。
struct P5SteppedSliderRow: View {
  let title: String
  @Binding var value: Double
  let range: ClosedRange<Double>
  var step: Double? = nil
  var labelWidth: CGFloat? = nil
  var valueWidth: CGFloat? = 55
  let formattedValue: (Double) -> String
  var onEditingChanged: (Bool) -> Void = { _ in }

  var body: some View {
    HStack(spacing: 12) {
      if let labelWidth {
        Text(title).frame(width: labelWidth, alignment: .leading)
      } else {
        Text(title)
      }
      Slider(
        value: Binding(
          get: { value },
          set: { newValue in
            if let step, step > 0 {
              value = (newValue / step).rounded() * step
            } else {
              value = newValue
            }
          }
        ),
        in: range,
        onEditingChanged: onEditingChanged
      )
      .accessibilityLabel(title)

      if let valueWidth {
        Text(formattedValue(value))
          .monospacedDigit()
          .foregroundStyle(.secondary)
          .frame(width: valueWidth, alignment: .trailing)
      } else {
        Text(formattedValue(value))
          .monospacedDigit()
          .foregroundStyle(.secondary)
      }
    }
  }
}

/// P5 斜切分段单选组（带红底错位硬阴影选中态）。
struct P5SegmentedOptionRow<Option: Identifiable & Equatable>: View {
  let options: [Option]
  let selected: Option
  let title: (Option) -> String
  let onSelect: (Option) -> Void

  var body: some View {
    HStack(spacing: 6) {
      ForEach(options) { option in
        let isSelected = selected == option
        Button {
          onSelect(option)
        } label: {
          Text(title(option))
            .font(.system(size: 11.5, weight: isSelected ? .heavy : .semibold))
            .lineLimit(1)
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity)
            .foregroundStyle(isSelected ? Color.white : P5.ink)
            .background {
              if isSelected {
                ZStack {
                  P5Slant(slant: 0.035).fill(P5.red).offset(x: 2.5, y: 2.5)
                  P5Slant(slant: 0.035).fill(P5.ink)
                }
              } else {
                P5Slant(slant: 0.035).fill(Color.white)
              }
            }
            .overlay(P5Slant(slant: 0.035).stroke(P5.ink, lineWidth: 1.2))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
      }
    }
  }
}

/// 可增删标签列表的纸片设置卡片（收敛「我的称呼」与「关注关键词与职责」）。
struct P5EditableTagCard: View {
  let title: String
  let description: String
  let placeholder: String
  let values: [String]
  let onAdd: (String) -> Void
  let onRemove: (String) -> Void
  @State private var draft = ""

  var body: some View {
    P5PaperCard {
      P5SectionTitle(title)
      Text(description).font(.caption).foregroundStyle(.secondary)
      if !values.isEmpty {
        TagFlowLayout(spacing: 8) {
          ForEach(values, id: \.self) { value in
            HStack(spacing: 7) {
              Text(value).lineLimit(1).help(value)
              Button {
                onRemove(value)
              } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
              }
              .buttonStyle(.plain)
              .accessibilityLabel("移除 \(value)")
            }
            .font(.callout)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(P5.mainPaper, in: P5Slant(slant: 0.03))
          }
        }
      }
      HStack {
        TextField(placeholder, text: $draft)
          .textFieldStyle(P5TextFieldStyle())
          .onSubmit { submit() }
        Button("添加") { submit() }
      }
    }
  }

  private func submit() {
    let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    if !values.contains(trimmed) {
      onAdd(trimmed)
    }
    draft = ""
  }
}

struct P5PageHeader<Actions: View>: View {
  let title: String
  let subtitle: String
  var count: Int? = nil
  @ViewBuilder var actions: Actions
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  var body: some View {
    HStack(spacing: 18) {
      VStack(alignment: .leading, spacing: 12) {
        HStack(spacing: 17) {
          P5Ransom(text: title, scale: 1.5)
          if let count {
            Text(verbatim: count < 10 ? "0\(count)" : "\(count)")
              .font(P5.numeral(count > 999 ? 18 : 24)).foregroundStyle(.white)
              .minimumScaleFactor(0.7).lineLimit(1).padding(10)
              .frame(width: 58, height: 58).background(P5Burst().fill(P5.ink))
              .contentTransition(.numericText())
              .animation(reduceMotion ? nil : P5.pop, value: count)
              .accessibilityLabel("\(count) 条待关注")
          }
        }.frame(height: 48, alignment: .leading)
        Text(subtitle).font(.system(size: 11)).foregroundStyle(P5.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }.layoutPriority(1)
      Spacer(minLength: 0)
      actions
    }.padding(.horizontal, 26).padding(.vertical, 17)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background {
        P5.paper
        GeometryReader { proxy in
          P5Slant(slant: 0.2).fill(P5.red.opacity(0.94))
            .frame(width: 105, height: 120).rotationEffect(.degrees(10))
            .offset(x: proxy.size.width - 57, y: -34)
        }.clipped().allowsHitTesting(false).accessibilityHidden(true)
      }
      .overlay(alignment: .bottom) { Rectangle().fill(P5.ink).frame(height: 2) }
  }
}

struct PageHeading: View {
  let title: String
  let subtitle: String
  var body: some View { P5PageHeader(title: title, subtitle: subtitle) { EmptyView() } }
}

/// 随可用宽度切换一列 / 两列，不重建表单节点，保留输入和焦点。
/// 通过 `Layout.Cache` 缓存同宽度下的卡片高度测量，消除 `sizeThatFits` 与 `placeSubviews` 的双倍整树测量。
struct P5SettingsColumns: Layout {
  var minimum: CGFloat = 330
  var spacing: CGFloat = 22

  struct Row {
    let indices: [Int]
    let height: CGFloat
  }

  struct CacheData {
    var measuredWidth: CGFloat?
    var subviewCount = 0
    var columnWidth: CGFloat = 0
    var rows: [Row] = []
    var totalHeight: CGFloat = 0
  }

  func makeCache(subviews: Subviews) -> CacheData {
    CacheData()
  }

  func updateCache(_ cache: inout CacheData, subviews: Subviews) {
    cache = CacheData()
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> CGSize {
    let rawWidth = proposal.width ?? minimum
    let width = rawWidth.isFinite && rawWidth > 0 ? rawWidth : minimum
    let m = measurements(width: width, subviews: subviews, cache: &cache)
    return CGSize(width: width, height: m.totalHeight)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) {
    let m = measurements(width: bounds.width, subviews: subviews, cache: &cache)
    var y = bounds.minY
    for row in m.rows {
      for (column, index) in row.indices.enumerated() where index < subviews.count {
        subviews[index].place(
          at: CGPoint(x: bounds.minX + CGFloat(column) * (m.columnWidth + spacing), y: y),
          proposal: ProposedViewSize(width: m.columnWidth, height: nil)
        )
      }
      y += row.height + spacing
    }
  }

  private func measurements(
    width: CGFloat,
    subviews: Subviews,
    cache: inout CacheData
  ) -> (columnWidth: CGFloat, rows: [Row], totalHeight: CGFloat) {
    if cache.measuredWidth == width, cache.subviewCount == subviews.count {
      return (cache.columnWidth, cache.rows, cache.totalHeight)
    }
    let columns = width >= minimum * 2 + spacing ? 2 : 1
    let columnWidth = max(0, (width - CGFloat(columns - 1) * spacing) / CGFloat(columns))
    var rows: [Row] = []
    for start in stride(from: 0, to: subviews.count, by: columns) {
      let indices = Array(start..<min(start + columns, subviews.count))
      let height = indices.map {
        subviews[$0].sizeThatFits(ProposedViewSize(width: columnWidth, height: nil)).height
      }.max() ?? 0
      rows.append(Row(indices: indices, height: height))
    }
    let totalHeight = rows.reduce(0) { $0 + $1.height } + CGFloat(max(0, rows.count - 1)) * spacing
    cache.measuredWidth = width
    cache.subviewCount = subviews.count
    cache.columnWidth = columnWidth
    cache.rows = rows
    cache.totalHeight = totalHeight
    return (columnWidth, rows, totalHeight)
  }
}

struct P5EmptyState<Actions: View>: View {
  let title: String
  let message: String
  var systemImage = "text.bubble"
  @ViewBuilder var actions: Actions

  init(
    title: String,
    message: String,
    systemImage: String = "text.bubble",
    @ViewBuilder actions: () -> Actions
  ) {
    self.title = title
    self.message = message
    self.systemImage = systemImage
    self.actions = actions()
  }

  var body: some View {
    VStack(spacing: 14) {
      Image(systemName: systemImage).font(.system(size: 25, weight: .bold))
        .foregroundStyle(.white).frame(width: 66, height: 66).background(P5Burst().fill(P5.ink))
      Text(title).font(.headline)
      Text(message).font(.caption).foregroundStyle(P5.secondary).multilineTextAlignment(.center)
      actions
    }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

extension P5EmptyState where Actions == EmptyView {
  init(title: String, message: String, systemImage: String = "text.bubble") {
    self.init(title: title, message: message, systemImage: systemImage) {
      EmptyView()
    }
  }
}

/// 阅读底纸：使用 7×7 静态点阵小图由 GPU 纹理平铺（O(1) 缩放开销，避免大屏逐点构建数万椭圆 Path）。
struct P5ReadingBackground: View {
  private static let dotTileImage: Image = {
    let size = NSSize(width: 7, height: 7)
    let image = NSImage(size: size, flipped: true) { _ in
      NSColor(srgbRed: 0.067, green: 0.067, blue: 0.067, alpha: 0.06).setFill()
      NSBezierPath(ovalIn: NSRect(x: 3, y: 3, width: 1, height: 1)).fill()
      return true
    }
    return Image(nsImage: image)
  }()

  var body: some View {
    P5.paper
      .overlay {
        Rectangle().fill(ImagePaint(image: Self.dotTileImage))
      }
      .allowsHitTesting(false)
      .accessibilityHidden(true)
  }
}
