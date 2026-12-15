import AppKit
import QundaoCore
import SwiftUI

/// 原生 AppKit 窗口拖拽区：在 borderless / nonactivatingPanel 上稳定响应拖动与双击，复用统一的屏幕防越界保护。
private struct NativeWindowDragView: NSViewRepresentable {
  var onDoubleClick: (() -> Void)? = nil

  func makeNSView(context: Context) -> DragSurfaceNSView {
    let view = DragSurfaceNSView()
    view.onDoubleClick = onDoubleClick
    return view
  }

  func updateNSView(_ nsView: DragSurfaceNSView, context: Context) {
    nsView.onDoubleClick = onDoubleClick
  }

  final class DragSurfaceNSView: NSView {
    var onDoubleClick: (() -> Void)?
    private var dragTracker = MirrorWindowDragTracker()

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
      if event.clickCount == 2, let onDoubleClick {
        dragTracker.reset()
        onDoubleClick()
        return
      }
      dragTracker.begin(in: window)
    }

    override func mouseDragged(with event: NSEvent) {
      dragTracker.drag(in: window)
    }

    override func mouseUp(with event: NSEvent) {
      dragTracker.reset()
    }
  }
}

/// 原生 AppKit 右下角缩放抓手：支持非激活面板一次按下即拖拽缩放。
private struct NativeWindowResizeView: NSViewRepresentable {
  let onResizeChanged: (Bool) -> Void
  let onResizeEnded: () -> Void

  func makeNSView(context: Context) -> ResizeGripNSView {
    let view = ResizeGripNSView()
    view.onResizeChanged = onResizeChanged
    view.onResizeEnded = onResizeEnded
    return view
  }

  func updateNSView(_ nsView: ResizeGripNSView, context: Context) {
    nsView.onResizeChanged = onResizeChanged
    nsView.onResizeEnded = onResizeEnded
  }

  final class ResizeGripNSView: NSView {
    var onResizeChanged: ((Bool) -> Void)?
    var onResizeEnded: (() -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
      super.resetCursorRects()
      addCursorRect(bounds, cursor: .crosshair)
    }

    override func mouseDown(with event: NSEvent) {
      onResizeChanged?(true)
    }

    override func mouseDragged(with event: NSEvent) {
      onResizeChanged?(false)
    }

    override func mouseUp(with event: NSEvent) {
      onResizeEnded?()
    }
  }
}

// MARK: - 悬浮投屏小窗视图（精致毛玻璃 HUD + P5 细节强调 + 宽窄自适应）

struct MirrorFloatingWindowView: View {
  @Bindable var session: WindowMirrorSession
  let manager: WindowMirrorManager
  let onHoverChanged: (Bool) -> Void
  let onOpacityChanged: () -> Void
  let onResizeChanged: (Bool) -> Void
  let onResizeEnded: () -> Void
  let onSyncPanel: (Bool) -> Void
  let onCycleSizePreset: () -> Void

  @State private var flashing = false
  @State private var flashTask: Task<Void, Never>?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private let cornerRadius: CGFloat = 12
  private var hovering: Bool { session.isHovering }

  var body: some View {
    ZStack {
      // 底层视频画面由 AppKit 容器中的 MirrorSurfaceNSView 渲染；此层仅绘制连接态、遮罩与毛玻璃 HUD。
      Color.clear
        .overlay {
          if !session.hasReceivedFrame && session.anomaly == nil {
            connectingOverlay
          }
        }

      // 异常或暂停状态遮罩层
      if let anomaly = session.anomaly {
        anomalyOverlay(anomaly)
      } else if session.paused {
        pausedBadgeOverlay
      }

      // 置顶锁定时的顶部精致 P5 绯红光刃（平时极克制，悬停淡出让位给顶栏）
      if session.pinned && !hovering && session.anomaly == nil {
        VStack {
          Capsule()
            .fill(P5.red.opacity(0.92))
            .frame(width: 30, height: 2.5)
            .padding(.top, 3)
          Spacer()
        }
        .allowsHitTesting(false)
      }

      // 悬停双层毛玻璃 HUD（顶栏 + 自适应底部控制胶囊）
      VStack(spacing: 0) {
        topHUD
        Spacer(minLength: 0)
        bottomHUD
      }
      .opacity(hovering || session.anomaly != nil ? 1 : 0)
      .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: hovering)

      // 右下角贴合圆角的弧形缩放抓手
      VStack {
        Spacer()
        HStack {
          Spacer()
          resizeGrip
        }
      }
    }
    .background(Color.clear)
    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        .strokeBorder(borderColor, lineWidth: flashing ? 2.5 : 1)
    }
    .overlay {
      if !flashing {
        RoundedRectangle(cornerRadius: cornerRadius - 0.5, style: .continuous)
          .strokeBorder(
            LinearGradient(
              colors: [Color.white.opacity(hovering ? 0.22 : 0.12), Color.white.opacity(0.03)],
              startPoint: .top,
              endPoint: .bottom
            ),
            lineWidth: 0.5
          )
          .padding(0.5)
          .allowsHitTesting(false)
      }
    }
    .onChange(of: session.flashToken) { _, _ in
      flashTask?.cancel()
      flashing = true
      flashTask = Task { @MainActor in
        try? await Task.sleep(nanoseconds: 850_000_000)
        guard !Task.isCancelled else { return }
        flashing = false
      }
    }
    .onDisappear {
      flashTask?.cancel()
      flashTask = nil
    }
  }

  private var borderColor: Color {
    if flashing { return P5.red }
    if session.anomaly != nil { return P5.warn.opacity(0.75) }
    if hovering { return session.pinned ? P5.red.opacity(0.78) : Color.white.opacity(0.32) }
    return session.pinned ? P5.red.opacity(0.42) : Color.white.opacity(0.16)
  }

  private var connectingOverlay: some View {
    VStack(spacing: 10) {
      if let icon = session.appIcon {
        Image(nsImage: icon)
          .resizable()
          .interpolation(.high)
          .frame(width: 34, height: 34)
          .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
          .opacity(0.9)
      }
      HStack(spacing: 6) {
        ProgressView()
          .controlSize(.small)
          .tint(.white)
        Text("正在连接 \(session.target.appName)…")
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(Color(white: 0.78))
      }
    }
    .allowsHitTesting(false)
  }

  private var topHUD: some View {
    HStack(spacing: 6) {
      ZStack(alignment: .leading) {
        NativeWindowDragView {
          manager.activateApplication(pid: session.target.appPID)
        }
        HStack(spacing: 6) {
          ZStack {
            if session.anomaly == nil && !session.paused {
              Circle()
                .fill(P5.red.opacity(0.35))
                .frame(width: 11, height: 11)
            }
            Circle()
              .fill(session.anomaly != nil ? P5.warn : (session.paused ? Color(white: 0.55) : P5.red))
              .frame(width: 6.5, height: 6.5)
          }

          if let icon = session.appIcon {
            Image(nsImage: icon)
              .resizable()
              .interpolation(.high)
              .frame(width: 16, height: 16)
              .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
              .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                  .stroke(Color.white.opacity(0.18), lineWidth: 0.5)
              )
          }

          HStack(spacing: 4) {
            Text(session.target.appName)
              .font(.system(size: 11, weight: .bold))
              .foregroundStyle(.white)
              .fixedSize()
            if session.target.displayTitle != session.target.appName {
              Text("·")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Color.white.opacity(0.42))
              Text(session.target.displayTitle)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.76))
                .lineLimit(1)
                .truncationMode(.tail)
            }
          }

          Spacer(minLength: 4)
        }
        .allowsHitTesting(false)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)

      HStack(spacing: 3) {
        MirrorHUDIconButton(
          systemName: session.pinned ? "pin.fill" : "pin",
          help: session.pinned ? "始终置顶（已开启，点击取消）" : "点击开启始终置顶",
          accent: session.pinned ? P5.red : nil
        ) {
          session.pinned.toggle()
          onSyncPanel(false)
        }

        MirrorHUDIconButton(
          systemName: session.allSpaces ? "square.stack.3d.up.fill" : "square.stack.3d.up",
          help: session.allSpaces ? "跨桌面空间跟随（已开启）" : "仅留在当前桌面空间（点击开启跨屏跟随）",
          accent: session.allSpaces ? Color(red: 0.11, green: 0.56, blue: 0.72) : nil
        ) {
          session.allSpaces.toggle()
          onSyncPanel(false)
        }

        MirrorHUDIconButton(
          systemName: "arrow.triangle.2.circlepath",
          help: "原地切换投屏窗口"
        ) {
          manager.openPicker(swapSessionID: session.id)
        }

        MirrorHUDIconButton(
          systemName: "arrow.up.forward.app",
          help: "切回原 App 窗口（双击画面也可跳转）"
        ) {
          manager.activateApplication(pid: session.target.appPID)
        }

        MirrorHUDIconButton(
          systemName: "xmark",
          help: "关闭此投屏小窗",
          hoverRed: true
        ) {
          manager.closeSession(session.id)
        }
      }
    }
    .padding(.horizontal, 10)
    .frame(height: 36)
    .background(
      LinearGradient(
        colors: [Color.black.opacity(0.86), Color.black.opacity(0.56), Color.clear],
        startPoint: .top,
        endPoint: .bottom
      )
    )
  }

  private var bottomHUD: some View {
    ViewThatFits(in: .horizontal) {
      bottomPill(compact: false)
      bottomPill(compact: true)
    }
    .padding(.horizontal, 12)
    .padding(.bottom, 10)
  }

  private func bottomPill(compact: Bool) -> some View {
    HStack(spacing: compact ? 5 : 7) {
      MirrorHUDIconButton(
        systemName: session.paused ? "play.fill" : "pause.fill",
        help: session.paused ? "恢复实时画面采集" : "暂停采集并定格当前画面",
        accent: session.paused ? P5.red : nil
      ) {
        togglePause()
      }

      hudDivider

      // 独立子视图订阅 session.opacity，拖动滑块时避免触发整个 MirrorFloatingWindowView 120Hz 全树重绘。
      MirrorOpacityControl(session: session, compact: compact, onOpacityChanged: onOpacityChanged)

      hudDivider

      MirrorHUDIconButton(
        systemName: session.lockAspect ? "lock.fill" : "lock.open",
        help: session.lockAspect ? "已锁定原窗口比例（点击切换自由拉伸）" : "自由拉伸比例（点击锁定原窗口比例）",
        accent: session.lockAspect ? P5.red : nil
      ) {
        session.lockAspect.toggle()
        onSyncPanel(session.lockAspect)
      }

      MirrorHUDIconButton(
        systemName: "arrow.up.left.and.arrow.down.right",
        help: "快速切换小窗尺寸档位（小 / 中 / 大）"
      ) {
        onCycleSizePreset()
      }
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 5)
    .background {
      Capsule(style: .continuous)
        .fill(.ultraThinMaterial)
        .overlay(Capsule(style: .continuous).fill(Color.black.opacity(0.56)))
    }
    .overlay {
      Capsule(style: .continuous)
        .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.8)
    }
  }

  private var hudDivider: some View {
    Rectangle()
      .fill(Color.white.opacity(0.15))
      .frame(width: 1, height: 12)
  }

  private func togglePause() {
    let nextPaused = !session.paused
    Task {
      await session.setPaused(nextPaused) {
        await manager.restartSessionCapture(session)
      }
    }
  }

  private var resizeGrip: some View {
    ZStack(alignment: .bottomTrailing) {
      NativeWindowResizeView(
        onResizeChanged: onResizeChanged,
        onResizeEnded: onResizeEnded
      )
      .frame(width: 22, height: 22)

      // 贴合 12pt 连续圆角的弧形缩放指示线
      Path { p in
        p.addArc(
          center: CGPoint(x: 9, y: 9),
          radius: 8,
          startAngle: .degrees(10),
          endAngle: .degrees(80),
          clockwise: false
        )
      }
      .stroke(
        hovering ? P5.red : Color.white.opacity(0.24),
        style: StrokeStyle(lineWidth: 2, lineCap: .round)
      )
      .frame(width: 22, height: 22)
      .allowsHitTesting(false)
    }
    .help("拖拽右下角调整小窗大小")
  }

  private var pausedBadgeOverlay: some View {
    VStack {
      Button {
        togglePause()
      } label: {
        HStack(spacing: 5) {
          Image(systemName: "pause.fill")
            .font(.system(size: 8.5, weight: .black))
            .foregroundStyle(P5.red)
          Text("画面已定格 · 点击恢复")
            .font(.system(size: 10.5, weight: .bold))
            .foregroundStyle(.white)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 5)
        .background {
          Capsule(style: .continuous)
            .fill(.ultraThinMaterial)
            .overlay(Capsule(style: .continuous).fill(Color.black.opacity(0.65)))
        }
        .overlay(Capsule(style: .continuous).strokeBorder(Color.white.opacity(0.22), lineWidth: 0.8))
      }
      .buttonStyle(.plain)
      .padding(.top, 42)
      Spacer()
    }
  }

  private func anomalyOverlay(_ anomaly: MirrorAnomaly) -> some View {
    VStack(spacing: 9) {
      if let icon = session.appIcon {
        Image(nsImage: icon)
          .resizable()
          .interpolation(.high)
          .frame(width: 30, height: 30)
          .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
          .opacity(0.85)
      }

      Text(anomaly.badgeTitle)
        .font(P5.heavy(10.5))
        .foregroundStyle(anomaly == .minimized ? Color.black : .white)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(anomaly == .minimized ? P5.warn : P5.red, in: P5Slant(slant: 0.08))

      Text(anomaly.detailMessage)
        .font(.system(size: 11))
        .foregroundStyle(Color(white: 0.86))
        .multilineTextAlignment(.center)
        .lineSpacing(2.5)
        .frame(maxWidth: 248)

      HStack(spacing: 7) {
        switch anomaly {
        case .minimized:
          MirrorSlantActionButton(title: "还原原窗口", kind: .warning) {
            manager.restoreMinimizedAndResume(session)
          }
          MirrorSlantActionButton(title: "换其他窗口", kind: .light) {
            manager.openPicker(swapSessionID: session.id)
          }
        case .closed:
          MirrorSlantActionButton(title: "重新选择窗口", kind: .accent) {
            manager.openPicker(swapSessionID: session.id)
          }
          MirrorSlantActionButton(title: "关闭小窗", kind: .light) {
            manager.closeSession(session.id)
          }
        case .captureFailed:
          MirrorSlantActionButton(title: "重试连接", kind: .accent) {
            Task { await manager.restartSessionCapture(session) }
          }
          MirrorSlantActionButton(title: "换源", kind: .light) {
            manager.openPicker(swapSessionID: session.id)
          }
        }
      }
    }
    .padding(18)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(.ultraThinMaterial)
    .background(Color.black.opacity(0.68))
  }
}

/// 隔离透明度滑块对 `session.opacity` 的高频订阅，使拖拽滑块时仅重绘该局部控件。
private struct MirrorOpacityControl: View {
  @Bindable var session: WindowMirrorSession
  let compact: Bool
  let onOpacityChanged: () -> Void

  var body: some View {
    if compact {
      MirrorHUDTextButton(
        title: "\(Int((session.opacity * 100).rounded()))%",
        help: "点击循环切换小窗透明度（100% / 85% / 65% / 45%）"
      ) {
        cycleOpacityPreset()
      }
    } else {
      HStack(spacing: 5) {
        Image(systemName: "circle.lefthalf.filled")
          .font(.system(size: 10, weight: .semibold))
          .foregroundStyle(Color.white.opacity(0.72))
        Slider(
          value: Binding(
            get: { session.opacity },
            set: { newValue in
              session.opacity = newValue
              onOpacityChanged()
            }
          ),
          in: 0.3...1.0
        )
        .controlSize(.mini)
        .tint(P5.red)
        .frame(width: 64)
        Text("\(Int((session.opacity * 100).rounded()))%")
          .font(.system(size: 9.5, weight: .bold, design: .monospaced))
          .foregroundStyle(.white.opacity(0.92))
          .frame(width: 30, alignment: .trailing)
      }
    }
  }

  private func cycleOpacityPreset() {
    let presets: [Double] = [1.0, 0.85, 0.65, 0.45]
    if let next = presets.first(where: { $0 < session.opacity - 0.05 }) {
      session.opacity = next
    } else {
      session.opacity = presets[0]
    }
    onOpacityChanged()
  }
}

// MARK: - 共享毛玻璃 HUD 与 P5 斜切按钮原语

private struct MirrorHUDCapsuleButton<Label: View>: View {
  let help: String
  var accent: Color? = nil
  var hoverRed = false
  let action: () -> Void
  @ViewBuilder let label: (Bool) -> Label
  @State private var hovering = false

  var body: some View {
    Button(action: action) {
      label(hovering)
        .frame(height: 22)
        .background(bg, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
          RoundedRectangle(cornerRadius: 6, style: .continuous)
            .strokeBorder(border, lineWidth: 0.7)
        )
    }
    .buttonStyle(.plain)
    .onHover { hovering = $0 }
    .help(help)
  }

  private var bg: Color {
    if hovering { return hoverRed ? P5.red : .white }
    return accent ?? Color.white.opacity(0.11)
  }

  private var border: Color {
    if hovering { return hoverRed ? P5.red : .white }
    return accent != nil ? Color.white.opacity(0.24) : Color.white.opacity(0.12)
  }
}

private struct MirrorHUDIconButton: View {
  let systemName: String
  let help: String
  var accent: Color? = nil
  var hoverRed = false
  let action: () -> Void

  var body: some View {
    MirrorHUDCapsuleButton(help: help, accent: accent, hoverRed: hoverRed, action: action) { hovering in
      Image(systemName: systemName)
        .font(.system(size: 10, weight: .semibold))
        .foregroundStyle(hovering ? (hoverRed ? .white : .black) : .white.opacity(accent == nil ? 0.9 : 1))
        .frame(width: 24)
    }
  }
}

private struct MirrorHUDTextButton: View {
  let title: String
  let help: String
  var accent: Color? = nil
  let action: () -> Void

  var body: some View {
    MirrorHUDCapsuleButton(help: help, accent: accent, action: action) { hovering in
      Text(title)
        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
        .lineLimit(1)
        .foregroundStyle(hovering ? Color.black : .white)
        .padding(.horizontal, 7)
    }
    .fixedSize()
  }
}

/// 统一的暗色面板 P5 斜切动作按钮（覆盖异常遮罩、选窗头部与刘海投屏快捷条）。
private struct MirrorSlantActionButton: View {
  enum Kind {
    case darkHeader
    case subtleStrip
    case dangerStrip
    case accent
    case warning
    case light
  }

  let title: String
  var kind: Kind = .darkHeader
  var fontSize: CGFloat = 10.5
  var horizontalPadding: CGFloat = 11
  var verticalPadding: CGFloat = 6
  var fixedHeight: CGFloat? = nil
  var slant: CGFloat = 0.08
  var disabled = false
  let action: () -> Void

  @State private var hovering = false

  var body: some View {
    let activeHover = hovering && !disabled
    Button(action: action) {
      Text(title)
        .font(P5.heavy(fontSize))
        .foregroundStyle(foreground(hover: activeHover))
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, fixedHeight == nil ? verticalPadding : 0)
        .frame(height: fixedHeight)
        .background(background(hover: activeHover), in: P5Slant(slant: slant))
    }
    .buttonStyle(.plain)
    .fixedSize()
    .disabled(disabled)
    .opacity(disabled ? 0.5 : 1)
    .onHover { hovering = $0 }
  }

  private func foreground(hover: Bool) -> Color {
    switch kind {
    case .darkHeader:
      return hover ? .black : .white
    case .subtleStrip:
      return hover ? .black : Color(white: 0.86)
    case .dangerStrip:
      return hover ? .white : Color(white: 0.86)
    case .accent:
      return .white
    case .warning, .light:
      return .black
    }
  }

  private func background(hover: Bool) -> Color {
    switch kind {
    case .darkHeader:
      return hover ? .white : .black
    case .subtleStrip:
      return hover ? .white : Color.white.opacity(0.1)
    case .dangerStrip:
      return hover ? P5.red : Color.white.opacity(0.1)
    case .accent:
      return P5.red.opacity(hover ? 0.88 : 1)
    case .warning:
      return P5.warn.opacity(hover ? 0.88 : 1)
    case .light:
      return Color.white.opacity(hover ? 0.88 : 1)
    }
  }
}

// MARK: - 点击刘海「+」弹出的「选择投屏 App / 窗口」浮层视图

struct WindowMirrorPickerView: View {
  @Bindable var manager: WindowMirrorManager
  @State private var searchText = ""
  @State private var filterMode: MirrorFilterMode = .all

  private var swapSession: WindowMirrorSession? {
    guard let id = manager.swapTargetSessionID else { return nil }
    return manager.sessions.first(where: { $0.id == id })
  }

  private func computeFilteredGroups(activeIDs: Set<UInt32>) -> [MirrorAppGroup] {
    let filtered = MirrorWindowCatalog.filter(
      manager.candidates,
      query: searchText,
      mode: filterMode,
      activeWindowIDs: activeIDs
    )
    return MirrorWindowCatalog.groupByApp(filtered)
  }

  var body: some View {
    let currentSwapSession = swapSession
    VStack(spacing: 0) {
      headerBar(swapSession: currentSwapSession)

      if let currentSwapSession {
        swapBanner(for: currentSwapSession)
      }

      if !manager.hasPermission {
        permissionGuideSection
      } else {
        toolbarSection
        windowListSection(isSwapMode: currentSwapSession != nil)
        defaultsFooter
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color(red: 0.063, green: 0.063, blue: 0.078))
    .overlay(Rectangle().stroke(Color.white.opacity(0.16), lineWidth: 1.5))
    .background(
      Rectangle()
        .fill(P5.red)
        .offset(x: 6, y: 6)
    )
    .padding(.trailing, 6)
    .padding(.bottom, 6)
  }

  private func headerBar(swapSession: WindowMirrorSession?) -> some View {
    HStack(spacing: 10) {
      // 仅在左侧标题区放置原生拖拽视图，与右侧按钮完全并列不重叠，避免遮挡任何按钮点击。
      ZStack(alignment: .leading) {
        NativeWindowDragView()
        VStack(alignment: .leading, spacing: 3) {
          HStack(spacing: 8) {
            Text(swapSession == nil ? "NEW CAST" : "SWAP SOURCE")
              .font(P5.heavy(10))
              .kerning(0.8)
              .foregroundStyle(.white)
              .padding(.horizontal, 8)
              .padding(.vertical, 4)
              .background(P5.red, in: P5Slant(slant: 0.09))

            Text(swapSession == nil ? "选择要投屏的 App / 窗口" : "切换当前小窗的投屏目标")
              .font(P5.heavy(15))
              .foregroundStyle(.white)
          }
          Text("仅显示实时画面 · 双击小窗可快速跳回原 App · 拖动标题栏可移动本窗")
            .font(.system(size: 11))
            .foregroundStyle(Color(white: 0.64))
        }
        .allowsHitTesting(false)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .frame(height: 40)

      HStack(spacing: 6) {
        MirrorSlantActionButton(
          title: manager.isLoadingWindows ? "扫描中…" : "↻ 刷新",
          kind: .darkHeader,
          fontSize: 11,
          horizontalPadding: 10,
          fixedHeight: 26,
          slant: 0.09,
          disabled: manager.isLoadingWindows
        ) {
          Task { await manager.refreshWindows() }
        }
        MirrorSlantActionButton(
          title: "✕",
          kind: .darkHeader,
          fontSize: 11,
          horizontalPadding: 10,
          fixedHeight: 26,
          slant: 0.09
        ) {
          manager.closePicker()
        }
      }
    }
    .padding(.horizontal, 18)
    .padding(.vertical, 13)
    .background {
      ZStack(alignment: .topTrailing) {
        Color(red: 0.04, green: 0.04, blue: 0.05)
        P5Slant(slant: 0.22)
          .fill(P5.red.opacity(0.92))
          .frame(width: 196, height: 76)
          .offset(x: 24, y: -4)
          .allowsHitTesting(false)
      }
    }
    .clipped()
    .overlay(alignment: .bottom) {
      Rectangle().fill(Color.white.opacity(0.1)).frame(height: 1)
    }
  }

  private func swapBanner(for session: WindowMirrorSession) -> some View {
    HStack(spacing: 8) {
      Text("正在为小窗「\(session.target.appName) · \(session.target.displayTitle)」更换画面源，点击下方任意窗口即原地切换")
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(Color(red: 1, green: 0.86, blue: 0.88))
        .lineLimit(1)
        .truncationMode(.tail)
      Spacer()
      Button("改为新建小窗") {
        manager.swapTargetSessionID = nil
      }
      .buttonStyle(.plain)
      .font(P5.heavy(10))
      .foregroundStyle(.white)
      .padding(.horizontal, 8)
      .padding(.vertical, 4)
      .background(Color.black.opacity(0.6), in: P5Slant(slant: 0.08))
    }
    .padding(.horizontal, 18)
    .padding(.vertical, 7)
    .background(P5.red.opacity(0.22))
    .overlay(alignment: .bottom) {
      Rectangle().fill(P5.red.opacity(0.45)).frame(height: 1)
    }
  }

  private var permissionGuideSection: some View {
    VStack(spacing: 0) {
      VStack(alignment: .leading, spacing: 0) {
        P5HazardStripe(stripeWidth: 7, gapWidth: 7, background: Color(white: 0.07))
          .frame(height: 6)
        VStack(alignment: .leading, spacing: 11) {
          HStack(spacing: 8) {
            Text("需要系统权限")
              .font(P5.heavy(10))
              .foregroundStyle(.black)
              .padding(.horizontal, 7)
              .padding(.vertical, 3)
              .background(P5.warn, in: P5Slant(slant: 0.08))
            Text("尚未授予「录屏与系统录音」权限")
              .font(P5.heavy(14))
              .foregroundStyle(.white)
          }

          Text("群岛通过 macOS 原生 ScreenCaptureKit 枚举运行中的 App 窗口并实时投屏到悬浮小窗。只采集所选窗口画面用于本地显示，不录制音频、不保存录像、不上传任何数据。")
            .font(.system(size: 12))
            .foregroundStyle(Color(white: 0.8))
            .lineSpacing(3)

          VStack(alignment: .leading, spacing: 4) {
            Text("1. 点击下方「前往系统设置授权」，进入「隐私与安全性 → 录屏与系统录音」")
            Text("2. 打开「群岛」开关（首次授权后系统可能提示重启群岛生效）")
            Text("3. 返回后点击「重新检测权限」即可直接选择窗口投屏")
          }
          .font(.system(size: 11.5))
          .foregroundStyle(Color(white: 0.92))
          .padding(.leading, 10)
          .padding(.vertical, 8)
          .padding(.trailing, 10)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(P5.warn.opacity(0.09))
          .overlay(alignment: .leading) {
            Rectangle().fill(P5.warn).frame(width: 3)
          }

          HStack(spacing: 10) {
            Button {
              manager.requestPermissionAndOpenSettings()
            } label: {
              Text("前往系统设置授权 →")
                .font(P5.heavy(11.5))
                .foregroundStyle(.black)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(P5.warn, in: P5Slant(slant: 0.06))
            }
            .buttonStyle(.plain)

            Button {
              Task { await manager.refreshWindows() }
            } label: {
              Text("已授权，重新检测")
                .font(P5.heavy(11.5))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(Color(white: 0.18), in: P5Slant(slant: 0.06))
            }
            .buttonStyle(.plain)
          }
          .padding(.top, 4)
        }
        .padding(18)
      }
      .background(Color(red: 0.075, green: 0.075, blue: 0.09))
      .overlay(Rectangle().stroke(P5.warn, lineWidth: 1.5))
      .background(
        Rectangle()
          .fill(P5.warn)
          .offset(x: 5, y: 5)
      )
      .padding(22)

      Spacer(minLength: 0)
    }
  }

  private var toolbarSection: some View {
    HStack(spacing: 10) {
      HStack(spacing: 7) {
        Image(systemName: "magnifyingglass")
          .font(.system(size: 11, weight: .bold))
          .foregroundStyle(Color(white: 0.52))
        TextField("搜索运行中的 App 名称或窗口标题…", text: $searchText)
          .textFieldStyle(.plain)
          .font(.system(size: 12))
          .foregroundStyle(.white)
        if !searchText.isEmpty {
          Button {
            searchText = ""
          } label: {
            Image(systemName: "xmark.circle.fill")
              .font(.system(size: 11))
              .foregroundStyle(Color(white: 0.5))
          }
          .buttonStyle(.plain)
        }
      }
      .padding(.horizontal, 10)
      .frame(height: 31)
      .background(Color(red: 0.043, green: 0.043, blue: 0.055))
      .overlay(Rectangle().stroke(Color.white.opacity(0.14), lineWidth: 1))

      HStack(spacing: 4) {
        ForEach(MirrorFilterMode.allCases, id: \.self) { mode in
          Button {
            filterMode = mode
          } label: {
            Text(mode.title)
              .font(P5.heavy(10.5))
              .foregroundStyle(filterMode == mode ? .white : Color(white: 0.68))
              .padding(.horizontal, 10)
              .frame(height: 27)
              .background(filterMode == mode ? P5.red : Color(white: 0.14), in: P5Slant(slant: 0.08))
          }
          .buttonStyle(.plain)
        }
      }
    }
    .padding(.horizontal, 18)
    .padding(.vertical, 10)
    .background(Color(red: 0.082, green: 0.082, blue: 0.1))
    .overlay(alignment: .bottom) {
      Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
    }
  }

  @ViewBuilder
  private func windowListSection(isSwapMode: Bool) -> some View {
    let activeIDs = manager.activeWindowIDs
    let groups = computeFilteredGroups(activeIDs: activeIDs)
    if manager.isLoadingWindows && manager.candidates.isEmpty {
      VStack(spacing: 10) {
        ProgressView().controlSize(.small).tint(.white)
        Text("正在扫描正在运行的 App 与窗口…")
          .font(.system(size: 12))
          .foregroundStyle(Color(white: 0.62))
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else if groups.isEmpty {
      VStack(spacing: 8) {
        Text(manager.lastError ?? "没有匹配的可投屏窗口")
          .font(.system(size: 12.5, weight: .semibold))
          .foregroundStyle(Color(white: 0.72))
        Text("请确认目标应用已打开窗口，或点击右上角「刷新」重新扫描。")
          .font(.system(size: 11))
          .foregroundStyle(Color(white: 0.5))
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 16) {
          ForEach(groups) { group in
            appGroupView(group, activeIDs: activeIDs, isSwapMode: isSwapMode)
          }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
      }
    }
  }

  private func appGroupView(_ group: MirrorAppGroup, activeIDs: Set<UInt32>, isSwapMode: Bool) -> some View {
    let icon = manager.appIconsByPID[group.appPID]
    return VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 7) {
        if let icon {
          Image(nsImage: icon)
            .resizable()
            .interpolation(.high)
            .frame(width: 18, height: 18)
            .clipShape(RoundedRectangle(cornerRadius: 4))
        }
        Text(group.appName)
          .font(P5.heavy(12))
          .foregroundStyle(.white)
        Text("\(group.windows.count) 个可投屏窗口")
          .font(.system(size: 10.5))
          .foregroundStyle(Color(white: 0.52))
        Spacer()
        if let primaryWindow = group.windows.first {
          Button {
            manager.selectCandidate(primaryWindow, mode: .application)
          } label: {
            Text("投屏整个 App")
              .font(P5.heavy(10))
              .foregroundStyle(Color(white: 0.8))
              .padding(.horizontal, 8)
              .padding(.vertical, 4)
              .background(Color.white.opacity(0.08), in: P5Slant(slant: 0.08))
          }
          .buttonStyle(.plain)
          .help("捕获该 App 的全部窗口合成画面")
        }
      }

      LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
        ForEach(group.windows) { win in
          MirrorCandidateCard(
            window: win,
            icon: icon,
            thumbnail: manager.thumbnails[win.windowID],
            isCasting: activeIDs.contains(win.windowID),
            isSwapMode: isSwapMode
          ) {
            manager.selectCandidate(win, mode: .window)
          }
        }
      }
    }
  }

  private var defaultsFooter: some View {
    HStack(spacing: 14) {
      Toggle("新小窗默认置顶", isOn: $manager.defaults.pinned)
        .toggleStyle(.checkbox)
      Toggle("跨桌面空间跟随", isOn: $manager.defaults.allSpaces)
        .toggleStyle(.checkbox)
      Toggle("半透明悬停恢复 100%", isOn: $manager.defaults.hoverOpaque)
        .toggleStyle(.checkbox)
      Spacer(minLength: 4)
      Text("保持目标窗口在后台即可，请勿最小化")
        .font(.system(size: 10))
        .foregroundStyle(Color(white: 0.5))
        .lineLimit(1)
    }
    .font(.system(size: 11))
    .foregroundStyle(Color(white: 0.78))
    .padding(.horizontal, 18)
    .padding(.vertical, 10)
    .background(Color(red: 0.045, green: 0.045, blue: 0.055))
    .overlay(alignment: .top) {
      Rectangle().fill(Color.white.opacity(0.1)).frame(height: 1)
    }
  }
}

private struct MirrorCandidateCard: View {
  let window: MirrorCandidateWindow
  let icon: NSImage?
  let thumbnail: NSImage?
  let isCasting: Bool
  let isSwapMode: Bool
  let onSelect: () -> Void

  @State private var hovering = false

  var body: some View {
    Button(action: onSelect) {
      VStack(alignment: .leading, spacing: 0) {
        ZStack {
          Color(red: 0.045, green: 0.048, blue: 0.062)
          if let thumbnail {
            Image(nsImage: thumbnail)
              .resizable()
              .aspectRatio(contentMode: .fit)
              .frame(maxWidth: .infinity, maxHeight: .infinity)
          } else if let icon {
            Image(nsImage: icon)
              .resizable()
              .interpolation(.high)
              .frame(width: 34, height: 34)
              .opacity(0.75)
          }

          VStack {
            HStack(spacing: 4) {
              if isCasting {
                cardTag("投屏中", bg: P5.red, fg: .white)
              }
              if window.isMinimized {
                cardTag("已最小化/隐藏 ⚠", bg: P5.warn, fg: .black)
              } else {
                cardTag(window.isActiveApp ? "当前活跃" : "前台可见", bg: Color.black.opacity(0.78), fg: Color(white: 0.9))
              }
              Spacer()
              Text(window.sizeLabel)
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(Color(white: 0.78))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Color.black.opacity(0.72))
            }
            .padding(6)
            Spacer()
          }

          if hovering {
            Color.black.opacity(0.58)
            Text(isSwapMode ? "切换到此窗口" : (window.isMinimized ? "还原并开小窗" : "投屏到悬浮小窗"))
              .font(P5.heavy(11))
              .foregroundStyle(window.isMinimized ? Color.black : .white)
              .padding(.horizontal, 13)
              .padding(.vertical, 6)
              .background(window.isMinimized ? P5.warn : P5.red, in: P5Slant(slant: 0.09))
              .background(
                P5Slant(slant: 0.09)
                  .fill(Color.black)
                  .offset(x: 2, y: 2)
              )
          }
        }
        .frame(height: 102)
        .clipped()
        .overlay(alignment: .bottom) {
          Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
        }

        VStack(alignment: .leading, spacing: 3) {
          Text(window.displayTitle)
            .font(.system(size: 11.5, weight: .bold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .truncationMode(.tail)
          Text(window.isMinimized ? "最小化窗口会暂停刷新，点击将尝试先唤起" : "实时画面直投 · 后台遮挡仍可刷新")
            .font(.system(size: 10))
            .foregroundStyle(window.isMinimized ? P5.warn : Color(white: 0.56))
            .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
      }
      .background(Color(red: 0.095, green: 0.095, blue: 0.118))
      .overlay(
        Rectangle().stroke(
          hovering ? (window.isMinimized ? P5.warn : P5.red) : (window.isMinimized ? P5.warn.opacity(0.4) : Color.white.opacity(0.1)),
          lineWidth: hovering ? 1.5 : 1
        )
      )
      .background(
        Rectangle()
          .fill(hovering ? (window.isMinimized ? P5.warn : P5.red) : Color.clear)
          .offset(x: 4, y: 4)
      )
    }
    .buttonStyle(.plain)
    .onHover { hovering = $0 }
  }

  private func cardTag(_ text: String, bg: Color, fg: Color) -> some View {
    Text(text)
      .font(.system(size: 9.5, weight: .black))
      .foregroundStyle(fg)
      .padding(.horizontal, 6)
      .padding(.vertical, 2.5)
      .background(bg)
  }
}

// MARK: - 刘海专属「＋ 投屏」按钮与活跃小窗快捷管理条

/// 刘海展开态右上角的「＋ 投屏」唯一入口按钮。
struct P5CastAddButton: View {
  let activeCount: Int
  let pickerOpen: Bool
  let action: () -> Void
  @State private var hovering = false

  var body: some View {
    let highlighted = hovering || pickerOpen
    Button(action: action) {
      HStack(spacing: 3) {
        Image(systemName: "plus")
          .font(.system(size: 9.5, weight: .black))
        Text("投屏")
          .font(P5.heavy(9.5))
      }
      .foregroundStyle(highlighted ? P5.red : .white)
      .padding(.horizontal, 8)
      .frame(height: 20)
      .background(highlighted ? Color.white : Color.black, in: P5Slant(slant: 0.12))
      .overlay(
        P5Slant(slant: 0.12)
          .stroke(Color.white.opacity(highlighted ? 0 : 0.85), lineWidth: 1.2)
      )
      .overlay(alignment: .topTrailing) {
        if activeCount > 0 {
          Circle()
            .fill(P5.warn)
            .frame(width: 5, height: 5)
            .offset(x: -3, y: 2)
        }
      }
    }
    .buttonStyle(.plain)
    .fixedSize()
    .onHover { hovering = $0 }
    .help("新建小窗投屏（选择正在运行的 App / 窗口）")
    .accessibilityLabel("新建小窗投屏")
  }
}

/// 刘海展开态内的活跃小窗快捷条：有 ≥ 1 个小窗在运行时才展示。
struct NotchActiveMirrorsStrip: View {
  let manager: WindowMirrorManager
  var onMeasure: (CGFloat) -> Void = { _ in }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        Text("小窗投屏中")
          .font(P5.heavy(9.5))
          .foregroundStyle(.white)
          .padding(.horizontal, 6)
          .padding(.vertical, 3)
          .background(P5.red, in: P5Slant(slant: 0.08))
          .fixedSize()

        Text("\(manager.sessions.count) 个悬浮小窗运行中")
          .font(.system(size: 10, weight: .bold))
          .foregroundStyle(Color(white: 0.68))
          .lineLimit(1)

        Spacer(minLength: 4)

        MirrorSlantActionButton(
          title: "＋ 再开一个",
          kind: .subtleStrip,
          fontSize: 9.5,
          horizontalPadding: 7,
          verticalPadding: 3,
          slant: 0.08
        ) {
          manager.openPicker(swapSessionID: nil)
        }
        MirrorSlantActionButton(
          title: "全部关闭",
          kind: .dangerStrip,
          fontSize: 9.5,
          horizontalPadding: 7,
          verticalPadding: 3,
          slant: 0.08
        ) {
          manager.closeAllSessions()
        }
      }

      TagFlowLayout(spacing: 5) {
        ForEach(manager.sessions) { session in
          MirrorSessionChip(session: session, manager: manager)
        }
      }
    }
    .padding(.horizontal, 9)
    .padding(.vertical, 7)
    .background(Color.white.opacity(0.05))
    .overlay(Rectangle().stroke(Color.white.opacity(0.1), lineWidth: 1))
    .overlay(alignment: .leading) {
      Rectangle().fill(P5.red).frame(width: 3)
    }
    .padding(.horizontal, 14)
    .padding(.bottom, 8)
    .background(GeometryReader { proxy in
      Color.clear
        .onAppear { onMeasure(proxy.size.height) }
        .onChange(of: proxy.size.height) { _, height in onMeasure(height) }
    })
  }
}

private struct MirrorSessionChip: View {
  let session: WindowMirrorSession
  let manager: WindowMirrorManager
  @State private var hovering = false

  var body: some View {
    HStack(spacing: 5) {
      Button {
        manager.focusSessionPanel(session.id)
      } label: {
        HStack(spacing: 5) {
          Circle()
            .fill(session.anomaly != nil ? P5.warn : (session.paused ? Color(white: 0.5) : P5.ok))
            .frame(width: 6, height: 6)
          Text("\(session.target.appName) · \(session.target.displayTitle)")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .frame(maxWidth: 148, alignment: .leading)
        }
      }
      .buttonStyle(.plain)
      .help("点击高亮并置前对应投屏小窗")

      Button {
        manager.closeSession(session.id)
      } label: {
        Image(systemName: "xmark")
          .font(.system(size: 8.5, weight: .black))
          .foregroundStyle(Color(white: 0.68))
          .frame(width: 15, height: 15)
      }
      .buttonStyle(.plain)
      .help("关闭该投屏小窗")
    }
    .padding(.leading, 7)
    .padding(.trailing, 4)
    .padding(.vertical, 3.5)
    .background(hovering ? Color(white: 0.16) : Color(red: 0.1, green: 0.1, blue: 0.12))
    .overlay(Rectangle().stroke(hovering ? P5.red : Color.white.opacity(0.12), lineWidth: 1))
    .onHover { hovering = $0 }
  }
}
