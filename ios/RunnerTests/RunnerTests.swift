import Flutter
import UIKit
import XCTest
@testable import Runner

class RunnerTests: XCTestCase {
  @MainActor
  func testImplicitEngineRegistersApplicationChannels() throws {
    // RunnerTests is hosted by Runner; no manual registration in this test.
    let delegate = try XCTUnwrap(UIApplication.shared.delegate as? AppDelegate)
    let _: FlutterImplicitEngineDelegate = delegate
    XCTAssertNotNil(delegate.screenTimeChannel)
    XCTAssertNotNil(delegate.backgroundSyncChannel)
  }
}
