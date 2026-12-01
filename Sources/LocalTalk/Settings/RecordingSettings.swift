import Foundation

enum RecordingSettings {
    private static let stopDelayKey = "stopDelayMs"

    static let defaultStopDelayMs = 125
    static let maxStopDelayMs = 1000
    /// The slider snaps to multiples of this.
    static let stopDelayStepMs = 25

    /// How long to keep recording after the trigger key is released, so a key
    /// let go on the last syllable doesn't cut the word off.
    static var stopDelayMs: Int {
        get {
            guard let saved = UserDefaults.standard.object(forKey: stopDelayKey) as? Int else {
                return defaultStopDelayMs
            }
            return clamped(saved)
        }
        set { UserDefaults.standard.set(clamped(newValue), forKey: stopDelayKey) }
    }

    static var stopDelay: TimeInterval { Double(stopDelayMs) / 1000 }

    static func clamped(_ ms: Int) -> Int {
        min(max(ms, 0), maxStopDelayMs)
    }

    static func snapped(_ ms: Double) -> Int {
        clamped(Int((ms / Double(stopDelayStepMs)).rounded()) * stopDelayStepMs)
    }
}
