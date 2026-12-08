import Foundation
import SwiftUI
#if canImport(UIKit)
  import UIKit
#elseif canImport(AppKit)
  import AppKit
#endif

// MARK: - Year in Review card (plan 04 §1)
//
// Spotify-style shareable year summary. The card is a pure function of a
// `YearReview` value: static shapes, no animation, full VoiceOver table.
// Sharing renders it with `ImageRenderer` (iOS 17+) to a PNG file and hands
// it to a `ShareLink` — on-device, nothing uploaded.

// NOTE(harness): keep `YearReviewCard` free of navigation/scroll chrome so
// the screenshot harness and the share renderer can host it directly.

/// Spotify-style shareable card for a `YearReview`. Pure view of the value.
public struct YearReviewCard: View {
  public var review: YearReview

  public init(review: YearReview) {
    self.review = review
  }

  public var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("\(String(review.year)) in review")
        .font(.largeTitle.bold())
        .accessibilityAddTraits(.isHeader)
      Text("Your money year, on-device and yours to keep.")
        .font(.subheadline)
        .foregroundStyle(.secondary)
      LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
        statTile(
          title: "Spent", value: Money.string(cents: review.totalSpent),
          detail: "avg \(Money.string(cents: review.averageMonthlySpend))/month spent · \(review.monthsActive) active months")
        statTile(
          title: "Received", value: Money.string(cents: review.totalIncome),
          detail: "\(review.monthsActive) active months")
        if let rate = review.savingsRate {
          statTile(
            title: "Saved", value: "\(Int((rate * 100).rounded()))%",
            detail: "of everything received")
        } else {
          statTile(
            title: "Saved", value: "—",
            detail: "receive money to start the rate")
        }
        if let calm = review.calmestMonthKey {
          statTile(
            title: "Calmest month", value: monthKeyShortLabel(calm),
            detail: "lowest spend")
        } else {
          statTile(
            title: "Calmest month", value: "—",
            detail: "no active months")
        }
      }
      if let top = review.topCategory {
        highlightRow(
          icon: "bag.fill", title: "Top category",
          name: top.name, amount: Money.string(cents: top.total))
      }
      if let top = review.topPayee {
        highlightRow(
          icon: "star.fill", title: "Top payee",
          name: top.name, amount: Money.string(cents: top.total))
      }
      Text("Dollar Den · your year, wrapped")
        .font(.caption)
        .foregroundStyle(.secondary)
    }
    .padding(20)
    .background(
      RoundedRectangle(cornerRadius: 20)
        .fill(
          LinearGradient(
            colors: [.purple.opacity(0.25), .blue.opacity(0.15)],
            startPoint: .topLeading, endPoint: .bottomTrailing))
    )
    .accessibilityElement(children: .combine)
    .accessibilityLabel(accessibilitySummary)
  }

  private var accessibilitySummary: String {
    var parts = [
      "Year in review \(review.year).",
      "Spent \(Money.string(cents: review.totalSpent)).",
      "Received \(Money.string(cents: review.totalIncome)).",
      "\(review.monthsActive) active months.",
    ]
    if let rate = review.savingsRate {
      parts.append("Saved \(Int((rate * 100).rounded())) percent.")
    }
    if let top = review.topCategory {
      parts.append("Top category \(top.name), \(Money.string(cents: top.total)).")
    }
    if let top = review.topPayee {
      parts.append("Top payee \(top.name), \(Money.string(cents: top.total)).")
    }
    if let calm = review.calmestMonthKey {
      parts.append("Calmest month \(monthKeyShortLabel(calm)).")
    }
    return parts.joined(separator: " ")
  }

  private func statTile(title: String, value: String, detail: String) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(title)
        .textCase(.uppercase)
        .font(.caption2.bold())
        .foregroundStyle(.secondary)
      Text(value)
        .font(.title2.bold())
        .monospacedDigit()
      Text(detail)
        .font(.caption)
        .foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(10)
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.primary.opacity(0.06)))
  }

  private func highlightRow(icon: String, title: String, name: String, amount: String) -> some View {
    HStack {
      Image(systemName: icon)
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
          .font(.caption)
          .foregroundStyle(.secondary)
        Text(name)
          .font(.subheadline.bold())
      }
      Spacer()
      Text(amount)
        .font(.subheadline.bold())
        .monospacedDigit()
    }
    .padding(10)
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.primary.opacity(0.06)))
  }
}

/// Card + share affordance for the Insights dashboard: renders the card to a
/// PNG with `ImageRenderer` and shares the file. The render uses the light
/// card design in both modes (shareable-art convention); the file lives in
/// the temporary directory, never in the repo.
public struct YearInReviewShareSection: View {
  public var review: YearReview

  @State private var shareURL: URL?
  @State private var shareError: String?
  @State private var isRendering = false

  public init(review: YearReview) {
    self.review = review
  }

  public var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Year in review")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      YearReviewCard(review: review)
      HStack {
        if let shareURL {
          ShareLink(
            item: shareURL, subject: Text("\(review.year) in review"),
            message: Text("My Dollar Den year, wrapped."))
            .accessibilityLabel("Share your year")
        } else if isRendering {
          ProgressView("Rendering…")
            .accessibilityLabel("Rendering your year in review image")
        } else {
          Button("Share your year") { renderShareFile() }
            .font(.subheadline.bold())
            .disabled(isRendering)
            .accessibilityLabel("Share your year")
        }
        Spacer()
      }
      if let shareError {
        Text(shareError)
          .font(.footnote)
          .foregroundStyle(.red)
      }
      Text("Renders on-device to an image — nothing is uploaded.")
        .font(.caption)
        .foregroundStyle(.secondary)
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.secondary.opacity(0.12)))
  }

  @MainActor
  private func renderShareFile() {
    shareError = nil
    isRendering = true
    // Yield one runloop so the ProgressView paints before the synchronous
    // ImageRenderer pass (sub-100ms, but visible on slow devices).
    Task { @MainActor in
      defer { isRendering = false }
      // Shareable-art convention: always render the light card, even in dark
      // mode, so the PNG matches the screenshot fixture.
      let renderer = ImageRenderer(
        content: YearReviewCard(review: review).preferredColorScheme(.light))
      renderer.scale = 3
      #if canImport(UIKit)
        guard let image = renderer.uiImage, let data = image.pngData() else {
          shareError = "Couldn't render the share image on this device."
          return
        }
      #else
        guard let image = renderer.nsImage,
          let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let data = rep.representation(using: .png, properties: [:])
        else {
          shareError = "Couldn't render the share image on this device."
          return
        }
      #endif
      let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("year-in-review-\(review.year).png")
      do {
        try data.write(to: url, options: .atomic)
        shareURL = url
      } catch {
        shareError = "Couldn't write the share image: \(error.localizedDescription)"
      }
    }
  }
}
