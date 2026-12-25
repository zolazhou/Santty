import SwiftUI
import XCTest
@testable import SanttyiOS

@MainActor
final class MobileMermaidRenderingTests: XCTestCase {
    override func tearDown() {
        MermaidDiagramRenderer.shared.invalidateCache()
        super.tearDown()
    }

    func testMermaidLanguageDetectionAndRenderingOnIOS() {
        XCTAssertTrue(MermaidBlockDetector.isMermaidLanguage("mermaid"))
        XCTAssertTrue(MermaidBlockDetector.isMermaidLanguage("MMD"))
        XCTAssertFalse(MermaidBlockDetector.isMermaidLanguage("json"))

        let source = """
        graph TD
            A[移动端输入] --> B{校验}
            B -->|通过| C[渲染图表]
        """
        let outcome = MermaidDiagramRenderer.shared.renderSynchronously(
            source: source,
            scheme: .santtyDark,
            scale: 2.0,
            transparentBackground: true,
            cacheable: true
        )
        guard case let .rendered(diagram) = outcome else {
            XCTFail("Expected iOS Mermaid render to succeed, got \(outcome)")
            return
        }
        XCTAssertGreaterThan(diagram.intrinsicSize.width, 20)
        XCTAssertGreaterThan(diagram.intrinsicSize.height, 20)
        XCTAssertGreaterThan(diagram.image.size.width, 0)
    }

    func testUnsupportedMermaidFallsBackOnIOS() {
        let outcome = MermaidDiagramRenderer.shared.renderSynchronously(
            source: "gantt\n  title Schedule\n  Task :a1, 2026-01-01, 2d",
            scheme: .santtyDark,
            scale: 2.0,
            cacheable: false
        )
        XCTAssertNil(outcome.renderedDiagram)
        XCTAssertNotNil(outcome.fallbackReason)
    }
}
