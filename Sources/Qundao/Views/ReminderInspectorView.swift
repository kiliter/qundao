import Foundation
import QundaoCore
import SwiftUI

// MARK: - Right Inspector (Responsive 268pt..300pt Inline or Overlay Drawer)

/// 待办事项详情检查器：统一协调文本防抖草稿与日程/闹钟/列表/优先级修改，杜绝并发写覆盖竞态。
struct P5ReminderInspectorView: View {
  let store: RemindersStore
  let width: CGFloat
  let isOverlayDrawer: Bool

  private enum EditingField {
    case title, notes, url
  }

  @State private var showDateTimePopover = false
  @State private var draftTitle: String = ""
  @State private var draftNotes: String = ""
  @State private var draftURL: String = ""
  @State private var loadedItemId: String?
  @State private var saveDebounceTask: Task<Void, Never>?
  @FocusState private var editingField: EditingField?

  var body: some View {
    VStack(spacing: 0) {
      if let item = store.selectedReminder {
        headerBar(for: item)

        ScrollView(.vertical, showsIndicators: false) {
          VStack(alignment: .leading, spacing: 10) {
            card1Content(for: item)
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
    .background(P5WorkPalette.inspectorPaper)
    .overlay(alignment: .leading) {
      Rectangle()
        .fill(isOverlayDrawer ? P5.ink : P5WorkPalette.border)
        .frame(width: isOverlayDrawer ? 1.5 : 1)
    }
    .clipped()
    .onAppear {
      if let current = store.selectedReminder {
        syncDrafts(from: current)
      }
    }
    .onChange(of: store.selectedReminderId) { oldId, _ in
      showDateTimePopover = false
      flushPendingTextEdits(forItemId: oldId)
      if let next = store.selectedReminder {
        syncDrafts(from: next)
      } else {
        loadedItemId = nil
      }
    }
    .onChange(of: store.selectedReminder?.title) { _, newTitle in
      guard let item = store.selectedReminder,
            loadedItemId == item.id,
            editingField != .title,
            let newTitle,
            newTitle != draftTitle else { return }
      draftTitle = newTitle
    }
    .onChange(of: store.selectedReminder?.notes) { _, newNotes in
      guard let item = store.selectedReminder,
            loadedItemId == item.id,
            editingField != .notes,
            let newNotes,
            newNotes != draftNotes else { return }
      draftNotes = newNotes
    }
    .onChange(of: store.selectedReminder?.urlString) { _, newURL in
      guard let item = store.selectedReminder,
            loadedItemId == item.id,
            editingField != .url,
            let newURL,
            newURL != draftURL else { return }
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

  // MARK: - Header Bar

  private func headerBar(for item: ReminderItem) -> some View {
    HStack(spacing: 6) {
      Button {
        flushPendingTextEdits(forItemId: item.id)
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
        saveDebounceTask?.cancel()
        saveDebounceTask = nil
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
        flushPendingTextEdits(forItemId: item.id)
        store.inspectorOpen = false
      } label: {
        Image(systemName: "xmark")
          .font(.system(size: 10, weight: .black))
          .foregroundStyle(P5.ink)
          .frame(width: 24, height: 26)
          .background(Color.white)
          .overlay(Rectangle().stroke(P5WorkPalette.border, lineWidth: 1))
      }
      .buttonStyle(.plain)
      .help("收起检查器")
    }
    .padding(.horizontal, 10)
    .frame(height: P5WorkPalette.toolbarHeight)
    .background(Color.white.opacity(0.5))
    .overlay(alignment: .bottom) {
      Rectangle().fill(P5WorkPalette.line).frame(height: 1)
    }
  }

  // MARK: - Card 1: Title, Notes & Deep Link URL

  private var trimmedDraftURL: String {
    draftURL.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var isDraftMailLink: Bool {
    trimmedDraftURL.lowercased().hasPrefix("message://")
  }

  private var isDraftWeChatLink: Bool {
    WeChatDeepLinkBuilder.parse(trimmedDraftURL) != nil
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

  private func card1Content(for item: ReminderItem) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("内容与关联链接")
        .font(.system(size: 10.5, weight: .black))
        .tracking(0.8)
        .foregroundStyle(P5WorkPalette.muted)

      TextField("提醒标题", text: $draftTitle)
        .textFieldStyle(.plain)
        .font(.system(size: 12.8, weight: .heavy))
        .foregroundStyle(P5.ink)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(P5WorkPalette.fieldPaper)
        .overlay(Rectangle().stroke(editingField == .title ? P5.red : P5WorkPalette.line, lineWidth: 1))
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
            .foregroundStyle(P5WorkPalette.muted)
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
      .background(P5WorkPalette.fieldPaper)
      .overlay(Rectangle().stroke(editingField == .notes ? P5.red : P5WorkPalette.line, lineWidth: 1))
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

        TextField("message://%3C...%3E、qundao://wechat?...、qundao://pulse?... 或 https://...", text: $draftURL)
          .textFieldStyle(.plain)
          .font(P5WorkPalette.mono(10.8, weight: .medium))
          .foregroundStyle(P5.ink)
          .padding(.horizontal, 7)
          .frame(height: 25)
          .background(Color.white)
          .overlay(Rectangle().stroke(editingField == .url ? P5.red : P5WorkPalette.border, lineWidth: 1))
          .focused($editingField, equals: .url)
          .onSubmit { flushPendingTextEdits(forItemId: item.id) }
          .onChange(of: draftURL) { _, newURL in
            guard loadedItemId == item.id, newURL != item.urlString else { return }
            scheduleDebouncedTextSave(for: item.id)
          }

        if !trimmedDraftURL.isEmpty {
          Button {
            let targetURL = trimmedDraftURL
            flushPendingTextEdits(forItemId: item.id)
            store.openURL(for: targetURL)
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
      .overlay(Rectangle().stroke(P5WorkPalette.line, lineWidth: 1))
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 10)
    .background(Color.white)
    .overlay(Rectangle().stroke(P5.ink, lineWidth: 1.5))
    .background(P5WorkPalette.shadowSoft.offset(x: 3, y: 3))
  }

  // MARK: - Card 2: Schedule & Alarms

  private func card2Schedule(for item: ReminderItem) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("时间与闹钟 (EventKit)")
        .font(.system(size: 10.5, weight: .black))
        .tracking(0.8)
        .foregroundStyle(P5WorkPalette.muted)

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
              .foregroundStyle(item.dueDate != nil ? P5.ink : P5WorkPalette.muted)
              .lineLimit(1)
              .padding(.horizontal, 7)
              .frame(height: 24)
              .background(P5WorkPalette.fieldPaper)
              .overlay(Rectangle().stroke(item.dueDate != nil ? P5.ink : P5WorkPalette.border, lineWidth: 1))
          }
          .buttonStyle(.plain)
          .popover(isPresented: $showDateTimePopover, arrowEdge: .leading) {
            P5DateTimeWheelPopover(
              initialDate: item.dueDate,
              initialHasTime: item.hasTime,
              initialHour: item.dueTimeHour,
              initialMinute: item.dueTimeMinute,
              onConfirm: { date, hasTime, hour, minute in
                showDateTimePopover = false
                commitAtomicMutation(forItemId: item.id) { updated in
                  updated.dueDate = date
                  updated.hasTime = hasTime
                  updated.dueTimeHour = hour
                  updated.dueTimeMinute = minute
                  if date == nil || !hasTime {
                    updated.isUrgent = false
                  }
                }
              },
              onClear: {
                showDateTimePopover = false
                commitAtomicMutation(forItemId: item.id) { updated in
                  updated.dueDate = nil
                  updated.hasTime = false
                  updated.isUrgent = false
                }
              },
              onCancel: {
                showDateTimePopover = false
              }
            )
          }

          if item.dueDate != nil {
            Button {
              commitAtomicMutation(forItemId: item.id) { updated in
                updated.dueDate = nil
                updated.hasTime = false
                updated.isUrgent = false
              }
            } label: {
              Image(systemName: "xmark")
                .font(.system(size: 8.5, weight: .black))
                .foregroundStyle(P5WorkPalette.muted)
                .frame(width: 18, height: 18)
                .background(P5WorkPalette.chipBg)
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
              commitAtomicMutation(forItemId: item.id) { updated in
                updated.isUrgent = enabled
                if enabled {
                  if updated.dueDate == nil {
                    updated.dueDate = Calendar.current.startOfDay(for: Date())
                  }
                  if !updated.hasTime {
                    updated.hasTime = true
                  }
                }
              }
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
              commitAtomicMutation(forItemId: item.id) { updated in
                updated.recurrence = rec
              }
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
              commitAtomicMutation(forItemId: item.id) { updated in
                updated.earlyReminder = opt
                if opt != .none && updated.dueDate == nil {
                  updated.dueDate = Calendar.current.startOfDay(for: Date())
                }
              }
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
    .background(P5WorkPalette.shadowSoft.offset(x: 3, y: 3))
  }

  // MARK: - Card 3: Calendar List (Writable Only) & Priority

  private func card3Organization(for item: ReminderItem) -> some View {
    let currentCal = store.calendar(for: item.calendarId)
    let calColor = P5WorkPalette.cachedColor(currentCal?.colorHex ?? "#E60012")
    let calLabel = currentCal.map { "\($0.title) (\($0.sourceTitle))" } ?? "选择列表"
    let writable = store.writableCalendars
    let selectableCalendars = writable.isEmpty ? store.calendars : writable

    return VStack(alignment: .leading, spacing: 8) {
      Text("列表与优先级")
        .font(.system(size: 10.5, weight: .black))
        .tracking(0.8)
        .foregroundStyle(P5WorkPalette.muted)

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
          ForEach(selectableCalendars) { cal in
            Button {
              commitAtomicMutation(forItemId: item.id) { updated in
                updated.calendarId = cal.id
              }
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
        .disabled(selectableCalendars.isEmpty)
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
              commitAtomicMutation(forItemId: item.id) { updated in
                updated.priority = prio
              }
            } label: {
              Text(prio.displayName)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(active ? Color.white : P5WorkPalette.muted)
                .frame(maxWidth: .infinity)
                .frame(height: 24)
                .background(active ? P5.ink : P5WorkPalette.fieldPaper)
            }
            .buttonStyle(.plain)
          }
        }
        .frame(minWidth: 120, maxWidth: 148)
        .overlay(Rectangle().stroke(P5WorkPalette.line, lineWidth: 1))
      }
      .frame(minHeight: 26)
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 10)
    .background(Color.white)
    .overlay(Rectangle().stroke(P5.ink, lineWidth: 1.5))
    .background(P5WorkPalette.shadowSoft.offset(x: 3, y: 3))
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
        .foregroundStyle(P5WorkPalette.muted)
    }
    .padding(.horizontal, 8)
    .frame(maxWidth: 148, alignment: .trailing)
    .frame(height: 24)
    .background(P5WorkPalette.fieldPaper)
    .overlay(Rectangle().stroke(P5WorkPalette.border, lineWidth: 1))
  }

  private var syncFooter: some View {
    HStack(spacing: 6) {
      Circle()
        .fill(P5WorkPalette.green)
        .frame(width: 6, height: 6)
      Text("已与系统「提醒事项」及 iCloud 实时同步")
        .font(.system(size: 10.2, weight: .bold))
        .foregroundStyle(P5WorkPalette.green)
        .lineLimit(1)
      Spacer()
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 8)
    .overlay(alignment: .top) {
      Rectangle().fill(P5WorkPalette.line).frame(height: 1)
    }
  }

  private var emptyInspector: some View {
    VStack(spacing: 10) {
      HStack {
        Text("详情检查器")
          .font(.system(size: 12, weight: .black))
          .foregroundStyle(P5WorkPalette.muted)
        Spacer()
        Button {
          store.inspectorOpen = false
        } label: {
          Image(systemName: "xmark")
            .font(.system(size: 10, weight: .black))
            .foregroundStyle(P5.ink)
            .frame(width: 24, height: 26)
            .background(Color.white)
            .overlay(Rectangle().stroke(P5WorkPalette.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help("收起检查器")
      }
      .padding(.horizontal, 10)
      .frame(height: P5WorkPalette.toolbarHeight)
      .background(Color.white.opacity(0.5))
      .overlay(alignment: .bottom) {
        Rectangle().fill(P5WorkPalette.line).frame(height: 1)
      }

      Spacer()
      Image(systemName: "checklist")
        .font(.system(size: 24, weight: .bold))
        .foregroundStyle(P5WorkPalette.muted)
      Text("未选中事项")
        .font(.system(size: 13, weight: .black))
        .foregroundStyle(P5.ink)
      Text("点击中间列表任意待办，可在此编辑标题、备注、关联跳转 URL、闹钟与重复规则。")
        .font(.system(size: 11.5))
        .foregroundStyle(P5WorkPalette.muted)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 20)
      Spacer()
    }
  }

  // MARK: - Coordinated Debounce & Atomic Flush

  private func syncDrafts(from reminder: ReminderItem) {
    loadedItemId = reminder.id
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

  private func mergedSnapshotWithPendingDrafts(for itemId: String) -> ReminderItem? {
    guard let current = store.reminder(for: itemId) else { return nil }
    guard loadedItemId == itemId else { return current }
    var updated = current
    let titleChanged = draftTitle != current.title
    let trimmedTitle = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    if titleChanged && !trimmedTitle.isEmpty {
      updated.title = trimmedTitle
    }
    updated.notes = draftNotes
    updated.urlString = draftURL
    return updated
  }

  private func flushPendingTextEdits(forItemId itemId: String?) {
    saveDebounceTask?.cancel()
    saveDebounceTask = nil
    guard let itemId,
          let current = store.reminder(for: itemId),
          let merged = mergedSnapshotWithPendingDrafts(for: itemId) else { return }
    guard merged != current else { return }
    Task { await store.updateReminder(merged) }
  }

  private func commitAtomicMutation(forItemId itemId: String, mutate: (inout ReminderItem) -> Void) {
    saveDebounceTask?.cancel()
    saveDebounceTask = nil
    guard var snapshot = mergedSnapshotWithPendingDrafts(for: itemId) else { return }
    let before = store.reminder(for: itemId)
    mutate(&snapshot)
    guard snapshot != before else { return }
    Task { await store.updateReminder(snapshot) }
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
        .font(P5WorkPalette.mono(10, weight: .regular))
        .lineLimit(1)
    }
    .font(.system(size: 10.2))
    .foregroundStyle(P5WorkPalette.muted)
    .padding(.horizontal, 2)
    .padding(.top, 2)
  }

  private static func format(_ date: Date?) -> String {
    guard let date else { return "—" }
    return formatter.string(from: date)
  }
}
