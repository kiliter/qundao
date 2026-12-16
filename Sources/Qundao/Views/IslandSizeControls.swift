import SwiftUI

struct IslandSizeControls: View {
  @Environment(AppStore.self) var store
  private var isLeftOfNotch: Bool { NotchController.shared?.barLayout.style == .leftOfPhysicalNotch }
  private var minimum: Double { Double(NotchController.shared?.minimumCompactWidth ?? 140) }
  private var maxCompact: Double {
    let rawMax = Double(NotchController.shared?.barLayout.maxCompactWidth ?? 500)
    return isLeftOfNotch ? max(minimum + 40, min(320, rawMax)) : max(500, minimum + 80)
  }
  private var compact: Double {
    if let saved = store.preferences.notchCompactWidth {
      return min(max(minimum, saved), maxCompact)
    }
    return isLeftOfNotch ? minimum : minimum + 16
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if !isLeftOfNotch {
        P5SteppedSliderRow(
          title: "收起宽度",
          value: Binding(
            get: { compact },
            set: { value in store.update { $0.notchCompactWidth = value } }
          ),
          range: minimum...maxCompact,
          step: 2,
          labelWidth: 62,
          valueWidth: 54,
          formattedValue: { "\(Int($0)) pt" }
        )
        .font(.system(size: 12, weight: .semibold))
      }

      P5SteppedSliderRow(
        title: "展开宽度",
        value: Binding(
          get: { store.preferences.notchExpandedWidth ?? 440 },
          set: { value in store.update { $0.notchExpandedWidth = value } }
        ),
        range: 360...680,
        step: 2,
        labelWidth: 62,
        valueWidth: 54,
        formattedValue: { "\(Int($0)) pt" }
      )
      .font(.system(size: 12, weight: .semibold))

      HStack(spacing: 5) {
        Text("快捷档位")
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundStyle(P5.secondary)
          .frame(width: 62, alignment: .leading)
        ForEach([("紧凑 400", 400.0), ("标准 440", 440.0), ("宽屏 520", 520.0), ("超宽 600", 600.0)], id: \.0) { item in
          let current = store.preferences.notchExpandedWidth ?? 440
          P5QuickPillButton(
            title: item.0,
            selected: abs(current - item.1) < 2.5,
            expandEqually: true
          ) {
            store.update { $0.notchExpandedWidth = item.1 }
          }
        }
      }

      HStack(spacing: 8) {
        Text(
          isLeftOfNotch
            ? "收起态按内容自适应紧凑停靠（约 \(Int(minimum)) pt）；拖动滑杆即时调整展开宽度。"
            : "收起宽度自动避开摄像头区域，拖动滑杆即时生效。"
        )
        .font(.system(size: 11))
        .foregroundStyle(P5.secondary)
        Spacer(minLength: 6)
        Button("恢复默认") {
          store.update {
            $0.notchCompactWidth = nil
            $0.notchExpandedWidth = nil
          }
        }
        .buttonStyle(.borderless)
        .font(.system(size: 11, weight: .semibold))
        .fixedSize()
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 11)
  }
}

/// 顶部紧凑暗色展台：呈现当前尺寸比例的缩略示意，视觉重心集中且不占过多纵向篇幅。
struct IslandMiniPreview: View {
  @Environment(AppStore.self) private var store

  var body: some View {
    let expandedWidth = store.preferences.notchExpandedWidth ?? 440
    let previewWidth = min(320, max(210, expandedWidth * 0.56))

    ZStack(alignment: .top) {
      P5.fieldPaper
        .overlay(Rectangle().stroke(P5.line, lineWidth: 1))

      VStack(spacing: 0) {
        HStack {
          P5Spark().fill(P5.red).frame(width: 12, height: 12)
          Spacer()
          Text("顶部刘海实时预览 · \(Int(expandedWidth)) pt")
            .font(.system(size: 8.5, weight: .semibold))
            .foregroundStyle(.white.opacity(0.45))
            .monospacedDigit()
          Spacer()
          Text(verbatim: "\(store.totalNotchFocusCount)")
            .font(P5.numeral(11.5))
            .foregroundStyle(.white)
        }
        .padding(.horizontal, 12)
        .frame(height: 24)
        .background(P5.ink)

        HStack(spacing: 10) {
          P5Ransom(text: "需要关注", scale: 0.78)
          Text("与你有关的内容，在这里汇集。")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(P5.ink)
            .lineLimit(1)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.white)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 11)
        .padding(.top, 5)
        .background(P5.ink)
      }
      .frame(width: previewWidth)
      .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 15, bottomTrailingRadius: 15))
      .shadow(color: .black.opacity(0.12), radius: 6, x: 0, y: 3)
      .padding(.bottom, 12)
    }
    .frame(maxWidth: .infinity)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("刘海布局缩略示意")
  }
}
