import AppKit
import QundaoCore
import SwiftUI

struct ContentView: View {
  @Environment(AppStore.self) var store
  var body: some View {
    VStack(spacing: 0) {
      MainTitlebar()
      HStack(spacing: 0) {
        MainSidebar()
        VStack(spacing: 0) {
          MainErrorBannerHost()
          ActivePageHost().frame(maxWidth: .infinity, maxHeight: .infinity)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
      }
      StatusFooter()
    }
    .frame(minWidth: 940, minHeight: 620)
    .background(P5.mainPaper).foregroundStyle(P5.ink).tint(P5.red)
    .buttonStyle(P5ButtonStyle()).preferredColorScheme(.light)
    .overlay(alignment: .topTrailing) { MainAttentionArrival().padding(.top, 48).padding(.trailing, 24) }
    .ignoresSafeArea(.container, edges: .top)
    .modifier(AttentionDetailSheetModifier())
  }
}

/// 独立订阅 `store.error` 的 P5 黄黑警戒横幅，错误状态变化不触发全窗口树重绘。
private struct MainErrorBannerHost: View {
  @Environment(AppStore.self) private var store
  var body: some View {
    if let error = store.error {
      P5HazardBanner(tag: "运行提示", message: error) {
        Button {
          store.page = .logs
        } label: {
          Text("查看日志")
            .font(.system(size: 10.5, weight: .black))
            .foregroundStyle(P5.ink)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(P5.warn, in: P5Slant(slant: 0.06))
        }
        .buttonStyle(.plain)

        Button {
          store.error = nil
        } label: {
          Image(systemName: "xmark")
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(.white.opacity(0.75))
            .frame(width: 22, height: 22)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("关闭提示")
      }
    }
  }
}

/// 独立订阅 `store.page`，切页时仅驱动 `PageHost` 挂卸页面宿主。
private struct ActivePageHost: View {
  @Environment(AppStore.self) private var store
  var body: some View {
    PageHost(page: store.page)
  }
}

/// 独立订阅 `store.detail`，弹窗开关不牵连主窗口框架重算。
private struct AttentionDetailSheetModifier: ViewModifier {
  @Environment(AppStore.self) private var store
  func body(content: Content) -> some View {
    content.sheet(item: Bindable(store).detail) { item in
      AttentionDetail(item: item).environment(store)
    }
  }
}

/// 主窗口页面容器：每个页面首次访问时创建独立的 NSHostingView，之后只挂上 / 卸下，不重建。
/// SwiftUI 的 opacity(0) 会把隐藏页面的 AppKit 子视图摘下、显示时重新挂载，整棵表格和文字要重新排版；
/// 这里保留宿主和状态，仅将当前页面挂到窗口，隐藏页不参与排版。
private struct PageHost: NSViewRepresentable {
  let page: Page
  @Environment(AppStore.self) private var store
  func makeNSView(context: Context) -> PageContainerView { PageContainerView(store: store) }
  func updateNSView(_ view: PageContainerView, context: Context) { view.show(page) }
}

final class PageContainerView: NSView {
  private let store: AppStore
  private var hosts: [Page: NSView] = [:]
  private var current: Page?
  private var prewarmTask: Task<Void, Never>?
  /// 让各页面知道自己是否可见：隐藏页面暂停实时任务，重新显示时刷新输入框。
  @MainActor @Observable final class Visibility { var active: Page? }
  private let visibility = Visibility()

  init(store: AppStore) {
    self.store = store
    super.init(frame: .zero)
    wantsLayer = true
    clipsToBounds = true
  }

  required init?(coder: NSCoder) { fatalError("不使用归档初始化") }

  deinit {
    prewarmTask?.cancel()
  }

  @MainActor func show(_ page: Page) {
    guard page != current else { return }
    let first = current == nil
    makeHost(page)
    guard let host = hosts[page] else { return }
    if host.frame != bounds { host.frame = bounds }
    host.isHidden = false
    host.alphaValue = 1
    if host.superview !== self { addSubview(host) }
    // 隐藏页面从窗口卸下（对象与 SwiftUI 状态保留）：仍挂在窗口里的宿主会随日志刷新、状态变化
    // 参与每帧排版与渲染，真实触控板滚动时与当前页抢主线程。重新挂回不重建视图树。
    for (key, other) in hosts where key != page && other.superview != nil { other.removeFromSuperview() }
    current = page
    visibility.active = page
    if first { prewarm() } else { PerfProbe.pageSwitch(to: page.rawValue) }
  }

  /// 首屏显示后，空闲时逐个预建其余页面（每次一个，间隔让出主线程）：临时挂到最底层完成首次排版与渲染，再卸下。
  @MainActor private func prewarm() {
    prewarmTask?.cancel()
    prewarmTask = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 1_500_000_000)
      for page in Page.allCases {
        guard !Task.isCancelled, let self else { return }
        guard self.hosts[page] == nil else { continue }
        self.makeHost(page)
        if let host = self.hosts[page], self.current != page {
          let targetBounds = self.bounds.width > 1 && self.bounds.height > 1
            ? self.bounds
            : NSRect(x: 0, y: 0, width: 740, height: 550)
          host.alphaValue = 0
          host.frame = targetBounds
          self.addSubview(host, positioned: .below, relativeTo: nil)
          host.layoutSubtreeIfNeeded()
          host.displayIfNeeded()
          try? await Task.sleep(nanoseconds: 50_000_000)
          guard !Task.isCancelled else {
            host.alphaValue = 1
            if self.current != page { host.removeFromSuperview() }
            return
          }
          host.alphaValue = 1
          if self.current != page { host.removeFromSuperview() }
        }
        try? await Task.sleep(nanoseconds: 250_000_000)
      }
    }
  }

  override func layout() {
    super.layout()
    if let current, let host = hosts[current], host.frame != bounds { host.frame = bounds }
  }

  @MainActor private func makeHost(_ page: Page) {
    if hosts[page] == nil {
      let host: NSView
      switch page {
      case .rules, .appearance, .connection:
        let headerView = AnyView(
          SettingsHeaderRoot(page: page)
            .environment(store)
            .tint(P5.red)
            .foregroundStyle(P5.ink)
            .buttonStyle(P5ButtonStyle())
            .environment(\.colorScheme, .light)
        )
        let bodyView = AnyView(
          PageRoot(page: page, visibility: visibility)
            .environment(store)
            .tint(P5.red)
            .foregroundStyle(P5.ink)
            .buttonStyle(P5ButtonStyle())
            .environment(\.colorScheme, .light)
        )
        host = SettingsPageHostView(header: headerView, content: bodyView)
      default:
        let root = AnyView(
          PageRoot(page: page, visibility: visibility)
            .environment(store)
            .tint(P5.red)
            .foregroundStyle(P5.ink)
            .buttonStyle(P5ButtonStyle())
            .environment(\.colorScheme, .light)
        )
        let hosting = NSHostingView(rootView: root)
        hosting.sizingOptions = []
        // 页面宿主位于详情栏内部，由外层 SwiftUI 处理工具栏安全区。
        hosting.safeAreaRegions = []
        host = hosting
      }
      // 不用约束：拖动窗口时只给可见页面设置尺寸，隐藏页面在显示前再调整，避免全部页面跟着重新排版。
      host.wantsLayer = true
      host.clipsToBounds = true
      host.translatesAutoresizingMaskIntoConstraints = true
      host.autoresizingMask = []
      host.frame = bounds
      hosts[page] = host
    }
  }
}

private struct SettingsHeaderRoot: View {
  let page: Page
  @Environment(AppStore.self) private var store

  private var subtitle: String {
    switch page {
    case .rules:
      return "让与你有关的消息，准确地找到你。"
    case .appearance:
      return "把关注留在眼前，让提醒与后台机能巡检恰到好处。"
    default:
      return "连接消息来源，选择适合你的模型。"
    }
  }

  var body: some View {
    P5PageHeader(title: page.rawValue, subtitle: subtitle) {
      if page == .appearance {
        HStack(spacing: 8) {
          Button(store.pulseAlertStore.isChecking ? "巡检中…" : "立即机能巡检") {
            Task { await store.pulseAlertStore.checkOnce(manual: true) }
          }
          .buttonStyle(P5ButtonStyle(compact: true))
          .disabled(store.pulseAlertStore.isChecking)

          Button("预览刘海") {
            NotchController.shared?.expand(pin: true)
          }
          .buttonStyle(P5ButtonStyle(kind: .primary, compact: true))
        }
      }
    }
  }
}

private struct PageRoot: View {
  let page: Page
  let visibility: PageContainerView.Visibility
  @Environment(AppStore.self) private var store
  var body: some View {
    let active = visibility.active == page
    content(active: active).environment(\.pageActive, active)
  }
  @ViewBuilder private func content(active: Bool) -> some View {
    switch page {
    case .attention: AttentionPage()
    case .mail:
      MailTodoPage(
        mailStore: store.mailStore,
        remindersStore: store.remindersStore,
        onInspectReminder: { reminderID in
          store.inspectReminder(reminderID)
        }
      )
    case .reminders:
      RemindersManagementPage(store: store.remindersStore)
    case .summary: SummaryPage()
    case .groups: GroupsPage()
    case .logs: LogsPage(active: active)
    default:
      // 偏好设置页顶栏已固定在 SettingsPageHostView 上半部分，此处仅承载下半部分可滚动设置卡片。
      VStack(alignment: .leading, spacing: 20) {
        switch page {
        case .rules: RulesPage()
        case .appearance: AppearancePage()
        case .connection: ConnectionPage()
        default: EmptyView()
        }
      }
      .padding(.horizontal, 28)
      .padding(.top, 22)
      .padding(.bottom, 30)
      .frame(maxWidth: 1240, alignment: .leading)
      .frame(maxWidth: .infinity, alignment: .top)
      .background(P5.mainPaper)
    }
  }
}

private struct PageActiveKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
  /// 页面是否为当前可见页；保留的隐藏页面据此暂停实时任务或在重新显示时刷新。
  var pageActive: Bool {
    get { self[PageActiveKey.self] }
    set { self[PageActiveKey.self] = newValue }
  }
}

/// 系统通知点击唤起的关注原文弹窗：对齐 `SourceTranscriptSheet` 统一阅读视觉与账号隔离，
/// 按修订号单次合并已保存摘要证据与附近消息缓存，避免在 `body` 每次重绘时全表扫描。
struct AttentionDetail: View {
  @Environment(AppStore.self) var store
  @Environment(\.dismiss) var dismiss
  let item: Attention

  @State private var transcriptMessages: [Message] = []
  @State private var lastRevisionKey = ""

  var body: some View {
    let revKey = "\(item.id)|\(store.messagesRevision)|\(store.digestsRevision)"
    VStack(spacing: 0) {
      HStack(spacing: 10) {
        VStack(alignment: .leading, spacing: 4) {
          Text(item.groupName).font(P5.heavy(20))
          Text("\(item.title) · \(transcriptMessages.count) 条上下文原文")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Spacer()
        Button("前往关注流") {
          store.page = .attention
          store.attentionGroupID = item.message.groupID
          dismiss()
        }
        .buttonStyle(P5ButtonStyle(compact: true))
        Button("关闭", systemImage: "xmark") { dismiss() }
          .keyboardShortcut(.cancelAction)
          .buttonStyle(P5ButtonStyle(compact: true))
      }
      .padding(22)
      .background(P5.mainPaper)

      Rectangle().fill(P5.ink).frame(height: 2)

      ChatTranscript(
        messages: transcriptMessages,
        selfID: store.activeAccount?.subjectID ?? "",
        highlightedID: item.message.id,
        groupName: item.groupName,
        onBeforeInspect: { dismiss() }
      )

      if !item.reason.isEmpty {
        HStack(spacing: 6) {
          Image(systemName: "link").foregroundStyle(P5.red)
          Text(item.reason).lineLimit(2).help(item.reason)
          Spacer(minLength: 0)
        }
        .font(.caption)
        .foregroundStyle(P5.secondary)
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(P5.paper)
      }

      Divider()

      HStack(spacing: 10) {
        Button("已阅", systemImage: "checkmark") {
          store.resolve(item)
          dismiss()
        }
        .buttonStyle(P5ButtonStyle(kind: .primary, compact: true))
        .help("仅标记群岛内容已阅，不改变微信未读")

        WeChatMemoActionButton(
          seed: store.memoSeed(for: item),
          compact: true,
          onBeforeInspect: { dismiss() }
        )

        Button("稍后提醒") {
          store.snooze(item)
          dismiss()
        }
        .buttonStyle(P5ButtonStyle(compact: true))

        Button("复制原文") {
          P5Clipboard.copy(item.message.text)
        }
        .buttonStyle(P5ButtonStyle(compact: true))

        Spacer(minLength: 4)

        Label("已阅仅在群岛生效", systemImage: "checkmark.shield")
          .font(.caption2)
          .foregroundStyle(P5.secondary)
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 13)
      .background(P5.mainPaper)
    }
    .frame(width: 640, height: 560)
    .background(P5.mainPaper)
    .tint(P5.red)
    .foregroundStyle(P5.ink)
    .preferredColorScheme(.light)
    .onAppear {
      rebuildTranscriptIfNeeded(revKey: revKey)
    }
    .onChange(of: revKey) { _, newKey in
      rebuildTranscriptIfNeeded(revKey: newKey)
    }
    .onChange(of: store.preferences.accountID) { _, newAccount in
      if newAccount != item.message.accountID {
        store.detail = nil
        dismiss()
      }
    }
  }

  private func rebuildTranscriptIfNeeded(revKey: String) {
    guard revKey != lastRevisionKey else { return }
    lastRevisionKey = revKey

    var byKey: [String: Message] = [item.message.key: item.message]
    for msg in store.cachedMessages
    where msg.accountID == item.message.accountID
      && msg.groupID == item.message.groupID
      && abs(msg.timestamp - item.message.timestamp) < 300_000
    {
      byKey[msg.key] = msg
    }
    for digest in store.digests
    where digest.accountID == item.message.accountID
      && digest.groupID == item.message.groupID
      && digest.evidence.contains(where: { $0.id == item.message.id })
    {
      for msg in digest.evidence {
        byKey[msg.key] = msg
      }
    }
    transcriptMessages = byKey.values.sorted { $0.timestamp < $1.timestamp }
  }
}

/// 偏好设置页双段宿主：上半部分固定 `P5PageHeader` 页眉不随滚动消失，下半部分由 AppKit `SettingsScrollView` 独立流畅滚动。
final class SettingsPageHostView: NSView {
  private final class HeaderHeightSink { weak var target: SettingsPageHostView? }
  private let headerHost: NSHostingView<AnyView>
  private let scrollView: SettingsScrollView
  private var headerHeight: CGFloat = 104

  override var isFlipped: Bool { true }

  init(header: AnyView, content: AnyView) {
    let sink = HeaderHeightSink()
    let measuredHeader = AnyView(
      header
        .fixedSize(horizontal: false, vertical: true)
        .background(GeometryReader { proxy in
          Color.clear
            .onAppear { sink.target?.headerMeasured(proxy.size.height) }
            .onChange(of: proxy.size.height) { _, height in sink.target?.headerMeasured(height) }
        })
        .frame(maxWidth: .infinity, alignment: .topLeading)
    )
    headerHost = NSHostingView(rootView: measuredHeader)
    headerHost.sizingOptions = []
    headerHost.safeAreaRegions = []
    headerHost.translatesAutoresizingMaskIntoConstraints = true

    scrollView = SettingsScrollView(content: content)
    scrollView.translatesAutoresizingMaskIntoConstraints = true

    super.init(frame: .zero)
    sink.target = self
    wantsLayer = true
    clipsToBounds = true
    addSubview(scrollView)
    addSubview(headerHost)
  }

  required init?(coder: NSCoder) { fatalError("不使用归档初始化") }

  private func headerMeasured(_ height: CGFloat) {
    guard height > 20, abs(height - headerHeight) > 0.5 else { return }
    headerHeight = height
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let w = bounds.width
    let h = min(bounds.height, max(72, headerHeight))
    let targetHeaderFrame = NSRect(x: 0, y: 0, width: w, height: h)
    if headerHost.frame != targetHeaderFrame {
      headerHost.frame = targetHeaderFrame
    }
    let targetScrollFrame = NSRect(x: 0, y: h, width: w, height: max(0, bounds.height - h))
    if scrollView.frame != targetScrollFrame {
      scrollView.frame = targetScrollFrame
    }
  }
}

/// 偏好设置页的滚动容器：AppKit 滚动视图 + 按内容高度定尺寸的 SwiftUI 文档视图。
/// SwiftUI ScrollView 每滚动一帧都会通知视图图更新，整页重新排版、测量文字，惯性滚动时掉帧；
/// 这里滚动只移动 clip view，文档视图尺寸不变，SwiftUI 不参与。宽度变化时内容重排并回报新高度。
final class SettingsScrollView: NSScrollView {
  private static let paperNSColor = NSColor(srgbRed: 0.953, green: 0.945, blue: 0.922, alpha: 1)
  private final class HeightSink { weak var target: SettingsScrollView? }
  private let document: NSHostingView<AnyView>
  private var contentHeight: CGFloat = 0
  init(content: AnyView) {
    let sink = HeightSink()
    let measured = AnyView(
      content
        .fixedSize(horizontal: false, vertical: true)
        .background(GeometryReader { proxy in
          Color.clear
            .onAppear { sink.target?.contentMeasured(proxy.size.height) }
            .onChange(of: proxy.size.height) { _, height in sink.target?.contentMeasured(height) }
        })
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading))
    document = NSHostingView(rootView: measured)
    document.sizingOptions = []
    // 关键：滚动时 AppKit 每帧移动文档视图原点，NSHostingView 默认把它当作安全区变化，
    // 触发整个视图图更新（含隐藏页面的弹出菜单、侧边栏列表与辅助功能文字解析），真实触控板滚动严重掉帧。
    // 文档视图在滚动视图内部，不需要安全区。
    document.safeAreaRegions = []
    document.translatesAutoresizingMaskIntoConstraints = true
    super.init(frame: .zero)
    sink.target = self
    drawsBackground = true
    backgroundColor = Self.paperNSColor
    borderType = .noBorder
    hasVerticalScroller = true
    autohidesScrollers = true
    contentView.drawsBackground = true
    contentView.backgroundColor = Self.paperNSColor
    documentView = document
  }
  required init?(coder: NSCoder) { fatalError("不使用归档初始化") }
  private func contentMeasured(_ height: CGFloat) {
    guard height > 1, abs(height - contentHeight) > 0.5 else { return }
    contentHeight = height
    needsLayout = true
  }
  override func layout() {
    super.layout()
    let size = contentView.bounds.size
    let frame = NSRect(x: 0, y: 0, width: size.width, height: max(contentHeight, size.height))
    if document.frame != frame { document.frame = frame }
  }
}
