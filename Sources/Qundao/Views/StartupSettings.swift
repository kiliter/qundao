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
    P5SectionTitle("启动与 Dock")
    Toggle(
      "开机自启",
      isOn: Binding(
        get: { loginItem.requested },
        set: { enabled in Task { await loginItem.setEnabled(enabled) } }
      )
    )
    .disabled(loginItem.changing)

    Text("登录 Mac 时自动打开群岛。").font(.caption).foregroundStyle(.secondary)
    if loginItem.needsApproval {
      Text("尚未生效：请在系统设置的登录项中允许群岛。")
        .font(.caption).foregroundStyle(P5.red)
      Button("打开系统登录项设置") { SMAppService.openSystemSettingsLoginItems() }
    }
    if let error = loginItem.error {
      P5StatusNotice(text: error, isError: true)
    }

    VStack(alignment: .leading, spacing: 8) {
      Text("Dock 图标与后台运行")
        .font(.system(size: 12.5, weight: .heavy))
        .foregroundStyle(P5.ink)

      P5SegmentedOptionRow(
        options: Array(DockVisibilityMode.allCases),
        selected: currentDockMode,
        title: \.displayTitle,
        onSelect: applyDockMode
      )

      Text(currentDockMode.detailDescription)
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)

      if let dockError {
        P5StatusNotice(text: dockError, isError: true)
      }
    }
    .padding(.vertical, 2)

    Toggle("下次打开应用时自动恢复监听", isOn: store.preferenceBinding(\.autoStart))
    Text("恢复监听会按已选账号和规则工作，不修改微信的已读状态。")
      .font(.caption).foregroundStyle(.secondary)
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
