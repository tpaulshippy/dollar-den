import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

@testable import DollarDen

/// Extractor tests build their own PDF and image, so nothing private (and no
/// checked-in binary fixture) is involved. They lock the two properties the
/// parsers rely on: the amount stays on the same visual line as its
/// description, and OCR lines keep left-to-right column order.
final class DocumentTextExtractorTests: XCTestCase {
  // MARK: - Helpers

  private func draw(_ text: String, at point: CGPoint, size: CGFloat, in context: CGContext) {
    let font = CTFontCreateWithName("Helvetica" as CFString, size, nil)
    let attributed = NSAttributedString(
      string: text,
      attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
    let line = CTLineCreateWithAttributedString(attributed)
    context.textPosition = point
    CTLineDraw(line, context)
  }

  private func makePDF() -> Data {
    let data = NSMutableData()
    let consumer = CGDataConsumer(data: data as CFMutableData)!
    var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
    let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)!
    context.beginPDFPage(nil)
    let rows: [(String, String, CGFloat)] = [
      ("10/15 10/13 1001 COFFEE SHOP MAIN ST", "$4.50", 700),
      ("10/16 10/15 1002 BOOK STORE DOWNTOWN", "$25.00", 685),
      ("10/17 10/16 1003 ONLINE SERVICE FEE", "$15.06", 670),
    ]
    for (description, amount, y) in rows {
      draw(description, at: CGPoint(x: 50, y: y), size: 9, in: context)
      draw(amount, at: CGPoint(x: 500, y: y), size: 9, in: context)
    }
    context.endPDFPage()
    context.closePDF()
    return data as Data
  }

  private func makeScreenshotPNG() -> Data {
    let width = 750
    let height = 300
    let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
    draw("Corner Market", at: CGPoint(x: 24, y: 250), size: 26, in: context)
    draw("$8.12", at: CGPoint(x: 612, y: 250), size: 26, in: context)
    draw("November 29", at: CGPoint(x: 24, y: 200), size: 20, in: context)
    let image = context.makeImage()!
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(
      data as CFMutableData, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, image, nil)
    XCTAssertTrue(CGImageDestinationFinalize(destination))
    return data as Data
  }

  // MARK: - PDF text layer

  func testTextLayerKeepsAmountOnDescriptionLine() throws {
    let text = try DocumentTextExtractor.extract(filename: "statement.pdf", data: makePDF())
    XCTAssertFalse(text.usedOCR, "a real text layer must not fall through to OCR")
    XCTAssertFalse(text.lines.isEmpty)
    let coffee = text.lines.first { $0.contains("COFFEE SHOP MAIN ST") }
    XCTAssertNotNil(coffee)
    XCTAssertTrue(coffee?.contains("$4.50") == true)
    // Reading order is top-to-bottom.
    let coffeeIndex = text.lines.firstIndex { $0.contains("COFFEE SHOP") }
    let bookIndex = text.lines.firstIndex { $0.contains("BOOK STORE") }
    XCTAssertNotNil(coffeeIndex)
    XCTAssertNotNil(bookIndex)
    XCTAssertLessThan(coffeeIndex!, bookIndex!)
  }

  func testEmptyDataIsRejected() {
    XCTAssertThrowsError(try DocumentTextExtractor.extract(filename: "x.pdf", data: Data())) { error in
      XCTAssertEqual(error as? DocumentTextError, .empty)
    }
  }

  func testUnreadablePDFIsRejected() {
    let junk = Data("not actually a pdf".utf8)
    XCTAssertThrowsError(try DocumentTextExtractor.extract(filename: "broken.pdf", data: junk))
  }

  // MARK: - Image OCR

  func testScreenshotOCRKeepsPayeeAndAmountTogether() throws {
    let text = try DocumentTextExtractor.extract(
      filename: "screenshot.png", data: makeScreenshotPNG())
    XCTAssertTrue(text.usedOCR)
    let row = text.lines.first { $0.contains("Corner Market") }
    XCTAssertNotNil(row)
    XCTAssertTrue(row?.contains("8.12") == true)
    XCTAssertTrue(text.lines.contains { $0.contains("November") })
  }

  func testParsedScreenshotProducesARow() throws {
    let text = try DocumentTextExtractor.extract(
      filename: "screenshot.png", data: makeScreenshotPNG())
    let result = DocumentImporter.parse(text)
    XCTAssertEqual(result.rows.count, 1)
    XCTAssertEqual(result.rows.first?.payee, "Corner Market")
    XCTAssertEqual(result.rows.first?.amountCents, 812)
  }

  func testImageRenamedPDFStillOCRs() throws {
    // Bytes over names: a JPEG/PNG saved with a .pdf extension must take
    // the image path, not die as an unreadable PDF.
    let text = try DocumentTextExtractor.extract(
      filename: "photo.pdf", data: makeScreenshotPNG())
    XCTAssertTrue(text.usedOCR)
    XCTAssertTrue(text.lines.contains { $0.contains("Corner Market") })
  }

  func testGlyphNoiseTextLayerIsNotTrusted() {
    XCTAssertFalse(DocumentTextExtractor.looksLikeText(["■■■■ □□□ §§§ ¶¶¶"]))
    XCTAssertTrue(
      DocumentTextExtractor.looksLikeText(["10/15 10/13 1001 COFFEE SHOP   $4.50"]))
  }

  func testScannedPDFPageOCRsViaRender() throws {
    // A PDF page holding only a raster image (no text layer at all) must
    // go through render + Vision OCR.
    let width = 750
    let height = 300
    let bitmap = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    bitmap.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    bitmap.fill(CGRect(x: 0, y: 0, width: width, height: height))
    bitmap.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
    draw("Corner Market", at: CGPoint(x: 24, y: 250), size: 26, in: bitmap)
    draw("$8.12", at: CGPoint(x: 612, y: 250), size: 26, in: bitmap)
    draw("November 29", at: CGPoint(x: 24, y: 200), size: 20, in: bitmap)
    let image = bitmap.makeImage()!

    let data = NSMutableData()
    let consumer = CGDataConsumer(data: data as CFMutableData)!
    var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
    let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)!
    context.beginPDFPage(nil)
    context.draw(image, in: CGRect(x: 50, y: 450, width: 500, height: 200))
    context.endPDFPage()
    context.closePDF()

    let text = try DocumentTextExtractor.extract(filename: "scan.pdf", data: data as Data)
    XCTAssertTrue(text.usedOCR)
    XCTAssertTrue(text.lines.contains { $0.contains("Corner Market") })
    XCTAssertTrue(text.lines.contains { $0.contains("8.12") })
  }
}
