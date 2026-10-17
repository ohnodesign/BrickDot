import SwiftUI
import SwiftData

/// A built-in, fixed counterpart to a user-created `SavedSearch`: both are
/// just named filter combinations. The dashboard stats and the sidebar's
/// TODAY card are these, so tapping "2/5 Today" applies exactly the same
/// kind of filter as tapping a saved search — one behavior, one code path.
enum BuiltInView: String, CaseIterable, Identifiable {
    // Overdue, then Starred and Due Today, were here before the daily plan.
    // Due dates now roll forward and a star means "today", so all three are
    // the Today page.
    case today, running

    var id: String { rawValue }

    var label: String {
        switch self {
        case .today:   return "Today"
        case .running: return "Running"
        }
    }

    var icon: String {
        switch self {
        case .today:   return "star.fill"
        case .running: return "timer"
        }
    }

    func tint(_ theme: AppTheme) -> Color {
        switch self {
        case .today:   return theme.overdue
        case .running: return theme.running
        }
    }

    /// The category and filter this view applies. The value shown next to a
    /// built-in is derived from the same rule, so the badge always matches
    /// the rows you get after tapping it.
    var category: EntryCategory {
        switch self {
        case .today:   return .today
        case .running: return .all
        }
    }

    var filter: FilterType? {
        switch self {
        case .today:   return nil
        case .running: return .running
        }
    }

    /// "2/5" for Today (done of everything on today's page), a count for Running.
    func value(in entries: [Entry]) -> String {
        switch self {
        case .today:
            let cal = Calendar.current
            let page = entries.filter { e in
                guard e.isImportant else { return false }
                return e.status != .done || (e.completedAt.map(cal.isDateInToday) ?? false)
            }
            let done = page.filter { $0.status == .done }.count
            return "\(done)/\(page.count)"
        case .running:
            return "\(entries.filter { $0.status != .done && $0.timerStartedAt != nil }.count)"
        }
    }
}

/// Hours logged today, summed from time logs — the "Logged" pill on the iPhone
/// dashboard and the sidebar TODAY card. Takes logs from a `@Query`, never from
/// `entry.timeLogsList` (see CLAUDE.md on invalidated children).
func hoursLoggedToday(_ logs: [TimeLog]) -> String {
    let hours = logs.filter { Calendar.current.isDateInToday($0.addedAt) }.reduce(0) { $0 + $1.hours }
    return "\(hours.hoursText)h"
}

/// One-shot request to point the entries list at a particular view.
///
/// The filter state lives as `@State` inside `EntryListView`, but the things
/// that want to change it — the Mac sidebar, the iPhone dashboard — sit
/// above it in the hierarchy. This carries the request down through the
/// environment instead of prop-drilling a binding through every view in
/// between. `EntryListView` applies it and clears it.
@Observable
final class EntryViewRequest {
    enum Target: Equatable {
        case builtIn(BuiltInView)
        case saved(PersistentIdentifier)
    }

    var pending: Target?

    func request(_ target: Target) {
        pending = target
    }
}

private struct EntryViewRequestKey: EnvironmentKey {
    static let defaultValue = EntryViewRequest()
}

extension EnvironmentValues {
    var entryViewRequest: EntryViewRequest {
        get { self[EntryViewRequestKey.self] }
        set { self[EntryViewRequestKey.self] = newValue }
    }
}

/// Posted when a stat should take the user to the Stats screen rather than
/// filter the list — "This Week" is a revenue figure, not a filter.
extension Notification.Name {
    static let showStats = Notification.Name("showStats")
}

// MARK: - Bill on

/// "Bill on: Service date | Completion", with the month it lands in spelled
/// out underneath — the month is what actually matters, and it was invisible
/// when this was a bare toggle. Used by NewEntryView and EditEntryView.
struct BillOnPicker: View {
    @Binding var billOnCompletion: Bool
    let serviceDate: Date
    let completedAt: Date?
    let isDone: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Bill on")
                .font(.subheadline)
            Picker("Bill on", selection: $billOnCompletion) {
                Text("Service date").tag(false)
                Text("Completion").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text(summary)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    private func month(_ d: Date) -> String { d.formatted(.dateTime.month(.wide).year()) }
    private func day(_ d: Date) -> String { d.formatted(.dateTime.month(.abbreviated).day()) }

    private var summary: String {
        if !billOnCompletion {
            return "Bills in \(month(serviceDate)), on the service date (\(day(serviceDate)))."
        }
        if isDone {
            let done = completedAt ?? Date()
            return "Bills in \(month(done)), the month it was finished (\(day(done)))."
        }
        return "Bills in the month it's marked Done."
    }
}
