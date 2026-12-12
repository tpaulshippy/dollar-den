#if SWIFT_PACKAGE
  // SwiftPM builds the app as a separate `DollarDenApp` module depending on
  // the `DollarDen` library, so the import is required there. The Xcode
  // project compiles both directories into the single `DollarDen` app
  // target, where importing the own module warns — hence conditional.
  import DollarDen
#endif
import Foundation
import SwiftUI
#if canImport(UserNotifications)
  import UserNotifications
#endif

#if canImport(CryptoKit)
  import CryptoKit
#endif

/// App entry. Works in light + dark mode via system color scheme (no custom
/// appearance code — all views use semantic colors).
///
/// Store scoping + lifecycle (this file owns both):
/// - keep-cooking style: there is NO username/password gate. On launch the
///   app ensures a local identity (`householdID`) and opens straight to the
///   budget. QR enrollment in Settings → Devices is the only "login".
/// - Budget/outbox files live under `Documents/<householdID>/`, where
///   `householdID` is the local household identifier (sanitized for the
///   filesystem via `HouseholdPaths`).
/// - The `SessionManager` is retained ONLY for legacy JWT sync: its
///   `tokenProvider` may be nil (offline-capable — sync surfaces an error
///   but the budget works).
/// - Switching households (QR join) swaps in fresh stores for the new
///   identity. The previous household's files stay on disk untouched.
///   (Existing installs that stored `budget-*.json`/`outbox.json` at the
///   Documents top level from the pre-release skeleton start fresh under
///   their household directory; no migration — nothing shipped.)
/// - The signed-out placeholder `Documents/__signedOut/` is retained only
///   for the `directory(for: nil)` mapping; the UI never routes there for
///   edits — the app opens its household after the brief "Preparing your
///   Den…" spinner, and a failed first identity mint keeps the UI unready
///   with an error + Retry instead of opening the placeholder.
/// - The visible month follows `MonthKey.current`: when the scene returns to
///   active after a month rollover, the budget store is rebuilt for the new
///   key. The outbox is account-wide (not per-month) and survives the
///   rollover. After every rebuild the deferred queue for the new month is
///   replayed.
/// - The single shared `SyncEngine` is created here (its since/merkle cursor
///   persists per account via UserDefaults — see `SyncEngine`) and injected
///   down the hierarchy with `\.syncEngine`; `SettingsView` uses the injected
///   engine instead of minting one per tap.
@main
public struct DollarDenApp: App {
  #if os(iOS)
    @UIApplicationDelegateAdaptor(QuickActionDelegate.self) private var quickActionDelegate
  #endif
  @StateObject private var session: SessionManager
  @State private var householdID: String
  @State private var ready = false
  @State private var identityError: String?
  @State private var monthKey: String
  @State private var outbox: OutboxStore
  @State private var store: BudgetStore
  @State private var engine: SyncEngine
  @State private var coordinator: MonthStore
  /// Lane-F opt-in app lock (default OFF). Owned here so the gate wraps the
  /// whole UI and the same instance reaches Settings.
  @StateObject private var appLock: AppLock.Store
  @Environment(\.scenePhase) private var scenePhase

  /// UserDefaults key for the local household identifier. Canonical key lives
  /// in `HouseholdIdentity.householdIDKey`; the legacy lane-B key below is
  /// only read once to migrate installs created before that type landed.
  static let householdDefaultsKey = "den.dollar.householdID"

  /// Best-known household ID without ensuring (init path, nonisolated).
  /// Never mints; empty when no identity exists yet (the `.task` mints and
  /// rebuilds — init stays empty so no `local-<hash>` directory is ever
  /// created).
  static func currentHouseholdID() -> String {
    if let stored = HouseholdIdentity.storedHouseholdId, !stored.isEmpty {
      return stored
    }
    if let legacy = UserDefaults.standard.string(forKey: householdDefaultsKey),
      !legacy.isEmpty, UUID(uuidString: legacy) != nil
    {
      return legacy
    }
    return ""
  }

  /// Ensure a local identity exists: persist the household ID and ensure both
  /// the household secret and the E2E file key exist for it (generate on
  /// first launch; no-ops afterwards). Never throws — failures leave the
  /// previous state in place and the UI still opens (offline-capable).
  /// Creates NO directories (the rebuild owns directory creation).
  @MainActor static func ensureLocalIdentity() throws -> String {
    // One-time migration: lane-B installs stored the household under the
    // legacy key; adopt it as the canonical identity before ensuring.
    if HouseholdIdentity.storedHouseholdId == nil,
      let legacy = UserDefaults.standard.string(forKey: householdDefaultsKey),
      !legacy.isEmpty
    {
      if UUID(uuidString: legacy) != nil {
        UserDefaults.standard.set(legacy, forKey: HouseholdIdentity.householdIDKey)
        _ = try HouseholdIdentity.ensureSyncCode(householdId: legacy)
      } else {
        // Pre-UUID placeholder ("local" or a legacy username): mint a real
        // household and drop the legacy key (nothing shipped — no migration
        // of the old directory, which is left behind untouched). A mint
        // failure throws — the caller keeps the UI unready instead of
        // opening `__signedOut` for edits.
        let minted = try HouseholdIdentity.ensureIdentity()
        UserDefaults.standard.removeObject(forKey: householdDefaultsKey)
        return minted
      }
    }
    do {
      let id = try HouseholdIdentity.ensureIdentity()
      if !id.isEmpty {
        UserDefaults.standard.set(id, forKey: householdDefaultsKey)
        // Backfill a missing file key only (never overwrites a differing
        // one); the seal path falls back to the secret when absent.
        if let code = try? HouseholdIdentity.loadSyncCode(householdId: id),
          (try? E2EKeyManager.loadFileKey(fileID: id)) == nil
        {
          _ = try? E2EKeyManager.storeRawKey(code, fileID: id)
        }
        // Self-heal the deviceId + Ed25519 seed on first-device TestFlight
        // builds at boot (not just on enroll). Never throws.
        _ = try? DeviceAuth.ensureCredentials()
        return id
      }
    } catch {
      // An existing household still opens offline (budget works; sync
      // surfaces the error). Only a first mint with no identity throws —
      // the caller must NOT fall back to `__signedOut` for edits.
      let fallback = currentHouseholdID()
      if !fallback.isEmpty { return fallback }
      throw error
    }
    // `ensureIdentity` never returns empty on success; reaching here with an
    // empty id and no throw means no identity could be established.
    let fallback = currentHouseholdID()
    if !fallback.isEmpty { return fallback }
    throw CocoaError(.fileNoSuchFile)
  }

  public init() {
    let session = SessionManager()
    _session = StateObject(wrappedValue: session)
    // Init creates NO directories and performs no Keychain/UserDefaults
    // writes: stores start empty (or from existing files) until the `.task`
    // ensures the identity and rebuilds. No `local-<hash>` leftover: an
    // empty household maps to the `__signedOut` placeholder, never a
    // `local-` directory.
    let household = Self.currentHouseholdID()
    _householdID = State(initialValue: household)
    let directory = Self.directory(for: household.isEmpty ? nil : household)
    let box = OutboxStore(directory: directory)
    let current = MonthKey.current
    let capturedToken = SessionManager.storedToken
    let client = SyncClient(
      baseURL: Config.shimBaseURL, tokenProvider: { capturedToken })
    _monthKey = State(initialValue: current)
    _outbox = State(initialValue: box)
    let freshStore = BudgetStore(monthKey: current, directory: directory, outbox: box)
    _store = State(initialValue: freshStore)
    let freshEngine = SyncEngine(client: client, outbox: box, accountID: household)
    // Route blind household entities (payees/aliases/…) to THIS store. The
    // engine is rebuilt alongside the store, so appliers never go stale.
    freshStore.registerSyncEntities(on: freshEngine)
    _engine = State(initialValue: freshEngine)
    // Multi-month coordinator (plan 11): owns descriptors, rollover, and the
    // open-month cache. It registers the `month` applier on the engine.
    let freshCoordinator = MonthStore(
      directory: directory, outbox: box, engine: freshEngine)
    freshCoordinator.registerSyncEntities(on: freshEngine)
    _coordinator = State(initialValue: freshCoordinator)
    // Lane-F app lock: default OFF, UI gate only (Keychain untouched).
    _appLock = StateObject(
      wrappedValue: AppLock.Store(
        authenticator: AppLock.makeDefaultAuthenticator()))
  }

  /// Account-scoped container (single source of truth:
  /// `HouseholdPaths.directory(for:)`). `nil`/empty maps to `__signedOut`.
  public static func directory(for accountID: String?) -> URL {
    HouseholdPaths.directory(for: accountID)
  }

  /// Swap in fresh stores for `accountID`/`monthKey` (sign-in/out, account
  /// switch, or month rollover). The previous account's files stay on disk.
  /// The token is captured by value: it only ever changes on sign-in/out,
  /// both of which route through here via the `isSignedIn`/`accountID`
  /// observers below.
  ///
  /// Ordering vs an in-flight sync: `SyncEngine.syncNow` snapshots the
  /// outbox, awaits the network, then calls `removeFirst` and persists the
  /// cursor. On a same-account rebuild (month rollover) the new `OutboxStore`
  /// memory-maps the same `outbox.json`, so swapping mid-flight would let
  /// the stale completion clobber the new file (last-writer-wins) and drop
  /// entries the new engine also pushes. The swap therefore waits for the
  /// old engine's quiescence (`isSyncing == false`) with a bounded ~2s poll
  /// on the main actor; on timeout the swap still proceeds so the UI never
  /// wedges (the stale completion then touches only the detached old
  /// instances, never the new ones).
  ///
  /// After every rebuild the deferred queue for the new month is replayed
  /// (applies + clears) so cross-month envelopes pulled while another month
  /// was open land as soon as that month is viewed.
  private func rebuild(accountID: String?, monthKey newMonth: String) {
    let oldEngine = engine
    guard oldEngine.isSyncing else {
      performRebuild(accountID: accountID, monthKey: newMonth)
      return
    }
    Task { @MainActor in
      let deadline = Date().addingTimeInterval(2)
      while oldEngine.isSyncing, Date() < deadline {
        try? await Task.sleep(for: .milliseconds(100))
      }
      performRebuild(accountID: accountID, monthKey: newMonth)
    }
  }

  private func performRebuild(accountID: String?, monthKey newMonth: String) {
    let directory = Self.directory(for: accountID)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let box = OutboxStore(directory: directory)
    let currentToken = session.token
    let client = SyncClient(
      baseURL: Config.shimBaseURL, tokenProvider: { currentToken })
    monthKey = newMonth
    outbox = box
    let newStore = BudgetStore(monthKey: newMonth, directory: directory, outbox: box)
    store = newStore
    let newEngine = SyncEngine(client: client, outbox: box, accountID: accountID)
    // Restore this household's persisted last-sync time at construction so
    // the Settings status row / More-tab chrome are truthful from first
    // paint — a view `.task` reload alone misses household switches that
    // happen while Settings is already visible. Mirrors
    // `SettingsView.v2Identity` (hash only when a sync code resolves to
    // the canonical 64-hex household hash; otherwise the legacy key).
    let restoredHash: String? = {
      guard let householdId = HouseholdIdentity.storedHouseholdId, !householdId.isEmpty,
        let code = try? HouseholdIdentity.loadSyncCode(householdId: householdId)
      else { return nil }
      let hash = HouseholdIdentity.householdHash(syncCode: code, householdId: householdId)
      return hash.count == 64 ? hash : nil
    }()
    newEngine.loadPersistedSyncState(hash: restoredHash)
    // Route blind household entities to the new store (see init).
    newStore.registerSyncEntities(on: newEngine)
    engine = newEngine
    // Coordinator follows the same rebuild (descriptors are household state;
    // the cache drops with the old directory).
    let newCoordinator = MonthStore(directory: directory, outbox: box, engine: newEngine)
    newCoordinator.registerSyncEntities(on: newEngine)
    coordinator = newCoordinator
    // Replay any deferred cross-month payloads for the month just opened.
    Task { @MainActor in
      _ = try? await newEngine.replayDeferred(monthKey: newMonth, store: newStore)
    }
  }

  /// Switch the visible month (plan 11 switcher): open (or create-view) the
  /// month through the coordinator — deferred replay runs on first open —
  /// and swap it in as the visible store. The previous month's snapshot is
  /// already persisted (stores persist on every mutation), so the swap is
  /// lossless.
  @MainActor private func selectMonth(_ key: String) async {
    guard key != monthKey else { return }
    guard let opened = try? await coordinator.open(key) else { return }
    opened.registerSyncEntities(on: engine)
    monthKey = key
    store = opened
  }

  /// Single rebuild path: ensure identity off the init path, then rebuild
  /// stores for it (E2E key + directory guaranteed before first paint),
  /// replay deferred, and mark ready. A first-mint failure throws: the UI
  /// stays unready with a retry instead of opening `__signedOut` for edits.
  @MainActor private func boot() async {
    // Idempotent cleanup for the removed daily-log nudge (runs every
    // launch; absent request/keys are no-ops): cancel any pending or
    // delivered copy scheduled by earlier versions and drop its persisted
    // settings, so opted-in installs stay stopped. The identifiers are
    // the former ReminderSettings.requestID / *.Key constants, now
    // literals since the type is gone.
    #if canImport(UserNotifications)
      UNUserNotificationCenter.current().removePendingNotificationRequests(
        withIdentifiers: ["den.dollar.reminder.daily-log"])
      UNUserNotificationCenter.current().removeDeliveredNotifications(
        withIdentifiers: ["den.dollar.reminder.daily-log"])
    #endif
    for key in [
      "den.dollar.reminders.enabled",
      "den.dollar.reminders.hour",
      "den.dollar.reminders.minute",
      "den.dollar.reminders.softAsked",
    ] {
      UserDefaults.standard.removeObject(forKey: key)
    }
    do {
      let id = try Self.ensureLocalIdentity()
      identityError = nil
      householdID = id
      rebuild(accountID: id.isEmpty ? nil : id, monthKey: MonthKey.current)
      #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("dd-screenshot-seed")
          || ProcessInfo.processInfo.arguments.contains("dd-beginner-seed")
        {
          Self.seedScreenshotMonth(store: store)
        }
      #endif
      // Lane F cold-start lock BEFORE any intent claim: with the gate shut
      // the claim is deferred to the unlock transition below (the claim
      // WRITES transactions — it must not materialize data behind a lock
      // the user never unlocked).
      appLock.reconcile()
      // Launch claim: the scene is usually already `.active` by the time
      // boot finishes, so the `scenePhase` observer below would never fire
      // for intents queued while the app was terminated (the primary Siri
      // case). Claiming here covers launch; the observer covers later
      // activates. (Fresh boot never defers its rebuild — the engine starts
      // idle — so `store` is already the rebuilt one here.) Only on success:
      // a failed boot leaves the queue untouched for the retry.
      if !appLock.isLocked {
        _ = claimQuickAddInbox(into: store)
      }
      ready = true
    } catch {
      identityError = error.localizedDescription
      ready = false
    }
  }

  /// Screenshot fixture (plan 04 §2): DEBUG ONLY — never runs in normal
  /// launches or release builds. Seeds a paycheck with a held-forward row,
  /// two weeks of spend, and two loans into the visible month store via the
  /// public store APIs (which enqueue outbox rows — accepted for a throwaway
  /// Simulator month, and the reason this stays out of release).
  #if DEBUG
  @MainActor static func seedScreenshotMonth(store: BudgetStore) {
    // Beginner-lens fixture (#26, `dd-beginner-seed`): a clean first-budget
    // household (Checking + Cash, one paycheck, two spends, one goal) with
    // Beginner mode materialized, so harness launches land on BeginnerHome.
    // Branches before the screenshot seed below (its paycheck/loans would
    // bury this fixture's history); idempotent per month via its own flag.
    if ProcessInfo.processInfo.arguments.contains("dd-beginner-seed") {
      let beginnerFlag = "dd-beginner-seeded-\(store.month.monthKey)"
      guard !UserDefaults.standard.bool(forKey: beginnerFlag) else { return }
      UserDefaults.standard.set(true, forKey: beginnerFlag)
      // Lane-F harness hygiene (mirrors the screenshot seed): never land a
      // harness launch on the LockScreen.
      UserDefaults.standard.removeObject(forKey: AppLock.enabledKey)
      UserDefaults.standard.set(true, forKey: BeginnerMode.storageKey)
      UserDefaults.standard.set(true, forKey: BeginnerMode.initializedKey)
      UserDefaults.standard.set("Alex", forKey: BeginnerMode.nameKey)

      func beginnerDay(_ d: Int) -> Date {
        let parts = MonthKey.current.split(separator: "-").compactMap { Int($0) }
        var comps = DateComponents()
        comps.year = parts.count == 2 ? parts[0] : 2026
        comps.month = parts.count == 2 ? parts[1] : 12
        comps.day = d
        comps.hour = 12
        return Calendar.current.date(from: comps) ?? Date()
      }
      func walletID(named nickname: String) -> UUID? {
        store.accounts.first { !$0.tombstone && $0.nickname == nickname }?.id
      }

      var checkingID = walletID(named: "Checking")
      var cashID = walletID(named: "Cash")
      if checkingID == nil {
        checkingID = store.addAccount(
          kind: .banking, subtype: .checking,
          nickname: "Checking", startingBalance: 20_000)
        cashID = store.addAccount(
          kind: .cash, nickname: "Cash", startingBalance: 4_500)
      }
      if cashID == nil {
        cashID = store.addAccount(
          kind: .cash, nickname: "Cash", startingBalance: 4_500)
      }
      guard let checkingID, let cashID else { return }
      // Wallet-delete fixture: pin Cash as the beginner default (stored
      // default wins over last-used), plus a $0 non-default wallet so
      // both remove paths (funded-blocked, $0-removable) are reachable.
      UserDefaults.standard.set(cashID.uuidString, forKey: BeginnerMode.defaultWalletIDKey)
      if walletID(named: "Old cash") == nil {
        _ = store.addAccount(kind: .cash, nickname: "Old cash", startingBalance: 0)
      }

      if let incomeCategoryID = store.ensureIncomeCategory(named: "Paycheck") {
        store.addTransaction(
          BudgetTransaction(
            date: beginnerDay(2), payee: "Paycheck",
            categoryID: incomeCategoryID,
            amountCents: 140_000, cleared: true, accountID: checkingID))
      }
      store.addTransaction(
        BudgetTransaction(
          date: beginnerDay(3), payee: "Groceries",
          amountCents: 1_250, cleared: true, accountID: cashID))
      store.addTransaction(
        BudgetTransaction(
          date: beginnerDay(8), payee: "Transport",
          amountCents: 4_000, cleared: true, accountID: checkingID))

      let goalsGroupID =
        store.month.groups.first(where: {
          $0.name.localizedCaseInsensitiveCompare("Goals") == .orderedSame
        })?.id
        ?? store.addGroup(name: "Goals")
      if let goalsGroupID,
        let goalCategoryID = store.addCategory(
          groupID: goalsGroupID, name: "Emergency cushion", planned: 12_000)
      {
        store.setFundState(
          categoryID: goalCategoryID, isFund: true, targetAmount: 50_000)
      }
      return
    }
    // Idempotent harness seed: re-launches must not duplicate groups,
    // expectations, transactions, or loans. The flag is month-scoped so a
    // new month still seeds fresh.
    let seedFlag = "dd-screenshot-seeded-\(store.month.monthKey)"
    guard !UserDefaults.standard.bool(forKey: seedFlag) else { return }
    UserDefaults.standard.set(true, forKey: seedFlag)
    // Saved reports are harness state, not user data in a throwaway sim —
    // clear them so re-runs start from the same dashboard.
    UserDefaults.standard.removeObject(forKey: "dollar-den.saved-reports")
    for key in UserDefaults.standard.dictionaryRepresentation().keys
    where key.hasPrefix("debt.") {
      UserDefaults.standard.removeObject(forKey: key)
    }
    // Lane-F harness hygiene: a simulator whose defaults already opted
    // into the app lock would land harness launches on the LockScreen.
    UserDefaults.standard.removeObject(forKey: AppLock.enabledKey)
    // Harness hygiene: a sim previously launched with `dd-beginner-seed`
    // must not land screenshot-seed launches on BeginnerHome (which
    // ignores `initialTab`). Erase between harness modes.
    UserDefaults.standard.set(false, forKey: BeginnerMode.storageKey)
    UserDefaults.standard.set(true, forKey: BeginnerMode.initializedKey)
    func day(_ d: Int) -> Date {
      let parts = MonthKey.current.split(separator: "-").compactMap { Int($0) }
      var comps = DateComponents()
      comps.year = parts.count == 2 ? parts[0] : 2026
      comps.month = parts.count == 2 ? parts[1] : 12
      comps.day = d
      comps.hour = 12
      return Calendar.current.date(from: comps) ?? Date()
    }
    let incomeGroup = store.addGroup(name: "Income") ?? UUID()
    let payID = store.addCategory(groupID: incomeGroup, name: "Paycheck") ?? UUID()
    let bonusID = store.addCategory(groupID: incomeGroup, name: "Bonus") ?? UUID()
    let everyday = store.addGroup(name: "Everyday") ?? UUID()
    let grocID = store.addCategory(
      groupID: everyday, name: "Groceries", planned: 60_000) ?? UUID()
    _ = store.addCategory(groupID: everyday, name: "Fun", planned: 40_000)
    _ = store.addIncomeExpectation(
      name: "Paycheck", incomeCategoryID: payID, expectedAmount: 300_000)
    if let heldID = store.addIncomeExpectation(
      name: "Bonus", incomeCategoryID: bonusID, expectedAmount: 50_000)
    {
      store.setHeldForNextMonth(id: heldID, held: true)
    }
    store.addTransaction(
      BudgetTransaction(
        date: day(1), payee: "Employer", categoryID: payID,
        amountCents: 300_000, cleared: true))
    for (d, cents) in [(2, 12_000), (4, 8_500), (6, 15_000), (8, 6_000), (10, 22_000), (12, 9_500)] {
      store.addTransaction(
        BudgetTransaction(
          date: day(d), payee: "Store", categoryID: grocID,
          amountCents: cents, cleared: true))
    }
    _ = store.addLoan(
      name: "Chase Sapphire", balance: 820_000, apr: 24.99,
      minPayment: 20_000, dueDay: 15)
    _ = store.addLoan(
      name: "Store card", balance: 200_000, apr: 12.0,
      minPayment: 5_000, dueDay: 3)
  }
  #endif

  public var body: some Scene {
    WindowGroup {
      Group {
        if !ready {
          if let identityError {
            VStack(spacing: 12) {
              Text("Could not set up this device's identity.")
                .font(.headline)
              Text(identityError)
                .font(.footnote)
                .foregroundStyle(.secondary)
              Button("Retry") {
                Task { await boot() }
              }
              .buttonStyle(.borderedProminent)
            }
            .padding()
          } else {
            ProgressView("Preparing your Den…")
          }
        } else {
          AppLockGate(store: appLock) {
            MonthlyPlanView(
              store: store, outbox: outbox, session: session,
              coordinator: coordinator,
              onSelectMonth: { key in
                Task { @MainActor in await selectMonth(key) }
              },
              // Screenshot harness (plan 04 §2): the seed launch opens
              // straight on More (Debts is one tap in); add
              // `dd-more-push=debts|insights` to open the detail directly
              // (combine with `dd-scroll=` to pre-scroll a card).
              initialTab: ProcessInfo.processInfo.arguments.contains(
                "dd-screenshot-seed") ? .more : .today,
              appLock: appLock
            )
          }
        }
      }
      .environment(\.syncEngine, engine)
      .task {
        await boot()
      }
      .onChange(of: scenePhase) { _, newPhase in
        // Lane F: backgrounding engages the opt-in lock; foregrounding
        // only SYNCs persisted state (refresh) — never force-locks, or a
        // transient Control Center/banner/LA-prompt .inactive→.active
        // cycle would re-lock an app the user just unlocked. Cold-start
        // locking lives in boot()'s reconcile().
        if newPhase == .background {
          appLock.lockOnBackground()
          return
        }
        // Month rollover: recompute the key when the scene becomes active
        // and rebuild the budget store if the month changed.
        guard newPhase == .active else { return }
        appLock.refresh()
        let current = MonthKey.current
        if current != monthKey {
          rebuild(accountID: householdID.isEmpty ? nil : householdID, monthKey: current)
        }
        // Intent claim (P0-1, belt): materialize any Siri-dictated requests
        // queued while we were away. Runs after a synchronous rollover
        // rebuild so rows land in the current month; on the rare deferred
        // rebuild (a sync was in flight) they land in the previous store
        // and roll forward with its persisted snapshot — never lost, never
        // doubled (the claim is atomic, and the QuickAddSheet-appear path
        // no-ops when the inbox is already empty). Unresolvable names are
        // reported, not guessed: the sheet surfaces them as a banner.
        // Skipped while locked — the unlock transition claims instead.
        if !appLock.isLocked {
          _ = claimQuickAddInbox(into: store)
        }
      }
      .onChange(of: appLock.isLocked) { _, locked in
        // Lane F: deferred quick-add claim lands on unlock (boot/foreground
        // claims skipped while the gate was shut — see boot()).
        if !locked && ready {
          _ = claimQuickAddInbox(into: store)
        }
      }
      .onChange(of: householdID) { _, newID in
        // QR join switches households — swap in fresh stores for the new
        // identity (same pattern as the legacy account observers below).
        // Rebuilds only on change (`onChange` never fires for equal values).
        rebuild(
          accountID: newID.isEmpty ? nil : newID, monthKey: MonthKey.current)
      }
      .onReceive(NotificationCenter.default.publisher(for: DeviceEnrollmentView.didJoinNotification)) { note in
        if let id = note.userInfo?["householdID"] as? String, !id.isEmpty {
          householdID = id
        }
      }
      .onChange(of: session.isSignedIn) { _, _ in
        // Legacy JWT sign-out/in only affects the sync token path; the
        // budget stays open on the local household. Rebuild so the engine
        // picks up the current token.
        rebuild(
          accountID: householdID.isEmpty ? nil : householdID,
          monthKey: MonthKey.current)
      }
      .onChange(of: session.accountID) { _, _ in
        // Same-user re-login keeps `isSignedIn` true; a changed legacy
        // account still needs a fresh sync cursor.
        rebuild(
          accountID: householdID.isEmpty ? nil : householdID,
          monthKey: MonthKey.current)
      }
    }
  }
}
