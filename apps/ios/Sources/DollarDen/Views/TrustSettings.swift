import Foundation
import SwiftUI

#if canImport(UIKit)
  import UIKit
#endif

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
  /// Injectable authorization edge (tests/previews substitute fakes; the
  /// denied path is otherwise untestable — the system prompt cannot be
  /// re-shown once denied, so re-toggling must branch on STATUS, not on a
  /// fresh request).
  private let requestAuthorization: () async -> Bool
  private let currentAuthorizationStatus: () async -> UNAuthorizationStatus?

  public init(
    scheduler: ReminderScheduler? = nil,
    requestAuthorization: (() async -> Bool)? = nil,
    currentAuthorizationStatus: (() async -> UNAuthorizationStatus?)? = nil
  ) {
    self.scheduler = scheduler ?? ReminderSettings.makeDefaultScheduler()
    self.requestAuthorization =
      requestAuthorization ?? RemindersSection.liveRequestAuthorization
    self.currentAuthorizationStatus =
      currentAuthorizationStatus ?? RemindersSection.liveAuthorizationStatus
  }

  /// Live status probe; `nil` on platforms without UserNotifications.
  static func liveAuthorizationStatus() async -> UNAuthorizationStatus? {
    #if canImport(UserNotifications)
      await withCheckedContinuation { continuation in
        UNUserNotificationCenter.current().getNotificationSettings { settings in
          continuation.resume(returning: settings.authorizationStatus)
        }
      }
    #else
      return nil
    #endif
  }

  static func liveRequestAuthorization() async -> Bool {
    #if canImport(UserNotifications)
      (try? await UNUserNotificationCenter.current().requestAuthorization(
        options: [.alert, .sound])) ?? false
    #else
      return true
    #endif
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
              Task { await requestAndEnable() }
            }
          } else {
            ReminderSettings.setEnabled(false, scheduler: scheduler)
            enabled = false
          }
        }
      ))
      .accessibilityHint("One gentle daily nudge to log expenses")
      if enabled {
        DatePicker(
          "Reminder time", selection: $fireTime,
          displayedComponents: .hourAndMinute
        )
        .accessibilityHint("When the daily reminder fires")
        .onChange(of: fireTime) { _, newValue in
          let picked = RemindersSection.dayTimeFor(newValue)
          ReminderSettings.setTime(picked, scheduler: scheduler)
        }
        Text("Next reminder \(ReminderSettings.preview())")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      if authorizationDenied {
        Label(
          "Notifications are off for DollarDen — turn them on in the Settings app to get the reminder.",
          systemImage: "exclamationmark.triangle")
          .font(.footnote)
          .foregroundStyle(.orange)
        #if os(iOS)
          Button("Open iPhone Settings") {
            if let url = URL(string: UIApplication.openSettingsURLString) {
              UIApplication.shared.open(url)
            }
          }
          .accessibilityHint("Opens this app's page in iPhone Settings")
        #endif
      }
    }
    .sheet(isPresented: $showingSoftAsk) {
      ReminderSoftAskSheet(
        onAllow: {
          showingSoftAsk = false
          Task { await requestAndEnable() }
        },
        onDecline: {
          // Declining still counts as asked: the explainer must not nag.
          ReminderSettings.markSoftAsked()
          showingSoftAsk = false
        })
      // No swipe-to-dismiss: dismissal without a tap would leave
      // `softAsked` false and re-nag on the next toggle-on.
      .interactiveDismissDisabled(true)
    }
    .onAppear {
      enabled = ReminderSettings.isEnabled
      fireTime = RemindersSection.dateFor(ReminderSettings.time)
      // Authorization revoked in iOS Settings while we were away: the
      // persisted toggle would otherwise keep claiming a next reminder
      // that can never fire. Cancel, flip off, show the guidance.
      if enabled {
        Task {
          if await currentAuthorizationStatus() == .denied {
            ReminderSettings.setEnabled(false, scheduler: scheduler)
            enabled = false
            authorizationDenied = true
            announceToVoiceOver(
              "Notifications are off for DollarDen. Turn them on in the Settings app to get the reminder.")
          }
        }
      }
    }
  }

  private func requestAndEnable() async {
    ReminderSettings.markSoftAsked()
    // Already denied (e.g. revoked in iOS Settings): iOS will not re-show
    // the prompt, so asking again just flickers the toggle. Land straight
    // on the guidance instead.
    if await currentAuthorizationStatus() == .denied {
      enabled = false
      authorizationDenied = true
      announceToVoiceOver(
        "Notifications are off for DollarDen. Turn them on in the Settings app to get the reminder.")
      return
    }
    if await requestAuthorization() {
      ReminderSettings.setEnabled(true, scheduler: scheduler)
      enabled = true
      authorizationDenied = false
    } else {
      enabled = false
      authorizationDenied = true
      announceToVoiceOver(
        "Notifications are off for DollarDen. Turn them on in the Settings app to get the reminder.")
    }
  }

  /// One-shot VoiceOver announcement (house pattern: DeviceEnrollmentView).
  private func announceToVoiceOver(_ message: String) {
    #if canImport(UIKit)
      UIAccessibility.post(notification: .announcement, argument: message)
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
      // ScrollView + denFullCard (lane-E convention): at AX5 the explainer
      // must scroll at .large instead of clipping its actions off-screen.
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          Label("A gentle daily nudge", systemImage: "bell.badge")
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
          Text("DollarDen can remind you once a day to log your expenses — nothing else, ever. You can change the time any time it's on, and turning it off stops it for good.")
          Text("First reminder: \(ReminderSettings.preview()).")
            .font(.footnote)
            .foregroundStyle(.secondary)
          Button {
            onAllow()
          } label: {
            Text("Allow reminders")
              .frame(minHeight: 44)
              .contentShape(Rectangle())
          }
          .buttonStyle(.borderedProminent)
          .frame(maxWidth: .infinity)
          Button {
            onDecline()
          } label: {
            Text("Not now")
              .frame(minHeight: 44)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
      }
      .navigationTitle("Daily reminder")
      #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
      #endif
      .denFullCard()
    }
    .accessibilityElement(children: .contain)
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
