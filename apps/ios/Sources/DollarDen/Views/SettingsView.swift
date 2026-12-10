import SwiftUI

/// Environment key carrying the single shared `SyncEngine` owned by the app
/// root (`DollarDenApp` sets it; `MonthlyPlanView` passes environment through
/// untouched, so no intermediary changes are needed). `nil` when presented
/// outside the app root (previews) — the Sync button then falls back to a
/// throwaway engine so the view still renders and builds.
public struct SyncEngineKey: EnvironmentKey {
  public static let defaultValue: SyncEngine? = nil
}

extension EnvironmentValues {
  public var syncEngine: SyncEngine? {
    get { self[SyncEngineKey.self] }
    set { self[SyncEngineKey.self] = newValue }
  }
}

public struct SettingsView: View {
  @ObservedObject var store: BudgetStore
  @ObservedObject var outbox: OutboxStore
  @ObservedObject var session: SessionManager
  @StateObject private var appLock: AppLock.Store
  @Environment(\.syncEngine) private var sharedEngine
  // Lane E live badges: these follow the system — the rows below read
  // them live (Squirrel-style) so XXXL / dark / reduce-motion users see
  // the app acknowledge their settings.
  @Environment(\.sizeCategory) private var sizeCategory
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var syncMessage: String?
  @State private var syncFailed = false
  @State private var syncing = false
  @State private var signOutError: String?
  /// Beginner lens (#26): return to Beginner mode from the full app.
  /// Turning on also materializes the initialized flag (the root gate
  /// honors the stored choice reactively — no relaunch needed).
  @AppStorage(BeginnerMode.storageKey) private var beginnerMode = false
  @AppStorage(BeginnerMode.initializedKey) private var beginnerInitialized = false
  /// Devices enrollment presents as a sheet (its own NavigationStack with
  /// Done), never as a push: the Settings list already lives one level deep
  /// (tab → Settings, or More → Settings on compact widths), so pushing
  /// enrollment would stack a second back button under the host's ("‹ More"
  /// + "‹ Settings"). The sheet keeps one nav bar on the Devices screen.
  @State private var showingEnrollment = false
  /// Snapshot of the household captured at tap time so the sheet content
  /// identity stays stable while presented (the live `householdFileID`
  /// recomputes from UserDefaults/Keychain on every body pass — feeding it
  /// straight into the sheet lets a first-appear write tear the sheet down
  /// and read as "shows then immediately goes away").
  @State private var enrollmentFileID = ""

  /// Embedded hosts (the More tab) render the sections without their own
  /// List/NavigationStack — same `embedded:` convention as DebtView /
  /// InsightsView. The host MUST insert this view as a real node (not
  /// extract `settingsSections` from a manually built instance): `@State`,
  /// `@Environment` and `.task` on an extracted instance never enter the
  /// view graph, so e.g. the environment sync engine reads nil and staged
  /// export URLs never appear (verified in the PR #17 screenshot harness).
  private var embedded: Bool

  public init(
    store: BudgetStore, outbox: OutboxStore, session: SessionManager,
    embedded: Bool = false,
    appLock: AppLock.Store? = nil
  ) {
    self.store = store
    self.outbox = outbox
    self.session = session
    self.embedded = embedded
    _appLock = StateObject(
      wrappedValue: appLock
        ?? AppLock.Store(authenticator: AppLock.makeDefaultAuthenticator()))
  }

  /// Local household file identifier: the canonical `HouseholdIdentity` id,
  /// else the pre-identity lane-B key, else the legacy signed-in username,
  /// else `"local"`.
  private var householdFileID: String {
    if let stored = HouseholdIdentity.storedHouseholdId, !stored.isEmpty {
      return stored
    }
    if let legacy = UserDefaults.standard.string(forKey: "den.dollar.householdID"),
      !legacy.isEmpty
    {
      return legacy
    }
    return session.accountID ?? "local"
  }

  public var body: some View {
    if embedded {
      // Host (More tab) owns the List + NavigationStack; insert as a real
      // view node so dynamics stay live (see `embedded` doc above).
      enrollmentSheet(
        Group {
          settingsSections
        }
      )
    } else {
      NavigationStack {
        enrollmentSheet(
          List {
            settingsSections
          }
          .navigationTitle("Settings")
        )
      }
    }
  }

  /// Sync / Devices / About / Account sections without list/navigation
  /// chrome. Single source of truth for the standalone Settings surface and
  /// the bottom of the More tab (embedded mode) — the content is
  /// unchanged in both places.
  @ViewBuilder
  private var settingsSections: some View {
    Section("Sync") {
      if let engine = sharedEngine {
        SyncStatusRow(engine: engine, pendingCount: outbox.pending.count)
      } else {
        // Preview fallback (no environment engine): pending count only.
        LabeledContent("Pending changes", value: "\(outbox.pending.count)")
      }
          Button {
            guard !syncing else { return }
            Task {
              syncing = true
              defer { syncing = false }
              // The shared engine (owned by the app root) persists the
              // since/merkle cursor across launches; the fallback only serves
              // previews that provide no environment engine.
              let engine = sharedEngine
                ?? SyncEngine(
                  client: SyncClient(
                    baseURL: Config.shimBaseURL, tokenProvider: { session.token }),
                  outbox: outbox,
                  accountID: session.accountID)
              // Prefer the blind v2 transport when a household identity
              // exists: enroll the device, then push-then-pull envelopes.
              // Only `missingIdentity` falls back to the legacy JWT path;
              // any other v2 failure surfaces the engine's mapped copy
              // (read back below) so raw system text never reaches the screen.
              if let v2 = Self.v2Identity() {
                do {
                  try await DeviceAuth.enrollIfNeeded(
                    baseURL: Config.shimBaseURL, householdHash: v2.hash)
                  let applied = try await engine.syncNowV2(
                    hash: v2.hash, householdId: v2.householdId, kid: v2.kid,
                    store: store)
                  syncMessage = "Synced (\(applied) remote change(s))."
                  syncFailed = false
                } catch {
                  if Self.isMissingIdentity(error) {
                    await runLegacy(engine: engine)
                  } else {
                    // The engine already recorded mapped copy for this
                    // failure (`lastSyncErrorMessage`); read it back so the
                    // button feedback and the status row never diverge. The
                    // fallback covers fallback-engine races only.
                    syncMessage =
                      engine.lastSyncErrorMessage
                      ?? SyncEngine.mappedSyncMessage(for: error)
                    syncFailed = true
                  }
                }
              } else {
                await runLegacy(engine: engine)
              }
            }
          } label: {
            Label(
              syncing ? "Syncing…" : "Sync now", systemImage: "arrow.triangle.2.circlepath")
          }
          .disabled(syncing || (sharedEngine?.isSyncing ?? false))
          if let syncMessage {
            if syncFailed {
              Label(syncMessage, systemImage: "exclamationmark.triangle")
                .font(.footnote)
                .foregroundStyle(.orange)
            } else {
              Text(syncMessage).font(.footnote)
                .foregroundStyle(.secondary)
            }
          }
          // 403 guidance in place: enrollment can only be fixed from
          // Devices (fresh server code from the host), so the status row's
          // copy routes straight there — via the same enrollment SHEET as
          // the Devices row below (never a push; see `showingEnrollment`),
          // with the stable `enrollmentFileID` snapshot.
          if sharedEngine?.needsEnrollment == true {
            Button {
              enrollmentFileID = householdFileID
              showingEnrollment = true
            } label: {
              Label {
                Text("Enroll a device")
              } icon: {
                Image(systemName: "person.badge.key")
                  .foregroundStyle(.primary)
              }
              .foregroundStyle(.primary)
            }
            .tint(.primary)
            .accessibilityHint("Show the device enrollment screen")
          }
          Text(TrustCopy.syncFootnote)
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .task {
          // A fresh engine starts with no in-memory last-success; restore
          // the persisted time so the status row reports truthfully.
          if let v2 = Self.v2Identity() {
            sharedEngine?.loadPersistedSyncState(hash: v2.hash)
          } else {
            sharedEngine?.loadPersistedSyncState(hash: nil)
          }
          prepareExports()
        }
        // keep-cooking: Devices is ALWAYS visible — QR enrollment is the
        // only "login", so it must never be gated on a legacy session.
        // `fileID` is the local household (stable per-household identifier,
        // NOT the rotating monthKey — enrollment wraps the household's file
        // key, and monthKey changes every month which would orphan it).
        Section("Devices") {
          // Sheet, not a NavigationLink push (see `showingEnrollment`):
          // a Button row carries no chevron, so it never misimplies a push
          // the way the old link did next to the "Sync now" action row.
          // Left-aligned with a leading icon per Settings conventions; the
          // primary (not blue) style marks it as navigation, not an action:
          // the tint handles the title and the explicit icon style handles
          // the symbol (List buttons otherwise paint both accent-blue).
          Button {
            enrollmentFileID = householdFileID
            showingEnrollment = true
          } label: {
            Label {
              Text("Enroll a device")
            } icon: {
              Image(systemName: "person.badge.key")
                .foregroundStyle(.primary)
            }
            .foregroundStyle(.primary)
          }
          .tint(.primary)
          .accessibilityHint("Show the device enrollment screen")
          Text(TrustCopy.devicesCodeNote)
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        // Lane F trust: daily log-expenses nudge (default OFF, soft-ask) and
        // the opt-in Face ID / passcode app lock (default OFF). Clustered
        // with Sync/Devices above Export/About: these protect and describe
        // this device, so they belong with the device sections, not after
        // the About footer.
        RemindersSection()
        AppLockSection(store: appLock)
        // On-device CSV safety valve: the ledger + envelope plan as plain
        // files via the share sheet. Nothing uploads — staging writes temp
        // files only.
        Section("Export") {
          Text(
            "Backup for this month: your transactions and envelope plan as plain CSV files. Nothing uploads — they stay on this device until you share them."
          )
          .font(.footnote)
          .foregroundStyle(.secondary)
          if let ledgerURL, let envelopesURL {
            ShareLink(item: ledgerURL) {
              Label("Share ledger CSV", systemImage: "square.and.arrow.up")
            }
            .accessibilityHint("Shares this month's transactions as a CSV file")
            ShareLink(item: envelopesURL) {
              Label("Share envelopes CSV", systemImage: "square.and.arrow.up")
            }
            .accessibilityHint("Shares this month's envelope plan as a CSV file")
          }
          Button {
            prepareExports()
          } label: {
            Label("Refresh CSV exports", systemImage: "arrow.counterclockwise")
          }
          if let exportError {
            Label(exportError, systemImage: "exclamationmark.triangle")
              .font(.footnote)
              .foregroundStyle(.orange)
          }
        }
        Section("About") {
          LabeledContent("Budget month", value: monthTitle(store.month.monthKey))
          // App version footer: version + build, readable by VoiceOver via
          // the LabeledContent label/value pair.
          LabeledContent("Version", value: Self.appVersion)
            .accessibilityLabel("App version \(Self.appVersion)")
        }
        Section("Display & Motion") {
          Toggle(
            isOn: Binding(
              get: { beginnerMode },
              set: { newValue in
                beginnerMode = newValue
                if newValue { beginnerInitialized = true }
              })
          ) {
            VStack(alignment: .leading, spacing: 2) {
              Text("Beginner mode")
              Text("A simpler home screen for your first budget.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
          }
          DisplayBadgeRow(
            icon: "textformat.size", title: "Larger Text",
            active: sizeCategory.isAccessibilityCategory,
            activeText: "On",
            hint: "Accessibility text sizes are on — sheets are full-card so large text scrolls instead of clipping."
          )
          DisplayBadgeRow(
            icon: "moon.fill", title: "Dark Interface",
            active: colorScheme == .dark,
            activeText: "On",
            hint: "Your system is in Dark Mode — cards sit on a pure-black base."
          )
          DisplayBadgeRow(
            icon: "figure.stand", title: "Reduced Motion",
            active: reduceMotion,
            activeText: "On",
            hint: "Reduce Motion is on — jumps replace scrolls and transitions in the app.")
          Text("Text and motion follow iOS Settings → Accessibility; appearance follows Settings → Display & Brightness.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        // Accounts live in the Accounts tab (Lane C owns AddAccountFlow):
        // Settings intentionally carries no account list/add/detail here so
        // the two surfaces never diverge. (Settings therefore presents no
        // add-account sheet — no detent coordination needed.)
        // Automation (plan 02): rules + per-category budget templates.
        // Schedules live on the Accounts tab rail (upcoming/due/missed).
        RulesSection(store: store)
        TemplatesSection(store: store)
        // Legacy JWT sign-out only: hidden when there is no session (the
        // normal keep-cooking state — the budget never needs a login). Kept
        // for installs still signed in via the old username/password gate.
        if session.isSignedIn {
          Section("Account") {
            Button("Sign out", role: .destructive) {
              do {
                try session.signOut()
                // Success flips `isSignedIn`; the app root observes that and
                // refreshes the sync token path (see DollarDenApp). The
                // budget stays open on the local household.
              } catch {
                // Fixed copy: sign-out failures keep the session, and the
                // system detail stays out of the UI.
                signOutError =
                  "Sign-out didn't work — your session was kept. Try again."
              }
            }
            if let signOutError {
              Text(signOutError).font(.footnote).foregroundStyle(.orange)
            }
          }
        }
  }

  /// Hosts the enrollment sheet on stable chrome — NOT on the Devices
  /// Section/List row. A sheet anchored to list content takes the row's
  /// identity: the first body pass after `showingEnrollment` flips tears
  /// the presenter down and the panel flashes then vanishes (second tap
  /// survives because the row identity has settled). The stack-level
  /// host is stable, and the snapshot `enrollmentFileID` keeps content
  /// identity stable too.
  func enrollmentSheet<T: View>(_ content: T) -> some View {
    content
      .sheet(isPresented: $showingEnrollment) {
        NavigationStack {
          DeviceEnrollmentView(
            fileID: enrollmentFileID.isEmpty ? householdFileID : enrollmentFileID
          )
          .toolbar {
            ToolbarItem(placement: .confirmationAction) {
              Button("Done") { showingEnrollment = false }
            }
          }
        }
      }
  }

  // MARK: - v2 sync helpers

  /// `CFBundleShortVersionString` + build (`CFBundleVersion`) for the About
  /// footer, e.g. "1.2 (34)". Falls back to "—" when the bundle has neither
  /// (previews/tests).
  static var appVersion: String {
    let version =
      Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    let build = Bundle.main.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as? String
    switch (version, build) {
    case let (v?, b?) where !b.isEmpty && b != v:
      return "\(v) (\(b))"
    case let (v?, _):
      return v
    default:
      return "—"
    }
  }

  struct V2Identity {
    var householdId: String
    var hash: String
    var kid: String
  }

  /// Best-known v2 identity without minting: nil when no household exists
  /// yet (legacy path then applies). Non-minting so Settings never creates
  /// a household as a side effect of tapping Sync.
  static func v2Identity() -> V2Identity? {
    guard let householdId = HouseholdIdentity.storedHouseholdId, !householdId.isEmpty,
      let code = try? HouseholdIdentity.loadSyncCode(householdId: householdId)
    else { return nil }
    let hash = HouseholdIdentity.householdHash(syncCode: code, householdId: householdId)
    guard hash.count == 64 else { return nil }
    return V2Identity(
      householdId: householdId, hash: hash, kid: HouseholdIdentity.kid(for: code))
  }

  /// `missingIdentity` arrives as `SyncClient.SyncError.missingIdentity`,
  /// `DeviceAuth.AuthError.missingIdentity`, or (across module boundaries)
  /// any error whose description names it. Only that case falls back.
  static func isMissingIdentity(_ error: Error) -> Bool {
    if let syncError = error as? SyncClient.SyncError, case .missingIdentity = syncError {
      return true
    }
    if let authError = error as? DeviceAuth.AuthError, authError == .missingIdentity {
      return true
    }
    return String(describing: error).contains("missingIdentity")
  }

  @MainActor
  private func runLegacy(engine: SyncEngine) async {
    do {
      let decision = try await engine.syncNow()
      switch decision {
      case .upToDate:
        syncMessage = "Up to date."
      case .needsPush, .needsPull:
        syncMessage = "Synced."
      }
      syncFailed = false
    } catch {
      // Same mapped-copy contract as the v2 path: the engine recorded the
      // failure first; read it back so nothing leaks system details.
      syncMessage =
        engine.lastSyncErrorMessage ?? SyncEngine.mappedSyncMessage(for: error)
      syncFailed = true
    }
  }

  // MARK: - CSV safety valve (on-device export)

  /// Staged share-sheet files (temp dir, never synced). Prepared on appear
  /// and refreshable; nil until the first successful stage.
  @State private var ledgerURL: URL?
  @State private var envelopesURL: URL?
  @State private var exportError: String?

  /// Stage both CSVs for the share sheet. Pure serializer output straight to
  /// temp files — no network, no sync. Staging uses STABLE filenames with
  /// atomic overwrite and never deletes: a presented ShareLink may still
  /// reference the previous URLs, and re-staging the same path keeps them
  /// valid while repeated refreshes can't accumulate files.
  @MainActor
  private func prepareExports() {
    do {
      var categoryNames: [UUID: String] = [:]
      for group in store.month.groups {
        for category in group.categories {
          categoryNames[category.id] = category.name
        }
      }
      var accountNames: [UUID: String] = [:]
      for account in store.accounts {
        accountNames[account.id] = account.nickname
      }
      let ledger = CSVExport.ledgerCSV(
        monthKey: store.month.monthKey,
        transactions: store.transactions,
        categoryNames: categoryNames,
        accountNames: accountNames)
      let envelopes = CSVExport.envelopesCSV(
        monthKey: store.month.monthKey, groups: store.month.groups)
      ledgerURL = try CSVExport.writeStagedFile(
        named: "ledger-\(store.month.monthKey).csv", content: ledger)
      envelopesURL = try CSVExport.writeStagedFile(
        named: "envelopes-\(store.month.monthKey).csv", content: envelopes)
      exportError = nil
    } catch {
      // Fixed copy: the temp-dir write is the only throwing step, and its
      // system detail stays out of the UI.
      exportError = "Could not stage the CSV exports. Try again."
      ledgerURL = nil
      envelopesURL = nil
    }
  }
}

// MARK: - Display & Motion live badges (lane E trust-a11y)
//
// Squirrel-style system mirrors: each row reads a live environment value
// (Dynamic Type, color scheme, Reduce Motion) so the app visibly honors
// the user's accessibility settings. Read-only — the toggles live in
// iOS Settings.
private struct DisplayBadgeRow: View {
  var icon: String
  var title: String
  var active: Bool
  var activeText: String
  var hint: String

  var body: some View {
    HStack {
      Label(title, systemImage: icon)
        .foregroundStyle(.primary)
      Spacer()
      Text(active ? activeText : "Off")
        .font(.caption.bold())
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(
          RoundedRectangle(cornerRadius: 8)
            .fill(Color.denCardSubtle)
        )
        .foregroundStyle(active ? .green : .secondary)
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel("\(title), \(active ? activeText : "off")")
    .accessibilityHint(active ? hint : "Turn it on in iOS Settings to see the difference here.")
  }
}

// MARK: - Sync status row (global sync dot detail)

/// Truthful sync status row: dot + headline + detail driven entirely by real
/// engine state (`needsEnrollment` / `lastSyncErrorMessage` / `lastSyncAt`)
/// and the live outbox pending count. Never-synced, stale (>24h), waiting,
/// failed and 403-needs-enrollment each render distinct copy (see
/// `SyncEngine.statusCopy`).
struct SyncStatusRow: View {
  @ObservedObject var engine: SyncEngine
  var pendingCount: Int

  var body: some View {
    let copy = SyncEngine.statusCopy(
      needsEnrollment: engine.needsEnrollment,
      lastErrorMessage: engine.lastSyncErrorMessage,
      lastSyncAt: engine.lastSyncAt,
      pendingCount: pendingCount,
      skippedCount: engine.lastSkippedCount)
    let state = SyncEngine.dotState(
      needsEnrollment: engine.needsEnrollment,
      hasError: engine.lastSyncErrorMessage != nil,
      pendingCount: pendingCount)
    HStack(spacing: 10) {
      Circle()
        .fill(state == .ok ? Color.green : state == .pending ? Color.orange : Color.red)
        .frame(width: 10, height: 10)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(copy.headline)
          .font(.subheadline)
          .bold()
        Text(copy.detail)
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel("Sync status: \(copy.headline). \(copy.detail)")
  }
}
