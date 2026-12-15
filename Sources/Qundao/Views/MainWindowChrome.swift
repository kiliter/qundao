import AppKit
import SwiftUI

struct MainTitlebar: View {
  var body: some View {
    HStack(spacing: 12) {
      TitlebarSectionLabel()
      Spacer()
      TitlebarActivitySpinner()
      TitlebarListenButton()
    }
    .padding(.leading, 86)
    .padding(.trailing, 20)
    .frame(height: 38)
    .background(P5.ink)
    .background(WindowDragRegion())
    .overlay(alignment: .bottom) { Rectangle().fill(.white.opacity(0.17)).frame(height: 1) }
  }
}

private struct TitlebarSectionLabel: View {
  @Environment(AppStore.self) private var store
  private var sectionName: String {
    switch store.page {
    case .rules, .appearance, .connection, .logs:
      return "群岛 / 偏好设置"
    default:
      return "群岛 / 工作空间"
    }
  }
  var body: some View {
    Text(sectionName)
      .font(.system(size: 10, weight: .bold))
      .tracking(3)
      .foregroundStyle(.white.opacity(0.75))
  }
}

private struct TitlebarActivitySpinner: View {
  @Environment(AppStore.self) private var store
  var body: some View {
    if store.syncing || store.analyzing {
      ProgressView().controlSize(.mini).tint(.white)
    }
  }
}

private struct TitlebarListenButton: View {
  @Environment(AppStore.self) private var store
  var body: some View {
    Button(
      store.running ? "暂停监听" : "开始监听",
      systemImage: store.running ? "pause.fill" : "play.fill"
    ) {
      store.running ? store.stop() : store.start()
    }
    .buttonStyle(.plain)
    .font(.system(size: 11, weight: .semibold))
    .foregroundStyle(.white)
    .keyboardShortcut("l", modifiers: [.command, .shift])
    .help("开始或暂停监听（⇧⌘L）")
  }
}

/// macOS 14 的自定义标题栏拖动区，仅覆盖标题背景，不抢占按钮事件。
private struct WindowDragRegion: NSViewRepresentable {
  func makeNSView(context: Context) -> DragView { DragView() }
  func updateNSView(_ nsView: DragView, context: Context) {}
  final class DragView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
  }
}

struct MainSidebar: View {
  @Environment(AppStore.self) private var store

  private static let workspacePages: [(page: Page, shortcut: Character)] = [
    (.attention, "1"),
    (.mail, "2"),
    (.reminders, "3"),
    (.summary, "4"),
    (.groups, "5"),
  ]

  private static let preferencePages: [(page: Page, shortcut: Character)] = [
    (.rules, "6"),
    (.appearance, "7"),
    (.connection, "8"),
    (.logs, "9"),
  ]

  var body: some View {
    let activePage = store.page
    GeometryReader { proxy in
      let compact = proxy.size.height < 620
      VStack(alignment: .leading, spacing: 0) {
        HStack(spacing: 12) {
          P5Spark().fill(P5.red).frame(width: 30, height: 34).rotationEffect(.degrees(-12))
          VStack(alignment: .leading, spacing: 7) {
            Text("群岛").font(P5.heavy(28)).tracking(4).foregroundStyle(.white)
            Text("只关注，与你有关。").font(.system(size: 9)).tracking(2).foregroundStyle(.white.opacity(0.55))
          }
        }.padding(.horizontal, 22).padding(.top, compact ? 18 : 30).padding(.bottom, compact ? 16 : 26)
        ScrollView {
          VStack(alignment: .leading, spacing: compact ? 4 : 7) {
            sectionTitle("工作空间")
            ForEach(Self.workspacePages, id: \.page) { entry in
              nav(entry.page, shortcut: entry.shortcut, selected: activePage == entry.page, compact: compact)
            }
            sectionTitle("偏好设置").padding(.top, compact ? 14 : 22)
            ForEach(Self.preferencePages, id: \.page) { entry in
              nav(entry.page, shortcut: entry.shortcut, selected: activePage == entry.page, compact: compact)
            }
          }.padding(.horizontal, 10).padding(.bottom, 16)
        }.scrollIndicators(.hidden)
        SidebarStatus()
      }
    }
    .frame(width: 200)
    .background(P5.ink)
    .environment(\.colorScheme, .dark)
    .overlay(alignment: .trailing) { Rectangle().fill(P5.red).frame(width: 5) }
  }

  private func sectionTitle(_ title: String) -> some View {
    Text(title).font(.system(size: 9, weight: .medium)).tracking(3)
      .foregroundStyle(.white.opacity(0.45)).padding(.leading, 14).padding(.bottom, 4)
  }

  private func nav(_ page: Page, shortcut: Character, selected: Bool, compact: Bool) -> some View {
    Button {
      store.page = page
    } label: {
      HStack(spacing: 8) {
        Image(systemName: page.icon).font(.system(size: 15, weight: .medium)).frame(width: 18)
        Text(page.rawValue).font(.system(size: 12, weight: selected ? .heavy : .medium)).lineLimit(1).fixedSize()
        Spacer(minLength: 2)
        SidebarNavBadge(page: page, selected: selected)
      }
      .padding(.horizontal, 12)
      .frame(height: compact ? 36 : 42)
      .foregroundStyle(selected ? P5.ink : .white.opacity(0.68))
      .background {
        if selected {
          P5Slant(slant: 0.035).fill(P5.red).offset(x: 3, y: 4)
          P5Slant(slant: 0.035).fill(.white)
        }
      }
      .rotationEffect(.degrees(selected ? -1.5 : 0))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .keyboardShortcut(KeyEquivalent(shortcut), modifiers: .command)
    .accessibilityAddTraits(selected ? .isSelected : [])
    .accessibilityIdentifier("main-nav-\(page.id)")
  }
}

/// 独立订阅各业务 Store 的计数徽章，避免后台提醒/邮件/摘要计数变化时重绘整条 9 项侧边栏。
private struct SidebarNavBadge: View {
  let page: Page
  let selected: Bool
  @Environment(AppStore.self) private var store

  var body: some View {
    switch page {
    case .attention:
      HStack(spacing: 4) {
        P5SplitTodoBadge(
          todayCount: store.remindersStore.watchedTodayCount,
          totalCount: store.remindersStore.watchedIncompleteCount,
          fontSize: 8.8,
          horizontalPadding: 3.6,
          verticalPadding: 1.8,
          onDarkBackground: !selected
        )
        let focusCount = store.totalNotchFocusCount
        if focusCount > 0 {
          Text(verbatim: "\(focusCount)")
            .font(P5.numeral(12.5))
            .foregroundStyle(P5.red)
            .fixedSize()
        }
      }
    case .mail:
      let deferredCount = store.mailStore.deferredMails.count
      if deferredCount > 0 {
        Text(verbatim: "\(deferredCount)")
          .font(P5.numeral(13))
          .foregroundStyle(P5.red)
          .fixedSize()
      }
    case .reminders:
      let allIncomplete = store.remindersStore.smartCounts[.all] ?? 0
      if allIncomplete > 0 {
        Text(verbatim: "\(allIncomplete)")
          .font(P5.numeral(13))
          .foregroundStyle(P5.red)
          .fixedSize()
      }
    default:
      EmptyView()
    }
  }
}

private struct SidebarStatus: View {
  @Environment(AppStore.self) private var store
  var body: some View {
    VStack(alignment: .leading, spacing: 9) {
      Rectangle().fill(.white.opacity(0.15)).frame(height: 1).padding(.bottom, 7)
      HStack(spacing: 8) {
        Circle().fill(store.running ? P5.statusDotGreen : P5.grey).frame(width: 5, height: 5)
        Text(store.running ? "监听中" : "监听已暂停").font(.system(size: 11, weight: .medium))
      }.foregroundStyle(.white.opacity(0.85))
      Text("白名单 \(store.preferences.selectedGroups.count) 个群")
        .font(.system(size: 10)).foregroundStyle(.white.opacity(0.45))
    }.padding(20)
  }
}

struct StatusFooter: View {
  @Environment(AppStore.self) private var store
  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "checkmark.shield").font(.system(size: 10))
      Text(store.streamStatus).lineLimit(1).help(store.streamStatus)
      if store.running { Text("· " + store.decisionStatus).lineLimit(1).help(store.decisionStatus) }
      Spacer(minLength: 16)
      Text("已阅仅在群岛生效").fixedSize()
      if let time = store.lastSync {
        Text("同步于 \(time.formatted(date: .omitted, time: .shortened))").fixedSize()
      }
    }.font(.system(size: 10)).foregroundStyle(P5.secondary)
      .padding(.horizontal, 16).frame(height: 30).background(P5.mainPaper)
      .overlay(alignment: .top) { Rectangle().fill(P5.ink.opacity(0.15)).frame(height: 1) }
  }
}

/// 复用既有的新关注阶段，不增加消息监听或额外定时器。
/// 开启系统「减少动态效果」时仍静态展示提示，仅关闭飞入位移动画。
struct MainAttentionArrival: View {
  @Environment(AppStore.self) private var store
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  var body: some View {
    let visible = store.activity.phase == .attention && !store.isQuiet
    ZStack {
      if visible {
        Label("新的关注！", systemImage: "sparkle")
          .font(P5.heavy(20)).foregroundStyle(.white)
          .padding(.horizontal, 24).padding(.vertical, 13)
          .background(P5.red, in: P5Slant(slant: 0.07))
          .shadow(color: P5.ink, radius: 0, x: 4, y: 4)
          .rotationEffect(.degrees(-4))
          .transition(reduceMotion ? .identity : .move(edge: .trailing).combined(with: .opacity))
      }
    }
    .animation(reduceMotion ? nil : P5.snap, value: visible)
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}
