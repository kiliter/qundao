import QundaoCore
import SwiftUI

struct DecisionSettings: View {
  @Environment(AppStore.self) var store

  var body: some View {
    P5PaperCard {
      P5SectionTitle("判断方式")
      Picker(
        "即时相关性判断",
        selection: Binding(
          get: { store.preferences.decisionMethod ?? "local" },
          set: { value in store.update { $0.decisionMethod = value } }
        )
      ) {
        Text("本地识别").tag("local")
        Text("Jev 决策模型").tag("jev")
      }
      .pickerStyle(.segmented)
      .labelsHidden()

      Text(
        store.preferences.usesJev
          ? "白名单新消息经 Jev 判断相关性与是否需要回应，命中后才触发摘要模型生成摘要。明确 @我、@所有人 仍由本地立即提示。"
          : "通过称呼、关键词及本地语义筛选触发即时摘要，摘要模型结合上下文补充判断是否需要回应。"
      )
      .font(.caption)
      .foregroundStyle(.secondary)

      if store.preferences.usesJev {
        P5SteppedSliderRow(
          title: "Jev 提醒阈值",
          value: Binding(
            get: { store.preferences.decisionThreshold },
            set: { value in store.update { $0.jevThreshold = value } }
          ),
          range: 0.5...0.95,
          step: 0.05,
          valueWidth: 40,
          formattedValue: { "\(Int(($0 * 100).rounded()))%" }
        )
        Text("较低阈值会保留更多候选。模型概率不代表一定有人找你；网络故障时回退本地筛选并保留重试。")
          .font(.caption)
          .foregroundStyle(.secondary)

        if store.jevKey.isEmpty {
          HStack {
            Label("尚未配置决策服务密钥，当前使用本地识别", systemImage: "info.circle").font(.caption)
            Spacer()
            Button("配置 Jev") { store.page = .connection }.buttonStyle(.borderless)
          }
          .foregroundStyle(.orange)
        }
      }
    }
  }
}

struct JevConnectionCard: View {
  @Environment(AppStore.self) var store
  @Environment(\.pageActive) private var pageActive

  private static let openRouterDocsURL = URL(string: "https://openrouter.ai/docs/guides/community/jev")

  @State private var key = ""
  @State private var baseURL = JevConfiguration.openRouter.baseURL
  @State private var api = JevAPI.decisions
  @State private var model = JevConfiguration.openRouter.model

  @State private var baselineKey = ""
  @State private var baselineConfig = JevConfiguration.openRouter
  @State private var loaded = false

  @State private var testing = false
  @State private var notice = ""
  @State private var noticeFailed = false

  private var config: JevConfiguration {
    JevConfiguration(
      baseURL: baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
      api: api,
      model: model.trimmingCharacters(in: .whitespacesAndNewlines)
    )
  }

  private var isDirty: Bool {
    key != baselineKey
      || baseURL != baselineConfig.baseURL
      || api != baselineConfig.api
      || model != baselineConfig.model
  }

  var body: some View {
    P5PaperCard {
      HStack {
        P5SectionTitle("决策模型 · Jev")
        Spacer()
        Menu("填入预设") {
          Button("OpenRouter") {
            applyDraft(.openRouter)
            notice = "已填入 OpenRouter 预设，点击保存决策配置后生效。"
            noticeFailed = false
          }
          Button("TypeSafe 官方") {
            applyDraft(.typeSafe)
            notice = "已填入 TypeSafe 官方预设，点击保存决策配置后生效。"
            noticeFailed = false
          }
        }.fixedSize()
      }
      Text("支持 OpenRouter、TypeSafe 及兼容代理。摘要内容仍由摘要模型生成。")
        .font(.caption)
        .foregroundStyle(.secondary)
      LabeledContent("Base URL") {
        TextField("https://openrouter.ai/api", text: $baseURL).textFieldStyle(P5TextFieldStyle())
      }
      Picker("接口协议", selection: $api) {
        ForEach(JevAPI.allCases, id: \.self) { Text($0.title).tag($0) }
      }
      LabeledContent("模型") {
        TextField("~typesafe/jev-latest", text: $model).textFieldStyle(P5TextFieldStyle())
      }
      SecureField("决策服务 API Key", text: $key).textFieldStyle(P5TextFieldStyle())
      Text(
        key.isEmpty
          ? "尚未填写决策服务 API Key。"
          : "已载入决策服务 API Key（\(key.count) 字符，保存在 ~/.config/qundao/config.toml）。"
      )
      .font(.caption)
      .foregroundStyle(.secondary)

      P5EndpointPreview(
        endpoint: try? config.endpoint(),
        invalidMessage: "请输入有效地址，并选择对应接口协议。"
      )

      HStack {
        Button("保存决策配置") { saveConnection() }
          .disabled(testing || store.loadingCredentials)

        Button("保存并测试连接") {
          guard saveConnection() else { return }
          let savedConfig = config
          let savedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
          let savedPrompt = store.preferences.jevSystemPrompt
          let session = store.urlSession
          let eventLog = store.log
          testing = true
          notice = "正在用合成消息测试…"
          noticeFailed = false
          Task {
            defer { testing = false }
            do {
              let sample = Message(
                id: "test",
                accountID: "test",
                groupID: "test",
                senderID: "colleague",
                sender: "测试同事",
                text: "@测试用户 请确认本次版本上线时间。",
                timestamp: 1
              )
              _ = try await JevClient(
                key: savedKey,
                configuration: savedConfig,
                systemPrompt: savedPrompt,
                session: session,
                trace: { eventLog.record($0) }
              ).decide(
                messages: [sample],
                context: [],
                names: ["测试用户"],
                keywords: ["版本上线"],
                selfID: "test-user"
              )
              notice = "连接成功。可在关键词与规则中选择 Jev 决策模型。"
              noticeFailed = false
              store.log.write("信息", "Jev 合成消息连接测试通过")
            } catch {
              notice = error.localizedDescription
              noticeFailed = true
            }
          }
        }
        .buttonStyle(P5ButtonStyle(kind: .primary))
        .disabled(
          testing
            || store.loadingCredentials
            || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        )

        if isDirty {
          Button("放弃修改") {
            reloadFromStore()
            notice = "已恢复当前保存的决策服务配置。"
            noticeFailed = false
          }
          .disabled(testing || store.loadingCredentials)
        }

        if testing { ProgressView().controlSize(.small) }
        Spacer()
        if let docsURL = Self.openRouterDocsURL {
          Link("OpenRouter 文档", destination: docsURL).font(.caption)
        }
      }

      P5StatusNotice(text: notice, isError: noticeFailed)

      if store.upstreamHealth.decisionEnabled, let issue = store.upstreamHealth.decision {
        P5UpstreamIssueCallout(
          issue: issue,
          recoveryHint: "当前由本地规则兜底，下次决策成功、重新保存或切回本地模式后自动清除。"
        )
      }

      Text("地址、协议、模型与密钥在保存后一起生效。白名单新消息及必要上下文会发送至已保存的决策服务；密钥保存在 ~/.config/qundao/config.toml。")
        .font(.caption)
        .foregroundStyle(.secondary)
    }
    .onAppear {
      if !loaded {
        reloadFromStore()
      } else {
        synchronizeWithStore()
      }
    }
    .onChange(of: pageActive) { _, active in
      // 页面保留后不会再次 onAppear；重新显示时同步外部变更，保留未保存草稿。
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

  private func reloadFromStore() {
    let latestConfig = store.preferences.jevConfiguration
    key = store.jevKey
    applyDraft(latestConfig)
    baselineKey = key
    baselineConfig = latestConfig
    loaded = true
  }

  private func synchronizeWithStore() {
    guard loaded else {
      reloadFromStore()
      return
    }
    let latestKey = store.jevKey
    let latestConfig = store.preferences.jevConfiguration
    guard latestKey != baselineKey || latestConfig != baselineConfig else { return }
    if !isDirty {
      reloadFromStore()
    } else {
      notice = "外部已保存的决策配置发生变化，当前未保存草稿已保留。可点击「放弃修改」载入最新配置，或直接保存当前草稿。"
      noticeFailed = false
    }
  }

  private func applyDraft(_ config: JevConfiguration) {
    baseURL = config.baseURL
    api = config.api
    model = config.model
  }

  @discardableResult
  private func saveConnection() -> Bool {
    do {
      let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
      try store.saveDecisionConnection(config, key: trimmedKey)
      reloadFromStore()
      notice = "决策配置已保存。"
      noticeFailed = false
      return true
    } catch {
      notice = error.localizedDescription
      noticeFailed = true
      return false
    }
  }
}
