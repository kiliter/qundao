import AppKit
import QundaoCore
import SwiftUI

// MARK: - Markdown 插入指令动作

enum MarkdownInsertCommand: Equatable {
  case heading(Int)
  case bold
  case italic
  case inlineCode
  case codeBlock
  case bulletList
  case numberedList
  case blockquote
  case divider
}

struct MarkdownCommandTrigger: Equatable {
  let id = UUID()
  let command: MarkdownInsertCommand
}

// MARK: - 弹出式 Markdown 提示词工作台 Sheet

struct P5MarkdownPromptEditorSheet: View {
  enum EditorLayoutMode: String, CaseIterable, Identifiable {
    case split = "split"
    case writeOnly = "write"
    case previewOnly = "preview"

    var id: String { rawValue }

    var title: String {
      switch self {
      case .split: return "分栏对照"
      case .writeOnly: return "专注编辑"
      case .previewOnly: return "渲染预览"
      }
    }
  }

  let title: String
  let subtitle: String
  let defaultPrompt: String
  let savedPrompt: String
  let maxUTF8Bytes: Int
  let onSave: (String) throws -> Void

  @Environment(\.dismiss) private var dismiss
  @State private var draft: String
  @State private var mode: EditorLayoutMode = .split
  @State private var commandTrigger: MarkdownCommandTrigger?
  @State private var saveError: String?

  init(
    title: String,
    subtitle: String,
    initialText: String,
    defaultPrompt: String,
    savedPrompt: String,
    maxUTF8Bytes: Int = ModelPrompts.maximumBytes,
    onSave: @escaping (String) throws -> Void
  ) {
    self.title = title
    self.subtitle = subtitle
    self.defaultPrompt = defaultPrompt
    self.savedPrompt = savedPrompt
    self.maxUTF8Bytes = maxUTF8Bytes
    self.onSave = onSave
    self._draft = State(initialValue: initialText)
  }

  private var utf8ByteCount: Int { draft.utf8.count }
  private var lineCount: Int { max(1, draft.components(separatedBy: "\n").count) }
  private var isOverLimit: Bool { utf8ByteCount > maxUTF8Bytes }
  private var isModifiedFromSaved: Bool { draft != savedPrompt }
  private var isDefaultContent: Bool {
    let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty || draft == defaultPrompt
  }

  var body: some View {
    VStack(spacing: 0) {
      // 1. 顶部工作台标题栏
      HStack(alignment: .center, spacing: 12) {
        VStack(alignment: .leading, spacing: 5) {
          HStack(spacing: 8) {
            P5SectionTitle("MARKDOWN 提示词编辑器")
            Text(title)
              .font(.system(size: 15, weight: .black))
              .foregroundStyle(P5.ink)
            statusPill
          }
          Text(subtitle)
            .font(.system(size: 11.5))
            .foregroundStyle(P5.secondary)
            .lineLimit(2)
        }

        Spacer(minLength: 12)

        P5SegmentedOptionRow(
          options: Array(EditorLayoutMode.allCases),
          selected: mode,
          title: \.title,
          onSelect: { mode = $0 }
        )
        .frame(width: 246)
      }
      .padding(.horizontal, 22)
      .padding(.vertical, 15)
      .background(P5.paper)
      .overlay(alignment: .bottom) {
        Rectangle().fill(P5.ink).frame(height: 2)
      }

      // 2. Markdown 快捷语法工具栏 + 实时字节预算仪表
      HStack(spacing: 5) {
        Group {
          toolbarButton(label: "H1", help: "一级标题 (# )") { send(.heading(1)) }
          toolbarButton(label: "H2", help: "二级标题 (## )") { send(.heading(2)) }
          toolbarButton(label: "H3", help: "三级标题 (### )") { send(.heading(3)) }

          toolbarDivider

          toolbarIconButton(symbol: "bold", label: "粗体", help: "加粗 (**文本**)") { send(.bold) }
          toolbarIconButton(symbol: "italic", label: "斜体", help: "斜体 (*文本*)") { send(.italic) }
          toolbarIconButton(symbol: "chevron.left.forwardslash.chevron.right", label: "代码", help: "行内代码 (`code`)") { send(.inlineCode) }
          toolbarIconButton(symbol: "curlybraces.square", label: "代码块", help: "多行围栏代码块 (```)") { send(.codeBlock) }

          toolbarDivider

          toolbarIconButton(symbol: "list.bullet", label: "列表", help: "无序列表 (- )") { send(.bulletList) }
          toolbarIconButton(symbol: "list.number", label: "编号", help: "有序列表 (1. )") { send(.numberedList) }
          toolbarIconButton(symbol: "text.quote", label: "约束引用", help: "引用块 (> )") { send(.blockquote) }
          toolbarIconButton(symbol: "minus", label: "分割线", help: "水平分割线 (---)") { send(.divider) }
        }
        .disabled(mode == .previewOnly)
        .opacity(mode == .previewOnly ? 0.45 : 1.0)

        Spacer(minLength: 8)

        HStack(spacing: 10) {
          Text("\(lineCount) 行 · \(draft.count) 字")
            .font(.system(size: 11, weight: .semibold).monospacedDigit())
            .foregroundStyle(P5.secondary)

          HStack(spacing: 6) {
            GeometryReader { proxy in
              let frac = min(1.0, Double(utf8ByteCount) / Double(max(1, maxUTF8Bytes)))
              ZStack(alignment: .leading) {
                Rectangle().fill(Color.black.opacity(0.08))
                Rectangle()
                  .fill(isOverLimit ? P5.red : (frac > 0.85 ? P5.warn : P5.ink))
                  .frame(width: proxy.size.width * frac)
              }
            }
            .frame(width: 48, height: 6)

            Text("\(utf8ByteCount) / \(maxUTF8Bytes) B")
              .font(.system(size: 10.5, weight: .bold).monospacedDigit())
              .foregroundStyle(isOverLimit ? P5.red : P5.secondary)
          }
        }
      }
      .padding(.horizontal, 18)
      .padding(.vertical, 8)
      .background(P5.fieldPaper)
      .overlay(alignment: .bottom) {
        Rectangle().fill(P5.line).frame(height: 1)
      }

      // 3. 编辑器与实时 Markdown 预览主体
      HStack(spacing: 0) {
        if mode != .previewOnly {
          VStack(alignment: .leading, spacing: 0) {
            paneSectionBar(symbol: "square.and.pencil", title: "MARKDOWN 源码（自动禁用弯引号替换，支持 ⌘Z 撤销）")
            P5MarkdownSourceTextView(
              text: $draft,
              commandTrigger: commandTrigger
            )
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        }

        if mode == .split {
          Rectangle().fill(P5.ink.opacity(0.18)).frame(width: 1.5)
        }

        if mode != .writeOnly {
          VStack(alignment: .leading, spacing: 0) {
            paneSectionBar(symbol: "eye.fill", title: "实时结构化预览")
            P5MarkdownLivePreview(markdown: draft)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)

      // 4. 底部操作栏
      VStack(spacing: 8) {
        if let saveError, !saveError.isEmpty {
          HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
              .foregroundStyle(P5.red)
            Text(saveError)
              .font(.system(size: 11.5, weight: .semibold))
              .foregroundStyle(P5.red)
            Spacer()
          }
        } else if isOverLimit {
          HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
              .foregroundStyle(P5.red)
            Text("当前提示词已超出 \(maxUTF8Bytes) UTF-8 字节上限，请精简后再保存。")
              .font(.system(size: 11.5, weight: .semibold))
              .foregroundStyle(P5.red)
            Spacer()
          }
        }

        HStack(spacing: 10) {
          Button("恢复内置默认") {
            draft = defaultPrompt
            saveError = nil
          }
          .buttonStyle(P5ButtonStyle(compact: true))
          .disabled(draft == defaultPrompt)

          if isModifiedFromSaved {
            Button("还原已保存版本") {
              draft = savedPrompt
              saveError = nil
            }
            .buttonStyle(P5ButtonStyle(kind: .quiet, compact: true))
          }

          Spacer(minLength: 8)

          Text("快捷键：⌘S 保存并生效 · Esc 关闭")
            .font(.system(size: 10.5))
            .foregroundStyle(P5.secondary)

          Button("取消") {
            dismiss()
          }
          .keyboardShortcut(.cancelAction)

          Button("保存提示词") {
            commitSave()
          }
          .buttonStyle(P5ButtonStyle(kind: .primary))
          .keyboardShortcut("s", modifiers: .command)
          .disabled(isOverLimit)
        }
      }
      .padding(.horizontal, 22)
      .padding(.vertical, 13)
      .background(P5.paper)
      .overlay(alignment: .top) {
        Rectangle().fill(P5.ink.opacity(0.2)).frame(height: 1)
      }
    }
    .frame(minWidth: 860, idealWidth: 960, minHeight: 580, idealHeight: 660)
    .background(P5.mainPaper)
    .foregroundStyle(P5.ink)
    .preferredColorScheme(.light)
  }

  // MARK: - 子组件辅助

  @ViewBuilder
  private var statusPill: some View {
    if isModifiedFromSaved {
      Text("● 未保存修改")
        .font(.system(size: 10.5, weight: .black))
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(P5.red, in: P5Slant(slant: 0.06))
    } else if isDefaultContent {
      Text("内置默认")
        .font(.system(size: 10.5, weight: .bold))
        .foregroundStyle(P5.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(P5.fieldPaper)
        .overlay(Rectangle().stroke(P5.line, lineWidth: 1))
    } else {
      Text("✓ 已自定义生效")
        .font(.system(size: 10.5, weight: .heavy))
        .foregroundStyle(P5.okStrong)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(P5.memoGreenSoft)
    }
  }

  private var toolbarDivider: some View {
    Rectangle()
      .fill(P5.line)
      .frame(width: 1, height: 16)
      .padding(.horizontal, 3)
  }

  private func paneSectionBar(symbol: String, title: String) -> some View {
    HStack(spacing: 6) {
      Image(systemName: symbol)
        .font(.system(size: 10, weight: .bold))
        .foregroundStyle(P5.red)
      Text(title)
        .font(.system(size: 10, weight: .heavy))
        .tracking(0.6)
        .foregroundStyle(P5.secondary)
      Spacer()
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 6)
    .background(P5.paper.opacity(0.75))
    .overlay(alignment: .bottom) {
      Rectangle().fill(P5.line.opacity(0.8)).frame(height: 1)
    }
  }

  private func toolbarButton(label: String, help: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Text(label)
        .font(.system(size: 11, weight: .black, design: .monospaced))
        .foregroundStyle(P5.ink)
        .padding(.horizontal, 7)
        .frame(height: 24)
        .background(Color.white)
        .overlay(Rectangle().stroke(P5.line, lineWidth: 1))
    }
    .buttonStyle(.plain)
    .help(help)
  }

  private func toolbarIconButton(symbol: String, label: String, help: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      HStack(spacing: 3.5) {
        Image(systemName: symbol)
          .font(.system(size: 10, weight: .bold))
        Text(label)
          .font(.system(size: 10.5, weight: .semibold))
      }
      .foregroundStyle(P5.ink)
      .padding(.horizontal, 7.5)
      .frame(height: 24)
      .background(Color.white)
      .overlay(Rectangle().stroke(P5.line, lineWidth: 1))
    }
    .buttonStyle(.plain)
    .help(help)
  }

  private func send(_ cmd: MarkdownInsertCommand) {
    if mode == .previewOnly {
      mode = .split
    }
    commandTrigger = MarkdownCommandTrigger(command: cmd)
  }

  private func commitSave() {
    do {
      try onSave(draft)
      saveError = nil
      dismiss()
    } catch {
      saveError = error.localizedDescription
    }
  }
}

// MARK: - AppKit 高性能 Markdown 源码编辑器（禁用弯引号替换 + 中文输入法保护 + 轻量语法着色）

private struct P5MarkdownSourceTextView: NSViewRepresentable {
  @Binding var text: String
  let commandTrigger: MarkdownCommandTrigger?

  func makeCoordinator() -> Coordinator {
    Coordinator(parent: self)
  }

  func makeNSView(context: Context) -> NSScrollView {
    let scrollView = NSScrollView()
    scrollView.hasVerticalScroller = true
    scrollView.autohidesScrollers = true
    scrollView.borderType = .noBorder
    scrollView.drawsBackground = true
    scrollView.backgroundColor = .white

    let textView = NSTextView()
    textView.isRichText = false
    textView.importsGraphics = false
    textView.allowsUndo = true
    textView.isEditable = true
    textView.isSelectable = true
    textView.usesFindBar = true
    textView.isAutomaticQuoteSubstitutionEnabled = false
    textView.isAutomaticDashSubstitutionEnabled = false
    textView.isAutomaticTextReplacementEnabled = false
    textView.isAutomaticSpellingCorrectionEnabled = false
    textView.backgroundColor = .white
    textView.insertionPointColor = NSColor(srgbRed: 0.902, green: 0, blue: 0.071, alpha: 1)
    textView.textContainerInset = NSSize(width: 14, height: 14)
    textView.isVerticallyResizable = true
    textView.isHorizontallyResizable = false
    textView.autoresizingMask = [.width]
    textView.textContainer?.widthTracksTextView = true
    textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
    textView.font = Coordinator.baseFont
    textView.defaultParagraphStyle = Coordinator.paragraphStyle
    textView.string = text
    textView.delegate = context.coordinator

    scrollView.documentView = textView
    context.coordinator.textView = textView
    context.coordinator.applySyntaxHighlightingIfSafe()
    return scrollView
  }

  func updateNSView(_ scrollView: NSScrollView, context: Context) {
    context.coordinator.parent = self
    guard let textView = context.coordinator.textView else { return }

    if !textView.hasMarkedText(), textView.string != text {
      let savedRanges = textView.selectedRanges
      textView.string = text
      context.coordinator.applySyntaxHighlightingIfSafe()
      let maxLen = (textView.string as NSString).length
      if let first = savedRanges.first?.rangeValue, first.location <= maxLen {
        let clampedLen = min(first.length, max(0, maxLen - first.location))
        textView.setSelectedRange(NSRange(location: first.location, length: clampedLen))
      }
    }

    if let trigger = commandTrigger, trigger.id != context.coordinator.lastHandledCommandID {
      context.coordinator.lastHandledCommandID = trigger.id
      context.coordinator.applyCommand(trigger.command)
    }
  }

  final class Coordinator: NSObject, NSTextViewDelegate {
    static let baseFont = NSFont.monospacedSystemFont(ofSize: 12.8, weight: .regular)
    static let boldFont = NSFont.monospacedSystemFont(ofSize: 13.2, weight: .bold)
    static let headingFont = NSFont.monospacedSystemFont(ofSize: 14.0, weight: .heavy)
    static let inkColor = NSColor(srgbRed: 0.08, green: 0.08, blue: 0.08, alpha: 1)
    static let redColor = NSColor(srgbRed: 0.85, green: 0.02, blue: 0.08, alpha: 1)
    static let quoteColor = NSColor(srgbRed: 0.36, green: 0.35, blue: 0.33, alpha: 1)
    static let codeColor = NSColor(srgbRed: 0.04, green: 0.36, blue: 0.68, alpha: 1)
    static let codeBgColor = NSColor(srgbRed: 0.95, green: 0.95, blue: 0.93, alpha: 1)

    static let paragraphStyle: NSParagraphStyle = {
      let p = NSMutableParagraphStyle()
      p.lineSpacing = 5
      return p
    }()

    private static let inlineCodeRegex = try? NSRegularExpression(pattern: "`[^`\\n]+`")
    private static let boldRegex = try? NSRegularExpression(pattern: "\\*\\*[^*\\n]+\\*\\*")

    var parent: P5MarkdownSourceTextView
    weak var textView: NSTextView?
    var lastHandledCommandID: UUID?
    private var isHighlighting = false

    init(parent: P5MarkdownSourceTextView) {
      self.parent = parent
    }

    func textDidChange(_ notification: Notification) {
      guard let textView, !isHighlighting else { return }
      if parent.text != textView.string {
        parent.text = textView.string
      }
      applySyntaxHighlightingIfSafe()
    }

    /// 仅在非输入法拼音组词态（`!hasMarkedText()`）执行轻量属性着色，保证中文输入零打断。
    func applySyntaxHighlightingIfSafe() {
      guard let textView,
            !textView.hasMarkedText(),
            let storage = textView.textStorage
      else {
        return
      }
      let raw = storage.string as NSString
      let fullRange = NSRange(location: 0, length: raw.length)
      guard fullRange.length <= 64_000 else { return }

      isHighlighting = true
      defer { isHighlighting = false }

      storage.beginEditing()
      storage.setAttributes(
        [
          .font: Self.baseFont,
          .foregroundColor: Self.inkColor,
          .paragraphStyle: Self.paragraphStyle,
        ],
        range: fullRange
      )

      var inCodeFence = false
      raw.enumerateSubstrings(in: fullRange, options: [.byLines]) { line, lineRange, _, _ in
        guard let line else { return }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("```") {
          inCodeFence.toggle()
          storage.addAttributes(
            [.foregroundColor: Self.codeColor, .font: Self.boldFont, .backgroundColor: Self.codeBgColor],
            range: lineRange
          )
          return
        }
        if inCodeFence {
          storage.addAttributes(
            [.foregroundColor: Self.codeColor, .backgroundColor: Self.codeBgColor],
            range: lineRange
          )
          return
        }
        if trimmed.hasPrefix("#") {
          storage.addAttributes(
            [.font: Self.headingFont, .foregroundColor: Self.redColor],
            range: lineRange
          )
        } else if trimmed.hasPrefix(">") {
          storage.addAttributes(
            [.foregroundColor: Self.quoteColor],
            range: lineRange
          )
        } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
          let prefixLen = min(2, lineRange.length)
          storage.addAttributes(
            [.foregroundColor: Self.redColor, .font: Self.boldFont],
            range: NSRange(location: lineRange.location, length: prefixLen)
          )
        }
      }

      if let boldRegex = Self.boldRegex {
        for match in boldRegex.matches(in: storage.string, range: fullRange) {
          storage.addAttribute(.font, value: Self.boldFont, range: match.range)
        }
      }
      if let inlineCodeRegex = Self.inlineCodeRegex {
        for match in inlineCodeRegex.matches(in: storage.string, range: fullRange) {
          storage.addAttributes(
            [.foregroundColor: Self.codeColor, .backgroundColor: Self.codeBgColor],
            range: match.range
          )
        }
      }

      storage.endEditing()
      textView.typingAttributes = [
        .font: Self.baseFont,
        .foregroundColor: Self.inkColor,
        .paragraphStyle: Self.paragraphStyle,
      ]
    }

    func applyCommand(_ command: MarkdownInsertCommand) {
      guard let textView else { return }
      let nsString = textView.string as NSString
      let sel = textView.selectedRange()
      let selectedText = (sel.location != NSNotFound && sel.location + sel.length <= nsString.length)
        ? nsString.substring(with: sel)
        : ""

      let replacement: String
      let cursorOffsetFromInsertStart: Int
      let selectionLengthAfter: Int

      switch command {
      case .heading(let level):
        let hashes = String(repeating: "#", count: max(1, min(4, level))) + " "
        let target = selectedText.isEmpty ? "章节标题" : selectedText
        let needsLeadingNewline = sel.location > 0 && nsString.substring(with: NSRange(location: sel.location - 1, length: 1)) != "\n"
        let prefix = needsLeadingNewline ? "\n\(hashes)" : hashes
        replacement = prefix + target
        cursorOffsetFromInsertStart = (prefix as NSString).length
        selectionLengthAfter = (target as NSString).length

      case .bold:
        let inner = selectedText.isEmpty ? "重点内容" : selectedText
        replacement = "**\(inner)**"
        cursorOffsetFromInsertStart = 2
        selectionLengthAfter = (inner as NSString).length

      case .italic:
        let inner = selectedText.isEmpty ? "强调说明" : selectedText
        replacement = "*\(inner)*"
        cursorOffsetFromInsertStart = 1
        selectionLengthAfter = (inner as NSString).length

      case .inlineCode:
        let inner = selectedText.isEmpty ? "字段或示例" : selectedText
        replacement = "`\(inner)`"
        cursorOffsetFromInsertStart = 1
        selectionLengthAfter = (inner as NSString).length

      case .codeBlock:
        let inner = selectedText.isEmpty ? "在此编写示例或规则块" : selectedText
        let needsLeadingNewline = sel.location > 0 && nsString.substring(with: NSRange(location: sel.location - 1, length: 1)) != "\n"
        let open = (needsLeadingNewline ? "\n" : "") + "```\n"
        replacement = "\(open)\(inner)\n```\n"
        cursorOffsetFromInsertStart = (open as NSString).length
        selectionLengthAfter = (inner as NSString).length

      case .bulletList:
        let inner = selectedText.isEmpty ? "规则要点" : selectedText
        let needsLeadingNewline = sel.location > 0 && nsString.substring(with: NSRange(location: sel.location - 1, length: 1)) != "\n"
        let prefix = (needsLeadingNewline ? "\n" : "") + "- "
        replacement = prefix + inner
        cursorOffsetFromInsertStart = (prefix as NSString).length
        selectionLengthAfter = (inner as NSString).length

      case .numberedList:
        let inner = selectedText.isEmpty ? "步骤或条件" : selectedText
        let needsLeadingNewline = sel.location > 0 && nsString.substring(with: NSRange(location: sel.location - 1, length: 1)) != "\n"
        let prefix = (needsLeadingNewline ? "\n" : "") + "1. "
        replacement = prefix + inner
        cursorOffsetFromInsertStart = (prefix as NSString).length
        selectionLengthAfter = (inner as NSString).length

      case .blockquote:
        let inner = selectedText.isEmpty ? "硬性约束或注意事项" : selectedText
        let needsLeadingNewline = sel.location > 0 && nsString.substring(with: NSRange(location: sel.location - 1, length: 1)) != "\n"
        let prefix = (needsLeadingNewline ? "\n" : "") + "> "
        replacement = prefix + inner
        cursorOffsetFromInsertStart = (prefix as NSString).length
        selectionLengthAfter = (inner as NSString).length

      case .divider:
        replacement = "\n---\n"
        cursorOffsetFromInsertStart = (replacement as NSString).length
        selectionLengthAfter = 0
      }

      if textView.shouldChangeText(in: sel, replacementString: replacement) {
        textView.replaceCharacters(in: sel, with: replacement)
        textView.didChangeText()
        let newLoc = sel.location + cursorOffsetFromInsertStart
        textView.setSelectedRange(NSRange(location: newLoc, length: selectionLengthAfter))
        textView.window?.makeFirstResponder(textView)
      }
    }
  }
}

// MARK: - 结构化 Markdown 实时预览面板

private struct P5MarkdownLivePreview: View {
  let markdown: String

  private enum Block: Identifiable {
    case heading(id: Int, level: Int, text: String)
    case codeFence(id: Int, language: String, code: String)
    case quote(id: Int, text: String)
    case bullet(id: Int, marker: String, text: String)
    case divider(id: Int)
    case paragraph(id: Int, text: String)

    var id: Int {
      switch self {
      case .heading(let id, _, _),
           .codeFence(let id, _, _),
           .quote(let id, _),
           .bullet(let id, _, _),
           .divider(let id),
           .paragraph(let id, _):
        return id
      }
    }
  }

  private var blocks: [Block] {
    Self.parseBlocks(from: markdown)
  }

  var body: some View {
    ScrollView {
      if markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        VStack(spacing: 8) {
          Text("提示词为空（将自动回退使用内置默认提示词）")
            .font(.system(size: 12.5, weight: .bold))
            .foregroundStyle(P5.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
      } else {
        VStack(alignment: .leading, spacing: 11) {
          ForEach(blocks) { block in
            render(block)
          }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .background(P5.fieldPaper.opacity(0.65))
  }

  @ViewBuilder
  private func render(_ block: Block) -> some View {
    switch block {
    case .heading(_, let level, let text):
      let size: CGFloat = switch level {
      case 1: 17.5
      case 2: 15.0
      case 3: 13.5
      default: 12.5
      }
      VStack(alignment: .leading, spacing: 5) {
        HStack(spacing: 7) {
          Rectangle()
            .fill(level == 1 ? P5.red : P5.ink)
            .frame(width: 4, height: size)
          inlineMarkdownText(text)
            .font(.system(size: size, weight: .black))
            .foregroundStyle(P5.ink)
        }
        if level <= 2 {
          Rectangle().fill(P5.line).frame(height: 1)
        }
      }
      .padding(.top, level == 1 ? 6 : 3)

    case .codeFence(_, let language, let code):
      VStack(alignment: .leading, spacing: 0) {
        if !language.isEmpty {
          Text(language.uppercased())
            .font(.system(size: 9.5, weight: .black, design: .monospaced))
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(P5.ink)
        }
        Text(code)
          .font(.system(size: 11.8, weight: .regular, design: .monospaced))
          .foregroundStyle(P5.ink)
          .textSelection(.enabled)
          .padding(11)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      .background(Color.white)
      .overlay(Rectangle().stroke(P5.ink.opacity(0.24), lineWidth: 1))

    case .quote(_, let text):
      HStack(alignment: .top, spacing: 10) {
        Rectangle().fill(P5.red).frame(width: 3.5)
        inlineMarkdownText(text)
          .font(.system(size: 12.5))
          .foregroundStyle(P5.ink.opacity(0.84))
          .lineSpacing(4)
      }
      .padding(.vertical, 6)
      .padding(.horizontal, 10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(P5.redSoft.opacity(0.45))

    case .bullet(_, let marker, let text):
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text(marker)
          .font(.system(size: 12, weight: .black).monospacedDigit())
          .foregroundStyle(P5.red)
          .frame(minWidth: 14, alignment: .trailing)
        inlineMarkdownText(text)
          .font(.system(size: 12.5))
          .foregroundStyle(P5.ink)
          .lineSpacing(4)
      }

    case .divider:
      Rectangle()
        .fill(P5.line)
        .frame(height: 1.5)
        .padding(.vertical, 4)

    case .paragraph(_, let text):
      inlineMarkdownText(text)
        .font(.system(size: 12.6))
        .foregroundStyle(P5.ink.opacity(0.92))
        .lineSpacing(4.5)
        .textSelection(.enabled)
    }
  }

  private func inlineMarkdownText(_ raw: String) -> Text {
    let options = AttributedString.MarkdownParsingOptions(
      interpretedSyntax: .inlineOnlyPreservingWhitespace
    )
    if let parsed = try? AttributedString(markdown: raw, options: options) {
      return Text(parsed)
    }
    return Text(raw)
  }

  private static func parseBlocks(from source: String) -> [Block] {
    let lines = source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    var blocks: [Block] = []
    var nextID = 0
    var idx = 0

    while idx < lines.count {
      let line = lines[idx]
      let trimmed = line.trimmingCharacters(in: .whitespaces)

      if trimmed.isEmpty {
        idx += 1
        continue
      }

      // 1. 围栏代码块
      if trimmed.hasPrefix("```") {
        let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
        idx += 1
        var codeLines: [String] = []
        while idx < lines.count {
          let current = lines[idx]
          if current.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
            idx += 1
            break
          }
          codeLines.append(current)
          idx += 1
        }
        blocks.append(.codeFence(id: nextID, language: lang, code: codeLines.joined(separator: "\n")))
        nextID += 1
        continue
      }

      // 2. 水平分割线
      if trimmed == "---" || trimmed == "***" || trimmed == "___" {
        blocks.append(.divider(id: nextID))
        nextID += 1
        idx += 1
        continue
      }

      // 3. 标题 (# ~ ####)
      if trimmed.hasPrefix("#") {
        let hashes = trimmed.prefix { $0 == "#" }
        let rest = trimmed.dropFirst(hashes.count)
        if (1...4).contains(hashes.count), rest.first == " " {
          blocks.append(.heading(
            id: nextID,
            level: hashes.count,
            text: rest.trimmingCharacters(in: .whitespaces)
          ))
          nextID += 1
          idx += 1
          continue
        }
      }

      // 4. 引用块 (>)
      if trimmed.hasPrefix(">") {
        var quoteLines: [String] = []
        while idx < lines.count {
          let t = lines[idx].trimmingCharacters(in: .whitespaces)
          guard t.hasPrefix(">") else { break }
          quoteLines.append(String(t.dropFirst()).trimmingCharacters(in: .whitespaces))
          idx += 1
        }
        blocks.append(.quote(id: nextID, text: quoteLines.joined(separator: "\n")))
        nextID += 1
        continue
      }

      // 5. 无序列表 (- / * / •)
      if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
        let content = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        blocks.append(.bullet(id: nextID, marker: "•", text: content))
        nextID += 1
        idx += 1
        continue
      }

      // 6. 有序列表 (1. )
      if let dotIndex = trimmed.firstIndex(of: "."),
         dotIndex > trimmed.startIndex,
         trimmed[..<dotIndex].allSatisfy(\.isNumber)
      {
        let afterDot = trimmed.index(after: dotIndex)
        if afterDot < trimmed.endIndex, trimmed[afterDot] == " " {
          let numMarker = String(trimmed[...dotIndex])
          let content = String(trimmed[trimmed.index(after: afterDot)...]).trimmingCharacters(in: .whitespaces)
          blocks.append(.bullet(id: nextID, marker: numMarker, text: content))
          nextID += 1
          idx += 1
          continue
        }
      }

      // 7. 普通段落（合并连续普通文本行）
      var paraLines: [String] = [line]
      idx += 1
      while idx < lines.count {
        let nextLine = lines[idx]
        let nextTrimmed = nextLine.trimmingCharacters(in: .whitespaces)
        if nextTrimmed.isEmpty
          || nextTrimmed.hasPrefix("```")
          || nextTrimmed.hasPrefix("#")
          || nextTrimmed.hasPrefix(">")
          || nextTrimmed.hasPrefix("- ")
          || nextTrimmed.hasPrefix("* ")
          || nextTrimmed == "---"
        {
          break
        }
        paraLines.append(nextLine)
        idx += 1
      }
      blocks.append(.paragraph(id: nextID, text: paraLines.joined(separator: "\n")))
      nextID += 1
    }

    return blocks
  }
}
