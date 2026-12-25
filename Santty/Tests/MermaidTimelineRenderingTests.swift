import AppKit
import XCTest
@testable import Santty

@MainActor
final class MermaidTimelineRenderingTests: XCTestCase {
    override func tearDown() {
        AgentImagePreviewController.shared.dismiss(notify: false)
        MermaidDiagramRenderer.shared.invalidateCache()
        MarkdownColorScheme.currentID = MarkdownColorScheme.defaultSchemeID
        super.tearDown()
    }

    func testMermaidLanguageDetection() {
        XCTAssertTrue(MermaidBlockDetector.isMermaidLanguage("mermaid"))
        XCTAssertTrue(MermaidBlockDetector.isMermaidLanguage("MERMAID"))
        XCTAssertTrue(MermaidBlockDetector.isMermaidLanguage("  mmd  "))
        XCTAssertFalse(MermaidBlockDetector.isMermaidLanguage("swift"))
        XCTAssertFalse(MermaidBlockDetector.isMermaidLanguage(""))
        XCTAssertFalse(MermaidBlockDetector.isMermaidLanguage(nil))
    }

    func testRendersCoreDiagramTypesAndCJKLabels() {
        let samples: [(String, String)] = [
            ("flowchart", """
                graph TD
                    A[用户输入] --> B{是否命中缓存?}
                    B -->|命中| C[直接返回]
                    B -->|未命中| D[后台渲染]
                """),
            ("sequence", """
                sequenceDiagram
                    participant Client
                    participant Server
                    Client->>Server: Request
                    Server-->>Client: Response
                """),
            ("state", """
                stateDiagram-v2
                    [*] --> Idle
                    Idle --> Running: start
                    Running --> [*]
                """),
            ("class", """
                classDiagram
                    class Timeline {
                        +render()
                    }
                    class MermaidCell
                    Timeline --> MermaidCell
                """),
            ("er", """
                erDiagram
                    USER ||--o{ ORDER : places
                    ORDER ||--|{ LINE-ITEM : contains
                """),
        ]

        for (label, source) in samples {
            let outcome = MermaidDiagramRenderer.shared.renderSynchronously(
                source: source,
                scheme: .santtyDark,
                scale: 2.0,
                transparentBackground: true,
                cacheable: false
            )
            guard case let .rendered(diagram) = outcome else {
                XCTFail("Expected \(label) diagram to render natively, got: \(outcome)")
                continue
            }
            XCTAssertGreaterThan(diagram.intrinsicSize.width, 20, "\(label) width should be positive")
            XCTAssertGreaterThan(diagram.intrinsicSize.height, 20, "\(label) height should be positive")
            XCTAssertGreaterThan(diagram.image.size.width, 0, "\(label) image should be valid")
        }
    }

    func testAllColorSchemesRenderAndThemeChangeInvalidatesCache() {
        let source = "graph LR\n  A[Start] --> B[End]"
        for schemeID in MarkdownColorSchemeID.allCases {
            let scheme = MarkdownColorScheme.scheme(for: schemeID)
            let outcome = MermaidDiagramRenderer.shared.renderSynchronously(
                source: source,
                scheme: scheme,
                scale: 2.0,
                transparentBackground: true,
                cacheable: true
            )
            XCTAssertNotNil(outcome.renderedDiagram, "Scheme \(schemeID.rawValue) should render")
        }

        XCTAssertNotNil(
            MermaidDiagramRenderer.shared.cachedOutcome(
                for: source,
                scheme: .santtyDark,
                scale: 2.0,
                transparentBackground: true
            )
        )

        MarkdownColorScheme.currentID = .tokyoNight
        XCTAssertNil(
            MermaidDiagramRenderer.shared.cachedOutcome(
                for: source,
                scheme: .santtyDark,
                scale: 2.0,
                transparentBackground: true
            )
        )
    }

    func testInvalidOrUnsupportedSyntaxFallsBackGracefully() {
        let unsupported = """
        gantt
            title Project Schedule
            section Phase 1
            Task A :a1, 2026-01-01, 5d
        """
        let outcome = MermaidDiagramRenderer.shared.renderSynchronously(
            source: unsupported,
            scheme: .santtyDark,
            scale: 2.0,
            cacheable: false
        )
        XCTAssertNil(outcome.renderedDiagram)
        XCTAssertNotNil(outcome.fallbackReason)

        let emptyOutcome = MermaidDiagramRenderer.shared.renderSynchronously(
            source: "   \n  ",
            scheme: .santtyDark,
            scale: 2.0,
            cacheable: false
        )
        XCTAssertNil(emptyOutcome.renderedDiagram)
        XCTAssertNotNil(emptyOutcome.fallbackReason)
    }

    func testRenderSVGProducesValidSVGDocument() {
        let svg = MermaidDiagramRenderer.shared.renderSVG(
            source: "graph TD\n  A[Node A] --> B[Node B]",
            scheme: .nord,
            transparentBackground: false
        )
        XCTAssertNotNil(svg)
        XCTAssertTrue(svg?.contains("<svg") == true)
    }

    func testMermaidCellStreamingRenderedRawAndFallbackModes() {
        let validSource = "graph LR\n  A[Alpha] --> B[Beta]"
        let invalidSource = "gantt\n  title Unsupported"

        // Pre-populate cache so cell renders synchronously in this unit test.
        let cached = MermaidDiagramRenderer.shared.renderSynchronously(
            source: validSource,
            scheme: .current,
            scale: AgentMermaidCellView.renderScale(),
            transparentBackground: true,
            cacheable: true
        )
        XCTAssertNotNil(cached.renderedDiagram)

        let cell = AgentMermaidCellView(frame: NSRect(x: 0, y: 0, width: 640, height: 220))

        // 1. Streaming shows source code with streaming badge
        cell.configure(rowID: "m1", language: "mermaid", code: validSource, isFinal: false, isShowingRaw: false)
        XCTAssertTrue(cell.isShowingCodeForTesting)
        XCTAssertFalse(cell.isShowingDiagramForTesting)
        XCTAssertEqual(cell.statusBadgeTextForTesting, "streaming…")

        // 2. Finalized rendered shows diagram + Code toggle button
        cell.configure(rowID: "m1", language: "mermaid", code: validSource, isFinal: true, isShowingRaw: false)
        XCTAssertTrue(cell.isShowingDiagramForTesting)
        XCTAssertFalse(cell.isShowingCodeForTesting)
        XCTAssertEqual(cell.modeButtonTitleForTesting, "Code")

        // 3. Raw mode toggles to source code + Diagram toggle button
        cell.configure(rowID: "m1", language: "mermaid", code: validSource, isFinal: true, isShowingRaw: true)
        XCTAssertTrue(cell.isShowingCodeForTesting)
        XCTAssertFalse(cell.isShowingDiagramForTesting)
        XCTAssertEqual(cell.modeButtonTitleForTesting, "Diagram")

        // 4. Unsupported diagram falls back to source view cleanly
        _ = MermaidDiagramRenderer.shared.renderSynchronously(
            source: invalidSource,
            scheme: .current,
            scale: AgentMermaidCellView.renderScale(),
            transparentBackground: true,
            cacheable: true
        )
        cell.configure(rowID: "m2", language: "mermaid", code: invalidSource, isFinal: true, isShowingRaw: false)
        XCTAssertTrue(cell.isShowingCodeForTesting)
        XCTAssertFalse(cell.isShowingDiagramForTesting)
        XCTAssertEqual(cell.statusBadgeTextForTesting, "source")
    }

    func testLightboxMermaidZoomPanAndReset() {
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 900, height: 640),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        defer { hostWindow.close() }

        let controller = AgentImagePreviewController.shared
        controller.presentMermaid(
            source: "graph TD\n  A[Start] --> B[Process] --> C[Finish]",
            scheme: .santtyDark,
            in: hostWindow
        )
        XCTAssertTrue(controller.isPresented)
        XCTAssertEqual(controller.currentZoomScaleForTesting, 1.0, accuracy: 0.001)
        XCTAssertEqual(controller.currentPanOffsetForTesting, .zero)

        controller.zoom(by: 2.0, at: NSPoint(x: 450, y: 320))
        XCTAssertEqual(controller.currentZoomScaleForTesting, 2.0, accuracy: 0.01)

        let panBefore = controller.currentPanOffsetForTesting
        controller.pan(by: NSPoint(x: 40, y: -25))
        XCTAssertEqual(controller.currentPanOffsetForTesting.x, panBefore.x + 40, accuracy: 0.5)
        XCTAssertEqual(controller.currentPanOffsetForTesting.y, panBefore.y - 25, accuracy: 0.5)

        controller.resetZoom()
        XCTAssertEqual(controller.currentZoomScaleForTesting, 1.0, accuracy: 0.001)
        XCTAssertEqual(controller.currentPanOffsetForTesting, .zero)

        controller.dismiss()
        XCTAssertFalse(controller.isPresented)
    }

    func testMacOSRenderedImageIsNotVerticallyFlipped() throws {
        // Top-down fan-out: 1 narrow node at top, 4 wide sibling nodes at bottom.
        // In a correctly oriented top-left CGImage, row 0 is the top edge, so the bottom
        // third must have much wider horizontal coverage and more drawn pixels than the top third.
        let source = """
        flowchart TD
            A[Top] --> B1[Bottom Node One]
            A --> B2[Bottom Node Two]
            A --> B3[Bottom Node Three]
            A --> B4[Bottom Node Four]
        """
        let outcome = MermaidDiagramRenderer.shared.renderSynchronously(
            source: source,
            scheme: .santtyDark,
            scale: 2.0,
            transparentBackground: true,
            cacheable: false
        )
        let diagram = try XCTUnwrap(outcome.renderedDiagram)
        let cgImage = try XCTUnwrap(diagram.image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let width = cgImage.width
        let height = cgImage.height
        XCTAssertGreaterThan(width, 200)
        XCTAssertGreaterThan(height, 80)

        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let ctx = try XCTUnwrap(CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ))
        // Draw cgImage with standard identity transform: top of cgImage lands at y=height-1 in CGContext,
        // which is row 0 of the raw RGBA pixel buffer.
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        func bandStats(rows: Range<Int>) -> (opaquePixels: Int, spanWidth: Int) {
            var count = 0
            var minX = width
            var maxX = -1
            for y in rows {
                for x in 0..<width {
                    let alpha = pixels[(y * width + x) * 4 + 3]
                    if alpha > 20 {
                        count += 1
                        if x < minX { minX = x }
                        if x > maxX { maxX = x }
                    }
                }
            }
            return (count, maxX >= minX ? (maxX - minX + 1) : 0)
        }

        let topBand = bandStats(rows: 0..<(height / 3))
        let bottomBand = bandStats(rows: (height * 2 / 3)..<height)
        XCTAssertGreaterThan(bottomBand.spanWidth, topBand.spanWidth * 2,
                             "Bottom fan-out band (\(bottomBand)) should be much wider than top single-node band (\(topBand))")
        XCTAssertGreaterThan(bottomBand.opaquePixels, topBand.opaquePixels,
                             "Bottom fan-out band (\(bottomBand)) should have more drawn pixels than top band (\(topBand))")
    }
}
