import QundaoCore
import SwiftUI

struct GroupsPage: View {
  @Environment(AppStore.self) var store
  @Environment(\.controlActiveState) private var controlActiveState
  @State private var search = ""
  @State private var selection: Set<String> = []
  @State private var sortOrder = [KeyPathComparator(\ChatGroup.name)]
  @State private var adding = false

  @State private var displayedGroups: [ChatGroup] = []
  @State private var latestDigestDates: [String: Date] = [:]

  private struct GroupsQueryToken: Equatable {
    let groupsRevision: UInt64
    let whitelist: Set<String>
    let search: String
  }

  private struct DigestsToken: Equatable {
    let digestsRevision: UInt64
    let accountID: String
  }

  var body: some View {
    let queryToken = GroupsQueryToken(
      groupsRevision: store.groupsRevision,
      whitelist: store.preferences.selectedGroups,
      search: search
    )
    let digestsToken = DigestsToken(
      digestsRevision: store.digestsRevision,
      accountID: store.preferences.accountID
    )

    VStack(spacing: 0) {
      P5PageHeader(title: "监听群聊", subtitle: "只处理白名单内的群，重要的事不漏看。") {
        Button("添加群聊", systemImage: "plus") { adding = true }
          .buttonStyle(P5ButtonStyle(kind: .primary))
      }
      HStack(spacing: 12) {
        SearchBox(placeholder: "搜索白名单", text: $search).frame(maxWidth: 350)
        Spacer()
        Button("移出白名单", systemImage: "minus") {
          store.setWhitelist(store.preferences.selectedGroups.subtracting(selection))
          selection = []
        }.disabled(selection.isEmpty)
        Button { Task { await store.connect() } } label: { Image(systemName: "arrow.clockwise") }
          .disabled(store.busy).help("刷新群列表")
      }.padding(.horizontal, 20).padding(.vertical, 14)
      Divider()
      Table(displayedGroups, selection: $selection, sortOrder: $sortOrder) {
        TableColumn("群聊", value: \.name) { group in
          HStack(spacing: 10) {
            GroupAvatar(name: group.name, size: 27, selected: selected(group))
            Text(group.name).lineLimit(1).help(group.name)
              .foregroundStyle(selected(group) ? .white : P5.ink)
          }.padding(.vertical, 5)
        }.width(min: 220, ideal: 360)
        TableColumn("微信未读", value: \.unread) { group in
          Text(group.unread.formatted()).monospacedDigit()
            .foregroundStyle(selected(group) ? .white : P5.secondary)
        }.width(80)
        TableColumn("即时识别") { group in
          Label("已开启", systemImage: "checkmark.circle.fill").font(.caption)
            .foregroundStyle(selected(group) ? .white : P5.memoGreen)
        }.width(85)
        TableColumn("最近摘要") { group in
          if let date = latestDigestDates[group.id] {
            Text(date, format: .dateTime.month().day().hour().minute()).font(.caption)
              .foregroundStyle(selected(group) ? .white : P5.secondary)
          } else {
            Text("暂无").font(.caption).foregroundStyle(selected(group) ? .white : P5.grey)
          }
        }.width(min: 100, ideal: 130)
      }
      .scrollContentBackground(.hidden)
      .background(.white)
      .overlay {
        if displayedGroups.isEmpty {
          P5EmptyState(
            title: search.isEmpty ? "添加你想关注的群" : "没有匹配的群聊",
            message: search.isEmpty ? "白名单默认不全选。打开群列表，按需勾选添加。" : "这里只搜索已加入白名单的群。",
            systemImage: "person.2.badge.plus"
          ) {
            if search.isEmpty {
              Button("添加群聊") { adding = true }.buttonStyle(P5ButtonStyle())
            }
          }
        }
      }
      Divider()
      HStack {
        Text("白名单 \(store.preferences.selectedGroups.count) 个群")
        if !selection.isEmpty { Text("· 已选 \(selection.count) 个") }
        Spacer()
        Text("支持 ⌘ / ⇧ 多选")
      }.font(.caption2).foregroundStyle(.secondary).padding(14)
    }
    .sheet(isPresented: $adding) { AddGroupsSheet().environment(store) }
    .onAppear {
      rebuildGroups(token: queryToken)
      rebuildLatestDigests()
    }
    .onChange(of: queryToken) { _, newToken in
      rebuildGroups(token: newToken)
    }
    .onChange(of: sortOrder) { _, newOrder in
      displayedGroups.sort(using: newOrder)
    }
    .onChange(of: digestsToken) { _, _ in
      rebuildLatestDigests()
    }
  }

  private func rebuildGroups(token: GroupsQueryToken) {
    let query = token.search.trimmingCharacters(in: .whitespacesAndNewlines)
    let filtered = store.groups.filter { group in
      token.whitelist.contains(group.id)
        && (query.isEmpty || group.name.localizedCaseInsensitiveContains(query))
    }.sorted(using: sortOrder)
    displayedGroups = filtered
    if !selection.isEmpty {
      let validIDs = Set(filtered.map(\.id))
      selection.formIntersection(validIDs)
    }
  }

  private func rebuildLatestDigests() {
    latestDigestDates = store.digests.reduce(into: [String: Date]()) { map, digest in
      if map[digest.groupID] == nil { map[digest.groupID] = digest.date }
    }
  }

  private func selected(_ group: ChatGroup) -> Bool {
    selection.contains(group.id) && controlActiveState != .inactive
  }
}

private struct AddGroupsSheet: View {
  @Environment(AppStore.self) var store
  @Environment(\.dismiss) private var dismiss
  @State private var search = ""
  @State private var selected: Set<String> = []

  /// 预先排好自然序的可添加群基集；搜索只做线性过滤，勾选 Checkbox 零过滤零排序。
  @State private var sortedCandidates: [ChatGroup] = []
  @State private var results: [ChatGroup] = []

  private struct CandidateToken: Equatable {
    let groupsRevision: UInt64
    let whitelist: Set<String>
  }

  var body: some View {
    let candidateToken = CandidateToken(
      groupsRevision: store.groupsRevision,
      whitelist: store.preferences.selectedGroups
    )

    VStack(alignment: .leading, spacing: 16) {
      HStack {
        VStack(alignment: .leading, spacing: 5) {
          P5Ransom(text: "添加群聊", scale: 1.35)
          Text("直接勾选要监听的群聊，也可搜索筛选。")
            .font(.caption).foregroundStyle(.secondary)
        }
        Spacer()
        Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
      }
      HStack {
        SearchBox(placeholder: "筛选群名称", text: $search)
        Button("全选当前列表") { selected.formUnion(results.map(\.id)) }.disabled(results.isEmpty)
        Button("清空选择") { selected = [] }.disabled(selected.isEmpty)
        Button { Task { await store.connect() } } label: { Image(systemName: "arrow.clockwise") }
          .disabled(store.busy).help("刷新群列表")
      }
      Table(results) {
        TableColumn("选择") { group in
          Toggle("选择 \(group.name)", isOn: Binding(
            get: { selected.contains(group.id) },
            set: { on in if on { selected.insert(group.id) } else { selected.remove(group.id) } }))
            .labelsHidden().toggleStyle(.checkbox)
        }.width(40)
        TableColumn("群聊") { group in Text(group.name).lineLimit(1).help(group.name) }
        TableColumn("未读") { group in Text(group.unread.formatted()).foregroundStyle(.secondary) }.width(60)
      }
      .overlay {
        if results.isEmpty {
          P5EmptyState(
            title: search.isEmpty ? "暂无可添加的群聊" : "没有匹配的群聊",
            message: store.groups.isEmpty ? "请先连接 Alpha 或刷新群列表。" : "已加入白名单的群不会重复显示。",
            systemImage: "magnifyingglass"
          )
        }
      }
      HStack {
        Text("可添加 \(results.count) 个群 · 已选 \(selected.count) 个")
          .font(.caption).foregroundStyle(.secondary)
        Spacer()
        Button("添加已选 \(selected.count) 个群") {
          store.setWhitelist(store.preferences.selectedGroups.union(selected))
          dismiss()
        }.buttonStyle(P5ButtonStyle(kind: .primary)).disabled(selected.isEmpty).keyboardShortcut(.defaultAction)
      }
    }
    .padding(22)
    .frame(width: 680, height: 520)
    .background(P5.mainPaper)
    .foregroundStyle(P5.ink)
    .tint(P5.red)
    .buttonStyle(P5ButtonStyle(compact: true))
    .preferredColorScheme(.light)
    .onAppear {
      rebuildCandidates(whitelist: candidateToken.whitelist)
    }
    .onChange(of: candidateToken) { _, newToken in
      rebuildCandidates(whitelist: newToken.whitelist)
    }
    .onChange(of: search) { _, _ in
      applySearchFilter()
    }
    .onChange(of: store.preferences.accountID) { _, _ in dismiss() }
  }

  private func rebuildCandidates(whitelist: Set<String>) {
    let available = store.groups
      .filter { !whitelist.contains($0.id) }
      .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    sortedCandidates = available
    if !selected.isEmpty {
      let validIDs = Set(available.map(\.id))
      selected.formIntersection(validIDs)
    }
    applySearchFilter()
  }

  private func applySearchFilter() {
    let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
    if query.isEmpty {
      results = sortedCandidates
    } else {
      results = sortedCandidates.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }
  }
}
