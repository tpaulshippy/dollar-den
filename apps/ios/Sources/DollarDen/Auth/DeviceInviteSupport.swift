import Foundation

/// Pure, unit-testable state behind `DeviceEnrollmentView`'s invite polish
/// (lane: trust-invites). The view owns timers/network; everything
/// decidable here lives here so `DeviceInviteTests` covers it without a
/// host or a simulator:
///
/// - server-invite expiry: parse the worker's millis-ISO `expiresAt`,
///   render the absolute date + a live `23h 59m` countdown, detect expiry;
/// - the two-tap erase-and-switch gate: first tap on a *different*
///   household arms, second identical tap proceeds, any edit disarms;
/// - the two-device converge checklist: stable step ids + per-household
///   `UserDefaults` persistence.
public enum DeviceInviteSupport {
  // MARK: - Server-invite expiry

  /// Parse the worker's canonical millis-ISO `expiresAt`
  /// (`2026-12-08T12:34:56.789Z`). Accepts fractional and whole seconds.
  public static func parseExpiry(_ iso: String) -> Date? {
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = fractional.date(from: iso) { return date }
    return ISO8601DateFormatter().date(from: iso)
  }

  /// Whole seconds until `expiry` from `now`; `<= 0` means expired/used-up.
  public static func secondsRemaining(until expiry: Date, now: Date = Date()) -> Int {
    Int(expiry.timeIntervalSince(now).rounded(.down))
  }

  /// Live countdown copy: `23h 12m left` → `12m 03s left` → `Expired`.
  /// Hours collapse under an hour so the last stretch ticks every second.
  public static func countdownString(until expiry: Date, now: Date = Date()) -> String {
    let remaining = secondsRemaining(until: expiry, now: now)
    guard remaining > 0 else { return "Expired" }
    let hours = remaining / 3600
    let minutes = (remaining % 3600) / 60
    let seconds = remaining % 60
    if hours > 0 { return "\(hours)h \(minutes)m left" }
    return String(format: "%dm %02ds left", minutes, seconds)
  }

  /// Absolute expiry line under the code: `Expires Dec 8 at 2:34 PM`.
  public static func expiryString(for expiry: Date) -> String {
    "Expires \(expiryFormatter.string(from: expiry))"
  }

  private static let expiryFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateStyle = .medium
    formatter.timeStyle = .short
    return formatter
  }()

  /// Expiry state for display: an unparseable/absent expiry fails CLOSED
  /// (treated as expired) — the code is a single-use credential, so
  /// "unknown" must never render as still-valid.
  public static func isExpired(_ expiry: Date?, now: Date = Date()) -> Bool {
    guard let expiry else { return true }
    return secondsRemaining(until: expiry, now: now) <= 0
  }

  /// Minute-grained expiry copy for VoiceOver: the visual countdown ticks
  /// every second under an hour, which must never be spoken per-tick.
  /// `Expires Dec 8, 2026 at 2:34 PM, 23 hours 12 minutes left`.
  public static func voiceOverExpiry(for expiry: Date?, now: Date = Date()) -> String {
    guard let expiry, !isExpired(expiry, now: now) else { return "Expired" }
    let remaining = secondsRemaining(until: expiry, now: now)
    let hours = remaining / 3600
    let minutes = (remaining % 3600) / 60
    let left =
      hours > 0
      ? "\(hours) \(hours == 1 ? "hour" : "hours") \(minutes) \(minutes == 1 ? "minute" : "minutes") left"
      : minutes > 0
        ? "\(minutes) \(minutes == 1 ? "minute" : "minutes") left"
        : "less than a minute left"
    return "\(expiryString(for: expiry)), \(left)"
  }

  // MARK: - Two-tap erase-and-switch gate

  /// What a Join tap means. The view keeps `armedCode`; editing any code
  /// field clears it (disarms), and only an identical second tap proceeds.
  public enum JoinTap: Equatable {
    /// Same household (or none yet): join immediately.
    case proceed
    /// Different household, first tap: show the erase-and-switch warning.
    case armGate
    /// Different household, second tap with the identical code: erase + join.
    case confirmed
  }

  /// Decide a Join tap. `currentHouseholdId` is nil/empty before the first
  /// join (open claim: proceed). Secret-first Keychain ordering is enforced
  /// downstream in `HouseholdIdentity.acceptInvite`, never here.
  public static func evaluateJoinTap(
    candidate: String, candidateHouseholdId: String,
    currentHouseholdId: String?, armedCode: String?
  ) -> JoinTap {
    guard !currentHouseholdId.isNullOrEmpty, candidateHouseholdId != currentHouseholdId else {
      return .proceed
    }
    return armedCode == candidate ? .confirmed : .armGate
  }

  // MARK: - Two-device converge checklist

  /// Stable checklist steps shown under "Two-device checklist". Copy is
  /// instructional, not stateful — completion lives in `UserDefaults`.
  public struct ConvergeStep: Identifiable, Equatable {
    public var id: String
    public var title: String
    public var detail: String
  }

  public static let convergeSteps: [ConvergeStep] = [
    ConvergeStep(
      id: "host-code",
      title: "Host shows both codes",
      detail: "On this device: Show server code, then Mint fresh code for each joining device. A server code works once."),
    ConvergeStep(
      id: "joiner-joins",
      title: "Joiner pastes both codes and joins",
      detail: "The joining device pastes the invite code plus the server code. Joining a different household erases that device first (two-tap gate)."),
    ConvergeStep(
      id: "both-sync",
      title: "Both devices Sync now",
      detail: "Settings → Sync now on each device. The joiner should see the host's budget, not an empty one — if it still looks empty, tap Sync now again there."),
    ConvergeStep(
      id: "compare",
      title: "Compare totals out loud",
      detail: "Open the same month on both devices and compare the leftover. Matching totals mean the households converged."),
  ]

  public static func checklistKey(for householdId: String) -> String {
    "den.dollar.converge.\(householdId)"
  }

  /// Completed step ids for a household (persisted across launches).
  public static func completedSteps(
    for householdId: String, defaults: UserDefaults = .standard
  ) -> Set<String> {
    Set(defaults.stringArray(forKey: checklistKey(for: householdId)) ?? [])
  }

  public static func setStep(
    _ id: String, completed: Bool, for householdId: String,
    defaults: UserDefaults = .standard
  ) {
    var done = completedSteps(for: householdId, defaults: defaults)
    if completed { done.insert(id) } else { done.remove(id) }
    defaults.set(Array(done).sorted(), forKey: checklistKey(for: householdId))
  }

  public static func resetChecklist(
    for householdId: String, defaults: UserDefaults = .standard
  ) {
    defaults.removeObject(forKey: checklistKey(for: householdId))
  }
}

private extension Optional where Wrapped == String {
  var isNullOrEmpty: Bool { self?.isEmpty ?? true }
}
