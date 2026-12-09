import Combine
import Foundation

#if canImport(LocalAuthentication)
  import LocalAuthentication
#endif

/// Opt-in app lock (lane F): Face ID / Touch ID with device-passcode
/// fallback, default OFF.
///
/// - `isEnabled` defaults to `false` (absent key). Nothing locks until the
///   user opts in from Settings.
/// - Unlock uses the `.deviceOwnerAuthentication` policy: biometrics when
///   enrolled, device passcode as the fallback. No custom passcode is
///   invented, stored, or synced.
/// - No-biometrics grace: devices without enrolled biometrics still unlock
///   via device passcode (`canEvaluate` is checked against
///   `.deviceOwnerAuthentication`, not `.deviceOwnerAuthenticationWithBiometrics`).
///   Only a device with NO passcode at all reports `canAuthenticate == false`,
///   and enabling there simply never locks (fail-open setup, never a
///   brick-the-app dead end). The same fail-open applies if the passcode is
///   REMOVED after enabling: `refresh()`/`unlock()` see
///   `canAuthenticate == false`, persist the lock off, and unlock — with no
///   credential left to protect there is nothing to gate, and stranding the
///   user behind an unsatisfiable prompt would be a permanent brick.
/// - Keychain semantics unchanged: this lock gates the UI only. It never
///   reads, writes, rotates, or re-wraps `E2EKeyManager` / `HouseholdIdentity`
///   secrets. (Pinned by `AppLockTests.testToggleTouchesOnlyItsOwnKeys`.)
/// - `LocalAuthentication` lives behind the `Authenticator` protocol; tests
///   inject fakes, the UI injects `LiveAuthenticator`.
///
/// Foundation + Combine only, except the live authenticator.
public enum AppLock {
  public static let enabledKey = "den.dollar.applock.enabled"

  /// Injectable UserDefaults (tests pass an isolated suite).
  public static var defaults: UserDefaults = .standard

  /// Default OFF — absent key reads `false`.
  public static var isEnabled: Bool {
    defaults.bool(forKey: enabledKey)
  }

  public static func setEnabled(_ enabled: Bool) {
    defaults.set(enabled, forKey: enabledKey)
  }

  /// Biometry available on this device, for UI labels + grace messaging.
  public enum BiometryKind: Equatable {
    case none
    case touchID
    case faceID
    case opticID
    case unknown
  }

  /// Authentication edge. `canAuthenticate` answers "could an unlock even
  /// run here" (passcode counts — biometrics need not be enrolled).
  public protocol Authenticator {
    var biometryKind: BiometryKind { get }
    func canAuthenticate() -> Bool
    /// Returns `true` on successful unlock. Never throws: failures
    /// (cancel, fallback, lockout, no passcode) are all `false`.
    func authenticate(reason: String) async -> Bool
  }

  #if canImport(LocalAuthentication)
    /// Live authenticator: `.deviceOwnerAuthentication` (biometrics with
    /// device-passcode fallback). One `LAContext` per attempt — contexts
    /// are single-use after a failure/lockout.
    public final class LiveAuthenticator: Authenticator {
      public init() {}

      // Probed once: `biometryType` can transiently read `.none` during
      // biometry lockout, and the UI reads this on every body pass — a
      // Face ID device must not relabel itself passcode-only mid-lockout.
      private var cachedKind: BiometryKind?

      public var biometryKind: BiometryKind {
        if let cachedKind { return cachedKind }
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
        let kind: BiometryKind
        switch context.biometryType {
        case .touchID: kind = .touchID
        case .faceID: kind = .faceID
        case .opticID: kind = .opticID
        case .none: kind = .none
        @unknown default: kind = .unknown
        }
        cachedKind = kind
        return kind
      }

      public func canAuthenticate() -> Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
      }

      public func authenticate(reason: String) async -> Bool {
        let context = LAContext()
        context.localizedCancelTitle = "Cancel"
        do {
          return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        } catch {
          return false
        }
      }
    }
  #endif

  /// Fallback authenticator for previews and platforms without
  /// `LocalAuthentication`: reports no biometry and can never authenticate,
  /// so enabling is refused instead of bricking the app.
  public struct UnavailableAuthenticator: Authenticator {
    public init() {}
    public var biometryKind: BiometryKind { .unknown }
    public func canAuthenticate() -> Bool { false }
    public func authenticate(reason: String) async -> Bool { false }
  }

  /// Live authenticator on Apple platforms, inert fallback elsewhere.
  public static func makeDefaultAuthenticator() -> Authenticator {
    #if canImport(LocalAuthentication)
      return LiveAuthenticator()
    #else
      return UnavailableAuthenticator()
    #endif
  }

  /// Observable lock state owned by the app root. Plain logic (no SwiftUI):
  /// `isLocked` starts `false` and only becomes `true` via `lockNow()` /
  /// `lockOnBackground()` while enabled — enabling never locks immediately
  /// (the user just proved presence by toggling).
  @MainActor
  public final class Store: ObservableObject {
    @Published public private(set) var isEnabled: Bool = AppLock.isEnabled
    @Published public private(set) var isLocked: Bool = false
    @Published public private(set) var lastUnlockFailed: Bool = false

    private let authenticator: Authenticator

    /// Bumped on every lock/disable transition. An `unlock()` in flight
    /// captures the generation at start and only applies its result if the
    /// generation is unchanged — an auth completing AFTER the user
    /// backgrounded (which locked again) must not silently unlock.
    private var lockGeneration = 0

    public init(authenticator: Authenticator) {
      self.authenticator = authenticator
    }

    public var biometryKind: BiometryKind { authenticator.biometryKind }

    /// Human label for the toggle, adapting to the device.
    public var toggleTitle: String {
      switch authenticator.biometryKind {
      case .faceID: return "Require Face ID"
      case .touchID: return "Require Touch ID"
      case .opticID: return "Require Optic ID"
      case .none, .unknown: return "Require device passcode"
      }
    }

    /// Sync in-memory state with persisted defaults WITHOUT locking.
    /// Foreground returns use this (never `reconcile()`): a transient
    /// `.inactive → .active` interruption (Control Center, notification
    /// banner, the unlock prompt itself) must not re-lock an app the user
    /// just unlocked. Also fails open — persisted lock switched off,
    /// gate opened — when the device can no longer authenticate at all
    /// (passcode removed after enabling; see the type docs).
    public func refresh() {
      isEnabled = AppLock.isEnabled
      if !isEnabled {
        isLocked = false
        lockGeneration += 1
        return
      }
      if !authenticator.canAuthenticate() {
        AppLock.setEnabled(false)
        isEnabled = false
        isLocked = false
        lastUnlockFailed = false
        lockGeneration += 1
      }
    }

    /// Opt in. Persists `true`; does NOT lock (the user is present).
    /// No-op when the device cannot authenticate at all (no passcode):
    /// enabling there would brick the app behind an unsatisfiable gate.
    @discardableResult
    public func enable() -> Bool {
      guard authenticator.canAuthenticate() else { return false }
      AppLock.setEnabled(true)
      isEnabled = true
      isLocked = false
      lastUnlockFailed = false
      return true
    }

    /// Opt out. Persists `false` FIRST, then unlocks — off stays off even
    /// if the process dies between the two.
    public func disable() {
      AppLock.setEnabled(false)
      isEnabled = false
      isLocked = false
      lastUnlockFailed = false
      lockGeneration += 1
    }

    /// Immediate "Lock now" for the Settings button. Only locks when
    /// enabled; otherwise a no-op (never a surprise gate).
    public func lockNow() {
      guard isEnabled else { return }
      isLocked = true
      lastUnlockFailed = false
      lockGeneration += 1
    }

    /// Background transition: lock only when the user opted in.
    public func lockOnBackground() {
      lockNow()
    }

    /// Attempt unlock. No-op (stays locked, no failure flag) when disabled —
    /// the gate is not shown then anyway. Returns the outcome.
    @discardableResult
    public func unlock(reason: String) async -> Bool {
      guard isEnabled else { return true }
      let generation = lockGeneration
      let ok = await authenticator.authenticate(reason: reason)
      // A lock/disable landed while the prompt was up (e.g. the user
      // backgrounded mid-auth): the stale result must not open the gate.
      guard generation == lockGeneration else { return ok }
      if ok {
        isLocked = false
        lastUnlockFailed = false
      } else if !authenticator.canAuthenticate() {
        // Passcode removed after enabling: no credential exists to
        // satisfy, so fail open instead of looping "try again" forever.
        AppLock.setEnabled(false)
        isEnabled = false
        isLocked = false
        lastUnlockFailed = false
        lockGeneration += 1
      } else {
        lastUnlockFailed = true
      }
      return ok
    }

    /// BOOT-ONLY reconcile: sync with persisted defaults, then shut the
    /// gate if enabled. A disabled lock never reports locked, whatever
    /// the flag held. An enabled lock always reports locked here: a fresh
    /// process has no proof of presence yet, so the gate starts shut
    /// (cold-start lock) and only a successful `unlock` opens it.
    ///
    /// Foreground returns must call `refresh()` instead — calling this on
    /// every `.active` re-locks after transient interruptions (and races
    /// with `unlock()`'s own `.inactive → .active` cycle). Background
    /// re-lock is handled by `lockOnBackground()`.
    public func reconcile() {
      refresh()
      if isEnabled {
        isLocked = true
        lockGeneration += 1
      }
    }
  }
}
