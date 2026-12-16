import AppKit
import Observation
import QundaoCore
import SwiftUI

@MainActor @Observable final class LogBrowser {
  var category: DiagnosticCategory?
  var searchQuery: String = ""
  var onlyErrors: Bool = false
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

  var hasActiveLocalFilter: Bool {
    onlyErrors || !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  var pageErrorCount: Int {
    rows.reduce(0) { acc, item in
      acc + (Self.isErrorRecord(item) ? 1 : 0)
    }
  }

  var filteredRows: [DiagnosticRecord] {
    let source = rows
    let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    guard onlyErrors || !trimmedQuery.isEmpty else { return source }
    return source.filter { item in
      if onlyErrors && !Self.isErrorRecord(item) {
        return false
      }
      guard !trimmedQuery.isEmpty else { return true }
      if item.event.localizedCaseInsensitiveContains(trimmedQuery)
        || item.correlationID.localizedCaseInsensitiveContains(trimmedQuery)
        || item.scope.localizedCaseInsensitiveContains(trimmedQuery)
        || item.category.rawValue.localizedCaseInsensitiveContains(trimmedQuery)
        || item.error.localizedCaseInsensitiveContains(trimmedQuery)
      {
        return true
      }
      if let status = item.statusCode, "\(status)".contains(trimmedQuery) {
        return true
      }
      if item.output.utf8.count <= 4_096, item.output.localizedCaseInsensitiveContains(trimmedQuery) {
        return true
      }
      return false
    }
  }

  static func isErrorRecord(_ item: DiagnosticRecord) -> Bool {
    if !item.error.isEmpty { return true }
    if let code = item.statusCode, code >= 400 { return true }
    return false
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
        selected = filteredRows.first ?? page.records.first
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
      selected = filteredRows.first ?? rows.first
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
      selected = filteredRows.first ?? rows.first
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
    selected = filteredRows.first ?? rows.first
  }

  func choose(_ id: UUID?) {
    if following { following = false }
    selected = rows.first { $0.id == id }
  }

  func clearLocalFilters() {
    searchQuery = ""
    onlyErrors = false
  }

  func filterByCorrelation(_ correlationID: String) {
    let trimmed = correlationID.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    if searchQuery == trimmed {
      searchQuery = ""
    } else {
      searchQuery = trimmed
    }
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

// MARK: - 类别视觉语义配置

private extension DiagnosticCategory {
  var accentColor: Color {
    switch self {
    case .local:
      return Color(red: 0.05, green: 0.52, blue: 0.43)
    case .jev:
      return Color(red: 0.34, green: 0.25, blue: 0.78)
    case .cpa:
      return P5.red
    case .runtime:
      return Color(red: 0.26, green: 0.30, blue: 0.36)
    }
  }

  var symbolName: String {
    switch self {
    case .local: return "bolt.shield.fill"
    case .jev: return "brain.head.profile"
    case .cpa: return "sparkles.rectangle.stack.fill"
    case .runtime: return "terminal.fill"
    }
  }
}

// MARK: - 运行日志主页面

struct LogsPage: View {
  /// 页面被保留但不可见时停止实时读取日志。
  var active = true
  @State private var browser = LogBrowser()
  @FocusState private var searchFocused: Bool
  @FocusState private var timelineFocused: Bool

  var body: some View {
    @Bindable var browser = browser
    let visibleRows = browser.filteredRows

    VStack(spacing: 0) {
      // 1. 顶部固定 P5 页眉与快捷流控按钮
      P5PageHeader(title: "运行日志", subtitle: "每一次读取、判断与摘要，都有迹可循。") {
        HStack(spacing: 8) {
          liveTogglePill
          followTogglePill

          Button("刷新", systemImage: "arrow.clockwise") {
            Task { await browser.first() }
          }
          .buttonStyle(P5ButtonStyle(compact: true))
          .disabled(browser.loading)

          Button("打开归档", systemImage: "folder") {
            NSWorkspace.shared.open(EventLog.shared.directory)
          }
          .buttonStyle(P5ButtonStyle(compact: true))
        }
      }

      // 2. 战术来源筛选胶囊 + 仅看异常 + 页内即时检索栏
      filterAndSearchToolbar

      // 3. 隐私与归档策略提示带（规范必选提示）
      privacyNoticeStrip

      if let error = browser.error {
        HStack(spacing: 8) {
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(P5.red)
          Text("读取日志失败：\(error)")
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(P5.red)
          Spacer()
          Button("重试") {
            Task { await browser.first() }
          }
          .buttonStyle(P5ButtonStyle(compact: true))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(P5.redSoft)
        .overlay(alignment: .bottom) {
          Rectangle().fill(P5.red.opacity(0.35)).frame(height: 1)
        }
      }

      // 4. 左右分栏工作台：左侧高密度时间流 + 右侧暗色终端检查器
      HSplitView {
        logTimelinePane(visibleRows: visibleRows)
          .frame(minWidth: 290, idealWidth: 340, maxWidth: 420)

        Group {
          if let item = browser.selected {
            LogDetail(
              record: item,
              activeCorrelationFilter: browser.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines),
              onFilterCorrelation: { cid in
                browser.filterByCorrelation(cid)
              }
            )
          } else {
            P5EmptyState(
              title: "选择一条日志",
              message: "开始监听或执行请求后，入参、出参及错误诊断会在这里完整呈现。",
              systemImage: "terminal"
            )
          }
        }
        .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)

      // 5. 底部单行战术状态与分页栏
      paginationFooter(visibleCount: visibleRows.count)
    }
    .background(P5.mainPaper)
    .task(id: active) {
      if active { await browser.observeUpdates() }
    }
    .onChange(of: browser.live) { _, enabled in
      if enabled && browser.pageIndex == 0 {
        Task { await browser.first() }
      }
    }
    .onChange(of: browser.category) { _, _ in
      Task { await browser.first(follow: true) }
    }
    .onChange(of: browser.pageSize) { _, _ in
      Task { await browser.first(follow: true) }
    }
  }

  // MARK: - 顶部流控状态胶囊

  private var liveTogglePill: some View {
    Button {
      browser.live.toggle()
    } label: {
      HStack(spacing: 6) {
        Circle()
          .fill(browser.live ? P5.ok : Color.secondary.opacity(0.5))
          .frame(width: 7, height: 7)
        Text(browser.live ? "实时刷新" : "刷新已停")
          .font(.system(size: 11.5, weight: .heavy))
          .foregroundStyle(browser.live ? P5.ink : P5.secondary)
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 5.5)
      .background(browser.live ? Color.white : P5.fieldPaper, in: P5Slant(slant: 0.05))
      .overlay(P5Slant(slant: 0.05).stroke(browser.live ? P5.ink : P5.line, lineWidth: 1.2))
    }
    .buttonStyle(.plain)
    .help("开启后新日志落盘立即刷新最新页；浏览历史页时仅提示有新日志而不强行跳页")
  }

  private var followTogglePill: some View {
    Button {
      let next = !browser.following
      browser.following = next
      if next {
        Task { await browser.first(follow: true) }
      }
    } label: {
      HStack(spacing: 5) {
        Image(systemName: browser.following ? "arrow.up.to.line.compact" : "pin.fill")
          .font(.system(size: 10.5, weight: .black))
          .foregroundStyle(browser.following ? Color.white : P5.ink)
        Text(browser.following ? "跟随最新" : "已锁详情")
          .font(.system(size: 11.5, weight: .heavy))
          .foregroundStyle(browser.following ? Color.white : P5.ink)
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 5.5)
      .background {
        if browser.following {
          ZStack {
            P5Slant(slant: 0.05).fill(P5.red).offset(x: 2, y: 2)
            P5Slant(slant: 0.05).fill(P5.ink)
          }
        } else {
          P5Slant(slant: 0.05).fill(P5.fieldPaper)
        }
      }
      .overlay(P5Slant(slant: 0.05).stroke(P5.ink, lineWidth: 1.2))
    }
    .buttonStyle(.plain)
    .help(browser.following ? "自动选中并滚动到最新到达的日志" : "当前已锁定所选日志详情；点击恢复跟随最新")
  }

  // MARK: - 来源筛选胶囊与即时搜索工具条

  private var filterAndSearchToolbar: some View {
    HStack(spacing: 10) {
      // 来源胶囊组
      HStack(spacing: 5) {
        sourceFilterPill(
          title: "全部来源",
          dotColor: nil,
          selected: browser.category == nil
        ) {
          browser.category = nil
        }

        ForEach(DiagnosticCategory.allCases, id: \.self) { cat in
          sourceFilterPill(
            title: cat.rawValue,
            dotColor: cat.accentColor,
            selected: browser.category == cat
          ) {
            browser.category = (browser.category == cat) ? nil : cat
          }
        }
      }

      Rectangle()
        .fill(P5.line)
        .frame(width: 1, height: 18)

      // 仅看异常快捷开关胶囊
      let errCount = browser.pageErrorCount
      Button {
        browser.onlyErrors.toggle()
      } label: {
        HStack(spacing: 4.5) {
          Image(systemName: "exclamationmark.octagon.fill")
            .font(.system(size: 10.5, weight: .bold))
            .foregroundStyle(browser.onlyErrors ? Color.white : (errCount > 0 ? P5.red : P5.secondary))
          Text(errCount > 0 ? "异常 \(errCount)" : "仅看异常")
            .font(.system(size: 11, weight: browser.onlyErrors ? .black : .bold).monospacedDigit())
            .foregroundStyle(browser.onlyErrors ? Color.white : (errCount > 0 ? P5.red : P5.ink))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background {
          if browser.onlyErrors {
            P5Slant(slant: 0.05).fill(P5.red)
          } else if errCount > 0 {
            P5Slant(slant: 0.05).fill(P5.redSoft)
          } else {
            P5Slant(slant: 0.05).fill(Color.white)
          }
        }
        .overlay(
          P5Slant(slant: 0.05).stroke(
            browser.onlyErrors || errCount > 0 ? P5.red : P5.ink.opacity(0.24),
            lineWidth: 1
          )
        )
      }
      .buttonStyle(.plain)
      .help("筛选当前分页中包含错误或 HTTP ≥ 400 的异常记录")

      Spacer(minLength: 6)

      if browser.loading {
        ProgressView()
          .controlSize(.small)
      }

      // 页内快速检索框
      HStack(spacing: 6) {
        Image(systemName: "magnifyingglass")
          .font(.system(size: 11, weight: .bold))
          .foregroundStyle(searchFocused ? P5.red : P5.secondary)

        TextField("筛选事件、关联 ID、群号或状态码…", text: $browser.searchQuery)
          .textFieldStyle(.plain)
          .font(.system(size: 11.5))
          .focused($searchFocused)

        if !browser.searchQuery.isEmpty {
          Button {
            browser.searchQuery = ""
          } label: {
            Image(systemName: "xmark.circle.fill")
              .font(.system(size: 11))
              .foregroundStyle(P5.secondary)
          }
          .buttonStyle(.plain)
          .help("清空筛选词")
        }
      }
      .padding(.horizontal, 9)
      .padding(.vertical, 5.5)
      .frame(minWidth: 180, idealWidth: 235, maxWidth: 280)
      .background(Color.white)
      .overlay(
        Rectangle().stroke(
          searchFocused ? P5.red : P5.ink.opacity(0.28),
          lineWidth: searchFocused ? 1.6 : 1
        )
      )
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 10)
    .background(P5.paper)
    .overlay(alignment: .bottom) {
      Rectangle().fill(P5.line).frame(height: 1)
    }
  }

  private func sourceFilterPill(
    title: String,
    dotColor: Color?,
    selected: Bool,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(spacing: 5) {
        if let dotColor {
          Circle()
            .fill(selected ? Color.white : dotColor)
            .frame(width: 6, height: 6)
        }
        Text(title)
          .font(.system(size: 11, weight: selected ? .black : .semibold))
          .foregroundStyle(selected ? Color.white : P5.ink)
          .lineLimit(1)
      }
      .padding(.horizontal, 9)
      .padding(.vertical, 5)
      .background {
        if selected {
          ZStack {
            P5Slant(slant: 0.05).fill(dotColor ?? P5.red).offset(x: 1.5, y: 1.5)
            P5Slant(slant: 0.05).fill(P5.ink)
          }
        } else {
          P5Slant(slant: 0.05).fill(Color.white)
        }
      }
      .overlay(
        P5Slant(slant: 0.05).stroke(selected ? P5.ink : P5.ink.opacity(0.24), lineWidth: 1)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  private var privacyNoticeStrip: some View {
    HStack(spacing: 7) {
      Image(systemName: "lock.shield.fill")
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(P5.okStrong)
      Text("入参和出参保留白名单群聊天原文以便核对摘要证据；鉴权头与 API 密钥已隐藏。按日留档，单文件满 10 MB 自动滚动归档。")
        .font(.system(size: 11))
        .foregroundStyle(P5.secondary)
        .lineLimit(1)
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 6.5)
    .background(P5.fieldPaper)
    .overlay(alignment: .bottom) {
      Rectangle().fill(P5.ink.opacity(0.18)).frame(height: 1)
    }
  }

  // MARK: - 左侧高密度日志时间流

  private func logTimelinePane(visibleRows: [DiagnosticRecord]) -> some View {
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(spacing: 7) {
          ForEach(visibleRows) { item in
            let isSelected = browser.selected?.id == item.id
            LogTimelineRowCard(
              item: item,
              isSelected: isSelected,
              onSelect: {
                browser.choose(item.id)
                timelineFocused = true
              },
              onFilterCorrelation: {
                browser.filterByCorrelation(item.correlationID)
              }
            )
            .id(item.id)
          }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
      }
      .background(P5.mainPaper)
      .overlay {
        if visibleRows.isEmpty && !browser.loading {
          if browser.hasActiveLocalFilter && !browser.rows.isEmpty {
            VStack(spacing: 10) {
              Image(systemName: "line.3.horizontal.decrease.circle")
                .font(.system(size: 26))
                .foregroundStyle(P5.secondary)
              Text("当前页无匹配日志")
                .font(.system(size: 13, weight: .heavy))
                .foregroundStyle(P5.ink)
              Text("本页共 \(browser.rows.count) 条记录，未命中当前筛选条件。")
                .font(.system(size: 11.5))
                .foregroundStyle(P5.secondary)
              Button("清除筛选条件") {
                browser.clearLocalFilters()
              }
              .buttonStyle(P5ButtonStyle(compact: true))
            }
            .padding(20)
          } else {
            P5EmptyState(
              title: "暂无日志",
              message: "该来源尚未产生诊断记录。",
              systemImage: "doc.text"
            )
          }
        }
      }
      .onChange(of: visibleRows.first?.id) { _, id in
        if browser.following, let id {
          proxy.scrollTo(id, anchor: .top)
        }
      }
      .onChange(of: browser.following) { _, enabled in
        if enabled, let id = visibleRows.first?.id {
          proxy.scrollTo(id, anchor: .top)
        }
      }
      .onChange(of: browser.pageIndex) { _, _ in
        if let id = visibleRows.first?.id {
          proxy.scrollTo(id, anchor: .top)
        }
      }
      .focusable()
      .focusEffectDisabled()
      .focused($timelineFocused)
      .onMoveCommand { direction in
        guard !visibleRows.isEmpty else { return }
        let currentIdx = browser.selected.flatMap { sel in
          visibleRows.firstIndex(where: { $0.id == sel.id })
        }
        let targetIdx: Int
        switch direction {
        case .down:
          if let currentIdx {
            targetIdx = min(visibleRows.count - 1, currentIdx + 1)
          } else {
            targetIdx = 0
          }
        case .up:
          if let currentIdx {
            targetIdx = max(0, currentIdx - 1)
          } else {
            targetIdx = 0
          }
        default:
          return
        }
        let target = visibleRows[targetIdx]
        browser.choose(target.id)
        withAnimation(.easeOut(duration: 0.12)) {
          proxy.scrollTo(target.id)
        }
      }
      // 鼠标滚轮浏览列表时仅在首次脱离跟随时置为 false，阻断 120Hz 滚动期间重复状态广播。
      .background(
        LogScrollObserver(isFollowing: browser.following) {
          if browser.following { browser.following = false }
        }
      )
    }
  }

  // MARK: - 底部单行状态与分页工作栏

  private func paginationFooter(visibleCount: Int) -> some View {
    HStack(spacing: 10) {
      // 左侧实时状态与新日志到达提醒
      HStack(spacing: 8) {
        Circle()
          .fill(browser.live ? P5.ok : Color.secondary.opacity(0.45))
          .frame(width: 6.5, height: 6.5)

        Text(
          browser.live
            ? (browser.following ? "实时监控 · 自动跟随最新" : "实时监控 · 已锁定当前详情")
            : "实时刷新已暂停"
        )
        .font(.system(size: 11, weight: .bold))
        .foregroundStyle(browser.live ? P5.ink : P5.secondary)

        if let time = browser.lastRefresh {
          Text("· 更新于 \(time.formatted(date: .omitted, time: .standard))")
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(P5.secondary)
        }

        if browser.hasNewRecords {
          Button {
            Task { await browser.first(follow: true) }
          } label: {
            HStack(spacing: 4) {
              Image(systemName: "bolt.fill")
                .font(.system(size: 10, weight: .black))
              Text("有新日志 · 回到最新")
                .font(.system(size: 10.8, weight: .black))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(P5.red, in: P5Slant(slant: 0.06))
          }
          .buttonStyle(.plain)
          .disabled(browser.loading)
        }
      }

      Spacer(minLength: 8)

      // 右侧每页容量胶囊 + 翻页器
      HStack(spacing: 8) {
        HStack(spacing: 4) {
          ForEach([25, 50, 100], id: \.self) { size in
            P5QuickPillButton(
              title: "\(size)/页",
              selected: browser.pageSize == size,
              disabled: browser.loading
            ) {
              browser.pageSize = size
            }
          }
        }

        Rectangle()
          .fill(P5.line)
          .frame(width: 1, height: 16)

        Button("上一页") {
          browser.previous()
        }
        .buttonStyle(P5ButtonStyle(compact: true))
        .disabled(browser.pageIndex == 0 || browser.loading)

        Text(
          browser.hasActiveLocalFilter
            ? "第 \(browser.pageIndex + 1) 页 · \(visibleCount)/\(browser.rows.count) 条"
            : "第 \(browser.pageIndex + 1) 页 · \(browser.rows.count) 条"
        )
        .font(.system(size: 11, weight: .bold).monospacedDigit())
        .foregroundStyle(P5.ink)

        Button("下一页") {
          Task { await browser.next() }
        }
        .buttonStyle(P5ButtonStyle(compact: true))
        .disabled(!browser.canNext || browser.loading)

        if browser.pageIndex > 0 || !browser.following {
          Button("回到最新") {
            Task { await browser.first(follow: true) }
          }
          .buttonStyle(P5ButtonStyle(kind: .secondary, compact: true))
          .disabled(browser.loading)
        }
      }
    }
    .padding(.horizontal, 18)
    .padding(.vertical, 10)
    .background(P5.paper)
    .overlay(alignment: .top) {
      Rectangle().fill(P5.ink.opacity(0.2)).frame(height: 1)
    }
  }
}

// MARK: - 左侧单条日志战术卡片

private struct LogTimelineRowCard: View {
  let item: DiagnosticRecord
  let isSelected: Bool
  let onSelect: () -> Void
  let onFilterCorrelation: () -> Void

  @State private var hovering = false

  private var isError: Bool { LogBrowser.isErrorRecord(item) }

  private var compactScopeLabel: String? {
    let trimmed = item.scope.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if let url = URL(string: trimmed), let host = url.host {
      let path = url.path
      return path.isEmpty || path == "/" ? host : "\(host)\(path)"
    }
    return trimmed
  }

  private static let timeFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss.SSS"
    f.locale = Locale(identifier: "en_US_POSIX")
    return f
  }()

  var body: some View {
    Button(action: onSelect) {
      HStack(spacing: 0) {
        Rectangle()
          .fill(isError ? P5.red : (isSelected ? P5.red : item.category.accentColor))
          .frame(width: isSelected ? 4 : 3)

        VStack(alignment: .leading, spacing: 6) {
          // 第一行：类别徽章 + HTTP 状态码 + 耗时 + 毫秒级时间戳
          HStack(spacing: 5) {
            HStack(spacing: 3.5) {
              Image(systemName: item.category.symbolName)
                .font(.system(size: 8.5, weight: .bold))
              Text(item.category.rawValue)
                .font(.system(size: 9.8, weight: .black))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(item.category.accentColor, in: P5Slant(slant: 0.06))

            if let status = item.statusCode {
              let bad = status >= 400
              Text("HTTP \(status)")
                .font(.system(size: 9.5, weight: .black, design: .monospaced))
                .foregroundStyle(bad ? P5.red : P5.okStrong)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(bad ? P5.redSoft : P5.memoGreenSoft)
            }

            if let duration = item.durationMS {
              let slow = duration >= 3_000
              Text(Self.formatDuration(duration))
                .font(.system(size: 9.5, weight: slow ? .heavy : .semibold, design: .monospaced))
                .foregroundStyle(slow ? Color.orange : P5.secondary)
            }

            Spacer(minLength: 4)

            Text(Self.timeFormatter.string(from: item.date))
              .font(.system(size: 10, weight: .semibold, design: .monospaced))
              .foregroundStyle(P5.secondary)
          }

          // 第二行：事件主标题
          HStack(spacing: 5) {
            if isError {
              Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(P5.red)
            }
            Text(item.event)
              .font(.system(size: 12.2, weight: isSelected ? .black : .bold))
              .foregroundStyle(isError ? P5.red : P5.ink)
              .lineLimit(1)
          }

          // 第三行：短关联编号 + 作用域/群号 + 载荷微标
          HStack(spacing: 6) {
            Text("#\(String(item.correlationID.prefix(8)))")
              .font(.system(size: 10, weight: .semibold, design: .monospaced))
              .foregroundStyle(P5.secondary)

            if let scope = compactScopeLabel {
              Text(scope)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(P5.secondary.opacity(0.85))
                .lineLimit(1)
                .truncationMode(.middle)
            }

            Spacer(minLength: 4)

            HStack(spacing: 3) {
              if !item.input.isEmpty {
                payloadMicroTag("入", isAlert: false)
              }
              if !item.output.isEmpty {
                payloadMicroTag("出", isAlert: false)
              }
              if !item.error.isEmpty {
                payloadMicroTag("错", isAlert: true)
              }
            }
          }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8.5)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(isSelected ? Color.white : (hovering ? Color.white.opacity(0.85) : P5.fieldPaper.opacity(0.65)))
      .overlay(
        Rectangle().stroke(
          isSelected ? P5.ink : (isError ? P5.red.opacity(0.45) : (hovering ? P5.ink.opacity(0.35) : P5.line)),
          lineWidth: isSelected ? 1.5 : 1
        )
      )
      .background {
        if isSelected {
          P5.red.offset(x: 2.5, y: 2.5)
        }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hovering = $0 }
    .contextMenu {
      Button("按此关联编号筛选 (#\(String(item.correlationID.prefix(8))))") {
        onFilterCorrelation()
      }
      Button("复制关联编号") {
        P5Clipboard.copy(item.correlationID)
      }
      Divider()
      if !item.input.isEmpty {
        Button("复制入参") {
          P5Clipboard.copy(DiagnosticRecord.readableText(item.input))
        }
      }
      if !item.output.isEmpty {
        Button("复制出参") {
          P5Clipboard.copy(DiagnosticRecord.readableText(item.output))
        }
      }
      if !item.error.isEmpty {
        Button("复制错误信息") {
          P5Clipboard.copy(item.error)
        }
      }
    }
  }

  private func payloadMicroTag(_ label: String, isAlert: Bool) -> some View {
    Text(label)
      .font(.system(size: 9, weight: .black))
      .foregroundStyle(isAlert ? Color.white : P5.secondary)
      .padding(.horizontal, 4)
      .padding(.vertical, 1)
      .background(isAlert ? P5.red : Color.black.opacity(0.06))
  }

  static func formatDuration(_ ms: Int) -> String {
    if ms >= 1_000 {
      return String(format: "%.2f s", Double(ms) / 1_000.0)
    }
    return "\(ms) ms"
  }
}

// MARK: - 右侧日志详情与暗色终端检查器

private struct LogDetail: View {
  let record: DiagnosticRecord
  let activeCorrelationFilter: String
  let onFilterCorrelation: (String) -> Void

  @State private var tab = 0
  @State private var copied = false
  @State private var copiedID = false
  @State private var readable = true
  @State private var wrap = true
  @State private var findTrigger = 0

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

  private var isFilteringThisCorrelation: Bool {
    !activeCorrelationFilter.isEmpty && activeCorrelationFilter == record.correlationID
  }

  private static let fullDateFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    f.locale = Locale(identifier: "en_US_POSIX")
    return f
  }()

  private func rawText(for selectedTab: Int) -> String {
    switch selectedTab {
    case 0:
      return record.input.isEmpty ? "本条记录没有入参。" : record.input
    case 1:
      return record.output.isEmpty ? "本条记录没有出参，可通过上方「筛选同链路」查看同一关联编号的完成或失败记录。" : record.output
    default:
      return record.error.isEmpty ? "无错误。" : record.error
    }
  }

  private func byteSizeBadge(for raw: String) -> String? {
    guard !raw.isEmpty else { return nil }
    let bytes = raw.utf8.count
    if bytes < 1024 { return "\(bytes) B" }
    if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024.0) }
    return String(format: "%.2f MB", Double(bytes) / (1024.0 * 1024.0))
  }

  /// 切换到新记录时，若当前所处页签无内容而其他页签有实际内容（如运行事件只有出参或错误），自动智能聚焦有效页签；若当前页签非空则保持用户的视角习惯。
  private func pickBestTabIfCurrentEmpty(for item: DiagnosticRecord) {
    let hasIn = !item.input.isEmpty
    let hasOut = !item.output.isEmpty
    let hasErr = !item.error.isEmpty

    if hasErr && !hasIn && !hasOut {
      tab = 2
      return
    }
    if tab == 0 && !hasIn {
      if hasErr && !hasOut { tab = 2 }
      else if hasOut { tab = 1 }
    } else if tab == 1 && !hasOut {
      if hasErr { tab = 2 }
      else if hasIn { tab = 0 }
    } else if tab == 2 && !hasErr {
      if hasOut && !hasIn { tab = 1 }
      else if hasIn { tab = 0 }
    }
  }

  var body: some View {
    let key = currentKey
    let lineCount = displayedText.isEmpty ? 0 : max(1, displayedText.components(separatedBy: "\n").count)

    VStack(alignment: .leading, spacing: 0) {
      // 1. 亮色结构化元数据头
      VStack(alignment: .leading, spacing: 10) {
        HStack(alignment: .center, spacing: 8) {
          HStack(spacing: 4) {
            Image(systemName: record.category.symbolName)
              .font(.system(size: 10, weight: .bold))
            Text(record.category.rawValue)
              .font(.system(size: 10.5, weight: .black))
          }
          .foregroundStyle(.white)
          .padding(.horizontal, 8)
          .padding(.vertical, 3)
          .background(record.category.accentColor, in: P5Slant(slant: 0.06))

          Text(record.event)
            .font(.system(size: 16, weight: .black))
            .foregroundStyle(P5.ink)
            .lineLimit(1)

          if let status = record.statusCode {
            let bad = status >= 400
            Text("HTTP \(status)")
              .font(.system(size: 10.5, weight: .black, design: .monospaced))
              .foregroundStyle(bad ? Color.white : P5.okStrong)
              .padding(.horizontal, 7)
              .padding(.vertical, 2.5)
              .background(bad ? P5.red : P5.memoGreenSoft)
          }

          if let duration = record.durationMS {
            Text(LogTimelineRowCard.formatDuration(duration))
              .font(.system(size: 10.5, weight: .bold, design: .monospaced))
              .foregroundStyle(P5.ink)
              .padding(.horizontal, 7)
              .padding(.vertical, 2.5)
              .background(P5.fieldPaper)
              .overlay(Rectangle().stroke(P5.line, lineWidth: 1))
          }

          Spacer(minLength: 4)

          if formatting {
            ProgressView().controlSize(.mini)
          }

          Text(Self.fullDateFormatter.string(from: record.date))
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .foregroundStyle(P5.secondary)
        }

        // 关联编号与作用域元数据条
        HStack(spacing: 8) {
          HStack(spacing: 6) {
            Text("关联编号")
              .font(.system(size: 10.5, weight: .bold))
              .foregroundStyle(P5.secondary)
            Text(record.correlationID)
              .font(.system(size: 11, weight: .semibold, design: .monospaced))
              .foregroundStyle(P5.ink)
              .lineLimit(1)
              .truncationMode(.middle)
              .textSelection(.enabled)

            Button {
              P5Clipboard.copy(record.correlationID)
              copiedID = true
            } label: {
              Image(systemName: copiedID ? "checkmark" : "doc.on.doc")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(copiedID ? P5.okStrong : P5.secondary)
            }
            .buttonStyle(.plain)
            .help("复制完整关联编号")

            Button(isFilteringThisCorrelation ? "取消同链路筛选" : "筛选同链路") {
              onFilterCorrelation(record.correlationID)
            }
            .font(.system(size: 10, weight: .heavy))
            .foregroundStyle(isFilteringThisCorrelation ? Color.white : P5.red)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(isFilteringThisCorrelation ? P5.red : P5.redSoft)
            .buttonStyle(.plain)
            .help("在左侧列表中仅显示共享该关联编号的成对请求/响应记录")
          }
          .padding(.horizontal, 9)
          .padding(.vertical, 5)
          .background(P5.fieldPaper)
          .overlay(Rectangle().stroke(P5.line, lineWidth: 1))

          if !record.scope.isEmpty {
            HStack(spacing: 5) {
              Image(systemName: record.scope.hasPrefix("http") ? "network" : "number.square")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(P5.secondary)
              Text(record.scope)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(P5.ink.opacity(0.88))
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(record.scope)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(P5.fieldPaper)
            .overlay(Rectangle().stroke(P5.line, lineWidth: 1))
          }
        }
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 13)
      .background(P5.paper)
      .overlay(alignment: .bottom) {
        Rectangle().fill(P5.ink).frame(height: 1.5)
      }

      // 2. 暗色终端控制栏（入参/出参/错误视角 + JSON 展开 + 换行 + 查找 + 复制）
      HStack(spacing: 6) {
        terminalTabButton(
          index: 0,
          title: "入参",
          badge: byteSizeBadge(for: record.input),
          isAlert: false,
          isEmpty: record.input.isEmpty
        )
        terminalTabButton(
          index: 1,
          title: "出参",
          badge: byteSizeBadge(for: record.output),
          isAlert: false,
          isEmpty: record.output.isEmpty
        )
        terminalTabButton(
          index: 2,
          title: "错误",
          badge: record.error.isEmpty ? nil : "!",
          isAlert: !record.error.isEmpty,
          isEmpty: record.error.isEmpty
        )

        Spacer(minLength: 8)

        Text("\(lineCount) 行")
          .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
          .foregroundStyle(.white.opacity(0.42))
          .padding(.trailing, 4)

        terminalOptionPill(
          symbol: "curlybraces",
          title: "展开 JSON",
          active: readable
        ) {
          readable.toggle()
        }

        terminalOptionPill(
          symbol: "arrow.turn.down.left",
          title: "自动换行",
          active: wrap
        ) {
          wrap.toggle()
        }

        Button {
          findTrigger &+= 1
        } label: {
          HStack(spacing: 4) {
            Image(systemName: "magnifyingglass")
              .font(.system(size: 10, weight: .bold))
            Text("查找")
              .font(.system(size: 10.8, weight: .bold))
          }
          .foregroundStyle(.white.opacity(0.85))
          .padding(.horizontal, 8)
          .padding(.vertical, 4.5)
          .background(Color.white.opacity(0.08))
          .overlay(Rectangle().stroke(Color.white.opacity(0.18), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help("在当前日志正文中打开查找栏（⌘F）")

        Button {
          let textToCopy = displayedText.isEmpty ? rawText(for: tab) : displayedText
          P5Clipboard.copy(textToCopy)
          copied = true
        } label: {
          HStack(spacing: 4) {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
              .font(.system(size: 10, weight: .bold))
            Text(copied ? "已复制" : "复制内容")
              .font(.system(size: 10.8, weight: .heavy))
          }
          .foregroundStyle(copied ? P5.ink : Color.white)
          .padding(.horizontal, 9)
          .padding(.vertical, 4.5)
          .background(copied ? P5.ok : P5.red)
        }
        .buttonStyle(.plain)
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 8)
      .background(Color(red: 0.11, green: 0.11, blue: 0.12))
      .overlay(alignment: .bottom) {
        Rectangle().fill(Color.white.opacity(0.1)).frame(height: 1)
      }

      // 3. 高性能语法着色只读终端内容区
      LogTextView(
        text: displayedText,
        wrap: wrap,
        isErrorTab: tab == 2 && !record.error.isEmpty,
        findTrigger: findTrigger
      )
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(P5.ink)
    }
    .onAppear {
      pickBestTabIfCurrentEmpty(for: record)
    }
    .onChange(of: record.id) { _, _ in
      copiedID = false
      pickBestTabIfCurrentEmpty(for: record)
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
      // 超长 JSON 在后台脱离主线程展开美化，先立即呈现原始文本避免白屏与主线程卡顿。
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

  private func terminalTabButton(
    index: Int,
    title: String,
    badge: String?,
    isAlert: Bool,
    isEmpty: Bool
  ) -> some View {
    let active = tab == index
    return Button {
      tab = index
    } label: {
      HStack(spacing: 5) {
        Text(title)
          .font(.system(size: 11.5, weight: active ? .black : .semibold))
          .foregroundStyle(
            active
              ? Color.white
              : (isAlert ? Color(red: 1.0, green: 0.45, blue: 0.48) : Color.white.opacity(isEmpty ? 0.42 : 0.78))
          )

        if let badge {
          Text(badge)
            .font(.system(size: 9.5, weight: .black, design: .monospaced))
            .foregroundStyle(isAlert ? Color.white : Color.white.opacity(active ? 0.92 : 0.6))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(
              isAlert
                ? P5.red
                : Color.white.opacity(active ? 0.18 : 0.08)
            )
        }
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 5)
      .background(active ? Color.white.opacity(0.14) : Color.clear)
      .overlay(alignment: .bottom) {
        if active {
          Rectangle().fill(P5.red).frame(height: 2)
        }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  private func terminalOptionPill(
    symbol: String,
    title: String,
    active: Bool,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(spacing: 4) {
        Image(systemName: symbol)
          .font(.system(size: 9.5, weight: .bold))
        Text(title)
          .font(.system(size: 10.5, weight: active ? .heavy : .medium))
      }
      .foregroundStyle(active ? Color.white : Color.white.opacity(0.55))
      .padding(.horizontal, 8)
      .padding(.vertical, 4.5)
      .background(active ? Color.white.opacity(0.16) : Color.white.opacity(0.05))
      .overlay(
        Rectangle().stroke(
          active ? Color.white.opacity(0.36) : Color.white.opacity(0.12),
          lineWidth: 1
        )
      )
    }
    .buttonStyle(.plain)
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

// MARK: - 原生只读 NSTextView 暗色终端阅读器（非连续排版 + 轻量 JSON / 脱敏语法着色 + 页内查找栏）

private struct LogTextView: NSViewRepresentable {
  let text: String
  let wrap: Bool
  let isErrorTab: Bool
  let findTrigger: Int

  private static let inkColor = NSColor(srgbRed: 0.067, green: 0.067, blue: 0.067, alpha: 1)
  private static let textColor = NSColor(calibratedWhite: 0.92, alpha: 1.0)
  private static let errorTextColor = NSColor(srgbRed: 0.99, green: 0.62, blue: 0.64, alpha: 1)
  private static let keyColor = NSColor(srgbRed: 0.49, green: 0.83, blue: 0.99, alpha: 1)
  private static let stringColor = NSColor(srgbRed: 0.69, green: 0.94, blue: 0.78, alpha: 1)
  private static let scalarColor = NSColor(srgbRed: 0.99, green: 0.82, blue: 0.35, alpha: 1)
  private static let punctColor = NSColor(calibratedWhite: 0.56, alpha: 1.0)
  private static let redactedColor = NSColor(srgbRed: 1.0, green: 0.36, blue: 0.42, alpha: 1)

  private static let monoFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
  private static let monoBoldFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .bold)

  private static let paragraphStyle: NSParagraphStyle = {
    let style = NSMutableParagraphStyle()
    style.lineSpacing = 5
    return style
  }()

  private static let jsonKeyRegex = try? NSRegularExpression(
    pattern: "\"(?:\\\\.|[^\"\\\\])*\"(?=\\s*:)"
  )
  private static let jsonStringValueRegex = try? NSRegularExpression(
    pattern: ":\\s*\"(?:\\\\.|[^\"\\\\])*\""
  )
  private static let jsonScalarRegex = try? NSRegularExpression(
    pattern: "(?<=:\\s)(-?\\d+(?:\\.\\d+)?(?:[eE][+-]?\\d+)?|true|false|null)\\b"
  )
  private static let redactedRegex = try? NSRegularExpression(
    pattern: "(?:Bearer\\s+)?\\[已隐藏\\]"
  )

  /// 语法着色上限：64 KB 以内启用实时 JSON 着色；超长载荷保持毫秒级纯色渲染零卡顿。
  private static let maxHighlightUTF16Length = 65_536

  final class Coordinator {
    var lastText: String?
    var lastWrap: Bool?
    var lastIsErrorTab: Bool?
    var lastFindTrigger: Int = 0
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
    scrollView.usesPredominantAxisScrolling = false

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
    textView.usesFindBar = true
    textView.isIncrementalSearchingEnabled = true
    textView.isAutomaticQuoteSubstitutionEnabled = false
    textView.isAutomaticLinkDetectionEnabled = false
    textView.isAutomaticTextReplacementEnabled = false
    textView.isAutomaticSpellingCorrectionEnabled = false
    textView.drawsBackground = true
    textView.backgroundColor = Self.inkColor
    textView.insertionPointColor = .white
    textView.selectedTextAttributes = [
      .backgroundColor: NSColor(srgbRed: 0.90, green: 0.05, blue: 0.12, alpha: 0.55),
      .foregroundColor: NSColor.white,
    ]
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
    applyText(text, isErrorTab: isErrorTab, to: textView, scrollView: scrollView)
    context.coordinator.lastText = text
    context.coordinator.lastWrap = wrap
    context.coordinator.lastIsErrorTab = isErrorTab
    context.coordinator.lastFindTrigger = findTrigger
    return scrollView
  }

  func updateNSView(_ scrollView: NSScrollView, context: Context) {
    guard let textView = scrollView.documentView as? NSTextView else { return }
    if context.coordinator.lastWrap != wrap {
      context.coordinator.lastWrap = wrap
      applyWrap(wrap, to: scrollView, textView: textView)
    }
    if context.coordinator.lastText != text || context.coordinator.lastIsErrorTab != isErrorTab {
      context.coordinator.lastText = text
      context.coordinator.lastIsErrorTab = isErrorTab
      applyText(text, isErrorTab: isErrorTab, to: textView, scrollView: scrollView)
    }
    if context.coordinator.lastFindTrigger != findTrigger {
      context.coordinator.lastFindTrigger = findTrigger
      textView.window?.makeFirstResponder(textView)
      let item = NSMenuItem()
      item.tag = Int(NSTextFinder.Action.showFindInterface.rawValue)
      textView.performFindPanelAction(item)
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

  private func applyText(_ value: String, isErrorTab: Bool, to textView: NSTextView, scrollView: NSScrollView) {
    let attributed = Self.buildHighlightedText(value, isErrorTab: isErrorTab)
    textView.textStorage?.setAttributedString(attributed)
    scrollView.contentView.scroll(to: .zero)
    scrollView.reflectScrolledClipView(scrollView.contentView)
  }

  private static func buildHighlightedText(_ raw: String, isErrorTab: Bool) -> NSAttributedString {
    let baseColor = isErrorTab ? errorTextColor : textColor
    let baseAttrs: [NSAttributedString.Key: Any] = [
      .font: monoFont,
      .foregroundColor: baseColor,
      .paragraphStyle: paragraphStyle,
    ]
    let nsString = raw as NSString
    let length = nsString.length
    guard length > 0, length <= maxHighlightUTF16Length else {
      return NSAttributedString(string: raw, attributes: baseAttrs)
    }

    let mutable = NSMutableAttributedString(string: raw, attributes: baseAttrs)
    let fullRange = NSRange(location: 0, length: length)

    let trimmedStart = raw.drop(while: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" })
    let looksJSON = trimmedStart.first == "{" || trimmedStart.first == "["

    if looksJSON && !isErrorTab {
      if let strRegex = jsonStringValueRegex {
        for match in strRegex.matches(in: raw, range: fullRange) {
          let matchStr = nsString.substring(with: match.range) as NSString
          let quoteLoc = matchStr.range(of: "\"").location
          if quoteLoc != NSNotFound {
            let valRange = NSRange(
              location: match.range.location + quoteLoc,
              length: match.range.length - quoteLoc
            )
            mutable.addAttribute(.foregroundColor, value: stringColor, range: valRange)
            let colonRange = NSRange(location: match.range.location, length: quoteLoc)
            mutable.addAttribute(.foregroundColor, value: punctColor, range: colonRange)
          }
        }
      }

      if let scalarRegex = jsonScalarRegex {
        for match in scalarRegex.matches(in: raw, range: fullRange) {
          mutable.addAttributes(
            [.foregroundColor: scalarColor, .font: monoBoldFont],
            range: match.range
          )
        }
      }

      if let keyRegex = jsonKeyRegex {
        for match in keyRegex.matches(in: raw, range: fullRange) {
          mutable.addAttributes(
            [.foregroundColor: keyColor, .font: monoBoldFont],
            range: match.range
          )
        }
      }
    }

    if let redacted = redactedRegex {
      for match in redacted.matches(in: raw, range: fullRange) {
        mutable.addAttributes(
          [.foregroundColor: redactedColor, .font: monoBoldFont],
          range: match.range
        )
      }
    }

    return mutable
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
