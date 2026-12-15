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

  var body: some View {
    P5SettingsColumns {
      P5EditableTagCard(
        title: "我的称呼",
        description: "姓名、群昵称、同事常用称呼。文字 @ 和点名请求命中后立即提醒，并保留原文。",
        placeholder: "添加称呼",
        values: store.preferences.names,
        onAdd: { value in store.update { $0.names.append(value) } },
        onRemove: { value in store.update { $0.names.removeAll { $0 == value } } }
      )
      P5EditableTagCard(
        title: "关注关键词与职责",
        description: "例如：签字接口、版本上线、客户验收。相关语义先在本机筛选，最终由 AI 核对。",
        placeholder: "添加关键词",
        values: store.preferences.keywords,
        onAdd: { value in store.update { $0.keywords.append(value) } },
        onRemove: { value in store.update { $0.keywords.removeAll { $0 == value } } }
      )
    }
    DecisionSettings()
    P5PaperCard {
      Toggle("明确 @我、@所有人 或点名找我时立即提示", isOn: store.preferenceBinding(\.immediateMentions))
      Toggle("启用本地相关语义筛选", isOn: store.preferenceBinding(\.semanticEnabled))
      Text(
        store.semantic.available
          ? "本机中文语义模型可用。相近含义只作为候选，不直接判定有人找你。"
          : "本机中文语义模型不可用；当前使用称呼和关键词筛选，周期摘要仍由 AI 判断相关性。"
      )
      .font(.caption)
      .foregroundStyle(.secondary)
      Toggle("启用 AI 即时与周期摘要", isOn: store.preferenceBinding(\.aiEnabled))
    }
    P5PaperCard {
      P5SectionTitle("同群合并，避免重复摘要")
      Stepper(
        "同时摘要：\(store.preferences.concurrentSummaries) 个群",
        value: Binding(
          get: { store.preferences.concurrentSummaries },
          set: { value in store.update { $0.summaryConcurrency = value } }
        ),
        in: 1...8
      )
      Stepper(
        "实时缓冲容量：\(store.preferences.bufferCapacity) 条",
        value: Binding(
          get: { store.preferences.bufferCapacity },
          set: { value in store.update { $0.realtimeCapacity = value } }
        ),
        in: 1...500
      )
      Stepper(
        "最长等待：\(store.preferences.bufferInterval, specifier: "%.1f") 秒",
        value: Binding(
          get: { store.preferences.bufferInterval },
          set: { value in store.update { $0.realtimeFlushSeconds = value } }
        ),
        in: 0.5...30,
        step: 0.5
      )
      Text("实时消息达到容量或首条等待到期后批量判断，相关才触发。即时与周期共用任务池，同群串行、即时优先。每次读取该群完整未读，旧未读仍参与摘要；只有成功保存后才记录末条标记。失败保留任务并退避重试。")
        .font(.callout)
        .foregroundStyle(.secondary)
    }
  }
}

struct AppearancePage: View {
  @Environment(AppStore.self) var store

  var body: some View {
    P5SettingsColumns {
      P5PaperCard {
        IslandMiniPreview()
        P5SectionTitle("刘海位置")
        IslandDisplayControls()
        Divider()
        P5SectionTitle("刘海尺寸")
        IslandSizeControls()
        Divider()
        P5SectionTitle("交互")
        Toggle("鼠标悬停展开", isOn: store.preferenceBinding(\.hover))
        Toggle("相关提醒到达时短暂展开", isOn: store.preferenceBinding(\.autoExpand))
        Text("点击顶部状态固定面板，移开自动收起；外接屏使用顶部悬浮岛。")
          .font(.caption)
          .foregroundStyle(.secondary)
        Button("预览刘海") { NotchController.shared?.expand(pin: true) }
      }
      P5PaperCard {
        P5SectionTitle("通知")
        Toggle(
          "允许系统通知",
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
        Toggle("通知隐藏消息正文", isOn: store.preferenceBinding(\.hideNotificationText))
        HStack {
          Text("免打扰 1 小时")
          Spacer()
          Button(store.isQuiet ? "关闭免打扰" : "开启免打扰") { store.toggleQuiet() }
        }
        Text("免打扰期间继续整理摘要，不弹出刘海和系统通知。")
          .font(.caption)
          .foregroundStyle(.secondary)
        Divider().padding(.vertical, 4)
        StartupSettings()
      }
    }
    .toggleStyle(.switch)
    .controlSize(.small)
  }
}

struct ConnectionPage: View {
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

  var body: some View {
    VStack(alignment: .leading, spacing: 22) {
      P5SettingsColumns(minimum: 400) {
        P5PaperCard {
          P5SectionTitle("消息来源 · Alpha")
          LabeledContent("服务地址", value: "http://127.0.0.1:9527")
          SecureField("Alpha 访问令牌", text: $alpha).textFieldStyle(P5TextFieldStyle())
          HStack {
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
            Text(store.status).font(.caption).foregroundStyle(.secondary)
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
          if !store.accounts.isEmpty {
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
          }
        }

        P5PaperCard {
          HStack {
            P5SectionTitle("摘要模型 · OpenAI Responses")
            Spacer()
            Menu("填入预设") {
              Button("OpenAI 官方") {
                applySummaryDraft(.openAI)
                notice = "已填入 OpenAI 官方预设，点击保存摘要配置后生效。"
                noticeFailed = false
              }
            }.fixedSize()
          }
          Text("支持标准 OpenAI Responses API（POST /responses）及兼容代理。平时不对摘要模型做主动探活，仅在真实请求失败时于刘海提示异常。")
            .font(.caption)
            .foregroundStyle(.secondary)
          LabeledContent("Base URL") {
            TextField("https://api.openai.com/v1", text: $summaryBaseURL)
              .textFieldStyle(P5TextFieldStyle())
          }
          P5EndpointPreview(
            endpoint: try? summaryConfig.responsesEndpoint(),
            prefix: "请求地址：POST ",
            invalidMessage: "请输入有效的 http(s) Base URL"
          )
          LabeledContent("模型") {
            TextField("例如 gpt-5.4、gpt-4.1、o4-mini", text: $summaryModel)
              .textFieldStyle(P5TextFieldStyle())
          }
          if !store.models.isEmpty {
            HStack {
              Menu("从已获取列表选择（\(store.models.count)）") {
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
              }.fixedSize()
              Spacer()
            }
          }
          if let m = matchedCatalogModel,
             m.context != nil || m.maxContext != nil || m.outputLimit != nil {
            HStack(spacing: 25) {
              modelMetric("上下文窗口", value: m.context)
              modelMetric("最大上下文", value: m.maxContext)
              modelMetric("输出上限", value: m.outputLimit)
            }.padding(.vertical, 4)
          }
          Picker("推理强度", selection: $summaryReasoning) {
            Text("默认（不传）").tag("")
            ForEach(reasoningOptions, id: \.self) { level in
              Text(level).tag(level)
            }
          }
          SecureField("API Key", text: $cpa).textFieldStyle(P5TextFieldStyle())
          Text(
            cpa.isEmpty
              ? "尚未填写 API Key。"
              : "已载入 API Key（\(cpa.count) 字符，保存在 ~/.config/qundao/config.toml）。"
          )
          .font(.caption)
          .foregroundStyle(.secondary)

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
            .disabled(store.busy || store.loadingCredentials)

            if isSummaryDirty {
              Button("放弃修改") {
                reloadSummaryFromStore()
                notice = "已恢复当前保存的摘要模型配置。"
                noticeFailed = false
              }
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
    VStack(alignment: .leading, spacing: 4) {
      Text(label).font(.caption).foregroundStyle(.secondary)
      Text(value.map { $0.formatted() } ?? "目录未提供").font(.headline.monospacedDigit())
    }
  }
}
