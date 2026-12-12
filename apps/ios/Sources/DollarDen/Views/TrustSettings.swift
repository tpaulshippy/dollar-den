import Foundation
import SwiftUI

#if canImport(UIKit)
  import UIKit
#endif

// MARK: - App lock (lane F)

/// Settings section for the opt-in Face ID / passcode lock. Default OFF;
/// enabling never locks immediately; "Lock now" gates the UI on demand.
public struct AppLockSection: View {
  @ObservedObject var store: AppLock.Store
  @State private var cannotEnable = false

  public init(store: AppLock.Store) {
    self.store = store
  }

  public var body: some View {
    Section("App lock") {
      Toggle(store.toggleTitle, isOn: Binding(
        get: { store.isEnabled },
        set: { on in
          if on {
            if !store.enable() { cannotEnable = true }
          } else {
            store.disable()
          }
        }
      ))
      .accessibilityHint("Lock DollarDen behind Face ID or your device passcode")
      if store.isEnabled {
        Button { store.lockNow() } label: {
          Label("Lock now", systemImage: "lock.fill")
        }
        .accessibilityHint("Locks DollarDen immediately")
      }
      Text(lockFootnote)
        .font(.footnote)
        .foregroundStyle(.secondary)
    }
    .alert(
      "Set a passcode to use App lock",
      isPresented: $cannotEnable
    ) {
      Button("OK", role: .cancel) {}
    } message: {
      Text("Set a device passcode first — without one there is nothing to unlock with.")
    }
  }

  private var lockFootnote: String {
    // Conditional ("When on"): the toggle defaults OFF, so present-tense
    // "Uses Face ID…" would describe a lock that is not doing anything.
    switch store.biometryKind {
    case .faceID:
      return "When on, DollarDen asks for Face ID (or your device passcode) before opening."
    case .touchID:
      return "When on, DollarDen asks for Touch ID (or your device passcode) before opening."
    case .opticID:
      return "When on, DollarDen asks for Optic ID (or your device passcode) before opening."
    case .none, .unknown:
      return "When on, DollarDen asks for your device passcode before opening."
    }
  }
}

// MARK: - Lock gate

/// Full-screen gate shown when the opt-in lock is engaged. The content
/// stays MOUNTED underneath an opaque overlay: swapping it out would
/// destroy the router/tab/navigation/sheet state on every lock cycle
/// (unlocking from Settings must land back where the user was, drafts
/// intact). While locked the covered content is inaccessible to touch
/// (overlay), controls (disabled), and VoiceOver (hidden).
///
/// While the scene is `.inactive` but not yet backgrounded/locked (app
/// switcher, Control Center), an opaque privacy cover shields the last
/// screen from the multitasking snapshot; the real lock still engages
/// on `.background` via `lockOnBackground()`.
public struct AppLockGate<Content: View>: View {
  @ObservedObject var store: AppLock.Store
  @Environment(\.scenePhase) private var scenePhase
  @ViewBuilder var content: () -> Content

  public init(store: AppLock.Store, @ViewBuilder content: @escaping () -> Content) {
    self.store = store
    self.content = content
  }

  public var body: some View {
    ZStack {
      content()
        .accessibilityHidden(store.isEnabled && store.isLocked)
        .disabled(store.isEnabled && store.isLocked)
      if store.isEnabled && store.isLocked {
        LockScreen(store: store)
      } else if store.isEnabled && scenePhase == .inactive {
        PrivacyCover()
      }
    }
  }
}

/// Opaque snapshot shield shown during `.inactive` (before the background
/// lock engages): the app-switcher thumbnail must never show budget data.
private struct PrivacyCover: View {
  var body: some View {
    VStack(spacing: 12) {
      Image(systemName: "lock.fill")
        .font(.largeTitle)
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)
      Text("DollarDen")
        .font(.headline)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color.denBase.ignoresSafeArea())
    .accessibilityHidden(true)
  }
}

public struct LockScreen: View {
  @ObservedObject var store: AppLock.Store
  @State private var busy = false

  public init(store: AppLock.Store) {
    self.store = store
  }

  public var body: some View {
    // ScrollView on the grouped base: at AX5 on short screens the lock
    // screen must scroll instead of clipping its only action off-screen.
    ScrollView {
      VStack(spacing: 16) {
        Image(systemName: "lock.fill")
          .font(.largeTitle)
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
        Text("DollarDen is locked")
          .font(.headline)
          .accessibilityAddTraits(.isHeader)
        Text(unlockExpectation)
          .font(.footnote)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
        Button {
          guard !busy else { return }
          busy = true
          Task {
            await store.unlock(reason: "Unlock DollarDen")
            busy = false
          }
        } label: {
          Label(
            busy ? "Checking\u{2026}" : "Unlock with \(unlockMethod)",
            systemImage: unlockIcon)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderedProminent)
        .disabled(busy)
        if store.lastUnlockFailed {
          Label(
            "That didn\u{2019}t work \u{2014} try again, or use your passcode.",
            systemImage: "exclamationmark.triangle")
            .font(.footnote)
            .foregroundStyle(.orange)
        }
      }
      .frame(maxWidth: .infinity)
      .padding()
    }
    .background(Color.denBase.ignoresSafeArea())
    .accessibilityElement(children: .contain)
    .onAppear {
      announceToVoiceOver("DollarDen is locked.")
    }
    .onChange(of: store.lastUnlockFailed) { _, failed in
      if failed {
        announceToVoiceOver("Unlock didn\u{2019}t work. Try again, or use your passcode.")
      }
    }
  }

  /// One-shot VoiceOver announcement (house pattern: DeviceEnrollmentView).
  private func announceToVoiceOver(_ message: String) {
    #if canImport(UIKit)
      UIAccessibility.post(notification: .announcement, argument: message)
    #endif
  }

  private var unlockExpectation: String {
    switch store.biometryKind {
    case .faceID, .touchID, .opticID:
      return "You\u{2019}ll be asked for \(unlockMethod) or your device passcode."
    case .none, .unknown:
      return "You\u{2019}ll be asked for your device passcode."
    }
  }

  private var unlockMethod: String {
    switch store.biometryKind {
    case .faceID: return "Face ID"
    case .touchID: return "Touch ID"
    case .opticID: return "Optic ID"
    case .none, .unknown: return "your device passcode"
    }
  }

  private var unlockIcon: String {
    switch store.biometryKind {
    case .faceID: return "faceid"
    case .touchID, .opticID, .none, .unknown: return "lock.open.fill"
    }
  }
}
