import QundaoCore
import SwiftUI

/// 微信摘要与关注消息统一的「加入备忘 / 已入备忘」操作按钮（纯 EventKit 写入，不改变微信未读状态）。
struct WeChatMemoActionButton: View {
  @Environment(AppStore.self) private var store
  let seed: AppStore.WeChatMemoSeed
  var compact = true
  var onBeforeInspect: (() -> Void)? = nil
  var precomputedLinked: ReminderItem? = nil
  var hasPrecomputedLinked: Bool = false
  var precomputedInferredDue: InferredReminderDue? = nil
  var hasPrecomputedInferredDue: Bool = false

  private var writableCalendars: [ReminderCalendarItem] {
    let writable = store.remindersStore.writableCalendars
    return writable.isEmpty ? store.remindersStore.calendars : writable
  }

  var body: some View {
    let linked = hasPrecomputedLinked
      ? precomputedLinked
      : store.remindersStore.linkedReminder(forWeChatRecordID: seed.recordID)
    let isAdding = store.remindersStore.isAddingWeChatMemo(seed.recordID)

    if let linked {
      Button {
        onBeforeInspect?()
        store.inspectReminder(linked.id)
      } label: {
        Label("已入备忘", systemImage: "checkmark.circle.fill")
          .foregroundStyle(P5WorkPalette.green)
      }
      .buttonStyle(P5ButtonStyle(kind: .secondary, compact: compact))
      .help("已写入系统提醒事项；点击前往「待办事项」查看详情，右键可快速改期")
      .accessibilityIdentifier("reading-memo-linked-\(seed.recordID)")
      .contextMenu {
        WorkWeChatMemoMenuContent(
          linkedReminder: linked,
          inferredDue: nil,
          writableCalendars: [],
          linkedInspectTitle: "在「待办事项」中打开检查器",
          onBeforeInspect: onBeforeInspect,
          buildSeed: { seed }
        )
      }
    } else {
      let inferred = hasPrecomputedInferredDue ? precomputedInferredDue : seed.inferredDue
      let hasSmartDue = inferred?.isMoreSpecificThanToday() == true
      let calendars = writableCalendars

      HStack(spacing: 3) {
        Button {
          Task { await store.addWeChatMemo(seed) }
        } label: {
          Label(
            isAdding
              ? "加入中…"
              : (hasSmartDue ? "加入备忘 · \(inferred!.shortLabel())" : "加入备忘"),
            systemImage: "bookmark.fill"
          )
        }
        .buttonStyle(P5ButtonStyle(kind: .secondary, compact: compact))
        .disabled(isAdding)
        .help(
          hasSmartDue
            ? "自动推断提醒时间：\(inferred!.shortLabel())；点击右侧箭头或右键可改选其他时间与列表"
            : "默认添加为「今天（当天）」提醒备忘；点击右侧箭头或右键可选择其他提醒时间与列表"
        )
        .accessibilityIdentifier("reading-memo-add-\(seed.recordID)")
        .contextMenu {
          WorkWeChatMemoMenuContent(
            linkedReminder: nil,
            inferredDue: inferred,
            writableCalendars: calendars,
            includeCalendarSubmenu: true,
            onBeforeInspect: onBeforeInspect,
            buildSeed: { seed }
          )
        }

        Menu {
          WorkWeChatMemoMenuContent(
            linkedReminder: nil,
            inferredDue: inferred,
            writableCalendars: calendars,
            includeCalendarSubmenu: true,
            onBeforeInspect: onBeforeInspect,
            buildSeed: { seed }
          )
        } label: {
          Image(systemName: "chevron.down")
            .font(.system(size: 8.5, weight: .black))
            .frame(width: 15, height: 18)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(isAdding)
        .help("选择提醒时间或目标提醒列表")
      }
    }
  }
}

/// SummaryReadingCard 派生计算轻量记忆器（消除每次无关观察刷新时对证据消息的重复排序与重复正则推断）。
@MainActor
private final class ReadingCardMemoCache {
  struct Key: Equatable {
    let recordID: String
    let accountID: String
    let groupID: String
    let groupName: String
    let preferredTitle: String?
    let suggestedDueDateISO: String?
    let suggestedDueTimeHHMM: String?
    let textHash: Int
    let reasonHash: Int
    let messageCount: Int
    let firstMessageKey: String?
    let lastMessageKey: String?
    let highlightedCount: Int
  }

  var cachedKey: Key?
  var cachedSeed: AppStore.WeChatMemoSeed?
  var cachedInferredDue: InferredReminderDue?
}

/// 需要关注、群聊摘要和刘海使用相同的阅读卡片和原文弹窗。
struct SummaryReadingCard: View {
  @Environment(AppStore.self) private var store
  let recordID: String
  let groupName: String
  let text: String
  let reason: String
  let date: Date
  let messages: [Message]
  let viewed: Bool
  var compact = false
  var stateLabel: String? = nil
  /// 并入本卡片的「找你 / 需回应」提醒。
  var tags: [Attention] = []
  var highlightedIDs: Set<String> = []
  var accountID: String? = nil
  var groupID: String? = nil
  var preferredMemoTitle: String? = nil
  var suggestedDueDateISO: String? = nil
  var suggestedDueTimeHHMM: String? = nil
  var onRead: () -> Void
  var onSnooze: (() -> Void)? = nil

  @State private var showingSource = false
  @State private var memoCache = ReadingCardMemoCache()

  private var resolvedHighlightedIDs: Set<String> {
    if tags.isEmpty { return highlightedIDs }
    var merged = highlightedIDs
    for tag in tags where tag.definite {
      merged.insert(tag.message.id)
    }
    return merged
  }

  private func resolveMemoSeedAndInferred(highlighted: Set<String>) -> (seed: AppStore.WeChatMemoSeed, inferred: InferredReminderDue?) {
    let resolvedAccount = accountID ?? messages.first?.accountID ?? store.preferences.accountID
    let resolvedGroup = groupID ?? messages.first?.groupID ?? ""
    let tagWithDue = tags.first {
      ($0.suggestedDueDateISO ?? "").isEmpty == false || ($0.suggestedDueTimeHHMM ?? "").isEmpty == false
    }
    let resolvedDueDateISO = suggestedDueDateISO ?? tagWithDue?.suggestedDueDateISO
    let resolvedDueTimeHHMM = suggestedDueTimeHHMM ?? tagWithDue?.suggestedDueTimeHHMM
    let key = ReadingCardMemoCache.Key(
      recordID: recordID,
      accountID: resolvedAccount,
      groupID: resolvedGroup,
      groupName: groupName,
      preferredTitle: preferredMemoTitle,
      suggestedDueDateISO: resolvedDueDateISO,
      suggestedDueTimeHHMM: resolvedDueTimeHHMM,
      textHash: text.hashValue,
      reasonHash: reason.hashValue,
      messageCount: messages.count,
      firstMessageKey: messages.first?.key,
      lastMessageKey: messages.last?.key,
      highlightedCount: highlighted.count
    )
    if memoCache.cachedKey == key, let existingSeed = memoCache.cachedSeed {
      return (existingSeed, memoCache.cachedInferredDue)
    }
    let refDate = messages.map(\.date).max() ?? date
    let builtSeed = AppStore.WeChatMemoSeed(
      recordID: recordID,
      accountID: resolvedAccount,
      groupID: resolvedGroup,
      groupName: groupName,
      preferredTitle: preferredMemoTitle,
      summaryText: text,
      reason: reason,
      evidenceLines: AppStore.WeChatMemoSeed.evidenceLines(from: messages, highlightedIDs: highlighted),
      suggestedDueDateISO: resolvedDueDateISO,
      suggestedDueTimeHHMM: resolvedDueTimeHHMM,
      referenceDate: refDate
    )
    let inferred = builtSeed.inferredDue
    memoCache.cachedKey = key
    memoCache.cachedSeed = builtSeed
    memoCache.cachedInferredDue = inferred
    return (builtSeed, inferred)
  }

  var body: some View {
    let highlighted = resolvedHighlightedIDs
    let memoInfo = resolveMemoSeedAndInferred(highlighted: highlighted)
    let seed = memoInfo.seed
    let linked = store.remindersStore.linkedReminder(forWeChatRecordID: seed.recordID)
    let inferred = linked == nil ? memoInfo.inferred : nil

    P5WorkTapedCard(
      paddingAmount: compact ? 12 : 22,
      shadowColor: viewed ? P5.ink : P5.red,
      tapeRotation: -4,
      borderWidth: 1.4
    ) {
      VStack(alignment: .leading, spacing: compact ? 9 : 14) {
        HStack(spacing: 7) {
          P5Badge(text: stateLabel ?? (viewed ? "已阅" : "待阅"), color: viewed ? P5.secondary : P5.red)
          if !tags.isEmpty { AttentionTags(tags: tags) }
          Spacer()
          Text(date, format: .dateTime.month().day().hour().minute())
            .font(.caption2)
            .foregroundStyle(.secondary)
            .help("本批最新消息时间")
        }
        Text(text)
          .font(.system(size: compact ? 12 : 14))
          .lineSpacing(compact ? 4 : 6)
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
        if !reason.isEmpty {
          HStack(alignment: .top, spacing: 7) {
            Image(systemName: "link").foregroundStyle(P5.red)
            Text(reason).textSelection(.enabled)
          }
          .font(.system(size: 11))
          .foregroundStyle(P5.secondary)
        }
        Divider()
        HStack(spacing: 8) {
          Button("查看原文", systemImage: "text.bubble") { showingSource = true }
            .disabled(messages.isEmpty)
            .buttonStyle(P5ButtonStyle(kind: .quiet, compact: true))
            .help("弹出显示本批聊天记录")
            .accessibilityIdentifier("reading-source-\(recordID)")
          Text("本批 \(messages.count) 条")
            .font(.system(size: 10))
            .foregroundStyle(P5.secondary)
          Spacer(minLength: 0)
          WeChatMemoActionButton(
            seed: seed,
            compact: true,
            precomputedLinked: linked,
            hasPrecomputedLinked: true,
            precomputedInferredDue: inferred,
            hasPrecomputedInferredDue: true
          )
          if !viewed {
            Button("已阅", systemImage: "checkmark", action: onRead)
              .help("仅标记群岛内容已阅，不改变微信未读")
              .accessibilityIdentifier("reading-viewed-\(recordID)")
          }
          if !compact, !viewed, let onSnooze {
            Button("稍后", action: onSnooze).help("15 分钟后再次提醒")
          }
        }
        .buttonStyle(P5ButtonStyle(compact: true))
      }
    }
    .contextMenu {
      WorkWeChatMemoMenuContent(
        linkedReminder: linked,
        inferredDue: inferred,
        writableCalendars: store.remindersStore.writableCalendars,
        buildSeed: { seed }
      )
      Divider()
      if !messages.isEmpty {
        Button("查看本批微信原文（\(messages.count) 条）") {
          showingSource = true
        }
      }
      if !viewed {
        Button("标记已阅（仅更新群岛本地状态）", action: onRead)
      }
      if !viewed, let onSnooze {
        Button("稍后 15 分钟提醒", action: onSnooze)
      }
      Button("复制摘要正文") {
        P5Clipboard.copy(text)
      }
    }
    .sheet(isPresented: $showingSource) {
      SourceTranscriptSheet(
        groupName: groupName,
        messages: messages,
        highlightedIDs: highlighted,
        memoSeed: seed
      ) { showingSource = false }
    }
  }
}

/// 本批原文弹窗（初始化时单次排好消息顺序，避免视图刷新时重复排序）。
struct SourceTranscriptSheet: View {
  @Environment(AppStore.self) var store
  let groupName: String
  let sortedMessages: [Message]
  let highlightedIDs: Set<String>
  let memoSeed: AppStore.WeChatMemoSeed?
  let close: () -> Void

  init(
    groupName: String,
    messages: [Message],
    highlightedIDs: Set<String> = [],
    memoSeed: AppStore.WeChatMemoSeed? = nil,
    close: @escaping () -> Void
  ) {
    self.groupName = groupName
    self.sortedMessages = messages.sorted {
      $0.timestamp == $1.timestamp ? $0.id < $1.id : $0.timestamp < $1.timestamp
    }
    self.highlightedIDs = highlightedIDs
    self.memoSeed = memoSeed
    self.close = close
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 10) {
        VStack(alignment: .leading, spacing: 4) {
          Text(groupName).font(P5.heavy(20))
          Text("本批原文 · \(sortedMessages.count) 条消息").font(.caption).foregroundStyle(.secondary)
        }
        Spacer()
        if let memoSeed {
          WeChatMemoActionButton(seed: memoSeed, compact: true, onBeforeInspect: close)
        }
        Button("关闭", systemImage: "xmark", action: close)
          .keyboardShortcut(.cancelAction)
          .buttonStyle(P5ButtonStyle(compact: true))
      }
      .padding(22)
      .background(P5.mainPaper)
      Rectangle().fill(P5.ink).frame(height: 2)
      ChatTranscript(
        messages: sortedMessages,
        selfID: store.activeAccount?.subjectID ?? "",
        highlightedIDs: highlightedIDs,
        groupName: groupName,
        onBeforeInspect: close
      )
      Divider()
      Label("阅读原文不会改变微信未读状态", systemImage: "checkmark.shield")
        .font(.caption2)
        .foregroundStyle(P5.secondary)
        .padding(14)
    }
    .frame(width: 640, height: 560)
    .background(P5.mainPaper)
    .foregroundStyle(P5.ink)
    .tint(P5.red)
    .preferredColorScheme(.light)
    .onChange(of: store.preferences.accountID) { _, _ in close() }
  }
}

struct DigestReadingCard: View {
  @Environment(AppStore.self) var store
  let digest: Digest
  var compact = false
  var tags: [Attention] = []
  var body: some View {
    SummaryReadingCard(
      recordID: digest.id.uuidString,
      groupName: digest.groupName,
      text: digest.text,
      reason: digest.relevanceReason,
      date: digest.messageDate,
      messages: digest.evidence,
      viewed: !digest.isAttentionPending,
      compact: compact,
      stateLabel: digest.attentionReadAt == nil && digest.supersededBy != nil ? "已被更新摘要覆盖" : nil,
      tags: tags,
      accountID: digest.accountID,
      groupID: digest.groupID,
      suggestedDueDateISO: digest.suggestedDueDateISO,
      suggestedDueTimeHHMM: digest.suggestedDueTimeHHMM,
      onRead: { store.readRelatedSummary(digest) }
    )
  }
}

/// 「找你 / 需回应」标签：明确提及与模型判断分开显示，悬停查看原因。
struct AttentionTags: View {
  let tags: [Attention]
  var body: some View {
    HStack(spacing: 6) {
      ForEach(tags.prefix(3), id: \.id) { tag in
        P5Badge(text: tag.title, color: tag.definite ? P5.ink : P5.secondary).help(tag.reason)
      }
      if tags.count > 3 {
        Text("+\(tags.count - 3)").font(.caption2).foregroundStyle(.secondary)
      }
    }
    .accessibilityElement(children: .combine)
  }
}

struct FocusReadingCard: View {
  @Environment(AppStore.self) var store
  let entry: AttentionEntry
  var compact = false
  var tags: [Attention] = []
  var body: some View {
    switch entry {
    case .summary(let digest):
      DigestReadingCard(digest: digest, compact: compact, tags: tags)
    case .response(let item):
      SummaryReadingCard(
        recordID: item.id,
        groupName: item.groupName,
        text: item.title,
        reason: item.reason,
        date: item.message.date,
        messages: [item.message],
        viewed: item.status == "done",
        compact: compact,
        stateLabel: item.status == "snoozed" ? "稍后提醒" : nil,
        highlightedIDs: item.definite ? [item.message.id] : [],
        accountID: item.message.accountID,
        groupID: item.message.groupID,
        preferredMemoTitle: item.title,
        suggestedDueDateISO: item.suggestedDueDateISO,
        suggestedDueTimeHHMM: item.suggestedDueTimeHHMM,
        onRead: { store.readFocusEntries([entry]) },
        onSnooze: item.status == "pending" ? { store.snooze(item) } : nil
      )
    }
  }
}
