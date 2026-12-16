import SwiftUI

struct IslandDisplayControls: View {
  @Environment(AppStore.self) private var store
  @ObservedObject private var placeholders = MenuPlaceholders.shared
  private var controller: NotchController? { NotchController.shared }
  private var screens: [NotchScreen] { controller?.availableScreens ?? [] }
  private var preferredID: String? { store.preferences.notchDisplayID }
  private var disconnected: Bool {
    preferredID != nil && !screens.contains { $0.id == preferredID }
  }

  private var displayStatusSubtitle: String {
    let base: String
    if let current = controller?.currentScreen {
      base = disconnected
        ? "所选屏幕未连接，临时回退至 \(current.name)；接回后自动恢复。"
        : "当前显示：\(current.name)（自动优先带刘海屏，否则主显示器）"
    } else {
      base = "当前没有可用显示屏，连接后自动恢复。"
    }
    if controller?.metrics.hasNotch == true {
      return "\(base)\n物理刘海屏：收起态紧凑停靠在刘海左侧，展开自动下移至菜单栏下方。"
    }
    return base
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      P5SettingsControlRow(
        title: "目标显示屏",
        subtitle: displayStatusSubtitle
      ) {
        Picker(
          "显示屏",
          selection: Binding<String?>(
            get: { preferredID },
            set: { id in
              let name = screens.first { $0.id == id }?.name
              store.update { $0.notchDisplayID = id; $0.notchDisplayName = name }
            }
          )
        ) {
          Text("自动选择").tag(nil as String?)
          ForEach(screens) { screen in
            Text(screen.label).tag(Optional(screen.id))
          }
          if disconnected, let preferredID {
            Text("\(store.preferences.notchDisplayName ?? "所选显示屏")（未连接）").tag(Optional(preferredID))
          }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .frame(maxWidth: 195)
        .accessibilityIdentifier("notchDisplayPicker")
      }

      if controller?.metrics.hasNotch != true {
        P5SettingsDivider()
        VStack(alignment: .leading, spacing: 9) {
          HStack(spacing: 10) {
            Text("菜单栏避让占位图标")
              .font(.system(size: 12, weight: .bold))
              .foregroundStyle(P5.ink)
            Spacer()
            Button("添加占位图标") {
              controller?.arrangingPlaceholders = true
              placeholders.add()
            }
            .buttonStyle(P5ButtonStyle(compact: true))

            if let controller {
              Toggle(
                "摆放模式",
                isOn: Binding(
                  get: { controller.arrangingPlaceholders },
                  set: { controller.arrangingPlaceholders = $0 }
                )
              )
              .toggleStyle(.switch)
              .controlSize(.small)
              .fixedSize()
            }
          }

          HStack(spacing: 10) {
            P5SteppedSliderRow(
              title: "占位宽度",
              value: Binding(
                get: { placeholders.width },
                set: { placeholders.setCustomWidth($0) }
              ),
              range: 24...max(680, placeholders.width),
              labelWidth: 58,
              valueWidth: 52,
              formattedValue: { "\(Int($0)) pt" },
              onEditingChanged: placeholders.editingChanged
            )
            Button("自动适应") { placeholders.setCustomWidth(nil) }
              .buttonStyle(P5ButtonStyle(compact: true))
              .disabled(placeholders.customWidth == nil)
          }

          if placeholders.customWidth == nil, placeholders.hasWidePlaceholders, let status = alignmentStatusText {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
              Text(status.text)
                .font(.system(size: 11))
                .foregroundStyle(status.warning ? Color.orange : P5.secondary)
              if let controller, status.warning || placeholders.isArranging {
                Button(placeholders.isArranging ? "完成摆放" : "开启摆放并拖动") {
                  controller.arrangingPlaceholders.toggle()
                }
                .buttonStyle(P5ButtonStyle(compact: true))
              }
            }
          }

          Text("自动模式下占位按右侧图标实时伸缩、平时隐形；开启摆放模式后按住 ⌘ 将「◐ 占位」拖至紧靠刘海右边缘即可。点击占位可移除。")
            .font(.system(size: 11))
            .foregroundStyle(P5.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10.5)
      }
    }
  }

  private var alignmentStatusText: (text: String, warning: Bool)? {
    if placeholders.isArranging {
      return ("摆放模式中：刘海已临时下移，请按住 ⌘ 将顶部菜单栏中的「◐ 占位」拖到紧靠刘海右边缘外侧，完成后点击「完成摆放」即可自动贴合。", false)
    }
    switch placeholders.alignmentState {
    case .idle:
      return nil
    case .aligned:
      return ("自动贴合中：已按右侧图标位置实时适配为 \(Int(placeholders.width)) pt。", false)
    case .rightOverlap:
      return ("占位图标右侧仍有菜单栏图标位于刘海下方：请开启摆放模式，按住 ⌘ 将「◐ 占位」拖到刘海右边缘外侧。", true)
    case .passedLeft:
      return ("占位图标已被挤到刘海左侧并缩回最小宽度，请开启摆放模式，按住 ⌘ 将「◐ 占位」拖回刘海右侧。", true)
    case .clampedToMax:
      return ("已达菜单栏安全宽度上限（\(Int(placeholders.width)) pt），防止占位被左侧应用菜单隐藏。", true)
    case .waitingForTargetScreen:
      return ("当前菜单栏焦点位于其他屏幕，已保留上次同屏适配宽度。", false)
    }
  }
}
