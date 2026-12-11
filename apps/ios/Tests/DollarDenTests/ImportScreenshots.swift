#if os(macOS)
  import AppKit
  import Foundation
  import SwiftUI
  import XCTest

  @testable import DollarDen

  /// PR proof shots for document import. Synthetic data only — no real
  /// statement ever reaches a screenshot. Runs only with
  /// `DD_IMPORT_SHOTS=1`, and writes outside the repo.
  @MainActor
  final class ImportScreenshots: XCTestCase {
    private func row(_ day: Int, _ payee: String, _ cents: Int, memo: String = "") -> ImportedRow {
      var comps = DateComponents()
      comps.year = 2026
      comps.month = 11
      comps.day = day
      comps.hour = 12
      return ImportedRow(
        date: Calendar.current.date(from: comps) ?? Date(),
        payee: payee, amountCents: cents, memo: memo,
        financialID: "shot:\(day):\(cents)")
    }

    private func statementResult(mismatch: Bool) -> DocumentImportResult {
      let rows = [
        row(3, "Corner Cafe", 450, memo: "Ref 1001"),
        row(5, "Book Nook", 2_500, memo: "Ref 1002"),
        row(9, "City Transit", 1_869, memo: "Ref 1003"),
        row(12, "Home Supply", 10_000, memo: "Ref 1004"),
        row(14, "Return — Home Supply", -2_000, memo: "MERCHANDISE RETURN"),
      ]
      let checks = [
        StatementCheck(
          label: "Statement math (previous + purchases − payments − credits)",
          printedCents: 62_819, parsedCents: 62_819, matches: true),
        StatementCheck(
          label: "Purchases and Other Debits total",
          printedCents: 14_819, parsedCents: mismatch ? 13_819 : 14_819,
          matches: !mismatch),
        StatementCheck(
          label: "Other Credits total",
          printedCents: -2_000, parsedCents: -2_000, matches: true),
      ]
      let header = StatementHeader(
        newBalanceCents: 62_819, previousBalanceCents: 100_000,
        purchasesCents: 14_819, paymentsCents: -50_000, creditsCents: -2_000)
      let text = """
        November 2026 Statement   11/1/2026 - 11/30/2026   Page 1 of 2
        New Balance $628.19   Activity Summary
        Previous Balance + $1,000.00
        Payments - $500.00 CR
        Other Credits - $20.00 CR
        Purchases + $148.19
        11/03 11/01 1001 CORNER CAFE MAIN ST   $4.50
        11/05 11/04 1002 BOOK NOOK DOWNTOWN   $25.00
        11/09 11/08 1003 CITY TRANSIT   $18.69
        11/12 11/10 1004 HOME SUPPLY   $100.00
        11/14 11/13 1005 HOME SUPPLY   $20.00CR
        """
      return DocumentImportResult(
        kind: .statement, rows: rows, checks: checks, header: header,
        notes: ["Payments are not itemized in this document — add it by hand if you track it."],
        text: text)
    }

    private func paystubSplitResult(
      checkingAccountID: UUID? = nil, savingsAccountID: UUID? = nil
    ) -> DocumentImportResult {
      var checking = row(
        13, "Acme Robotics Inc", -450_000,
        memo: "Net pay · gross $8,000.00 · direct deposit to Checking ****1234")
      checking.accountHint = "Checking ****1234"
      checking.accountID = checkingAccountID
      checking.financialID =
        "paystub:2026-11-13:450000:acme robotics inc:checking1234"
      var savings = row(
        13, "Acme Robotics Inc", -150_000,
        memo: "Net pay · gross $8,000.00 · direct deposit to Savings ****5678")
      savings.accountHint = "Savings ****5678"
      savings.accountID = savingsAccountID
      savings.financialID =
        "paystub:2026-11-13:150000:acme robotics inc:savings5678"
      return DocumentImportResult(
        kind: .paystub,
        rows: [checking, savings],
        checks: [
          StatementCheck(
            label: "Net pay is not more than gross pay",
            printedCents: 800_000, parsedCents: 600_000, matches: true),
          StatementCheck(
            label: "Deposits add up to net pay",
            printedCents: 600_000, parsedCents: 600_000, matches: true),
        ],
        notes: [
          "If you import this stub again, we'll spot it by its pay date and each deposit amount, so nothing lands twice.",
          "This stub splits net pay across 2 deposits — each row below is one deposit. Tap the pencil on a row to change its account if needed.",
        ],
        text: """
          EMPLOYER: Acme Robotics Inc
          PAY DATE: 11/13/2026
          GROSS PAY $8,000.00
          NET PAY $6,000.00
          DIRECT DEPOSIT
          Checking ****1234 $4,500.00
          Savings ****5678 $1,500.00
          """)
    }

    private func paystubResult() -> DocumentImportResult {
      DocumentImportResult(
        kind: .paystub,
        rows: [row(13, "Acme Robotics Inc", -600_000, memo: "Net pay · gross $8,000.00")],
        checks: [
          StatementCheck(
            label: "Net pay is not more than gross pay",
            printedCents: 800_000, parsedCents: 600_000, matches: true)
        ],
        notes: ["If you import this stub again, we'll spot it by its pay date and net amount, so nothing lands twice."],
        text: "EMPLOYER: Acme Robotics Inc\nPAY DATE: 11/13/2026\nGROSS PAY $8,000.00\nNET PAY $6,000.00")
    }

    private func png(_ view: some View, width: CGFloat = 390, named name: String) throws {
      let renderer = ImageRenderer(content: view.frame(width: width))
      renderer.scale = 2
      guard let cgImage = renderer.cgImage else {
        XCTFail("ImageRenderer produced no image for \(name)")
        return
      }
      let rep = NSBitmapImageRep(cgImage: cgImage)
      guard let data = rep.representation(using: .png, properties: [:]) else {
        XCTFail("PNG encoding failed for \(name)")
        return
      }
      let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
        "dd-import-shots", isDirectory: true)
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      let url = dir.appendingPathComponent(name)
      try data.write(to: url)
      print("SCREENSHOT \(url.path)")
    }

    private func card(_ view: some View, background: Color) -> some View {
      view
        .padding(16)
        .background(background)
    }

    func testImportScreenshots() throws {
      guard ProcessInfo.processInfo.environment["DD_IMPORT_SHOTS"] == "1" else {
        throw XCTSkip("Set DD_IMPORT_SHOTS=1 to render PR proof shots.")
      }
      let ok = statementResult(mismatch: false)
      let bad = statementResult(mismatch: true)

      let checkingAccount = Account(
        kind: .banking, subtype: .checking, institutionName: "Acme Bank",
        nickname: "Checking")
      let savingsAccount = Account(
        kind: .banking, subtype: .savings, institutionName: "Acme Bank",
        nickname: "Savings")
      let split = paystubSplitResult(
        checkingAccountID: checkingAccount.id,
        savingsAccountID: savingsAccount.id)

      // Dark first: a light `preferredColorScheme` poisons later renders.
      try png(
        card(DocumentReconciliationPanel(result: ok), background: Color.black)
          .environment(\.colorScheme, .dark),
        named: "reconcile-dark.png")
      try png(
        card(DocumentReconciliationPanel(result: split), background: Color.black)
          .environment(\.colorScheme, .dark),
        named: "paystub-split-dark.png")
      try png(
        card(DocumentReconciliationPanel(result: ok), background: Color.white)
          .preferredColorScheme(.light),
        named: "reconcile-light.png")
      try png(
        card(DocumentReconciliationPanel(result: bad), background: Color.white)
          .preferredColorScheme(.light),
        named: "reconcile-mismatch-light.png")
      try png(
        card(
          DocumentReadTextDisclosure(text: ok.text),
          background: Color.white
        ).preferredColorScheme(.light),
        named: "read-text-light.png")
      try png(
        card(
          DocumentReadTextDisclosure(text: ok.text, expanded: true),
          background: Color.white
        ).preferredColorScheme(.light),
        named: "read-text-expanded-light.png")
      try png(
        card(DocumentReconciliationPanel(result: paystubResult()), background: Color.white)
          .preferredColorScheme(.light),
        named: "paystub-light.png")
      try png(
        card(DocumentReconciliationPanel(result: split), background: Color.white)
          .preferredColorScheme(.light),
        named: "paystub-split-light.png")
      // No ImportedRowEditSheet shot: ImageRenderer cannot render Form
      // controls offscreen (yellow placeholders), so the Fix sheet's
      // deposit-account picker has no screenshot proof here.
    }
  }
#endif
