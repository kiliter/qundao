import QundaoCore
import SwiftUI

extension AppStore {
  /// 统一生成与 `store.update` 关联的偏好设置双向绑定，消除各设置页重复样板。
  func preferenceBinding<Value>(_ keyPath: WritableKeyPath<Preferences, Value>) -> Binding<Value> {
    Binding(
      get: { self.preferences[keyPath: keyPath] },
      set: { newValue in self.update { $0[keyPath: keyPath] = newValue } }
    )
  }
}

struct RulesPage: View {
  @Environment(AppStore.self) var store

  private static let concurrencyPresets: [Int] = [1, 2, 4, 6]
  private static let capacityPresets: [Int] = [20, 50, 100, 200]
  private static let flushPresets: [(label: String, seconds: Double)] = [
    ("1.5秒", 1.5),
    ("3秒", 3.0),
    ("5秒", 5.0),
    ("10秒", 10.0),
  ]

  var body: some View {
    P5SettingsColumns {
      P5TokenInputCard(
        title: "我的称呼",
        description: "姓名、群昵称、同事常用称呼。文字 @ 和点名请求命中后立即提醒，并保留原文。",
        placeholder: "输入称呼，回车或逗号分隔添加…",
        examples: ["小林", "张工"],
        values: store.preferences.names,
        onAdd: { value in store.update { $0.names.append(value) } },
        onRemove: { value in store.update { $0.names.removeAll { $0 == value } } }
      )
      P5TokenInputCard(
        title: "关注关键词与职责",
        description: "例如：签字接口、版本上线、客户验收。相关语义先在本机筛选，最终由 AI 核对。",
        placeholder: "输入关键词或职责短语…",
        examples: ["版本上线", "客户验收"],
        values: store.preferences.keywords,
        onAdd: { value in store.update { $0.keywords.append(value) } },
        onRemove: { value in store.update { $0.keywords.removeAll { $0 == value } } }
      )
    }

    DecisionSettings()

    P5PaperCard {
      P5SectionTitle("即时提醒与摘要开关")
      P5SettingsGroup {
        P5SettingsToggleRow(
          title: "明确 @我、@所有人 或点名找我时立即提示",
          subtitle: "命中后无需等待周期扫描，立即推入关注流并保留上下文原文。",
          isOn: store.preferenceBinding(\.immediateMentions)
        )
        P5SettingsDivider()
        P5SettingsToggleRow(
          title: "启用本地相关语义筛选",
          subtitle: store.semantic.available
            ? "本机中文语义模型可用。相近含义只作为候选，不直接判定有人找你。"
            : "本机中文语义模型不可用；当前使用称呼和关键词筛选，周期摘要仍由 AI 判断相关性。",
          isOn: store.preferenceBinding(\.semanticEnabled)
        )
        P5SettingsDivider()
        P5SettingsToggleRow(
          title: "启用 AI 即时与周期摘要",
          subtitle: "开启后对命中群与周期未读群自动整理结构化摘要。",
          isOn: store.preferenceBinding(\.aiEnabled)
        )
      }
    }

    P5PaperCard {
      P5SectionTitle("同群合并与并发调度")
      P5SettingsGroup {
        P5SettingsControlRow(
          title: "同时摘要并发数",
          subtitle: "跨群并行调用摘要模型的最大群数（同群任务始终严格串行，即时任务优先）。"
        ) {
          HStack(spacing: 8) {
            HStack(spacing: 4) {
              ForEach(Self.concurrencyPresets, id: \.self) { preset in
                P5QuickPillButton(
                  title: "\(preset)",
                  selected: store.preferences.concurrentSummaries == preset
                ) {
                  store.update { $0.summaryConcurrency = preset }
                }
              }
            }

            P5CompactNumberStepper(
              value: Binding(
                get: { Double(store.preferences.concurrentSummaries) },
                set: { val in store.update { $0.summaryConcurrency = Int(val.rounded()) } }
              ),
              range: 1...8,
              step: 1,
              unit: "个群",
              fieldWidth: 40
            )
          }
        }

        P5SettingsDivider()

        P5SettingsControlRow(
          title: "实时缓冲容量",
          subtitle: "单群实时缓冲池积攒达到该条数时，立即触发本批相关性判断。"
        ) {
          HStack(spacing: 8) {
            HStack(spacing: 4) {
              ForEach(Self.capacityPresets, id: \.self) { preset in
                P5QuickPillButton(
                  title: "\(preset)",
                  selected: store.preferences.bufferCapacity == preset
                ) {
                  store.update { $0.realtimeCapacity = preset }
                }
              }
            }

            P5CompactNumberStepper(
              value: Binding(
                get: { Double(store.preferences.bufferCapacity) },
                set: { val in store.update { $0.realtimeCapacity = Int(val.rounded()) } }
              ),
              range: 1...500,
              step: 10,
              unit: "条",
              fieldWidth: 48
            )
          }
        }

        P5SettingsDivider()

        P5SettingsControlRow(
          title: "首条最长等待",
          subtitle: "首条消息入池后的固定截止窗口，不会被后到消息无限顺延。"
        ) {
          HStack(spacing: 8) {
            HStack(spacing: 4) {
              ForEach(Self.flushPresets, id: \.label) { item in
                P5QuickPillButton(
                  title: item.label,
                  selected: abs(store.preferences.bufferInterval - item.seconds) < 0.05
                ) {
                  store.update { $0.realtimeFlushSeconds = item.seconds }
                }
              }
            }

            P5CompactNumberStepper(
              value: Binding(
                get: { store.preferences.bufferInterval },
                set: { val in store.update { $0.realtimeFlushSeconds = val } }
              ),
              range: 0.5...30.0,
              step: 0.5,
              fractionDigits: 1,
              unit: "秒",
              fieldWidth: 46
            )
          }
        }
      }

      Text("每次摘要执行均从 Alpha 读取该群完整未读，已摘要但仍未读的旧消息继续参与上下文；仅在成功落盘后推进末条标记，失败自动退避重试。")
        .font(.system(size: 11.2))
        .foregroundStyle(P5.secondary)
    }
  }
}

struct AppearancePage: View {
  @Environment(AppStore.self) var store

  var body: some View {
    VStack(alignment: .leading, spacing: 20) {
      // 上半区：左右对称均衡的双栏设置卡片（刘海形态交互 vs 系统通知与后台常驻）
      P5SettingsColumns(minimum: 380, spacing: 20) {
        P5PaperCard {
          IslandMiniPreview()

          VStack(alignment: .leading, spacing: 10) {
            P5SectionTitle("刘海位置与尺寸")
            P5SettingsGroup {
              IslandDisplayControls()
              P5SettingsDivider()
              IslandSizeControls()
            }
          }

          VStack(alignment: .leading, spacing: 10) {
            P5SectionTitle("展开交互")
            P5SettingsGroup {
              P5SettingsToggleRow(
                title: "鼠标悬停展开",
                subtitle: "移入屏幕顶部刘海区域自动展开面板，移开后延迟收起。",
                isOn: store.preferenceBinding(\.hover)
              )
              P5SettingsDivider()
              P5SettingsToggleRow(
                title: "相关提醒到达时短暂展开",
                subtitle: "新关注消息、待确认邮件或机能异常到达时闪现提示（外接屏使用悬浮岛）。",
                isOn: store.preferenceBinding(\.autoExpand)
              )
            }
          }
        }

        P5PaperCard {
          VStack(alignment: .leading, spacing: 10) {
            P5SectionTitle("通知与免打扰")
            P5SettingsGroup {
              P5SettingsToggleRow(
                title: "允许系统通知",
                subtitle: "在 macOS 通知中心推送与你相关的关注提醒。",
                isOn: Binding(
                  get: { store.preferences.notifications },
                  set: { on in
                    if on {
                      Task { await store.requestNotifications() }
                    } else {
                      store.update { $0.notifications = false }
                    }
                  }
                )
              )
              P5SettingsDivider()
              P5SettingsToggleRow(
                title: "通知隐藏消息正文",
                subtitle: "横幅仅提示有新关注，不在通知弹窗中暴露聊天原文。",
                isOn: store.preferenceBinding(\.hideNotificationText)
              )
              P5SettingsDivider()
              P5SettingsControlRow(
                title: "免打扰 1 小时",
                subtitle: "免打扰期间后台继续整理摘要，不主动弹出刘海和系统通知。"
              ) {
                Button(store.isQuiet ? "关闭免打扰" : "开启免打扰") {
                  store.toggleQuiet()
                }
                .buttonStyle(P5ButtonStyle(kind: store.isQuiet ? .primary : .secondary, compact: true))
              }
            }
          }

          StartupSettings()
        }
      }

      // 下半区：独立全宽的「机能监控与后台异常巡检」战术仪表卡
      P5PaperCard {
        PulseSettingsControls()
      }
    }
    .toggleStyle(.switch)
    .controlSize(.small)
  }
}

struct ConnectionPage: View {
  private struct ReasoningOption: Identifiable, Equatable {
    let value: String
    let label: String
    var id: String { value.isEmpty ? "__default__" : value }
  }

  @Environment(AppStore.self) var store
  @Environment(\.pageActive) private var pageActive

  @State private var alpha = ""
  @State private var baselineAlpha = ""

  @State private var cpa = ""
  @State private var summaryBaseURL = SummaryConfiguration.defaultBaseURL
  @State private var summaryModel = SummaryConfiguration.defaultModel
  @State private var summaryReasoning = ""

  @State private var baselineCPA = ""
  @State private var baselineSummary = SummaryConfiguration(
    baseURL: SummaryConfiguration.defaultBaseURL,
    model: SummaryConfiguration.defaultModel,
    reasoning: ""
  )

  @State private var loaded = false
  @State private var notice = ""
  @State private var noticeFailed = false

  private var summaryConfig: SummaryConfiguration {
    SummaryConfiguration(
      baseURL: summaryBaseURL.trimmingCharacters(in: .whitespacesAndNewlines),
      model: summaryModel.trimmingCharacters(in: .whitespacesAndNewlines),
      reasoning: summaryReasoning.trimmingCharacters(in: .whitespacesAndNewlines)
    )
  }

  private var isAlphaDirty: Bool {
    alpha != baselineAlpha
  }

  private var isSummaryDirty: Bool {
    cpa != baselineCPA
      || summaryBaseURL != baselineSummary.baseURL
      || summaryModel != baselineSummary.model
      || summaryReasoning != baselineSummary.reasoning
  }

  private var matchedCatalogModel: CatalogModel? {
    let id = summaryModel.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !id.isEmpty else { return nil }
    return store.models.first(where: { $0.id == id })
  }

  private var reasoningOptions: [String] {
    var result: [String] = []
    var seen = Set<String>()
    let candidates = ["low", "medium", "high"]
      + (matchedCatalogModel?.reasoningLevels ?? [])
      + (summaryReasoning.isEmpty ? [] : [summaryReasoning])
    for level in candidates {
      let trimmed = level.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
      result.append(trimmed)
    }
    return result
  }

  private var reasoningChoiceItems: [ReasoningOption] {
    var items = [ReasoningOption(value: "", label: "默认")]
    for level in reasoningOptions {
      let label: String = switch level.lowercased() {
      case "low": "低 (low)"
      case "medium": "中 (medium)"
      case "high": "高 (high)"
      default: level
      }
      items.append(ReasoningOption(value: level, label: label))
    }
    return items
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 22) {
      P5SettingsColumns(minimum: 400) {
        P5PaperCard {
          HStack(alignment: .center, spacing: 8) {
            P5SectionTitle("消息来源 · Alpha")
            Spacer()
            Text(store.status)
              .font(.system(size: 10.5, weight: .bold))
              .foregroundStyle(P5.secondary)
              .padding(.horizontal, 8)
              .padding(.vertical, 3)
              .background(P5.fieldPaper)
              .overlay(Rectangle().stroke(P5.line, lineWidth: 1))
          }

          Text("连接本机 Alpha HTTP REST / SSE 消息网关，拉取白名单群未读消息与实时推送。")
            .font(.system(size: 11.5))
            .foregroundStyle(P5.secondary)

          VStack(alignment: .leading, spacing: 5) {
            Text("服务地址")
              .font(.system(size: 12, weight: .bold))
              .foregroundStyle(P5.ink)
            HStack(spacing: 8) {
              Image(systemName: "bolt.horizontal.circle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(P5.okStrong)
              Text("http://127.0.0.1:9527")
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(P5.ink)
                .textSelection(.enabled)
              Spacer()
              Text("REST + SSE")
                .font(.system(size: 9.8, weight: .black, design: .monospaced))
                .foregroundStyle(P5.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7.5)
            .background(P5.fieldPaper)
            .overlay(Rectangle().stroke(P5.line, lineWidth: 1))
          }

          VStack(alignment: .leading, spacing: 5) {
            Text("Alpha 访问令牌")
              .font(.system(size: 12, weight: .bold))
              .foregroundStyle(P5.ink)
            P5SecretField(
              placeholder: "粘贴或输入 Alpha 访问令牌",
              text: $alpha,
              storageHint: "已载入令牌（保存在 ~/.config/qundao/config.toml）"
            )
          }

          if !store.accounts.isEmpty {
            P5SettingsGroup {
              P5SettingsControlRow(
                title: "当前监听微信账号",
                subtitle: "所有白名单群聊、消息过滤与摘要进度均按所选账号严格隔离。"
              ) {
                Picker(
                  "微信账号",
                  selection: Binding(
                    get: { store.preferences.accountID },
                    set: { store.selectAccount($0) }
                  )
                ) {
                  ForEach(store.accounts) { a in
                    Text(a.name.isEmpty ? "微信账号" : a.name).tag(a.id)
                  }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: 180)
              }
            }
          }

          HStack(spacing: 10) {
            Button("保存并连接") {
              do {
                try store.saveAlphaConnection(token: alpha)
                alpha = store.alphaToken
                baselineAlpha = alpha
                Task { await store.connect() }
              } catch {
                store.error = error.localizedDescription
              }
            }
            .buttonStyle(P5ButtonStyle(kind: .primary))
            .disabled(store.busy || store.loadingCredentials)

            if isAlphaDirty {
              Button("放弃修改") {
                reloadAlphaFromStore()
              }
              .buttonStyle(P5ButtonStyle(kind: .quiet, compact: true))
              .disabled(store.loadingCredentials)
            }
          }

          if let issue = store.upstreamHealth.alpha {
            P5UpstreamIssueCallout(
              issue: issue,
              probeTitle: store.upstreamHealth.probingAlpha ? "探测中…" : "立即探活",
              isProbing: store.upstreamHealth.probingAlpha,
              isProbeDisabled: store.loadingCredentials,
              onProbe: { Task { await store.probeAlpha() } }
            )
          }
        }

        P5PaperCard {
          HStack {
            P5SectionTitle("摘要模型 · OpenAI Responses")
            Spacer()
            Menu {
              Button("OpenAI 官方预设") {
                applySummaryDraft(.openAI)
                notice = "已填入 OpenAI 官方预设，点击保存摘要配置后生效。"
                noticeFailed = false
              }
            } label: {
              Label("填入预设", systemImage: "wand.and.stars")
                .font(.system(size: 11, weight: .bold))
            }
            .fixedSize()
          }

          Text("支持标准 OpenAI Responses API（POST /responses）及兼容代理。平时不对摘要模型做主动探活，仅在真实请求失败时于刘海提示异常。")
            .font(.system(size: 11.5))
            .foregroundStyle(P5.secondary)

          VStack(alignment: .leading, spacing: 5) {
            P5LabeledTextField(
              label: "Base URL",
              placeholder: "https://api.openai.com/v1",
              text: $summaryBaseURL,
              monospaced: true,
              leadingSymbol: "network"
            )
            P5EndpointPreview(
              endpoint: try? summaryConfig.responsesEndpoint(),
              prefix: "请求地址：POST ",
              invalidMessage: "请输入有效的 http(s) Base URL"
            )
          }

          P5LabeledTextField(
            label: "模型名称",
            placeholder: "例如 gpt-5.4、gpt-4.1、o4-mini",
            text: $summaryModel,
            monospaced: true,
            leadingSymbol: "cpu"
          ) {
            if !store.models.isEmpty {
              Menu("从目录选择（\(store.models.count)）") {
                ForEach(store.models) { model in
                  Button(model.name == model.id ? model.id : "\(model.name)（\(model.id)）") {
                    summaryModel = model.id
                    if !summaryReasoning.isEmpty,
                       !model.reasoningLevels.isEmpty,
                       !model.reasoningLevels.contains(summaryReasoning) {
                      summaryReasoning = ""
                    }
                  }
                }
              }
              .font(.system(size: 11, weight: .semibold))
              .fixedSize()
            }
          }

          if let m = matchedCatalogModel,
             m.context != nil || m.maxContext != nil || m.outputLimit != nil {
            HStack(spacing: 12) {
              modelMetric("上下文窗口", value: m.context)
              modelMetric("最大上下文", value: m.maxContext)
              modelMetric("输出上限", value: m.outputLimit)
            }
            .padding(10)
            .background(P5.fieldPaper)
            .overlay(Rectangle().stroke(P5.line, lineWidth: 1))
          }

          VStack(alignment: .leading, spacing: 6) {
            HStack {
              Text("推理强度 (Reasoning Effort)")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(P5.ink)
              Spacer()
              Text(summaryReasoning.isEmpty ? "不附加 reasoning 参数" : "传参 effort=\(summaryReasoning)")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(P5.secondary)
            }

            if reasoningChoiceItems.count <= 5 {
              let currentItem = reasoningChoiceItems.first(where: { $0.value == summaryReasoning })
                ?? ReasoningOption(value: summaryReasoning, label: summaryReasoning)
              P5SegmentedOptionRow(
                options: reasoningChoiceItems,
                selected: currentItem,
                title: \.label,
                onSelect: { summaryReasoning = $0.value }
              )
            } else {
              Picker("推理强度", selection: $summaryReasoning) {
                Text("默认（不传）").tag("")
                ForEach(reasoningOptions, id: \.self) { level in
                  Text(level).tag(level)
                }
              }
              .labelsHidden()
            }
          }

          VStack(alignment: .leading, spacing: 5) {
            Text("API Key")
              .font(.system(size: 12, weight: .bold))
              .foregroundStyle(P5.ink)
            P5SecretField(
              placeholder: "粘贴或输入 OpenAI Responses API Key",
              text: $cpa,
              storageHint: "已载入 API Key（保存在 ~/.config/qundao/config.toml）"
            )
          }

          TagFlowLayout(spacing: 10) {
            Button("保存摘要配置") {
              if saveSummaryConfiguration() {
                notice = "摘要配置已保存（未发送探活请求）。"
                noticeFailed = false
              }
            }
            .buttonStyle(P5ButtonStyle(kind: .primary))
            .disabled(store.loadingCredentials)

            Button("获取模型列表") {
              guard saveSummaryConfiguration() else { return }
              store.error = nil
              notice = "正在获取模型列表…"
              noticeFailed = false
              Task {
                await store.loadCatalog()
                if let err = store.error, !err.isEmpty {
                  notice = err
                  noticeFailed = true
                } else if !store.models.isEmpty {
                  if summaryModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    summaryModel = store.preferences.model
                  }
                  summaryReasoning = store.preferences.reasoning
                  baselineSummary = store.preferences.summaryConfiguration
                  notice = "已获取 \(store.models.count) 个模型，可按需选择或继续手填。"
                  noticeFailed = false
                } else {
                  notice = "模型列表返回为空，可直接手填模型名称。"
                  noticeFailed = false
                }
              }
            }
            .buttonStyle(P5ButtonStyle(kind: .secondary))
            .disabled(store.busy || store.loadingCredentials)

            if isSummaryDirty {
              Button("放弃修改") {
                reloadSummaryFromStore()
                notice = "已恢复当前保存的摘要模型配置。"
                noticeFailed = false
              }
              .buttonStyle(P5ButtonStyle(kind: .quiet, compact: true))
              .disabled(store.loadingCredentials)
            }
          }

          P5StatusNotice(text: notice, isError: noticeFailed)

          if let issue = store.upstreamHealth.summary {
            P5UpstreamIssueCallout(
              issue: issue,
              recoveryHint: "下次摘要成功或重新保存后自动清除。"
            )
          }
        }
      }
      JevConnectionCard()
      ModelPromptSettings()
      Text("密钥保存在 ~/.config/qundao/config.toml（仅本人可读，权限 600；配置文件中的 [cpa] 段保留向下兼容），也可直接编辑该文件，保存后自动生效。开始监听后，仅白名单群的未读消息会在周期摘要时发送至摘要模型（OpenAI Responses）；即时命中后也发送该群当时的完整未读。私聊和白名单外群聊在入口丢弃。诊断日志会保存白名单群入参和出参中的聊天正文，令牌和模型密钥会隐藏。")
        .font(.caption)
        .foregroundStyle(.secondary)
    }
    .onAppear {
      if !loaded {
        reloadAllFromStore()
      } else {
        synchronizeWithStore()
      }
    }
    .onChange(of: pageActive) { _, active in
      // 页面保留后不会再次 onAppear；重新显示时仅同步未脏的表单字段，保留用户未保存编辑。
      if active { synchronizeWithStore() }
    }
    .onChange(of: store.preferencesRevision) { _, _ in
      if pageActive { synchronizeWithStore() }
    }
    .onChange(of: store.credentialsRevision) { _, _ in
      if pageActive { synchronizeWithStore() }
    }
    .onChange(of: store.loadingCredentials) { _, loading in
      if !loading { synchronizeWithStore() }
    }
  }

  private func reloadAllFromStore() {
    reloadAlphaFromStore()
    reloadSummaryFromStore()
    loaded = true
  }

  private func reloadAlphaFromStore() {
    alpha = store.alphaToken
    baselineAlpha = alpha
  }

  private func reloadSummaryFromStore() {
    let latestConfig = store.preferences.summaryConfiguration
    cpa = store.cpaKey
    applySummaryDraft(latestConfig)
    baselineCPA = cpa
    baselineSummary = latestConfig
  }

  /// 仅当底层 Alpha 或摘要模型相关配置真正变更时同步；用户正在编辑的未保存草稿绝不被无关偏好变化冲掉。
  private func synchronizeWithStore() {
    guard loaded else {
      reloadAllFromStore()
      return
    }
    let latestAlpha = store.alphaToken
    if latestAlpha != baselineAlpha {
      if !isAlphaDirty || alpha.isEmpty {
        reloadAlphaFromStore()
      }
    }

    let latestCPA = store.cpaKey
    let latestSummary = store.preferences.summaryConfiguration
    if latestCPA != baselineCPA || latestSummary != baselineSummary {
      if !isSummaryDirty {
        reloadSummaryFromStore()
      } else {
        notice = "外部已保存的配置发生变化，当前未保存草稿已保留。可点击「放弃修改」载入最新配置，或直接保存当前草稿。"
        noticeFailed = false
      }
    }
  }

  private func applySummaryDraft(_ config: SummaryConfiguration) {
    summaryBaseURL = config.baseURL
    summaryModel = config.model
    summaryReasoning = config.reasoning
  }

  @discardableResult
  private func saveSummaryConfiguration() -> Bool {
    do {
      let trimmedKey = cpa.trimmingCharacters(in: .whitespacesAndNewlines)
      try store.saveSummaryConnection(summaryConfig, key: trimmedKey)
      reloadSummaryFromStore()
      return true
    } catch {
      notice = error.localizedDescription
      noticeFailed = true
      return false
    }
  }

  private func modelMetric(_ label: String, value: Int?) -> some View {
    VStack(alignment: .leading, spacing: 3) {
      Text(label)
        .font(.system(size: 10.5))
        .foregroundStyle(P5.secondary)
      Text(value.map { $0.formatted() } ?? "目录未提供")
        .font(.system(size: 12.5, weight: .black).monospacedDigit())
        .foregroundStyle(P5.ink)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}
