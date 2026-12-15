import AppKit
import Observation
import QundaoCore
import SwiftUI

@MainActor @Observable final class LogBrowser {
  var category: DiagnosticCategory?
  var pages: [DiagnosticPage] = []
  var pageIndex = 0
  var pageSize = 50
  var following = true
  var live = true
  private(set) var latestRevision: UInt64 = 0
  private(set) var lastRefresh: Date?
  var loading = false {
    didSet {
      if !loading { resumeLoadingWaiters() }
    }
  }
  var error: String?
  var selected: DiagnosticRecord?

  @ObservationIgnored private var version = UUID()
  @ObservationIgnored private let archive: DiagnosticLogStore
  private var lastRevision: UInt64?
  private var isObserving = false
  @ObservationIgnored private var lastAutoRefreshUptime: TimeInterval = 0
  @ObservationIgnored private var loadingWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

  /// 实时刷新最小冷却间隔：首条新日志 0ms 立即刷新，连续突发写入合并至 150ms 尾部单次读盘。
  @ObservationIgnored private static let liveCoalesceInterval: TimeInterval = 0.15

  init(archive: DiagnosticLogStore = EventLog.shared.diagnostics) {
    self.archive = archive
  }

  var hasNewRecords: Bool {
    if isObserving {
      return lastRevision != latestRevision
    }
    return lastRevision != archive.revision
  }

  var rows: [DiagnosticRecord] {
    pages.indices.contains(pageIndex) ? pages[pageIndex].records : []
  }

  var canNext: Bool {
    pages.indices.contains(pageIndex) && pages[pageIndex].next != nil
  }

  func observeUpdates() async {
    // 先订阅再读取，保证页面打开期间产生的日志也会被接收。
    let updates = archive.updates()
    defer {
      isObserving = false
      resumeLoadingWaiters()
    }
    // 页面重显只恢复订阅；历史页及手动暂停的最新页都保留当前阅读位置。
    if pages.isEmpty { await first() }
    for await revision in updates {
      guard !Task.isCancelled else { break }
      latestRevision = revision
      isObserving = true
      // 手动翻页或筛选正在读盘时，挂起等待其结束再决定更新，避免 50ms 轮询忙等，也不吞掉通知。
      await waitWhileLoading()
      guard !Task.isCancelled else { break }
      guard live && pageIndex == 0 && hasNewRecords else { continue }

      let now = ProcessInfo.processInfo.systemUptime
      let elapsed = now - lastAutoRefreshUptime
      if elapsed < Self.liveCoalesceInterval {
        let remainingNS = UInt64((Self.liveCoalesceInterval - elapsed) * 1_000_000_000)
        try? await Task.sleep(nanoseconds: remainingNS)
        guard !Task.isCancelled else { break }
        await waitWhileLoading()
        guard !Task.isCancelled else { break }
        guard live && pageIndex == 0 && hasNewRecords else { continue }
      }
      lastAutoRefreshUptime = ProcessInfo.processInfo.systemUptime
      await first()
    }
  }

  func first(follow: Bool? = nil) async {
    if let follow, following != follow { following = follow }
    version = UUID()
    let current = version
    let category = category
    let size = pageSize
    let archive = archive
    let revision = archive.revision
    loading = true
    defer { if version == current { loading = false } }
    do {
      let page = try await Task.detached { try archive.page(category: category, limit: size) }.value
      guard version == current, !Task.isCancelled else { return }
      pages = [page]
      pageIndex = 0
      if error != nil { error = nil }
      lastRevision = revision
      if isObserving && latestRevision < revision {
        latestRevision = revision
      }
      lastRefresh = Date()
      if following || selected == nil {
        selected = page.records.first
      }
    } catch {
      if version == current, !Task.isCancelled {
        self.error = error.localizedDescription
      }
    }
  }

  func next() async {
    guard !loading, canNext, let cursor = pages[pageIndex].next else { return }
    if following { following = false }
    if pages.indices.contains(pageIndex + 1) {
      pageIndex += 1
      selected = rows.first
      return
    }
    let current = version
    let category = category
    let size = pageSize
    let archive = archive
    loading = true
    defer { if version == current { loading = false } }
    do {
      let page = try await Task.detached {
        try archive.page(before: cursor, category: category, limit: size)
      }.value
      guard current == version, !Task.isCancelled else { return }
      pages.append(page)
      pageIndex += 1
      selected = rows.first
      if error != nil { error = nil }
    } catch {
      if current == version, !Task.isCancelled {
        self.error = error.localizedDescription
      }
    }
  }

  func previous() {
    guard pageIndex > 0 else { return }
    if following { following = false }
    pageIndex -= 1
    selected = rows.first
  }

  func choose(_ id: UUID?) {
    if following { following = false }
    selected = rows.first { $0.id == id }
  }

  private func waitWhileLoading() async {
    guard loading && !Task.isCancelled else { return }
    let waiterID = UUID()
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        if !loading || Task.isCancelled {
          continuation.resume()
        } else {
          loadingWaiters[waiterID] = continuation
        }
      }
    } onCancel: {
      Task { @MainActor [weak self] in
        if let continuation = self?.loadingWaiters.removeValue(forKey: waiterID) {
          continuation.resume()
        }
      }
    }
  }

  private func resumeLoadingWaiters() {
    guard !loadingWaiters.isEmpty else { return }
    let waiters = loadingWaiters.values
    loadingWaiters.removeAll()
    for continuation in waiters {
      continuation.resume()
    }
  }
}

struct LogsPage: View {
  /// 页面被保留但不可见时停止实时读取日志。
  var active = true
  @Environment(\.controlActiveState) private var controlActiveState
  @State private var browser = LogBrowser()

  var body: some View {
    @Bindable var browser = browser
    VStack(spacing: 0) {
      P5PageHeader(title: "运行日志", subtitle: "每一次读取、判断与摘要，都有迹可循。") {
        HStack(spacing: 10) {
          Button("刷新", systemImage: "arrow.clockwise") { Task { await browser.first() } }
            .disabled(browser.loading)
          Button("打开归档", systemImage: "folder") { NSWorkspace.shared.open(EventLog.shared.directory) }
        }.buttonStyle(P5ButtonStyle(compact: true))
      }
      HStack(spacing: 12) {
        Picker("日志来源", selection: $browser.category) {
          Text("全部来源").tag(Optional<DiagnosticCategory>.none)
          ForEach(DiagnosticCategory.allCases, id: \.self) { Text($0.rawValue).tag(Optional($0)) }
        }.frame(width: 180)
        Toggle("实时刷新", isOn: $browser.live).toggleStyle(.checkbox)
          .help("新日志写入后立即刷新最新页；查看历史分页时提示有新日志")
        Toggle("跟随最新", isOn: Binding(get: { browser.following }, set: { enabled in
          browser.following = enabled
          if enabled { Task { await browser.first(follow: true) } }
        })).toggleStyle(.checkbox)
        if browser.loading { ProgressView().controlSize(.small) }
        Spacer()
      }.controlSize(.small).font(.caption).padding(.horizontal, 20).padding(.vertical, 12)
      HStack(spacing: 6) {
        Image(systemName: "doc.text.magnifyingglass")
        Text("入参和出参包含聊天原文；鉴权密钥已隐藏。按日留档，单文件 10 MB 后继续归档。")
        Spacer()
      }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.bottom, 12)
      if let error = browser.error {
        Text("读取日志失败：\(error)").font(.caption).foregroundStyle(P5.red).padding(8)
      }
      Divider()
      HSplitView {
        logList.frame(minWidth: 245, idealWidth: 290, maxWidth: 320)
        Group {
          if let item = browser.selected {
            LogDetail(record: item)
          } else {
            P5EmptyState(
              title: "选择一条日志",
              message: "开始监听或测试连接后，入参和出参会在这里显示。",
              systemImage: "doc.text"
            )
          }
        }.frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
      }
      Divider()
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 12) {
          Text(browser.live ? (browser.following ? "● 实时刷新并跟随最新" : "● 实时刷新 · 保持当前详情") : "实时刷新已暂停")
            .foregroundStyle(browser.live ? P5.memoGreen : .secondary)
          Spacer(minLength: 0)
          if let time = browser.lastRefresh {
            Text("更新于 \(time.formatted(date: .omitted, time: .standard))").foregroundStyle(.secondary)
          }
        }
        HStack(spacing: 10) {
          if browser.hasNewRecords {
            Button("有新日志") { Task { await browser.first(follow: true) } }
              .disabled(browser.loading)
          }
          Spacer()
          Picker("每页", selection: $browser.pageSize) {
            Text("25 条 / 页").tag(25); Text("50 条 / 页").tag(50); Text("100 条 / 页").tag(100)
          }.labelsHidden().frame(width: 105)
          Button("上一页") { browser.previous() }.disabled(browser.pageIndex == 0 || browser.loading)
          Text("第 \(browser.pageIndex + 1) 页 · \(browser.rows.count) 条").monospacedDigit()
          Button("下一页") { Task { await browser.next() } }.disabled(!browser.canNext || browser.loading)
          Button("回到最新") { Task { await browser.first(follow: true) } }.disabled(browser.loading)
        }.buttonStyle(P5ButtonStyle(compact: true))
      }.font(.caption).controlSize(.small).padding(14).background(P5.mainPaper)
    }
    .task(id: active) { if active { await browser.observeUpdates() } }
    .onChange(of: browser.live) { _, enabled in
      if enabled && browser.pageIndex == 0 { Task { await browser.first() } }
    }
    .onChange(of: browser.category) { _, _ in Task { await browser.first(follow: true) } }
    .onChange(of: browser.pageSize) { _, _ in Task { await browser.first(follow: true) } }
  }

  private var logList: some View {
    ScrollViewReader { proxy in
      List(selection: Binding(get: { browser.selected?.id }, set: { browser.choose($0) })) {
        ForEach(browser.rows) { item in
          let selected = browser.selected?.id == item.id && controlActiveState != .inactive
          VStack(alignment: .leading, spacing: 6) {
            HStack {
              P5Badge(text: item.category.rawValue, color: P5.ink)
              Spacer()
              Text(item.date, format: .dateTime.hour().minute().second()).font(.caption2).monospacedDigit()
            }.foregroundStyle(selected ? .white.opacity(0.8) : P5.secondary)
            Label(item.event, systemImage: item.error.isEmpty ? "doc.text" : "exclamationmark.circle")
              .font(.system(size: 12, weight: .medium))
              .foregroundStyle(selected ? .white : (item.error.isEmpty ? P5.ink : .orange))
              .lineLimit(1)
            HStack(spacing: 8) {
              if let status = item.statusCode { Text("HTTP \(status)") }
              if let duration = item.durationMS { Text("\(duration) ms") }
              Text(String(item.correlationID.prefix(8)))
            }.font(.system(size: 10, design: .monospaced))
              .foregroundStyle(selected ? .white.opacity(0.8) : P5.secondary)
          }.padding(.vertical, 8).tag(item.id).id(item.id)
        }
      }
      .listStyle(.inset)
      .scrollContentBackground(.hidden)
      .background(P5.mainPaper)
      .overlay {
        if browser.rows.isEmpty && !browser.loading {
          P5EmptyState(
            title: "暂无日志",
            message: "该来源尚未产生记录。",
            systemImage: "doc.text"
          )
        }
      }
      .onChange(of: browser.rows.first?.id) { _, id in
        if browser.following, let id { proxy.scrollTo(id, anchor: .top) }
      }
      .onChange(of: browser.following) { _, enabled in
        if enabled, let id = browser.rows.first?.id { proxy.scrollTo(id, anchor: .top) }
      }
      .onChange(of: browser.pageIndex) { _, _ in
        if let id = browser.rows.first?.id { proxy.scrollTo(id, anchor: .top) }
      }
      // 鼠标滚轮浏览列表时仅在首次脱离跟随时置为 false，彻底阻断 120Hz 滚动期间的重复状态广播。
      .background(
        LogScrollObserver(isFollowing: browser.following) {
          if browser.following { browser.following = false }
        }
      )
    }
  }
}

private struct LogDetail: View {
  let record: DiagnosticRecord
  @State private var tab = 0
  @State private var copied = false
  @State private var readable = true
  @State private var wrap = true

  private struct FormatKey: Equatable, Hashable {
    let recordID: UUID
    let tab: Int
    let readable: Bool
  }

  @State private var displayedText = ""
  @State private var formatting = false
  @State private var formatCache: [FormatKey: String] = [:]
  @State private var cacheOrder: [FormatKey] = []

  private var currentKey: FormatKey {
    FormatKey(recordID: record.id, tab: tab, readable: readable)
  }

  private func rawText(for selectedTab: Int) -> String {
    switch selectedTab {
    case 0: return record.input.isEmpty ? "本条记录没有入参。" : record.input
    case 1: return record.output.isEmpty ? "本条记录没有出参，请通过关联编号查看对应完成或失败记录。" : record.output
    default: return record.error.isEmpty ? "无错误。" : record.error
    }
  }

  var body: some View {
    let key = currentKey
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Text(record.event).font(P5.heavy(16))
          Spacer()
          if formatting {
            ProgressView().controlSize(.mini)
          }
          Text(record.category.rawValue).font(.caption).foregroundStyle(.secondary)
        }
        Text(record.date.formatted(date: .numeric, time: .standard)).font(.caption).foregroundStyle(.secondary)
        Text("关联编号：\(record.correlationID)").font(.caption.monospaced()).textSelection(.enabled)
        if !record.scope.isEmpty {
          Text(record.scope).font(.caption).textSelection(.enabled).lineLimit(2).help(record.scope)
        }
        HStack {
          Picker("详情视角", selection: $tab) {
            Text("入参").tag(0); Text("出参").tag(1); Text("错误").tag(2)
          }.pickerStyle(.segmented).labelsHidden()
          Button(copied ? "已复制" : "复制内容") {
            let textToCopy = displayedText.isEmpty ? rawText(for: tab) : displayedText
            P5Clipboard.copy(textToCopy)
            copied = true
          }.controlSize(.small)
        }
        HStack(spacing: 16) {
          Toggle("展开内嵌 JSON", isOn: $readable)
          Toggle("自动换行", isOn: $wrap)
        }.toggleStyle(.checkbox).font(.caption)
      }.padding(16)
      Divider()
      LogTextView(text: displayedText, wrap: wrap)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(P5.ink)
    }
    .task(id: key) {
      copied = false
      if let cached = formatCache[key] {
        formatting = false
        displayedText = cached
        return
      }
      let raw = rawText(for: key.tab)
      if !key.readable || raw.utf8.count < 2_048 {
        let resolved = key.readable ? DiagnosticRecord.readableText(raw) : raw
        storeCached(resolved, for: key)
        formatting = false
        displayedText = resolved
        return
      }
      // 超长 JSON 在后台脱离主线程展开美化，先立即呈现原始文本或上一帧避免白屏与主线程卡顿。
      if displayedText.isEmpty || cacheOrder.last?.recordID != key.recordID {
        displayedText = raw
      }
      formatting = true
      let formatted = await Task.detached(priority: .userInitiated) {
        DiagnosticRecord.readableText(raw)
      }.value
      guard !Task.isCancelled else { return }
      storeCached(formatted, for: key)
      formatting = false
      displayedText = formatted
    }
  }

  private func storeCached(_ value: String, for key: FormatKey) {
    if formatCache[key] == nil {
      if cacheOrder.count >= 16, let oldest = cacheOrder.first {
        cacheOrder.removeFirst()
        formatCache.removeValue(forKey: oldest)
      }
      cacheOrder.append(key)
    }
    formatCache[key] = value
  }
}

/// 原生只读 `NSTextView` 日志阅读器：开启 `allowsNonContiguousLayout` 非连续视口排版，
/// 即使单条入参/出参长达十余万字符也能保持毫秒级挂载与满帧滚动。
private struct LogTextView: NSViewRepresentable {
  let text: String
  let wrap: Bool

  private static let inkColor = NSColor(srgbRed: 0.067, green: 0.067, blue: 0.067, alpha: 1)
  private static let textColor = NSColor(calibratedWhite: 1.0, alpha: 0.88)
  private static let monoFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
  private static let paragraphStyle: NSParagraphStyle = {
    let style = NSMutableParagraphStyle()
    style.lineSpacing = 5
    return style
  }()

  final class Coordinator {
    var lastText: String?
    var lastWrap: Bool?
  }

  func makeCoordinator() -> Coordinator {
    Coordinator()
  }

  func makeNSView(context: Context) -> NSScrollView {
    let scrollView = NSScrollView()
    scrollView.drawsBackground = true
    scrollView.backgroundColor = Self.inkColor
    scrollView.borderType = .noBorder
    scrollView.hasVerticalScroller = true
    scrollView.autohidesScrollers = true

    let textStorage = NSTextStorage()
    let layoutManager = NSLayoutManager()
    layoutManager.allowsNonContiguousLayout = true
    textStorage.addLayoutManager(layoutManager)

    let textContainer = NSTextContainer(containerSize: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
    textContainer.lineFragmentPadding = 0
    layoutManager.addTextContainer(textContainer)

    let textView = NSTextView(frame: .zero, textContainer: textContainer)
    textView.isEditable = false
    textView.isSelectable = true
    textView.isRichText = false
    textView.importsGraphics = false
    textView.allowsUndo = false
    textView.isAutomaticQuoteSubstitutionEnabled = false
    textView.isAutomaticLinkDetectionEnabled = false
    textView.isAutomaticTextReplacementEnabled = false
    textView.isAutomaticSpellingCorrectionEnabled = false
    textView.drawsBackground = true
    textView.backgroundColor = Self.inkColor
    textView.insertionPointColor = .white
    textView.textContainerInset = NSSize(width: 16, height: 16)
    textView.minSize = NSSize(width: 0, height: 0)
    textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    textView.isVerticallyResizable = true
    textView.autoresizingMask = [.width]

    let attributes: [NSAttributedString.Key: Any] = [
      .font: Self.monoFont,
      .foregroundColor: Self.textColor,
      .paragraphStyle: Self.paragraphStyle,
    ]
    textView.typingAttributes = attributes

    scrollView.documentView = textView
    applyWrap(wrap, to: scrollView, textView: textView)
    applyText(text, to: textView, scrollView: scrollView)
    context.coordinator.lastText = text
    context.coordinator.lastWrap = wrap
    return scrollView
  }

  func updateNSView(_ scrollView: NSScrollView, context: Context) {
    guard let textView = scrollView.documentView as? NSTextView else { return }
    if context.coordinator.lastWrap != wrap {
      context.coordinator.lastWrap = wrap
      applyWrap(wrap, to: scrollView, textView: textView)
    }
    if context.coordinator.lastText != text {
      context.coordinator.lastText = text
      applyText(text, to: textView, scrollView: scrollView)
    }
  }

  private func applyWrap(_ wrap: Bool, to scrollView: NSScrollView, textView: NSTextView) {
    guard let container = textView.textContainer else { return }
    scrollView.hasHorizontalScroller = !wrap
    if wrap {
      let contentWidth = max(120, scrollView.contentSize.width)
      textView.isHorizontallyResizable = false
      textView.autoresizingMask = [.width]
      textView.frame.size.width = contentWidth
      container.widthTracksTextView = true
      container.containerSize = NSSize(
        width: max(0, contentWidth - textView.textContainerInset.width * 2),
        height: CGFloat.greatestFiniteMagnitude
      )
    } else {
      textView.isHorizontallyResizable = true
      textView.autoresizingMask = []
      container.widthTracksTextView = false
      container.containerSize = NSSize(
        width: CGFloat.greatestFiniteMagnitude,
        height: CGFloat.greatestFiniteMagnitude
      )
    }
    textView.needsLayout = true
  }

  private func applyText(_ value: String, to textView: NSTextView, scrollView: NSScrollView) {
    let attributes: [NSAttributedString.Key: Any] = [
      .font: Self.monoFont,
      .foregroundColor: Self.textColor,
      .paragraphStyle: Self.paragraphStyle,
    ]
    textView.textStorage?.setAttributedString(NSAttributedString(string: value, attributes: attributes))
    scrollView.contentView.scroll(to: .zero)
    scrollView.reflectScrolledClipView(scrollView.contentView)
  }
}

/// 仅观察日志列表范围的滚轮，不拦截系统滚动事件；非跟随态立即短路，零重复回调。
private struct LogScrollObserver: NSViewRepresentable {
  var isFollowing: Bool
  var onScroll: () -> Void
  func makeNSView(context: Context) -> ObserverView {
    ObserverView(isFollowing: isFollowing, onScroll: onScroll)
  }
  func updateNSView(_ view: ObserverView, context: Context) {
    view.isFollowing = isFollowing
    view.onScroll = onScroll
  }
  final class ObserverView: NSView {
    var isFollowing: Bool
    var onScroll: () -> Void
    private var monitor: Any?
    init(isFollowing: Bool, onScroll: @escaping () -> Void) {
      self.isFollowing = isFollowing
      self.onScroll = onScroll
      super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError("不使用归档初始化") }
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
      guard window != nil else { return }
      monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
        if let self,
           self.isFollowing,
           event.window === self.window,
           self.bounds.contains(self.convert(event.locationInWindow, from: nil)),
           event.scrollingDeltaY != 0 {
          self.isFollowing = false
          self.onScroll()
        }
        return event
      }
    }
    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  }
}
