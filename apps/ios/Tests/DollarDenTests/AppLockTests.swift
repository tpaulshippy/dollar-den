import Foundation
import XCTest

@testable import DollarDen

/// Lane F app lock: default-off opt-in, passcode fallback, lock-now,
/// no-biometrics grace, Keychain semantics unchanged. A fake authenticator
/// stands in for `LAContext` — these tests never prompt for biometrics.
final class AppLockTests: XCTestCase {
  private final class FakeAuthenticator: AppLock.Authenticator {
    var biometryKind: AppLock.BiometryKind
    var canAuth: Bool
    var result: Bool
    var attempts = 0
    var lastReason: String?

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
      return result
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
    XCTAssertEqual(auth.attempts, 1)
    XCTAssertEqual(auth.lastReason, "Unlock DollarDen")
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
  }

  // MARK: - Keychain semantics unchanged

  func testToggleTouchesOnlyItsOwnKeys() {
    let before = Set(suite.dictionaryRepresentation().keys)
    let store = AppLock.Store(authenticator: FakeAuthenticator())
    XCTAssertTrue(store.enable())
    store.lockNow()
    store.disable()
    let after = Set(suite.dictionaryRepresentation().keys)
    let changed = after.subtracting(before)
    XCTAssertEqual(
      changed, [AppLock.enabledKey],
      "the lock persists exactly one key; E2E/Keychain entries are never "
        + "touched (the module imports no Security — compiler-enforced)")
  }
}
