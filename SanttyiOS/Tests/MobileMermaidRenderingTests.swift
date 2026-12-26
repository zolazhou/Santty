import SanttyAgentClient
import SwiftUI
import UIKit
import XCTest
@testable import SanttyiOS

@MainActor
final class MobileMermaidRenderingTests: XCTestCase {
    override func tearDown() async throws {
        MermaidDiagramRenderer.shared.invalidateCache()
        try await super.tearDown()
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

    func testZoomableImageScrollViewFitsAndCentersAfterInitialLayoutAndRotation() {
        let wideImage = makeSolidImage(size: CGSize(width: 1400, height: 600), color: .systemBlue)
        let scrollView = ZoomableImageScrollView(image: wideImage)
        // Simulate SwiftUI UIViewRepresentable initial zero bounds followed by UIKit layout pass.
        scrollView.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        scrollView.layoutIfNeeded()

        let portraitFrame = scrollView.visibleImageFrameInViewport
        XCTAssertEqual(portraitFrame.midX, 393 * 0.5, accuracy: 1.0)
        XCTAssertEqual(portraitFrame.midY, 852 * 0.5, accuracy: 1.0)
        XCTAssertLessThanOrEqual(portraitFrame.width, 393 - 32 + 1)
        XCTAssertGreaterThan(portraitFrame.minX, 0)
        XCTAssertGreaterThan(portraitFrame.minY, 60)

        // Zoom in, pan away, and verify resetZoom restores 1.0x centered frame.
        scrollView.setZoomScale(2.5, animated: false)
        scrollView.contentOffset = CGPoint(x: 120, y: 80)
        scrollView.resetZoom(animated: false)

        XCTAssertEqual(scrollView.zoomScale, 1.0, accuracy: 0.001)
        let resetFrame = scrollView.visibleImageFrameInViewport
        XCTAssertEqual(resetFrame.midX, 393 * 0.5, accuracy: 1.0)
        XCTAssertEqual(resetFrame.midY, 852 * 0.5, accuracy: 1.0)

        // Simulate rotation to landscape and verify refit & centering.
        scrollView.frame = CGRect(x: 0, y: 0, width: 852, height: 393)
        scrollView.layoutIfNeeded()

        let landscapeFrame = scrollView.visibleImageFrameInViewport
        XCTAssertEqual(landscapeFrame.midX, 852 * 0.5, accuracy: 1.0)
        XCTAssertEqual(landscapeFrame.midY, 393 * 0.5, accuracy: 1.0)
        XCTAssertLessThanOrEqual(landscapeFrame.height, 393 - 120 + 1)
    }

    func testMobileImagePreviewSheetCentersImageInWindow() async throws {
        let image = makeSolidImage(size: CGSize(width: 1200, height: 800), color: .systemGreen)
        try await withTestWindow(rootView: MobileImagePreviewSheet(image: image)) { window, host in
            guard let scrollView = findFirstSubview(ofType: ZoomableImageScrollView.self, in: host.view) else {
                XCTFail("Expected MobileImagePreviewSheet to embed ZoomableImageScrollView")
                return
            }

            let visibleInWindow = scrollView.convert(scrollView.imageView.frame, to: window)
            XCTAssertEqual(visibleInWindow.midX, window.bounds.midX, accuracy: 2.0)
            XCTAssertEqual(visibleInWindow.midY, window.bounds.midY, accuracy: 2.0)
            XCTAssertLessThanOrEqual(visibleInWindow.width, window.bounds.width)
            XCTAssertLessThanOrEqual(visibleInWindow.height, window.bounds.height)
        }
    }

    func testMobileMermaidPreviewSheetCentersDiagramInWindow() async throws {
        let source = """
        sequenceDiagram
            participant 用户
            participant AgentTimelineTableView
            participant MermaidDiagramRenderer
            用户->>AgentTimelineTableView: 滚动查看回复
            AgentTimelineTableView->>MermaidDiagramRenderer: cachedOutcome(source)
            MermaidDiagramRenderer-->>AgentTimelineTableView: RenderedMermaidDiagram
        """
        try await withTestWindow(rootView: MobileMermaidPreviewSheet(source: source)) { window, host in
            // Wait for async Mermaid rasterization inside `.task(id: source)` to produce ZoomableImageScrollView.
            var foundScrollView: ZoomableImageScrollView?
            for _ in 0..<40 {
                host.view.setNeedsLayout()
                host.view.layoutIfNeeded()
                if let sv = findFirstSubview(ofType: ZoomableImageScrollView.self, in: host.view),
                   sv.imageView.frame.width > 10 {
                    foundScrollView = sv
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }

            guard let scrollView = foundScrollView else {
                XCTFail("Expected MobileMermaidPreviewSheet to render and embed ZoomableImageScrollView")
                return
            }
            host.view.layoutIfNeeded()

            let visibleInWindow = scrollView.convert(scrollView.imageView.frame, to: window)
            XCTAssertEqual(visibleInWindow.midX, window.bounds.midX, accuracy: 2.0)
            XCTAssertEqual(visibleInWindow.midY, window.bounds.midY, accuracy: 2.0)
            XCTAssertLessThanOrEqual(visibleInWindow.width, window.bounds.width - 30)
            XCTAssertGreaterThan(visibleInWindow.minX, 10)
            XCTAssertGreaterThan(visibleInWindow.minY, 60)
        }
    }

    func testUserMessageImageThumbnailAlignsOnTrailingSideInTimeline() async throws {
        let host = SavedMobileHost(id: UUID(), name: "Mac", daemonID: "d1", deviceID: "dev1", host: "127.0.0.1")
        let hostController = HostConnectionController(host: host)
        let threadID = UUID()
        let paneController = MobileAgentPaneController(
            hostController: hostController,
            threadID: threadID,
            providerID: .antigravity,
            workingDirectory: "/tmp"
        )

        let imagePath = "/tmp/test-attachment.png"
        // Use a distinct saturated color (pure magenta) so we can locate the exact rendered thumbnail bounds.
        let sampleImage = makeSolidImage(size: CGSize(width: 320, height: 240), color: UIColor(red: 1, green: 0, blue: 1, alpha: 1))
        paneController.setCachedImageForTesting(sampleImage, for: imagePath)

        var core = AgentThreadCoreState(
            threadID: threadID,
            providerID: .antigravity,
            workingDirectory: "/tmp"
        )
        core.beginUserTurn(
            turnID: UUID().uuidString,
            text: "这里的各个地址能否标注分别是什么地址",
            imagePaths: [imagePath]
        )
        paneController.applyPreviewStateForTesting(core)

        let view = NavigationStack {
            MobileAgentPaneView(
                controller: paneController,
                displayTitle: "Test Thread",
                breadcrumb: "Mac"
            )
        }

        try await withTestWindow(rootView: view) { window, _ in
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1.0
            let snapshot = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }

            guard let thumbRect = boundingBoxOfMagentaPixels(in: snapshot) else {
                XCTFail("Expected rendered magenta thumbnail pixels in timeline snapshot")
                return
            }

            XCTAssertEqual(thumbRect.width, 72, accuracy: 4.0)
            XCTAssertEqual(thumbRect.height, 72, accuracy: 4.0)
            // Timeline horizontal padding is 16pt inside the safe area, so trailing edge sits near safeArea.maxX - 16.
            let expectedTrailingX = window.safeAreaLayoutGuide.layoutFrame.maxX - 16
            XCTAssertGreaterThan(
                thumbRect.midX,
                window.bounds.midX,
                "User message image thumbnail should be on the right (trailing) side, got \(thumbRect)"
            )
            XCTAssertEqual(thumbRect.maxX, expectedTrailingX, accuracy: 3.0)
        }
    }

    private func withTestWindow<V: View>(
        rootView: V,
        body: (UIWindow, UIHostingController<AnyView>) async throws -> Void
    ) async throws {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let originalRoot = scene?.windows.first?.rootViewController
        defer { scene?.windows.first?.rootViewController = originalRoot }

        let targetWindow: UIWindow
        if let existing = scene?.windows.first {
            targetWindow = existing
        } else if let scene {
            targetWindow = UIWindow(windowScene: scene)
        } else {
            targetWindow = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        }

        let hosting = UIHostingController(rootView: AnyView(rootView.preferredColorScheme(.dark)))
        targetWindow.overrideUserInterfaceStyle = .dark
        targetWindow.rootViewController = hosting
        targetWindow.makeKeyAndVisible()
        targetWindow.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(250))
        targetWindow.layoutIfNeeded()

        try await body(targetWindow, hosting)
    }

    private func makeSolidImage(size: CGSize, color: UIColor) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            color.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
    }

    private func findFirstSubview<T: UIView>(ofType type: T.Type, in root: UIView) -> T? {
        if let match = root as? T {
            return match
        }
        for subview in root.subviews {
            if let found = findFirstSubview(ofType: type, in: subview) {
                return found
            }
        }
        return nil
    }

    private func boundingBoxOfMagentaPixels(in image: UIImage) -> CGRect? {
        guard let cgImage = image.cgImage else { return nil }
        let width = cgImage.width
        let height = cgImage.height
        let bytesPerRow = width * 4
        var buffer = [UInt8](repeating: 0, count: height * bytesPerRow)
        guard let ctx = CGContext(
            data: &buffer,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var minX = width
        var minY = height
        var maxX = -1
        var maxY = -1
        for y in 0..<height {
            let rowStart = y * bytesPerRow
            for x in 0..<width {
                let offset = rowStart + x * 4
                let r = buffer[offset]
                let g = buffer[offset + 1]
                let b = buffer[offset + 2]
                if r > 200 && g < 60 && b > 200 {
                    if x < minX { minX = x }
                    if y < minY { minY = y }
                    if x > maxX { maxX = x }
                    if y > maxY { maxY = y }
                }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }
}
