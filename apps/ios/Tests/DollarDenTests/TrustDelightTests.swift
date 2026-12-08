import Foundation
import XCTest

@testable import DollarDen

/// Lane G (trust-delight) parity tests: work-hours math, heatmap bucketing,
/// and quiz scoring/streaks are pure and pinned here. No store, no UI.
final class TrustDelightTests: XCTestCase {
  // MARK: - Work hours

  func testHoursMathExample() {
    // "this = 2.4h": $48.00 at $20/h.
    XCTAssertEqual(WorkHours.hours(cents: 4_800, hourlyWageCents: 2_000)!, 2.4, accuracy: 1e-9)
    XCTAssertEqual(WorkHours.formatted(cents: 4_800, hourlyWageCents: 2_000), "2.4h")
    XCTAssertEqual(
      WorkHours.costLine(label: "Spent", cents: 4_800, hourlyWageCents: 2_000),
      "Spent \(Money.string(cents: 4_800)) = 2.4h of work")
  }

  func testHoursMissingWageNeverDivides() {
    XCTAssertNil(WorkHours.hours(cents: 1_000, hourlyWageCents: nil))
    XCTAssertNil(WorkHours.hours(cents: 1_000, hourlyWageCents: 0))
    XCTAssertNil(WorkHours.hours(cents: 1_000, hourlyWageCents: -500))
    XCTAssertEqual(WorkHours.formatted(cents: 1_000, hourlyWageCents: nil), "—")
    XCTAssertNil(WorkHours.costLine(label: "Spent", cents: 1_000, hourlyWageCents: nil))
  }

  func testHoursZeroSpendIsZero() {
    XCTAssertEqual(WorkHours.hours(cents: 0, hourlyWageCents: 2_000)!, 0, accuracy: 1e-9)
    XCTAssertEqual(WorkHours.formatted(cents: 0, hourlyWageCents: 2_000), "0.0h")
  }

  func testWagePersistenceRoundTrip() {
    let defaults = UserDefaults(suiteName: "dd.wagetest.\(UUID().uuidString)")!
    defer { defaults.removeSuite() }
    XCTAssertNil(WorkHours.loadWageCents(defaults: defaults))
    WorkHours.saveWageCents(2_000, defaults: defaults)
    XCTAssertEqual(WorkHours.loadWageCents(defaults: defaults), 2_000)
    XCTAssertFalse(WorkHours.loadEnabled(defaults: defaults))
    WorkHours.saveEnabled(true, defaults: defaults)
    XCTAssertTrue(WorkHours.loadEnabled(defaults: defaults))
    WorkHours.saveWageCents(nil, defaults: defaults)
    XCTAssertNil(WorkHours.loadWageCents(defaults: defaults))
    defaults.removeSuite()
  }

  // MARK: - Heatmap bucketing

  private func curve(cumulative: [Int]) -> [PacePoint] {
    cumulative.enumerated().map { i, total in
      PacePoint(day: i + 1, spentCumulative: total, paceCumulative: 0, daysInMonth: cumulative.count)
    }
  }

  func testDaySpendDiffsCumulativeCurve() {
    let days = SpendHeatmap.daySpend(curve: curve(cumulative: [100, 300, 300, 1_000]))
    XCTAssertEqual(days, [100, 200, 0, 700])
  }

  func testLevelsQuartileBuckets() {
    // Max day 700 → 100 (14%) = 1, 200 (29%) = 2, 700 = 4, 0 = 0.
    let levels = SpendHeatmap.levels(curve: curve(cumulative: [100, 300, 300, 1_000]))
    XCTAssertEqual(levels.map(\.day), [1, 2, 3, 4])
    XCTAssertEqual(levels.map(\.spend), [100, 200, 0, 700])
    XCTAssertEqual(levels.map(\.level), [1, 2, 0, 4])
  }

  func testLevelsEmptyMonthAllZero() {
    let levels = SpendHeatmap.levels(curve: curve(cumulative: [0, 0, 0]))
    XCTAssertTrue(levels.allSatisfy { $0.level == 0 && $0.spend == 0 })
  }

  func testLevelsSingleHotDay() {
    let levels = SpendHeatmap.levels(curve: curve(cumulative: [0, 0, 5_000]))
    XCTAssertEqual(levels.map(\.level), [0, 0, 4])
  }

  func testLeadingBlanksDecember2026() {
    // Dec 1 2026 is a Tuesday; Sunday-start grid → 2 blanks.
    var calendar = Calendar(identifier: .gregorian)
    calendar.firstWeekday = 1
    XCTAssertEqual(SpendHeatmapCard.leadingBlanks(monthKey: "2026-12", calendar: calendar), 2)
  }

  // MARK: - Quiz scoring

  private func quizMonth() -> (BudgetMonth, [BudgetTransaction]) {
    let a = BudgetCategory(name: "Groceries", planned: 60_000, spent: 40_000)
    let b = BudgetCategory(name: "Fun", planned: 30_000, spent: 10_000)
    let c = BudgetCategory(name: "Transit", planned: 10_000, spent: 5_000)
    let month = BudgetMonth(
      monthKey: "2026-12", plannedIncome: 200_000,
      groups: [CategoryGroup(name: "Everyday", categories: [a, b, c])])
    return (month, [])
  }

  func testQuestionsAreThreeAndCorrectIndexesResolve() {
    let (month, txs) = quizMonth()
    let questions = AwarenessQuiz.questions(month: month, transactions: txs)
    XCTAssertEqual(questions.count, 3)
    for q in questions {
      XCTAssertTrue((0 ..< q.options.count).contains(q.correctIndex), "Q\(q.id) index out of range")
    }
    // Correct answers score 3 regardless of rotation.
    let answers = questions.map { Optional($0.correctIndex) }
    XCTAssertEqual(AwarenessQuiz.score(questions: questions, answers: answers), 3)
    // Q2 names the biggest category.
    XCTAssertTrue(questions[1].options[questions[1].correctIndex].contains("Groceries"))
    // Q3 names the ready-to-place amount (plannedIncome − planned).
    XCTAssertEqual(
      questions[2].options[questions[2].correctIndex],
      Money.string(cents: 200_000 - 100_000))
  }

  func testScorePartialAndMissing() {
    let (month, txs) = quizMonth()
    let questions = AwarenessQuiz.questions(month: month, transactions: txs)
    let wrong = questions.map { q in (q.correctIndex + 1) % q.options.count }
    XCTAssertEqual(AwarenessQuiz.score(questions: questions, answers: wrong.map { Optional($0) }), 0)
    var mixed: [Int?] = [questions[0].correctIndex, nil, 99]
    XCTAssertEqual(AwarenessQuiz.score(questions: questions, answers: mixed), 1)
    mixed = [nil, nil, nil]
    XCTAssertEqual(AwarenessQuiz.score(questions: questions, answers: mixed), 0)
  }

  func testFallbackForThinMonths() {
    let month = BudgetMonth(monthKey: "2026-12")
    let questions = AwarenessQuiz.questions(month: month, transactions: [])
    XCTAssertEqual(questions.count, 3)
    XCTAssertEqual(
      AwarenessQuiz.score(
        questions: questions,
        answers: questions.map { Optional($0.correctIndex) }), 3)
  }

  func testDuplicateCategoryNamesFallBack() {
    // Identical Q2 options (right tap, wrong twin) are worse than the
    // literacy fallback.
    let month = BudgetMonth(
      monthKey: "2026-12", plannedIncome: 100_000,
      groups: [CategoryGroup(
        name: "Everyday",
        categories: [
          BudgetCategory(name: "Same", planned: 10_000, spent: 9_000),
          BudgetCategory(name: "Same", planned: 10_000, spent: 1_000),
        ])])
    let questions = AwarenessQuiz.questions(month: month, transactions: [])
    XCTAssertEqual(questions.map(\.id), [0, 1, 2])
    XCTAssertTrue(questions[0].prompt.contains("Every dollar"))
    // Distinct names keep the month-aware set with unique Q2 options.
    let distinct = BudgetMonth(
      monthKey: "2026-12", plannedIncome: 100_000,
      groups: [CategoryGroup(
        name: "Everyday",
        categories: [
          BudgetCategory(name: "Alpha", planned: 10_000, spent: 9_000),
          BudgetCategory(name: "Beta", planned: 10_000, spent: 1_000),
        ])])
    let monthAware = AwarenessQuiz.questions(month: distinct, transactions: [])
    XCTAssertEqual(Set(monthAware[1].options).count, monthAware[1].options.count)
  }

  // MARK: - Streak

  func testNextStreakSteps() {
    // First pass starts the streak; best tracks.
    XCTAssertEqual(
      AwarenessQuiz.nextStreak(current: 0, best: 0, lastMonth: nil, monthKey: "2026-12", correct: 3).streak, 1)
    // Same-month replay doesn't double-count — and a bad replay can't wipe it.
    let replay = AwarenessQuiz.nextStreak(
      current: 2, best: 2, lastMonth: "2026-12", monthKey: "2026-12", correct: 3)
    XCTAssertEqual(replay.streak, 2)
    let badReplay = AwarenessQuiz.nextStreak(
      current: 2, best: 2, lastMonth: "2026-12", monthKey: "2026-12", correct: 0)
    XCTAssertEqual(badReplay.streak, 2)
    XCTAssertEqual(badReplay.best, 2)
    // New month extends.
    let extend = AwarenessQuiz.nextStreak(
      current: 2, best: 2, lastMonth: "2026-11", monthKey: "2026-12", correct: 2)
    XCTAssertEqual(extend.streak, 3)
    XCTAssertEqual(extend.best, 3)
    // Below 2 resets but keeps best.
    let reset = AwarenessQuiz.nextStreak(
      current: 3, best: 3, lastMonth: "2026-11", monthKey: "2026-12", correct: 1)
    XCTAssertEqual(reset.streak, 0)
    XCTAssertEqual(reset.best, 3)
  }

  func testRecordCompletionPersists() {
    let defaults = UserDefaults(suiteName: "dd.quiztest.\(UUID().uuidString)")!
    defer { defaults.removeSuite() }
    let first = AwarenessQuiz.recordCompletion(monthKey: "2026-12", correct: 3, defaults: defaults)
    XCTAssertEqual(first.streak, 1)
    XCTAssertEqual(first.best, 1)
    // Replay same month: no double count.
    let replay = AwarenessQuiz.recordCompletion(monthKey: "2026-12", correct: 3, defaults: defaults)
    XCTAssertEqual(replay.streak, 1)
    // Fail resets.
    let fail = AwarenessQuiz.recordCompletion(monthKey: "2027-01", correct: 0, defaults: defaults)
    XCTAssertEqual(fail.streak, 0)
    XCTAssertEqual(fail.best, 1)
  }

  // MARK: - Confetti determinism

  func testConfettiPiecesStableAndBounded() {
    let a = ConfettiBurst.pieces(seed: 7, count: 24)
    let b = ConfettiBurst.pieces(seed: 7, count: 24)
    XCTAssertEqual(a.count, 24)
    XCTAssertEqual(a.map(\.dx), b.map(\.dx))
    XCTAssertEqual(a.map(\.dy), b.map(\.dy))
    XCTAssertTrue(a.allSatisfy { abs($0.dx) <= 1 && abs($0.dy) <= 1 })
  }

  func testRotationSeedStableAcrossCalls() {
    // `String.hashValue` is per-process random; the FNV-1a seed must not be.
    let s1 = AwarenessQuiz.rotationSeed(monthKey: "2026-12")
    let s2 = AwarenessQuiz.rotationSeed(monthKey: "2026-12")
    XCTAssertEqual(s1, s2)
    XCTAssertNotEqual(
      AwarenessQuiz.rotationSeed(monthKey: "2026-12"),
      AwarenessQuiz.rotationSeed(monthKey: "2027-01"))
  }
}

private extension UserDefaults {
  /// Remove the whole throwaway suite (test-only cleanup).
  func removeSuite() {
    removePersistentDomain(forName: "dd.test.cleanup-never-matches")
    for key in [AwarenessQuiz.streakKey(), AwarenessQuiz.bestKey(), AwarenessQuiz.lastMonthKey(), WorkHours.wageKey(), WorkHours.enabledKey()] {
      removeObject(forKey: key)
    }
  }
}
