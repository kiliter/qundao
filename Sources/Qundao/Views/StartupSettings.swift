import AppKit
import QundaoCore
import ServiceManagement
import SwiftUI

struct StartupSettings: View {
  @Environment(AppStore.self) private var store
  @Environment(\.pageActive) private var pageActive
  @State private var loginItem = LoginItemController()
  @State private var dockError: String?

  private var currentDockMode: DockVisibilityMode {
    store.preferences.effectiveDockVisibilityMode
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      P5SectionTitle("启动与 Dock 常驻")

      P5SettingsGroup {
        P5SettingsToggleRow(
          title: "开机自启",
          subtitle: "登录当前 Mac 账号时自动启动群岛。",
          isOn: Binding(
            get: { loginItem.requested },
            set: { enabled in Task { await loginItem.setEnabled(enabled) } }
          ),
          disabled: loginItem.changing
        )

        if loginItem.needsApproval || loginItem.error != nil {
          VStack(alignment: .leading, spacing: 6) {
            if loginItem.needsApproval {
              HStack(spacing: 8) {
                Text("尚未生效：请在系统设置的「登录项」中允许群岛。")
                  .font(.system(size: 11, weight: .semibold))
                  .foregroundStyle(P5.red)
                Spacer()
                Button("打开系统登录项") {
                  SMAppService.openSystemSettingsLoginItems()
                }
                .buttonStyle(P5ButtonStyle(compact: true))
              }
            }
            if let error = loginItem.error {
              P5StatusNotice(text: error, isError: true)
            }
          }
          .padding(.horizontal, 14)
          .padding(.bottom, 10)
        }

        P5SettingsDivider()

        P5SettingsToggleRow(
          title: "下次打开应用时自动恢复监听",
          subtitle: "按已选账号与白名单规则恢复后台工作，不修改微信已读状态。",
          isOn: store.preferenceBinding(\.autoStart)
        )

        P5SettingsDivider()

        VStack(alignment: .leading, spacing: 8) {
          Text("Dock 图标与后台运行")
            .font(.system(size: 12.5, weight: .bold))
            .foregroundStyle(P5.ink)

          P5SegmentedOptionRow(
            options: Array(DockVisibilityMode.allCases),
            selected: currentDockMode,
            title: \.displayTitle,
            onSelect: applyDockMode
          )

          Text(currentDockMode.detailDescription)
            .font(.system(size: 11))
            .foregroundStyle(P5.secondary)
            .fixedSize(horizontal: false, vertical: true)

          if let dockError {
            P5StatusNotice(text: dockError, isError: true)
          }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
      }
    }
    // 独立页面宿主会被缓存，仅在当前可见或重新选中时读取系统最新登录项状态。
    .onAppear { loginItem.refresh() }
    .onChange(of: pageActive) { _, active in if active { loginItem.refresh() } }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      guard pageActive else { return }
      loginItem.refresh()
    }
  }

  private func applyDockMode(_ mode: DockVisibilityMode) {
    if let delegate = AppDelegate.shared {
      dockError = delegate.setDockVisibilityMode(mode)
        ? nil : "Dock 显示设置未能应用，请重试。"
    } else {
      store.update {
        $0.dockVisibilityMode = mode
        $0.hideDockIcon = (mode == .alwaysHidden)
      }
      dockError = nil
    }
  }
}
