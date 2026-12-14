import Foundation

extension Double {
    /// Formats a Double representing hours into a compact string like "1h 15m" or "45m".
    var hoursMinutesString: String {
        let mins = Int((self * 60).rounded())
        let hr = mins / 60
        let mn = mins % 60
        return hr > 0 ? "\(hr)h \(mn)m" : "\(mn)m"
    }

    /// Hours exactly, with no padded zeros: 2.75 → "2.75", 2.5 → "2.5", 2 → "2".
    /// Hours are quarter-hour values (see `BillableHours`), so two places is always exact.
    var hoursText: String {
        formatted(.number.precision(.fractionLength(0...2)))
    }
}

/// The one rule for hours entering the app: nearest quarter hour, and a session
/// that was actually logged bills at least one quarter. Every entry point (timer
/// stop, manual entry, Quick Capture, time logs, Coach/bridge tools) goes through
/// `rounded(_:)`; an entry's `hours` is the sum of its rounded logs.
enum BillableHours {
    static let increment = 0.25

    /// Nearest 0.25 h. Zero stays zero; anything else is at least ±0.25 h, so a
    /// 3-minute call is not lost. Sign is kept so a correction can subtract time.
    static func rounded(_ hours: Double) -> Double {
        guard hours.isFinite, hours != 0 else { return 0 }
        let quarters = (abs(hours) / increment).rounded()
        return (hours < 0 ? -1 : 1) * max(1, quarters) * increment
    }
}
