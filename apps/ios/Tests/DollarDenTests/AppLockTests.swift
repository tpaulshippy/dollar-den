import Foundation
import XCTest

@testable import DollarDen

/// Lane F app lock: default-off opt-in, passcode fallback, lock-now,
/// no-biometrics grace, Keychain semantics unchanged. A fake authenticator
/// stands in for `LAContext` — these tests never prompt for biometrics.
@MainActor
final class AppLockTests: XCTestCase {
  private final class FakeAuthenticator: AppLock.Authenticator {
    var biometryKind: AppLock.BiometryKind
    var canAuth: Bool
    var result: Bool
    var attempts = 0
    var lastReason: String?
    /// When set, `authenticate` suspends until `releaseHold()` — lets a
    /// test interleave a re-lock while an unlock is in flight.
    var holdResult: Bool?
    private var holdContinuation: CheckedContinuation<Bool, Never>?

    init(
      biometryKind: AppLock.BiometryKind = .faceID, canAuth: Bool = true,
      result: Bool = true
    ) {
      self.biometryKind = biometryKind
      self.canAuth = canAuth
      self.result = result
    }

    func canAuthenticate() -> Bool { canAuth }

    func authenticate(reason: String) async -> Bool {
      attempts += 1
      lastReason = reason
      if holdResult != nil {
        return await withCheckedContinuation { continuation in
          holdContinuation = continuation
        }
      }
      return result
    }

    func releaseHold() {
      guard let holdResult, let holdContinuation else { return }
      self.holdResult = nil
      self.holdContinuation = nil
      holdContinuation.resume(returning: holdResult)
    }
  }

  private var suiteName: String!
  private var suite: UserDefaults!
  private var saved: UserDefaults!

  override func setUp() {
    super.setUp()
    suiteName = "test-applock-\(UUID().uuidString)"
    suite = UserDefaults(suiteName: suiteName)!
    saved = AppLock.defaults
    AppLock.defaults = suite
  }

  override func tearDown() {
    AppLock.defaults = saved
    suite.removePersistentDomain(forName: suiteName)
    super.tearDown()
  }

  // MARK: - Default off

  func testDefaultOffNeverLocked() {
    XCTAssertFalse(AppLock.isEnabled, "app lock defaults OFF")
    let store = AppLock.Store(authenticator: FakeAuthenticator())
    XCTAssertFalse(store.isEnabled)
    XCTAssertFalse(store.isLocked)
  }

  // MARK: - Enable / disable

  func testEnablePersistsWithoutLocking() {
    let store = AppLock.Store(authenticator: FakeAuthenticator())
    XCTAssertTrue(store.enable())
    XCTAssertTrue(store.isEnabled)
    XCTAssertTrue(AppLock.isEnabled)
    XCTAssertFalse(store.isLocked, "enabling never locks — the user is present")
  }

  func testEnableRefusedWhenNothingCanAuthenticate() {
    let store = AppLock.Store(
      authenticator: FakeAuthenticator(biometryKind: .none, canAuth: false))
    XCTAssertFalse(
      store.enable(), "no passcode at all: enabling would brick the app")
    XCTAssertFalse(store.isEnabled)
    XCTAssertFalse(AppLock.isEnabled)
    XCTAssertFalse(store.isLocked)
  }

  func testDisableUnlocksAndPersistsOffFirst() {
    let store = AppLock.Store(authenticator: FakeAuthenticator())
    XCTAssertTrue(store.enable())
    store.lockNow()
    XCTAssertTrue(store.isLocked)
    store.disable()
    XCTAssertFalse(store.isEnabled)
    XCTAssertFalse(AppLock.isEnabled)
    XCTAssertFalse(store.isLocked, "opt-out always leaves the app open")
    XCTAssertFalse(store.lastUnlockFailed)
  }

  // MARK: - Lock state

  func testLockNowOnlyWhenEnabled() {
    let store = AppLock.Store(authenticator: FakeAuthenticator())
    store.lockNow()
    XCTAssertFalse(store.isLocked, "disabled: lock-now is a no-op")
    XCTAssertTrue(store.enable())
    store.lockNow()
    XCTAssertTrue(store.isLocked)
  }

  func testLockOnBackgroundFollowsEnabled() {
    let store = AppLock.Store(authenticator: FakeAuthenticator())
    store.lockOnBackground()
    XCTAssertFalse(store.isLocked)
    XCTAssertTrue(store.enable())
    store.lockOnBackground()
    XCTAssertTrue(store.isLocked)
  }

  func testUnlockSuccessClearsGate() async {
    let auth = FakeAuthenticator(result: true)
    let store = AppLock.Store(authenticator: auth)
    XCTAssertTrue(store.enable())
    store.lockNow()
    let ok = await store.unlock(reason: "Unlock DollarDen")
    XCTAssertTrue(ok)
    XCTAssertFalse(store.isLocked)
    XCTAssertFalse(store.lastUnlockFailed)
    XCTAssertEqual(auth.attempts, 1)
    XCTAssertEqual(auth.lastReason, "Unlock DollarDen")
  }

  func testUnlockFailureStaysLockedAndFlags() async {
    let auth = FakeAuthenticator(result: false)
    let store = AppLock.Store(authenticator: auth)
    XCTAssertTrue(store.enable())
    store.lockNow()
    let ok = await store.unlock(reason: "Unlock DollarDen")
    XCTAssertFalse(ok)
    XCTAssertTrue(store.isLocked, "failed unlock keeps the gate shut")
    XCTAssertTrue(store.lastUnlockFailed)
    // A later success clears the flag.
    auth.result = true
    let recovered = await store.unlock(reason: "Unlock DollarDen")
    XCTAssertTrue(recovered)
    XCTAssertFalse(store.isLocked)
    XCTAssertFalse(store.lastUnlockFailed)
  }

  func testUnlockWhileDisabledIsTriviallyOpen() async {
    let auth = FakeAuthenticator(result: false)
    let store = AppLock.Store(authenticator: auth)
    let trivial = await store.unlock(reason: "unused")
    XCTAssertTrue(trivial)
    XCTAssertEqual(auth.attempts, 0, "disabled: never touches biometrics")
  }

  func testReconcileNeverReportsLockedWhileDisabled() {
    let store = AppLock.Store(authenticator: FakeAuthenticator())
    XCTAssertTrue(store.enable())
    store.lockNow()
    XCTAssertTrue(store.isLocked)
    // Simulate an external defaults wipe (e.g. sign-out hygiene).
    AppLock.setEnabled(false)
    store.reconcile()
    XCTAssertFalse(store.isEnabled)
    XCTAssertFalse(store.isLocked)
  }

  func testRefreshAdoptsExternalEnable() {
    let store = AppLock.Store(authenticator: FakeAuthenticator())
    XCTAssertFalse(store.isEnabled)
    AppLock.setEnabled(true)
    store.refresh()
    XCTAssertTrue(store.isEnabled)
    XCTAssertFalse(store.isLocked, "refresh alone never locks")
  }

  func testReconcileLocksWhenEnabledColdStart() {
    // A fresh process with a persisted opt-in must gate immediately:
    // nothing has proven presence yet.
    AppLock.setEnabled(true)
    let cold = AppLock.Store(authenticator: FakeAuthenticator())
    XCTAssertFalse(cold.isLocked, "init alone never locks (no proof either way)")
    cold.reconcile()
    XCTAssertTrue(cold.isLocked, "launch reconcile shuts the gate")
  }

  func testReconcileUnlocksWhenDisabled() {
    AppLock.setEnabled(true)
    let store = AppLock.Store(authenticator: FakeAuthenticator())
    store.reconcile()
    XCTAssertTrue(store.isLocked)
    AppLock.setEnabled(false)
    store.reconcile()
    XCTAssertFalse(store.isEnabled)
    XCTAssertFalse(store.isLocked)
  }

  // MARK: - No-biometrics grace + labels

  func testNoBiometricsWithPasscodeStillLocks() async {
    let store = AppLock.Store(
      authenticator: FakeAuthenticator(biometryKind: .none, canAuth: true))
    XCTAssertTrue(
      store.enable(), "passcode-only devices can still opt in (grace)")
    store.lockNow()
    XCTAssertTrue(store.isLocked)
    let passcodeOk = await store.unlock(reason: "Unlock DollarDen")
    XCTAssertTrue(passcodeOk)
    XCTAssertFalse(store.isLocked)
  }

  func testToggleTitleAdaptsToDevice() {
    XCTAssertEqual(
      AppLock.Store(authenticator: FakeAuthenticator(biometryKind: .faceID)).toggleTitle,
      "Require Face ID")
    XCTAssertEqual(
      AppLock.Store(authenticator: FakeAuthenticator(biometryKind: .touchID)).toggleTitle,
      "Require Touch ID")
    XCTAssertEqual(
      AppLock.Store(authenticator: FakeAuthenticator(biometryKind: .none)).toggleTitle,
      "Require device passcode")
    XCTAssertEqual(
      AppLock.Store(authenticator: FakeAuthenticator(biometryKind: .opticID)).toggleTitle,
      "Require Optic ID")
    XCTAssertEqual(
      AppLock.Store(authenticator: FakeAuthenticator(biometryKind: .unknown)).toggleTitle,
      "Require device passcode")
  }

  // MARK: - Keychain semantics unchanged

  func testToggleTouchesOnlyItsOwnKeys() {
    // Seed sentinels: pre-existing keys/values must survive untouched, and
    // the only key the lock may add/change is its own. (Keychain is a
    // separate store entirely; the no-Security-import boundary in
    // AppLock.swift is what keeps the lock UI-only — grep-enforced, not
    // provable from here.)
    suite.set("keep-me", forKey: "sentinel.string")
    suite.set(42, forKey: "sentinel.int")
    suite.set(["a": 1], forKey: "sentinel.dict")
    // Snapshot AFTER seeding (the host process contributes volatile keys
    // to named suites on macOS — diffing is the only sound formulation).
    let before = Set(suite.dictionaryRepresentation().keys)
    let store = AppLock.Store(authenticator: FakeAuthenticator())
    XCTAssertTrue(store.enable())
    store.lockNow()
    store.disable()
    XCTAssertEqual(suite.string(forKey: "sentinel.string"), "keep-me")
    XCTAssertEqual(suite.integer(forKey: "sentinel.int"), 42)
    XCTAssertEqual(
      (suite.dictionary(forKey: "sentinel.dict") as? [String: Int]), ["a": 1],
      "pre-existing keys survive enable/lock/disable untouched")
    let added = Set(suite.dictionaryRepresentation().keys).subtracting(before)
    XCTAssertTrue(
      added.isSubset(of: [AppLock.enabledKey]),
      "the lock persists exactly one key of its own (added: \(added))")
    XCTAssertTrue(
      before.isSubset(of: Set(suite.dictionaryRepresentation().keys)),
      "nothing pre-existing was removed")
    XCTAssertFalse(AppLock.isEnabled, "final state after disable is off")
  }

  // MARK: - Foreground refresh must not re-lock (review P1-1)

  func testRefreshAfterUnlockDoesNotRelock() async {
    let auth = FakeAuthenticator(result: true)
    let store = AppLock.Store(authenticator: auth)
    XCTAssertTrue(store.enable())
    store.lockNow()
    let ok = await store.unlock(reason: "Unlock DollarDen")
    XCTAssertTrue(ok)
    XCTAssertFalse(store.isLocked)
    // Foreground return (Control Center dismissed, LA prompt cycle done)
    // calls refresh(), NOT reconcile(): the unlocked app stays open.
    store.refresh()
    XCTAssertFalse(store.isLocked, "refresh must never re-lock after unlock")
  }

  func testRefreshPreservesLockWhenEnabled() {
    let store = AppLock.Store(authenticator: FakeAuthenticator())
    XCTAssertTrue(store.enable())
    store.lockNow()
    store.refresh()
    XCTAssertTrue(store.isLocked, "refresh syncs state; it does not unlock")
    XCTAssertTrue(store.isEnabled)
  }

  // MARK: - Passcode removed after enabling fails open (review P1-2)

  func testPasscodeRemovedAfterEnableFailsOpenOnReconcile() {
    let auth = FakeAuthenticator(canAuth: true)
    let store = AppLock.Store(authenticator: auth)
    XCTAssertTrue(store.enable())
    auth.canAuth = false  // passcode removed in iOS Settings
    store.reconcile()
    XCTAssertFalse(store.isEnabled, "no credential left: lock turns itself off")
    XCTAssertFalse(AppLock.isEnabled, "fail-open persists — never a brick")
    XCTAssertFalse(store.isLocked)
  }

  func testPasscodeRemovedFailsOpenOnUnlock() async {
    let auth = FakeAuthenticator(canAuth: true, result: false)
    let store = AppLock.Store(authenticator: auth)
    XCTAssertTrue(store.enable())
    store.lockNow()
    auth.canAuth = false
    let ok = await store.unlock(reason: "Unlock DollarDen")
    XCTAssertFalse(ok, "the attempt itself still fails")
    XCTAssertFalse(store.isLocked, "but the gate opens instead of looping forever")
    XCTAssertFalse(store.isEnabled)
    XCTAssertFalse(AppLock.isEnabled)
    XCTAssertFalse(store.lastUnlockFailed)
  }

  // MARK: - Unlock completing after a re-lock is discarded (generation guard)

  func testUnlockCompletingAfterRelockDoesNotUnlock() async {
    let auth = FakeAuthenticator(result: true)
    auth.holdResult = true
    let store = AppLock.Store(authenticator: auth)
    XCTAssertTrue(store.enable())
    store.lockNow()
    let pending = Task { await store.unlock(reason: "Unlock DollarDen") }
    // Wait until the prompt is actually in flight, then background-lock.
    while auth.attempts == 0 { await Task.yield() }
    store.lockOnBackground()
    auth.releaseHold()
    _ = await pending.value
    XCTAssertTrue(
      store.isLocked,
      "a stale unlock result must not open a gate re-locked underneath it")
  }
}
