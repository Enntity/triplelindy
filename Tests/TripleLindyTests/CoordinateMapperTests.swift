// SPDX-License-Identifier: Apache-2.0
import CoreGraphics
import TripleLindyCore
import XCTest

final class CoordinateMapperTests: XCTestCase {
    func testNormalizedToDisplayPointAndClamping() {
        let bounds = CGRect(x: 1920, y: 100, width: 1440, height: 900)

        let center = CoordinateMapper.normalizedToDisplayPoint(x: 500, y: 500, displayBounds: bounds)
        XCTAssertEqual(center.x, 2640)
        XCTAssertEqual(center.y, 550)

        let clampedLow = CoordinateMapper.normalizedToDisplayPoint(x: -50, y: -10, displayBounds: bounds)
        XCTAssertEqual(clampedLow, CGPoint(x: 1920, y: 100))

        let clampedHigh = CoordinateMapper.normalizedToDisplayPoint(x: 1500, y: 1200, displayBounds: bounds)
        XCTAssertEqual(clampedHigh, CGPoint(x: 3360, y: 1000))
    }

    func testRoundTripDisplayToNormalized() {
        let bounds = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let norm = CoordinateMapper.displayPointToNormalized(
            point: CGPoint(x: 864, y: 558.5),
            displayBounds: bounds
        )
        XCTAssertEqual(norm.x, 500)
        XCTAssertEqual(norm.y, 500)
    }

    func testAlignedCaptureSizeMatches32PixelVitStride() {
        let macbook = CoordinateMapper.alignedCaptureSize(sourceWidth: 3024, sourceHeight: 1964, maxWidth: 1280)
        XCTAssertEqual(macbook.width % 32, 0)
        XCTAssertEqual(macbook.height % 32, 0)
        XCTAssertEqual(macbook.width, 1280)
        XCTAssertEqual(macbook.height, 832)
        XCTAssertEqual(macbook.visualTokens, (1280 / 32) * (832 / 32))

        let hd = CoordinateMapper.alignedCaptureSize(sourceWidth: 1920, sourceHeight: 1080, maxWidth: 1280)
        XCTAssertEqual(hd.width, 1280)
        XCTAssertEqual(hd.height, 736)
        XCTAssertEqual(hd.width % 32, 0)
        XCTAssertEqual(hd.height % 32, 0)

        // 32:9 super-ultrawide (7680x2160) preserves ~640-token budget instead of crushing height to 288px
        let ultrawideReflex = CoordinateMapper.alignedCaptureSize(sourceWidth: 7680, sourceHeight: 2160, maxWidth: 1024)
        XCTAssertEqual(ultrawideReflex.width % 32, 0)
        XCTAssertEqual(ultrawideReflex.height % 32, 0)
        XCTAssertGreaterThanOrEqual(ultrawideReflex.width, 1472)
        XCTAssertGreaterThanOrEqual(ultrawideReflex.height, 416)
        XCTAssertLessThanOrEqual(ultrawideReflex.visualTokens, 768)

        let ultrawideWatch = CoordinateMapper.alignedCaptureSize(sourceWidth: 7680, sourceHeight: 2160, maxWidth: 512)
        XCTAssertGreaterThanOrEqual(ultrawideWatch.width, 736)
        XCTAssertGreaterThanOrEqual(ultrawideWatch.height, 224)
    }
}
