import XCTest
@testable import QundaoCore

final class WindowMirrorTests: XCTestCase {
  private let sampleWindows: [MirrorCandidateWindow] = [
    MirrorCandidateWindow(
      windowID: 101,
      appPID: 10,
      bundleIdentifier: "com.google.Chrome",
      appName: "Google Chrome",
      title: "Grafana 监控大盘",
      width: 1440,
      height: 900,
      isOnScreen: true,
      isMinimized: false,
      isActiveApp: false
    ),
    MirrorCandidateWindow(
      windowID: 102,
      appPID: 10,
      bundleIdentifier: "com.google.Chrome",
      appName: "Google Chrome",
      title: "已最小化的标签页",
      width: 1200,
      height: 800,
      isOnScreen: false,
      isMinimized: true,
      isActiveApp: false
    ),
    MirrorCandidateWindow(
      windowID: 201,
      appPID: 20,
      bundleIdentifier: "com.apple.Terminal",
      appName: "Terminal",
      title: "swift build",
      width: 1080,
      height: 640,
      isOnScreen: true,
      isMinimized: false,
      isActiveApp: true
    ),
    MirrorCandidateWindow(
      windowID: 301,
      appPID: 30,
      bundleIdentifier: "com.tencent.xinWeChat",
      appName: "微信",
      title: "   ",
      width: 960,
      height: 720,
      isOnScreen: true,
      isMinimized: false,
      isActiveApp: false
    ),
  ]

  func testFilterByQueryAndMode() {
    let byQuery = MirrorWindowCatalog.filter(sampleWindows, query: "grafana", mode: .all, activeWindowIDs: [])
    XCTAssertEqual(byQuery.map(\.windowID), [101])

    let castingOnly = MirrorWindowCatalog.filter(sampleWindows, query: "", mode: .casting, activeWindowIDs: [201, 301])
    XCTAssertEqual(castingOnly.map(\.windowID), [201, 301])

    // 额外测试：过滤离屏/最小化窗口，以及同 App 下存在带标题窗时丢弃无标题幽灵窗。
    let ghostChrome = MirrorCandidateWindow(
      windowID: 103,
      appPID: 10,
      bundleIdentifier: "com.google.Chrome",
      appName: "Google Chrome",
      title: "",
      width: 400,
      height: 300,
      isOnScreen: true,
      isMinimized: false,
      isActiveApp: false
    )
    let pruned = MirrorWindowCatalog.pruneForegroundCandidates(sampleWindows + [ghostChrome])
    XCTAssertEqual(pruned.map(\.windowID), [101, 201, 301])
  }

  func testGroupByAppSortsNonMinimizedFirst() {
    let reversedChrome = [sampleWindows[1], sampleWindows[0], sampleWindows[2]]
    let groups = MirrorWindowCatalog.groupByApp(reversedChrome)
    XCTAssertEqual(groups.count, 2)
    XCTAssertEqual(groups[0].appName, "Google Chrome")
    XCTAssertEqual(groups[0].windows.map(\.windowID), [101, 102])
    XCTAssertEqual(sampleWindows[3].displayTitle, "微信")
  }

  func testNextInitialFrameStaysInsideVisibleBounds() {
    let screen = MirrorRect(x: 0, y: 0, width: 1512, height: 940)
    let first = MirrorWindowCatalog.nextInitialFrame(existingCount: 0, aspectRatio: 16.0 / 9.0, visibleFrame: screen)
    let second = MirrorWindowCatalog.nextInitialFrame(existingCount: 1, aspectRatio: 16.0 / 9.0, visibleFrame: screen)
    XCTAssertNotEqual(first.y, second.y)
    XCTAssertGreaterThanOrEqual(first.x, 12)
    XCTAssertLessThanOrEqual(first.x + first.width, screen.width - 12)
    XCTAssertGreaterThanOrEqual(second.y, 12)
    XCTAssertLessThanOrEqual(second.y + second.height, screen.height - 12)
  }

  func testClampedSizeAndCapturePixelSize() {
    let locked = MirrorWindowCatalog.clampedSize(width: 400, height: 100, aspectRatio: 2.0, lockAspect: true)
    XCTAssertEqual(locked.width, 400)
    XCTAssertEqual(locked.height, 200)

    let pixels = MirrorWindowCatalog.capturePixelSize(logicalWidth: 361, logicalHeight: 225, scaleFactor: 2.0, maxDimension: 1920)
    XCTAssertEqual(pixels.width % 2, 0)
    XCTAssertEqual(pixels.height % 2, 0)
    XCTAssertLessThanOrEqual(pixels.width, 1920)

    let capped = MirrorWindowCatalog.capturePixelSize(logicalWidth: 1600, logicalHeight: 1000, scaleFactor: 2.0, maxDimension: 1280)
    XCTAssertLessThanOrEqual(capped.width, 1280)
    XCTAssertEqual(capped.width % 2, 0)
    XCTAssertEqual(capped.height % 2, 0)

    let noUpscale = MirrorWindowCatalog.capturePixelSize(
      logicalWidth: 600,
      logicalHeight: 400,
      scaleFactor: 2.0,
      sourceWidth: 320,
      sourceHeight: 240,
      maxDimension: 1440
    )
    XCTAssertLessThanOrEqual(noUpscale.width, 640)
    XCTAssertLessThanOrEqual(noUpscale.height, 480)
  }

  func testRefreshRateAndPresetCycle() {
    XCTAssertEqual(MirrorWindowCatalog.resolvedRefreshRate(screenMaxFPS: 0), 60)
    XCTAssertEqual(MirrorWindowCatalog.resolvedRefreshRate(screenMaxFPS: -10), 60)
    XCTAssertEqual(MirrorWindowCatalog.resolvedRefreshRate(screenMaxFPS: 60), 60)
    XCTAssertEqual(MirrorWindowCatalog.resolvedRefreshRate(screenMaxFPS: 120), 120)
    XCTAssertEqual(MirrorWindowCatalog.resolvedRefreshRate(screenMaxFPS: 144), 144)
    XCTAssertEqual(MirrorWindowCatalog.resolvedRefreshRate(screenMaxFPS: 360), 240)

    XCTAssertEqual(MirrorWindowCatalog.nextPresetWidth(currentWidth: 260), 280)
    XCTAssertEqual(MirrorWindowCatalog.nextPresetWidth(currentWidth: 280), 380)
    XCTAssertEqual(MirrorWindowCatalog.nextPresetWidth(currentWidth: 380), 520)
    XCTAssertEqual(MirrorWindowCatalog.nextPresetWidth(currentWidth: 520), 280)
  }
}
