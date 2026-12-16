import AppKit
import QundaoCore
import SwiftUI

// MARK: - 刘海展开态顶栏「＋ 待办」入口按钮

/// 位于刘海展开态右上角「＋ 投屏」左侧的「＋ 待办」快捷按钮。
struct P5NotchQuickTodoAddButton: View {
  let isOpen: Bool
  let action: () -> Void
  @State private var hovering = false

  var body: some View {
    let highlighted = hovering || isOpen
    Button(action: action) {
      HStack(spacing: 3) {
        Image(systemName: "plus")
          .font(.system(size: 9.5, weight: .black))
        Text("待办")
          .font(P5.heavy(9.5))
      }
      .foregroundStyle(highlighted ? P5.red : .white)
      .padding(.horizontal, 8)
      .frame(height: 20)
      .background(highlighted ? Color.white : Color.black, in: P5Slant(slant: 0.12))
      .overlay(
        P5Slant(slant: 0.12)
          .stroke(Color.white.opacity(highlighted ? 0 : 0.85), lineWidth: 1.2)
      )
    }
    .buttonStyle(.plain)
    .fixedSize()
    .onHover { hovering = $0 }
    .help("直接新增待办事项（写入本机提醒事项）")
    .accessibilityLabel("新增待办事项")
  }
}

// MARK: - 非激活可聚焦悬浮 Panel 与状态管理器

private final class NotchQuickTodoPanel: NSPanel {
  var onEscape: (() -> Void)?

  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }

  override func cancelOperation(_ sender: Any?) {
    onEscape?()
  }

  override func keyDown(with event: NSEvent) {
    if event.keyCode == 53 {
      onEscape?()
      return
    }
    super.keyDown(with: event)
  }
}

/// 顶部标题栏原生拖拽层（避免激活主窗口即可顺畅拖动新增待办弹窗）。
private struct QuickTodoHeaderDragView: NSViewRepresentable {
  func makeNSView(context: Context) -> DragNSView {
    DragNSView()
  }

  func updateNSView(_ nsView: DragNSView, context: Context) {}

  final class DragNSView: NSView {
    private var startMouse: NSPoint?
    private var startOrigin: NSPoint?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
      guard let window else { return }
      startMouse = NSEvent.mouseLocation
      startOrigin = window.frame.origin
    }

    override func mouseDragged(with event: NSEvent) {
      guard let window, let startMouse, let startOrigin else { return }
      let now = NSEvent.mouseLocation
      var nextOrigin = NSPoint(
        x: startOrigin.x + (now.x - startMouse.x),
        y: startOrigin.y + (now.y - startMouse.y)
      )
      if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
        nextOrigin.x = min(max(visible.minX + 8, nextOrigin.x), max(visible.minX + 8, visible.maxX - window.frame.width - 8))
        nextOrigin.y = min(max(visible.minY + 8, nextOrigin.y), max(visible.minY + 8, visible.maxY - window.frame.height - 8))
      }
      window.setFrameOrigin(nextOrigin)
    }

    override func mouseUp(with event: NSEvent) {
      startMouse = nil
      startOrigin = nil
    }
  }
}

@MainActor
@Observable
final class NotchQuickTodoComposerManager {
  @ObservationIgnored static let shared = NotchQuickTodoComposerManager()

  private(set) var isOpen = false
  private(set) var openRevision = 0

  @ObservationIgnored private var panelController: NotchQuickTodoPanelController?

  private init() {}

  func toggle(store: AppStore) {
    if isOpen {
      close()
    } else {
      open(store: store)
    }
  }

  func open(store: AppStore, activatePanel: Bool = true) {
    if WindowMirrorManager.shared.isPickerOpen {
      WindowMirrorManager.shared.closePicker()
    }
    openRevision &+= 1
    isOpen = true
    if panelController == nil {
      panelController = NotchQuickTodoPanelController(manager: self)
    }
    panelController?.show(store: store, revision: openRevision, activatePanel: activatePanel)
  }

  func close() {
    guard isOpen else { return }
    isOpen = false
    panelController?.hide()
    if let notch = NotchController.shared, notch.expanded, !notch.pinned {
      notch.scheduleCollapse()
    }
  }
}

@MainActor
private final class NotchQuickTodoPanelController: NSObject, NSWindowDelegate {
  unowned let manager: NotchQuickTodoComposerManager
  let panel: NSPanel
  private var hostingView: NSHostingView<AnyView>?
  private var localKeyMonitor: Any?

  init(manager: NotchQuickTodoComposerManager) {
    self.manager = manager
    let todoPanel = NotchQuickTodoPanel(
      contentRect: NSRect(x: 0, y: 0, width: 468, height: 316),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    self.panel = todoPanel
    super.init()

    todoPanel.title = "群岛 · 新增待办事项"
    todoPanel.isFloatingPanel = true
    todoPanel.becomesKeyOnlyIfNeeded = false
    todoPanel.hidesOnDeactivate = false
    todoPanel.isOpaque = false
    todoPanel.backgroundColor = .clear
    todoPanel.hasShadow = true
    todoPanel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
    todoPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    todoPanel.isMovable = true
    todoPanel.isMovableByWindowBackground = false
    todoPanel.isReleasedWhenClosed = false
    todoPanel.delegate = self
    todoPanel.onEscape = { [weak self] in
      self?.manager.close()
    }
  }

  deinit {
    if let monitor = localKeyMonitor {
      NSEvent.removeMonitor(monitor)
    }
  }

  func show(store: AppStore, revision: Int, activatePanel: Bool) {
    let visible: NSRect = {
      if let notchFrame = NotchController.shared?.currentScreen?.metrics.frame,
         let matched = NSScreen.screens.first(where: { $0.frame == notchFrame })
      {
        return matched.visibleFrame
      }
      return NSScreen.main?.visibleFrame
        ?? NotchController.shared?.currentScreen?.metrics.frame
        ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }()

    let width: CGFloat = min(468, max(360, visible.width - 36))
    let height: CGFloat = 316
    let x = round(visible.midX - width / 2)
    let y = round(max(visible.minY + 24, visible.maxY - height - 56))
    let targetFrame = NSRect(x: x, y: y, width: width, height: height)

    let root = AnyView(
      NotchQuickTodoComposerView(
        revision: revision,
        onClose: { [weak self] in self?.manager.close() }
      )
      .environment(store)
    )

    if let hosting = hostingView {
      hosting.rootView = root
      hosting.frame = NSRect(origin: .zero, size: targetFrame.size)
    } else {
      let hosting = NSHostingView(rootView: root)
      hosting.sizingOptions = []
      hosting.safeAreaRegions = []
      hosting.frame = NSRect(origin: .zero, size: targetFrame.size)
      hosting.autoresizingMask = [.width, .height]
      hosting.wantsLayer = true
      hosting.layer?.backgroundColor = .clear
      hosting.appearance = NSAppearance(named: .darkAqua)
      hostingView = hosting
      panel.contentView = hosting
    }

    guard activatePanel else {
      panel.setFrame(targetFrame, display: false)
      hostingView?.layoutSubtreeIfNeeded()
      return
    }

    // 仅置顶并使非激活面板接管键盘输入，绝不调用 NSApp.activate 以免拉出已关闭的主窗口。
    panel.setFrame(targetFrame, display: true)
    panel.orderFrontRegardless()
    panel.makeKey()

    if localKeyMonitor == nil {
      localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
        guard let self,
              event.keyCode == 53,
              self.manager.isOpen,
              event.window === self.panel
        else {
          return event
        }
        if let inputClient = self.panel.firstResponder as? NSTextInputClient,
           inputClient.hasMarkedText()
        {
          return event
        }
        self.manager.close()
        return nil
      }
    }
  }

  func hide() {
    if let monitor = localKeyMonitor {
      NSEvent.removeMonitor(monitor)
      localKeyMonitor = nil
    }
    panel.orderOut(nil)
    hostingView = nil
    panel.contentView = nil
  }
}

// MARK: - 刘海「新增待办事项」弹窗视图

struct NotchQuickTodoComposerView: View {
  let revision: Int
  let onClose: () -> Void

  @Environment(AppStore.self) private var store

  private enum FocusField: Hashable {
    case title
    case notes
  }

  @State private var titleText = ""
  @State private var notesText = ""
  @State private var selectedCalendarID = ""
  @State private var selectedPreset: ReminderDuePreset = .today
  @State private var useCustomDateTime = false
  @State private var customDate: Date = Calendar.current.startOfDay(for: Date())
  @State private var customHasTime = true
  @State private var customHour = 18
  @State private var customMinute = 0
  @State private var showingCustomWheel = false
  @State private var priority: ReminderPriority = .none
  @State private var isSubmitting = false
  @State private var errorMessage: String?
  @FocusState private var focusedField: FocusField?

  private static let presets: [ReminderDuePreset] = [
    .today, .today18, .tomorrow09, .friday18, .nextMonday09, .noDate,
  ]

  private static let priorityOptions: [(ReminderPriority, String)] = [
    (.none, "无"),
    (.low, "低"),
    (.medium, "中"),
    (.high, "高"),
  ]

  private var remindersStore: RemindersStore { store.remindersStore }

  private var writableCalendars: [ReminderCalendarItem] {
    let writable = remindersStore.writableCalendars
    return writable.isEmpty ? remindersStore.calendars : writable
  }

  private var effectiveCalendarID: String {
    let pool = writableCalendars
    if !selectedCalendarID.isEmpty, pool.contains(where: { $0.id == selectedCalendarID }) {
      return selectedCalendarID
    }
    let preferred = remindersStore.preferredNotchCreationCalendarID
    if !preferred.isEmpty, pool.contains(where: { $0.id == preferred }) {
      return preferred
    }
    return pool.first?.id ?? ""
  }

  private var canSubmit: Bool {
    !isSubmitting && !titleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private var customDateBadgeText: String {
    guard let formattedDate = customFormattedDay else { return "自定义…" }
    if customHasTime {
      return "\(formattedDate) \(String(format: "%02d:%02d", customHour, customMinute))"
    }
    return formattedDate
  }

  private var customFormattedDay: String? {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "zh_CN")
    formatter.dateFormat = "MM/dd"
    return formatter.string(from: customDate)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      headerBar

      Divider().overlay(Color.white.opacity(0.12))

      if remindersStore.authState.isAuthorized {
        authorizedFormBody
      } else {
        unauthorizedBody
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .background(
      RoundedRectangle(cornerRadius: 16, style: .continuous)
        .fill(Color(white: 0.06))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 16, style: .continuous)
        .strokeBorder(Color.white.opacity(0.18), lineWidth: 1.2)
    )
    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    .onAppear {
      resetDraftForOpen()
    }
    .onChange(of: revision) { _, _ in
      resetDraftForOpen()
    }
  }

  private var headerBar: some View {
    ZStack {
      QuickTodoHeaderDragView()

      HStack(spacing: 8) {
        HStack(spacing: 4) {
          Image(systemName: "checklist")
            .font(.system(size: 10.5, weight: .black))
          Text("新增待办事项")
            .font(P5.heavy(11.5))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(P5.red, in: P5Slant(slant: 0.10))

        if remindersStore.authState.isAuthorized, !writableCalendars.isEmpty {
          Picker(
            "目标提醒列表",
            selection: Binding(
              get: { effectiveCalendarID },
              set: { selectedCalendarID = $0 }
            )
          ) {
            ForEach(writableCalendars) { cal in
              let watchedMark = remindersStore.watchedCalendarIDs.contains(cal.id) ? " ★" : ""
              Text("\(cal.title)\(watchedMark)").tag(cal.id)
            }
          }
          .labelsHidden()
          .controlSize(.small)
          .frame(maxWidth: 175)
        }

        Spacer(minLength: 4)

        Button(action: onClose) {
          Image(systemName: "xmark")
            .font(.system(size: 10.5, weight: .black))
            .foregroundStyle(Color.white.opacity(0.8))
            .frame(width: 24, height: 22)
            .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .help("关闭 (Esc)")
      }
      .padding(.horizontal, 14)
    }
    .frame(height: 44)
    .background(Color.black)
  }

  private var authorizedFormBody: some View {
    VStack(alignment: .leading, spacing: 11) {
      // 1. 待办标题（自动聚焦，回车直接提交）
      VStack(alignment: .leading, spacing: 6) {
        TextField("输入待办事项标题，按回车直接添加…", text: $titleText)
          .textFieldStyle(.plain)
          .font(.system(size: 13.5, weight: .bold))
          .foregroundStyle(.white)
          .focused($focusedField, equals: .title)
          .onSubmit {
            submitTodo()
          }
          .padding(.horizontal, 10)
          .padding(.vertical, 8)
          .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
              .fill(Color.white.opacity(0.08))
          )
          .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
              .strokeBorder(
                focusedField == .title ? P5.red : Color.white.opacity(0.14),
                lineWidth: focusedField == .title ? 1.5 : 1
              )
          )

        TextField("补充备注（可选）…", text: $notesText, axis: .vertical)
          .textFieldStyle(.plain)
          .lineLimit(2...3)
          .font(.system(size: 11.5))
          .foregroundStyle(Color(white: 0.88))
          .focused($focusedField, equals: .notes)
          .padding(.horizontal, 10)
          .padding(.vertical, 6)
          .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
              .fill(Color.white.opacity(0.05))
          )
          .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
              .strokeBorder(
                focusedField == .notes ? Color.white.opacity(0.38) : Color.white.opacity(0.10),
                lineWidth: 1
              )
          )
      }

      // 2. 提醒时间预设条（默认今天 + 自定义滚轮）
      VStack(alignment: .leading, spacing: 5) {
        Text("提醒时间")
          .font(.system(size: 10.5, weight: .bold))
          .foregroundStyle(Color(white: 0.62))

        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 5) {
            ForEach(Self.presets) { preset in
              let active = !useCustomDateTime && selectedPreset == preset
              Button {
                useCustomDateTime = false
                selectedPreset = preset
              } label: {
                Text(preset.displayName)
                  .font(.system(size: 10.5, weight: active ? .black : .semibold))
                  .foregroundStyle(active ? .white : Color(white: 0.82))
                  .padding(.horizontal, 8)
                  .padding(.vertical, 4)
                  .background(
                    active ? P5.red : Color.white.opacity(0.09),
                    in: P5Slant(slant: 0.10)
                  )
              }
              .buttonStyle(.plain)
            }

            Button {
              showingCustomWheel = true
            } label: {
              HStack(spacing: 3) {
                Image(systemName: "calendar.badge.clock")
                  .font(.system(size: 9.5, weight: .bold))
                Text(useCustomDateTime ? customDateBadgeText : "自定义…")
                  .font(.system(size: 10.5, weight: useCustomDateTime ? .black : .semibold))
              }
              .foregroundStyle(useCustomDateTime ? .black : Color(white: 0.85))
              .padding(.horizontal, 8)
              .padding(.vertical, 4)
              .background(
                useCustomDateTime ? P5.warn : Color.white.opacity(0.09),
                in: P5Slant(slant: 0.10)
              )
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showingCustomWheel, arrowEdge: .bottom) {
              P5DateTimeWheelPopover(
                initialDate: customDate,
                initialHasTime: customHasTime,
                initialHour: customHour,
                initialMinute: customMinute,
                onConfirm: { pickedDate, includeTime, hour, minute in
                  if let pickedDate {
                    customDate = pickedDate
                    customHasTime = includeTime
                    customHour = hour
                    customMinute = minute
                    useCustomDateTime = true
                  } else {
                    useCustomDateTime = false
                    selectedPreset = .noDate
                  }
                  showingCustomWheel = false
                },
                onClear: {
                  useCustomDateTime = false
                  selectedPreset = .noDate
                  showingCustomWheel = false
                },
                onCancel: {
                  showingCustomWheel = false
                }
              )
            }
          }
        }
      }

      if let errorMessage, !errorMessage.isEmpty {
        Text(errorMessage)
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundStyle(P5.warn)
          .lineLimit(2)
      }

      Spacer(minLength: 0)

      // 3. 优先级与提交栏
      HStack(spacing: 8) {
        HStack(spacing: 4) {
          Text("优先级")
            .font(.system(size: 10.5, weight: .bold))
            .foregroundStyle(Color(white: 0.58))
          ForEach(Self.priorityOptions, id: \.0.rawValue) { item, label in
            let selected = priority == item
            Button {
              priority = item
            } label: {
              Text(label)
                .font(.system(size: 10.5, weight: selected ? .black : .semibold))
                .foregroundStyle(selected ? (item == .high ? .white : .black) : Color(white: 0.78))
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(
                  selected ? (item == .high ? P5.red : Color.white) : Color.white.opacity(0.08),
                  in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                )
            }
            .buttonStyle(.plain)
          }
        }

        Spacer(minLength: 6)

        Button("取消") {
          onClose()
        }
        .buttonStyle(.plain)
        .font(.system(size: 11.5, weight: .bold))
        .foregroundStyle(Color(white: 0.72))
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

        Button(action: submitTodo) {
          HStack(spacing: 4) {
            Image(systemName: isSubmitting ? "hourglass" : "plus")
              .font(.system(size: 10.5, weight: .black))
            Text(isSubmitting ? "添加中…" : "添加待办")
              .font(P5.heavy(11.5))
          }
          .foregroundStyle(.white)
          .padding(.horizontal, 14)
          .frame(height: 28)
          .background(canSubmit ? P5.red : Color.white.opacity(0.16), in: P5Slant(slant: 0.10))
        }
        .buttonStyle(.plain)
        .disabled(!canSubmit)
        .keyboardShortcut(.return, modifiers: [.command])
      }
    }
    .padding(14)
  }

  private var unauthorizedBody: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("尚未授权访问本机「提醒事项」")
        .font(.system(size: 13, weight: .black))
        .foregroundStyle(.white)
      Text("授权后即可在刘海内直接新建待办事项，并与系统提醒事项及刘海 [今 N | 待 M] 实时双向同步。")
        .font(.system(size: 11.5))
        .foregroundStyle(Color(white: 0.72))
      HStack(spacing: 10) {
        Button {
          Task { await remindersStore.requestAccess() }
        } label: {
          Text("授权提醒事项")
            .font(P5.heavy(11.5))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .frame(height: 30)
            .background(P5.red, in: P5Slant(slant: 0.10))
        }
        .buttonStyle(.plain)

        Button("取消") {
          onClose()
        }
        .buttonStyle(.plain)
        .font(.system(size: 11.5, weight: .bold))
        .foregroundStyle(Color(white: 0.72))
      }
      Spacer(minLength: 0)
    }
    .padding(16)
  }

  private func resetDraftForOpen() {
    titleText = ""
    notesText = ""
    selectedPreset = .today
    useCustomDateTime = false
    priority = .none
    errorMessage = nil
    isSubmitting = false
    selectedCalendarID = remindersStore.preferredNotchCreationCalendarID
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
      focusedField = .title
    }
  }

  private func submitTodo() {
    let trimmed = titleText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !isSubmitting else { return }

    isSubmitting = true
    errorMessage = nil

    let resolvedDue: (dueDate: Date?, hasTime: Bool, hour: Int, minute: Int) = {
      if useCustomDateTime {
        return (customDate, customHasTime, customHour, customMinute)
      }
      return selectedPreset.resolve(now: Date(), calendar: ReminderItem.gregorianCalendar)
    }()
    let targetCal = effectiveCalendarID
    let notesSnapshot = notesText
    let prioritySnapshot = priority

    Task { @MainActor in
      do {
        _ = try await remindersStore.createReminderFromNotch(
          title: trimmed,
          notes: notesSnapshot,
          calendarID: targetCal,
          dueDate: resolvedDue.dueDate,
          hasTime: resolvedDue.hasTime,
          dueTimeHour: resolvedDue.hour,
          dueTimeMinute: resolvedDue.minute,
          priority: prioritySnapshot
        )
        isSubmitting = false
        onClose()
      } catch {
        isSubmitting = false
        errorMessage = "创建失败：\(error.localizedDescription)"
      }
    }
  }
}
