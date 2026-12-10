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
  /// Password-protected PDF: distinct so the flow can say so plainly
  /// instead of a generic "couldn't read that".
  case locked
}

public enum DocumentTextExtractor {
  /// Pick the reader from the file name, falling back to PDF magic bytes so
  /// share-sheet imports with a scrubbed name still work.
  public static func extract(filename: String, data: Data) throws -> DocumentText {
    guard !data.isEmpty else { throw DocumentTextError.empty }
    let ext = (filename as NSString).pathExtension.lowercased()
    // Trust bytes over names: PDF magic first, then any image type ImageIO
    // recognizes (a JPEG renamed `.pdf` still OCRs), and only then the
    // extension. The reverse (PDF bytes under a wrong name) worked before.
    let isPDFBytes = data.starts(with: Array("%PDF".utf8))
    let isImageBytes = CGImageSourceCreateWithData(data as CFData, nil)
      .map { CGImageSourceGetType($0) != nil } ?? false
    if isPDFBytes || (!isImageBytes && ext == "pdf") {
      if let document = PDFDocument(data: data), document.isLocked {
        throw DocumentTextError.locked
      }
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
      // The text layer is computed lazily: on the force-OCR retry it is
      // only a fallback, and rebuilding it for every page up front wasted
      // a full geometry pass over born-digital scans.
      var layerCache: [String]?
      func layer() -> [String] {
        if layerCache == nil { layerCache = textLayerLines(page) }
        return layerCache ?? []
      }
      if !forceOCR, page.numberOfCharacters >= 40 {
        let layerLines = layer()
        if !layerLines.isEmpty, looksLikeText(layerLines) {
          pages.append(LayoutPage(lines: layerLines))
          continue
        }
      }
      if Task.isCancelled { break }
      // No usable text layer: scan it. 3× page points ≈ 216 dpi, enough for
      // 8pt statement type without blowing the memory budget.
      if let image = render(page), let scanned = ocr(image, orientation: .up),
        !scanned.isEmpty
      {
        pages.append(LayoutPage(lines: scanned))
        usedOCR = true
      } else {
        // OCR found nothing (or failed): keep whatever text layer there
        // is rather than discarding a usable page for an empty scan.
        pages.append(LayoutPage(lines: layer()))
      }
    }
    if document.pageCount > pageCount {
      pages.append(LayoutPage(lines: ["(more pages beyond the first \(pageCount) were not read)"]))
    }
    return DocumentText(pages: pages, usedOCR: usedOCR)
  }

  /// A broken-font text layer (missing ToUnicode) comes back as long runs
  /// of symbols/private-use glyphs that clear the 40-character bar yet
  /// parse to nothing. Real statement text is mostly letters and digits;
  /// below a low alnum share, treat the layer as absent and OCR instead.
  static func looksLikeText(_ lines: [String]) -> Bool {
    var alnum = 0
    var nonSpace = 0
    for line in lines {
      for character in line where !character.isWhitespace {
        nonSpace += 1
        if character.isLetter || character.isNumber { alnum += 1 }
      }
    }
    guard nonSpace > 0 else { return false }
    return Double(alnum) / Double(nonSpace) >= 0.3
  }

  /// One visual line per entry, columns separated by spaces (three at wide
  /// gaps). PDFKit's line selections already split at big column gaps; the
  /// grouping only re-assembles fragments that share a baseline.
  static func textLayerLines(_ page: PDFPage) -> [String] {
    let count = page.numberOfCharacters
    // A statement page is a few thousand characters. Beyond a generous
    // bound the layer is pathological (a compressed bomb of glyphs);
    // decline it and let the render guard bound the OCR path instead of
    // building a whole-page selection first.
    guard count > 0, count <= 200_000,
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
    guard let source = CGImageSourceCreateWithData(data as CFData, nil)
    else { return DocumentText() }
    // Multi-frame files (TIFF/GIF picks) OCR every frame up to the same
    // page bound as PDFs instead of silently keeping only frame 0.
    let frameCount = CGImageSourceGetCount(source)
    var pages: [LayoutPage] = []
    for index in 0..<min(frameCount, 60) {
      if Task.isCancelled { break }
      guard let (image, orientation) = decodedFrame(source, at: index)
      else { continue }
      let lines = ocr(image, orientation: orientation) ?? []
      pages.append(LayoutPage(lines: lines))
    }
    if frameCount > 60 {
      pages.append(LayoutPage(lines: ["(more images beyond the first 60 were not read)"]))
    }
    return DocumentText(pages: pages, usedOCR: true)
  }

  /// Decode one frame, bounding memory *before* the full bitmap exists:
  /// the pixel dimensions are read from the image properties first, and
  /// oversized frames are downsampled through ImageIO's thumbnail path
  /// (which bounds the decode) to a size Vision OCR is happy with. The
  /// old order — decode, then check the size — could not prevent the
  /// allocation it was meant to guard against (a 30,000×30,000 bomb).
  static func decodedFrame(
    _ source: CGImageSource, at index: Int
  ) -> (image: CGImage, orientation: CGImagePropertyOrientation)? {
    let pixelCap = 16_000_000.0
    var pixelWidth = 0
    var pixelHeight = 0
    if let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil)
      as? [CFString: Any]
    {
      pixelWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
      pixelHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
    }
    if pixelWidth > 0, pixelHeight > 0 {
      let pixels = Double(pixelWidth) * Double(pixelHeight)
      if pixels > pixelCap {
        let scale = (pixelCap / pixels).squareRoot()
        let maxDimension = max(1, Int(ceil(Double(max(pixelWidth, pixelHeight)) * scale)))
        let options: [CFString: Any] = [
          kCGImageSourceThumbnailMaxPixelSize: maxDimension,
          kCGImageSourceCreateThumbnailWithTransform: true,
          kCGImageSourceCreateThumbnailFromImageAlways: true,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
        else { return nil }
        // The transform is applied by the thumbnail, so Vision sees .up.
        return (thumbnail, .up)
      }
    }
    guard let image = CGImageSourceCreateImageAtIndex(source, index, nil) else { return nil }
    // Properties were unavailable (or lied): keep the after-decode guard
    // as a backstop.
    guard pixelWidth > 0 || Double(image.width) * Double(image.height) <= 40_000_000
    else { return nil }
    return (image, imageOrientation(source, at: index))
  }

  /// EXIF orientation is not applied by `CGImageSourceCreateImageAtIndex`,
  /// so it must be handed to Vision (phone photos are rarely `.up`).
  static func imageOrientation(
    _ source: CGImageSource, at index: Int = 0
  ) -> CGImagePropertyOrientation {
    guard
      let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil)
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
    // Default is 1/32 of the image height (~36pt on a page) — far too tall
    // for 8–9pt statement text, so most rows would be ignored.
    let lines = ocrLines(image, orientation: orientation, minimumTextHeight: 0.008)
    // A tall scrolling screenshot makes 0.008 of the height larger than
    // normal rows, so an empty first pass retries once with small text
    // allowed. Only empty results pay for the second pass.
    if let lines, lines.isEmpty, !Task.isCancelled {
      return ocrLines(image, orientation: orientation, minimumTextHeight: 0.0025)
    }
    return lines
  }

  private static func ocrLines(
    _ image: CGImage,
    orientation: CGImagePropertyOrientation,
    minimumTextHeight: Float
  ) -> [String]? {
    if Task.isCancelled { return nil }
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = false
    request.recognitionLanguages = ["en-US"]
    request.minimumTextHeight = minimumTextHeight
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
