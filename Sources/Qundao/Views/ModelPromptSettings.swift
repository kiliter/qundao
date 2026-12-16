import QundaoCore
import SwiftUI

/// 模型系统提示词配置卡片：以紧凑摘要卡展示当前生效状态与预览，点击弹出专业 Markdown 提示词工作台。
struct ModelPromptSettings: View {
  private enum PromptTarget: String, Identifiable {
    case summary
    case jev

    var id: String { rawValue }

    var title: String {
      switch self {
      case .summary: return "AI 摘要 · OpenAI Responses"
      case .jev: return "相关性决策 · Jev"
      }
    }

    var symbol: String {
      switch self {
      case .summary: return "doc.text.magnifyingglass"
      case .jev: return "brain.head.profile"
      }
    }

    var subtitle: String {
      switch self {
      case .summary:
        return "控制摘要重点、待办整理和相关性判断。完整未读、分段汇总及 JSON 输出与证据约束由程序自动保留。"
      case .jev:
        return "同时用于“是否相关”和“是否需要回应”两个问题。消息编号与概率格式由程序保留，本地明确命中规则仍然有效。"
      }
    }

    var defaultPrompt: String {
      switch self {
      case .summary: return ModelPrompts.summaryDefault
      case .jev: return ModelPrompts.jevDefault
      }
    }
  }

  @Environment(AppStore.self) private var store
  @Environment(\.pageActive) private var pageActive

  @State private var summary = ""
  @State private var jev = ""
  @State private var loaded = false
  @State private var notice = ""
  @State private var failed = false
  @State private var editingTarget: PromptTarget?

  var body: some View {
    P5PaperCard {
      HStack(alignment: .center, spacing: 10) {
        P5SectionTitle("模型系统提示词")
        Spacer()
        Button("重新载入") {
          reload()
          notice = "已从配置文件重新载入当前提示词。"
          failed = false
        }
        .buttonStyle(P5ButtonStyle(kind: .quiet, compact: true))
        .disabled(store.loadingCredentials)
      }

      Text("分别定制 AI 摘要的表达风格与 Jev 的相关性判断标准。点击「打开 Markdown 编辑器」进入分栏对照与语法高亮工作台；留空或恢复默认将自动采用内置提示词。")
        .font(.system(size: 11.5))
        .foregroundStyle(P5.secondary)
        .fixedSize(horizontal: false, vertical: true)

      P5SettingsColumns(minimum: 360, spacing: 14) {
        promptSummaryTile(for: .summary, currentText: summary)
        promptSummaryTile(for: .jev, currentText: jev)
      }

      P5StatusNotice(text: notice, isError: failed)

      Text("保存在 ~/.config/qundao/config.toml，也可直接编辑该文件。新摘要任务使用保存后的提示词；正在执行的摘要沿用启动时的版本。Jev 会按新提示词重新判断待处理批次。")
        .font(.system(size: 11))
        .foregroundStyle(P5.secondary)
    }
    .sheet(item: $editingTarget) { target in
      let currentValue = (target == .summary) ? summary : jev
      P5MarkdownPromptEditorSheet(
        title: target.title,
        subtitle: target.subtitle,
        initialText: currentValue,
        defaultPrompt: target.defaultPrompt,
        savedPrompt: currentValue
      ) { updatedDraft in
        try saveSinglePrompt(target: target, newText: updatedDraft)
      }
    }
    .onAppear {
      if !loaded { reload() }
    }
    .onChange(of: pageActive) { _, active in
      if active { reload() }
    }
    .onChange(of: store.preferences.cpaSystemPrompt) { _, _ in
      reload()
    }
    .onChange(of: store.preferences.jevSystemPrompt) { _, _ in
      reload()
    }
    .onChange(of: store.loadingCredentials) { _, loading in
      if !loading { reload() }
    }
  }

  @ViewBuilder
  private func promptSummaryTile(for target: PromptTarget, currentText: String) -> some View {
    let isCustomized = currentText != target.defaultPrompt
    let lineCount = max(1, currentText.components(separatedBy: "\n").count)
    let previewText = condensedPreview(of: currentText)

    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 7) {
        Image(systemName: target.symbol)
          .font(.system(size: 12.5, weight: .bold))
          .foregroundStyle(isCustomized ? P5.red : P5.ink)
        Text(target.title)
          .font(.system(size: 12.8, weight: .black))
          .foregroundStyle(P5.ink)
          .lineLimit(1)
        Spacer(minLength: 4)

        if isCustomized {
          Text("已自定义 · \(lineCount) 行 · \(currentText.count) 字")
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
      }

      Text(target.subtitle)
        .font(.system(size: 11))
        .foregroundStyle(P5.secondary)
        .lineSpacing(2)
        .fixedSize(horizontal: false, vertical: true)

      Button {
        editingTarget = target
      } label: {
        HStack(alignment: .top, spacing: 8) {
          Rectangle()
            .fill(isCustomized ? P5.red : P5.ink.opacity(0.35))
            .frame(width: 3)
          Text(previewText)
            .font(.system(size: 11.2, weight: .regular, design: .monospaced))
            .foregroundStyle(P5.ink.opacity(0.84))
            .lineLimit(3)
            .multilineTextAlignment(.leading)
            .lineSpacing(3)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .frame(minHeight: 64, alignment: .topLeading)
        .background(P5.fieldPaper)
        .overlay(Rectangle().stroke(P5.line, lineWidth: 1))
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help("点击弹出 Markdown 编辑器查看或修改完整提示词")

      Spacer(minLength: 0)

      HStack(spacing: 8) {
        Button {
          editingTarget = target
        } label: {
          HStack(spacing: 5) {
            Image(systemName: "square.and.pencil")
              .font(.system(size: 11, weight: .bold))
            Text("打开 Markdown 编辑器")
          }
        }
        .buttonStyle(P5ButtonStyle(kind: .secondary, compact: true))
        .disabled(store.loadingCredentials)
        .accessibilityLabel("编辑\(target.title)系统提示词")

        if isCustomized {
          Button("恢复默认") {
            resetToDefault(target: target)
          }
          .buttonStyle(P5ButtonStyle(kind: .quiet, compact: true))
          .disabled(store.loadingCredentials)
          .accessibilityLabel("\(target.title)恢复默认")
        }

        Spacer(minLength: 0)
      }
    }
    .padding(14)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .background(Color.white)
    .overlay(alignment: .topLeading) {
      if isCustomized {
        Rectangle().fill(P5.red).frame(width: 28, height: 3)
      }
    }
    .overlay(Rectangle().stroke(isCustomized ? P5.ink : P5.line, lineWidth: isCustomized ? 1.2 : 1))
  }

  private func condensedPreview(of raw: String) -> String {
    let lines = raw
      .components(separatedBy: .newlines)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
    guard !lines.isEmpty else { return "（使用内置默认提示词）" }
    return lines.prefix(4).joined(separator: "\n")
  }

  private func reload() {
    summary = ModelPrompts.effectiveSummary(store.preferences.cpaSystemPrompt)
    jev = ModelPrompts.effectiveJev(store.preferences.jevSystemPrompt)
    loaded = true
  }

  private func saveSinglePrompt(target: PromptTarget, newText: String) throws {
    let nextSummary = (target == .summary) ? newText : summary
    let nextJev = (target == .jev) ? newText : jev
    try store.saveModelPrompts(summary: nextSummary, jev: nextJev)
    reload()
    notice = "「\(target.title)」提示词已保存。"
    failed = false
  }

  private func resetToDefault(target: PromptTarget) {
    do {
      try saveSinglePrompt(target: target, newText: target.defaultPrompt)
      notice = "「\(target.title)」已恢复为内置默认提示词。"
      failed = false
    } catch {
      notice = error.localizedDescription
      failed = true
    }
  }
}
