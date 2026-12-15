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

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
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
      .pickerStyle(.menu)
      .accessibilityIdentifier("notchDisplayPicker")

      if let current = controller?.currentScreen {
        Text(
          disconnected
            ? "所选屏幕未连接，暂时显示在\(current.name)；接回后自动恢复。"
            : "当前显示：\(current.name)"
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      } else {
        Text("当前没有可用显示屏，连接后会自动恢复刘海。")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      Text("自动选择优先使用带刘海的屏幕，否则使用主显示器。指定屏幕后即时生效，重启后保留。")
        .font(.caption)
        .foregroundStyle(.secondary)

      if let controller {
        Toggle(
          "摆放占位图标",
          isOn: Binding(
            get: { controller.arrangingPlaceholders },
            set: { controller.arrangingPlaceholders = $0 }
          )
        )
        .toggleStyle(.switch)
      }

      HStack(spacing: 10) {
        P5SteppedSliderRow(
          title: "占位图标宽度",
          value: Binding(
            get: { placeholders.width },
            set: { placeholders.setCustomWidth($0) }
          ),
          range: 24...max(680, placeholders.width),
          valueWidth: 52,
          formattedValue: { "\(Int($0)) pt" },
          onEditingChanged: placeholders.editingChanged
        )
        Button("自动适应") { placeholders.setCustomWidth(nil) }
          .disabled(placeholders.customWidth == nil)
      }

      if placeholders.customWidth == nil, placeholders.hasWidePlaceholders, let status = alignmentStatusText {
        Text(status.text)
          .font(.caption)
          .foregroundStyle(status.warning ? Color.orange : Color.secondary)
      }
      Button("添加占位图标") {
        controller?.arrangingPlaceholders = true
        placeholders.add()
      }
      Text("自动模式下占位会根据右侧菜单栏图标实时伸缩，把左侧图标挡在刘海左边缘外，平时自动隐形。开启「摆放占位图标」时刘海下移并显形缩窄，按住 ⌘ 拖到紧靠刘海右侧的位置，关闭开关即自动贴合。点击占位区域可移除。")
        .font(.caption)
        .foregroundStyle(.secondary)
    }
  }

  private var alignmentStatusText: (text: String, warning: Bool)? {
    if placeholders.isArranging {
      return ("摆放模式中：已临时缩窄并显示半圆标记，拖到紧靠刘海右侧后关闭开关即可自动贴合。", false)
    }
    switch placeholders.alignmentState {
    case .idle:
      return nil
    case .aligned:
      return ("自动贴合中：已按右侧图标位置实时适配为 \(Int(placeholders.width)) pt。", false)
    case .rightOverlap:
      return ("右侧已有图标进入刘海下方：左侧图标已自动避让，可开启「摆放占位图标」把被遮挡的右侧图标拖到占位图标左侧。", true)
    case .passedLeft:
      return ("占位图标已被挤到刘海左侧并缩回最小宽度，请开启「摆放占位图标」将其拖回刘海右侧。", true)
    case .clampedToMax:
      return ("已达菜单栏安全宽度上限（\(Int(placeholders.width)) pt），防止占位被左侧应用菜单隐藏。", true)
    case .waitingForTargetScreen:
      return ("当前菜单栏焦点位于其他屏幕，已保留上次同屏适配宽度。", false)
    }
  }
}
