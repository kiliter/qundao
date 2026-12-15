import Foundation
import QundaoCore
import SwiftUI

// MARK: - Default-Today Reminder Time & Debounced Draft Composer

struct MailDefaultTodayScheduleComposer: View {
  let record: MailRecord
  var forceBlankExtraDraft: Bool = false
  let writableCalendars: [ReminderCalendarItem]
  let allCalendars: [ReminderCalendarItem]
  let resolvedDefaultCalendarID: String?
  let submitTitle: String
  let onCommitDraftTodo: (_ mailID: String, _ updatedTodo: MailExtractedTodo) -> Void
  let onSubmit: (
    _ title: String,
    _ detail: String,
    _ priority: String,
    _ preset: ReminderDuePreset?,
    _ customDate: Date?,
    _ customHasTime: Bool?,
    _ customHour: Int?,
    _ customMinute: Int?,
    _ targetCalendarID: String?
  ) -> Void

  private enum ComposerField {
    case title, detail
  }

  @State private var loadedRecordID: String = ""
  @State private var baseSeedTodo: MailExtractedTodo?
  @State private var draftTodoID: String = ""
  @State private var draftTitle: String = ""
  @State private var draftDetail: String = ""
  @State private var priority: String = "medium"
  @State private var selectedPreset: ReminderDuePreset? = nil
  @State private var useCustomDateTime: Bool = false
  @State private var customDate: Date = Calendar.current.startOfDay(for: Date())
  @State private var customIncludeTime: Bool = true
  @State private var customHour: Int = 18
  @State private var customMinute: Int = 0
  @State private var showingCustomPopover: Bool = false
  @State private var selectedCalendarID: String = ""

  @State private var cachedInferredKey: String = ""
  @State private var cachedInferredValue: InferredReminderDue?
  @State private var draftSaveTask: Task<Void, Never>?
  @FocusState private var focusedField: ComposerField?

  private var selectableCalendars: [ReminderCalendarItem] {
    writableCalendars.isEmpty ? allCalendars : writableCalendars
  }

  private var currentInferredCacheKey: String {
    "\(record.id)|\(draftTodoID)|\(record.todos.count)|\(record.subject.hashValue)|\(record.summary.hashValue)"
  }

  private func resolveInferredDue() -> InferredReminderDue? {
    if cachedInferredKey == currentInferredCacheKey {
      return cachedInferredValue
    }
    return record.inferredDue(forTodoID: draftTodoID.isEmpty ? nil : draftTodoID)
  }

  var body: some View {
    let inferred = resolveInferredDue()
    let hasSpecificInferred = inferred?.isMoreSpecificThanToday() == true
    let calendarsForPicker = selectableCalendars

    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 6) {
        Text(
          hasSpecificInferred
            ? "提醒时间（已自动推断）："
            : "提醒时间（默认今天）："
        )
        .font(.system(size: 11.5, weight: .black))
        .foregroundStyle(P5.ink)

        Spacer()

        Picker(
          "目标提醒列表",
          selection: Binding(
            get: {
              if !selectedCalendarID.isEmpty,
                 calendarsForPicker.contains(where: { $0.id == selectedCalendarID })
              {
                return selectedCalendarID
              }
              if let def = resolvedDefaultCalendarID,
                 calendarsForPicker.contains(where: { $0.id == def })
              {
                return def
              }
              return calendarsForPicker.first?.id ?? ""
            },
            set: { newVal in
              selectedCalendarID = newVal
              flushDraftChangeImmediately()
            }
          )
        ) {
          if calendarsForPicker.isEmpty {
            Text("列表：邮件待办（自动创建）").tag("")
          } else {
            ForEach(calendarsForPicker) { cal in
              Text("列表：\(cal.title)").tag(cal.id)
            }
          }
        }
        .labelsHidden()
        .frame(minWidth: 145, maxWidth: 200)
      }

      // 统一复用 WorkMailPresetTimeStrip + P5DateTimeWheelPopover
      WorkMailPresetTimeStrip(
        inferredDue: inferred,
        selectedPreset: $selectedPreset,
        useCustomDateTime: useCustomDateTime,
        presets: ReminderDuePreset.quickAddPresets,
        onSelectSmartInferred: {
          useCustomDateTime = false
          selectedPreset = nil
        },
        onSelectPreset: { preset in
          useCustomDateTime = false
          selectedPreset = preset
        }
      ) {
        Button {
          showingCustomPopover = true
        } label: {
          Text(useCustomDateTime ? "📅 \(customSummaryLabel)" : "自定义日期时间…")
            .font(.system(size: 10.8, weight: .heavy))
            .lineLimit(1)
            .foregroundStyle(useCustomDateTime ? .white : P5.ink)
            .padding(.horizontal, 8.5)
            .padding(.vertical, 4.5)
            .background {
              Rectangle()
                .fill(useCustomDateTime ? P5.ink : .white)
                .shadow(color: useCustomDateTime ? P5.red : .clear, radius: 0, x: 2, y: 2)
              Rectangle()
                .stroke(P5.ink.opacity(useCustomDateTime ? 1 : 0.28), lineWidth: 1.2)
            }
        }
        .buttonStyle(.plain)
        .fixedSize()
        .popover(isPresented: $showingCustomPopover, arrowEdge: .bottom) {
          P5DateTimeWheelPopover(
            initialDate: customDate,
            initialHasTime: customIncludeTime,
            initialHour: customHour,
            initialMinute: customMinute,
            onConfirm: { date, hasTime, hour, minute in
              if let date {
                customDate = date
                customIncludeTime = hasTime
                customHour = hour
                customMinute = minute
                useCustomDateTime = true
              } else {
                useCustomDateTime = false
                selectedPreset = .noDate
              }
              showingCustomPopover = false
            },
            onClear: {
              useCustomDateTime = false
              selectedPreset = nil
              showingCustomPopover = false
            },
            onCancel: {
              showingCustomPopover = false
            }
          )
        }
      }

      // 待办标题、优先级与提交按钮（纯本地 @State 编辑 + 450ms 防抖保存，零逐键同步写盘）
      HStack(spacing: 8) {
        TextField(
          forceBlankExtraDraft
            ? "输入要追加的待办事项标题（回车或点击右侧确认追加）"
            : "待办事项标题（回车或点击右侧添加）",
          text: $draftTitle
        )
        .textFieldStyle(.plain)
        .font(.system(size: 12.5, weight: .bold))
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(.white)
        .overlay(
          Rectangle().stroke(
            focusedField == .title ? P5.red : P5.ink.opacity(0.32),
            lineWidth: focusedField == .title ? 1.5 : 1.1
          )
        )
        .focused($focusedField, equals: .title)
        .onChange(of: draftTitle) { _, _ in
          scheduleDebouncedDraftSave()
        }
        .onSubmit {
          triggerSubmit()
        }

        Picker("优先级", selection: $priority) {
          Text("高优先 (!!!)").tag("high")
          Text("中优先 (!!)").tag("medium")
          Text("低优先 (!)").tag("low")
          Text("无优先级").tag("none")
        }
        .labelsHidden()
        .frame(width: 118)
        .onChange(of: priority) { _, _ in
          flushDraftChangeImmediately()
        }

        Button {
          triggerSubmit()
        } label: {
          Text(submitTitle)
            .font(.system(size: 11.5, weight: .black))
            .lineLimit(1)
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background {
              P5Slant(slant: 0.04)
                .fill(P5.red)
                .shadow(color: P5.ink, radius: 0, x: 2.5, y: 2.5)
              P5Slant(slant: 0.04)
                .stroke(P5.ink, lineWidth: 1.2)
            }
        }
        .buttonStyle(.plain)
        .fixedSize()
      }

      TextField(
        forceBlankExtraDraft
          ? "可选：补充此条追加待办的备注说明（留空则仅附带邮件链接与发件信息）"
          : "待办备注说明（自动附带邮件摘要与 message:// 原邮件直达链接）",
        text: $draftDetail
      )
      .textFieldStyle(.plain)
      .font(.system(size: 11.5))
      .foregroundStyle(P5.secondary)
      .padding(.horizontal, 9)
      .padding(.vertical, 5)
      .background(.white)
      .overlay(
        Rectangle().stroke(
          focusedField == .detail ? P5.red : P5.ink.opacity(0.18),
          lineWidth: focusedField == .detail ? 1.4 : 1
        )
      )
      .focused($focusedField, equals: .detail)
      .onChange(of: draftDetail) { _, _ in
        scheduleDebouncedDraftSave()
      }
    }
    .padding(12)
    .background(P5WorkPalette.fieldPaper)
    .overlay(Rectangle().stroke(P5.ink, lineWidth: 1.4))
    .background(P5.ink.opacity(0.16).offset(x: 3, y: 3))
    .padding(.trailing, 3)
    .padding(.bottom, 3)
    .onAppear {
      syncFromRecordIfNeeded(force: true)
    }
    .onChange(of: record.id) { _, _ in
      flushDraftChangeImmediately()
      syncFromRecordIfNeeded(force: true)
    }
    .onChange(of: record.todos.count) { _, _ in
      // 撤销待办退回暂不处理或后台新增提取草稿时，若当前未在输入焦点中则同步最新草稿
      if focusedField == nil && !forceBlankExtraDraft {
        syncFromRecordIfNeeded(force: true)
      } else {
        refreshInferredCache()
      }
    }
    .onChange(of: focusedField) { oldFocus, newFocus in
      if oldFocus != nil && newFocus != oldFocus {
        flushDraftChangeImmediately()
      }
    }
    .onDisappear {
      flushDraftChangeImmediately()
    }
  }

  private var customSummaryLabel: String {
    let dayText = customDate.formatted(.dateTime.month(.twoDigits).day(.twoDigits))
    if customIncludeTime {
      return String(format: "%@ %02d:%02d", dayText, customHour, customMinute)
    }
    return "\(dayText) 当天"
  }

  private func refreshInferredCache() {
    let key = currentInferredCacheKey
    guard cachedInferredKey != key else { return }
    cachedInferredKey = key
    cachedInferredValue = record.inferredDue(forTodoID: draftTodoID.isEmpty ? nil : draftTodoID)
  }

  private func syncFromRecordIfNeeded(force: Bool) {
    guard force || loadedRecordID != record.id else { return }
    draftSaveTask?.cancel()
    draftSaveTask = nil
    loadedRecordID = record.id
    selectedPreset = nil
    useCustomDateTime = false

    if forceBlankExtraDraft {
      baseSeedTodo = nil
      draftTodoID = ""
      draftTitle = ""
      draftDetail = ""
      priority = "medium"
      selectedCalendarID = resolvedDefaultCalendarID ?? ""
    } else if let seed = record.todos.first(where: { ($0.addedReminderID ?? "").isEmpty }) ?? record.todos.first {
      baseSeedTodo = (seed.addedReminderID ?? "").isEmpty ? seed : nil
      draftTodoID = seed.id
      draftTitle = seed.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? record.subject : seed.title
      draftDetail = seed.detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? record.summary : seed.detail
      priority = Self.normalizedPriority(seed.priority)
      selectedCalendarID = seed.targetCalendarID ?? resolvedDefaultCalendarID ?? ""
    } else {
      baseSeedTodo = nil
      draftTodoID = ""
      draftTitle = record.subject
      draftDetail = record.summary
      priority = "medium"
      selectedCalendarID = resolvedDefaultCalendarID ?? ""
    }

    refreshInferredCache()
  }

  private func scheduleDebouncedDraftSave() {
    guard !forceBlankExtraDraft, !draftTodoID.isEmpty, baseSeedTodo != nil else { return }
    draftSaveTask?.cancel()
    draftSaveTask = Task { @MainActor in
      try? await Task.sleep(nanoseconds: 450_000_000)
      guard !Task.isCancelled else { return }
      flushDraftChangeImmediately()
    }
  }

  private func flushDraftChangeImmediately() {
    draftSaveTask?.cancel()
    draftSaveTask = nil
    guard !forceBlankExtraDraft,
          !loadedRecordID.isEmpty,
          let seed = baseSeedTodo,
          seed.id == draftTodoID,
          (seed.addedReminderID ?? "").isEmpty else { return }

    var updated = seed
    updated.title = draftTitle
    updated.detail = draftDetail
    updated.priority = priority
    updated.targetCalendarID = selectedCalendarID.isEmpty ? nil : selectedCalendarID
    guard updated != seed else { return }
    baseSeedTodo = updated
    onCommitDraftTodo(loadedRecordID, updated)
  }

  private func triggerSubmit() {
    draftSaveTask?.cancel()
    draftSaveTask = nil

    let trimmedTitle = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    let finalTitle = trimmedTitle.isEmpty ? record.subject : trimmedTitle
    let trimmedDetail = draftDetail.trimmingCharacters(in: .whitespacesAndNewlines)
    let finalDetail: String
    if forceBlankExtraDraft {
      // 补录模式下尊重用户留空（不强制塞回整段摘要，避免冗余重复）
      finalDetail = trimmedDetail
    } else {
      finalDetail = trimmedDetail
    }

    let calID = selectedCalendarID.isEmpty ? resolvedDefaultCalendarID : selectedCalendarID
    if !forceBlankExtraDraft, var seed = baseSeedTodo {
      seed.title = finalTitle
      seed.detail = finalDetail
      seed.priority = priority
      seed.targetCalendarID = calID
      baseSeedTodo = seed
    }

    if useCustomDateTime {
      onSubmit(
        finalTitle,
        finalDetail,
        priority,
        .today,
        customDate,
        customIncludeTime,
        customHour,
        customMinute,
        calID
      )
    } else {
      onSubmit(
        finalTitle,
        finalDetail,
        priority,
        selectedPreset,
        nil,
        nil,
        nil,
        nil,
        calID
      )
    }
  }

  private static func normalizedPriority(_ raw: String) -> String {
    switch raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) {
    case "high": return "high"
    case "medium": return "medium"
    case "low": return "low"
    default: return "none"
    }
  }
}
