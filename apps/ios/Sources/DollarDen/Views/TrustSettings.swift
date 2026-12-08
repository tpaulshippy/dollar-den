import Foundation
import SwiftUI

#if canImport(UserNotifications)
  import UserNotifications
#endif

// MARK: - Reminders (lane F)

/// Settings section for the daily log-expenses nudge.
///
/// Flow: the toggle never prompts the OS directly. The first tap opens the
/// soft-ask explainer; only "Allow reminders" marks `softAsked` and requests
/// system authorization. A denial leaves the toggle OFF with guidance to
/// the Settings app — off stays off.
public struct RemindersSection: View {
  @State private var enabled = ReminderSettings.isEnabled
  @State private var fireTime: Date = RemindersSection.dateFor(ReminderSettings.time)
  @State private var showingSoftAsk = false
  @State private var authorizationDenied = false
  private let scheduler: ReminderScheduler

  public init(scheduler: ReminderScheduler? = nil) {
    self.scheduler = scheduler ?? ReminderSettings.makeDefaultScheduler()
  }

  public var body: some View {
    Section("Reminders") {
      Toggle("Daily reminder", isOn: Binding(
        get: { enabled },
        set: { on in
          if on {
            if !ReminderSettings.softAsked {
              showingSoftAsk = true
            } else {
              requestAndEnable()
            }
          } else {
            ReminderSettings.setEnabled(false, scheduler: scheduler)
            enabled = false
            authorizationDenied = false
          }
        }
      ))
      .accessibilityHint("One gentle daily nudge to log expenses")
      if enabled {
        DatePicker(
          "Time", selection: $fireTime,
          displayedComponents: .hourAndMinute
        )
        .onChange(of: fireTime) { _, newValue in
          let picked = RemindersSection.dayTimeFor(newValue)
          ReminderSettings.setTime(picked, scheduler: scheduler)
        }
        Text("Next reminder \(ReminderSettings.preview())")
          .font(.footnote)
          .foregroundStyle(.secondary)
          .accessibilityLabel("Next reminder \(ReminderSettings.preview())")
      }
      if authorizationDenied {
        Text("Notifications are off for DollarDen — turn them on in the Settings app to get the reminder.")
          .font(.footnote)
          .foregroundStyle(.secondary)
        #if os(iOS)
          Button("Open Settings app") {
            if let url = URL(string: UIApplication.openSettingsURLString) {
              UIApplication.shared.open(url)
            }
          }
        #endif
      }
    }
    .sheet(isPresented: $showingSoftAsk) {
      ReminderSoftAskSheet(
        onAllow: {
          showingSoftAsk = false
          requestAndEnable()
        },
        onDecline: {
          // Declining still counts as asked: the explainer must not nag.
          ReminderSettings.markSoftAsked()
          showingSoftAsk = false
        })
    }
    .onAppear {
      enabled = ReminderSettings.isEnabled
      fireTime = RemindersSection.dateFor(ReminderSettings.time)
    }
  }

  private func requestAndEnable() {
    ReminderSettings.markSoftAsked()
    #if canImport(UserNotifications)
      UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) {
        granted, _ in
        DispatchQueue.main.async {
          if granted {
            ReminderSettings.setEnabled(true, scheduler: scheduler)
            enabled = true
            authorizationDenied = false
          } else {
            enabled = false
            authorizationDenied = true
          }
        }
      }
    #else
      // No notification center on this platform (previews/tests): record the
      // opt-in without scheduling.
      ReminderSettings.setEnabled(true, scheduler: scheduler)
      enabled = true
    #endif
  }

  static func dateFor(_ time: ReminderSettings.DayTime) -> Date {
    Calendar.current.date(
      bySettingHour: time.hour, minute: time.minute, second: 0, of: Date()) ?? Date()
  }

  static func dayTimeFor(_ date: Date) -> ReminderSettings.DayTime {
    let components = Calendar.current.dateComponents([.hour, .minute], from: date)
    return ReminderSettings.DayTime(
      hour: components.hour ?? ReminderSettings.defaultHour,
      minute: components.minute ?? ReminderSettings.defaultMinute)
  }
}

/// The soft-ask explainer: what the nudge is, when it fires, and that it
/// stays off unless the user says yes. Shown at most once per install.
struct ReminderSoftAskSheet: View {
  var onAllow: () -> Void
  var onDecline: () -> Void

  var body: some View {
    NavigationStack {
      VStack(alignment: .leading, spacing: 16) {
        Label("A gentle daily nudge", systemImage: "bell.badge")
          .font(.headline)
        Text("DollarDen can remind you once a day to log your expenses — nothing else, ever. You pick the time, and turning it off stops it for good.")
        Text("Your pick: \(ReminderSettings.preview()).")
          .font(.footnote)
          .foregroundStyle(.secondary)
        Spacer()
        Button("Allow reminders") { onAllow() }
          .buttonStyle(.borderedProminent)
          .frame(maxWidth: .infinity)
        Button("Not now", role: .cancel) { onDecline() }
          .frame(maxWidth: .infinity)
      }
      .padding()
      .navigationTitle("Daily reminder")
      #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
      #endif
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Daily reminder request")
  }
}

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
      "This device can't lock DollarDen",
      isPresented: $cannotEnable
    ) {
      Button("OK", role: .cancel) {}
    } message: {
      Text("Set a device passcode first — without one there is nothing to unlock with.")
    }
  }

  private var lockFootnote: String {
    switch store.biometryKind {
    case .faceID:
      return "Uses Face ID, falling back to your device passcode. Your encryption keys never change."
    case .touchID:
      return "Uses Touch ID, falling back to your device passcode. Your encryption keys never change."
    case .opticID:
      return "Uses Optic ID, falling back to your device passcode. Your encryption keys never change."
    case .none, .unknown:
      return "Uses your device passcode. Your encryption keys never change."
    }
  }
}

// MARK: - Lock gate

/// Full-screen gate shown when the opt-in lock is engaged. Wraps the app
/// content at the root so no tab is reachable while locked.
public struct AppLockGate<Content: View>: View {
  @ObservedObject var store: AppLock.Store
  @ViewBuilder var content: () -> Content

  public init(store: AppLock.Store, @ViewBuilder content: @escaping () -> Content) {
    self.store = store
    self.content = content
  }

  public var body: some View {
    if store.isEnabled && store.isLocked {
      LockScreen(store: store)
    } else {
      content()
    }
  }
}

public struct LockScreen: View {
  @ObservedObject var store: AppLock.Store
  @State private var busy = false

  public init(store: AppLock.Store) {
    self.store = store
  }

  public var body: some View {
    VStack(spacing: 16) {
      Spacer()
      Image(systemName: "lock.fill")
        .font(.largeTitle)
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)
      Text("DollarDen is locked")
        .font(.headline)
      Text("Unlock with \(unlockMethod) to continue.")
        .font(.footnote)
        .foregroundStyle(.secondary)
      Button {
        guard !busy else { return }
        busy = true
        Task {
          await store.unlock(reason: "Unlock DollarDen")
          busy = false
        }
      } label: {
        Label(
          busy ? "Checking…" : "Unlock with \(unlockMethod)",
          systemImage: unlockIcon)
      }
      .buttonStyle(.borderedProminent)
      .disabled(busy)
      if store.lastUnlockFailed {
        Text("That didn't work — try again.")
          .font(.footnote)
          .foregroundStyle(.red)
      }
      Spacer()
    }
    .padding()
    .accessibilityElement(children: .contain)
    .accessibilityLabel("DollarDen is locked")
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
