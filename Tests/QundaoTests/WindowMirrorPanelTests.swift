import AppKit
import QundaoCore
import SwiftUI
import XCTest
@testable import Qundao

@MainActor
final class WindowMirrorPanelTests: XCTestCase {
  func testPickerControllerMountsHostingViewWithoutStealingFocusAndPersistsIsolatedDefaults() throws {
    let tempRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("qundao-mirror-panel-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    let suiteName = "cn.kiliter.qundao.tests.mirror.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    let log = EventLog(directory: tempRoot.appendingPathComponent("logs", isDirectory: true))
    defer {
      log.flush()
      defaults.removePersistentDomain(forName: suiteName)
      try? FileManager.default.removeItem(at: tempRoot)
    }

    let manager = WindowMirrorManager(defaultsStore: defaults, log: log)
    let controller = WindowMirrorPickerController(manager: manager)

    // NSPanel 初始化时会自带一个空 NSView，首次 show(activatePanel: false) 必须静默挂载 NSHostingView 而不弹窗抢焦点。
    XCTAssertFalse(controller.panel.contentView is NSHostingView<WindowMirrorPickerView>)

    controller.show(activatePanel: false)
    XCTAssertTrue(controller.panel.contentView is NSHostingView<WindowMirrorPickerView>)
    XCTAssertFalse(controller.panel.isVisible, "activatePanel == false 时不得在真实桌面弹出浮层抢夺焦点")
    XCTAssertGreaterThan(controller.panel.frame.width, 400)
    XCTAssertGreaterThan(controller.panel.frame.height, 300)
    XCTAssertTrue(controller.panel.styleMask.contains(.nonactivatingPanel))

    controller.hide()
    XCTAssertNil(controller.panel.contentView)

    controller.show(activatePanel: false)
    XCTAssertTrue(controller.panel.contentView is NSHostingView<WindowMirrorPickerView>)
    controller.hide()

    // 验证 MirrorDefaults 在隔离 UserDefaults 中持久化往返，不污染宿主 .standard。
    manager.defaults.pinned = false
    manager.defaults.allSpaces = false
    manager.defaults.hoverOpaque = false
    let reloadedManager = WindowMirrorManager(defaultsStore: defaults, log: log)
    XCTAssertFalse(reloadedManager.defaults.pinned)
    XCTAssertFalse(reloadedManager.defaults.allSpaces)
    XCTAssertFalse(reloadedManager.defaults.hoverOpaque)
  }
}
