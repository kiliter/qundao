import AppKit
import XCTest
@testable import Qundao

final class MenuPlaceholderWidthTests: XCTestCase {
  @MainActor func testDraggingPreviewsWithoutPersistingIntermediateWidths() async throws {
    let suite = "MenuPlaceholderWidthTests." + UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let manager = MenuPlaceholders(defaults: defaults)
    manager.resize(to: 242)
    manager.setCustomWidth(250)
    manager.editingChanged(true)
    for width in 251...400 { manager.setCustomWidth(CGFloat(width)) }
    XCTAssertEqual(manager.width, 400)
    XCTAssertEqual(MenuPlaceholders(defaults: defaults).width, 250)
    manager.editingChanged(false)
    XCTAssertEqual(MenuPlaceholders(defaults: defaults).width, 400)
    manager.resize(to: 280)
    XCTAssertEqual(manager.width, 400)
    manager.setCustomWidth(nil)
    XCTAssertEqual(manager.width, 280)
    XCTAssertNil(MenuPlaceholders(defaults: defaults).customWidth)
  }

  func testAdaptiveGeometryAlignsLeftEdgeWhenRightIconsAreOutsideNotch() {
    // 1920 宽无刘海屏，刘海 300pt，居中 [810, 1110]，padding 6 -> 避让区间 [804, 1116]
    let target = NotchPlaceholderTarget(
      displayID: 3, screenFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
      hasNotch: false, notchWidth: 300, padding: 6)
    // 占位右边缘在 1260（刘海右边还有 144pt 空隙），所需宽度应为 1260 - 804 = 456
    let snapshot = StatusItemScreenSnapshot(
      itemFrame: CGRect(x: 1000, y: 1050, width: 260, height: 30),
      windowDisplayID: 3,
      windowScreenFrame: target.screenFrame,
      windowScreenHasNotch: false,
      isVisible: true)

    let result = NotchPlaceholderGeometry.resolve(target: target, snapshot: snapshot)
    XCTAssertEqual(result.width, 456)
    XCTAssertEqual(result.state, .aligned)
    XCTAssertFalse(result.keepPrevious)

    // 右侧新增图标使右边缘左移到 1160，所需宽度自动缩小为 1160 - 804 = 356
    let shifted = StatusItemScreenSnapshot(
      itemFrame: CGRect(x: 800, y: 1050, width: 360, height: 30),
      windowDisplayID: 3,
      windowScreenFrame: target.screenFrame,
      windowScreenHasNotch: false,
      isVisible: true)
    let shiftedResult = NotchPlaceholderGeometry.resolve(target: target, snapshot: shifted)
    XCTAssertEqual(shiftedResult.width, 356)
    XCTAssertEqual(shiftedResult.state, .aligned)
  }

  func testAdaptiveGeometryDetectsRightOverlapAndPassedLeft() {
    let target = NotchPlaceholderTarget(
      displayID: 3, screenFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
      hasNotch: false, notchWidth: 300, padding: 6)

    // 右侧图标已伸进刘海右半边：rightEdge = 1000 ∈ (804, 1116)
    let overlapSnapshot = StatusItemScreenSnapshot(
      itemFrame: CGRect(x: 800, y: 1050, width: 200, height: 30),
      windowDisplayID: 3,
      windowScreenFrame: target.screenFrame,
      windowScreenHasNotch: false,
      isVisible: true)
    let overlap = NotchPlaceholderGeometry.resolve(target: target, snapshot: overlapSnapshot)
    XCTAssertEqual(overlap.width, 196)
    XCTAssertEqual(overlap.state, .rightOverlap)

    // 占位已被完全挤到刘海左侧：rightEdge = 780 <= 804
    let leftSnapshot = StatusItemScreenSnapshot(
      itemFrame: CGRect(x: 700, y: 1050, width: 80, height: 30),
      windowDisplayID: 3,
      windowScreenFrame: target.screenFrame,
      windowScreenHasNotch: false,
      isVisible: true)
    let passed = NotchPlaceholderGeometry.resolve(target: target, snapshot: leftSnapshot)
    XCTAssertEqual(passed.width, NotchPlaceholderGeometry.minWidth)
    XCTAssertEqual(passed.state, .passedLeft)
  }

  func testAdaptiveGeometryClampsToSafeMaximum() {
    // 较窄屏 1280，刘海 300，avoidMinX = 484；若占位在最右边 1240，needed = 756 > 48% (614.4)
    let target = NotchPlaceholderTarget(
      displayID: 3, screenFrame: CGRect(x: 0, y: 0, width: 1280, height: 800),
      hasNotch: false, notchWidth: 300, padding: 6)
    let snapshot = StatusItemScreenSnapshot(
      itemFrame: CGRect(x: 1100, y: 770, width: 140, height: 30),
      windowDisplayID: 3,
      windowScreenFrame: target.screenFrame,
      windowScreenHasNotch: false,
      isVisible: true)

    let result = NotchPlaceholderGeometry.resolve(target: target, snapshot: snapshot)
    XCTAssertEqual(result.state, .clampedToMax)
    XCTAssertEqual(result.width, floor(1280 * 0.48))
  }

  func testAdaptiveGeometryCrossScreenMappingAndPhysicalNotchGuard() {
    let externalTarget = NotchPlaceholderTarget(
      displayID: 2, screenFrame: CGRect(x: 1920, y: 0, width: 1920, height: 1080),
      hasNotch: false, notchWidth: 300, padding: 6)

    // 跨屏且双方都无物理刘海：右偏移 600pt 映射到外接屏 rightEdge = 3840 - 600 = 3240，avoidMinX = 2880 - 156 = 2724
    let otherFlatSnapshot = StatusItemScreenSnapshot(
      itemFrame: CGRect(x: 1120, y: 1050, width: 200, height: 30),
      windowDisplayID: 1,
      windowScreenFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
      windowScreenHasNotch: false,
      isVisible: true)
    let mapped = NotchPlaceholderGeometry.resolve(target: externalTarget, snapshot: otherFlatSnapshot)
    XCTAssertEqual(mapped.width, 3240 - 2724)
    XCTAssertEqual(mapped.state, .aligned)

    // 跨屏且窗口位于带物理刘海的内建屏：保留上次有效宽度，避免误算
    let builtInNotchSnapshot = StatusItemScreenSnapshot(
      itemFrame: CGRect(x: 900, y: 950, width: 200, height: 32),
      windowDisplayID: 1,
      windowScreenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
      windowScreenHasNotch: true,
      isVisible: true)
    let guarded = NotchPlaceholderGeometry.resolve(
      target: externalTarget, snapshot: builtInNotchSnapshot, previousWidth: 412)
    XCTAssertEqual(guarded.width, 412)
    XCTAssertEqual(guarded.state, .waitingForTargetScreen)
    XCTAssertTrue(guarded.keepPrevious)
  }

  func testAdaptiveGeometryHysteresisFiltersSubThresholdJitter() {
    XCTAssertFalse(NotchPlaceholderGeometry.shouldApply(current: 300, target: 301))
    XCTAssertFalse(NotchPlaceholderGeometry.shouldApply(current: 300, target: 298.5))
    XCTAssertTrue(NotchPlaceholderGeometry.shouldApply(current: 300, target: 302))
    XCTAssertTrue(NotchPlaceholderGeometry.shouldApply(current: 300, target: 297))
  }
}
