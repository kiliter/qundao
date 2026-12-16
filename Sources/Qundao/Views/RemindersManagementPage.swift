import AppKit
import Observation
import QundaoCore
import SwiftUI

// MARK: - Responsive 3-Column Layout Metrics

struct RemindersColumnMetrics: Equatable, Sendable {
  let sidebarWidth: CGFloat
  let inspectorWidth: CGFloat
  let useOverlayInspector: Bool
  let centerWidth: CGFloat

  static func compute(
    pageWidth: CGFloat,
    sidebarCollapsed: Bool,
    inspectorOpen: Bool
  ) -> RemindersColumnMetrics {
    let effectiveWidth = max(360, pageWidth)
    let sidebarW: CGFloat
    let inlineInspectorW: CGFloat

    if effectiveWidth >= 980 {
      sidebarW = 212
      inlineInspectorW = 300
    } else {
      sidebarW = 188
      inlineInspectorW = 268
    }

    let occupiedBySidebar = sidebarCollapsed ? 0 : sidebarW
    let wouldOverlay: Bool
    if !inspectorOpen {
      wouldOverlay = false
    } else if effectiveWidth < 820 && !sidebarCollapsed {
      wouldOverlay = true
    } else {
      wouldOverlay = (effectiveWidth - occupiedBySidebar - inlineInspectorW) < 360
    }

    let resolvedInspectorW = wouldOverlay
      ? min(276, max(240, effectiveWidth - 64))
      : inlineInspectorW
    let centerW = max(
      0,
      effectiveWidth - occupiedBySidebar - (inspectorOpen && !wouldOverlay ? resolvedInspectorW : 0)
    )

    return RemindersColumnMetrics(
      sidebarWidth: sidebarW,
      inspectorWidth: resolvedInspectorW,
      useOverlayInspector: wouldOverlay,
      centerWidth: centerW
    )
  }
}

// MARK: - Root Reminders Management Page

struct RemindersManagementPage: View {
  @Bindable var store: RemindersStore
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  init(store: RemindersStore) {
    self.store = store
  }

  var body: some View {
    GeometryReader { proxy in
      let pageWidth = max(0, proxy.size.width)
      let pageHeight = max(0, proxy.size.height)

      ZStack(alignment: .bottom) {
        Group {
          if store.authState.isAuthorized {
            authorizedWorkspace(pageWidth: pageWidth)
          } else {
            authorizationGuideView
          }
        }
        .frame(width: pageWidth, height: pageHeight)

        if let toast = store.hudToast {
          hudToastView(toast)
            .padding(.bottom, 22)
            .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            .zIndex(200)
        }
      }
      .frame(width: pageWidth, height: pageHeight)
      .background(P5.mainPaper)
      .foregroundStyle(P5.ink)
      .clipped()
    }
    .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: store.hudToast?.id)
    .task {
      await store.ensureFullLoadedIfAuthorized()
    }
    .sheet(isPresented: $store.showNewListSheet) {
      ReminderCalendarEditorSheet(
        editingCalendar: nil,
        availableSources: store.availableSources,
        initialWatched: true,
        onSave: { title, hex, sourceId, includeInWatched in
          store.showNewListSheet = false
          Task {
            await store.createCalendar(
              title: title,
              colorHex: hex,
              sourceIdentifier: sourceId,
              includeInWatched: includeInWatched
            )
          }
        },
        onCancel: {
          store.showNewListSheet = false
        }
      )
    }
    .sheet(item: $store.editingCalendar) { cal in
      ReminderCalendarEditorSheet(
        editingCalendar: cal,
        availableSources: store.availableSources,
        initialWatched: store.isCalendarWatched(cal.id),
        onSave: { title, hex, _, includeInWatched in
          store.editingCalendar = nil
          if store.isCalendarWatched(cal.id) != includeInWatched {
            store.toggleWatchedCalendar(cal.id)
          }
          Task {
            await store.updateCalendar(id: cal.id, title: title, colorHex: hex)
          }
        },
        onCancel: {
          store.editingCalendar = nil
        }
      )
    }
  }

  private func authorizedWorkspace(pageWidth: CGFloat) -> some View {
    let metrics = RemindersColumnMetrics.compute(
      pageWidth: pageWidth,
      sidebarCollapsed: store.sidebarCollapsed,
      inspectorOpen: store.inspectorOpen
    )

    return VStack(spacing: 0) {
      if let error = store.errorBanner {
        errorBannerView(error)
      }

      HStack(spacing: 0) {
        if !store.sidebarCollapsed {
          P5RemindersSidebarView(store: store, width: metrics.sidebarWidth)
        }

        P5RemindersMainColumnView(store: store, centerWidth: metrics.centerWidth)
          .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
          .clipped()

        if store.inspectorOpen && !metrics.useOverlayInspector {
          P5ReminderInspectorView(
            store: store,
            width: metrics.inspectorWidth,
            isOverlayDrawer: false
          )
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .overlay(alignment: .trailing) {
        if store.inspectorOpen && metrics.useOverlayInspector {
          P5ReminderInspectorView(
            store: store,
            width: metrics.inspectorWidth,
            isOverlayDrawer: true
          )
          .shadow(color: Color.black.opacity(0.18), radius: 14, x: -4, y: 0)
          .transition(.opacity)
        }
      }
    }
    .frame(width: pageWidth)
    .clipped()
  }

  private var authorizationGuideView: some View {
    VStack {
      Spacer()
      WorkRemindersAuthGuideCard(
        authState: store.authState,
        errorBanner: store.errorBanner,
        showRansomHeader: true,
        onRequestAccess: { Task { await store.requestAccess() } },
        onOpenSystemSettings: { store.openSystemRemindersPrivacySettings() },
        onRecheck: { Task { await store.ensureFullLoadedIfAuthorized() } }
      )
      .padding(24)
      Spacer()
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(P5ReadingBackground())
  }

  private func errorBannerView(_ message: String) -> some View {
    HStack(spacing: 8) {
      Image(systemName: "exclamationmark.triangle.fill")
        .font(.system(size: 12, weight: .bold))
        .foregroundStyle(P5.red)
      Text(message)
        .font(.system(size: 11.5, weight: .semibold))
        .foregroundStyle(P5.ink)
        .lineLimit(2)
      Spacer()
      Button {
        store.errorBanner = nil
      } label: {
        Image(systemName: "xmark")
          .font(.system(size: 10.5, weight: .bold))
          .foregroundStyle(P5WorkPalette.muted)
          .frame(width: 20, height: 20)
      }
      .buttonStyle(.plain)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 7)
    .background(P5WorkPalette.redSoft)
    .overlay(alignment: .bottom) {
      Rectangle().fill(P5.red).frame(height: 1.5)
    }
  }

  private func hudToastView(_ toast: ReminderHudToast) -> some View {
    HStack(spacing: 10) {
      Text(toast.message)
        .font(.system(size: 12, weight: .bold))
        .foregroundStyle(.white)
        .lineLimit(1)

      if let tag = toast.tag, !tag.isEmpty {
        Text(tag)
          .font(P5WorkPalette.mono(10, weight: .bold))
          .foregroundStyle(P5.warn)
          .padding(.horizontal, 6)
          .padding(.vertical, 2)
          .background(Color.white.opacity(0.14))
      }

      if toast.canUndo && store.canUndo {
        Button {
          Task { await store.undoLastAction() }
        } label: {
          Text("撤销")
            .font(.system(size: 11, weight: .black))
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 3.5)
            .background(P5.red)
        }
        .buttonStyle(.plain)
      }
    }
    .padding(.horizontal, 15)
    .padding(.vertical, 9)
    .background(P5.ink)
    .overlay(Rectangle().stroke(Color.white, lineWidth: 1.5))
    .background(P5.red.offset(x: 5, y: 5))
    .rotationEffect(.degrees(-1.0))
  }
}

// MARK: - Center Main Column

private struct P5RemindersMainColumnView: View {
  @Bindable var store: RemindersStore
  let centerWidth: CGFloat

  private static let completedDisplayLimit = 40

  @State private var inlineEditingId: String?
  @State private var showAllCompleted = false
  @State private var lastTappedId: String?
  @State private var lastTappedTime: TimeInterval = 0
  @FocusState private var listFocused: Bool

  private var isCompactToolbar: Bool {
    centerWidth < 500
  }

  var body: some View {
    VStack(spacing: 0) {
      toolbarView
      P5QuickCaptureBarView(store: store)
      listScrollArea
    }
    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
    .background(P5.mainPaper)
    .onChange(of: store.selection) { _, _ in
      showAllCompleted = false
      inlineEditingId = nil
    }
    .onChange(of: store.completedSectionCollapsed) { _, collapsed in
      if collapsed {
        showAllCompleted = false
      }
    }
    .onExitCommand {
      if inlineEditingId != nil {
        inlineEditingId = nil
      } else if store.inspectorOpen {
        store.inspectorOpen = false
      }
    }
  }

  private var toolbarView: some View {
    let overdueCount = store.overdueReminders.count
    let pendingCount = store.pendingReminders.count
    let doneCount = store.completedReminders.count

    return HStack(spacing: 6) {
      if store.sidebarCollapsed {
        Button {
          store.sidebarCollapsed = false
        } label: {
          Image(systemName: "sidebar.left")
            .font(.system(size: 12, weight: .bold))
            .foregroundStyle(P5.ink)
            .frame(width: 26, height: 26)
            .background(Color.white)
            .overlay(Rectangle().stroke(P5WorkPalette.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help("展开左栏")
      }

      VStack(alignment: .leading, spacing: 1) {
        HStack(spacing: 5) {
          Rectangle()
            .fill(P5WorkPalette.cachedColor(store.currentHeaderColorHex))
            .frame(width: 8, height: 8)
          Text(store.currentHeaderTitle)
            .font(.system(size: 13.5, weight: .black))
            .foregroundStyle(P5.ink)
            .lineLimit(1)
            .truncationMode(.tail)
        }

        Text(headerSubtitle(pending: pendingCount, overdue: overdueCount, done: doneCount))
          .font(.system(size: 10, weight: .medium))
          .foregroundStyle(P5WorkPalette.muted)
          .lineLimit(1)
          .truncationMode(.tail)
      }
      .frame(minWidth: 0, alignment: .leading)
      .layoutPriority(0)

      Spacer(minLength: 4)

      HStack(spacing: 5) {
        priorityFilterMenu

        if store.selection != .smart(.completed) {
          Button {
            store.showCompletedInList.toggle()
          } label: {
            HStack(spacing: 3) {
              Image(systemName: store.showCompletedInList ? "checkmark.square.fill" : "square")
                .font(.system(size: 10, weight: .bold))
              if !isCompactToolbar {
                Text("已完成")
                  .font(.system(size: 11, weight: .bold))
                  .lineLimit(1)
              }
            }
            .foregroundStyle(store.showCompletedInList ? Color.white : P5.ink)
            .padding(.horizontal, isCompactToolbar ? 7 : 8)
            .frame(height: 26)
            .background(store.showCompletedInList ? P5.ink : Color.white)
            .overlay(Rectangle().stroke(store.showCompletedInList ? P5.ink : P5WorkPalette.border, lineWidth: 1))
          }
          .buttonStyle(.plain)
          .fixedSize()
          .help(store.showCompletedInList ? "隐藏已完成事项" : "显示已完成事项")
        }

        sortOrderMenu

        P5ReminderSearchBoxView(store: store, isCompact: isCompactToolbar)

        Button {
          store.inspectorOpen.toggle()
        } label: {
          HStack(spacing: 4) {
            Image(systemName: "sidebar.right")
              .font(.system(size: 11, weight: .bold))
            if !isCompactToolbar {
              Text("检查器")
                .font(.system(size: 11, weight: .bold))
                .lineLimit(1)
            }
          }
          .foregroundStyle(store.inspectorOpen ? Color.white : P5.ink)
          .padding(.horizontal, isCompactToolbar ? 7 : 8)
          .frame(height: 26)
          .background(store.inspectorOpen ? P5.ink : Color.white)
          .overlay(Rectangle().stroke(P5.ink, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .keyboardShortcut("i", modifiers: .command)
        .help(store.inspectorOpen ? "收起详情检查器 (⌘I)" : "展开详情检查器 (⌘I 或双击事项)")
      }
      .layoutPriority(1)
    }
    .padding(.horizontal, 12)
    .frame(height: P5WorkPalette.toolbarHeight)
    .background(Color.white.opacity(0.68))
    .overlay(alignment: .bottom) {
      Rectangle().fill(P5WorkPalette.line).frame(height: 1)
    }
  }

  private func headerSubtitle(pending: Int, overdue: Int, done: Int) -> String {
    if case .smart(.completed) = store.selection {
      return "共 \(done) 项已完成事项 · 双击或按 Enter 打开检查器"
    }
    var parts = ["共 \(pending + overdue) 项待办"]
    if overdue > 0 { parts.append("\(overdue) 项已逾期") }
    if done > 0 { parts.append("\(done) 项已完成") }
    if !isCompactToolbar {
      parts.append("双击打开检查器 · 右键更多")
    }
    return parts.joined(separator: " · ")
  }

  private var priorityFilterMenu: some View {
    Menu {
      Button {
        store.filterPriority = nil
      } label: {
        HStack {
          Text("全部优先级")
          if store.filterPriority == nil { Image(systemName: "checkmark") }
        }
      }
      Divider()
      ForEach([ReminderPriority.high, .medium, .low]) { prio in
        Button {
          store.filterPriority = prio
        } label: {
          HStack {
            Text(prio.filterDisplayName)
            if store.filterPriority == prio { Image(systemName: "checkmark") }
          }
        }
      }
    } label: {
      HStack(spacing: 3) {
        Text(
          store.filterPriority?.badgeSymbol
            ?? (isCompactToolbar ? "优先级" : "全部优先级")
        )
        .font(.system(size: 11, weight: .bold))
        .foregroundStyle(store.filterPriority != nil ? P5.red : P5.ink)
        .lineLimit(1)
        Image(systemName: "chevron.down")
          .font(.system(size: 8, weight: .bold))
          .foregroundStyle(P5WorkPalette.muted)
      }
      .padding(.horizontal, 7)
      .frame(height: 26)
      .background(store.filterPriority != nil ? P5WorkPalette.redSoft : Color.white)
      .overlay(Rectangle().stroke(store.filterPriority != nil ? P5.red : P5WorkPalette.border, lineWidth: 1))
    }
    .menuStyle(.button)
    .buttonStyle(.plain)
    .menuIndicator(.hidden)
    .fixedSize()
  }

  private var sortOrderMenu: some View {
    Menu {
      ForEach(ReminderSortOrder.allCases) { order in
        Button {
          store.sortOrder = order
        } label: {
          HStack {
            Text(order.displayName)
            if store.sortOrder == order { Image(systemName: "checkmark") }
          }
        }
      }
    } label: {
      HStack(spacing: 3) {
        Text(isCompactToolbar ? "排序" : store.sortOrder.displayName)
          .font(.system(size: 11, weight: .bold))
          .foregroundStyle(P5.ink)
          .lineLimit(1)
        Image(systemName: "chevron.down")
          .font(.system(size: 8, weight: .bold))
          .foregroundStyle(P5WorkPalette.muted)
      }
      .padding(.horizontal, 7)
      .frame(height: 26)
      .background(Color.white)
      .overlay(Rectangle().stroke(P5WorkPalette.border, lineWidth: 1))
    }
    .menuStyle(.button)
    .buttonStyle(.plain)
    .menuIndicator(.hidden)
    .fixedSize()
  }

  // MARK: - 3-Section List (Keyboard Navigable, Capped Completed History)

  private var listScrollArea: some View {
    let overdue = store.overdueReminders
    let pending = store.pendingReminders
    let completed = store.completedReminders
    let isDedicatedCompletedView = (store.selection == .smart(.completed))
    let isCompletedExpanded = isDedicatedCompletedView || !store.completedSectionCollapsed
    let visibleCompleted: [ReminderItem] = isCompletedExpanded
      ? (showAllCompleted ? completed : Array(completed.prefix(Self.completedDisplayLimit)))
      : []

    return Group {
      if overdue.isEmpty && pending.isEmpty && completed.isEmpty {
        emptyStateView
      } else {
        let showListPill = store.isSmartViewActive
        let selectedId = store.selectedReminderId
        let editingId = inlineEditingId
        let writableCalendars = store.writableCalendars
        let navigableIDs = overdue.map(\.id) + pending.map(\.id) + visibleCompleted.map(\.id)

        ScrollViewReader { proxy in
          ScrollView(.vertical, showsIndicators: true) {
            LazyVStack(alignment: .leading, spacing: 6) {
              if !overdue.isEmpty {
                sectionHeader(title: "已逾期", count: overdue.count, isDanger: true, isCompletedSection: false, isExpanded: true)
                reminderRows(
                  items: overdue,
                  showListPill: showListPill,
                  selectedId: selectedId,
                  editingId: editingId,
                  writableCalendars: writableCalendars
                )
              }
              if !pending.isEmpty {
                sectionHeader(
                  title: overdue.isEmpty ? "提醒事项" : "待处理",
                  count: pending.count,
                  isDanger: false,
                  isCompletedSection: false,
                  isExpanded: true
                )
                reminderRows(
                  items: pending,
                  showListPill: showListPill,
                  selectedId: selectedId,
                  editingId: editingId,
                  writableCalendars: writableCalendars
                )
              }
              if !completed.isEmpty {
                sectionHeader(
                  title: "已完成",
                  count: completed.count,
                  isDanger: false,
                  isCompletedSection: !isDedicatedCompletedView,
                  isExpanded: isCompletedExpanded
                )
                if isCompletedExpanded {
                  reminderRows(
                    items: visibleCompleted,
                    showListPill: showListPill,
                    selectedId: selectedId,
                    editingId: editingId,
                    writableCalendars: writableCalendars
                  )
                  if !showAllCompleted && completed.count > Self.completedDisplayLimit {
                    Button {
                      showAllCompleted = true
                    } label: {
                      Text("显示全部 \(completed.count) 项已完成（还有 \(completed.count - Self.completedDisplayLimit) 项）")
                        .font(.system(size: 11, weight: .heavy))
                        .foregroundStyle(P5.ink)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(Color.white)
                        .overlay(Rectangle().stroke(P5WorkPalette.border, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 2)
                  }
                }
              }
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .padding(.bottom, 54)
          }
          .focusable()
          .focused($listFocused)
          .focusEffectDisabled()
          .onMoveCommand { direction in
            guard inlineEditingId == nil, !navigableIDs.isEmpty else { return }
            guard direction == .up || direction == .down else { return }
            let nextID: String
            if let current = store.selectedReminderId, let idx = navigableIDs.firstIndex(of: current) {
              let targetIdx = min(navigableIDs.count - 1, max(0, idx + (direction == .up ? -1 : 1)))
              nextID = navigableIDs[targetIdx]
            } else {
              nextID = direction == .down ? navigableIDs[0] : navigableIDs[navigableIDs.count - 1]
            }
            if store.selectedReminderId != nextID {
              store.selectedReminderId = nextID
              proxy.scrollTo(nextID)
            }
          }
          .onKeyPress(.return) {
            guard inlineEditingId == nil, let current = store.selectedReminderId, !current.isEmpty else {
              return .ignored
            }
            store.inspectorOpen = true
            return .handled
          }
        }
      }
    }
  }

  private func sectionHeader(
    title: String,
    count: Int,
    isDanger: Bool,
    isCompletedSection: Bool,
    isExpanded: Bool
  ) -> some View {
    Button {
      if isCompletedSection {
        store.completedSectionCollapsed.toggle()
      }
    } label: {
      HStack(spacing: 6) {
        if isCompletedSection {
          Text(isExpanded ? "▾" : "▸")
            .font(.system(size: 11, weight: .black))
            .foregroundStyle(P5WorkPalette.muted)
        }
        Text(title)
          .font(.system(size: 11, weight: .black))
          .foregroundStyle(isDanger ? P5.red : P5WorkPalette.muted)
        Text("\(count)")
          .font(P5.numeral(10.5))
          .foregroundStyle(isDanger ? Color.white : P5.ink)
          .padding(.horizontal, 6)
          .padding(.vertical, 1)
          .background(isDanger ? P5.red : P5WorkPalette.line)
      }
      .padding(.top, 6)
      .padding(.bottom, 2)
    }
    .buttonStyle(.plain)
  }

  @ViewBuilder
  private func reminderRows(
    items: [ReminderItem],
    showListPill: Bool,
    selectedId: String?,
    editingId: String?,
    writableCalendars: [ReminderCalendarItem]
  ) -> some View {
    let inspectorOpen = store.inspectorOpen

    ForEach(items) { item in
      P5ReminderRowView(
        item: item,
        displayInfo: store.rowDisplayInfo(for: item.id),
        showListPill: showListPill,
        isSelected: selectedId == item.id,
        isInlineEditing: editingId == item.id,
        isInspectorOpenForItem: inspectorOpen && selectedId == item.id,
        writableCalendars: writableCalendars,
        onRowTapped: {
          handleRowTap(itemID: item.id)
        },
        onToggleInspector: {
          if store.selectedReminderId == item.id && store.inspectorOpen {
            store.inspectorOpen = false
          } else {
            store.selectedReminderId = item.id
            store.inspectorOpen = true
          }
        },
        onToggleComplete: {
          Task { await store.toggleComplete(item.id) }
        },
        onStartEdit: {
          store.selectedReminderId = item.id
          inlineEditingId = item.id
        },
        onCommitEdit: { newTitle in
          inlineEditingId = nil
          let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
          guard !trimmed.isEmpty, trimmed != item.title else { return }
          var updated = item
          updated.title = trimmed
          Task { await store.updateReminder(updated) }
        },
        onCancelEdit: {
          inlineEditingId = nil
        },
        onPostponeTomorrow: {
          Task { await store.postponeToTomorrow(item.id) }
        },
        onApplyDuePreset: { preset in
          Task { await store.applyDuePreset(preset, to: item.id) }
        },
        onSetPriority: { priority in
          Task { await store.setPriority(priority, for: item.id) }
        },
        onMoveToCalendar: { calID in
          Task { await store.moveReminder(item.id, toCalendar: calID) }
        },
        onCopyText: { payload, toastMsg in
          P5Clipboard.copy(payload)
          store.showHud(toastMsg, tag: "已复制")
        },
        onDelete: {
          Task { await store.deleteReminder(item.id) }
        },
        onOpenURL: {
          store.openURL(for: item.urlString)
        }
      )
      .equatable()
      .id(item.id)
    }
  }

  /// 0ms 单击选中并赋予键盘列表焦点；双击时间窗内再次点击同一行（或系统 clickCount >= 2）立即展开右侧检查器。
  private func handleRowTap(itemID: String) {
    let now = ProcessInfo.processInfo.systemUptime
    let doubleInterval = max(0.22, min(0.50, NSEvent.doubleClickInterval))
    let isSystemDouble = (NSApp.currentEvent?.clickCount ?? 1) >= 2
    let isTimeWindowDouble = (lastTappedId == itemID) && ((now - lastTappedTime) <= doubleInterval)

    if store.selectedReminderId != itemID {
      store.selectedReminderId = itemID
    }
    if inlineEditingId == nil {
      listFocused = true
    }

    if isSystemDouble || isTimeWindowDouble {
      lastTappedId = nil
      lastTappedTime = 0
      if !store.inspectorOpen {
        store.inspectorOpen = true
      }
    } else {
      lastTappedId = itemID
      lastTappedTime = now
    }
  }

  private var emptyStateView: some View {
    VStack(spacing: 12) {
      Spacer()
      VStack(spacing: 10) {
        Image(systemName: "checklist.checked")
          .font(.system(size: 22, weight: .black))
          .foregroundStyle(.white)
          .frame(width: 54, height: 54)
          .background(P5Burst().fill(P5.ink))

        Text(store.searchQuery.isEmpty ? "当前视图暂无待办事项" : "未找到匹配的提醒事项")
          .font(.system(size: 14, weight: .black))
          .foregroundStyle(P5.ink)

        Text("在上方极速新建栏输入标题按 Enter 立即写入 EventKit，或从邮件与微信摘要一键转入。")
          .font(.system(size: 11.5))
          .foregroundStyle(P5WorkPalette.muted)
          .multilineTextAlignment(.center)
      }
      .padding(24)
      .frame(maxWidth: 360)
      .background(Color.white)
      .overlay(Rectangle().stroke(P5.ink, lineWidth: 1.5))
      .background(P5WorkPalette.shadowSoft.offset(x: 4, y: 4))
      .padding(.horizontal, 16)
      Spacer()
    }
    .frame(maxWidth: .infinity)
  }
}

// MARK: - Search Box (Compact Responsive Width)

private struct P5ReminderSearchBoxView: View {
  let store: RemindersStore
  let isCompact: Bool

  @State private var localQuery: String
  @FocusState private var focused: Bool

  init(store: RemindersStore, isCompact: Bool) {
    self.store = store
    self.isCompact = isCompact
    self._localQuery = State(initialValue: store.searchQuery)
  }

  var body: some View {
    HStack(spacing: 4) {
      Image(systemName: "magnifyingglass")
        .font(.system(size: 10.5, weight: .bold))
        .foregroundStyle(P5WorkPalette.muted)

      TextField(isCompact ? "搜索" : "搜索提醒 / 备注 / URL", text: $localQuery)
        .textFieldStyle(.plain)
        .font(.system(size: 11))
        .foregroundStyle(P5.ink)
        .focused($focused)
        .onChange(of: localQuery) { _, newValue in
          store.updateSearchQueryDebounced(newValue)
        }

      if !localQuery.isEmpty {
        Button {
          localQuery = ""
          store.setSearchQueryImmediately("")
        } label: {
          Image(systemName: "xmark.circle.fill")
            .font(.system(size: 10.5))
            .foregroundStyle(P5WorkPalette.muted)
        }
        .buttonStyle(.plain)
      }
    }
    .padding(.horizontal, 7)
    .frame(
      minWidth: 76,
      idealWidth: focused ? 152 : (isCompact ? 96 : 132),
      maxWidth: 168
    )
    .frame(height: 26)
    .background(Color.white)
    .overlay(Rectangle().stroke(focused ? P5.red : P5WorkPalette.border, lineWidth: focused ? 1.5 : 1))
    .onChange(of: store.focusSearchTrigger) { _, _ in
      focused = true
    }
    .onChange(of: store.searchQuery) { _, newStoreQuery in
      if newStoreQuery.isEmpty && !localQuery.isEmpty {
        localQuery = ""
      }
    }
  }
}

// MARK: - Quick Capture Bar (Flow-Wrapping Metadata, Writable Lists Only)

private struct P5QuickCaptureBarView: View {
  @Bindable var store: RemindersStore

  @State private var showQuickDatePopover = false
  @FocusState private var quickTitleFocused: Bool

  private var selectableCalendars: [ReminderCalendarItem] {
    let writable = store.writableCalendars
    return writable.isEmpty ? store.calendars : writable
  }

  private var selectedQuickCalendarTitle: String {
    let candidates = selectableCalendars
    if let id = store.quickCalendarId, let cal = candidates.first(where: { $0.id == id }) {
      return cal.title
    }
    return candidates.first?.title ?? "默认列表"
  }

  var body: some View {
    let writableList = selectableCalendars
    VStack(alignment: .leading, spacing: 7) {
      HStack(spacing: 8) {
        Text("+")
          .font(.system(size: 13, weight: .black))
          .foregroundStyle(P5.red)
          .frame(width: 18, height: 18)
          .overlay(Rectangle().stroke(P5.red, lineWidth: 1.5))

        TextField("快速新建提醒事项… 按 Enter 立即写入本机提醒事项与 iCloud", text: $store.quickTitle)
          .textFieldStyle(.plain)
          .font(.system(size: 12.8, weight: .bold))
          .foregroundStyle(P5.ink)
          .frame(minWidth: 0, maxWidth: .infinity)
          .focused($quickTitleFocused)
          .onSubmit {
            Task { await store.createFromQuickBar() }
          }

        Button {
          Task { await store.createFromQuickBar() }
        } label: {
          Text("添加")
            .font(.system(size: 11, weight: .black))
            .foregroundStyle(.white)
            .padding(.horizontal, 11)
            .frame(height: 24)
            .background(P5.red)
            .overlay(Rectangle().stroke(P5.ink, lineWidth: 1.2))
        }
        .buttonStyle(.plain)
      }

      Rectangle()
        .fill(P5WorkPalette.line)
        .frame(height: 1)
        .padding(.leading, 26)

      TagFlowLayout(spacing: 6) {
        HStack(spacing: 4) {
          Text("时间:")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(P5WorkPalette.muted)

          let activePreset = store.matchingQuickDuePreset()
          let hasDue = store.quickDueDate != nil
          let isCustomDue = hasDue && (activePreset == nil || !ReminderDuePreset.quickAddPresets.contains(activePreset!))

          HStack(spacing: 3) {
            ForEach(ReminderDuePreset.quickAddPresets) { preset in
              let isPresetOn = activePreset == preset
              Button {
                store.applyQuickDuePreset(preset)
              } label: {
                Text(preset.displayName)
                  .font(.system(size: 10.5, weight: isPresetOn ? .black : .bold))
                  .foregroundStyle(isPresetOn ? Color.white : P5.ink)
                  .padding(.horizontal, 7)
                  .frame(height: 22)
                  .background(isPresetOn ? P5.red : P5WorkPalette.fieldPaper)
                  .overlay(Rectangle().stroke(isPresetOn ? P5.ink : P5WorkPalette.line, lineWidth: 1))
              }
              .buttonStyle(.plain)
            }
          }

          Button {
            showQuickDatePopover.toggle()
          } label: {
            HStack(spacing: 3) {
              Image(systemName: "calendar")
                .font(.system(size: 9.5, weight: .bold))
              Text(
                isCustomDue
                  ? ReminderItem.formatFriendlyDateTime(
                    dueDate: store.quickDueDate,
                    hasTime: store.quickHasTime,
                    hour: store.quickTimeHour,
                    minute: store.quickTimeMinute
                  )
                  : (hasDue ? "自定义…" : "不设日期")
              )
              .lineLimit(1)
            }
            .font(.system(size: 10.5, weight: isCustomDue ? .black : .semibold))
            .foregroundStyle(isCustomDue ? Color.white : P5WorkPalette.muted)
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background(isCustomDue ? P5.ink : Color.white)
            .overlay(Rectangle().stroke(isCustomDue ? P5.ink : P5WorkPalette.line, lineWidth: 1))
          }
          .buttonStyle(.plain)
          .popover(isPresented: $showQuickDatePopover, arrowEdge: .bottom) {
            P5DateTimeWheelPopover(
              initialDate: store.quickDueDate,
              initialHasTime: store.quickHasTime,
              initialHour: store.quickTimeHour,
              initialMinute: store.quickTimeMinute,
              onConfirm: { d, hasTime, h, m in
                store.quickDueDate = d
                store.quickHasTime = hasTime
                store.quickTimeHour = h
                store.quickTimeMinute = m
                if d == nil || !hasTime {
                  store.quickIsUrgent = false
                }
                showQuickDatePopover = false
              },
              onClear: {
                store.clearQuickDateTime()
                showQuickDatePopover = false
              },
              onCancel: {
                showQuickDatePopover = false
              }
            )
          }

          if hasDue {
            Button {
              store.clearQuickDateTime()
            } label: {
              Image(systemName: "xmark")
                .font(.system(size: 8.5, weight: .black))
                .foregroundStyle(P5WorkPalette.muted)
                .frame(width: 18, height: 18)
                .background(P5WorkPalette.chipBg)
            }
            .buttonStyle(.plain)
            .help("清除提醒时间（设为无截止日期）")
          }
        }

        HStack(spacing: 4) {
          Text("优先级:")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(P5WorkPalette.muted)

          HStack(spacing: 0) {
            ForEach(ReminderPriority.allCases) { prio in
              let active = store.quickPriority == prio
              Button {
                store.quickPriority = prio
              } label: {
                Text(prio.displayName)
                  .font(.system(size: 10.5, weight: .bold))
                  .foregroundStyle(active ? Color.white : P5WorkPalette.muted)
                  .padding(.horizontal, 7)
                  .frame(height: 22)
                  .background(active ? P5.ink : P5WorkPalette.fieldPaper)
              }
              .buttonStyle(.plain)
            }
          }
          .overlay(Rectangle().stroke(P5WorkPalette.line, lineWidth: 1))
        }

        if !writableList.isEmpty {
          HStack(spacing: 4) {
            Text("列表:")
              .font(.system(size: 10.5, weight: .semibold))
              .foregroundStyle(P5WorkPalette.muted)

            Menu {
              ForEach(writableList) { cal in
                Button {
                  store.quickCalendarId = cal.id
                } label: {
                  HStack {
                    Text(cal.title)
                    if (store.quickCalendarId ?? writableList.first?.id) == cal.id {
                      Image(systemName: "checkmark")
                    }
                  }
                }
              }
            } label: {
              HStack(spacing: 4) {
                Text(selectedQuickCalendarTitle)
                  .font(.system(size: 11, weight: .bold))
                  .foregroundStyle(P5.ink)
                  .lineLimit(1)
                Image(systemName: "chevron.down")
                  .font(.system(size: 8, weight: .bold))
                  .foregroundStyle(P5WorkPalette.muted)
              }
              .padding(.horizontal, 7)
              .frame(maxWidth: 118)
              .frame(height: 22)
              .background(P5WorkPalette.fieldPaper)
              .overlay(Rectangle().stroke(P5WorkPalette.line, lineWidth: 1))
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
          }
        }

        Button {
          store.toggleQuickUrgent()
        } label: {
          Text("⏰ 紧急闹钟")
            .font(.system(size: 10.5, weight: .heavy))
            .foregroundStyle(store.quickIsUrgent ? Color.white : P5WorkPalette.muted)
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background(store.quickIsUrgent ? P5.red : P5WorkPalette.fieldPaper)
            .overlay(Rectangle().stroke(store.quickIsUrgent ? P5.ink : P5WorkPalette.line, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help("开启准时响铃闹钟")
      }
      .padding(.leading, 26)
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 9)
    .background(Color.white)
    .overlay(Rectangle().stroke(quickTitleFocused ? P5.red : P5.ink, lineWidth: 1.5))
    .background((quickTitleFocused ? P5.red : P5.ink).offset(x: 4, y: 4))
    .padding(.horizontal, 12)
    .padding(.top, 10)
    .padding(.bottom, 6)
    .onChange(of: store.focusQuickInputTrigger) { _, _ in
      quickTitleFocused = true
    }
  }
}

// MARK: - Single Reminder Row & Blur-Safe Inline Title Editor

private struct P5InlineReminderTitleEditor: View {
  let initialTitle: String
  let onCommit: (String) -> Void
  let onCancel: () -> Void

  @State private var draft: String
  @State private var finalized = false
  @FocusState private var focused: Bool

  init(initialTitle: String, onCommit: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
    self.initialTitle = initialTitle
    self.onCommit = onCommit
    self.onCancel = onCancel
    self._draft = State(initialValue: initialTitle)
  }

  var body: some View {
    TextField("", text: $draft)
      .textFieldStyle(.plain)
      .font(.system(size: 12.8, weight: .heavy))
      .foregroundStyle(P5.ink)
      .padding(.horizontal, 6)
      .padding(.vertical, 3)
      .background(P5WorkPalette.fieldPaper)
      .overlay(Rectangle().stroke(P5.red, lineWidth: 1.5))
      .focused($focused)
      .onAppear { focused = true }
      .onSubmit {
        guard !finalized else { return }
        finalized = true
        onCommit(draft)
      }
      .onExitCommand {
        guard !finalized else { return }
        finalized = true
        onCancel()
      }
      .onChange(of: focused) { wasFocused, nowFocused in
        if wasFocused && !nowFocused && !finalized {
          finalized = true
          onCommit(draft)
        }
      }
  }
}

private struct P5ReminderRowView: View, Equatable {
  let item: ReminderItem
  let displayInfo: ReminderRowDisplayInfo?
  let showListPill: Bool
  let isSelected: Bool
  let isInlineEditing: Bool
  let isInspectorOpenForItem: Bool
  let writableCalendars: [ReminderCalendarItem]
  let onRowTapped: () -> Void
  let onToggleInspector: () -> Void
  let onToggleComplete: () -> Void
  let onStartEdit: () -> Void
  let onCommitEdit: (String) -> Void
  let onCancelEdit: () -> Void
  let onPostponeTomorrow: () -> Void
  let onApplyDuePreset: (ReminderDuePreset) -> Void
  let onSetPriority: (ReminderPriority) -> Void
  let onMoveToCalendar: (String) -> Void
  let onCopyText: (String, String) -> Void
  let onDelete: () -> Void
  let onOpenURL: () -> Void

  @State private var isHovered = false
  @State private var isLinkHovered = false

  static func == (lhs: P5ReminderRowView, rhs: P5ReminderRowView) -> Bool {
    lhs.item == rhs.item
      && lhs.displayInfo == rhs.displayInfo
      && lhs.showListPill == rhs.showListPill
      && lhs.isSelected == rhs.isSelected
      && lhs.isInlineEditing == rhs.isInlineEditing
      && lhs.isInspectorOpenForItem == rhs.isInspectorOpenForItem
      && lhs.writableCalendars.count == rhs.writableCalendars.count
  }

  private var listColor: Color {
    if let hex = displayInfo?.calendarColorHex {
      return P5WorkPalette.cachedColor(hex)
    }
    return displayInfo?.listColor ?? P5.red
  }

  var body: some View {
    let overdue = displayInfo?.isOverdue ?? false
    let isToday = displayInfo?.isToday ?? false
    let dueBadge = displayInfo?.dueBadgeText
    let notesPreview = displayInfo?.notesPreview
    let hasURL = displayInfo?.hasURL ?? !item.urlString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let isMailLink = displayInfo?.isMailLink ?? item.isMailLink
    let isWeChatLink = displayInfo?.isWeChatLink ?? item.isWeChatLink
    let isPulseLink = displayInfo?.isPulseLink ?? item.isPulseLink
    let calTitle = displayInfo?.calendarTitle
    let showChips = (item.isUrgent && !item.isCompleted)
      || dueBadge != nil
      || item.earlyReminder != .none
      || item.recurrence != .none
      || hasURL
      || (showListPill && calTitle != nil)

    HStack(alignment: .top, spacing: 9) {
      Button(action: onToggleComplete) {
        ZStack {
          Circle()
            .strokeBorder(listColor, lineWidth: 2)
            .background(Circle().fill(item.isCompleted ? listColor : Color.white))
          if item.isCompleted {
            Image(systemName: "checkmark")
              .font(.system(size: 9, weight: .black))
              .foregroundStyle(.white)
          }
        }
        .frame(width: 17, height: 17)
        .contentShape(Circle())
      }
      .buttonStyle(.plain)
      .padding(.top, 2)
      .help(item.isCompleted ? "取消完成" : "标记为已完成")

      VStack(alignment: .leading, spacing: 3) {
        if isInlineEditing {
          P5InlineReminderTitleEditor(
            initialTitle: item.title,
            onCommit: onCommitEdit,
            onCancel: onCancelEdit
          )
        } else {
          Text(item.title)
            .font(.system(size: 12.8, weight: .heavy))
            .foregroundStyle(item.isCompleted ? P5WorkPalette.muted : P5.ink)
            .strikethrough(item.isCompleted)
            .lineLimit(2)
        }

        if let notesPreview {
          Text(notesPreview)
            .font(.system(size: 11))
            .foregroundStyle(P5WorkPalette.muted)
            .lineLimit(1)
            .truncationMode(.tail)
        }

        if showChips {
          TagFlowLayout(spacing: 5) {
            if item.isUrgent && !item.isCompleted {
              Text("⏰ 紧急闹钟")
                .font(.system(size: 10, weight: .black))
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(P5.red)
            }

            if let dueBadge {
              Text("📅 \(dueBadge)")
                .font(.system(size: 10, weight: (overdue || isToday) ? .heavy : .bold))
                .foregroundStyle(
                  (overdue && !item.isCompleted) ? P5.red : (isToday ? P5WorkPalette.blue : P5WorkPalette.muted)
                )
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                  (overdue && !item.isCompleted) ? P5WorkPalette.redSoft : (isToday ? P5WorkPalette.blueSoft : P5WorkPalette.chipBg)
                )
            }

            if item.earlyReminder != .none {
              Text("🔔 \(item.earlyReminder.displayName)")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(P5WorkPalette.muted)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(P5WorkPalette.chipBg)
            }

            if item.recurrence != .none {
              Text("↻ \(item.recurrence.displayName)")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(P5WorkPalette.muted)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(P5WorkPalette.chipBg)
            }

            if hasURL {
              Button(action: onOpenURL) {
                Text(
                  isMailLink
                    ? "✉️ 打开对应邮件"
                    : (isWeChatLink
                      ? "💬 查看对应微信摘要"
                      : (isPulseLink ? "⚡ 查看机能异常" : "🔗 打开链接"))
                )
                .font(.system(size: 10, weight: .heavy))
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(isLinkHovered ? P5.red : P5.ink)
              }
              .buttonStyle(.plain)
              .onHover { isLinkHovered = $0 }
              .help(item.urlString)
            }

            if showListPill, let calTitle {
              HStack(spacing: 4) {
                Circle()
                  .fill(listColor)
                  .frame(width: 6, height: 6)
                Text(calTitle)
                  .font(.system(size: 10, weight: .bold))
                  .foregroundStyle(P5WorkPalette.muted)
                  .lineLimit(1)
              }
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(P5WorkPalette.chipBg)
            }
          }
          .padding(.top, 2)
        }
      }
      .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

      if let badge = item.priority.badgeSymbol {
        Text(badge)
          .font(P5WorkPalette.mono(11, weight: .black))
          .foregroundStyle(item.priority == .high ? P5.red : P5.ink)
          .padding(.horizontal, 5)
          .padding(.vertical, 2)
          .background(item.priority == .high ? P5WorkPalette.redSoft : P5WorkPalette.chipBg)
      }
    }
    .padding(.horizontal, 11)
    .padding(.vertical, 9)
    .background(item.isCompleted ? P5WorkPalette.fieldPaper : Color.white)
    .overlay(
      Rectangle().stroke(
        isSelected || isHovered ? P5.ink : P5WorkPalette.line,
        lineWidth: 1.5
      )
    )
    .background {
      if isSelected {
        P5.red.offset(x: 3, y: 3)
      }
    }
    .overlay(alignment: .topTrailing) {
      if isHovered && !isInlineEditing {
        HStack(spacing: 4) {
          if !item.isCompleted {
            Button("明天", action: onPostponeTomorrow)
              .buttonStyle(.plain)
              .font(.system(size: 10.5, weight: .bold))
              .foregroundStyle(P5.ink)
              .padding(.horizontal, 7)
              .frame(height: 22)
              .background(P5WorkPalette.fieldPaper)
              .overlay(Rectangle().stroke(P5.ink, lineWidth: 1))
          }

          Button("删除", action: onDelete)
            .buttonStyle(.plain)
            .font(.system(size: 10.5, weight: .bold))
            .foregroundStyle(P5.red)
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background(P5WorkPalette.redSoft)
            .overlay(Rectangle().stroke(P5.red, lineWidth: 1))
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
        .background((item.isCompleted ? P5WorkPalette.fieldPaper : Color.white).opacity(0.96))
        .padding(.top, 5)
        .padding(.trailing, 7)
      }
    }
    .opacity(item.isCompleted ? 0.72 : 1.0)
    .contentShape(Rectangle())
    .onTapGesture(perform: onRowTapped)
    .onHover { hovering in
      if isHovered != hovering {
        isHovered = hovering
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityAddTraits(isSelected ? .isSelected : [])
    .accessibilityAction(named: isInspectorOpenForItem ? "收起详情检查器" : "打开详情检查器", onToggleInspector)
    .contextMenu {
      WorkReminderQuickMenuContent(
        item: item,
        hasURL: hasURL,
        isMailLink: isMailLink,
        isWeChatLink: isWeChatLink,
        isPulseLink: isPulseLink,
        writableCalendars: writableCalendars,
        inspectorActionTitle: isInspectorOpenForItem ? "收起详情检查器" : "打开详情检查器",
        onToggleComplete: onToggleComplete,
        onInspectorAction: onToggleInspector,
        onRenameTitle: onStartEdit,
        onApplyDuePreset: onApplyDuePreset,
        onSetPriority: onSetPriority,
        onMoveToCalendar: onMoveToCalendar,
        onOpenURL: onOpenURL,
        onCopyTitle: { onCopyText(item.title, "已复制待办标题") },
        onCopyTitleAndNotes: {
          let trimmedNotes = item.notes.trimmingCharacters(in: .whitespacesAndNewlines)
          let combined = trimmedNotes.isEmpty ? item.title : "\(item.title)\n\(trimmedNotes)"
          onCopyText(combined, "已复制待办标题与备注")
        },
        onDelete: onDelete
      )
    }
  }
}
