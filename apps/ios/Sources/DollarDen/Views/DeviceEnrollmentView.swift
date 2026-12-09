import Combine
import CoreImage
import CryptoKit
import Foundation
import SwiftUI
#if canImport(UIKit)
  import UIKit
  private typealias PlatformImage = UIImage
#elseif canImport(AppKit)
  import AppKit
  private typealias PlatformImage = NSImage
#endif

/// Invite-code device enrollment: the host shows a kc3 compact invite
/// (`kc3.` + base64url payload carrying the household id + secret, no
/// expiry) as a QR + copyable text, and a joining device pastes the code to
/// adopt the household.
///
/// keep-cooking style: the QR is the only "login". The host code is
/// tap-to-show ONLY (never auto-generated on appear); the joiner pastes a
/// code, and joining a *different* household requires an explicit second-tap
/// gate because the switch erases this device's local budget data.
///
/// Navigation contract (settings-insights-polish): this view is
/// intentionally stack-free — no `NavigationStack`/`NavigationView` inside.
/// The host provides the chrome exactly once: Settings presents it in a
/// sheet wrapped in one `NavigationStack` with a Done button. Adding a
/// stack here would render a second nav bar (the "‹ More" + "‹ Settings"
/// double-back).
public struct DeviceEnrollmentView: View {
  /// Posted when a join succeeds; `userInfo["householdID"]` carries the new
  /// household ID so the app root rebuilds stores for it. (SettingsView
  /// has no ownership of stores, so a notification — not a binding — drives
  /// the swap. `onJoin` closures are also supported for previews/tests.)
  public static let didJoinNotification = Notification.Name("den.dollar.deviceDidJoin")

  /// Legacy file identifier (pre-kc3 hosts wrapped a per-file key). Kept so
  /// existing call sites are unchanged; the kc3 host flow derives
  /// everything from `HouseholdIdentity` and ignores it.
  var fileID: String
  var onJoin: ((String) -> Void)?

  @State private var inviteText: String?
  @State private var qrImage: PlatformImage?
  @State private var error: String?
  @State private var joinCode = ""
  /// Optional server invite code (from the host's "Show server code"):
  /// required when the household already has an enrolled device.
  @State private var serverJoinCode = ""
  @State private var joinMessage: String?
  @State private var joinSucceeded = false
  /// Minted single-use server code shown by the host (NOT the kc3 file-key
  /// invite above — this one authorizes server enrollment only).
  @State private var serverCode: String?
  @State private var serverExpiresAt: Date?
  @State private var serverBusy = false
  @State private var serverError: String?
  @State private var serverMints = 0
  /// Joiner-side single-use state: set when a join consumes a pasted
  /// server code (the code is burned — each works once). The field clears
  /// itself on consume so the dead code can't be re-submitted; the note
  /// shows until the next edit (a kc3 edit, or typing a fresh server code).
  @State private var serverCodeConsumed = false
  /// Ticking clock for the live invite countdown (`now` refreshes every
  /// second while this view is alive; rendering derives from it).
  @State private var now = Date()
  private let countdownTimer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
  /// Enrolled-device list (lane: trust-invites): active devices bound to
  /// this household, via `GET /sync/:hash/devices`.
  @State private var devices: [DeviceAuth.EnrolledDevice]?
  @State private var devicesBusy = false
  @State private var devicesError: String?
  /// Monotonic token so a stale loadDevices completion can't overwrite a
  /// newer load's result (loads spawn from .task, join, and Refresh).
  @State private var devicesLoadGeneration = 0
  /// Two-tap self-revoke arm: the server only allows self-revocation, so
  /// only this device's row offers removal, and only on the second tap.
  @State private var revokeArmed = false
  @State private var revokeMessage: String?
  /// Two-device converge checklist: completed step ids for the current
  /// household (persisted per household in `UserDefaults`).
  @State private var checkedSteps: Set<String> = []
  @State private var checklistHousehold: String?
  /// First-tap kc3 text for a *different* household: the Join button flips
  /// to the explicit erase-and-switch gate until the code is edited (which
  /// clears it) or tapped a second time (which proceeds).
  @State private var pendingSwitchCode: String?
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  public init(fileID: String) { self.fileID = fileID; self.onJoin = nil }
  public init(fileID: String, onJoin: ((String) -> Void)?) {
    self.fileID = fileID
    self.onJoin = onJoin
  }

  public var body: some View {
    Form {
      Section {
        Text(TrustCopy.devicesInviteNote)
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      Section("Host a new device") {
        Button("Show invite code") {
          generateInvite()
        }
        if let text = inviteText {
          qrSection(text: text)
        }
        Button(serverCode == nil ? "Show server code" : "Mint fresh code") {
          Task { await generateServerCode() }
        }
        .disabled(serverBusy)
        if serverBusy {
          ProgressView()
        }
        if let code = serverCode {
          serverCodeBlock(code: code)
        }
        if let serverError {
          Text(serverError)
            .font(.footnote)
            .foregroundStyle(.orange)
        }
      }
      // Invite-generation failures sit directly under their button, above
      // the join + enrolled-device + checklist sections added below.
      if let error {
        Section {
          Label(error, systemImage: "exclamationmark.triangle")
            .foregroundStyle(.red)
        }
      }
      Section("Join with a code") {
        TextField("Paste invite code", text: $joinCode)
          .neverAutocapitalize()
          .autocorrectionDisabled()
          .onChange(of: joinCode) { _, _ in
            // Clear on ANY edit so stale messages disappear while typing
            // and an armed household-switch gate disarms for retry (a fresh
            // attempt also clears the consumed-code grey).
            pendingSwitchCode = nil
            joinSucceeded = false
            joinMessage = nil
            serverCodeConsumed = false
          }
        TextField("Server code from host (if asked)", text: $serverJoinCode)
          .neverAutocapitalize()
          .autocorrectionDisabled()
          .onChange(of: serverJoinCode) { _, newValue in
            pendingSwitchCode = nil
            joinSucceeded = false
            joinMessage = nil
            // Typing a fresh code dismisses the used-code note; the
            // programmatic clear on consume (to "") must not.
            if !newValue.isEmpty { serverCodeConsumed = false }
          }
        Button {
          join()
        } label: {
          Text(
            pendingSwitchCode != nil
              ? "Join anyway — erase this device's data" : "Join")
        }
        .disabled(joinCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        if serverCodeConsumed {
          Text("That server code is used — each code works once. The host mints a fresh one per joining device.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        if let joinMessage {
          Text(joinMessage)
            .font(.footnote)
            .foregroundStyle(joinSucceeded ? .green : .secondary)
        }
      }
      enrolledDevicesSection
      convergeChecklistSection
      Section("What deleted data leaves behind") {
        Text("Deleting never erases everywhere at once: it leaves a tombstone — a small marker that tells your other device to remove the same row. Tombstones sync like everything else, so a delete on one device replays as a delete on the other, never as a resurrection. Switching households wipes this device's local data (budget, outbox, tombstones) behind the two-tap gate above, so the old household's rows can't leak into the new one.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
    }
    .navigationTitle("Devices")
    // Read Date() rather than the tick's scheduled fire date: after
    // suspension or a main-thread block the scheduled date is stale.
    .onReceive(countdownTimer) { _ in now = Date() }
    .task { await loadDevices() }
  }

  @ViewBuilder
  private func qrSection(text bundle: String) -> some View {
    #if canImport(UIKit)
      if let qrImage {
        Image(uiImage: qrImage)
          .interpolation(.none)
          .resizable()
          .scaledToFit()
          .frame(maxWidth: 240)
          .frame(maxWidth: .infinity, alignment: .center)
          .accessibilityLabel("Device invite QR code")
      }
    #elseif canImport(AppKit)
      if let qrImage {
        Image(nsImage: qrImage)
          .interpolation(.none)
          .resizable()
          .scaledToFit()
          .frame(maxWidth: 240)
          .frame(maxWidth: .infinity, alignment: .center)
          .accessibilityLabel("Device invite QR code")
      }
    #endif
    Text("Scan with your other device to join this household. The code never expires — hide it when done.")
      .font(.footnote)
      .foregroundStyle(.secondary)
    Text(bundle)
      .font(.caption.monospaced())
      .foregroundStyle(.secondary)
      #if os(iOS)
        .textSelection(.enabled)
      #endif
      .accessibilityLabel("Invite code text")
  }

  /// Host-side server code with 24h polish: the absolute expiry plus a
  /// live countdown. Expired codes grey out with a mint-fresh nudge; minting
  /// again replaces the code on screen (earlier codes stay valid until used
  /// or expired — each works once, so mint one per joining device).
  @ViewBuilder
  private func serverCodeBlock(code: String) -> some View {
    // Fail-closed: an unparseable expiry counts as expired, never valid.
    let expired = DeviceInviteSupport.isExpired(serverExpiresAt, now: now)
    Text(code)
      .font(.caption.monospaced())
      // .secondary floor, never .tertiary — the expired line carries the
      // only instruction a low-vision user has for what to do next.
      .foregroundStyle(.secondary)
      #if os(iOS)
        .textSelection(.enabled)
      #endif
      .accessibilityLabel("Server invite code text")
    if let expiry = serverExpiresAt {
      Text(
        expired
          ? "Expired — mint a fresh code."
          : "\(DeviceInviteSupport.expiryString(for: expiry)) · \(DeviceInviteSupport.countdownString(until: expiry, now: now))"
      )
      .font(.footnote)
      .foregroundStyle(.secondary)
      .accessibilityLabel(expired ? "Server invite code expired" : "Server invite code expiry")
      // Minute-grained value: the visual text ticks per second and must
      // never be re-spoken by a focused VoiceOver element.
      .accessibilityValue(DeviceInviteSupport.voiceOverExpiry(for: expiry, now: now))
      .onChange(of: expired) { _, isExpired in
        if isExpired {
          announceToVoiceOver("Server invite code expired. Mint a fresh code.")
        }
      }
    } else {
      Text("This code's expiry couldn't be read — mint a fresh code to be safe.")
        .font(.footnote)
        .foregroundStyle(.secondary)
        .accessibilityLabel("Server invite code expiry unknown")
        .accessibilityValue("Unknown — treat as expired")
    }
    Text(
      expired
        ? "This code no longer works — mint a fresh one for each joining device."
        : serverMints > 1
          ? "Single use — each joining device needs its own code. Earlier codes still work until used or expired."
          : "Single use — read it to the joining device; it types it below alongside the invite code."
    )
    .font(.footnote)
    .foregroundStyle(.secondary)
  }

  /// Enrolled-device list with self-revoke. Only this device's row offers
  /// removal (the server rejects anyone else's: signer must equal target),
  /// behind a two-tap arm like the erase-and-switch gate.
  @ViewBuilder
  private var enrolledDevicesSection: some View {
    Section("Enrolled devices") {
      if devicesBusy {
        ProgressView()
          .accessibilityLabel("Loading enrolled devices")
      }
      if let devices {
        if devices.isEmpty && revokeMessage == nil {
          Text("No enrolled devices yet — join this device with an invite code above.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        ForEach(devices) { device in
          enrolledDeviceRow(device: device)
        }
      }
      Button("Refresh devices") {
        Task { await loadDevices() }
      }
      .disabled(devicesBusy)
      if let devicesError {
        Text(devicesError)
          .font(.footnote)
          .foregroundStyle(.orange)
      }
      if let revokeMessage {
        Text(revokeMessage)
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      Text("Only this device can remove itself. A removed device stops syncing — rejoining needs a fresh server code from the host, as a new device. If this is the household's only device, the next Sync rejoins it as a new device instead.")
        .font(.footnote)
        .foregroundStyle(.secondary)
    }
  }

  @ViewBuilder
  private func enrolledDeviceInfo(_ device: DeviceAuth.EnrolledDevice) -> some View {
    VStack(alignment: .leading) {
      Text(device.label)
        .font(.body)
      if let boundAt = device.boundAt {
        Text("Enrolled \(boundAt.formatted(date: .abbreviated, time: .omitted))")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
    }
    // One VoiceOver stop for name+date instead of fragments.
    .accessibilityElement(children: .combine)
  }

  @ViewBuilder
  private func selfDeviceControls() -> some View {
    Text("This device")
      .font(.footnote)
      .foregroundStyle(.secondary)
    Button(revokeArmed ? "Tap again to remove" : "Remove", role: .destructive) {
      if revokeArmed {
        Task { await revokeSelf() }
      } else {
        revokeArmed = true
      }
    }
    .disabled(devicesBusy)
    .frame(minHeight: 44)
    .contentShape(Rectangle())
  }

  @ViewBuilder
  private func enrolledDeviceRow(device: DeviceAuth.EnrolledDevice) -> some View {
    let isSelf = device.deviceId == DeviceAuth.currentDeviceId?.uuidString
    VStack(alignment: .leading, spacing: 6) {
      if dynamicTypeSize.isAccessibilitySize {
        // Badge + Remove stack under the name at AX sizes instead of
        // squeezing one HStack row.
        enrolledDeviceInfo(device)
        if isSelf {
          HStack {
            selfDeviceControls()
            Spacer()
          }
        }
      } else {
        HStack {
          enrolledDeviceInfo(device)
          Spacer()
          if isSelf {
            selfDeviceControls()
          }
        }
      }
      if isSelf && revokeArmed {
        // Inline consequence warning (mirrors the join gate): the
        // section footer alone can be off-screen below a long list.
        Text("Tap again to remove this device from the household. It will stop syncing and get a fresh identity.")
          .font(.footnote)
          .foregroundStyle(.orange)
      }
    }
    .accessibilityElement(children: .contain)
  }

  /// Two-device converge checklist: per-household persisted checkmarks plus
  /// a reset. Steps are static copy in `DeviceInviteSupport.convergeSteps`.
  @ViewBuilder
  private var convergeChecklistSection: some View {
    Section("Two-device checklist") {
      ForEach(DeviceInviteSupport.convergeSteps) { step in
        let done = checkedSteps.contains(step.id)
        Button {
          toggleChecklistStep(step.id)
        } label: {
          HStack(alignment: .top) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
              .foregroundStyle(done ? .green : .secondary)
            VStack(alignment: .leading) {
              Text(step.title)
                .font(.body)
                .foregroundStyle(done ? .secondary : .primary)
                .strikethrough(done)
              Text(step.detail)
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
          }
        }
        .buttonStyle(.plain)
        // No label override: title + instructional detail stay the spoken
        // content; completion rides in the value + selected trait.
        .accessibilityValue(done ? "Completed" : "Not completed")
        .accessibilityAddTraits(done ? [.isButton, .isSelected] : [.isButton])
      }
      if !checkedSteps.isEmpty {
        Button("Reset checklist") {
          if let household = checklistHousehold {
            DeviceInviteSupport.resetChecklist(for: household)
            checkedSteps = []
          }
        }
        .font(.footnote)
      }
    }
  }

  /// Short fingerprints for the out-of-band compare: `kid` + first 8 hex of
  /// the household hash, for both the parsed invite and this device.
  private func fingerprints(
    inviteHouseholdId: String, inviteCode: Data
  ) -> (invite: String, local: String) {
    let inviteKid = HouseholdIdentity.kid(for: inviteCode)
    let inviteHash8 = String(
      HouseholdIdentity.householdHash(syncCode: inviteCode, householdId: inviteHouseholdId)
        .prefix(8))
    let invite = "\(inviteKid) · \(inviteHash8)"
    var local = "none"
    if let current = HouseholdIdentity.storedHouseholdId, !current.isEmpty,
      let code = try? HouseholdIdentity.loadSyncCode(householdId: current)
    {
      let kid = HouseholdIdentity.kid(for: code)
      let hash8 = String(
        HouseholdIdentity.householdHash(syncCode: code, householdId: current).prefix(8))
      local = "\(kid) · \(hash8)"
    }
    return (invite, local)
  }

  private func join() {
    guard !joinCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    let candidate = joinCode
    let parsed: (householdId: String, syncCode: Data, hint: String?)
    do {
      parsed = try E2EKeyManager.parseCompact(candidate)
    } catch {
      // Parse failure: the text is not an invite at all, or it looks like
      // one but fails verification (mistyped/tampered).
      pendingSwitchCode = nil
      joinSucceeded = false
      let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.hasPrefix(E2EKeyManager.compactPrefix) {
        joinMessage = "Code does not match — it was mistyped or tampered with."
      } else {
        joinMessage = "That text is not a Dollar Den invite."
      }
      return
    }
    let current = HouseholdIdentity.storedHouseholdId ?? ""
    // Two-tap erase-and-switch gate (decision table in
    // `DeviceInviteSupport.evaluateJoinTap`): the first tap for a different
    // household arms and stops before touching anything destructive; the
    // second identical tap proceeds. Any edit disarms (see onChange).
    switch DeviceInviteSupport.evaluateJoinTap(
      candidate: candidate, candidateHouseholdId: parsed.householdId,
      currentHouseholdId: current, armedCode: pendingSwitchCode)
    {
    case .proceed, .confirmed:
      break
    case .armGate:
      // Show fingerprints so the user can compare out-of-band before the
      // erase-and-switch tap.
      let (invite, local) = fingerprints(
        inviteHouseholdId: parsed.householdId, inviteCode: parsed.syncCode)
      pendingSwitchCode = candidate
      joinSucceeded = false
      joinMessage =
        "This code is for a different household. Compare out-of-band — invite \(invite) vs this device \(local) — then tap Join again to erase this device's local budget data and switch."
      return
    }
    // joinNow never throws: the parse/gate above return early, and server +
    // Keychain failures are reported through joinMessage inside the Task.
    let oldID = HouseholdIdentity.storedHouseholdId
    joinNow(parsed: parsed, candidate: candidate, oldID: oldID)
  }

  /// Server enrollment first, local adoption second: the enroll needs only
  /// the parsed hash (no local state), so a bad server code fails BEFORE
  /// anything local is touched. Enrolling first also covers the household
  /// switch — the binding rebounds to the new household on success.
  @MainActor
  private func joinNow(
    parsed: (householdId: String, syncCode: Data, hint: String?),
    candidate: String, oldID: String?
  ) {
    Task {
      let hash = HouseholdIdentity.householdHash(
        syncCode: parsed.syncCode, householdId: parsed.householdId)
      let trimmed = serverJoinCode.trimmingCharacters(in: .whitespacesAndNewlines)
      do {
        try await DeviceAuth.enrollIfNeeded(
          baseURL: Config.shimBaseURL, householdHash: hash,
          inviteCode: trimmed.isEmpty ? nil : trimmed)
      } catch let authError as DeviceAuth.AuthError where authError == .http(403) {
        // Occupied household and the code is missing/invalid/used: nothing
        // local changed — the host mints a fresh one (single-use, 24h). The
        // armed household-switch gate stays armed (only editing the code
        // disarms it), so the user taps Join again right after pasting the
        // fresh server code instead of re-arming the gate.
        joinSucceeded = false
        joinMessage =
          "The server needs a fresh code from the host: Devices → Show server code (each code works once, then ask for a new one)."
        return
      } catch {
        pendingSwitchCode = nil
        joinSucceeded = false
        joinMessage = "Could not reach the server — check the connection and try again."
        return
      }
      // Single-use: the enroll above burned the server code server-side.
      // Clear the field now (not after acceptInvite) so a later local
      // failure can't leave a dead code re-submittable; a retry re-enrolls
      // idempotently for the same household.
      if !trimmed.isEmpty {
        serverCodeConsumed = true
        serverJoinCode = ""
      }
      do {
        let newID = try HouseholdIdentity.acceptInvite(candidate)
        if let old = oldID, old != newID {
          wipeLocalData(forHousehold: old)
        }
        UserDefaults.standard.set(newID, forKey: "den.dollar.householdID")
        NotificationCenter.default.post(
          name: Self.didJoinNotification,
          object: nil,
          userInfo: ["householdID": newID])
        onJoin?(newID)
        pendingSwitchCode = nil
        joinSucceeded = true
        // A successful switch invalidates any displayed host invite.
        inviteText = nil
        qrImage = nil
        error = nil
        joinMessage =
          "Device joined! This device now shares the household budget. If the budget looks empty, tap Sync now — then restart the app."
        refreshChecklist(for: newID)
        Task { await loadDevices() }
      } catch let keyError as E2EKeyManager.KeyError where keyError == .invalidInvite {
        pendingSwitchCode = nil
        joinSucceeded = false
        joinMessage = "Code does not match — it was mistyped or tampered with."
      } catch {
        pendingSwitchCode = nil
        joinSucceeded = false
        joinMessage = "Could not save the new household on this device. Try again."
      }
    }
  }

  /// Erase the OLD household's local data after a household switch: delete
  /// its budget/outbox/deferred files (including `outbox.json.corrupt-*`
  /// move-aside backups, matched by `outbox.json` prefix), its Keychain
  /// secret + file key, and its v1 + v2 cursor/applied UserDefaults keys so
  /// the next sync for that household starts clean. The new household's
  /// stores are rebuilt
  /// by the app root on `didJoinNotification`.
  private func wipeLocalData(forHousehold oldID: String) {
    // Derive the old v2 hash BEFORE deleting Keychain material.
    var oldHash: String?
    if let secret = try? HouseholdIdentity.loadSyncCode(householdId: oldID) {
      oldHash = HouseholdIdentity.householdHash(syncCode: secret, householdId: oldID)
    }
    let directory = HouseholdPaths.directory(for: oldID)
    if let files = try? FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
    {
      for url in files
      where url.lastPathComponent.hasPrefix("budget-")
        || url.lastPathComponent.hasPrefix("outbox.json")
        || url.lastPathComponent.hasPrefix("deferred-")
      {
        try? FileManager.default.removeItem(at: url)
      }
    }
    // Keychain: old household secret + file key.
    E2EKeyManager.deleteFileKey(fileID: HouseholdIdentity.accountName(for: oldID))
    E2EKeyManager.deleteFileKey(fileID: oldID)
    // Converge checklist: per-household persisted checkmarks — the old
    // household's rows are gone, so its checklist goes too.
    DeviceInviteSupport.resetChecklist(for: oldID)
    // V1 cursors.
    UserDefaults.standard.removeObject(forKey: SyncEngine.sinceKey(for: oldID))
    UserDefaults.standard.removeObject(forKey: SyncEngine.merkleKey(for: oldID))
    // V2 cursors/applied: per-hash keys — removable only when the hash was
    // derivable before the Keychain delete. Otherwise they remain on disk
    // (per-hash namespaced, never read again for this household).
    if let oldHash {
      UserDefaults.standard.removeObject(forKey: SyncEngine.v2SinceKey(for: oldHash))
      UserDefaults.standard.removeObject(forKey: SyncEngine.v2SeqKey(for: oldHash))
      UserDefaults.standard.removeObject(forKey: SyncEngine.v2AppliedKey(for: oldHash))
    }
  }

  /// Mint a single-use server invite for a joining device: enroll first
  /// (binds this host if it enrolled before the binding migration), then
  /// mint. The code authorizes *server enrollment* only — the file key still
  /// travels via the kc3 invite above. Failures surface as text; a stale code
  /// is never left on screen. Minting again replaces the displayed code
  /// (mint-fresh): earlier codes stay valid until used or expired.
  @MainActor
  private func generateServerCode() async {
    serverBusy = true
    serverError = nil
    serverCode = nil
    serverExpiresAt = nil
    defer { serverBusy = false }
    do {
      let householdId = try HouseholdIdentity.ensureIdentity()
      let syncCode = try HouseholdIdentity.loadSyncCode(householdId: householdId)
      let hash = HouseholdIdentity.householdHash(
        syncCode: syncCode, householdId: householdId)
      try await DeviceAuth.enrollIfNeeded(baseURL: Config.shimBaseURL, householdHash: hash)
      let invite = try await DeviceAuth.mintInviteCode(
        baseURL: Config.shimBaseURL, householdHash: hash)
      serverCode = invite.code
      serverExpiresAt = DeviceInviteSupport.parseExpiry(invite.expiresAt)
      serverMints += 1
      refreshChecklist(for: householdId)
    } catch let authError as DeviceAuth.AuthError where authError == .http(403) {
      serverError =
        "This device is not enrolled for the household — join it with a server code first."
    } catch {
      // Fixed copy only: system detail never reaches the screen.
      serverError = "Could not mint a server code — check the connection and try again."
    }
  }

  /// Load the enrolled-device list WITHOUT enrolling: no server side
  /// effects on appear — an unenrolled device gets guidance, not a binding.
  @MainActor
  private func loadDevices() async {
    // A refresh must never leave a stale two-tap revoke arm behind.
    revokeArmed = false
    devicesLoadGeneration += 1
    let generation = devicesLoadGeneration
    devicesBusy = true
    defer { devicesBusy = false }
    var householdId: String?
    do {
      let id = try HouseholdIdentity.ensureIdentity()
      householdId = id
      let syncCode = try HouseholdIdentity.loadSyncCode(householdId: id)
      let hash = HouseholdIdentity.householdHash(
        syncCode: syncCode, householdId: id)
      let loaded = try await DeviceAuth.listDevices(
        baseURL: Config.shimBaseURL, householdHash: hash)
      guard generation == devicesLoadGeneration else { return }
      devices = loaded
      devicesError = nil
      refreshChecklist(for: id)
    } catch let authError as DeviceAuth.AuthError where authError == .http(403) {
      guard generation == devicesLoadGeneration else { return }
      devices = nil
      devicesError =
        "This device is not enrolled for the household — join with an invite code above first."
      if let householdId { refreshChecklist(for: householdId) }
    } catch let authError as DeviceAuth.AuthError where authError == .http(401) {
      guard generation == devicesLoadGeneration else { return }
      // Just revoked in this sheet: credentials rotated to a fresh
      // server-unknown identity, so a refresh 401s by design — keep the
      // pruned list and the revoke message instead of wiping both.
      if revokeMessage == nil {
        devices = nil
        devicesError =
          "This device was removed — join again with a fresh server code from the host."
      }
      if let householdId { refreshChecklist(for: householdId) }
    } catch {
      guard generation == devicesLoadGeneration else { return }
      devicesError = "Could not load devices — check the connection and tap Refresh devices."
      if let householdId { refreshChecklist(for: householdId) }
    }
  }

  /// Self-revoke behind the two-tap arm, then rotate to fresh credentials:
  /// a revoked device re-enrolling gets 410, so rejoining means a NEW
  /// deviceId plus a fresh server code from the host (sole-device
  /// exception: the next Sync re-claims the empty household). Ambiguous
  /// transport failures are probed in `DeviceAuth.revokeThisDevice` so a
  /// lost response can't strand the device half-revoked — see its doc
  /// for the phase split. The list is pruned locally (no reload: the
  /// rotated credentials are unknown to the server, so a list fetch
  /// would 401 and wipe the list with an error).
  @MainActor
  private func revokeSelf() async {
    let revokedId = DeviceAuth.currentDeviceId?.uuidString
    devicesBusy = true
    defer {
      devicesBusy = false
      revokeArmed = false
    }
    do {
      let householdId = try HouseholdIdentity.ensureIdentity()
      let syncCode = try HouseholdIdentity.loadSyncCode(householdId: householdId)
      let hash = HouseholdIdentity.householdHash(
        syncCode: syncCode, householdId: householdId)
      try await DeviceAuth.revokeThisDevice(
        baseURL: Config.shimBaseURL, householdHash: hash)
      let message =
        "This device was removed and given a fresh identity. To rejoin, ask the host for a fresh server code and join again — unless this is the household's only device, in which case the next Sync rejoins it as a new device."
      revokeMessage = message
      if let revokedId {
        devices = devices?.filter { $0.deviceId != revokedId }
      }
      announceToVoiceOver(message)
    } catch let authError as DeviceAuth.AuthError where authError == .rotationFailed {
      // Server committed the revocation; only the local identity save
      // failed. The device IS removed — never report a false failure.
      let message =
        "This device was removed from the household. Saving its fresh identity failed on this device — it will heal automatically on the next sync."
      revokeMessage = message
      if let revokedId {
        devices = devices?.filter { $0.deviceId != revokedId }
      }
      announceToVoiceOver(message)
    } catch let authError as DeviceAuth.AuthError where authError == .revokeUncertain {
      revokeMessage = nil
      let message =
        "Couldn't confirm the removal — the server may have removed this device. Tap Sync now to check, then Refresh devices."
      devicesError = message
      announceToVoiceOver(message)
    } catch {
      revokeMessage = nil
      let message = "Could not remove this device — check the connection and try again."
      devicesError = message
      announceToVoiceOver(message)
    }
  }

  /// One-shot VoiceOver announcement for async/crossing results (the
  /// codebase pattern: TransactionDetailView). No-op off iOS.
  private func announceToVoiceOver(_ message: String) {
    #if canImport(UIKit)
      UIAccessibility.post(notification: .announcement, argument: message)
    #endif
  }

  /// (Re)load the converge checklist for a household.
  private func refreshChecklist(for householdId: String) {
    checklistHousehold = householdId
    checkedSteps = DeviceInviteSupport.completedSteps(for: householdId)
  }

  private func toggleChecklistStep(_ id: String) {
    guard let household = checklistHousehold
      ?? HouseholdIdentity.storedHouseholdId
    else { return }
    if checklistHousehold == nil { refreshChecklist(for: household) }
    let done = !checkedSteps.contains(id)
    DeviceInviteSupport.setStep(id, completed: done, for: household)
    checkedSteps = DeviceInviteSupport.completedSteps(for: household)
  }

  /// Build the kc3 compact export for the host (householdId + 32-byte
  /// syncCode, `nil` hint for the built-in server) and render both the text
  /// and the `CIQRCodeGenerator` image from the kc3 string bytes. kc3 codes
  /// never expire, so there is no TTL tick and no fallback envelope.
  private func generateInvite() {
    do {
      let householdId = try HouseholdIdentity.ensureIdentity()
      UserDefaults.standard.set(householdId, forKey: "den.dollar.householdID")
      let syncCode = try HouseholdIdentity.loadSyncCode(householdId: householdId)
      // Align the file key FROM the syncCode (overwrite): the host seals
      // with the file key, so it must equal the secret the invite carries.
      // A Keychain failure propagates — no unusable invite is shown.
      try E2EKeyManager.storeRawKey(syncCode, fileID: householdId)
      let code = E2EKeyManager.exportCompact(
        householdId: householdId, syncCode: syncCode, hint: nil)
      guard !code.isEmpty, let payload = code.data(using: .utf8) else {
        throw E2EKeyManager.KeyError.generationFailed
      }
      inviteText = code
      qrImage = renderQRImage(data: payload)
      self.error = nil
      refreshChecklist(for: householdId)
    } catch {
      // Never leave a stale invite visible after a failure.
      inviteText = nil
      qrImage = nil
      self.error = "Could not generate an invite on this device."
    }
  }

  /// Rendered ONCE per Show tap; the body only reads the stored image.
  private func renderQRImage(data payload: Data) -> PlatformImage? {
    guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
    filter.setValue(payload, forKey: "inputMessage")
    filter.setValue("M", forKey: "inputCorrectionLevel")
    guard let output = filter.outputImage else { return nil }
    let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
    let context = CIContext()
    guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
    #if canImport(UIKit)
      return UIImage(cgImage: cg)
    #elseif canImport(AppKit)
      return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    #else
      return nil
    #endif
  }
}
