import QundaoCore
import SwiftUI

struct DecisionSettings: View {
  @Environment(AppStore.self) var store

  private static let thresholdPresets: [Double] = [0.60, 0.70, 0.75, 0.85]

  var body: some View {
    let usesJev = store.preferences.usesJev

    P5PaperCard {
      P5SectionTitle("即时相关性判断方式")

      P5SettingsColumns(minimum: 280, spacing: 14) {
        P5ModeChoiceCard(
          symbol: "bolt.shield.fill",
          title: "本地规则与语义识别",
          subtitle: "通过称呼、关键词及本机中文语义模型即时筛选候选，再由摘要模型结合完整未读核对是否需要回应。",
          statusBadge: ("零延迟 · 本地", P5.ink),
          selected: !usesJev
        ) {
          store.update { $0.decisionMethod = "local" }
        }

        P5ModeChoiceCard(
          symbol: "brain.head.profile",
          title: "Jev 决策模型判断",
          subtitle: "白名单新消息先经 Jev 评估相关性与回应概率，达标才触发摘要生成；明确 @我 / @所有人 仍本地秒级提示。",
          statusBadge: store.jevKey.isEmpty
            ? ("待配密钥", P5.warn)
            : ("已配密钥", P5.okStrong),
          selected: usesJev
        ) {
          store.update { $0.decisionMethod = "jev" }
        }
      }

      if usesJev {
        P5SettingsGroup {
          VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
              Text("Jev 提醒触发阈值")
                .font(.system(size: 12.5, weight: .bold))
                .foregroundStyle(P5.ink)

              Text("\(Int((store.preferences.decisionThreshold * 100).rounded()))%")
                .font(P5.numeral(16))
                .foregroundStyle(P5.red)

              Spacer()

              HStack(spacing: 5) {
                ForEach(Self.thresholdPresets, id: \.self) { preset in
                  P5QuickPillButton(
                    title: "\(Int((preset * 100).rounded()))%",
                    selected: abs(store.preferences.decisionThreshold - preset) < 0.01
                  ) {
                    store.update { $0.jevThreshold = preset }
                  }
                }
              }
            }

            P5SteppedSliderRow(
              title: "精细调节",
              value: Binding(
                get: { store.preferences.decisionThreshold },
                set: { value in store.update { $0.jevThreshold = value } }
              ),
              range: 0.5...0.95,
              step: 0.05,
              labelWidth: 56,
              valueWidth: 44,
              formattedValue: { "\(Int(($0 * 100).rounded()))%" }
            )
            .font(.system(size: 11.5, weight: .semibold))

            Text("较低阈值会保留更多候选；模型概率不代表一定有人找你。网络异常时自动回退本地筛选并保留重试。")
              .font(.system(size: 11))
              .foregroundStyle(P5.secondary)

            if store.jevKey.isEmpty {
              HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                  .foregroundStyle(Color.orange)
                Text("尚未配置决策服务密钥，当前暂由本地规则兜底。")
                  .font(.system(size: 11.5, weight: .semibold))
                  .foregroundStyle(Color.orange)
                Spacer()
                Button("前往配置 Jev 密钥 →") {
                  store.page = .connection
                }
                .buttonStyle(P5ButtonStyle(compact: true))
              }
              .padding(9)
              .background(Color.orange.opacity(0.08))
              .overlay(Rectangle().stroke(Color.orange.opacity(0.35), lineWidth: 1))
            }
          }
          .padding(.horizontal, 14)
          .padding(.vertical, 11)
        }
      }
    }
  }
}

struct JevConnectionCard: View {
  private struct ProtocolChoice: Identifiable, Equatable {
    let api: JevAPI
    var id: String { api.rawValue }
    var title: String { api.title }
  }

  @Environment(AppStore.self) var store
  @Environment(\.pageActive) private var pageActive

  private static let openRouterDocsURL = URL(string: "https://openrouter.ai/docs/guides/community/jev")
  private static let protocolChoices = JevAPI.allCases.map { ProtocolChoice(api: $0) }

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
        Menu {
          Button("OpenRouter 预设") {
            applyDraft(.openRouter)
            notice = "已填入 OpenRouter 预设，点击保存决策配置后生效。"
            noticeFailed = false
          }
          Button("TypeSafe 官方预设") {
            applyDraft(.typeSafe)
            notice = "已填入 TypeSafe 官方预设，点击保存决策配置后生效。"
            noticeFailed = false
          }
        } label: {
          Label("填入预设", systemImage: "wand.and.stars")
            .font(.system(size: 11, weight: .bold))
        }
        .fixedSize()
      }

      Text("支持 OpenRouter、TypeSafe 及兼容代理，用于低延迟判断白名单新消息是否与你相关。摘要正文仍由上方摘要模型生成。")
        .font(.system(size: 11.5))
        .foregroundStyle(P5.secondary)

      P5SettingsColumns(minimum: 280, spacing: 14) {
        P5LabeledTextField(
          label: "Base URL",
          placeholder: "https://openrouter.ai/api",
          text: $baseURL,
          monospaced: true,
          leadingSymbol: "network"
        )

        P5LabeledTextField(
          label: "模型名称",
          placeholder: "~typesafe/jev-latest",
          text: $model,
          monospaced: true,
          leadingSymbol: "sparkles"
        )
      }

      VStack(alignment: .leading, spacing: 6) {
        HStack(alignment: .firstTextBaseline) {
          Text("接口协议")
            .font(.system(size: 12, weight: .bold))
            .foregroundStyle(P5.ink)
          Spacer()
          P5EndpointPreview(
            endpoint: try? config.endpoint(),
            invalidMessage: "请输入有效地址，并选择对应接口协议。"
          )
        }

        P5SegmentedOptionRow(
          options: Self.protocolChoices,
          selected: ProtocolChoice(api: api),
          title: \.title,
          onSelect: { api = $0.api }
        )
      }

      VStack(alignment: .leading, spacing: 5) {
        Text("决策服务 API Key")
          .font(.system(size: 12, weight: .bold))
          .foregroundStyle(P5.ink)
        P5SecretField(
          placeholder: "粘贴或输入决策服务 API Key",
          text: $key,
          storageHint: "已载入决策服务 API Key（保存在 ~/.config/qundao/config.toml）"
        )
      }

      HStack(spacing: 10) {
        Button("保存决策配置") { saveConnection() }
          .buttonStyle(P5ButtonStyle(kind: .secondary))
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
          .buttonStyle(P5ButtonStyle(kind: .quiet, compact: true))
          .disabled(testing || store.loadingCredentials)
        }

        if testing { ProgressView().controlSize(.small) }
        Spacer()
        if let docsURL = Self.openRouterDocsURL {
          Link("OpenRouter 文档 ↗", destination: docsURL)
            .font(.system(size: 11.5, weight: .semibold))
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
        .font(.system(size: 11))
        .foregroundStyle(P5.secondary)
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
