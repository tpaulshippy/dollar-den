import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import Vision

// MARK: - Document text extraction (PDF + image)
//
// The platform half of statement import. `StatementKit` owns every parsing
// rule; this file only turns bytes into layout-preserving lines:
//
//   text-layer PDF → PDFKit `selectionsByLine()` (already split at column
//                    gaps) grouped by baseline, joined with wide gaps kept
//   scanned PDF    → page rendered to a CGImage, then Vision OCR
//   screenshot     → Vision OCR directly
//
// Everything runs on device. Nothing here opens a network connection, writes
// a file, or touches `PrivacyInfo.xcprivacy` (Vision/PDFKit collect nothing).
//
// PDFKit's `page.string` is reading-order text and interleaves columns — it
// is unusable for amounts (verified: a statement page's flat string drops the
// right column's ordering), which is why geometry drives line assembly.

public enum DocumentTextError: Error, Equatable {
  case empty
  case unreadable
}

public enum DocumentTextExtractor {
  /// Pick the reader from the file name, falling back to PDF magic bytes so
  /// share-sheet imports with a scrubbed name still work.
  public static func extract(filename: String, data: Data) throws -> DocumentText {
    guard !data.isEmpty else { throw DocumentTextError.empty }
    let ext = (filename as NSString).pathExtension.lowercased()
    if ext == "pdf" || data.starts(with: Array("%PDF".utf8)) {
      let text = pdf(data)
      guard !text.isEmpty else { throw DocumentTextError.unreadable }
      return text
    }
    let text = image(data)
    guard !text.isEmpty else { throw DocumentTextError.unreadable }
    return text
  }

  /// Re-run a PDF through OCR when the text layer parsed to nothing (born-
  /// digital page with broken fonts, or a "PDF" that is really a scan).
  public static func forceOCR(_ data: Data) -> DocumentText {
    pdf(data, forceOCR: true)
  }

  // MARK: - PDF

  static func pdf(_ data: Data, forceOCR: Bool = false) -> DocumentText {
    guard let document = PDFDocument(data: data) else { return DocumentText() }
    var pages: [LayoutPage] = []
    var usedOCR = false
    // Bound hostile or enormous documents: 60 pages is far beyond a
    // statement, and it keeps a 300-dpi OCR pass from running for minutes.
    let pageCount = min(document.pageCount, 60)
    for index in 0..<pageCount {
      if Task.isCancelled { break }
      guard let page = document.page(at: index) else { continue }
      let layer = textLayerLines(page)
      if !forceOCR, page.numberOfCharacters >= 40, !layer.isEmpty {
        pages.append(LayoutPage(lines: layer))
        continue
      }
      // No usable text layer: scan it. 3× page points ≈ 216 dpi, enough for
      // 8pt statement type without blowing the memory budget.
      if let image = render(page), let scanned = ocr(image, orientation: .up) {
        pages.append(LayoutPage(lines: scanned))
        usedOCR = true
      } else {
        pages.append(LayoutPage(lines: layer))
      }
    }
    return DocumentText(pages: pages, usedOCR: usedOCR)
  }

  /// One visual line per entry, columns separated by spaces (three at wide
  /// gaps). PDFKit's line selections already split at big column gaps; the
  /// grouping only re-assembles fragments that share a baseline.
  static func textLayerLines(_ page: PDFPage) -> [String] {
    let count = page.numberOfCharacters
    guard count > 0,
      let selection = page.selection(for: NSRange(location: 0, length: count))
    else { return [] }

    struct Fragment {
      let text: String
      let box: CGRect
    }
    let fragments: [Fragment] = selection.selectionsByLine().compactMap { line in
      guard let text = line.string?.trimmingCharacters(in: .whitespacesAndNewlines),
        !text.isEmpty
      else { return nil }
      return Fragment(text: text, box: line.bounds(for: page))
    }
    guard !fragments.isEmpty else { return [] }

    // Page space is 72 dpi with a bottom-left origin. Quantize the baseline
    // before comparing: a tolerance-based comparator is not a strict weak
    // ordering, so Swift's sort may reorder equal-looking lines arbitrarily.
    let ordered = fragments.sorted { a, b in
      let ay = (a.box.midY * 2).rounded()
      let by = (b.box.midY * 2).rounded()
      if ay != by { return ay > by }
      return a.box.minX < b.box.minX
    }
    var lines: [[Fragment]] = []
    for fragment in ordered {
      if let last = lines.last, let first = last.first,
        abs(first.box.midY - fragment.box.midY) < 4.0
      {
        lines[lines.count - 1].append(fragment)
      } else {
        lines.append([fragment])
      }
    }
    return lines.map { row in
      let sorted = row.sorted { $0.box.minX < $1.box.minX }
      var out = ""
      var previousMaxX: CGFloat?
      for fragment in sorted {
        let gap = previousMaxX.map { fragment.box.minX - $0 } ?? 0
        if !out.isEmpty { out += gap > 10 ? "   " : " " }
        out += fragment.text
        previousMaxX = fragment.box.maxX
      }
      return out
    }
  }

  /// Draw a page into an sRGB bitmap. No vertical flip: a CGBitmapContext is
  /// already bottom-left origin, which is what `PDFPage.draw` expects.
  static func render(_ page: PDFPage, scale: CGFloat = 3) -> CGImage? {
    let box = page.bounds(for: .mediaBox)
    guard box.width > 1, box.height > 1 else { return nil }
    // Compute in Double before converting: a hostile media box can overflow
    // Int during the multiply and trap before the pixel guard runs.
    let factor = min(Double(scale), 3)
    let widthD = Double(box.width) * factor
    let heightD = Double(box.height) * factor
    guard widthD >= 1, heightD >= 1,
      widthD <= 20_000, heightD <= 20_000,
      widthD * heightD <= 30_000_000
    else { return nil }
    let width = Int(widthD)
    let height = Int(heightD)
    guard
      let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.scaleBy(x: CGFloat(factor), y: CGFloat(factor))
    context.translateBy(x: -box.minX, y: -box.minY)
    page.draw(with: .mediaBox, to: context)
    return context.makeImage()
  }

  // MARK: - Images

  static func image(_ data: Data) -> DocumentText {
    if Task.isCancelled { return DocumentText() }
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
      Double(image.width) * Double(image.height) <= 40_000_000
    else { return DocumentText() }
    let orientation = imageOrientation(source)
    let lines = ocr(image, orientation: orientation) ?? []
    return DocumentText(pages: [LayoutPage(lines: lines)], usedOCR: true)
  }

  /// EXIF orientation is not applied by `CGImageSourceCreateImageAtIndex`,
  /// so it must be handed to Vision (phone photos are rarely `.up`).
  static func imageOrientation(_ source: CGImageSource) -> CGImagePropertyOrientation {
    guard
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
        as? [CFString: Any],
      let raw = (properties[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value,
      let orientation = CGImagePropertyOrientation(rawValue: raw)
    else { return .up }
    return orientation
  }

  // MARK: - Vision OCR

  /// Recognize text and rebuild visual lines. `usesLanguageCorrection` is
  /// off on purpose: it rewrites numeric tokens, which is the last thing a
  /// money column needs.
  static func ocr(_ image: CGImage, orientation: CGImagePropertyOrientation) -> [String]? {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = false
    request.recognitionLanguages = ["en-US"]
    // Default is 1/32 of the image height (~36pt on a page) — far too tall
    // for 8–9pt statement text, so most rows would be ignored.
    request.minimumTextHeight = 0.008
    do {
      try VNImageRequestHandler(cgImage: image, orientation: orientation)
        .perform([request])
    } catch {
      return nil
    }

    struct Observation {
      let text: String
      let box: CGRect
    }
    let observations: [Observation] = (request.results ?? []).compactMap { observation in
      guard let candidate = observation.topCandidates(1).first else { return nil }
      return Observation(text: candidate.string, box: observation.boundingBox)
    }
    guard !observations.isEmpty else { return [] }

    // Vision boxes are normalized with a bottom-left origin.
    let ordered = observations.sorted { $0.box.midY > $1.box.midY }
    var rows: [[Observation]] = []
    for observation in ordered {
      if let last = rows.last, let first = last.first,
        abs(first.box.midY - observation.box.midY) < max(first.box.height, observation.box.height) * 0.6
      {
        rows[rows.count - 1].append(observation)
      } else {
        rows.append([observation])
      }
    }
    return rows.map { row in
      let sorted = row.sorted { $0.box.minX < $1.box.minX }
      var out = ""
      var previousMaxX: CGFloat?
      for observation in sorted {
        let gap = previousMaxX.map { observation.box.minX - $0 } ?? 0
        if !out.isEmpty { out += gap > 0.06 ? "    " : " " }
        out += observation.text
        previousMaxX = observation.box.maxX
      }
      return out
    }
  }
}
