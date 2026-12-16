import AppKit
import XCTest
@testable import Qundao

final class NotchScreenTests: XCTestCase {
  private func screen(_ id: String, number: Int = 1, primary: Bool = false, notch: Bool = false,
                      frame: CGRect = CGRect(x: 0, y: 0, width: 1920, height: 1080)) -> NotchScreen {
    NotchScreen(id: id, name: "合成显示器", number: number, isBuiltIn: notch, isPrimary: primary,
      metrics: NotchScreenMetrics(frame: frame, visibleHeight: frame.height - 60,
        hasNotch: notch, notchWidth: notch ? 185 : 90, barHeight: notch ? 37 : 32))
  }

  func testExplicitScreenOverridesNotchAndPrimaryScreen() {
    let builtIn = screen("built-in", primary: true, notch: true)
    let external = screen("external", number: 2)
    XCTAssertEqual(NotchScreen.resolve(preferredID: external.id, screens: [builtIn, external]), external)
    XCTAssertEqual(NotchScreen.resolve(preferredID: builtIn.id, screens: [builtIn, external]), builtIn)
  }

  func testAutomaticSelectionPrefersNotchThenPrimaryWithoutDependingOnFocus() {
    let primary = screen("primary", primary: true)
    let secondary = screen("secondary", number: 2)
    let builtIn = screen("built-in", number: 3, notch: true)
    XCTAssertEqual(NotchScreen.resolve(preferredID: nil, screens: [primary, secondary, builtIn]), builtIn)
    XCTAssertEqual(NotchScreen.resolve(preferredID: nil, screens: [secondary, primary]), primary)
  }

  func testSelectionSurvivesReorderingAndDuplicateDisplayNames() {
    let first = screen("first", primary: true)
    let second = screen("second", number: 2)
    XCTAssertEqual(first.name, second.name)
    XCTAssertNotEqual(first.label, second.label)
    XCTAssertEqual(NotchScreen.resolve(preferredID: second.id, screens: [second, first])?.id, second.id)
  }

  func testDisconnectedScreenFallsBackAndReconnectRestoresSavedSelection() {
    let builtIn = screen("built-in", notch: true)
    let external = screen("external", number: 2, primary: true)
    let preferred = external.id
    XCTAssertEqual(NotchScreen.resolve(preferredID: preferred, screens: [external, builtIn]), external)
    XCTAssertEqual(NotchScreen.resolve(preferredID: preferred, screens: [builtIn]), builtIn)
    XCTAssertEqual(NotchScreen.resolve(preferredID: preferred, screens: [builtIn, external]), external)
  }

  func testNoConnectedScreensDoesNotInventATarget() {
    XCTAssertNil(NotchScreen.resolve(preferredID: nil, screens: []))
    XCTAssertNil(NotchScreen.resolve(preferredID: "disconnected", screens: []))
  }

  func testPanelAnchorsToTopCenterAcrossNegativeAndVerticalScreenCoordinates() {
    let frames = [CGRect(x: -1920, y: -300, width: 1920, height: 1080),
                  CGRect(x: 300, y: 982, width: 1080, height: 1920),
                  CGRect(x: 0, y: 0, width: 1512, height: 982)]
    for frame in frames {
      let metrics = screen("target", notch: frame.minX == 0, frame: frame).metrics
      for size in [CGSize(width: 180, height: 32), CGSize(width: 680, height: 560)] {
        let panel = metrics.panelFrame(size: size)
        XCTAssertEqual(panel.midX, frame.midX)
        XCTAssertEqual(panel.maxY, frame.maxY)
        XCTAssertTrue(frame.contains(panel))
      }
    }
  }

  @MainActor
  func testSelectedExternalScreenUsesItsOwnCameraAndWidthLimits() async throws {
    let builtIn = screen("built-in", primary: true, notch: true)
    let external = screen("external", number: 2, frame: CGRect(x: -600, y: 0, width: 600, height: 900))
    let selected = try XCTUnwrap(NotchScreen.resolve(preferredID: external.id, screens: [builtIn, external]))
    let metrics = selected.metrics
    let layout = NotchBarLayout(centerWidth: metrics.hasNotch ? metrics.notchWidth : 50,
      screenWidth: metrics.frame.width, hasNotch: metrics.hasNotch,
      preferredCompactWidth: 5000, preferredExpandedWidth: 680, active: true, count: 999)
    XCTAssertEqual(layout.centerWidth, 50)
    XCTAssertEqual(layout.expandedWidth, 576)
    XCTAssertLessThanOrEqual(layout.compactWidth, 576)
    XCTAssertEqual(metrics.barHeight, 32)
  }

  func testPhysicalNotchCompactAnchorsLeftOfNotchAndExpandedDropsBelowMenuBar() {
    // 14" MacBook Pro: 1512x982, 物理刘海 [663.5, 848.5], safeTop = 32, menuBar = 33
    let metrics = NotchScreenMetrics(
      frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
      visibleHeight: 900,
      hasNotch: true,
      notchWidth: 185,
      barHeight: 32,
      menuBarHeight: 33,
      displayID: 1,
      physicalNotchLeftX: 663.5,
      physicalNotchRightX: 848.5
    )

    let compact = metrics.compactScreenFrame(width: 146)
    // 右边缘紧贴物理刘海左壁并深入 10pt 融合倒角（663.5 + 10 = 673.5），完全不侵入右侧状态栏 [848.5, 1512]
    XCTAssertEqual(compact.maxX, 663.5 + NotchScreenMetrics.physicalNotchJoinOverlap, accuracy: 0.001)
    XCTAssertEqual(compact.minX, 673.5 - 146, accuracy: 0.001)
    XCTAssertEqual(compact.maxY, 982)
    XCTAssertEqual(compact.height, 32)
    XCTAssertLessThan(compact.maxX, 848.5)

    // 展开态自动下移至菜单栏下方（982 - (33 + 6) = 943），水平居中于屏幕中点 756
    let expanded = metrics.expandedScreenFrame(size: CGSize(width: 440, height: 360))
    XCTAssertEqual(expanded.midX, 756, accuracy: 0.001)
    XCTAssertEqual(expanded.maxY, 982 - (33 + NotchScreenMetrics.expandedMenuBarGap), accuracy: 0.001)
    XCTAssertEqual(expanded.height, 360)

    // 外置无刘海屏仍保持顶部居中贴顶
    let flatMetrics = NotchScreenMetrics(
      frame: CGRect(x: 1512, y: 0, width: 1920, height: 1080),
      visibleHeight: 1000,
      hasNotch: false,
      notchWidth: 90,
      barHeight: 32,
      menuBarHeight: 24,
      displayID: 2
    )
    let flatCompact = flatMetrics.compactScreenFrame(width: 240)
    XCTAssertEqual(flatCompact.midX, flatMetrics.frame.midX, accuracy: 0.001)
    XCTAssertEqual(flatCompact.maxY, flatMetrics.frame.maxY, accuracy: 0.001)
    let flatExpanded = flatMetrics.expandedScreenFrame(size: CGSize(width: 440, height: 360))
    XCTAssertEqual(flatExpanded.midX, flatMetrics.frame.midX, accuracy: 0.001)
    XCTAssertEqual(flatExpanded.maxY, flatMetrics.frame.maxY, accuracy: 0.001)

    // 系统菜单栏点击 « 展开隐藏图标（»）时：溢出状态项跳至物理刘海左侧菜单栏带内，收起态小刘海自动下移
    XCTAssertFalse(metrics.isMenuBarOverflowWindowOnLeft(windowFrame: CGRect(x: 0, y: -33, width: 38, height: 33)))
    XCTAssertFalse(metrics.isMenuBarOverflowWindowOnLeft(windowFrame: CGRect(x: 910, y: 949, width: 38, height: 33)))
    XCTAssertTrue(metrics.isMenuBarOverflowWindowOnLeft(windowFrame: CGRect(x: 108, y: 949, width: 38, height: 33)))

    let loweredCompact = metrics.compactScreenFrame(width: 135, verticalOffset: 37, detachedFromNotch: true)
    XCTAssertEqual(loweredCompact.maxX, 663.5, accuracy: 0.001)
    XCTAssertEqual(loweredCompact.maxY, 982 - 37, accuracy: 0.001)

    // 物理刘海硬件区悬停框：仅物理刘海屏返回 [663.5, 848.5] x [950, 982]，外置无刘海屏为 nil
    let hwNotch = try? XCTUnwrap(metrics.physicalNotchHardwareScreenFrame)
    XCTAssertEqual(hwNotch?.minX ?? 0, 663.5, accuracy: 0.001)
    XCTAssertEqual(hwNotch?.maxX ?? 0, 848.5, accuracy: 0.001)
    XCTAssertEqual(hwNotch?.minY ?? 0, 950.0, accuracy: 0.001)
    XCTAssertEqual(hwNotch?.height ?? 0, 32.0, accuracy: 0.001)
    XCTAssertNil(flatMetrics.physicalNotchHardwareScreenFrame)
  }
}
