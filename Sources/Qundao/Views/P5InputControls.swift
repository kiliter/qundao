import AppKit
import QundaoCore
import SwiftUI

// MARK: - 1. 现代复合安全密钥框（明暗文切换 + 一键去空白粘贴 + 清空 + 字符长度胶囊）

struct P5SecretField: View {
  let placeholder: String
  @Binding var text: String
  var storageHint: String? = nil

  @State private var revealed = false
  @FocusState private var focused: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 8) {
        Image(systemName: text.isEmpty ? "key" : "key.fill")
          .font(.system(size: 11.5, weight: .bold))
          .foregroundStyle(text.isEmpty ? P5.secondary : P5.okStrong)
          .frame(width: 16)

        Group {
          if revealed {
            TextField(placeholder, text: $text)
              .textFieldStyle(.plain)
              .font(.system(size: 12, weight: .medium, design: .monospaced))
          } else {
            SecureField(placeholder, text: $text)
              .textFieldStyle(.plain)
              .font(.system(size: 12))
          }
        }
        .focused($focused)

        if text.isEmpty {
          Button {
            pasteTrimmedFromClipboard()
          } label: {
            HStack(spacing: 3.5) {
              Image(systemName: "doc.on.clipboard")
                .font(.system(size: 10, weight: .bold))
              Text("粘贴")
                .font(.system(size: 10.5, weight: .bold))
            }
            .foregroundStyle(P5.ink)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(P5.fieldPaper)
            .overlay(Rectangle().stroke(P5.line, lineWidth: 1))
          }
          .buttonStyle(.plain)
          .help("从剪贴板粘贴并自动去除首尾空格与换行")
        } else {
          Text("\(text.count) 字符")
            .font(.system(size: 10, weight: .bold).monospacedDigit())
            .foregroundStyle(P5.okStrong)
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(P5.memoGreenSoft)

          Button {
            revealed.toggle()
          } label: {
            Image(systemName: revealed ? "eye.slash.fill" : "eye")
              .font(.system(size: 11.5, weight: .semibold))
              .foregroundStyle(revealed ? P5.red : P5.secondary)
              .frame(width: 24, height: 22)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .help(revealed ? "隐藏密钥明文" : "临时显示明文以便核对")

          Button {
            text = ""
            revealed = false
          } label: {
            Image(systemName: "xmark.circle.fill")
              .font(.system(size: 11.5))
              .foregroundStyle(P5.secondary.opacity(0.8))
              .frame(width: 20, height: 22)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .help("清空密钥输入")
        }
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 7.5)
      .background(Color.white)
      .overlay(
        Rectangle().stroke(
          focused ? P5.red : P5.ink.opacity(0.28),
          lineWidth: focused ? 1.8 : 1
        )
      )

      if let storageHint, !storageHint.isEmpty {
        HStack(spacing: 5) {
          Circle()
            .fill(text.isEmpty ? Color.secondary.opacity(0.4) : P5.ok)
            .frame(width: 5.5, height: 5.5)
          Text(text.isEmpty ? "尚未填写密钥" : storageHint)
            .font(.system(size: 11))
            .foregroundStyle(P5.secondary)
        }
      }
    }
  }

  private func pasteTrimmedFromClipboard() {
    guard let raw = NSPasteboard.general.string(forType: .string) else { return }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    text = trimmed
  }
}

// MARK: - 2. 结构化现代文本输入容器（标题与辅助徽章内联 + 聚焦高亮 + 可选尾随菜单）

struct P5LabeledTextField<Trailing: View>: View {
  let label: String
  let placeholder: String
  @Binding var text: String
  var monospaced: Bool = false
  var leadingSymbol: String? = nil
  @ViewBuilder var trailing: Trailing

  @FocusState private var focused: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 5) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text(label)
          .font(.system(size: 12, weight: .bold))
          .foregroundStyle(P5.ink)
        Spacer(minLength: 4)
        trailing
      }

      HStack(spacing: 8) {
        if let leadingSymbol {
          Image(systemName: leadingSymbol)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(focused ? P5.red : P5.secondary)
            .frame(width: 15)
        }

        TextField(placeholder, text: $text)
          .textFieldStyle(.plain)
          .font(monospaced ? .system(size: 12, weight: .medium, design: .monospaced) : .system(size: 12))
          .focused($focused)

        if !text.isEmpty && focused {
          Button {
            text = ""
          } label: {
            Image(systemName: "xmark.circle.fill")
              .font(.system(size: 11))
              .foregroundStyle(P5.secondary.opacity(0.75))
          }
          .buttonStyle(.plain)
          .help("清空")
        }
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 8)
      .background(Color.white)
      .overlay(
        Rectangle().stroke(
          focused ? P5.red : P5.ink.opacity(0.28),
          lineWidth: focused ? 1.8 : 1
        )
      )
    }
  }
}

extension P5LabeledTextField where Trailing == EmptyView {
  init(
    label: String,
    placeholder: String,
    text: Binding<String>,
    monospaced: Bool = false,
    leadingSymbol: String? = nil
  ) {
    self.init(
      label: label,
      placeholder: placeholder,
      text: text,
      monospaced: monospaced,
      leadingSymbol: leadingSymbol
    ) {
      EmptyView()
    }
  }
}

// MARK: - 3. Linear / Raycast 式内联胶囊令牌输入框（支持逗号/顿号/换行批量分词添加）

struct P5TokenInputCard: View {
  let title: String
  let description: String
  let placeholder: String
  var examples: [String] = []
  let values: [String]
  let onAdd: (String) -> Void
  let onRemove: (String) -> Void

  @State private var draft = ""
  @FocusState private var focused: Bool

  private static let tokenSeparators = CharacterSet(charactersIn: ",，、;；\n\r")

  var body: some View {
    P5PaperCard {
      HStack(alignment: .center, spacing: 8) {
        P5SectionTitle(title)
        Text("\(values.count) 项")
          .font(.system(size: 10.5, weight: .black).monospacedDigit())
          .foregroundStyle(values.isEmpty ? P5.secondary : P5.ink)
          .padding(.horizontal, 7)
          .padding(.vertical, 2.5)
          .background(P5.fieldPaper)
          .overlay(Rectangle().stroke(P5.line, lineWidth: 1))
        Spacer()
      }

      Text(description)
        .font(.system(size: 11.5))
        .foregroundStyle(P5.secondary)
        .fixedSize(horizontal: false, vertical: true)

      // 一体化令牌工作区
      VStack(alignment: .leading, spacing: 10) {
        if !values.isEmpty {
          TagFlowLayout(spacing: 7) {
            ForEach(values, id: \.self) { value in
              P5TokenChip(text: value) {
                onRemove(value)
              }
            }
          }
        }

        HStack(spacing: 8) {
          Image(systemName: "plus.circle.fill")
            .font(.system(size: 12))
            .foregroundStyle(focused ? P5.red : P5.secondary.opacity(0.65))

          TextField(placeholder, text: $draft)
            .textFieldStyle(.plain)
            .font(.system(size: 12.5))
            .focused($focused)
            .onSubmit { commitTokens() }

          if !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Button("回车添加") {
              commitTokens()
            }
            .buttonStyle(P5ButtonStyle(kind: .primary, compact: true))
          }
        }
        .padding(.top, values.isEmpty ? 2 : 4)
      }
      .padding(12)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(Color.white)
      .overlay(
        Rectangle().stroke(
          focused ? P5.red : P5.ink.opacity(0.28),
          lineWidth: focused ? 1.8 : 1
        )
      )
      .contentShape(Rectangle())
      .onTapGesture {
        focused = true
      }

      HStack(spacing: 6) {
        Text("支持回车添加，或用逗号、顿号分隔一次性批量粘贴多个词条。")
          .font(.system(size: 10.5))
          .foregroundStyle(P5.secondary)

        Spacer(minLength: 4)

        if values.isEmpty && !examples.isEmpty {
          HStack(spacing: 4) {
            Text("示例：")
              .font(.system(size: 10.5))
              .foregroundStyle(P5.secondary)
            ForEach(examples.prefix(2), id: \.self) { ex in
              Button("+ \(ex)") {
                onAdd(ex)
              }
              .buttonStyle(.plain)
              .font(.system(size: 10.5, weight: .bold))
              .foregroundStyle(P5.red)
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(P5.redSoft)
            }
          }
        }
      }
    }
  }

  private func commitTokens() {
    let parts = draft
      .components(separatedBy: Self.tokenSeparators)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    guard !parts.isEmpty else {
      draft = ""
      return
    }
    var known = Set(values)
    for token in parts where known.insert(token).inserted {
      onAdd(token)
    }
    draft = ""
  }
}

private struct P5TokenChip: View {
  let text: String
  let onRemove: () -> Void
  @State private var hoveringRemove = false

  var body: some View {
    HStack(spacing: 5) {
      Text(text)
        .font(.system(size: 12, weight: .bold))
        .foregroundStyle(P5.ink)
        .lineLimit(1)
        .help(text)

      Button(action: onRemove) {
        Image(systemName: "xmark")
          .font(.system(size: 8.5, weight: .black))
          .foregroundStyle(hoveringRemove ? Color.white : P5.secondary)
          .frame(width: 15, height: 15)
          .background(
            hoveringRemove ? P5.red : Color.black.opacity(0.07),
            in: Circle()
          )
      }
      .buttonStyle(.plain)
      .onHover { hoveringRemove = $0 }
      .accessibilityLabel("移除 \(text)")
    }
    .padding(.leading, 10)
    .padding(.trailing, 6)
    .padding(.vertical, 5)
    .background(P5.fieldPaper, in: P5Slant(slant: 0.03))
    .overlay(P5Slant(slant: 0.03).stroke(P5.ink.opacity(0.22), lineWidth: 1))
  }
}

// MARK: - 4. 一体化 [ − | 可编辑数值 | ＋ ] 复合步进胶囊（取代生硬的原生 Stepper）

struct P5CompactNumberStepper: View {
  @Binding var value: Double
  let range: ClosedRange<Double>
  var step: Double = 1
  var fractionDigits: Int = 0
  var unit: String? = nil
  var fieldWidth: CGFloat = 48
  var disabled: Bool = false

  @State private var draft = ""
  @State private var isSyncing = false
  @FocusState private var focused: Bool

  private var canDecrement: Bool { !disabled && value > range.lowerBound + 0.0001 }
  private var canIncrement: Bool { !disabled && value < range.upperBound - 0.0001 }

  var body: some View {
    HStack(spacing: 6) {
      HStack(spacing: 0) {
        Button {
          focused = false
          applyClamped(value - step)
        } label: {
          Image(systemName: "minus")
            .font(.system(size: 10, weight: .black))
            .foregroundStyle(canDecrement ? P5.ink : P5.secondary.opacity(0.35))
            .frame(width: 26, height: 26)
            .background(P5.fieldPaper)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canDecrement)
        .accessibilityLabel("减少")

        Rectangle().fill(P5.ink.opacity(0.24)).frame(width: 1, height: 26)

        TextField("", text: $draft)
          .textFieldStyle(.plain)
          .font(.system(size: 12, weight: .bold).monospacedDigit())
          .multilineTextAlignment(.center)
          .focused($focused)
          .frame(width: fieldWidth, height: 26)
          .background(Color.white)
          .disabled(disabled)
          .onSubmit { commitDraft() }
          .onChange(of: focused) { _, isFocused in
            if !isFocused { commitDraft() }
          }
          .onChange(of: draft) { _, newText in
            guard !isSyncing else { return }
            if let parsed = Double(newText.trimmingCharacters(in: .whitespacesAndNewlines)),
               parsed.isFinite,
               range.contains(parsed)
            {
              let normalized = normalizeValue(parsed)
              if abs(normalized - value) > 0.0001 {
                value = normalized
              }
            }
          }

        Rectangle().fill(P5.ink.opacity(0.24)).frame(width: 1, height: 26)

        Button {
          focused = false
          applyClamped(value + step)
        } label: {
          Image(systemName: "plus")
            .font(.system(size: 10, weight: .black))
            .foregroundStyle(canIncrement ? P5.ink : P5.secondary.opacity(0.35))
            .frame(width: 26, height: 26)
            .background(P5.fieldPaper)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canIncrement)
        .accessibilityLabel("增加")
      }
      .overlay(
        Rectangle().stroke(
          focused ? P5.red : P5.ink.opacity(0.32),
          lineWidth: focused ? 1.6 : 1
        )
      )

      if let unit, !unit.isEmpty {
        Text(unit)
          .font(.system(size: 11.5, weight: .semibold))
          .foregroundStyle(P5.secondary)
          .fixedSize()
      }
    }
    .opacity(disabled ? 0.5 : 1.0)
    .onAppear { syncDraftFromValue() }
    .onChange(of: value) { _, _ in
      if !focused {
        syncDraftFromValue()
      }
    }
  }

  private func normalizeValue(_ raw: Double) -> Double {
    let clamped = min(range.upperBound, max(range.lowerBound, raw))
    if fractionDigits == 0 {
      return clamped.rounded()
    }
    let scale = pow(10.0, Double(fractionDigits))
    return (clamped * scale).rounded() / scale
  }

  private func applyClamped(_ next: Double) {
    value = normalizeValue(next)
    syncDraftFromValue()
  }

  private func commitDraft() {
    let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    if let parsed = Double(trimmed), parsed.isFinite {
      value = normalizeValue(parsed)
    }
    syncDraftFromValue()
  }

  private func syncDraftFromValue() {
    isSyncing = true
    defer { isSyncing = false }
    if fractionDigits == 0 || abs(value.rounded() - value) < 0.001 {
      draft = "\(Int(value.rounded()))"
    } else {
      draft = String(format: "%.\(fractionDigits)f", value)
    }
  }
}

// MARK: - 5. 可视化模式单选卡片（取代系统默认灰底 Segmented Picker）

struct P5ModeChoiceCard: View {
  let symbol: String
  let title: String
  let subtitle: String
  var statusBadge: (text: String, color: Color)? = nil
  let selected: Bool
  let action: () -> Void

  @State private var hovering = false

  var body: some View {
    Button(action: action) {
      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 7) {
          Image(systemName: symbol)
            .font(.system(size: 12.5, weight: .black))
            .foregroundStyle(selected ? P5.red : P5.secondary)

          Text(title)
            .font(.system(size: 13, weight: .black))
            .foregroundStyle(P5.ink)
            .lineLimit(1)

          if let statusBadge {
            Text(statusBadge.text)
              .font(.system(size: 9.8, weight: .bold))
              .foregroundStyle(.white)
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(statusBadge.color, in: P5Slant(slant: 0.06))
          }

          Spacer(minLength: 4)

          ZStack {
            Circle()
              .stroke(selected ? P5.red : P5.ink.opacity(0.28), lineWidth: 1.6)
              .frame(width: 16, height: 16)
            if selected {
              Circle()
                .fill(P5.red)
                .frame(width: 9, height: 9)
            }
          }
        }

        Text(subtitle)
          .font(.system(size: 11.2))
          .foregroundStyle(P5.secondary)
          .multilineTextAlignment(.leading)
          .lineSpacing(2)
          .fixedSize(horizontal: false, vertical: true)
      }
      .padding(13)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .background(selected ? Color.white : (hovering ? Color.white : P5.fieldPaper))
      .overlay(alignment: .topLeading) {
        if selected {
          Rectangle().fill(P5.red).frame(width: 32, height: 3)
        }
      }
      .overlay(
        Rectangle().stroke(
          selected ? P5.ink : (hovering ? P5.ink.opacity(0.5) : P5.line),
          lineWidth: selected ? 1.5 : 1
        )
      )
      .background {
        if selected {
          P5.red.offset(x: 3, y: 3)
        }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hovering = $0 }
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}

// MARK: - 6. 战术斜切预设胶囊按钮（供数值步进器、滑杆与快捷档位配套使用）

struct P5QuickPillButton: View {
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
