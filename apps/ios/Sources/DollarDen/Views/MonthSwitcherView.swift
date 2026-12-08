import SwiftUI

/// Month switcher (plan 11 §4.1): dropdown jump across created months +
/// create-next-month draft entry, wired to `MonthStore`. Previous/next
/// chevrons stay for one-thumb stepping; the title menu lists every
/// addressable month with its state badge. Without a coordinator (previews,
/// single-month contexts) it degrades to the title + optional state badge.
///
/// Selection pre-opens the month (deferred replay runs on first open); the
/// coordinator owns the snapshots, so this view never touches files.
public struct MonthSwitcherView: View {
  @ObservedObject var coordinator: MonthStore
  @Binding var monthKey: String
  public var onSelect: ((String) -> Void)?

  public init(
    coordinator: MonthStore, monthKey: Binding<String>,
    onSelect: ((String) -> Void)? = nil
  ) {
    self.coordinator = coordinator
    self._monthKey = monthKey
    self.onSelect = onSelect
  }

  private var state: MonthState? {
    coordinator.descriptor(for: monthKey)?.state
  }

  private var sortedKeys: [String] {
    coordinator.sortedMonthKeys
  }

  private var nextKey: String? {
    MonthKeys.next(monthKey)
  }

  private var canCreateNext: Bool {
    guard let next = nextKey else { return false }
    return coordinator.descriptor(for: next) == nil
  }

  private var canGoPrevious: Bool {
    // Bounds are the CREATED months (sortedKeys), not MonthKeys arithmetic:
    // `MonthKeys.previous` is never nil for a valid key, so gating on it
    // would leave the chevron live at the oldest month and fabricate
    // history stepping into months that were never created.
    guard let first = sortedKeys.min() else { return false }
    return monthKey > first
  }

  private var canGoNext: Bool {
    // Same bound rule forward: the newest created month has nowhere to go
    // (the next month is born explicitly via "Start <month>" below, never
    // by chevron-stepping into the void).
    guard let last = sortedKeys.max() else { return false }
    return monthKey < last
  }

  public var body: some View {
    HStack(spacing: 12) {
      // At the bounds the chevron hides instead of sitting disabled
      // (P1-5): a visible-but-dead control reads as broken. Hidden chevrons
      // leave layout alone (opacity, not removal) and drop from VoiceOver.
      Button {
        select(MonthKeys.previous(monthKey))
      } label: {
        Image(systemName: "chevron.left")
          .font(.subheadline.bold())
          .foregroundStyle(canGoPrevious ? .primary : Color.secondary.opacity(0.4))
          .frame(minWidth: 44, minHeight: 44)
          .contentShape(Rectangle())
      }
      .disabled(!canGoPrevious)
      .opacity(canGoPrevious ? 1 : 0)
      .accessibilityHidden(!canGoPrevious)
      .accessibilityLabel("Previous month")
      .accessibilityHint(canGoPrevious ? "Show the previous created month" : "No earlier months yet")
      Spacer()
      Menu {
        ForEach(sortedKeys, id: \.self) { key in
          Button {
            select(key)
          } label: {
            Label {
              Text(monthTitle(key))
            } icon: {
              if key == monthKey {
                Image(systemName: "checkmark")
              } else if let state = coordinator.descriptor(for: key)?.state {
                Image(systemName: stateIcon(state))
              }
            }
          }
        }
        if canCreateNext, let next = nextKey {
          Divider()
          Button {
            createNext()
          } label: {
            Label(
              "Start \(monthTitle(next))",
              systemImage: "plus.circle")
          }
        }
      } label: {
        VStack(spacing: 2) {
          HStack(spacing: 4) {
            Text(monthTitle(monthKey))
              .font(.headline)
            Image(systemName: "chevron.up.chevron.down")
              .font(.caption2)
              .foregroundStyle(.secondary)
          }
          stateBadge
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(
          RoundedRectangle(cornerRadius: 10)
            .fill(Color.secondary.opacity(0.12))
        )
        .contentShape(RoundedRectangle(cornerRadius: 10))
      }
      .accessibilityLabel(monthAccessibilityLabel)
      .accessibilityHint("Change month or start the next one")
      Spacer()
      Button {
        select(MonthKeys.next(monthKey))
      } label: {
        Image(systemName: "chevron.right")
          .font(.subheadline.bold())
          .foregroundStyle(canGoNext ? .primary : Color.secondary.opacity(0.4))
          .frame(minWidth: 44, minHeight: 44)
          .contentShape(Rectangle())
      }
      .disabled(!canGoNext)
      .opacity(canGoNext ? 1 : 0)
      .accessibilityHidden(!canGoNext)
      .accessibilityLabel("Next month")
      .accessibilityHint(canGoNext ? "Show the next created month" : "Start a new month from the month menu")
    }
    .padding(.horizontal)
  }

  private func select(_ key: String?) {
    guard let key else { return }
    // The binding (and the parent's visible month) updates only after the
    // coordinator actually lands there: a failed open (malformed key,
    // failed draft creation) must not leave the title pointing at a month
    // the store never switched to.
    Task {
      guard (try? await coordinator.openForNavigation(key)) != nil else { return }
      monthKey = key
      onSelect?(key)
    }
  }

  private func createNext() {
    Task { @MainActor in
      guard let created = try? await coordinator.createNextMonth(from: monthKey) else {
        return
      }
      monthKey = created.month.monthKey
      onSelect?(created.month.monthKey)
    }
  }

  private func stateIcon(_ state: MonthState) -> String {
    switch state {
    case .draft: return "pencil.circle"
    case .closed: return "lock.fill"
    case .open: return "circle"
    }
  }

  @ViewBuilder
  private var stateBadge: some View {
    // Normal months show no badge (P1-4): the switcher label already names
    // the month, so an "Open" pill is noise. Only Draft and Locked carry
    // extra state worth surfacing.
    switch state {
    case .draft:
      Text("Draft")
        .font(.caption.bold())
        .foregroundStyle(.orange)
        .accessibilityLabel("Draft month")
    case .closed:
      Label("Locked", systemImage: "lock.fill")
        .font(.caption)
        .foregroundStyle(.secondary)
        .accessibilityLabel("Closed month, locked")
    default:
      EmptyView()
    }
  }

  private var monthAccessibilityLabel: String {
    stateText.isEmpty
      ? "Month, \(monthTitle(monthKey))" : "Month, \(monthTitle(monthKey)), \(stateText)"
  }

  private var stateText: String {
    switch state {
    case .draft: return "draft"
    case .closed: return "closed, locked"
    default: return ""
    }
  }
}

/// Rollover preview card (plan 10 §2): carried leftovers by category, held
/// income moving in, and the new month's planned income — the reviewable
/// step before the month goes live. Confirm wires to
/// `MonthStore.confirmDraft` (the harness passes a closure).
public struct RolloverPreviewCard: View {
  public var preview: RolloverPreview
  public var onConfirm: () -> Void
  /// Masked when the eye toggle is on (same key as Budget's discreet mode).
  @AppStorage("dd.discreetAmounts") private var discreet = false

  public init(preview: RolloverPreview, onConfirm: @escaping () -> Void = {}) {
    self.preview = preview
    self.onConfirm = onConfirm
  }

  public var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Rollover preview")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      if preview.carried.isEmpty {
        Text("No carryover — every category starts fresh.")
          .font(.subheadline)
          .foregroundStyle(.secondary)
      } else {
        ForEach(preview.carried, id: \.categoryID) { row in
          HStack {
            Text(row.name)
            Spacer()
            Text(discreetAmount(Money.string(cents: row.amount), redacted: discreet))
              .monospacedDigit()
          }
          .font(.subheadline)
          .accessibilityElement(children: .combine)
          .accessibilityLabel(
            discreet
              ? "\(row.name), carryover amount hidden"
              : "\(row.name), carryover \(Money.string(cents: row.amount))")
        }
      }
      Divider()
      HStack {
        Text("Held income moving in")
        Spacer()
        Text(discreetAmount(Money.string(cents: preview.heldIncomeTotal), redacted: discreet))
          .monospacedDigit()
      }
      .font(.subheadline)
      .accessibilityElement(children: .combine)
      .accessibilityLabel(
        discreet
          ? "Held income moving in, amount hidden"
          : "Held income moving in, \(Money.string(cents: preview.heldIncomeTotal))")
      HStack {
        Text("New planned income")
        Spacer()
        Text(discreetAmount(Money.string(cents: preview.newPlannedIncome), redacted: discreet))
          .monospacedDigit()
      }
      .font(.subheadline.bold())
      .accessibilityElement(children: .combine)
      .accessibilityLabel(
        discreet
          ? "New planned income, amount hidden"
          : "New planned income, \(Money.string(cents: preview.newPlannedIncome))")
      Button {
        onConfirm()
      } label: {
        Text("Start \(monthTitle(preview.newMonthKey))")
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.borderedProminent)
      .accessibilityHint("Confirm the rollover draft and open the new month")
    }
    .padding()
    .background(Color.denCard)
    .clipShape(RoundedRectangle(cornerRadius: 12))
    .padding(.horizontal)
  }
}
