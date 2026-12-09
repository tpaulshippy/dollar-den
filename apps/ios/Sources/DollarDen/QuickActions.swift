import Foundation

// MARK: - Home-icon quick actions (plan 03, micro-interaction 2)
//
// "New expense" / "Log coffee" on the app icon route into the same
// amount-first sheet as the in-app `+` buttons. Install runs at launch via the
// app delegate adaptor (no-op off-iOS so macOS previews and `swift test`
// never touch UIApplication).

#if canImport(UIKit)
  import UIKit

  /// Shortcut item types handled by `QuickActionDelegate`.
  public enum QuickActions {
    public static let newExpenseType = "dd.quickAdd.expense"
    public static let logCoffeeType = "dd.quickAdd.coffee"

    /// Install the static home-icon items. Idempotent — safe to call on
    /// every launch.
    public static func install() {
      let expense = UIApplicationShortcutItem(
        type: newExpenseType, localizedTitle: "New expense",
        localizedSubtitle: "Amount-first quick-add",
        icon: UIApplicationShortcutIcon(systemImageName: "plus.circle"),
        userInfo: nil)
      let coffee = UIApplicationShortcutItem(
        type: logCoffeeType, localizedTitle: "Log coffee",
        localizedSubtitle: "Siri shortcut favorite",
        icon: UIApplicationShortcutIcon(systemImageName: "cup.and.saucer"),
        userInfo: nil)
      UIApplication.shared.shortcutItems = [expense, coffee]
    }

    /// Route a tapped item: stage the launch in the inbox (cold-start safe)
    /// and wake the hosts — exactly one visible-tab host claims it.
    /// Unknown types are ignored (never open a blank sheet for them).
    public static func handle(_ item: UIApplicationShortcutItem) {
      switch item.type {
      case logCoffeeType:
        QuickAddLaunchInbox.post(LogCoffeeRequest(payee: "Coffee"))
      case newExpenseType:
        QuickAddLaunchInbox.post(LogCoffeeRequest(payee: ""))
      default:
        break
      }
    }
  }

  /// App-delegate adaptor: installs the items at launch and routes taps.
  public final class QuickActionDelegate: NSObject, UIApplicationDelegate {
    public func application(
      _ application: UIApplication,
      didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
      QuickActions.install()
      return true
    }

    public func application(
      _ application: UIApplication, performActionFor shortcutItem: UIApplicationShortcutItem,
      completionHandler: @escaping (Bool) -> Void
    ) {
      QuickActions.handle(shortcutItem)
      completionHandler(true)
    }
  }
#else
  public enum QuickActions {
    public static func install() {}
  }
#endif
