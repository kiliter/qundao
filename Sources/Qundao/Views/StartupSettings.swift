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
    Toggle("开机自启", isOn: Binding(get: { loginItem.requested }, set: { enabled in
      Task { await loginItem.setEnabled(enabled) }
    })).disabled(loginItem.changing)
    Text("登录 Mac 时自动打开群岛。").font(.caption).foregroundStyle(.secondary)
    if loginItem.needsApproval {
      Text("尚未生效：请在系统设置的登录项中允许群岛。")
        .font(.caption).foregroundStyle(P5.red)
      Button("打开系统登录项设置") { SMAppService.openSystemSettingsLoginItems() }
    }
    if let error = loginItem.error {
      Text(error).font(.caption).foregroundStyle(P5.red).textSelection(.enabled)
    }

    VStack(alignment: .leading, spacing: 8) {
      Text("Dock 图标与后台运行")
        .font(.system(size: 12.5, weight: .heavy))
        .foregroundStyle(P5.ink)

      HStack(spacing: 6) {
        ForEach(DockVisibilityMode.allCases) { mode in
          let selected = currentDockMode == mode
          Button {
            applyDockMode(mode)
          } label: {
            Text(mode.displayTitle)
              .font(.system(size: 11.5, weight: selected ? .heavy : .semibold))
              .lineLimit(1)
              .padding(.horizontal, 11)
              .padding(.vertical, 7)
              .frame(maxWidth: .infinity)
              .foregroundStyle(selected ? Color.white : P5.ink)
              .background {
                if selected {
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
          .accessibilityAddTraits(selected ? .isSelected : [])
        }
      }

      Text(currentDockMode.detailDescription)
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)

      if let dockError {
        Text(dockError).font(.caption).foregroundStyle(P5.red)
      }
    }
    .padding(.vertical, 2)

    Toggle("下次打开应用时自动恢复监听", isOn: Binding(
      get: { store.preferences.autoStart }, set: { value in store.update { $0.autoStart = value } }))
    Text("恢复监听会按已选账号和规则工作，不修改微信的已读状态。")
      .font(.caption).foregroundStyle(.secondary)
      // 独立页面宿主会被缓存，重新选中或从系统设置返回时都要读取系统最新状态。
      .onAppear { loginItem.refresh() }
      .onChange(of: pageActive) { _, active in if active { loginItem.refresh() } }
      .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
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
