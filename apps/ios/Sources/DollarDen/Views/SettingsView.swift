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
  @Environment(\.syncEngine) private var sharedEngine
  @State private var syncMessage: String?
  @State private var syncFailed = false
  @State private var syncing = false
  @State private var signOutError: String?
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

  public init(store: BudgetStore, outbox: OutboxStore, session: SessionManager) {
    self.store = store
    self.outbox = outbox
    self.session = session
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
    NavigationStack {
      enrollmentSheet(
        List {
          settingsSections
        }
        .navigationTitle("Settings")
      )
    }
  }

  /// Sync / Devices / About / Account sections without list/navigation
  /// chrome. Single source of truth for the standalone Settings surface and
  /// the bottom of the More tab (`embeddedContent`) — the content is
  /// unchanged in both places.
  @ViewBuilder
  private var settingsSections: some View {
    Section("Sync") {
          LabeledContent("Pending changes", value: "\(outbox.pending.count)")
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
              // any other v2 failure surfaces as today.
              if let v2 = Self.v2Identity() {
                do {
                  try await DeviceAuth.enrollIfNeeded(
                    baseURL: Config.shimBaseURL, householdHash: v2.hash)
                  let applied = try await engine.syncNowV2(
                    hash: v2.hash, householdId: v2.householdId, kid: v2.kid,
                    store: store)
                  syncMessage = "Synced (\(applied) remote change(s))."
                  syncFailed = false
                } catch let authError as DeviceAuth.AuthError
                  where authError == .http(403)
                {
                  // Occupied household, this device not enrolled: the host
                  // must mint a fresh server code (Devices → Host a new
                  // device → Show server code) and this device must re-join
                  // with it. Rotating or retrying cannot fix a 403.
                  syncMessage =
                    "Sync not enrolled for this household — open Devices and join with a fresh server code from the host."
                  syncFailed = true
                } catch let engineError as SyncEngine.SyncEngineError
                  where engineError == .alreadySyncing
                {
                  syncMessage = "Sync already in progress — try again in a moment."
                  syncFailed = true
                } catch {
                  if case SyncClient.SyncError.replayStranded = error {
                    syncMessage =
                      "Sync paused: this device's clock is behind the server. Wait a few minutes and tap Sync now again — if it keeps failing, re-enroll the device."
                    syncFailed = true
                  } else if case SyncClient.SyncError.http(403) = error {
                    // PUT-side household-mismatch: same guidance as the
                    // enroll-side 403 above (e.g. enrollment lapsed or the
                    // device was rebound elsewhere).
                    syncMessage =
                      "Sync not enrolled for this household — open Devices and join with a fresh server code from the host."
                    syncFailed = true
                  } else if Self.isMissingIdentity(error) {
                    await runLegacy(engine: engine)
                  } else {
                    syncMessage = "Sync failed: \(error.localizedDescription)"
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
            Text(syncMessage).font(.footnote)
              .foregroundStyle(syncFailed ? .red : .secondary)
          }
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
        }
        Section("About") {
          LabeledContent("Budget month", value: monthTitle(store.month.monthKey))
          // App version footer: version + build, readable by VoiceOver via
          // the LabeledContent label/value pair.
          LabeledContent("Version", value: Self.appVersion)
            .accessibilityLabel("App version \(Self.appVersion)")
        }
<        // Accounts live in the Accounts tab (Lane C owns AddAccountFlow):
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
                signOutError =
                  "Sign-out failed (\(error.localizedDescription)). Your session was kept — try again."
              }
            }
            if let signOutError {
              Text(signOutError).font(.footnote).foregroundStyle(.red)
            }
          }
        }
  }

  /// Settings sections + enrollment sheet for hosts that own the List
  /// and NavigationStack (the More tab). One view, so the sheet binding
  /// and the rows share state.
  var embeddedContent: some View {
    enrollmentSheet(
      Group {
        settingsSections
      }
    )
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
      syncMessage = "Synced (\(String(describing: decision)))."
      syncFailed = false
    } catch let engineError as SyncEngine.SyncEngineError
      where engineError == .alreadySyncing
    {
      syncMessage = "Sync already in progress — try again in a moment."
      syncFailed = true
    } catch {
      syncMessage = "Sync failed: \(error.localizedDescription)"
      syncFailed = true
    }
  }
}
