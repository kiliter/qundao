import AppKit
import QundaoCore
import SwiftUI
import UserNotifications

@main struct QundaoApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
  @State private var store = AppStore.shared

  var body: some Scene {
    WindowGroup("群岛", id: "main") {
      ContentView()
        .environment(store)
        .background(WindowReader())
        .onAppear {
          AppDelegate.shared?.captureWindow()
        }
        .onOpenURL { url in
          _ = store.handleOpenURL(url)
          delegate.showMain()
        }
        .handlesExternalEvents(preferring: Set(["*"]), allowing: Set(["*"]))
    }
    .handlesExternalEvents(matching: Set(["*"]))
    .windowStyle(.hiddenTitleBar)
    .defaultSize(width: 1200, height: 800)
    .commands {
      CommandGroup(replacing: .newItem) {}
      CommandGroup(replacing: .appSettings) {
        Button("偏好设置…") {
          if ![Page.rules, .appearance, .connection, .logs].contains(store.page) {
            store.page = .connection
          }
          delegate.showMain()
        }
        .keyboardShortcut(",", modifiers: .command)
      }
      CommandGroup(after: .appInfo) {
        Button("打开主窗口") { delegate.showMain() }.keyboardShortcut("o")
        // 再按一次收起，便于键盘操作。
        Button("显示 / 收起刘海") { NotchController.shared?.toggle() }.keyboardShortcut(
          "i", modifiers: [.command, .shift])
      }
    }

    MenuBarExtra {
      Button("打开主窗口") { delegate.showMain() }
      Button("查看需要关注") { NotchController.shared?.expand(pin: true) }
      Button("邮件待办") {
        store.page = .mail
        delegate.showMain()
      }
      Button("待办事项") {
        store.page = .reminders
        delegate.showMain()
      }
      Divider()
      Button(store.running ? "暂停监听" : "开始监听") { store.running ? store.stop() : store.start() }
      Button(store.isQuiet ? "关闭免打扰" : "免打扰 1 小时") { store.toggleQuiet() }
      Button("生成未读摘要") { store.requestAllAnalysis() }.disabled(!store.running || !store.preferences.aiEnabled)
      Divider()
      Button("关键词与规则") {
        store.page = .rules
        delegate.showMain()
      }
      Button("刘海与通知") {
        store.page = .appearance
        delegate.showMain()
      }
      Button("运行日志") {
        store.page = .logs
        delegate.showMain()
      }
      Divider()
      Button("退出群岛") { NSApp.terminate(nil) }
    } label: {
      Image(
        systemName: store.totalNotchFocusCount == 0
          ? "circle.bottomhalf.filled" : "bubble.left.and.exclamationmark.bubble.right.fill")
    }
  }
}

@MainActor
private final class MainWindowDelegate: NSObject, NSWindowDelegate {
  weak var owner: AppDelegate?
  weak var forwardedDelegate: NSWindowDelegate?

  init(owner: AppDelegate) {
    self.owner = owner
    super.init()
  }

  override func responds(to aSelector: Selector!) -> Bool {
    if super.responds(to: aSelector) {
      return true
    }
    return forwardedDelegate?.responds(to: aSelector) ?? false
  }

  override func forwardingTarget(for aSelector: Selector!) -> Any? {
    if let forwardedDelegate,
       !super.responds(to: aSelector),
       forwardedDelegate.responds(to: aSelector) {
      return forwardedDelegate
    }
    return super.forwardingTarget(for: aSelector)
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    guard let owner, !owner.isTerminating else {
      return forwardedDelegate?.windowShouldClose?(sender) ?? true
    }
    sender.orderOut(nil)
    owner.syncDockActivationPolicy(mainWindowVisible: false)
    return false
  }

  func windowDidDeminiaturize(_ notification: Notification) {
    forwardedDelegate?.windowDidDeminiaturize?(notification)
    owner?.syncDockActivationPolicy(mainWindowVisible: true)
  }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
  static var shared: AppDelegate?
  static let mainWindowIdentifier = NSUserInterfaceItemIdentifier("qundao.mainWindow")

  var mainWindow: NSWindow?
  private(set) var isTerminating = false
  private lazy var mainWindowDelegate = MainWindowDelegate(owner: self)
  private var notch: NotchController?
  private var watchBridge: WatchBridgeService?
  private var wakeObserver: NSObjectProtocol?
  private var windowWillCloseObserver: NSObjectProtocol?

  static func resolvedActivationPolicy(
    mode: DockVisibilityMode,
    isMainWindowOpen: Bool
  ) -> NSApplication.ActivationPolicy {
    switch mode {
    case .alwaysVisible:
      return .regular
    case .alwaysHidden:
      return .accessory
    case .followWindow:
      return isMainWindowOpen ? .regular : .accessory
    }
  }

  /// 严格校验候选窗口是否为主窗口，彻底排除 `NSStatusBarWindow`（菜单栏与占位图标宿主）、`NSPanel` 与弹窗 Sheet。
  fileprivate static func isEligibleMainWindow(_ window: NSWindow) -> Bool {
    if window.identifier == mainWindowIdentifier {
      return true
    }
    guard !(window is NSPanel), window.sheetParent == nil else {
      return false
    }
    let className = NSStringFromClass(type(of: window))
    if className.contains("StatusBar") || className.contains("MenuBar") || className.contains("Popup") {
      return false
    }
    return window.canBecomeMain && (window.title == "群岛" || window.styleMask.contains(.closable))
  }

  private static func findMainWindowCandidate() -> NSWindow? {
    if let tagged = NSApp.windows.first(where: { $0.identifier == mainWindowIdentifier }) {
      return tagged
    }
    if let titled = NSApp.windows.first(where: { $0.title == "群岛" && isEligibleMainWindow($0) }) {
      return titled
    }
    return NSApp.windows.first(where: { isEligibleMainWindow($0) })
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    Self.shared = self
    let initialPolicy = Self.resolvedActivationPolicy(
      mode: AppStore.shared.preferences.effectiveDockVisibilityMode,
      isMainWindowOpen: true
    )
    _ = NSApp.setActivationPolicy(initialPolicy)
    UNUserNotificationCenter.current().delegate = self
    notch = NotchController(store: AppStore.shared)
    let bridge = WatchBridgeService(store: AppStore.shared)
    bridge.start()
    watchBridge = bridge

    windowWillCloseObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.willCloseNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      guard let closedWindow = note.object as? NSWindow else { return }
      MainActor.assumeIsolated {
        guard let self, !self.isTerminating, closedWindow === self.mainWindow else { return }
        if !closedWindow.isMiniaturized {
          self.syncDockActivationPolicy(mainWindowVisible: false)
        }
      }
    }

    // 统一收口系统休眠唤醒后的后台监听重连、群状态同步与提醒事项徽章刷新。
    wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification,
      object: nil,
      queue: .main
    ) { _ in
      Task { @MainActor in
        let store = AppStore.shared
        if store.running {
          store.start()
        }
        store.pulseAlertStore.handleSystemWake()
        await store.refreshGroupStates()
        await store.remindersStore.refreshIncompleteBadgeIfAuthorized()
      }
    }

    if initialPolicy == .regular {
      NSApp.activate(ignoringOtherApps: true)
    }
    PerfBenchmark.run(store: AppStore.shared)
    Task {
      let store = AppStore.shared
      await store.remindersStore.refreshIncompleteBadgeIfAuthorized()
      await store.loadCredentials()
      store.mailStore.startRealtimePolling()
      store.pulseAlertStore.startBackgroundMonitoring()
      if !store.alphaToken.isEmpty { await store.connect() }
      if store.preferences.autoStart, store.configured { store.start() }
    }
  }

  func attachMainWindow(_ window: NSWindow) {
    guard Self.isEligibleMainWindow(window) else { return }
    window.identifier = Self.mainWindowIdentifier
    mainWindow = window
    window.isReleasedWhenClosed = false
    if window.delegate !== mainWindowDelegate {
      mainWindowDelegate.forwardedDelegate = window.delegate
      window.delegate = mainWindowDelegate
    }
    syncDockActivationPolicy(mainWindowVisible: window.isVisible || window.isMiniaturized)
  }

  func captureWindow() {
    if let candidate = Self.findMainWindowCandidate() {
      attachMainWindow(candidate)
    }
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      if let candidate = Self.findMainWindowCandidate() {
        self.attachMainWindow(candidate)
      }
    }
  }

  private static func restoreFloatingPanelsAfterPolicySwitch() {
    NotchController.shared?.orderFrontIfAvailable()
    WindowMirrorManager.shared.restorePinnedPanelsOrder()
  }

  func syncDockActivationPolicy(mainWindowVisible: Bool? = nil) {
    guard !isTerminating else { return }
    let isOpen = mainWindowVisible ?? (mainWindow.map { $0.isVisible || $0.isMiniaturized } ?? false)
    let mode = AppStore.shared.preferences.effectiveDockVisibilityMode
    let targetPolicy = Self.resolvedActivationPolicy(mode: mode, isMainWindowOpen: isOpen)
    guard NSApp.activationPolicy() != targetPolicy else { return }

    _ = NSApp.setActivationPolicy(targetPolicy)
    DispatchQueue.main.async {
      Self.restoreFloatingPanelsAfterPolicySwitch()
    }
  }

  /// AppKit 负责应用激活策略切换；成功后把选择持久化至本地偏好存储。
  @discardableResult
  func setDockVisibilityMode(_ mode: DockVisibilityMode) -> Bool {
    let isOpen = mainWindow.map { $0.isVisible || $0.isMiniaturized } ?? false
    let targetPolicy = Self.resolvedActivationPolicy(mode: mode, isMainWindowOpen: isOpen)
    let visibleRegularWindows = NSApp.windows.filter { $0.isVisible && Self.isEligibleMainWindow($0) }
    let keyWindow = NSApp.keyWindow
    let wasActive = NSApp.isActive
    if NSApp.activationPolicy() != targetPolicy {
      guard NSApp.setActivationPolicy(targetPolicy) else { return false }
    }
    AppStore.shared.update {
      $0.dockVisibilityMode = mode
      $0.hideDockIcon = (mode == .alwaysHidden)
    }
    DispatchQueue.main.async {
      Self.restoreFloatingPanelsAfterPolicySwitch()
      if isOpen {
        for window in visibleRegularWindows { window.orderFront(nil) }
        if wasActive {
          NSApp.activate(ignoringOtherApps: true)
          if let keyWindow, Self.isEligibleMainWindow(keyWindow) {
            keyWindow.makeKeyAndOrderFront(nil)
          } else {
            self.mainWindow?.makeKeyAndOrderFront(nil)
          }
        }
      }
    }
    return true
  }

  @discardableResult
  func setDockIconHidden(_ hidden: Bool) -> Bool {
    setDockVisibilityMode(hidden ? .alwaysHidden : .alwaysVisible)
  }

  func showMain() {
    if mainWindow == nil, let candidate = Self.findMainWindowCandidate() {
      attachMainWindow(candidate)
    }
    syncDockActivationPolicy(mainWindowVisible: true)
    NSApp.activate(ignoringOtherApps: true)
    if let mainWindow {
      if mainWindow.isMiniaturized { mainWindow.deminiaturize(nil) }
      mainWindow.makeKeyAndOrderFront(nil)
    }
    DispatchQueue.main.async { [weak self] in
      guard let self, !self.isTerminating else { return }
      if self.mainWindow == nil, let candidate = Self.findMainWindowCandidate() {
        self.attachMainWindow(candidate)
      }
      NSApp.activate(ignoringOtherApps: true)
      if let window = self.mainWindow {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
      }
      NotchController.shared?.layout()
    }
    Task { await AppStore.shared.refreshGroupStates() }
  }

  func applicationDidBecomeActive(_ notification: Notification) {
    Task {
      await AppStore.shared.refreshGroupStates()
      await AppStore.shared.remindersStore.refreshIncompleteBadgeIfAuthorized()
    }
  }

  func application(_ application: NSApplication, open urls: [URL]) {
    for url in urls {
      _ = AppStore.shared.handleOpenURL(url)
    }
    showMain()
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    isTerminating = true
    return .terminateNow
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    showMain()
    return true
  }

  func applicationWillTerminate(_ notification: Notification) {
    isTerminating = true
    notch?.shutdown()
    notch = nil
    WindowMirrorManager.shared.shutdownAll()
    MenuPlaceholders.shared.saveWidth()
    if let windowWillCloseObserver {
      NotificationCenter.default.removeObserver(windowWillCloseObserver)
      self.windowWillCloseObserver = nil
    }
    if let wakeObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
      self.wakeObserver = nil
    }
    watchBridge?.stop()
    watchBridge = nil
    AppStore.shared.pulseAlertStore.stopBackgroundMonitoring()
    AppStore.shared.mailStore.stopRealtimePolling()
    AppStore.shared.stopGroupStateRefresh()
    AppStore.shared.stop()
    AppStore.shared.saveNow()
    EventLog.shared.write("信息", "应用退出")
    EventLog.shared.flush()
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let userInfo = response.notification.request.content.userInfo
    let id = userInfo["attentionID"] as? String
    let pulseAlertID = userInfo["pulseAlertID"] as? String
    Task { @MainActor in
      if let pulseAlertID, !pulseAlertID.isEmpty {
        AppStore.shared.openPulseDeepLink(alertID: pulseAlertID)
        completionHandler()
        return
      }
      if let item = NotificationRouting.attention(
        id: id,
        records: AppStore.shared.snapshot.attentions,
        accountID: AppStore.shared.preferences.accountID
      ) {
        AppStore.shared.detail = item
      }
      self.showMain()
      completionHandler()
    }
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    completionHandler([.banner, .sound])
  }
}

/// 历史系统通知可能在切换账号后才被点击，不能借此打开其他账号的聊天原文。
enum NotificationRouting {
  static func attention(id: String?, records: [Attention], accountID: String) -> Attention? {
    guard let id, !accountID.isEmpty else { return nil }
    return records.first { $0.id == id && $0.message.accountID == accountID }
  }
}

private struct WindowReader: NSViewRepresentable {
  func makeNSView(context: Context) -> NSView {
    let view = NSView()
    DispatchQueue.main.async {
      if let window = view.window {
        window.identifier = AppDelegate.mainWindowIdentifier
        AppDelegate.shared?.attachMainWindow(window)
      }
    }
    return view
  }

  func updateNSView(_ nsView: NSView, context: Context) {
    if let window = nsView.window, window.identifier != AppDelegate.mainWindowIdentifier {
      window.identifier = AppDelegate.mainWindowIdentifier
      AppDelegate.shared?.attachMainWindow(window)
    }
  }
}
