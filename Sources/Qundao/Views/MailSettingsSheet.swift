import QundaoCore
import SwiftUI

// MARK: - Mail & Reminders Settings Sheet (Pure Summary, Active Probe, Writable Lists)

struct MailSettingsSheet: View {
  @Bindable var mailStore: MailStore
  @Bindable var remindersStore: RemindersStore
  @Environment(\.dismiss) private var dismiss

  @State private var promptDraft: String = ""
  @State private var promptLoaded: Bool = false
  @State private var saveNotice: String = ""
  @State private var showMarkdownPromptSheet: Bool = false

  private var knownAccounts: [String] {
    var seen = Set<String>()
    var list: [String] = []
    for name in mailStore.availableAccounts where !name.isEmpty && seen.insert(name).inserted {
      list.append(name)
    }
    for rec in mailStore.records where !rec.accountName.isEmpty && seen.insert(rec.accountName).inserted {
      list.append(rec.accountName)
    }
    for sel in mailStore.selectedAccounts.sorted() where !sel.isEmpty && seen.insert(sel).inserted {
      list.append(sel)
    }
    return list
  }

  private var writableTargetCalendars: [ReminderCalendarItem] {
    let writable = remindersStore.writableCalendars
    return writable.isEmpty ? remindersStore.calendars : writable
  }

  private var effectiveSavedPrompt: String {
    let trimmed = mailStore.customSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? MailAnalyzerClient.defaultSystemPrompt : mailStore.customSystemPrompt
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        VStack(alignment: .leading, spacing: 4) {
          P5Ransom(text: "邮件与提醒", scale: 1.05)
          Text("配置 Apple Mail 主动探活与监听范围、默认今日待办目标列表、「今 / 待」监控列表及纯内容摘要提示词。")
            .font(.system(size: 11))
            .foregroundStyle(P5.secondary)
        }
        Spacer()
        Button("完成", systemImage: "checkmark") {
          dismiss()
        }
        .keyboardShortcut(.cancelAction)
        .buttonStyle(P5ButtonStyle(kind: .primary, compact: true))
      }
      .padding(.horizontal, 22)
      .padding(.vertical, 16)
      .background(P5.paper)

      Rectangle().fill(P5.ink).frame(height: 2)

      ScrollView {
        VStack(alignment: .leading, spacing: 18) {
          P5SettingsColumns(minimum: 320, spacing: 18) {
            appleMailSettingsCard
            remindersAndNotchTodoCard
          }
          promptEditorCard
        }
        .padding(22)
      }
    }
    .frame(minWidth: 740, idealWidth: 780, minHeight: 600, idealHeight: 650)
    .background(P5.mainPaper)
    .foregroundStyle(P5.ink)
    .tint(P5.red)
    .preferredColorScheme(.light)
    .onAppear {
      if !promptLoaded {
        promptDraft = effectiveSavedPrompt
        promptLoaded = true
      }
      Task { await mailStore.probeMailNow() }
    }
  }

  private var appleMailSettingsCard: some View {
    let accounts = knownAccounts
    return P5PaperCard {
      P5SectionTitle("Apple Mail 主动探活与读取范围")

      Text("通过 macOS Apple Events 增量读取 Mail.app 收件箱新邮件，支持本机进程主动探活；新邮件与近 N 天拉取按 Message-ID 全局去重。")
        .font(.caption)
        .foregroundStyle(P5.secondary)

      Toggle("开启 Apple Mail 后台监听与主动探活", isOn: $mailStore.realtimeEnabled)
        .font(.system(size: 12.5, weight: .bold))

      HStack(spacing: 8) {
        Text("Mail.app 探活状态")
          .font(.system(size: 12, weight: .semibold))
        Spacer()
        HStack(spacing: 6) {
          Circle()
            .fill(mailStore.mailIssue == nil && mailStore.isMailAppRunning ? P5.ok : P5.warn)
            .frame(width: 8, height: 8)
          Text(
            mailStore.mailIssue == nil && mailStore.isMailAppRunning
              ? "运行中 · 已授权"
              : (mailStore.mailIssue?.shortStatus ?? "未运行")
          )
          .font(.system(size: 11.5, weight: .bold))
        }
        if mailStore.mailIssue != nil || !mailStore.isMailAppRunning {
          Button("启动 Mail") {
            Task { await mailStore.launchMailAndReconnect() }
          }
          .buttonStyle(P5ButtonStyle(kind: .primary, compact: true))
          .disabled(mailStore.isProbingMail)
        }
        Button("立即探活") {
          Task { await mailStore.probeMailNow() }
        }
        .buttonStyle(P5ButtonStyle(kind: .secondary, compact: true))
        .disabled(mailStore.isProbingMail)
      }

      HStack {
        Text("后台增量轮询间隔")
          .font(.system(size: 12, weight: .semibold))
        Spacer()
        Picker("轮询间隔", selection: $mailStore.pollIntervalSeconds) {
          ForEach(pollIntervalOptions, id: \.self) { sec in
            Text("每 \(sec) 秒").tag(sec)
          }
        }
        .labelsHidden()
        .frame(width: 120)
      }

      Divider()

      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Text("监听邮箱账户过滤")
            .font(.system(size: 12, weight: .bold))
          Spacer()
          if !mailStore.selectedAccounts.isEmpty {
            Button("不限（监听全部）") {
              mailStore.selectedAccounts = []
            }
            .buttonStyle(P5ButtonStyle(kind: .quiet, compact: true))
          }
        }

        if accounts.isEmpty {
          Text("当前默认监听全部收件箱账户（启动 Mail.app 后点击「立即探活」可按账户勾选过滤）。")
            .font(.caption)
            .foregroundStyle(P5.secondary)
        } else {
          Text(mailStore.selectedAccounts.isEmpty ? "当前未勾选特定账户：默认监听全部邮箱。" : "仅读取已勾选的邮箱账户收件箱：")
            .font(.caption)
            .foregroundStyle(P5.secondary)

          ForEach(accounts, id: \.self) { account in
            Toggle(
              isOn: Binding(
                get: { mailStore.selectedAccounts.isEmpty || mailStore.selectedAccounts.contains(account) },
                set: { enabled in
                  if mailStore.selectedAccounts.isEmpty {
                    if !enabled {
                      mailStore.selectedAccounts = Set(accounts.filter { $0 != account })
                    }
                  } else {
                    if enabled {
                      mailStore.selectedAccounts.insert(account)
                      if mailStore.selectedAccounts.count == accounts.count {
                        mailStore.selectedAccounts = []
                      }
                    } else {
                      mailStore.selectedAccounts.remove(account)
                    }
                  }
                }
              )
            ) {
              Text(account)
                .font(.system(size: 12))
            }
          }
        }
      }
    }
  }

  private var pollIntervalOptions: [Int] {
    var base = [30, 45, 60, 120]
    if !base.contains(mailStore.pollIntervalSeconds) {
      base.append(mailStore.pollIntervalSeconds)
      base.sort()
    }
    return base
  }

  private var remindersAndNotchTodoCard: some View {
    let targetCalendars = writableTargetCalendars
    return P5PaperCard {
      P5SectionTitle("提醒事项 (EventKit) 与 [今 / 待]")

      Text("添加邮件待办默认提醒时间为「今天（当天）」，可配置默认目标列表及纳入刘海 [今 \(remindersStore.watchedTodayCount) | 待 \(remindersStore.watchedIncompleteCount)] 的多个列表。")
        .font(.caption)
        .foregroundStyle(P5.secondary)

      HStack {
        Text("邮件待办默认目标列表")
          .font(.system(size: 12, weight: .semibold))
        Spacer()
        Picker(
          "默认目标列表",
          selection: Binding(
            get: {
              if let preferred = remindersStore.preferredMailTargetCalendarID,
                 targetCalendars.contains(where: { $0.id == preferred })
              {
                return preferred
              }
              return ""
            },
            set: { newVal in
              remindersStore.preferredMailTargetCalendarID = newVal.isEmpty ? nil : newVal
            }
          )
        ) {
          Text("自动（优先「邮件待办」）").tag("")
          ForEach(targetCalendars) { cal in
            Text("\(cal.title) (\(cal.sourceTitle))").tag(cal.id)
          }
        }
        .labelsHidden()
        .frame(maxWidth: 200)
      }

      Toggle("收起态刘海右翼显示 [今 / 待] 待办徽章", isOn: $remindersStore.showTodoInCompactNotch)
        .font(.system(size: 12.5, weight: .bold))

      Divider()

      VStack(alignment: .leading, spacing: 8) {
        Text("勾选纳入刘海与需要关注 [今 \(remindersStore.watchedTodayCount) | 待 \(remindersStore.watchedIncompleteCount)] 的提醒列表：")
          .font(.system(size: 12, weight: .bold))

        WorkWatchedCalendarsChecklist(remindersStore: remindersStore)
      }
    }
  }

  private var promptEditorCard: some View {
    let defaultTrimmed = MailAnalyzerClient.defaultSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
    let currentTrimmed = promptDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    let isCustomized = !currentTrimmed.isEmpty && currentTrimmed != defaultTrimmed
    let lineCount = max(1, promptDraft.components(separatedBy: "\n").count)
    let previewLines = promptDraft
      .components(separatedBy: .newlines)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
      .prefix(3)
      .joined(separator: "\n")

    return P5PaperCard {
      HStack(spacing: 8) {
        P5SectionTitle("邮件纯内容摘要与待办提炼提示词")
        if isCustomized {
          Text("已自定义 · \(lineCount) 行")
            .font(.system(size: 10, weight: .heavy).monospacedDigit())
            .foregroundStyle(P5.okStrong)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(P5.memoGreenSoft)
        } else {
          Text("内置默认 · \(lineCount) 行")
            .font(.system(size: 10, weight: .bold).monospacedDigit())
            .foregroundStyle(P5.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(P5.fieldPaper)
            .overlay(Rectangle().stroke(P5.line, lineWidth: 1))
        }
        Spacer()
      }

      Text("复用「连接与模型」中的 OpenAI Responses 模型配置。LLM 仅提炼纯内容摘要与可执行待办草案（不做任何邮件类别划分），邮件正文始终作为不可信文本隔离处理。")
        .font(.caption)
        .foregroundStyle(P5.secondary)

      Button {
        showMarkdownPromptSheet = true
      } label: {
        HStack(alignment: .top, spacing: 8) {
          Rectangle()
            .fill(isCustomized ? P5.red : P5.ink.opacity(0.35))
            .frame(width: 3)
          Text(previewLines.isEmpty ? "（使用内置默认提示词）" : previewLines)
            .font(.system(size: 11.2, design: .monospaced))
            .foregroundStyle(P5.ink.opacity(0.84))
            .lineLimit(3)
            .multilineTextAlignment(.leading)
            .lineSpacing(3)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .background(P5.fieldPaper)
        .overlay(Rectangle().stroke(P5.line, lineWidth: 1))
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      HStack(spacing: 10) {
        Button {
          showMarkdownPromptSheet = true
        } label: {
          HStack(spacing: 5) {
            Image(systemName: "square.and.pencil")
              .font(.system(size: 11, weight: .bold))
            Text("打开 Markdown 编辑器")
          }
        }
        .buttonStyle(P5ButtonStyle(kind: .secondary, compact: true))

        if isCustomized || !mailStore.customSystemPrompt.isEmpty {
          Button("恢复默认") {
            promptDraft = MailAnalyzerClient.defaultSystemPrompt
            mailStore.customSystemPrompt = ""
            saveNotice = "已恢复默认邮件内容摘要提示词。"
          }
          .buttonStyle(P5ButtonStyle(kind: .quiet, compact: true))
        }

        if !saveNotice.isEmpty {
          Text(saveNotice)
            .font(.caption)
            .foregroundStyle(P5.secondary)
        }
        Spacer()
      }
    }
    .sheet(isPresented: $showMarkdownPromptSheet) {
      P5MarkdownPromptEditorSheet(
        title: "邮件纯内容摘要与待办提炼",
        subtitle: "控制邮件摘要重点与待办提取口径；JSON 输出结构与不可信正文隔离边界由程序自动保留。",
        initialText: promptDraft,
        defaultPrompt: MailAnalyzerClient.defaultSystemPrompt,
        savedPrompt: effectiveSavedPrompt
      ) { updated in
        if updated.utf8.count > ModelPrompts.maximumBytes {
          throw AppFailure.message("邮件摘要系统提示词不能超过 \(ModelPrompts.maximumBytes) 个 UTF-8 字节，请缩短后保存")
        }
        let trimmed = updated.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == defaultTrimmed {
          mailStore.customSystemPrompt = ""
          promptDraft = MailAnalyzerClient.defaultSystemPrompt
          saveNotice = "已保存（使用内置默认提示词）。"
        } else {
          mailStore.customSystemPrompt = trimmed
          promptDraft = trimmed
          saveNotice = "邮件内容摘要系统提示词已保存。"
        }
      }
    }
  }
}
