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

  func testHoursNegativeCentsClampToZero() {
    // Refund-heavy totals never read as negative hours of work; the wage
    // gate is unchanged (nil/0 wage still means no wage).
    XCTAssertEqual(WorkHours.hours(cents: -4_800, hourlyWageCents: 2_000)!, 0, accuracy: 1e-9)
    XCTAssertEqual(WorkHours.formatted(cents: -4_800, hourlyWageCents: 2_000), "0.0h")
    XCTAssertEqual(
      WorkHours.costLine(label: "Spent", cents: -4_800, hourlyWageCents: 2_000),
      "Spent \(Money.string(cents: 0)) = 0.0h of work")
    XCTAssertNil(WorkHours.hours(cents: -4_800, hourlyWageCents: nil))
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

  func testDaySpendRefundDayClampsToZero() {
    // Cumulative [100, 50, 300]: the refund day clamps to $0 (not −50)
    // and the next day diffs from the refunded cumulative (300−50=250),
    // so the clamped daily spends still reconcile with the net curve.
    let days = SpendHeatmap.daySpend(curve: curve(cumulative: [100, 50, 300]))
    XCTAssertEqual(days, [100, 0, 250])
  }

  func testLevelsQuartileBuckets() {
    // Max day 700 → 100 (14%) = 1, 200 (29%) = 2, 700 = 4, 0 = 0.
    // (Unchanged under the unified TodayView thresholds: ≥25%→2 etc.)
    let levels = SpendHeatmap.levels(curve: curve(cumulative: [100, 300, 300, 1_000]))
    XCTAssertEqual(levels.map(\.day), [1, 2, 3, 4])
    XCTAssertEqual(levels.map(\.spend), [100, 200, 0, 700])
    XCTAssertEqual(levels.map(\.level), [1, 2, 0, 4])
  }

  func testLevelBoundariesAtQuartiles() {
    // Unified with TodayView.heatBucket: exactly 25% → 2, 50% → 3, 75% → 4
    // (just below each boundary stays in the previous bucket).
    XCTAssertEqual(SpendHeatmap.level(spend: 0, maxDay: 400), 0)
    XCTAssertEqual(SpendHeatmap.level(spend: 99, maxDay: 400), 1)
    XCTAssertEqual(SpendHeatmap.level(spend: 100, maxDay: 400), 2)
    XCTAssertEqual(SpendHeatmap.level(spend: 199, maxDay: 400), 2)
    XCTAssertEqual(SpendHeatmap.level(spend: 200, maxDay: 400), 3)
    XCTAssertEqual(SpendHeatmap.level(spend: 299, maxDay: 400), 3)
    XCTAssertEqual(SpendHeatmap.level(spend: 300, maxDay: 400), 4)
    XCTAssertEqual(SpendHeatmap.level(spend: 400, maxDay: 400), 4)
    XCTAssertEqual(SpendHeatmap.level(spend: 100, maxDay: 0), 0)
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

  func testQ1ExpungedFlipsAnswer() {
    // $950 categorized spend vs a $1,000 plan is within plan — until the
    // $80 expunged spend lands on top ($1,030 > $1,000 → over).
    let month = BudgetMonth(
      monthKey: "2026-12", plannedIncome: 150_000,
      groups: [CategoryGroup(
        name: "Everyday",
        categories: [
          BudgetCategory(name: "Groceries", planned: 60_000, spent: 50_000),
          BudgetCategory(name: "Fun", planned: 40_000, spent: 45_000),
        ])])
    let without = AwarenessQuiz.questions(month: month, transactions: [])
    XCTAssertEqual(
      without[0].options[without[0].correctIndex], "Yes, within plan")
    let withExpunged = AwarenessQuiz.questions(
      month: month, transactions: [], expungedUnassignedCents: 8_000)
    XCTAssertEqual(
      withExpunged[0].options[withExpunged[0].correctIndex], "No, over plan")
    XCTAssertTrue(withExpunged[0].prompt.contains(Money.string(cents: 103_000)))
    // The card's isWithinPlan uses the identical shared helper/formula.
    XCTAssertEqual(
      AwarenessQuiz.spentForPlan(
        month: month, transactions: [], expungedUnassignedCents: 8_000), 103_000)
    XCTAssertTrue(AwarenessQuiz.isWithinPlan(month: month, transactions: []))
    XCTAssertFalse(
      AwarenessQuiz.isWithinPlan(
        month: month, transactions: [], expungedUnassignedCents: 8_000))
  }

  func testQ2TieFallsBack() {
    // Top two distinct candidates tie on spent → no single biggest →
    // literacy fallback.
    let month = BudgetMonth(
      monthKey: "2026-12", plannedIncome: 100_000,
      groups: [CategoryGroup(
        name: "Everyday",
        categories: [
          BudgetCategory(name: "Alpha", planned: 10_000, spent: 10_000),
          BudgetCategory(name: "Beta", planned: 10_000, spent: 10_000),
        ])])
    let questions = AwarenessQuiz.questions(month: month, transactions: [])
    XCTAssertTrue(questions[0].prompt.contains("Every dollar"))
  }

  func testQ2AllZeroFallsBack() {
    let month = BudgetMonth(
      monthKey: "2026-12", plannedIncome: 100_000,
      groups: [CategoryGroup(
        name: "Everyday",
        categories: [
          BudgetCategory(name: "Alpha", planned: 10_000, spent: 0),
          BudgetCategory(name: "Beta", planned: 10_000, spent: 0),
        ])])
    let questions = AwarenessQuiz.questions(month: month, transactions: [])
    XCTAssertTrue(questions[0].prompt.contains("Every dollar"))
  }

  func testQ2ExcludesHiddenCategories() {
    // A hidden category is collapsed out of the main Budget flow; it must
    // not become Q2's "biggest" answer even with the largest spend.
    let month = BudgetMonth(
      monthKey: "2026-12", plannedIncome: 200_000,
      groups: [CategoryGroup(
        name: "Everyday",
        categories: [
          BudgetCategory(name: "HiddenBig", planned: 10_000, spent: 99_000, isHidden: true),
          BudgetCategory(name: "Alpha", planned: 10_000, spent: 9_000),
          BudgetCategory(name: "Beta", planned: 10_000, spent: 1_000),
        ])])
    let questions = AwarenessQuiz.questions(month: month, transactions: [])
    XCTAssertEqual(questions[1].prompt, "Which category spent the most this month?")
    XCTAssertFalse(questions[1].options.contains("HiddenBig"))
    XCTAssertTrue(questions[1].options[questions[1].correctIndex].contains("Alpha"))
  }

  func testQ2DedupsNormalizedNamesBeforeLimit() {
    // Dedup is trim+casefold BEFORE the 3-option limit: the " apple "
    // duplicate must not eat a slot — Cherry still makes the option set.
    let month = BudgetMonth(
      monthKey: "2026-12", plannedIncome: 200_000,
      groups: [CategoryGroup(
        name: "Everyday",
        categories: [
          BudgetCategory(name: "Apple", planned: 10_000, spent: 50_000),
          BudgetCategory(name: " apple ", planned: 10_000, spent: 40_000),
          BudgetCategory(name: "Banana", planned: 10_000, spent: 30_000),
          BudgetCategory(name: "Cherry", planned: 10_000, spent: 20_000),
        ])])
    let questions = AwarenessQuiz.questions(month: month, transactions: [])
    let options = questions[1].options
    XCTAssertEqual(options.count, 3)
    XCTAssertEqual(Set(options).count, 3)
    XCTAssertTrue(options.contains("Cherry"))
    let normalized = Set(options.map {
      $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    })
    XCTAssertEqual(normalized.count, 3)
    XCTAssertTrue(questions[1].options[questions[1].correctIndex].contains("Apple"))
  }

  func testQ3DistractorsOneBelowOneAboveAcrossMonths() {
    // Across seeds/months Q3 always offers the correct left amount plus
    // exactly one distractor below it and one above it, all distinct.
    let left = 100_000  // plannedIncome 200_000 − totalPlanned 100_000
    let belowOptions = [1_000, 3_000, 5_000].map { Money.string(cents: left - $0) }
    let aboveOptions = [1_000, 2_500, 5_000].map { Money.string(cents: left + $0) }
    for key in ["2026-01", "2026-03", "2026-06", "2026-12", "2027-01", "2025-11"] {
      let month = BudgetMonth(
        monthKey: key, plannedIncome: 200_000,
        groups: [CategoryGroup(
          name: "Everyday",
          categories: [
            BudgetCategory(name: "Groceries", planned: 60_000, spent: 40_000),
            BudgetCategory(name: "Fun", planned: 30_000, spent: 10_000),
            BudgetCategory(name: "Transit", planned: 10_000, spent: 5_000),
          ])])
      let q3 = AwarenessQuiz.questions(month: month, transactions: [])[2]
      XCTAssertEqual(q3.options.count, 3, key)
      XCTAssertEqual(Set(q3.options).count, 3, key)
      XCTAssertEqual(q3.options[q3.correctIndex], Money.string(cents: left), key)
      XCTAssertEqual(
        q3.options.filter { belowOptions.contains($0) }.count, 1, key)
      XCTAssertEqual(
        q3.options.filter { aboveOptions.contains($0) }.count, 1, key)
    }
  }

  // MARK: - Streak

  func testNextStreakSteps() {
    // PIN CHANGE (Pass B coherent monthly rule): only a pass for the
    // current month counts; a failure no longer resets (it changes
    // nothing) — the old "below 2 resets to 0" pin is superseded.
    // First pass starts the streak; best tracks.
    let first = AwarenessQuiz.nextStreak(
      current: 0, best: 0, lastPassMonth: nil, countedMonths: [],
      monthKey: "2026-12", correct: 3, currentMonthKey: "2026-12")
    XCTAssertEqual(first.streak, 1)
    XCTAssertEqual(first.best, 1)
    XCTAssertEqual(first.lastPassMonth, "2026-12")
    XCTAssertEqual(first.countedMonths, ["2026-12"])
    // Same-month replay doesn't double-count — and a bad replay can't wipe it.
    let replay = AwarenessQuiz.nextStreak(
      current: 1, best: 1, lastPassMonth: "2026-12", countedMonths: ["2026-12"],
      monthKey: "2026-12", correct: 3, currentMonthKey: "2026-12")
    XCTAssertEqual(replay.streak, 1)
    let badReplay = AwarenessQuiz.nextStreak(
      current: 1, best: 1, lastPassMonth: "2026-12", countedMonths: ["2026-12"],
      monthKey: "2026-12", correct: 0, currentMonthKey: "2026-12")
    XCTAssertEqual(badReplay.streak, 1)
    XCTAssertEqual(badReplay.best, 1)
    // Consecutive new month extends.
    let extend = AwarenessQuiz.nextStreak(
      current: 2, best: 2, lastPassMonth: "2026-11", countedMonths: ["2026-11"],
      monthKey: "2026-12", correct: 2, currentMonthKey: "2026-12")
    XCTAssertEqual(extend.streak, 3)
    XCTAssertEqual(extend.best, 3)
    // Failure for the current month: NO reset, NO consume — unchanged.
    let fail = AwarenessQuiz.nextStreak(
      current: 3, best: 3, lastPassMonth: "2026-11", countedMonths: ["2026-11"],
      monthKey: "2026-12", correct: 1, currentMonthKey: "2026-12")
    XCTAssertEqual(fail.streak, 3)
    XCTAssertEqual(fail.best, 3)
    XCTAssertEqual(fail.lastPassMonth, "2026-11")
    XCTAssertEqual(fail.countedMonths, ["2026-11"])
  }

  func testNextStreakConsecutiveDecToJan() {
    XCTAssertEqual(AwarenessQuiz.predecessor(monthKey: "2027-01"), "2026-12")
    XCTAssertEqual(AwarenessQuiz.predecessor(monthKey: "2026-12"), "2026-11")
    let next = AwarenessQuiz.nextStreak(
      current: 4, best: 4, lastPassMonth: "2026-12", countedMonths: ["2026-12"],
      monthKey: "2027-01", correct: 3, currentMonthKey: "2027-01")
    XCTAssertEqual(next.streak, 5)
    XCTAssertEqual(next.best, 5)
    XCTAssertEqual(next.lastPassMonth, "2027-01")
  }

  func testNextStreakGapResetsToOne() {
    // Last pass was October, December pass is not consecutive → run of 1
    // (best retained).
    let next = AwarenessQuiz.nextStreak(
      current: 4, best: 4, lastPassMonth: "2026-10", countedMonths: ["2026-10"],
      monthKey: "2026-12", correct: 3, currentMonthKey: "2026-12")
    XCTAssertEqual(next.streak, 1)
    XCTAssertEqual(next.best, 4)
    XCTAssertEqual(next.countedMonths, ["2026-10", "2026-12"])
  }

  func testNextStreakFailThenPassSameMonthExtends() {
    // A failed December attempt neither resets nor consumes December, so
    // the later December pass still extends from November (not reset to 1).
    let failed = AwarenessQuiz.nextStreak(
      current: 2, best: 2, lastPassMonth: "2026-11", countedMonths: ["2026-11"],
      monthKey: "2026-12", correct: 0, currentMonthKey: "2026-12")
    XCTAssertEqual(failed.streak, 2)
    XCTAssertEqual(failed.countedMonths, ["2026-11"])
    let passed = AwarenessQuiz.nextStreak(
      current: failed.streak, best: failed.best,
      lastPassMonth: failed.lastPassMonth, countedMonths: failed.countedMonths,
      monthKey: "2026-12", correct: 2, currentMonthKey: "2026-12")
    XCTAssertEqual(passed.streak, 3)
    XCTAssertEqual(passed.best, 3)
    XCTAssertEqual(passed.countedMonths, ["2026-11", "2026-12"])
  }

  func testNextStreakCountedMonthReplayNoOp() {
    // Already-counted month: no change regardless of score or order.
    let replayCurrent = AwarenessQuiz.nextStreak(
      current: 2, best: 2, lastPassMonth: "2026-12",
      countedMonths: ["2026-11", "2026-12"],
      monthKey: "2026-12", correct: 3, currentMonthKey: "2026-12")
    XCTAssertEqual(replayCurrent.streak, 2)
    XCTAssertEqual(replayCurrent.countedMonths, ["2026-11", "2026-12"])
    // Revisiting the older counted month (as if it were current) also no-ops.
    let replayOld = AwarenessQuiz.nextStreak(
      current: 2, best: 2, lastPassMonth: "2026-12",
      countedMonths: ["2026-11", "2026-12"],
      monthKey: "2026-11", correct: 3, currentMonthKey: "2026-11")
    XCTAssertEqual(replayOld.streak, 2)
    XCTAssertEqual(replayOld.lastPassMonth, "2026-12")
    XCTAssertEqual(replayOld.countedMonths, ["2026-11", "2026-12"])
  }

  func testNextStreakNonCurrentMonthDoesNotCount() {
    // A pass for a month that is not the current month changes nothing.
    let next = AwarenessQuiz.nextStreak(
      current: 2, best: 2, lastPassMonth: "2026-11", countedMonths: ["2026-11"],
      monthKey: "2026-12", correct: 3, currentMonthKey: "2027-01")
    XCTAssertEqual(next.streak, 2)
    XCTAssertEqual(next.best, 2)
    XCTAssertEqual(next.countedMonths, ["2026-11"])
  }

  func testPredecessorAndMalformedMonthKeys() {
    XCTAssertEqual(AwarenessQuiz.predecessor(monthKey: "2026-03"), "2026-02")
    XCTAssertEqual(AwarenessQuiz.predecessor(of: "2027-01"), "2026-12")
    for bad in ["garbage", "", "2026-13", "2026-00", "2026/12", "2026-12-01", "26-12", "2026-1"] {
      XCTAssertNil(AwarenessQuiz.predecessor(monthKey: bad), bad)
    }
    // Malformed (but matching) current month: no extension, no crash —
    // the pass starts a fresh run at 1 rather than extending.
    let next = AwarenessQuiz.nextStreak(
      current: 5, best: 5, lastPassMonth: "2026-11", countedMonths: ["2026-11"],
      monthKey: "garbage", correct: 3, currentMonthKey: "garbage")
    XCTAssertEqual(next.streak, 1)
    XCTAssertEqual(next.best, 5)
    XCTAssertTrue(next.countedMonths.contains("garbage"))
  }

  func testEffectiveCurrentLiveWindow() {
    // Live while last pass is the current month or its predecessor.
    XCTAssertEqual(
      AwarenessQuiz.effectiveCurrent(
        current: 3, lastPassMonth: "2026-12", currentMonthKey: "2026-12"), 3)
    XCTAssertEqual(
      AwarenessQuiz.effectiveCurrent(
        current: 3, lastPassMonth: "2026-12", currentMonthKey: "2027-01"), 3)
    XCTAssertEqual(
      AwarenessQuiz.effectiveCurrent(
        current: 3, lastPassMonth: "2026-12", currentMonthKey: "2027-02"), 0)
    XCTAssertEqual(
      AwarenessQuiz.effectiveCurrent(
        current: 3, lastPassMonth: nil, currentMonthKey: "2026-12"), 0)
    // State-taking form (the header wiring) agrees.
    let state = AwarenessQuiz.StreakState(
      current: 3, best: 5, lastPassMonth: "2026-12", countedMonths: ["2026-12"])
    XCTAssertEqual(
      AwarenessQuiz.effectiveCurrent(state: state, currentMonthKey: "2027-01"), 3)
    XCTAssertEqual(
      AwarenessQuiz.effectiveCurrent(state: state, currentMonthKey: "2027-02"), 0)
    // Loaded/current values clamp to 0...100000.
    XCTAssertEqual(
      AwarenessQuiz.effectiveCurrent(
        current: 200_000, lastPassMonth: "2026-12", currentMonthKey: "2026-12"),
      100_000)
  }

  func testNextStreakCapsCountedMonthsTo36() {
    // 36 counted months ending 2026-11; a December pass keeps only the
    // most recent 36 (oldest dropped).
    var counted: [String] = []
    var year = 2023
    var month = 12
    for _ in 0..<36 {
      counted.append(String(format: "%04d-%02d", year, month))
      month += 1
      if month > 12 { month = 1; year += 1 }
    }
    // counted now spans 2023-12...2026-11 in generation order.
    let next = AwarenessQuiz.nextStreak(
      current: 36, best: 36, lastPassMonth: "2026-11",
      countedMonths: Array(counted.sorted()),
      monthKey: "2026-12", correct: 3, currentMonthKey: "2026-12")
    XCTAssertEqual(next.streak, 37)
    XCTAssertEqual(next.countedMonths.count, 36)
    XCTAssertTrue(next.countedMonths.contains("2026-12"))
    XCTAssertFalse(next.countedMonths.contains(counted.min() ?? ""))
    XCTAssertEqual(next.countedMonths, next.countedMonths.sorted())
  }

  func testRecordCompletionPersists() {
    let defaults = UserDefaults(suiteName: "dd.quiztest.\(UUID().uuidString)")!
    defer { defaults.removeSuite() }
    // Non-current month pass: no persisted change at all.
    let tooEarly = AwarenessQuiz.recordCompletion(
      monthKey: "2026-11", correct: 3, currentMonthKey: "2026-12", defaults: defaults)
    XCTAssertEqual(tooEarly.streak, 0)
    XCTAssertNil(defaults.stringArray(forKey: AwarenessQuiz.countedMonthsKey()))
    XCTAssertNil(defaults.string(forKey: AwarenessQuiz.lastMonthKey()))
    // Current-month pass counts and persists countedMonths + lastMonth.
    let first = AwarenessQuiz.recordCompletion(
      monthKey: "2026-12", correct: 3, currentMonthKey: "2026-12", defaults: defaults)
    XCTAssertEqual(first.streak, 1)
    XCTAssertEqual(first.best, 1)
    XCTAssertEqual(first.lastPassMonth, "2026-12")
    XCTAssertEqual(first.countedMonths, ["2026-12"])
    XCTAssertEqual(
      defaults.stringArray(forKey: AwarenessQuiz.countedMonthsKey()), ["2026-12"])
    // Replay same month: no double count.
    let replay = AwarenessQuiz.recordCompletion(
      monthKey: "2026-12", correct: 3, currentMonthKey: "2026-12", defaults: defaults)
    XCTAssertEqual(replay.streak, 1)
    // PIN CHANGE: a January failure no longer resets the streak (old pin
    // expected 0) — it persists nothing, December's run survives.
    let fail = AwarenessQuiz.recordCompletion(
      monthKey: "2027-01", correct: 0, currentMonthKey: "2027-01", defaults: defaults)
    XCTAssertEqual(fail.streak, 1)
    XCTAssertEqual(fail.best, 1)
    XCTAssertEqual(fail.countedMonths, ["2026-12"])
    // The eventual January pass extends consecutively from December.
    let january = AwarenessQuiz.recordCompletion(
      monthKey: "2027-01", correct: 3, currentMonthKey: "2027-01", defaults: defaults)
    XCTAssertEqual(january.streak, 2)
    XCTAssertEqual(january.best, 2)
    XCTAssertEqual(january.countedMonths, ["2026-12", "2027-01"])
    // Gap (no February pass): a March pass restarts at 1, best retained.
    let march = AwarenessQuiz.recordCompletion(
      monthKey: "2027-03", correct: 3, currentMonthKey: "2027-03", defaults: defaults)
    XCTAssertEqual(march.streak, 1)
    XCTAssertEqual(march.best, 2)
    XCTAssertEqual(march.lastPassMonth, "2027-03")
    // Loaded state round-trips the persisted values.
    let loaded = AwarenessQuiz.loadStreak(defaults: defaults)
    XCTAssertEqual(loaded.streak, 1)
    XCTAssertEqual(loaded.best, 2)
    XCTAssertEqual(loaded.lastMonth, "2027-03")
    XCTAssertEqual(loaded.countedMonths, ["2026-12", "2027-01", "2027-03"])
  }

  func testRecordCompletionBackwardCompatLastMonth() {
    let defaults = UserDefaults(suiteName: "dd.quiztest.\(UUID().uuidString)")!
    defer { defaults.removeSuite() }
    // Pre-countedMonths install: only streak/best/lastMonth are stored.
    // Loaded values clamp to 0...100000.
    defaults.set(250_000, forKey: AwarenessQuiz.streakKey())
    defaults.set(-5, forKey: AwarenessQuiz.bestKey())
    defaults.set("2026-11", forKey: AwarenessQuiz.lastMonthKey())
    let loaded = AwarenessQuiz.loadStreak(defaults: defaults)
    XCTAssertEqual(loaded.streak, 100_000)
    XCTAssertEqual(loaded.best, 0)
    XCTAssertEqual(loaded.lastMonth, "2026-11")
    // lastMonth is treated as counted.
    XCTAssertEqual(loaded.countedMonths, ["2026-11"])
    // Replay of that counted month (as current) is a no-op.
    let replay = AwarenessQuiz.recordCompletion(
      monthKey: "2026-11", correct: 3, currentMonthKey: "2026-11", defaults: defaults)
    XCTAssertEqual(replay.streak, 100_000)
    XCTAssertEqual(replay.countedMonths, ["2026-11"])
    // A consecutive December pass extends (saturating at the cap) and now
    // persists the countedMonths list.
    let december = AwarenessQuiz.recordCompletion(
      monthKey: "2026-12", correct: 3, currentMonthKey: "2026-12", defaults: defaults)
    XCTAssertEqual(december.streak, 100_000)
    XCTAssertEqual(december.countedMonths, ["2026-11", "2026-12"])
    XCTAssertEqual(
      defaults.stringArray(forKey: AwarenessQuiz.countedMonthsKey()),
      ["2026-11", "2026-12"])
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
    for key in [AwarenessQuiz.streakKey(), AwarenessQuiz.bestKey(), AwarenessQuiz.lastMonthKey(), AwarenessQuiz.countedMonthsKey(), WorkHours.wageKey(), WorkHours.enabledKey()] {
      removeObject(forKey: key)
    }
  }
}
