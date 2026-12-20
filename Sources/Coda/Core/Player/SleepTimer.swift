import Combine
import Foundation

@MainActor
final class SleepTimer: ObservableObject {
    enum State: Equatable {
        case inactive
        case countdown(deadline: Date)
        case endOfCurrentTrack

        var isActive: Bool {
            self != .inactive
        }
    }

    @Published private(set) var state: State = .inactive {
        didSet { if state != oldValue { onStateChange?(state) } }
    }

    @Published var lastCustomMinutes: Int {
        didSet {
            let clamped = max(1, min(720, lastCustomMinutes))
            if clamped != lastCustomMinutes {
                lastCustomMinutes = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: "sleepTimer.lastCustomMinutes")
        }
    }

    var onDeadlineReached: (() -> Void)?
    /// Every change of `state`. The player uses it to drop a prepared AutoMix
    /// hand-over the moment "stop after this track" is chosen; a hand-over
    /// would otherwise carry playback past the end the listener asked for.
    var onStateChange: ((State) -> Void)?

    private var deadlineTask: Task<Void, Never>?
    private var generation = 0

    init() {
        let saved = UserDefaults.standard.integer(forKey: "sleepTimer.lastCustomMinutes")
        self.lastCustomMinutes = saved > 0 ? min(720, saved) : 30
    }

    func schedule(afterMinutes minutes: Int) {
        precondition(minutes > 0, "Sleep timer duration must be positive")
        lastCustomMinutes = min(720, minutes)
        schedule(afterSeconds: TimeInterval(minutes * 60))
    }

    func schedule(afterSeconds seconds: TimeInterval, now: Date = Date()) {
        let safeSeconds = max(1, seconds)
        generation += 1
        let scheduledGeneration = generation
        deadlineTask?.cancel()

        let deadline = now.addingTimeInterval(safeSeconds)
        state = .countdown(deadline: deadline)
        deadlineTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(safeSeconds))
            } catch is CancellationError {
                return
            } catch {
                assertionFailure("Unexpected sleep timer failure: \(error)")
                return
            }

            guard let self,
                  !Task.isCancelled,
                  self.generation == scheduledGeneration else {
                return
            }

            self.deadlineTask = nil
            self.state = .inactive
            self.onDeadlineReached?()
        }
    }

    /// Schedules playback to stop at a target wall-clock time (hour & minute).
    /// If the target time has already passed today, it automatically rolls over to tomorrow.
    @discardableResult
    func schedule(until targetClockTime: Date, now: Date = Date(), calendar: Calendar = .current) -> Date {
        let comps = calendar.dateComponents([.hour, .minute], from: targetClockTime)
        let hour = comps.hour ?? 23
        let minute = comps.minute ?? 0

        var target = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: now) ?? now.addingTimeInterval(1800)
        if target.timeIntervalSince(now) <= 5 {
            target = calendar.date(byAdding: .day, value: 1, to: target) ?? target.addingTimeInterval(86400)
        }
        let interval = max(1, target.timeIntervalSince(now))
        schedule(afterSeconds: interval, now: now)
        return target
    }

    func remainingSeconds(at now: Date = Date()) -> TimeInterval? {
        guard case .countdown(let deadline) = state else { return nil }
        return max(0, deadline.timeIntervalSince(now))
    }

    func formattedRemaining(at now: Date = Date()) -> String {
        guard let remaining = remainingSeconds(at: now) else { return "" }
        let total = Int(ceil(remaining))
        let h = total / 3600
        let m = (total % 3600) / 60
        let sec = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, sec)
        }
        return String(format: "%02d:%02d", m, sec)
    }

    var targetClockText: String? {
        guard case .countdown(let deadline) = state else { return nil }
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: deadline)
    }

    func scheduleAtEndOfCurrentTrack() {
        generation += 1
        deadlineTask?.cancel()
        deadlineTask = nil
        state = .endOfCurrentTrack
    }

    func cancel() {
        generation += 1
        deadlineTask?.cancel()
        deadlineTask = nil
        state = .inactive
    }

    func consumeEndOfCurrentTrack() -> Bool {
        guard state == .endOfCurrentTrack else { return false }
        cancel()
        return true
    }
}
