import Foundation

@main
enum RecoveryTests {
    static func main() {
        var passed = 0
        func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
            guard condition() else { fatalError("FAIL: \(message)") }
            print("PASS: \(message)")
            passed += 1
        }

        let epoch = OperationEpoch()
        let old = epoch.current
        expect(epoch.admit(old, { 7 }) == 7, "current generation admitted")
        let new = epoch.advance()
        expect(epoch.admit(old, { 7 }) == nil, "disabled/cancelled old generation rejected")
        expect(epoch.admit(new, { 8 }) == 8, "new generation admitted")

        var calls: [String] = []
        var active = true
        var result = executeRecovery(isCurrent: { active }, setRate: {
            calls.append("setrate")
            active = false // toggle off while helper is running; helper still completes rollback
            return 1
        }, fallbackTarget: { 42 }, waitForDisplay: { _ in
            calls.append("wake"); return true
        }, cycleDisplay: { _ in calls.append("cycle"); return 0 })
        expect(calls == ["setrate"] && result.display == nil, "cancel during setrate skips wake and mode cycle")
        calls = []; active = true
        result = executeRecovery(isCurrent: { active }, setRate: { calls.append("setrate"); return 1 },
                                 fallbackTarget: { 42 }, waitForDisplay: { _ in
            calls.append("wake"); active = false; return true
        }, cycleDisplay: { _ in calls.append("cycle"); return 0 })
        expect(calls == ["setrate", "wake"] && result.display == nil, "cancel during wait skips mode cycle")
        calls = []; active = true
        result = executeRecovery(isCurrent: { active }, setRate: { calls.append("setrate"); return 1 },
                                 fallbackTarget: { nil }, waitForDisplay: { _ in calls.append("wake"); return true },
                                 cycleDisplay: { _ in calls.append("cycle"); return 0 })
        expect(calls == ["setrate"] && result.display == nil, "ambiguous multi-monitor fallback skipped")
        calls = []; active = true
        result = executeRecovery(isCurrent: { active }, setRate: { calls.append("setrate"); return 2 },
                                 fallbackTarget: { 42 }, waitForDisplay: { _ in calls.append("wake"); return true },
                                 cycleDisplay: { _ in calls.append("cycle"); return 0 })
        expect(calls == ["setrate"] && result.sampleRate == 2, "sample-rate rollback failure blocks fallback")
        var target: UInt32? = 42
        result = executeRecovery(isCurrent: { true }, setRate: { 1 }, fallbackTarget: { target },
                                 waitForDisplay: { _ in target = 43; return true },
                                 cycleDisplay: { _ in fatalError("wrong monitor") })
        expect(result.display == nil, "target swap during wait cannot cycle a different display")

        expect(recoveryOutcome(sampleRate: 1, display: 2, audioHealthy: true) == .rollbackFailed,
               "healthy audio cannot mask mode rollback failure")
        expect(recoveryOutcome(sampleRate: 2, display: nil, audioHealthy: true) == .rollbackFailed,
               "healthy audio cannot mask rate rollback failure")
        expect(recoveryOutcome(sampleRate: 1, display: 1, audioHealthy: true) == .failed,
               "fallback error cannot report success")
        expect(recoveryOutcome(sampleRate: 1, display: nil, audioHealthy: true) == .failed,
               "skipped fallback cannot report success")
        expect(recoveryOutcome(sampleRate: 1, display: 0, audioHealthy: true) == .success,
               "verified successful fallback")
        expect(recoveryOutcome(sampleRate: 0, display: nil, audioHealthy: false) == .failed,
               "rate success alone insufficient to report recovered")
        var retries = 0
        var attempts = 1
        while let next = nextRetry(after: .failed, completedRetries: retries, enabled: true) {
            retries = next; attempts += 1
        }
        expect(attempts == 3 && retries == 2, "one initial attempt plus exactly two retries")
        expect(nextRetry(after: .rollbackFailed, completedRetries: 0, enabled: true) == nil,
               "no automatic retry after unrecovered original setting")
        expect(nextRetry(after: .failed, completedRetries: 0, enabled: false) == nil,
               "disabled auto-fix cannot schedule retry")

        let single = """
        [1] ASUS
         - AN Serial: ABC
         - Display ID: 4294967291
        """
        let multi = single + "\n[2] Other\n - AN Serial: XYZ\n - Display ID: 43"
        let duplicate = single + "\n[2] Other\n - AN Serial: ABC\n - Display ID: 43"
        let ddc = DDCDisplay(id: 4294967291, serial: "ABC")
        expect(chooseDDCDisplay(single, externalIDs: [ddc.id]) == ddc, "DDC exact display identity")
        expect(chooseDDCDisplay(multi, externalIDs: [ddc.id, 43]) == nil, "no guessing among two DDC displays")
        expect(chooseDDCDisplay(duplicate, externalIDs: [ddc.id, 43]) == nil, "duplicate DDC serial rejected")
        expect(chooseDDCDisplay(single, externalIDs: [43]) == nil, "stale DDC display rejected")
        expect(chooseDDCDisplay(single, externalIDs: [ddc.id, 43]) == ddc, "one capable display among others")
        expect(acceptsDDCResponse(requestGeneration: 1, currentGeneration: 1, requestSequence: 8,
                                  currentSequence: 8, requestTarget: ddc, currentTarget: ddc),
               "current volume result accepted")
        expect(!acceptsDDCResponse(requestGeneration: 1, currentGeneration: 1, requestSequence: 7,
                                   currentSequence: 8, requestTarget: ddc, currentTarget: ddc),
               "late old volume result rejected (20 cannot overwrite 80)")
        expect(!acceptsDDCResponse(requestGeneration: 1, currentGeneration: 2, requestSequence: 8,
                                   currentSequence: 8, requestTarget: ddc, currentTarget: ddc),
               "old topology volume result rejected")
        expect(!acceptsDDCResponse(requestGeneration: 1, currentGeneration: 1, requestSequence: 8,
                                   currentSequence: 8, requestTarget: ddc, currentTarget: nil),
               "disconnected target response rejected")
        expect(parsedDDCVolume("display 1\n80") == 80 && parsedDDCVolume("101") == nil && parsedDDCVolume("-1") == nil,
               "valid volume range")
        var signal = TimelineSignal()
        let eventDate = Date(timeIntervalSince1970: 10)
        signal.record(uid: "display-A", at: eventDate)
        expect(signal.pending(for: "display-A"), "timeline event stays pending across the next 30s poll")
        expect(!signal.pending(for: "display-B"), "timeline event scoped to selected output")
        signal.clear()
        expect(!signal.pending(for: "display-A"), "timeline event explicitly consumed")
        expect(matchesTimelineFault("DCP could not establish a timeline", uid: "A", name: "ASUS",
                                    uniqueEndpoint: true), "single endpoint DCP timeline signal")
        expect(!matchesTimelineFault("stopIOEngineGated", uid: "display-A", name: "ASUS",
                                     uniqueEndpoint: true), "generic stop message not a failure")
        expect(!matchesTimelineFault("another could not establish a timeline", uid: "display-A", name: "ASUS",
                                     uniqueEndpoint: false), "unattributed error with multiple endpoints ignored")
        expect(matchesTimelineFault("display-A could not establish a timeline", uid: "display-A", name: "ASUS",
                                    uniqueEndpoint: false), "attributed target error accepted")
        print("\(passed) regression assertions passed")
    }
}
