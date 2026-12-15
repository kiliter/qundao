import QundaoCore
import SwiftUI

// MARK: - Left Sidebar (Responsive 188pt..212pt, Collapsible)

struct P5RemindersSidebarView: View {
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
    .background(P5WorkPalette.sidebarPaper)
    .overlay(alignment: .trailing) {
      Rectangle().fill(P5WorkPalette.border).frame(width: 1)
    }
    .clipped()
  }

  private var syncStatusCard: some View {
    HStack(spacing: 6) {
      Circle()
        .fill(store.isSyncing ? P5.red : P5WorkPalette.green)
        .frame(width: 7, height: 7)

      VStack(alignment: .leading, spacing: 1) {
        Text("提醒事项 · 已连接")
          .font(.system(size: 10.8, weight: .black))
          .foregroundStyle(P5.ink)
          .lineLimit(1)

        Text(store.isSyncing ? "正在同步…" : store.lastSyncText)
          .font(.system(size: 9.8))
          .foregroundStyle(P5WorkPalette.muted)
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
          .background(P5WorkPalette.fieldPaper)
          .overlay(Rectangle().stroke(P5WorkPalette.border, lineWidth: 1))
      }
      .buttonStyle(.plain)
      .help("立即与本机 EventKit 双向同步")

      Button {
        store.sidebarCollapsed = true
      } label: {
        Image(systemName: "sidebar.left")
          .font(.system(size: 10.5, weight: .bold))
          .foregroundStyle(P5WorkPalette.muted)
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
          .foregroundStyle(P5WorkPalette.muted)
        Spacer()
      }
      .padding(.horizontal, 2)

      LazyVGrid(columns: bentoColumns, spacing: 5) {
        ForEach(ReminderSmartView.allCases) { smart in
          let active = store.selection == .smart(smart)
          let accent = P5WorkPalette.cachedColor(smart.accentHex)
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
                .foregroundStyle(active ? Color.white.opacity(0.92) : P5WorkPalette.muted)
                .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(active ? P5.ink : Color.white)
            .overlay(Rectangle().stroke(active ? P5.ink : P5WorkPalette.border, lineWidth: 1.5))
            .background {
              if active {
                P5.red.offset(x: 2.5, y: 2.5)
              }
            }
          }
          .buttonStyle(.plain)
          .accessibilityAddTraits(active ? .isSelected : [])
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
          .foregroundStyle(P5WorkPalette.muted)
        Spacer()
        Text("★=\(P5SplitTodoBadge.leftLabel(todayCount: store.watchedTodayCount, totalCount: store.watchedIncompleteCount))/\(P5SplitTodoBadge.rightLabel(totalCount: store.watchedIncompleteCount))")
          .font(.system(size: 9.5, weight: .heavy))
          .foregroundStyle(P5.red)
          .lineLimit(1)
      }
      .padding(.horizontal, 2)
      .padding(.top, 4)

      ForEach(store.groupedCalendars, id: \.sourceTitle) { group in
        Text(group.sourceTitle)
          .font(.system(size: 9.5, weight: .heavy))
          .foregroundStyle(P5WorkPalette.muted)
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
      P5SplitTodoBadge(
        todayCount: store.watchedTodayCount,
        totalCount: store.watchedIncompleteCount,
        fontSize: 9.2,
        horizontalPadding: 4.5,
        verticalPadding: 1.8,
        onDarkBackground: false
      )
      .help("已勾选监控列表：今日必做 \(store.watchedTodayCount) 项，全部未完成 \(store.watchedIncompleteCount) 项")

      Spacer(minLength: 2)

      Button {
        store.applyQuickDuePreset(.today)
        store.triggerFocusQuickInput()
      } label: {
        Text("＋新建")
          .font(P5WorkPalette.mono(9.8, weight: .bold))
          .foregroundStyle(P5.ink)
          .padding(.horizontal, 6)
          .padding(.vertical, 2)
          .background(Color.white)
          .overlay(Rectangle().stroke(P5WorkPalette.border, lineWidth: 1))
      }
      .buttonStyle(.plain)
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 7)
    .overlay(alignment: .top) {
      Rectangle().fill(P5WorkPalette.border).frame(height: 1)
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
      Button(action: onSelect) {
        HStack(spacing: 5) {
          Circle()
            .fill(isActive ? Color.white : P5WorkPalette.cachedColor(calendar.colorHex))
            .frame(width: 8, height: 8)

          Text(calendar.title)
            .font(.system(size: 11.5, weight: .bold))
            .foregroundStyle(isActive ? Color.white : P5.ink)
            .lineLimit(1)
            .truncationMode(.tail)

          Spacer(minLength: 2)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityAddTraits(isActive ? .isSelected : [])

      Button(action: onToggleWatch) {
        Text("★")
          .font(.system(size: 11, weight: .black))
          .foregroundStyle(
            isWatched
              ? (isActive ? Color.white : P5.red)
              : (isActive ? Color.white.opacity(0.38) : P5WorkPalette.muted.opacity(0.35))
          )
          .frame(width: 17, height: 18)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help(isWatched ? "已计入「需要关注 [今/待]」，点击移出" : "点击将该列表未完成项计入「需要关注 [今/待]」")

      Text("\(count)")
        .font(P5.numeral(10.5))
        .foregroundStyle(isActive ? Color.white : P5.ink)
        .padding(.horizontal, 5)
        .padding(.vertical, 1)
        .background(isActive ? Color.black.opacity(0.28) : Color.black.opacity(0.07))
        .onTapGesture(perform: onSelect)
    }
    .padding(.horizontal, 7)
    .padding(.vertical, 5)
    .background(isActive ? P5.red : (isHovered ? Color.white.opacity(0.75) : Color.clear))
    .overlay(
      Rectangle().stroke(
        isActive ? P5.ink : (isHovered ? P5WorkPalette.line : Color.clear),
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

// MARK: - Calendar Editor Sheet (P5 Styled)

struct ReminderCalendarEditorSheet: View {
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
        .keyboardShortcut(.cancelAction)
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
                  .fill(P5WorkPalette.cachedColor(preset.hex))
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
          Text("同时纳入「需要关注 / 刘海」的 [今 / 待] 未完成计数")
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
      .background(P5WorkPalette.sidebarPaper)
      .overlay(alignment: .top) {
        Rectangle().fill(P5WorkPalette.line).frame(height: 1)
      }
    }
    .frame(width: 380)
    .overlay(Rectangle().stroke(P5.ink, lineWidth: 2))
  }
}
