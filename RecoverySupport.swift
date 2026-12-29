import Foundation

let coreAudioTimelineStopStatus: Int32 = 1937010544

/// Cancellation and admission of hardware operations are synchronized. An admitted
/// subprocess is allowed to finish its own rollback; later operations are rejected.
final class OperationEpoch {
    private let lock = NSLock()
    private var value = 0

    var current: Int {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    @discardableResult
    func advance() -> Int {
        lock.lock(); defer { lock.unlock() }
        value += 1
        return value
    }

    func isCurrent(_ token: Int) -> Bool { current == token }

    func admit<T>(_ token: Int, _ operation: () throws -> T) rethrows -> T? {
        lock.lock(); defer { lock.unlock() }
        guard value == token else { return nil }
        return try operation()
    }
}

struct DDCDisplay: Equatable {
    let id: UInt32
    let serial: String
}

/// Bind to an actual display ID and unique serial rather than an arbitrary first monitor.
func chooseDDCDisplay(_ output: String, externalIDs: [UInt32]) -> DDCDisplay? {
    var displays: [DDCDisplay] = []
    var serial = ""
    var id: UInt32 = 0
    func flush() {
        if id != 0, !serial.isEmpty, serial != "(null)" {
            displays.append(DDCDisplay(id: id, serial: serial))
        }
    }
    for line in output.split(separator: "\n") {
        let s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("[") {
            flush(); serial = ""; id = 0
        }
        if let range = s.range(of: "AN Serial:") {
            serial = s[range.upperBound...].trimmingCharacters(in: .whitespaces)
        } else if let range = s.range(of: "Display ID:") {
            id = UInt32(s[range.upperBound...].trimmingCharacters(in: .whitespaces)) ?? 0
        }
    }
    flush()
    // Duplicate EDID serials cannot safely address one monitor via m1ddc.
    let candidates = displays.filter { display in
        externalIDs.contains(display.id) && displays.filter { $0.serial == display.serial }.count == 1
    }
    return candidates.count == 1 ? candidates.first : nil
}

func parsedDDCVolume(_ output: String) -> Int? {
    guard let line = output.split(separator: "\n").last,
          let range = line.range(of: "-?[0-9]+[[:space:]]*$", options: .regularExpression),
          let value = Int(line[range].trimmingCharacters(in: .whitespacesAndNewlines)),
          (0...100).contains(value) else { return nil }
    return value
}

/// A failure remains pending until handled, rather than expiring before the poll.
struct TimelineSignal {
    private(set) var outputUID: String?
    private(set) var detectedAt: Date?
    private(set) var osStatus: Int32?
    mutating func record(uid: String, at: Date, osStatus: Int32? = nil) {
        if outputUID != uid { self.osStatus = nil }
        outputUID = uid
        detectedAt = at
        if let osStatus { self.osStatus = osStatus }
    }
    func pending(for uid: String) -> Bool { outputUID == uid && detectedAt != nil }
    mutating func clear() { self = TimelineSignal() }
}

struct AudioProbeReading {
    enum State: String {
        case healthy, apiFailure, componentUnavailable, deviceNotRunning, timelineFault
        case deviceUnavailable, superseded, busy, timedOut, skipped
    }

    let checkedAt = Date()
    let source: String
    let state: State
    var osStatus: Int32? = nil
    var detail: String? = nil
    var timelineOSStatus: Int32? = nil

    var healthy: Bool { state == .healthy }
    var reportLine: String {
        var line = "\(checkedAt) source=\(source) state=\(state.rawValue) OSStatus=\(osStatus.map(String.init) ?? "n/a")"
        if let detail { line += " detail=\(detail)" }
        if let timelineOSStatus { line += " timelineOSStatus=\(timelineOSStatus)" }
        return line
    }
}

struct RepairDiagnostic {
    let uid: String
    let reason: String
    let outcome: RepairOutcome
    let before: AudioProbeReading
    let confirmation: AudioProbeReading?
    let after: AudioProbeReading

    var reportLines: [String] {
        var lines = ["uid=\(uid) reason=\(reason) outcome=\(outcome)", "  before: \(before.reportLine)"]
        if let confirmation { lines.append("  recheck: \(confirmation.reportLine)") }
        lines.append("  after:  \(after.reportLine)")
        return lines
    }
}

enum AudioUIDPresence {
    case present, absent, unavailable
}

enum DisplayAudioEndpointStatus: String {
    case noKnownGoodUID, noOnlineExternalDisplay, displayEnumerationUnavailable
    case uidPresent, audioEnumerationUnavailable, uidMissingWithExternalDisplay
    case uidMissingWithAmbiguousDisplays

    init(knownGoodUID: String, onlineExternalIDs: [UInt32]?, presence: AudioUIDPresence) {
        guard !knownGoodUID.isEmpty else { self = .noKnownGoodUID; return }
        guard let onlineExternalIDs else { self = .displayEnumerationUnavailable; return }
        guard !onlineExternalIDs.isEmpty else { self = .noOnlineExternalDisplay; return }
        switch presence {
        case .present: self = .uidPresent
        case .unavailable: self = .audioEnumerationUnavailable
        case .absent:
            self = onlineExternalIDs.count > 1 ? .uidMissingWithAmbiguousDisplays : .uidMissingWithExternalDisplay
        }
    }

    var attribution: String? {
        switch self {
        case .uidMissingWithAmbiguousDisplays: return "Ambiguous: multiple external displays are online; the missing UID cannot be attributed to one display."
        case .uidMissingWithExternalDisplay: return "One external display is online; the association between the UID and that display is unverified."
        default: return nil
        }
    }
}

enum RepairOutcome: Equatable {
    case cancelled
    case success
    case failed
    case rollbackFailed
}

func recoveryOutcome(sampleRate: Int32, display: Int32?, audioHealthy: Bool) -> RepairOutcome {
    if sampleRate == 2 || display == 2 { return .rollbackFailed }
    if sampleRate != 0 && display != 0 { return .failed }
    return audioHealthy ? .success : .failed
}

struct HardwareRepairResult {
    let sampleRate: Int32
    let display: Int32?
}

/// The same staged workflow used by the app. Each injected hardware operation
/// also checks admission atomically before launching its subprocess.
func executeRecovery(
    isCurrent: () -> Bool,
    setRate: () -> Int32,
    fallbackTarget: () -> UInt32?,
    waitForDisplay: (UInt32) -> Bool,
    cycleDisplay: (UInt32) -> Int32
) -> HardwareRepairResult {
    guard isCurrent() else { return HardwareRepairResult(sampleRate: -2, display: nil) }
    let sampleRate = setRate()
    var display: Int32?
    if sampleRate != 0 && sampleRate != 2 && sampleRate != -2, isCurrent(),
       let id = fallbackTarget(),
       waitForDisplay(id), isCurrent(), fallbackTarget() == id {
        display = cycleDisplay(id)
    }
    return HardwareRepairResult(sampleRate: sampleRate, display: display)
}

func nextRetry(after outcome: RepairOutcome, completedRetries: Int, enabled: Bool) -> Int? {
    guard outcome == .failed, enabled, completedRetries < 2 else { return nil }
    return completedRetries + 1
}

func acceptsDDCResponse(
    requestGeneration: Int, currentGeneration: Int, requestSequence: Int, currentSequence: Int,
    requestTarget: DDCDisplay, currentTarget: DDCDisplay?
) -> Bool {
    requestGeneration == currentGeneration && requestSequence == currentSequence && requestTarget == currentTarget
}

/// Unified log strings usually lack a device UID. An unattributed DCP timeline
/// error is only actionable when just one display-audio endpoint is present.
func matchesTimelineFault(_ line: String, uid: String, name: String, uniqueEndpoint: Bool) -> Bool {
    let text = line.lowercased()
    let timeline = text.contains("could not establish a timeline")
    let stop = text.contains(String(coreAudioTimelineStopStatus))
    guard timeline || stop else { return false }
    let uidMatch = !uid.isEmpty && text.contains(uid.lowercased())
    let nameMatch = !name.isEmpty && name != "?" && text.contains(name.lowercased())
    return uidMatch || nameMatch || (uniqueEndpoint && (timeline || text.contains("dcp")))
}
