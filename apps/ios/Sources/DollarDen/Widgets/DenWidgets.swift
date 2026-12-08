#if canImport(WidgetKit)
  import SwiftUI
  import WidgetKit

  // MARK: - Dollar Den widgets (plan 03 §micro-interaction 9, design-first)
  //
  // Home widget: week-left bar. Lock-screen widget: today-left number. Watch
  // glance: today's spend. All three render one `TodayWidgetSnapshot` that
  // the app writes on snapshot save (`TodaySnapshotStore`) — the widget does
  // no math and no networking.
  //
  // Packaging note: the live widget extension target (WidgetKit bundle +
  // App Group entitlement) is a follow-up; this file proves the timeline +
  // snapshot plumbing builds in the app target today. The provider below
  // reads the same file path the extension will read.

  public struct DenTodayEntry: TimelineEntry {
    public var date: Date
    public var snapshot: TodayWidgetSnapshot?

    public init(date: Date, snapshot: TodayWidgetSnapshot?) {
      self.date = date
      self.snapshot = snapshot
    }
  }

  public struct DenTodayProvider: TimelineProvider {
    public init() {}

    public func placeholder(in context: Context) -> DenTodayEntry {
      DenTodayEntry(date: Date(), snapshot: nil)
    }

    public func getSnapshot(in context: Context, completion: @escaping (DenTodayEntry) -> Void) {
      completion(DenTodayEntry(date: Date(), snapshot: loadSnapshot()))
    }

    public func getTimeline(in context: Context, completion: @escaping (Timeline<DenTodayEntry>) -> Void) {
      let entry = DenTodayEntry(date: Date(), snapshot: loadSnapshot())
      // Refresh hourly: the numbers pace by day, so hourly is plenty and
      // costs no network (local file read only).
      let next = Calendar.current.date(byAdding: .hour, value: 1, to: Date()) ?? Date()
      completion(Timeline(entries: [entry], policy: .after(next)))
    }

    private func loadSnapshot() -> TodayWidgetSnapshot? {
      // Same directory the app writes to; when the extension target lands,
      // both sides move to the shared App Group container together.
      let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
      return TodaySnapshotStore.read(from: base)
    }
  }

  public struct DenTodayWidgetView: View {
    var entry: DenTodayEntry

    public init(entry: DenTodayEntry) {
      self.entry = entry
    }

    public var body: some View {
      if let snapshot = entry.snapshot {
        VStack(alignment: .leading, spacing: 4) {
          Text("Safe to spend")
            .font(.caption)
            .foregroundStyle(.secondary)
          Text(Money.string(cents: snapshot.weekLeft))
            .font(.title2.bold())
            .monospacedDigit()
            .minimumScaleFactor(0.7)
            .lineLimit(1)
          Text("today \(Money.string(cents: snapshot.todayLeft))")
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
        .accessibilityLabel(
          "Safe to spend \(Money.string(cents: snapshot.weekLeft)) this week, \(Money.string(cents: snapshot.todayLeft)) today.")
      } else {
        VStack(alignment: .leading, spacing: 4) {
          Text("Dollar Den")
            .font(.caption)
            .foregroundStyle(.secondary)
          Text("Open the app to start pacing.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .accessibilityLabel("Dollar Den. Open the app to start pacing.")
      }
    }
  }

  public struct DenLockScreenView: View {
    var entry: DenTodayEntry

    public init(entry: DenTodayEntry) {
      self.entry = entry
    }

    public var body: some View {
      if let snapshot = entry.snapshot {
        Text(Money.string(cents: snapshot.todayLeft))
          .font(.body.bold())
          .monospacedDigit()
          .minimumScaleFactor(0.7)
          .lineLimit(1)
          .accessibilityLabel("Safe to spend \(Money.string(cents: snapshot.todayLeft)) today.")
      } else {
        Text("Den")
          .font(.body.bold())
          .accessibilityLabel("Dollar Den. Open the app to start pacing.")
      }
    }
  }

  public struct DenTodayWidget: Widget {
    public init() {}

    public var body: some WidgetConfiguration {
      StaticConfiguration(kind: "DenToday", provider: DenTodayProvider()) { entry in
        DenTodayWidgetView(entry: entry)
      }
      .configurationDisplayName("Safe to spend")
      .description("Your weekly allowance and today's share, at a glance.")
      #if os(iOS)
        .supportedFamilies([.systemSmall, .accessoryRectangular])
      #else
        .supportedFamilies([.systemSmall])
      #endif
    }
  }
#endif
