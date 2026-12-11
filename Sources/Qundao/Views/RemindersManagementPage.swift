import AppKit
import Observation
import QundaoCore
import SwiftUI

// MARK: - P5 Reminders Palette & Responsive Layout Metrics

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
    } else if effectiveWidth >= 820 {
      sidebarW = 188
      inlineInspectorW = 268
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

@MainActor
private enum RMP5 {
  static let toolbarHeight: CGFloat = 46

  static let sidebarPaper = Color(red: 0.918, green: 0.906, blue: 0.875) // #EAE7DF
  static let inspectorPaper = Color(red: 0.925, green: 0.914, blue: 0.882) // #ECE9E1
  static let fieldPaper = Color(red: 0.980, green: 0.976, blue: 0.965) // #FAF9F6
  static let chipBg = Color(red: 0.937, green: 0.929, blue: 0.902) // #EFEDE6
  static let line = Color(red: 0.839, green: 0.827, blue: 0.796) // #D6D3CB
  static let border = Color(red: 0.784, green: 0.773, blue: 0.741) // #C8C5BD
  static let shadowSoft = Color(red: 0.812, green: 0.796, blue: 0.761) // #CFCBC2
  static let redSoft = Color(red: 0.992, green: 0.910, blue: 0.918) // #FDE8EA
  static let blue = Color(red: 0.043, green: 0.420, blue: 0.796) // #0B6BCB
  static let blueSoft = Color(red: 0.906, green: 0.945, blue: 0.984) // #E7F1FB
  static let green = Color(red: 0.114, green: 0.514, blue: 0.282) // #1D8348
  static let greenSoft = Color(red: 0.902, green: 0.957, blue: 0.925) // #E6F4EC
  static let muted = Color(red: 0.439, green: 0.435, blue: 0.416) // #706F6A

  private static var colorCache: [String: Color] = [:]

  static func cachedColor(_ hex: String) -> Color {
    if let hit = colorCache[hex] {
      return hit
    }
    let parsed = Color(hexString: hex)
    if colorCache.count >= 256 {
      colorCache.removeAll(keepingCapacity: true)
    }
    colorCache[hex] = parsed
    return parsed
  }

  static func mono(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
    .system(size: size, weight: weight, design: .monospaced).monospacedDigit()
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

  // MARK: - Authorized Responsive 3-Column Workspace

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

  // MARK: - Authorization Onboarding / Denied Guide View

  private var authorizationGuideView: some View {
    VStack {
      Spacer()
      VStack(alignment: .leading, spacing: 16) {
        HStack(spacing: 14) {
          P5Ransom(text: "待办事项", scale: 1.25)
          Spacer()
          P5Badge(
            text: store.authState == .notDetermined ? "EventKit 原生同步" : "需要系统授权",
            color: store.authState == .notDetermined ? P5.ink : P5.red
          )
        }

        if store.authState == .notDetermined {
          Text("连接本机「提醒事项」与 iCloud")
            .font(.system(size: 16, weight: .black))
            .foregroundStyle(P5.ink)

          Text("群岛通过 macOS 原生 EventKit 框架直接读写本机提醒事项，所有变更与系统「提醒事项」及 iPhone iCloud 实时双向同步。")
            .font(.system(size: 12.5))
            .foregroundStyle(P5.secondary)
            .lineSpacing(3)

          VStack(alignment: .leading, spacing: 8) {
            authFeatureLine("数据 100% 留存本机与您的 iCloud，不经过任何第三方服务器")
            authFeatureLine("支持勾选多个列表（★）汇总至顶部刘海与需要关注的「待(n)」计数")
            authFeatureLine("邮件与微信摘要转入的待办自动携带直达链接，点击即可回跳原邮件或原群聊")
          }
          .padding(12)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(RMP5.fieldPaper)
          .overlay(Rectangle().stroke(RMP5.line, lineWidth: 1))

          HStack {
            Spacer()
            Button {
              Task { await store.requestAccess() }
            } label: {
              Label("授权访问本机提醒事项", systemImage: "checklist.checked")
            }
            .buttonStyle(P5ButtonStyle(kind: .primary))
          }
        } else {
          Text("尚未获得「提醒事项」完全访问权限")
            .font(.system(size: 16, weight: .black))
            .foregroundStyle(P5.red)

          Text("当前尚未开启提醒事项访问权限。请前往 macOS「系统设置 → 隐私与安全性 → 提醒事项」开启「群岛」开关，随后点击重新检测。")
            .font(.system(size: 12.5))
            .foregroundStyle(P5.secondary)
            .lineSpacing(3)

          if let error = store.errorBanner {
            Text(error)
              .font(.system(size: 11.5, weight: .semibold))
              .foregroundStyle(P5.red)
              .padding(10)
              .frame(maxWidth: .infinity, alignment: .leading)
              .background(RMP5.redSoft)
              .overlay(Rectangle().stroke(P5.red, lineWidth: 1))
          }

          HStack(spacing: 10) {
            Spacer()
            Button("重新检测权限") {
              Task { await store.ensureFullLoadedIfAuthorized() }
            }
            .buttonStyle(P5ButtonStyle(kind: .secondary))

            Button("前往系统设置…") {
              store.openSystemRemindersPrivacySettings()
            }
            .buttonStyle(P5ButtonStyle(kind: .primary))
          }
        }
      }
      .padding(24)
      .frame(maxWidth: 480)
      .background(Color.white)
      .overlay(Rectangle().stroke(P5.ink, lineWidth: 1.5))
      .background(P5.red.offset(x: 6, y: 6))
      .padding(24)
      Spacer()
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(P5ReadingBackground())
  }

  private func authFeatureLine(_ text: String) -> some View {
    HStack(alignment: .top, spacing: 8) {
      Text("★")
        .font(.system(size: 10.5, weight: .black))
        .foregroundStyle(P5.red)
        .padding(.top, 1)
      Text(text)
        .font(.system(size: 12))
        .foregroundStyle(P5.ink)
    }
  }

  // MARK: - Error Banner & Floating P5 HUD Toast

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
          .foregroundStyle(RMP5.muted)
          .frame(width: 20, height: 20)
      }
      .buttonStyle(.plain)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 7)
    .background(RMP5.redSoft)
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
          .font(RMP5.mono(10, weight: .bold))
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

// MARK: - Left Sidebar (Responsive 188pt..212pt, Collapsible)

private struct P5RemindersSidebarView: View {
  let store: RemindersStore
  let width: CGFloat

  private let bentoColumns = [
    GridItem(.flexible(), spacing: 5),
    GridItem(.flexible(), spacing: 5),
  ]

  var body: some View {
    VStack(spacing: 0) {
      syncStatusCard
        .padding(.horizontal, 8)
        .padding(.top, 10)
        .padding(.bottom, 6)

      ScrollView(.vertical, showsIndicators: false) {
        VStack(alignment: .leading, spacing: 10) {
          smartViewsSection
          myListsSection
        }
        .padding(.horizontal, 8)
        .padding(.top, 4)
        .padding(.bottom, 12)
      }

      sidebarFooter
    }
    .frame(width: width)
    .frame(maxHeight: .infinity)
    .background(RMP5.sidebarPaper)
    .overlay(alignment: .trailing) {
      Rectangle().fill(RMP5.border).frame(width: 1)
    }
    .clipped()
  }

  private var syncStatusCard: some View {
    HStack(spacing: 6) {
      Circle()
        .fill(store.isSyncing ? P5.red : RMP5.green)
        .frame(width: 7, height: 7)

      VStack(alignment: .leading, spacing: 1) {
        Text("提醒事项 · 已连接")
          .font(.system(size: 10.8, weight: .black))
          .foregroundStyle(P5.ink)
          .lineLimit(1)

        Text(store.isSyncing ? "正在同步…" : store.lastSyncText)
          .font(.system(size: 9.8))
          .foregroundStyle(RMP5.muted)
          .lineLimit(1)
      }
      .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

      Button {
        Task { await store.refresh(showToast: true) }
      } label: {
        Image(systemName: "arrow.clockwise")
          .font(.system(size: 10.5, weight: .bold))
          .foregroundStyle(P5.ink)
          .frame(width: 21, height: 21)
          .background(RMP5.fieldPaper)
          .overlay(Rectangle().stroke(RMP5.border, lineWidth: 1))
      }
      .buttonStyle(.plain)
      .help("立即与本机 EventKit 双向同步")

      Button {
        store.sidebarCollapsed = true
      } label: {
        Image(systemName: "sidebar.left")
          .font(.system(size: 10.5, weight: .bold))
          .foregroundStyle(RMP5.muted)
          .frame(width: 20, height: 21)
      }
      .buttonStyle(.plain)
      .help("收起左栏")
    }
    .padding(.horizontal, 7)
    .padding(.vertical, 6)
    .background(Color.white)
    .overlay(Rectangle().stroke(P5.ink, lineWidth: 1.5))
    .background(P5.ink.offset(x: 2, y: 2))
  }

  private var smartViewsSection: some View {
    let counts = store.smartCounts
    return VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text("智能视图")
          .font(.system(size: 10, weight: .heavy))
          .tracking(1.2)
          .foregroundStyle(RMP5.muted)
        Spacer()
      }
      .padding(.horizontal, 2)

      LazyVGrid(columns: bentoColumns, spacing: 5) {
        ForEach(ReminderSmartView.allCases) { smart in
          let active = store.selection == .smart(smart)
          let accent = RMP5.cachedColor(smart.accentHex)
          Button {
            store.selectSidebar(.smart(smart))
          } label: {
            VStack(alignment: .leading, spacing: 4) {
              HStack {
                ZStack {
                  Rectangle()
                    .fill(active ? P5.red : accent.opacity(0.14))
                  Image(systemName: smart.symbolName)
                    .font(.system(size: 9.5, weight: .black))
                    .foregroundStyle(active ? Color.white : accent)
                }
                .frame(width: 18, height: 18)

                Spacer(minLength: 2)

                Text("\(counts[smart] ?? 0)")
                  .font(P5.numeral(15))
                  .foregroundStyle(active ? Color.white : P5.ink)
                  .lineLimit(1)
              }

              Text(smart.title)
                .font(.system(size: 10.8, weight: .heavy))
                .foregroundStyle(active ? Color.white.opacity(0.92) : RMP5.muted)
                .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(active ? P5.ink : Color.white)
            .overlay(Rectangle().stroke(active ? P5.ink : RMP5.border, lineWidth: 1.5))
            .background {
              if active {
                P5.red.offset(x: 2.5, y: 2.5)
              }
            }
          }
          .buttonStyle(.plain)
        }
      }
    }
  }

  private var myListsSection: some View {
    let defaultTargetID = store.resolvedMailTargetCalendarID()
    return VStack(alignment: .leading, spacing: 4) {
      HStack {
        Text("我的列表")
          .font(.system(size: 10, weight: .heavy))
          .tracking(1.2)
          .foregroundStyle(RMP5.muted)
        Spacer()
        Text("★=今\(store.watchedTodayCount)/待\(store.watchedIncompleteCount)")
          .font(.system(size: 9.5, weight: .heavy))
          .foregroundStyle(P5.red)
          .lineLimit(1)
      }
      .padding(.horizontal, 2)
      .padding(.top, 4)

      ForEach(store.groupedCalendars, id: \.sourceTitle) { group in
        Text(group.sourceTitle)
          .font(.system(size: 9.5, weight: .heavy))
          .foregroundStyle(RMP5.muted)
          .padding(.horizontal, 4)
          .padding(.top, 4)

        ForEach(group.calendars) { cal in
          P5SidebarCalendarRow(
            calendar: cal,
            count: store.incompleteCount(inCalendar: cal.id),
            isActive: store.selection == .list(cal.id),
            isWatched: store.isCalendarWatched(cal.id),
            isDefaultWriteTarget: defaultTargetID == cal.id,
            onSelect: { store.selectSidebar(.list(cal.id)) },
            onToggleWatch: { store.toggleWatchedCalendar(cal.id) },
            onSetDefaultWriteTarget: {
              store.preferredMailTargetCalendarID = cal.id
              store.showHud("已将「\(cal.title)」设为默认写入列表", tag: "默认列表")
            },
            onCreateTodoInList: {
              store.selectSidebar(.list(cal.id))
              store.applyQuickDuePreset(.today)
              store.triggerFocusQuickInput()
            },
            onEdit: { store.editingCalendar = cal },
            onDelete: { Task { await store.deleteCalendar(id: cal.id) } }
          )
        }
      }

      Button {
        store.showNewListSheet = true
      } label: {
        Text("＋ 新建提醒事项列表")
          .font(.system(size: 11, weight: .heavy))
          .foregroundStyle(P5.ink)
          .frame(maxWidth: .infinity)
          .padding(.vertical, 6)
          .background(Color.white)
          .overlay(Rectangle().stroke(P5.ink, lineWidth: 1.2))
      }
      .buttonStyle(.plain)
      .padding(.top, 6)
    }
  }

  private var sidebarFooter: some View {
    HStack(spacing: 4) {
      HStack(spacing: 3) {
        Text("今 \(store.watchedTodayCount)")
          .font(.system(size: 9.5, weight: .black))
          .foregroundStyle(.white)
          .padding(.horizontal, 4.5)
          .padding(.vertical, 1.5)
          .background(store.watchedTodayCount > 0 ? P5.red : RMP5.green)
        Text("待 \(store.watchedIncompleteCount)")
          .font(.system(size: 9.5, weight: .black))
          .foregroundStyle(P5.ink)
          .padding(.horizontal, 4.5)
          .padding(.vertical, 1.5)
          .background(Color.white)
          .overlay(Rectangle().stroke(P5.ink, lineWidth: 1))
      }
      Spacer(minLength: 2)
      Button {
        store.applyQuickDuePreset(.today)
        store.triggerFocusQuickInput()
      } label: {
        Text("＋新建")
          .font(RMP5.mono(9.8, weight: .bold))
          .foregroundStyle(P5.ink)
          .padding(.horizontal, 6)
          .padding(.vertical, 2)
          .background(Color.white)
          .overlay(Rectangle().stroke(RMP5.border, lineWidth: 1))
      }
      .buttonStyle(.plain)
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 7)
    .overlay(alignment: .top) {
      Rectangle().fill(RMP5.border).frame(height: 1)
    }
  }
}

private struct P5SidebarCalendarRow: View {
  let calendar: ReminderCalendarItem
  let count: Int
  let isActive: Bool
  let isWatched: Bool
  let isDefaultWriteTarget: Bool
  let onSelect: () -> Void
  let onToggleWatch: () -> Void
  let onSetDefaultWriteTarget: () -> Void
  let onCreateTodoInList: () -> Void
  let onEdit: () -> Void
  let onDelete: () -> Void

  @State private var isHovered = false

  var body: some View {
    HStack(spacing: 5) {
      Circle()
        .fill(isActive ? Color.white : RMP5.cachedColor(calendar.colorHex))
        .frame(width: 8, height: 8)

      Text(calendar.title)
        .font(.system(size: 11.5, weight: .bold))
        .foregroundStyle(isActive ? Color.white : P5.ink)
        .lineLimit(1)
        .truncationMode(.tail)

      Spacer(minLength: 2)

      Button(action: onToggleWatch) {
        Text("★")
          .font(.system(size: 11, weight: .black))
          .foregroundStyle(
            isWatched
              ? (isActive ? Color.white : P5.red)
              : (isActive ? Color.white.opacity(0.38) : RMP5.muted.opacity(0.35))
          )
          .frame(width: 17, height: 18)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help(isWatched ? "已计入「需要关注 待(n)」，点击移出" : "点击将该列表未完成项计入「需要关注 待(n)」")

      Text("\(count)")
        .font(P5.numeral(10.5))
        .foregroundStyle(isActive ? Color.white : P5.ink)
        .padding(.horizontal, 5)
        .padding(.vertical, 1)
        .background(isActive ? Color.black.opacity(0.28) : Color.black.opacity(0.07))
    }
    .padding(.horizontal, 7)
    .padding(.vertical, 5)
    .background(isActive ? P5.red : (isHovered ? Color.white.opacity(0.75) : Color.clear))
    .overlay(
      Rectangle().stroke(
        isActive ? P5.ink : (isHovered ? RMP5.line : Color.clear),
        lineWidth: 1
      )
    )
    .background {
      if isActive {
        P5.ink.offset(x: 2, y: 2)
      }
    }
    .overlay(alignment: .trailing) {
      if isHovered && calendar.allowsModifications {
        HStack(spacing: 2) {
          Button(action: onEdit) {
            Image(systemName: "pencil")
              .font(.system(size: 9.5, weight: .bold))
              .frame(width: 18, height: 18)
          }
          .buttonStyle(.plain)
          .help("编辑列表")

          if !calendar.isDefault {
            Button(action: onDelete) {
              Image(systemName: "trash")
                .font(.system(size: 9.5, weight: .bold))
                .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .help("删除列表")
          }
        }
        .foregroundStyle(isActive ? Color.white : P5.ink)
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .background(isActive ? P5.red : Color.white.opacity(0.95))
        .padding(.trailing, 44)
      }
    }
    .contentShape(Rectangle())
    .onTapGesture(perform: onSelect)
    .onHover { isHovered = $0 }
    .contextMenu {
      Button(
        isWatched ? "移出刘海「今/待」监控 (★)" : "纳入刘海「今/待」监控 (★)",
        action: onToggleWatch
      )
      if calendar.allowsModifications {
        Button(action: onSetDefaultWriteTarget) {
          HStack {
            Text("设为邮件与微信默认写入列表")
            if isDefaultWriteTarget {
              Image(systemName: "checkmark")
            }
          }
        }
        Button("在此列表新建待办", action: onCreateTodoInList)
        Divider()
        Button("编辑列表…", action: onEdit)
        if !calendar.isDefault {
          Button("删除列表", role: .destructive, action: onDelete)
        }
      }
    }
  }
}

// MARK: - Center Main Column

private struct P5RemindersMainColumnView: View {
  @Bindable var store: RemindersStore
  let centerWidth: CGFloat

  private static let completedDisplayLimit = 40

  @State private var inlineEditingId: String?
  @State private var showAllCompleted = false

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
            .overlay(Rectangle().stroke(RMP5.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help("展开左栏")
      }

      VStack(alignment: .leading, spacing: 1) {
        HStack(spacing: 5) {
          Rectangle()
            .fill(RMP5.cachedColor(store.currentHeaderColorHex))
            .frame(width: 8, height: 8)
          Text(store.currentHeaderTitle)
            .font(.system(size: 13.5, weight: .black))
            .foregroundStyle(P5.ink)
            .lineLimit(1)
            .truncationMode(.tail)
        }

        Text(headerSubtitle(pending: pendingCount, overdue: overdueCount, done: doneCount))
          .font(.system(size: 10, weight: .medium))
          .foregroundStyle(RMP5.muted)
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
            .overlay(Rectangle().stroke(store.showCompletedInList ? P5.ink : RMP5.border, lineWidth: 1))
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
    .frame(height: RMP5.toolbarHeight)
    .background(Color.white.opacity(0.68))
    .overlay(alignment: .bottom) {
      Rectangle().fill(RMP5.line).frame(height: 1)
    }
  }

  private func headerSubtitle(pending: Int, overdue: Int, done: Int) -> String {
    if case .smart(.completed) = store.selection {
      return "共 \(done) 项已完成事项 · 双击打开检查器"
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
          .foregroundStyle(RMP5.muted)
      }
      .padding(.horizontal, 7)
      .frame(height: 26)
      .background(store.filterPriority != nil ? RMP5.redSoft : Color.white)
      .overlay(Rectangle().stroke(store.filterPriority != nil ? P5.red : RMP5.border, lineWidth: 1))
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
          .foregroundStyle(RMP5.muted)
      }
      .padding(.horizontal, 7)
      .frame(height: 26)
      .background(Color.white)
      .overlay(Rectangle().stroke(RMP5.border, lineWidth: 1))
    }
    .menuStyle(.button)
    .buttonStyle(.plain)
    .menuIndicator(.hidden)
    .fixedSize()
  }

  // MARK: - 3-Section List (With Default Collapsed & Capped Completed History)

  private var listScrollArea: some View {
    let overdue = store.overdueReminders
    let pending = store.pendingReminders
    let completed = store.completedReminders
    let isDedicatedCompletedView = (store.selection == .smart(.completed))
    let isCompletedExpanded = isDedicatedCompletedView || !store.completedSectionCollapsed

    return Group {
      if overdue.isEmpty && pending.isEmpty && completed.isEmpty {
        emptyStateView
      } else {
        let showListPill = store.isSmartViewActive
        let selectedId = store.selectedReminderId
        let editingId = inlineEditingId
        ScrollView(.vertical, showsIndicators: true) {
          LazyVStack(alignment: .leading, spacing: 6) {
            if !overdue.isEmpty {
              sectionHeader(title: "已逾期", count: overdue.count, isDanger: true, isCompletedSection: false, isExpanded: true)
              reminderRows(items: overdue, showListPill: showListPill, selectedId: selectedId, editingId: editingId)
            }
            if !pending.isEmpty {
              sectionHeader(
                title: overdue.isEmpty ? "提醒事项" : "待处理",
                count: pending.count,
                isDanger: false,
                isCompletedSection: false,
                isExpanded: true
              )
              reminderRows(items: pending, showListPill: showListPill, selectedId: selectedId, editingId: editingId)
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
                let visibleCompleted = showAllCompleted
                  ? completed
                  : Array(completed.prefix(Self.completedDisplayLimit))
                reminderRows(
                  items: visibleCompleted,
                  showListPill: showListPill,
                  selectedId: selectedId,
                  editingId: editingId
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
                      .overlay(Rectangle().stroke(RMP5.border, lineWidth: 1))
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
            .foregroundStyle(RMP5.muted)
        }
        Text(title)
          .font(.system(size: 11, weight: .black))
          .foregroundStyle(isDanger ? P5.red : RMP5.muted)
        Text("\(count)")
          .font(P5.numeral(10.5))
          .foregroundStyle(isDanger ? Color.white : P5.ink)
          .padding(.horizontal, 6)
          .padding(.vertical, 1)
          .background(isDanger ? P5.red : RMP5.line)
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
    editingId: String?
  ) -> some View {
    let writableCalendars = store.calendars.filter(\.allowsModifications)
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
        onSelect: {
          if store.selectedReminderId != item.id {
            store.selectedReminderId = item.id
          }
        },
        onOpenInspector: {
          if store.selectedReminderId != item.id {
            store.selectedReminderId = item.id
          }
          if !store.inspectorOpen {
            store.inspectorOpen = true
          }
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
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(payload, forType: .string)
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
          .foregroundStyle(RMP5.muted)
          .multilineTextAlignment(.center)
      }
      .padding(24)
      .frame(maxWidth: 360)
      .background(Color.white)
      .overlay(Rectangle().stroke(P5.ink, lineWidth: 1.5))
      .background(RMP5.shadowSoft.offset(x: 4, y: 4))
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
        .foregroundStyle(RMP5.muted)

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
            .foregroundStyle(RMP5.muted)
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
    .overlay(Rectangle().stroke(focused ? P5.red : RMP5.border, lineWidth: focused ? 1.5 : 1))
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

// MARK: - Quick Capture Bar (Flow-Wrapping Metadata)

private struct P5QuickCaptureBarView: View {
  @Bindable var store: RemindersStore

  @State private var showQuickDatePopover = false
  @FocusState private var quickTitleFocused: Bool

  private var selectedQuickCalendarTitle: String {
    if let id = store.quickCalendarId, let cal = store.calendar(for: id) {
      return cal.title
    }
    return store.calendars.first?.title ?? "默认列表"
  }

  var body: some View {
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
        .fill(RMP5.line)
        .frame(height: 1)
        .padding(.leading, 26)

      TagFlowLayout(spacing: 6) {
        HStack(spacing: 4) {
          Text("时间:")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(RMP5.muted)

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
                  .background(isPresetOn ? P5.red : RMP5.fieldPaper)
                  .overlay(Rectangle().stroke(isPresetOn ? P5.ink : RMP5.line, lineWidth: 1))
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
            .foregroundStyle(isCustomDue ? Color.white : RMP5.muted)
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background(isCustomDue ? P5.ink : Color.white)
            .overlay(Rectangle().stroke(isCustomDue ? P5.ink : RMP5.line, lineWidth: 1))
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
                .foregroundStyle(RMP5.muted)
                .frame(width: 18, height: 18)
                .background(RMP5.chipBg)
            }
            .buttonStyle(.plain)
            .help("清除提醒时间（设为无截止日期）")
          }
        }

        HStack(spacing: 4) {
          Text("优先级:")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(RMP5.muted)

          HStack(spacing: 0) {
            ForEach(ReminderPriority.allCases) { prio in
              let active = store.quickPriority == prio
              Button {
                store.quickPriority = prio
              } label: {
                Text(prio.displayName)
                  .font(.system(size: 10.5, weight: .bold))
                  .foregroundStyle(active ? Color.white : RMP5.muted)
                  .padding(.horizontal, 7)
                  .frame(height: 22)
                  .background(active ? P5.ink : RMP5.fieldPaper)
              }
              .buttonStyle(.plain)
            }
          }
          .overlay(Rectangle().stroke(RMP5.line, lineWidth: 1))
        }

        if !store.calendars.isEmpty {
          HStack(spacing: 4) {
            Text("列表:")
              .font(.system(size: 10.5, weight: .semibold))
              .foregroundStyle(RMP5.muted)

            Menu {
              ForEach(store.calendars) { cal in
                Button {
                  store.quickCalendarId = cal.id
                } label: {
                  HStack {
                    Text(cal.title)
                    if (store.quickCalendarId ?? store.calendars.first?.id) == cal.id {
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
                  .foregroundStyle(RMP5.muted)
              }
              .padding(.horizontal, 7)
              .frame(maxWidth: 118)
              .frame(height: 22)
              .background(RMP5.fieldPaper)
              .overlay(Rectangle().stroke(RMP5.line, lineWidth: 1))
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
            .foregroundStyle(store.quickIsUrgent ? Color.white : RMP5.muted)
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background(store.quickIsUrgent ? P5.red : RMP5.fieldPaper)
            .overlay(Rectangle().stroke(store.quickIsUrgent ? P5.ink : RMP5.line, lineWidth: 1))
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

// MARK: - Single Reminder Row (Zero Observation Coupling, 0ms Tap, Overlay Hover)

private struct P5InlineReminderTitleEditor: View {
  let initialTitle: String
  let onCommit: (String) -> Void
  let onCancel: () -> Void

  @State private var draft: String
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
      .background(RMP5.fieldPaper)
      .overlay(Rectangle().stroke(P5.red, lineWidth: 1.5))
      .focused($focused)
      .onAppear { focused = true }
      .onSubmit { onCommit(draft) }
      .onExitCommand(perform: onCancel)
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
  let onSelect: () -> Void
  let onOpenInspector: () -> Void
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
      && lhs.writableCalendars == rhs.writableCalendars
  }

  private var listColor: Color {
    if let hex = displayInfo?.calendarColorHex {
      return RMP5.cachedColor(hex)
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
            .foregroundStyle(item.isCompleted ? RMP5.muted : P5.ink)
            .strikethrough(item.isCompleted)
            .lineLimit(2)
        }

        if let notesPreview {
          Text(notesPreview)
            .font(.system(size: 11))
            .foregroundStyle(RMP5.muted)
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
                  (overdue && !item.isCompleted) ? P5.red : (isToday ? RMP5.blue : RMP5.muted)
                )
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                  (overdue && !item.isCompleted) ? RMP5.redSoft : (isToday ? RMP5.blueSoft : RMP5.chipBg)
                )
            }

            if item.earlyReminder != .none {
              Text("🔔 \(item.earlyReminder.displayName)")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(RMP5.muted)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(RMP5.chipBg)
            }

            if item.recurrence != .none {
              Text("↻ \(item.recurrence.displayName)")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(RMP5.muted)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(RMP5.chipBg)
            }

            if hasURL {
              Button(action: onOpenURL) {
                Text(
                  isMailLink
                    ? "✉️ 打开对应邮件"
                    : (isWeChatLink ? "💬 查看对应微信摘要" : "🔗 打开链接")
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
                  .foregroundStyle(RMP5.muted)
                  .lineLimit(1)
              }
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(RMP5.chipBg)
            }
          }
          .padding(.top, 2)
        }
      }
      .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

      if let badge = item.priority.badgeSymbol {
        Text(badge)
          .font(RMP5.mono(11, weight: .black))
          .foregroundStyle(item.priority == .high ? P5.red : P5.ink)
          .padding(.horizontal, 5)
          .padding(.vertical, 2)
          .background(item.priority == .high ? RMP5.redSoft : RMP5.chipBg)
      }
    }
    .padding(.horizontal, 11)
    .padding(.vertical, 9)
    .background(item.isCompleted ? RMP5.fieldPaper : Color.white)
    .overlay(
      Rectangle().stroke(
        isSelected || isHovered ? P5.ink : RMP5.line,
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
              .background(RMP5.fieldPaper)
              .overlay(Rectangle().stroke(P5.ink, lineWidth: 1))
          }

          Button("删除", action: onDelete)
            .buttonStyle(.plain)
            .font(.system(size: 10.5, weight: .bold))
            .foregroundStyle(P5.red)
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background(RMP5.redSoft)
            .overlay(Rectangle().stroke(P5.red, lineWidth: 1))
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
        .background((item.isCompleted ? RMP5.fieldPaper : Color.white).opacity(0.96))
        .padding(.top, 5)
        .padding(.trailing, 7)
      }
    }
    .opacity(item.isCompleted ? 0.72 : 1.0)
    .contentShape(Rectangle())
    .onTapGesture {
      if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
        onOpenInspector()
      } else {
        onSelect()
      }
    }
    .onHover { hovering in
      if isHovered != hovering {
        isHovered = hovering
      }
    }
    .contextMenu {
      Button(item.isCompleted ? "取消完成" : "标记为已完成", action: onToggleComplete)
      Button(
        isInspectorOpenForItem ? "收起详情检查器" : "打开详情检查器",
        action: onToggleInspector
      )
      Button("重命名标题", action: onStartEdit)

      Menu("快速改期") {
        Button("今天") { onApplyDuePreset(.today) }
        Button("今天 18:00") { onApplyDuePreset(.today18) }
        Button("明天 09:00") { onApplyDuePreset(.tomorrow09) }
        Button("周五 18:00") { onApplyDuePreset(.friday18) }
        Button("下周一 09:00") { onApplyDuePreset(.nextMonday09) }
        Divider()
        Button("清除提醒时间") { onApplyDuePreset(.noDate) }
          .disabled(item.dueDate == nil)
      }

      Menu("优先级") {
        ForEach([ReminderPriority.high, .medium, .low, .none]) { prio in
          Button {
            onSetPriority(prio)
          } label: {
            HStack {
              Text(prio.filterDisplayName)
              if item.priority == prio {
                Image(systemName: "checkmark")
              }
            }
          }
        }
      }

      if !writableCalendars.isEmpty {
        Menu("移动到列表") {
          ForEach(writableCalendars) { cal in
            Button {
              onMoveToCalendar(cal.id)
            } label: {
              HStack {
                Text(cal.title)
                if item.calendarId == cal.id {
                  Image(systemName: "checkmark")
                }
              }
            }
          }
        }
      }

      if hasURL {
        Button(
          isMailLink
            ? "打开对应 Apple Mail 邮件"
            : (isWeChatLink ? "查看对应微信摘要" : "打开关联链接"),
          action: onOpenURL
        )
      }

      Button("复制待办标题") {
        onCopyText(item.title, "已复制待办标题")
      }
      Button("复制标题与备注") {
        let trimmedNotes = item.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let combined = trimmedNotes.isEmpty ? item.title : "\(item.title)\n\(trimmedNotes)"
        onCopyText(combined, "已复制待办标题与备注")
      }

      Divider()
      Button("删除提醒", role: .destructive, action: onDelete)
    }
  }
}

// MARK: - Right Inspector (Responsive 268pt..300pt Inline or Overlay Drawer)

private struct P5ReminderInspectorView: View {
  let store: RemindersStore
  let width: CGFloat
  let isOverlayDrawer: Bool

  @State private var showDateTimePopover = false

  var body: some View {
    VStack(spacing: 0) {
      if let item = store.selectedReminder {
        headerBar(for: item)

        ScrollView(.vertical, showsIndicators: false) {
          VStack(alignment: .leading, spacing: 10) {
            P5InspectorContentCardView(item: item, store: store)
            card2Schedule(for: item)
            card3Organization(for: item)
            P5InspectorMetadataRow(
              sourceTitle: store.calendar(for: item.calendarId)?.sourceTitle ?? "本机",
              creationDate: item.creationDate,
              lastModifiedDate: item.lastModifiedDate
            )
            .equatable()
          }
          .padding(10)
        }

        syncFooter
      } else {
        emptyInspector
      }
    }
    .frame(width: width)
    .frame(maxHeight: .infinity)
    .background(RMP5.inspectorPaper)
    .overlay(alignment: .leading) {
      Rectangle()
        .fill(isOverlayDrawer ? P5.ink : RMP5.border)
        .frame(width: isOverlayDrawer ? 1.5 : 1)
    }
    .clipped()
    .onChange(of: store.selectedReminderId) { _, _ in
      showDateTimePopover = false
    }
  }

  private func headerBar(for item: ReminderItem) -> some View {
    HStack(spacing: 6) {
      Button {
        Task { await store.toggleComplete(item.id) }
      } label: {
        Text(item.isCompleted ? "✓ 已完成" : "○ 标记完成")
          .font(.system(size: 11, weight: .heavy))
          .foregroundStyle(item.isCompleted ? Color.white : P5.ink)
          .padding(.horizontal, 9)
          .frame(height: 26)
          .background(item.isCompleted ? P5.ink : Color.white)
          .overlay(Rectangle().stroke(P5.ink, lineWidth: 1.2))
      }
      .buttonStyle(.plain)

      Spacer(minLength: 4)

      Button {
        Task { await store.deleteReminder(item.id) }
      } label: {
        Text("删除提醒")
          .font(.system(size: 11, weight: .heavy))
          .foregroundStyle(P5.red)
          .padding(.horizontal, 9)
          .frame(height: 26)
          .background(Color.white)
          .overlay(Rectangle().stroke(P5.red, lineWidth: 1.2))
      }
      .buttonStyle(.plain)

      Button {
        store.inspectorOpen = false
      } label: {
        Image(systemName: "xmark")
          .font(.system(size: 10, weight: .black))
          .foregroundStyle(P5.ink)
          .frame(width: 24, height: 26)
          .background(Color.white)
          .overlay(Rectangle().stroke(RMP5.border, lineWidth: 1))
      }
      .buttonStyle(.plain)
      .help("收起检查器")
    }
    .padding(.horizontal, 10)
    .frame(height: RMP5.toolbarHeight)
    .background(Color.white.opacity(0.5))
    .overlay(alignment: .bottom) {
      Rectangle().fill(RMP5.line).frame(height: 1)
    }
  }

  private func card2Schedule(for item: ReminderItem) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("时间与闹钟 (EventKit)")
        .font(.system(size: 10.5, weight: .black))
        .tracking(0.8)
        .foregroundStyle(RMP5.muted)

      HStack(spacing: 6) {
        Text("📅 提醒时间")
          .font(.system(size: 11.5, weight: .semibold))
          .foregroundStyle(P5.ink)
          .lineLimit(1)

        Spacer(minLength: 4)

        HStack(spacing: 4) {
          Button {
            showDateTimePopover.toggle()
          } label: {
            Text(item.dueDate != nil ? item.friendlyDateTimeText() : "未设置")
              .font(.system(size: 10.8, weight: item.dueDate != nil ? .bold : .medium))
              .foregroundStyle(item.dueDate != nil ? P5.ink : RMP5.muted)
              .lineLimit(1)
              .padding(.horizontal, 7)
              .frame(height: 24)
              .background(RMP5.fieldPaper)
              .overlay(Rectangle().stroke(item.dueDate != nil ? P5.ink : RMP5.border, lineWidth: 1))
          }
          .buttonStyle(.plain)
          .popover(isPresented: $showDateTimePopover, arrowEdge: .leading) {
            P5DateTimeWheelPopover(
              initialDate: item.dueDate,
              initialHasTime: item.hasTime,
              initialHour: item.dueTimeHour,
              initialMinute: item.dueTimeMinute,
              onConfirm: { date, hasTime, hour, minute in
                var updated = item
                updated.dueDate = date
                updated.hasTime = hasTime
                updated.dueTimeHour = hour
                updated.dueTimeMinute = minute
                if date == nil || !hasTime {
                  updated.isUrgent = false
                }
                showDateTimePopover = false
                Task { await store.updateReminder(updated) }
              },
              onClear: {
                var updated = item
                updated.dueDate = nil
                updated.hasTime = false
                updated.isUrgent = false
                showDateTimePopover = false
                Task { await store.updateReminder(updated) }
              },
              onCancel: {
                showDateTimePopover = false
              }
            )
          }

          if item.dueDate != nil {
            Button {
              var updated = item
              updated.dueDate = nil
              updated.hasTime = false
              updated.isUrgent = false
              Task { await store.updateReminder(updated) }
            } label: {
              Image(systemName: "xmark")
                .font(.system(size: 8.5, weight: .black))
                .foregroundStyle(RMP5.muted)
                .frame(width: 18, height: 18)
                .background(RMP5.chipBg)
            }
            .buttonStyle(.plain)
            .help("清除提醒时间")
          }
        }
      }
      .frame(minHeight: 26)

      HStack(spacing: 6) {
        Text("⏰ 紧急 (准时响铃闹钟)")
          .font(.system(size: 11.5, weight: .semibold))
          .foregroundStyle(item.isUrgent ? P5.red : P5.ink)
          .lineLimit(1)

        Spacer(minLength: 4)

        Toggle(
          "",
          isOn: Binding(
            get: { item.isUrgent },
            set: { enabled in
              var updated = item
              updated.isUrgent = enabled
              if enabled {
                if updated.dueDate == nil {
                  updated.dueDate = Calendar.current.startOfDay(for: Date())
                }
                if !updated.hasTime {
                  updated.hasTime = true
                }
              }
              Task { await store.updateReminder(updated) }
            }
          )
        )
        .labelsHidden()
        .toggleStyle(.checkbox)
        .tint(P5.red)
      }
      .frame(minHeight: 26)

      HStack(spacing: 6) {
        Text("↻ 重复规则")
          .font(.system(size: 11.5, weight: .semibold))
          .foregroundStyle(P5.ink)
          .lineLimit(1)

        Spacer(minLength: 4)

        Menu {
          ForEach(ReminderRecurrence.eventKitSupportedCases) { rec in
            Button {
              var updated = item
              updated.recurrence = rec
              Task { await store.updateReminder(updated) }
            } label: {
              HStack {
                Text(rec.displayName)
                if item.recurrence == rec { Image(systemName: "checkmark") }
              }
            }
          }
        } label: {
          inspectorMenuLabel(item.recurrence.displayName)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
      }
      .frame(minHeight: 26)

      HStack(spacing: 6) {
        Text("🔔 提前提醒")
          .font(.system(size: 11.5, weight: .semibold))
          .foregroundStyle(P5.ink)
          .lineLimit(1)

        Spacer(minLength: 4)

        Menu {
          ForEach(EarlyReminderOption.allCases) { opt in
            Button {
              var updated = item
              updated.earlyReminder = opt
              if opt != .none && updated.dueDate == nil {
                updated.dueDate = Calendar.current.startOfDay(for: Date())
              }
              Task { await store.updateReminder(updated) }
            } label: {
              HStack {
                Text(opt.displayName)
                if item.earlyReminder == opt { Image(systemName: "checkmark") }
              }
            }
          }
        } label: {
          inspectorMenuLabel(item.earlyReminder.displayName)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
      }
      .frame(minHeight: 26)
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 10)
    .background(Color.white)
    .overlay(Rectangle().stroke(P5.ink, lineWidth: 1.5))
    .background(RMP5.shadowSoft.offset(x: 3, y: 3))
  }

  private func card3Organization(for item: ReminderItem) -> some View {
    let currentCal = store.calendar(for: item.calendarId)
    let calColor = RMP5.cachedColor(currentCal?.colorHex ?? "#E60012")
    let calLabel = currentCal.map { "\($0.title) (\($0.sourceTitle))" } ?? "选择列表"

    return VStack(alignment: .leading, spacing: 8) {
      Text("列表与优先级")
        .font(.system(size: 10.5, weight: .black))
        .tracking(0.8)
        .foregroundStyle(RMP5.muted)

      HStack(spacing: 6) {
        HStack(spacing: 5) {
          Circle()
            .fill(calColor)
            .frame(width: 7, height: 7)
          Text("所属列表")
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(P5.ink)
            .lineLimit(1)
        }

        Spacer(minLength: 4)

        Menu {
          ForEach(store.calendars) { cal in
            Button {
              var updated = item
              updated.calendarId = cal.id
              Task { await store.updateReminder(updated) }
            } label: {
              HStack {
                Text("\(cal.title) (\(cal.sourceTitle))")
                if item.calendarId == cal.id { Image(systemName: "checkmark") }
              }
            }
          }
        } label: {
          inspectorMenuLabel(calLabel)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
      }
      .frame(minHeight: 26)

      HStack(spacing: 6) {
        Text("优先级")
          .font(.system(size: 11.5, weight: .semibold))
          .foregroundStyle(P5.ink)
          .lineLimit(1)

        Spacer(minLength: 6)

        HStack(spacing: 0) {
          ForEach(ReminderPriority.allCases) { prio in
            let active = item.priority == prio
            Button {
              var updated = item
              updated.priority = prio
              Task { await store.updateReminder(updated) }
            } label: {
              Text(prio.displayName)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(active ? Color.white : RMP5.muted)
                .frame(maxWidth: .infinity)
                .frame(height: 24)
                .background(active ? P5.ink : RMP5.fieldPaper)
            }
            .buttonStyle(.plain)
          }
        }
        .frame(minWidth: 120, maxWidth: 148)
        .overlay(Rectangle().stroke(RMP5.line, lineWidth: 1))
      }
      .frame(minHeight: 26)
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 10)
    .background(Color.white)
    .overlay(Rectangle().stroke(P5.ink, lineWidth: 1.5))
    .background(RMP5.shadowSoft.offset(x: 3, y: 3))
  }

  private func inspectorMenuLabel(_ text: String) -> some View {
    HStack(spacing: 4) {
      Text(text)
        .font(.system(size: 11, weight: .bold))
        .foregroundStyle(P5.ink)
        .lineLimit(1)
        .truncationMode(.tail)
      Image(systemName: "chevron.down")
        .font(.system(size: 8, weight: .bold))
        .foregroundStyle(RMP5.muted)
    }
    .padding(.horizontal, 8)
    .frame(maxWidth: 148, alignment: .trailing)
    .frame(height: 24)
    .background(RMP5.fieldPaper)
    .overlay(Rectangle().stroke(RMP5.border, lineWidth: 1))
  }

  private var syncFooter: some View {
    HStack(spacing: 6) {
      Circle()
        .fill(RMP5.green)
        .frame(width: 6, height: 6)
      Text("已与系统「提醒事项」及 iCloud 实时同步")
        .font(.system(size: 10.2, weight: .bold))
        .foregroundStyle(RMP5.green)
        .lineLimit(1)
      Spacer()
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 8)
    .overlay(alignment: .top) {
      Rectangle().fill(RMP5.line).frame(height: 1)
    }
  }

  private var emptyInspector: some View {
    VStack(spacing: 10) {
      HStack {
        Text("详情检查器")
          .font(.system(size: 12, weight: .black))
          .foregroundStyle(RMP5.muted)
        Spacer()
        Button {
          store.inspectorOpen = false
        } label: {
          Image(systemName: "xmark")
            .font(.system(size: 10, weight: .black))
            .foregroundStyle(P5.ink)
            .frame(width: 24, height: 26)
            .background(Color.white)
            .overlay(Rectangle().stroke(RMP5.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help("收起检查器")
      }
      .padding(.horizontal, 10)
      .frame(height: RMP5.toolbarHeight)
      .background(Color.white.opacity(0.5))
      .overlay(alignment: .bottom) {
        Rectangle().fill(RMP5.line).frame(height: 1)
      }

      Spacer()
      Image(systemName: "checklist")
        .font(.system(size: 24, weight: .bold))
        .foregroundStyle(RMP5.muted)
      Text("未选中事项")
        .font(.system(size: 13, weight: .black))
        .foregroundStyle(P5.ink)
      Text("点击中间列表任意待办，可在此编辑标题、备注、关联跳转 URL、闹钟与重复规则。")
        .font(.system(size: 11.5))
        .foregroundStyle(RMP5.muted)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 20)
      Spacer()
    }
  }
}

// MARK: - Inspector Card 1 (Isolated Title + Notes + Mail/WeChat URL)

private struct P5InspectorContentCardView: View {
  let item: ReminderItem
  let store: RemindersStore

  private enum Field {
    case title, notes, url
  }

  @State private var draftTitle: String
  @State private var draftNotes: String
  @State private var draftURL: String
  @State private var loadedItemId: String?
  @State private var saveDebounceTask: Task<Void, Never>?
  @FocusState private var editingField: Field?

  init(item: ReminderItem, store: RemindersStore) {
    self.item = item
    self.store = store
    self._draftTitle = State(initialValue: item.title)
    self._draftNotes = State(initialValue: item.notes)
    self._draftURL = State(initialValue: item.urlString)
    self._loadedItemId = State(initialValue: item.id)
  }

  private var trimmedURL: String {
    draftURL.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var isDraftMailLink: Bool {
    trimmedURL.lowercased().hasPrefix("message://")
  }

  private var isDraftWeChatLink: Bool {
    WeChatDeepLinkBuilder.parse(trimmedURL) != nil
  }

  private var urlHeaderTitle: String {
    if isDraftMailLink {
      return "🔗 关联 URL (Apple Mail 邮件直达)"
    }
    if isDraftWeChatLink {
      return "🔗 关联 URL (微信群聊摘要直达)"
    }
    return "🔗 关联 URL"
  }

  private var urlOpenButtonTitle: String {
    if isDraftMailLink {
      return "✉️ 点击打开对应 Apple Mail 邮件"
    }
    if isDraftWeChatLink {
      return "💬 查看对应微信摘要"
    }
    return "↗ 打开关联链接"
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("内容与关联链接")
        .font(.system(size: 10.5, weight: .black))
        .tracking(0.8)
        .foregroundStyle(RMP5.muted)

      TextField("提醒标题", text: $draftTitle)
        .textFieldStyle(.plain)
        .font(.system(size: 12.8, weight: .heavy))
        .foregroundStyle(P5.ink)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(RMP5.fieldPaper)
        .overlay(Rectangle().stroke(editingField == .title ? P5.red : RMP5.line, lineWidth: 1))
        .focused($editingField, equals: .title)
        .onSubmit { flushPendingTextEdits(forItemId: item.id) }
        .onChange(of: draftTitle) { _, newValue in
          guard loadedItemId == item.id, newValue != item.title else { return }
          let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
          guard !trimmed.isEmpty else { return }
          scheduleDebouncedTextSave(for: item.id)
        }

      ZStack(alignment: .topLeading) {
        if draftNotes.isEmpty {
          Text("备注 / 待办总结…")
            .font(.system(size: 11.5))
            .foregroundStyle(RMP5.muted)
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
        }
        TextEditor(text: $draftNotes)
          .font(.system(size: 11.5))
          .foregroundStyle(P5.ink)
          .scrollContentBackground(.hidden)
          .padding(.horizontal, 4)
          .padding(.vertical, 3)
          .focused($editingField, equals: .notes)
      }
      .frame(minHeight: 74, maxHeight: 110)
      .background(RMP5.fieldPaper)
      .overlay(Rectangle().stroke(editingField == .notes ? P5.red : RMP5.line, lineWidth: 1))
      .onChange(of: draftNotes) { _, newNotes in
        guard loadedItemId == item.id, newNotes != item.notes else { return }
        scheduleDebouncedTextSave(for: item.id)
      }

      VStack(alignment: .leading, spacing: 6) {
        HStack {
          Text(urlHeaderTitle)
            .font(.system(size: 10.5, weight: .heavy))
            .foregroundStyle((isDraftMailLink || isDraftWeChatLink) ? P5.red : P5.ink)
            .lineLimit(1)
          Spacer(minLength: 0)
        }

        TextField("message://%3C...%3E、qundao://wechat?... 或 https://...", text: $draftURL)
          .textFieldStyle(.plain)
          .font(RMP5.mono(10.8, weight: .medium))
          .foregroundStyle(P5.ink)
          .padding(.horizontal, 7)
          .frame(height: 25)
          .background(Color.white)
          .overlay(Rectangle().stroke(editingField == .url ? P5.red : RMP5.border, lineWidth: 1))
          .focused($editingField, equals: .url)
          .onSubmit { flushPendingTextEdits(forItemId: item.id) }
          .onChange(of: draftURL) { _, newURL in
            guard loadedItemId == item.id, newURL != item.urlString else { return }
            scheduleDebouncedTextSave(for: item.id)
          }

        if !trimmedURL.isEmpty {
          Button {
            flushPendingTextEdits(forItemId: item.id)
            store.openURL(for: trimmedURL)
          } label: {
            Text(urlOpenButtonTitle)
              .font(.system(size: 10.8, weight: .black))
              .foregroundStyle(.white)
              .lineLimit(1)
              .frame(maxWidth: .infinity)
              .frame(height: 27)
              .background((isDraftMailLink || isDraftWeChatLink) ? P5.red : P5.ink)
              .overlay(Rectangle().stroke(P5.ink, lineWidth: 1.2))
          }
          .buttonStyle(.plain)
        }
      }
      .padding(8)
      .background(Color(red: 0.961, green: 0.953, blue: 0.929))
      .overlay(Rectangle().stroke(RMP5.line, lineWidth: 1))
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 10)
    .background(Color.white)
    .overlay(Rectangle().stroke(P5.ink, lineWidth: 1.5))
    .background(RMP5.shadowSoft.offset(x: 3, y: 3))
    .onChange(of: item.id) { oldId, newId in
      flushPendingTextEdits(forItemId: oldId)
      syncDrafts(from: item)
      loadedItemId = newId
    }
    .onChange(of: item.title) { _, newTitle in
      guard loadedItemId == item.id, editingField != .title, newTitle != draftTitle else { return }
      draftTitle = newTitle
    }
    .onChange(of: item.notes) { _, newNotes in
      guard loadedItemId == item.id, editingField != .notes, newNotes != draftNotes else { return }
      draftNotes = newNotes
    }
    .onChange(of: item.urlString) { _, newURL in
      guard loadedItemId == item.id, editingField != .url, newURL != draftURL else { return }
      draftURL = newURL
    }
    .onChange(of: editingField) { oldField, newField in
      if oldField != nil && newField != oldField {
        flushPendingTextEdits(forItemId: loadedItemId)
      }
    }
    .onDisappear {
      flushPendingTextEdits(forItemId: loadedItemId)
    }
  }

  private func syncDrafts(from reminder: ReminderItem) {
    draftTitle = reminder.title
    draftNotes = reminder.notes
    draftURL = reminder.urlString
  }

  private func scheduleDebouncedTextSave(for itemId: String) {
    saveDebounceTask?.cancel()
    saveDebounceTask = Task { @MainActor in
      try? await Task.sleep(nanoseconds: 450_000_000)
      guard !Task.isCancelled else { return }
      flushPendingTextEdits(forItemId: itemId)
    }
  }

  private func flushPendingTextEdits(forItemId itemId: String?) {
    saveDebounceTask?.cancel()
    saveDebounceTask = nil
    guard let itemId, let current = store.reminder(for: itemId) else { return }

    let titleChanged = draftTitle != current.title
    let trimmedTitle = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    let resolvedTitle = (titleChanged && !trimmedTitle.isEmpty) ? trimmedTitle : current.title
    guard resolvedTitle != current.title || draftNotes != current.notes || draftURL != current.urlString else {
      return
    }

    var updated = current
    updated.title = resolvedTitle
    updated.notes = draftNotes
    updated.urlString = draftURL
    Task { await store.updateReminder(updated) }
  }
}

private struct P5InspectorMetadataRow: View, Equatable {
  let sourceTitle: String
  let creationDate: Date?
  let lastModifiedDate: Date?

  private static let formatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "MM-dd HH:mm"
    return f
  }()

  static func == (lhs: P5InspectorMetadataRow, rhs: P5InspectorMetadataRow) -> Bool {
    lhs.sourceTitle == rhs.sourceTitle
      && lhs.creationDate == rhs.creationDate
      && lhs.lastModifiedDate == rhs.lastModifiedDate
  }

  var body: some View {
    HStack {
      Text("来源：\(sourceTitle) · 创建 \(Self.format(creationDate))")
        .lineLimit(1)
      Spacer(minLength: 4)
      Text("同步 \(Self.format(lastModifiedDate))")
        .font(RMP5.mono(10, weight: .regular))
        .lineLimit(1)
    }
    .font(.system(size: 10.2))
    .foregroundStyle(RMP5.muted)
    .padding(.horizontal, 2)
    .padding(.top, 2)
  }

  private static func format(_ date: Date?) -> String {
    guard let date else { return "—" }
    return formatter.string(from: date)
  }
}

// MARK: - Calendar Editor Sheet (P5 Styled)

private struct ReminderCalendarEditorSheet: View {
  let editingCalendar: ReminderCalendarItem?
  let availableSources: [ReminderSourceInfo]
  let onSave: (String, String, String?, Bool) -> Void
  let onCancel: () -> Void

  @State private var name: String
  @State private var selectedColorHex: String
  @State private var selectedSourceId: String
  @State private var includeInWatched: Bool

  init(
    editingCalendar: ReminderCalendarItem?,
    availableSources: [ReminderSourceInfo],
    initialWatched: Bool,
    onSave: @escaping (String, String, String?, Bool) -> Void,
    onCancel: @escaping () -> Void
  ) {
    self.editingCalendar = editingCalendar
    self.availableSources = availableSources
    self.onSave = onSave
    self.onCancel = onCancel

    _name = State(initialValue: editingCalendar?.title ?? "")
    _selectedColorHex = State(initialValue: editingCalendar?.colorHex ?? "#E60012")
    _selectedSourceId = State(initialValue: availableSources.first?.id ?? "")
    _includeInWatched = State(initialValue: initialWatched)
  }

  private var trimmedName: String {
    name.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Text(editingCalendar == nil ? "＋ 新建提醒事项列表 (EventKit)" : "编辑提醒事项列表")
          .font(.system(size: 14, weight: .black))
          .foregroundStyle(.white)
        Spacer()
        Button(action: onCancel) {
          Text("关闭 ✕")
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .overlay(Rectangle().stroke(Color.white.opacity(0.4), lineWidth: 1))
        }
        .buttonStyle(.plain)
      }
      .padding(.horizontal, 18)
      .padding(.vertical, 13)
      .background(P5.ink)

      VStack(alignment: .leading, spacing: 14) {
        VStack(alignment: .leading, spacing: 5) {
          Text("列表名称")
            .font(.system(size: 11.5, weight: .heavy))
            .foregroundStyle(P5.ink)

          TextField("例如：邮件待办 / 客户跟进", text: $name)
            .textFieldStyle(.plain)
            .font(.system(size: 12.5, weight: .semibold))
            .padding(.horizontal, 9)
            .frame(height: 32)
            .background(Color.white)
            .overlay(Rectangle().stroke(P5.ink, lineWidth: 1.5))
            .onSubmit {
              if !trimmedName.isEmpty {
                onSave(trimmedName, selectedColorHex, selectedSourceId.isEmpty ? nil : selectedSourceId, includeInWatched)
              }
            }
        }

        VStack(alignment: .leading, spacing: 6) {
          Text("列表颜色")
            .font(.system(size: 11.5, weight: .heavy))
            .foregroundStyle(P5.ink)

          HStack(spacing: 9) {
            ForEach(ReminderColorPalette.presetColors, id: \.hex) { preset in
              let selected = selectedColorHex.caseInsensitiveCompare(preset.hex) == .orderedSame
              Button {
                selectedColorHex = preset.hex
              } label: {
                Circle()
                  .fill(RMP5.cachedColor(preset.hex))
                  .frame(width: 22, height: 22)
                  .overlay(Circle().strokeBorder(Color.white, lineWidth: selected ? 2 : 0))
                  .overlay(
                    Circle()
                      .strokeBorder(selected ? P5.ink : Color.clear, lineWidth: 2)
                      .padding(-2)
                  )
              }
              .buttonStyle(.plain)
              .help(preset.name)
            }
          }
        }

        if editingCalendar == nil && !availableSources.isEmpty {
          VStack(alignment: .leading, spacing: 5) {
            Text("账户来源 (EKSource)")
              .font(.system(size: 11.5, weight: .heavy))
              .foregroundStyle(P5.ink)

            Picker("", selection: $selectedSourceId) {
              ForEach(availableSources) { src in
                Text(src.title).tag(src.id)
              }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: .infinity, alignment: .leading)
          }
        }

        Toggle(isOn: $includeInWatched) {
          Text("同时纳入「需要关注 / 刘海」的 待(n) 未完成计数")
            .font(.system(size: 12, weight: .bold))
            .foregroundStyle(P5.ink)
        }
        .toggleStyle(.checkbox)
        .tint(P5.red)
      }
      .padding(18)
      .background(P5.mainPaper)

      HStack(spacing: 8) {
        Spacer()
        Button("取消", action: onCancel)
          .buttonStyle(P5ButtonStyle(kind: .secondary, compact: true))

        Button(editingCalendar == nil ? "创建列表" : "保存修改") {
          onSave(trimmedName, selectedColorHex, selectedSourceId.isEmpty ? nil : selectedSourceId, includeInWatched)
        }
        .buttonStyle(P5ButtonStyle(kind: .primary, compact: true))
        .disabled(trimmedName.isEmpty)
      }
      .padding(.horizontal, 18)
      .padding(.vertical, 12)
      .background(RMP5.sidebarPaper)
      .overlay(alignment: .top) {
        Rectangle().fill(RMP5.line).frame(height: 1)
      }
    }
    .frame(width: 380)
    .overlay(Rectangle().stroke(P5.ink, lineWidth: 2))
  }
}

// MARK: - P5 Date & Time Wheel Popover

private final class P5TimeInputBridge {
  var currentText: String
  init(_ text: String) {
    self.currentText = text
  }
}

private struct P5DateTimeWheelPopover: View {
  let initialDate: Date?
  let initialHasTime: Bool
  let initialHour: Int
  let initialMinute: Int
  let onConfirm: (Date?, Bool, Int, Int) -> Void
  let onClear: () -> Void
  let onCancel: () -> Void

  @State private var draftDate: Date?
  @State private var draftHasTime: Bool
  @State private var draftHour: Int
  @State private var draftMinute: Int
  @State private var displayedMonth: Date
  @State private var timeBridge: P5TimeInputBridge

  private static let calendar: Calendar = {
    var cal = Calendar(identifier: .gregorian)
    cal.firstWeekday = 2
    return cal
  }()

  init(
    initialDate: Date?,
    initialHasTime: Bool,
    initialHour: Int,
    initialMinute: Int,
    onConfirm: @escaping (Date?, Bool, Int, Int) -> Void,
    onClear: @escaping () -> Void,
    onCancel: @escaping () -> Void
  ) {
    self.initialDate = initialDate
    self.initialHasTime = initialHasTime
    self.initialHour = initialHour
    self.initialMinute = initialMinute
    self.onConfirm = onConfirm
    self.onClear = onClear
    self.onCancel = onCancel

    let seedDate = initialDate ?? Date()
    let initialText = initialHasTime ? String(format: "%02d:%02d", initialHour, initialMinute) : ""
    _draftDate = State(initialValue: initialDate ?? Self.calendar.startOfDay(for: Date()))
    _draftHasTime = State(initialValue: initialHasTime)
    _draftHour = State(initialValue: initialHour)
    _draftMinute = State(initialValue: initialMinute)
    _displayedMonth = State(initialValue: seedDate)
    _timeBridge = State(initialValue: P5TimeInputBridge(initialText))
  }

  private var summaryText: String {
    ReminderItem.formatFriendlyDateTime(
      dueDate: draftDate,
      hasTime: draftHasTime,
      hour: draftHour,
      minute: draftMinute
    )
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Text("选择提醒时间")
          .font(.system(size: 13, weight: .black))
          .foregroundStyle(.white)
        Spacer()
        Text(summaryText)
          .font(.system(size: 10.5, weight: .heavy))
          .foregroundStyle(.white)
          .padding(.horizontal, 7)
          .padding(.vertical, 2)
          .background(P5.red)
          .lineLimit(1)
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 9)
      .background(P5.ink)

      HStack(alignment: .top, spacing: 10) {
        P5MonthCalendarGridView(
          displayedMonth: $displayedMonth,
          draftDate: $draftDate
        )
        .frame(width: 214)

        P5TimeWheelPaneView(
          draftDate: $draftDate,
          draftHasTime: $draftHasTime,
          draftHour: $draftHour,
          draftMinute: $draftMinute,
          textBridge: timeBridge
        )
        .frame(width: 154)
      }
      .padding(11)
      .background(P5.mainPaper)

      Rectangle().fill(RMP5.line).frame(height: 1)

      HStack {
        Button("清除") {
          onClear()
        }
        .buttonStyle(.plain)
        .font(.system(size: 11.5, weight: .bold))
        .foregroundStyle(P5.red)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(RMP5.redSoft)
        .overlay(Rectangle().stroke(P5.red, lineWidth: 1))

        Spacer()

        Button("取消") {
          onCancel()
        }
        .buttonStyle(.plain)
        .font(.system(size: 11.5, weight: .bold))
        .foregroundStyle(P5.ink)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.white)
        .overlay(Rectangle().stroke(RMP5.border, lineWidth: 1))

        Button("确定") {
          if let parsed = FastTimeParser.parse(timeBridge.currentText) {
            if draftDate == nil {
              draftDate = Self.calendar.startOfDay(for: Date())
            }
            draftHasTime = true
            draftHour = parsed.hour
            draftMinute = parsed.minute
          }
          onConfirm(draftDate, draftHasTime, draftHour, draftMinute)
        }
        .buttonStyle(.plain)
        .font(.system(size: 11.5, weight: .black))
        .foregroundStyle(.white)
        .padding(.horizontal, 13)
        .padding(.vertical, 5)
        .background(P5.ink)
        .overlay(Rectangle().stroke(P5.ink, lineWidth: 1))
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 9)
      .background(RMP5.sidebarPaper)
    }
    .frame(width: 400)
    .overlay(Rectangle().stroke(P5.ink, lineWidth: 1.5))
  }
}

private struct P5TimeWheelPaneView: View {
  @Binding var draftDate: Date?
  @Binding var draftHasTime: Bool
  @Binding var draftHour: Int
  @Binding var draftMinute: Int
  let textBridge: P5TimeInputBridge

  @State private var timeInputText: String

  private static let calendar: Calendar = {
    var cal = Calendar(identifier: .gregorian)
    cal.firstWeekday = 2
    return cal
  }()
  private static let minuteOptions = [0, 5, 10, 15, 20, 25, 30, 35, 40, 45, 50, 55]
  private static let hourStrings = (0..<24).map { String(format: "%02d", $0) }
  private static let minuteStrings = minuteOptions.map { String(format: "%02d", $0) }

  init(
    draftDate: Binding<Date?>,
    draftHasTime: Binding<Bool>,
    draftHour: Binding<Int>,
    draftMinute: Binding<Int>,
    textBridge: P5TimeInputBridge
  ) {
    self._draftDate = draftDate
    self._draftHasTime = draftHasTime
    self._draftHour = draftHour
    self._draftMinute = draftMinute
    self.textBridge = textBridge
    self._timeInputText = State(initialValue: textBridge.currentText)
  }

  var body: some View {
    VStack(spacing: 6) {
      HStack(spacing: 6) {
        Toggle(
          isOn: Binding(
            get: { draftHasTime },
            set: { enabled in
              draftHasTime = enabled
              if enabled {
                if draftDate == nil {
                  draftDate = Self.calendar.startOfDay(for: Date())
                }
                let formatted = String(format: "%02d:%02d", draftHour, draftMinute)
                timeInputText = formatted
                textBridge.currentText = formatted
              } else {
                timeInputText = ""
                textBridge.currentText = ""
              }
            }
          )
        ) {
          Text("时间")
            .font(.system(size: 11.5, weight: .bold))
            .foregroundStyle(P5.ink)
        }
        .toggleStyle(.checkbox)

        Spacer()

        TextField("14:30", text: $timeInputText)
          .textFieldStyle(.plain)
          .font(RMP5.mono(11.5, weight: .bold))
          .multilineTextAlignment(.center)
          .frame(width: 68, height: 22)
          .background(RMP5.fieldPaper)
          .overlay(Rectangle().stroke(RMP5.border, lineWidth: 1))
          .onChange(of: timeInputText) { _, newValue in
            textBridge.currentText = newValue
          }
          .onSubmit {
            commitFastTimeIfValid()
          }
          .help("支持直输 14:30 或 1430")
      }

      HStack(spacing: 5) {
        Text("时")
          .font(.system(size: 10, weight: .bold))
          .foregroundStyle(RMP5.muted)
          .frame(maxWidth: .infinity)
        Text("分")
          .font(.system(size: 10, weight: .bold))
          .foregroundStyle(RMP5.muted)
          .frame(maxWidth: .infinity)
      }

      HStack(spacing: 5) {
        ScrollViewReader { proxy in
          ScrollView(.vertical, showsIndicators: true) {
            VStack(spacing: 1.5) {
              ForEach(0..<24, id: \.self) { h in
                let active = draftHasTime && draftHour == h
                Button {
                  selectHour(h)
                } label: {
                  Text(Self.hourStrings[h])
                    .font(RMP5.mono(11.5, weight: active ? .black : .medium))
                    .foregroundStyle(active ? Color.white : P5.ink)
                    .frame(maxWidth: .infinity)
                    .frame(height: 22)
                    .background(active ? P5.red : Color.clear)
                }
                .buttonStyle(.plain)
                .id("h-\(h)")
              }
            }
            .padding(3)
          }
          .frame(height: 168)
          .background(RMP5.fieldPaper)
          .overlay(Rectangle().stroke(RMP5.line, lineWidth: 1))
          .onAppear {
            DispatchQueue.main.async {
              proxy.scrollTo("h-\(draftHour)", anchor: .center)
            }
          }
        }

        ScrollViewReader { proxy in
          ScrollView(.vertical, showsIndicators: true) {
            VStack(spacing: 1.5) {
              ForEach(Array(Self.minuteOptions.enumerated()), id: \.element) { idx, m in
                let active = draftHasTime && draftMinute == m
                Button {
                  selectMinute(m)
                } label: {
                  Text(Self.minuteStrings[idx])
                    .font(RMP5.mono(11.5, weight: active ? .black : .medium))
                    .foregroundStyle(active ? Color.white : P5.ink)
                    .frame(maxWidth: .infinity)
                    .frame(height: 22)
                    .background(active ? P5.red : Color.clear)
                }
                .buttonStyle(.plain)
                .id("m-\(m)")
              }
            }
            .padding(3)
          }
          .frame(height: 168)
          .background(RMP5.fieldPaper)
          .overlay(Rectangle().stroke(RMP5.line, lineWidth: 1))
          .onAppear {
            let nearest = nearestMinuteSlot(draftMinute)
            DispatchQueue.main.async {
              proxy.scrollTo("m-\(nearest)", anchor: .center)
            }
          }
        }
      }
    }
    .padding(7)
    .background(Color.white)
    .overlay(Rectangle().stroke(RMP5.border, lineWidth: 1))
  }

  private func selectHour(_ h: Int) {
    if draftDate == nil { draftDate = Self.calendar.startOfDay(for: Date()) }
    draftHasTime = true
    draftHour = h
    let formatted = String(format: "%02d:%02d", draftHour, draftMinute)
    timeInputText = formatted
    textBridge.currentText = formatted
  }

  private func selectMinute(_ m: Int) {
    if draftDate == nil { draftDate = Self.calendar.startOfDay(for: Date()) }
    draftHasTime = true
    draftMinute = m
    let formatted = String(format: "%02d:%02d", draftHour, draftMinute)
    timeInputText = formatted
    textBridge.currentText = formatted
  }

  private func commitFastTimeIfValid() {
    if let parsed = FastTimeParser.parse(timeInputText) {
      if draftDate == nil { draftDate = Self.calendar.startOfDay(for: Date()) }
      draftHasTime = true
      draftHour = parsed.hour
      draftMinute = parsed.minute
      let formatted = String(format: "%02d:%02d", parsed.hour, parsed.minute)
      timeInputText = formatted
      textBridge.currentText = formatted
    }
  }

  private func nearestMinuteSlot(_ m: Int) -> Int {
    Self.minuteOptions.min(by: { abs($0 - m) < abs($1 - m) }) ?? 0
  }
}

private struct P5MonthCalendarGridView: View {
  @Binding var displayedMonth: Date
  @Binding var draftDate: Date?

  private static let calendar: Calendar = {
    var cal = Calendar(identifier: .gregorian)
    cal.firstWeekday = 2
    return cal
  }()
  private static let weekdays = ["一", "二", "三", "四", "五", "六", "日"]
  private static let gridCols = Array(repeating: GridItem(.flexible(), spacing: 2), count: 7)

  private struct CalendarCell: Identifiable {
    var id: Date { date }
    let date: Date
    let day: Int
    let isToday: Bool
    let isCurrentMonth: Bool
  }

  @State private var cells: [CalendarCell]
  @State private var monthTitle: String

  init(displayedMonth: Binding<Date>, draftDate: Binding<Date?>) {
    self._displayedMonth = displayedMonth
    self._draftDate = draftDate
    let initial = Self.buildGrid(for: displayedMonth.wrappedValue)
    self._monthTitle = State(initialValue: initial.title)
    self._cells = State(initialValue: initial.cells)
  }

  var body: some View {
    let selectedDay = draftDate.map { Self.calendar.startOfDay(for: $0) }

    VStack(spacing: 6) {
      HStack {
        Text(monthTitle)
          .font(.system(size: 11.5, weight: .black))
          .foregroundStyle(P5.ink)
        Spacer()
        HStack(spacing: 3) {
          navButton("chevron.left") { shiftMonth(-1) }
          Button("今") {
            let today = Self.calendar.startOfDay(for: Date())
            draftDate = today
            displayedMonth = today
          }
          .buttonStyle(.plain)
          .font(.system(size: 10.5, weight: .bold))
          .foregroundStyle(P5.ink)
          .frame(width: 22, height: 20)
          .background(RMP5.fieldPaper)
          .overlay(Rectangle().stroke(RMP5.border, lineWidth: 1))
          navButton("chevron.right") { shiftMonth(1) }
        }
      }

      HStack(spacing: 2) {
        ForEach(Self.weekdays, id: \.self) { wd in
          Text(wd)
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(RMP5.muted)
            .frame(maxWidth: .infinity)
            .frame(height: 16)
        }
      }

      LazyVGrid(columns: Self.gridCols, spacing: 2) {
        ForEach(cells) { cell in
          let isSelected = selectedDay == cell.date

          Button {
            draftDate = cell.date
            if !cell.isCurrentMonth {
              displayedMonth = cell.date
            }
          } label: {
            Text("\(cell.day)")
              .font(RMP5.mono(11, weight: (isSelected || cell.isToday) ? .black : .medium))
              .foregroundStyle(
                isSelected
                  ? Color.white
                  : (cell.isToday ? P5.red : (cell.isCurrentMonth ? P5.ink : RMP5.muted.opacity(0.45)))
              )
              .frame(maxWidth: .infinity)
              .frame(height: 24)
              .background(isSelected ? P5.ink : Color.clear)
              .overlay(
                Rectangle().stroke(cell.isToday && !isSelected ? P5.red : Color.clear, lineWidth: 1.2)
              )
          }
          .buttonStyle(.plain)
        }
      }
    }
    .padding(8)
    .background(Color.white)
    .overlay(Rectangle().stroke(RMP5.border, lineWidth: 1))
    .onChange(of: displayedMonth) { _, newMonth in
      let next = Self.buildGrid(for: newMonth)
      monthTitle = next.title
      cells = next.cells
    }
  }

  private func navButton(_ symbol: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 9.5, weight: .bold))
        .foregroundStyle(P5.ink)
        .frame(width: 20, height: 20)
        .background(RMP5.fieldPaper)
        .overlay(Rectangle().stroke(RMP5.border, lineWidth: 1))
    }
    .buttonStyle(.plain)
  }

  private func shiftMonth(_ delta: Int) {
    if let next = Self.calendar.date(byAdding: .month, value: delta, to: displayedMonth) {
      displayedMonth = next
    }
  }

  private static func buildGrid(for monthDate: Date) -> (title: String, cells: [CalendarCell]) {
    let comps = calendar.dateComponents([.year, .month], from: monthDate)
    let title = "\(comps.year ?? 2026)年 \(comps.month ?? 1)月"

    guard let monthInterval = calendar.dateInterval(of: .month, for: monthDate) else {
      return (title, [])
    }
    let firstOfMonth = monthInterval.start
    let weekday = calendar.component(.weekday, from: firstOfMonth)
    let startOffset = (weekday + 5) % 7
    guard let gridStart = calendar.date(byAdding: .day, value: -startOffset, to: firstOfMonth) else {
      return (title, [])
    }
    let targetMonth = comps.month ?? calendar.component(.month, from: monthDate)
    let todayStart = calendar.startOfDay(for: Date())

    let builtCells: [CalendarCell] = (0..<42).compactMap { idx in
      guard let rawDate = calendar.date(byAdding: .day, value: idx, to: gridStart) else { return nil }
      let d = calendar.startOfDay(for: rawDate)
      let dayComps = calendar.dateComponents([.month, .day], from: d)
      return CalendarCell(
        date: d,
        day: dayComps.day ?? 1,
        isToday: d == todayStart,
        isCurrentMonth: dayComps.month == targetMonth
      )
    }
    return (title, builtCells)
  }
}
