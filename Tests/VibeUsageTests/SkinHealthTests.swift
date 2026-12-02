import Foundation
import Testing
@testable import VibeUsage

/// The skin health machine (#195) with chosen instants: no timer, no view.
@Suite struct SkinHealthTests {
    let t0 = ContinuousClock.now
    let skin = "skin.a"

    func at(_ seconds: Double) -> ContinuousClock.Instant { t0 + .milliseconds(Int(seconds * 1000)) }

    /// A page of `skin`, delivered at `start`, ready and on screen.
    func readyPage(_ health: inout SkinHealth, generation: Int = 1, start: Double = 0) {
        _ = health.handle(.shown, at: at(start))
        _ = health.handle(.delivered(skin: skin, generation: generation), at: at(start))
        _ = health.handle(.ready(generation: generation), at: at(start + 0.1))
    }

    /// Two beats sent and left unanswered: the page hangs.
    func hang(_ health: inout SkinHealth, from start: Double) -> SkinHealth.Action {
        _ = health.handle(.beatDue, at: at(start))
        _ = health.handle(.beatDue, at: at(start + 1))
        return health.handle(.beatDue, at: at(start + 2))
    }

    // MARK: Loading

    @Test func loadingTimesOutThreeSecondsAfterTheContentWasHandedOver() {
        var health = SkinHealth()
        _ = health.handle(.shown, at: at(0))
        _ = health.handle(.delivered(skin: skin, generation: 1), at: at(5))
        #expect(health.loadDeadline == at(8))
        #expect(health.handle(.loadDeadline(generation: 1), at: at(7.9)) == .none)
        #expect(health.handle(.loadDeadline(generation: 1), at: at(8)) == .fallBack(.loadTimedOut))
        #expect(health.failureCount(skin) == 1)

        // Ready in time: the timer finds nothing to do.
        _ = health.handle(.delivered(skin: skin, generation: 2), at: at(10))
        _ = health.handle(.ready(generation: 2), at: at(12))
        #expect(health.loadDeadline == nil)
        #expect(health.handle(.loadDeadline(generation: 2), at: at(13)) == .none)
        #expect(health.failureCount(skin) == 1)
    }

    @Test(arguments: [(1, 5), (4, 7)])
    func contentDeliveredAfterWakeGetsBothGracePeriods(delivery: Int, deadline: Int) {
        var health = SkinHealth()
        _ = health.handle(.shown, at: at(0))
        _ = health.handle(.willSleep, at: at(1))
        let wake = at(60)
        _ = health.handle(.didWake, at: wake)
        _ = health.handle(.delivered(skin: skin, generation: 1), at: wake + .seconds(delivery))
        let due = wake + .seconds(deadline)
        #expect(health.loadDeadline == due)
        #expect(health.handle(.loadDeadline(generation: 1), at: due - .milliseconds(1)) == .none)
        #expect(health.handle(.loadDeadline(generation: 1), at: due) == .fallBack(.loadTimedOut))
    }

    @Test func aFailedEntryNavigationFailsOnlyWhileLoading() {
        var health = SkinHealth()
        _ = health.handle(.delivered(skin: skin, generation: 1), at: at(0))
        #expect(health.handle(.loadFailed(generation: 1), at: at(1)) == .fallBack(.loadFailed))
        _ = health.handle(.delivered(skin: skin, generation: 2), at: at(2))
        _ = health.handle(.ready(generation: 2), at: at(2.1))
        // After ready a cancelled navigation is the page's own attempt.
        #expect(health.handle(.loadFailed(generation: 2), at: at(3)) == .none)
        #expect(health.failureCount(skin) == 1)
    }

    // MARK: Heartbeat

    @Test func twoBeatsSentAndUnansweredMeanThePageHangs() {
        var health = SkinHealth()
        readyPage(&health)
        #expect(health.beats)
        #expect(health.handle(.beatDue, at: at(1)) == .sendBeat(1))
        #expect(health.handle(.beatDue, at: at(2)) == .sendBeat(2))   // beat 1 missed
        #expect(health.handle(.beatDue, at: at(3)) == .fallBack(.unresponsive))
        #expect(health.failureCount(skin) == 1)
        #expect(!health.beats)
    }

    @Test func oneAnsweredBeatBreaksTheRun() {
        var health = SkinHealth()
        readyPage(&health)
        _ = health.handle(.beatDue, at: at(1))
        #expect(health.handle(.beatDue, at: at(2)) == .sendBeat(2))   // beat 1 missed
        _ = health.handle(.answered(generation: 1, beat: 2), at: at(2.5))
        #expect(health.handle(.beatDue, at: at(3)) == .sendBeat(3))
        #expect(health.handle(.beatDue, at: at(4)) == .sendBeat(4))   // beat 3 missed
        // A late answer to an earlier beat still shows the page is alive.
        _ = health.handle(.answered(generation: 1, beat: 3), at: at(4.2))
        #expect(health.handle(.beatDue, at: at(5)) == .sendBeat(5))
        #expect(health.failureCount(skin) == 0)
    }

    @Test func aBusyHostNeitherCountsTheBeatItCouldNotCheckNorMakesUpMissedOnes() {
        var health = SkinHealth()
        readyPage(&health)
        #expect(health.handle(.beatDue, at: at(1)) == .sendBeat(1))
        // The host was blocked for four seconds: one late tick, no catch-up.
        #expect(health.handle(.beatDue, at: at(5)) == .none)
        _ = health.handle(.answered(generation: 1, beat: 1), at: at(5.01))
        #expect(health.handle(.beatDue, at: at(6)) == .sendBeat(2))
        #expect(health.handle(.beatDue, at: at(7)) == .sendBeat(3))   // beat 2 missed
        // Late again while beat 3 waits: still only one miss so far.
        #expect(health.handle(.beatDue, at: at(9)) == .none)
        #expect(health.handle(.beatDue, at: at(10)) == .fallBack(.unresponsive))
    }

    @Test func answersFromAnOlderPageDoNotCount() {
        var health = SkinHealth()
        readyPage(&health, generation: 1)
        _ = health.handle(.beatDue, at: at(1))
        _ = health.handle(.discarded, at: at(1.5))
        readyPage(&health, generation: 2, start: 2)
        _ = health.handle(.beatDue, at: at(3))
        _ = health.handle(.beatDue, at: at(4))
        _ = health.handle(.answered(generation: 1, beat: 1), at: at(4.5))
        _ = health.handle(.answered(generation: 1, beat: 2), at: at(4.6))
        #expect(health.handle(.beatDue, at: at(5)) == .fallBack(.unresponsive))
    }

    @Test func closingAndSleepingCancelTheBeatAndAWakeWaitsFiveSeconds() {
        var health = SkinHealth()
        readyPage(&health)
        _ = health.handle(.beatDue, at: at(1))
        _ = health.handle(.hidden, at: at(1.5))
        #expect(!health.beats)
        #expect(health.handle(.beatDue, at: at(2)) == .none)
        // Shown again: a fresh run, the beat sent before closing is forgotten.
        _ = health.handle(.shown, at: at(10))
        #expect(health.handle(.beatDue, at: at(10)) == .sendBeat(2))

        _ = health.handle(.willSleep, at: at(10.5))
        #expect(!health.beats)
        #expect(health.handle(.beatDue, at: at(11)) == .none)
        _ = health.handle(.didWake, at: at(100))
        #expect(health.beats)
        for second in 100...104 {
            #expect(health.handle(.beatDue, at: at(Double(second))) == .none)
        }
        #expect(health.handle(.beatDue, at: at(105)) == .sendBeat(3))
        #expect(health.handle(.beatDue, at: at(106)) == .sendBeat(4))
        #expect(health.handle(.beatDue, at: at(107)) == .fallBack(.unresponsive))
    }

    @Test func aWakeAlsoGivesALoadingPageTheGrace() {
        var health = SkinHealth()
        _ = health.handle(.shown, at: at(0))
        _ = health.handle(.delivered(skin: skin, generation: 1), at: at(0))
        _ = health.handle(.willSleep, at: at(1))
        #expect(health.loadDeadline == nil)
        #expect(health.handle(.loadDeadline(generation: 1), at: at(3)) == .none)
        _ = health.handle(.didWake, at: at(60))
        #expect(health.loadDeadline == at(65))
        #expect(health.handle(.loadDeadline(generation: 1), at: at(64)) == .none)
        #expect(health.handle(.loadDeadline(generation: 1), at: at(65)) == .fallBack(.loadTimedOut))
    }

    // MARK: Content process, script errors

    @Test func aContentProcessExitFailsOnlyWhileShown() {
        var health = SkinHealth()
        readyPage(&health)
        #expect(health.handle(.terminated(generation: 1), at: at(2)) == .fallBack(.crashed))
        #expect(health.failureCount(skin) == 1)

        _ = health.handle(.discarded, at: at(2))
        readyPage(&health, generation: 2, start: 3)
        _ = health.handle(.hidden, at: at(4))
        #expect(health.handle(.terminated(generation: 2), at: at(5)) == .dropView)
        #expect(health.failureCount(skin) == 1)
        // Hidden while still loading: no failure either.
        _ = health.handle(.delivered(skin: skin, generation: 3), at: at(6))
        #expect(health.handle(.terminated(generation: 3), at: at(7)) == .dropView)
        #expect(health.failureCount(skin) == 1)
    }

    @Test func scriptErrorsAfterReadyAreOnlyRecorded() {
        var health = SkinHealth()
        readyPage(&health)
        for second in 1...5 {
            #expect(health.handle(.scriptError(generation: 1), at: at(Double(second))) == .none)
        }
        #expect(health.beats)
        #expect(health.failureCount(skin) == 0)
    }

    // MARK: Counting

    @Test func onePageCountsOnceEvenWhenItTimesOutAndThenExits() {
        var health = SkinHealth()
        _ = health.handle(.shown, at: at(0))
        _ = health.handle(.delivered(skin: skin, generation: 1), at: at(0))
        #expect(health.handle(.loadDeadline(generation: 1), at: at(3)) == .fallBack(.loadTimedOut))
        #expect(health.handle(.terminated(generation: 1), at: at(3.1)) == .none)
        #expect(health.handle(.loadFailed(generation: 1), at: at(3.2)) == .none)
        #expect(health.failureCount(skin) == 1)
    }

    @Test func threeFailuresInARowStopAutomaticAttempts() {
        var health = SkinHealth()
        for generation in 1...3 {
            #expect(!health.isStopped(skin))
            let start = Double(generation * 10)
            _ = health.handle(.delivered(skin: skin, generation: generation), at: at(start))
            _ = health.handle(.loadDeadline(generation: generation), at: at(start + 3))
            _ = health.handle(.discarded, at: at(start + 3))
        }
        #expect(health.isStopped(skin))
        #expect(!health.isStopped("skin.b"))
        // Each way back: choosing it again, a change to its files.
        _ = health.handle(.chosen(skin: skin), at: at(50))
        #expect(!health.isStopped(skin) && health.failureCount(skin) == 0)
        _ = health.handle(.packageFailed(skin: skin, reason: "缺少 manifest.json"), at: at(51))
        _ = health.handle(.packageFailed(skin: skin, reason: "缺少 manifest.json"), at: at(52))
        #expect(health.handle(.packageFailed(skin: skin, reason: "缺少 manifest.json"), at: at(53))
                == .fallBack(.package("缺少 manifest.json")))
        #expect(health.isStopped(skin))
        _ = health.handle(.filesChanged(skin: skin), at: at(60))
        #expect(!health.isStopped(skin) && health.failureCount(skin) == 0)
        // A relaunch is a new machine.
        #expect(!SkinHealth().isStopped(skin))
    }

    @Test func failuresWithinTwoSecondsOfAFileChangeDoNotCount() {
        var health = SkinHealth()
        _ = health.handle(.filesChanged(skin: skin), at: at(10))
        #expect(health.handle(.packageFailed(skin: skin, reason: "manifest.json 无法读取"), at: at(10.5))
                == .fallBack(.package("manifest.json 无法读取")))
        _ = health.handle(.shown, at: at(10.6))
        _ = health.handle(.delivered(skin: skin, generation: 1), at: at(10.6))
        _ = health.handle(.terminated(generation: 1), at: at(11.9))
        #expect(health.failureCount(skin) == 0)
        // Two seconds on, failures count again.
        _ = health.handle(.discarded, at: at(12))
        _ = health.handle(.delivered(skin: skin, generation: 2), at: at(12))
        _ = health.handle(.terminated(generation: 2), at: at(12.1))
        #expect(health.failureCount(skin) == 1)
    }

    @Test func thirtySecondsOnScreenAndHealthyClearTheCount() {
        var health = SkinHealth()
        _ = health.handle(.delivered(skin: skin, generation: 1), at: at(0))
        _ = health.handle(.loadDeadline(generation: 1), at: at(3))
        _ = health.handle(.discarded, at: at(3))
        #expect(health.failureCount(skin) == 1)

        // Twenty seconds in one open, ten in the next: thirty in all.
        readyPage(&health, generation: 2, start: 10)
        for second in 10...30 {
            _ = health.handle(.beatDue, at: at(Double(second)))
            _ = health.handle(.answered(generation: 2, beat: second - 9), at: at(Double(second) + 0.05))
        }
        _ = health.handle(.hidden, at: at(30.5))
        #expect(health.failureCount(skin) == 1)
        _ = health.handle(.shown, at: at(100))
        for (index, second) in (100...110).enumerated() {
            _ = health.handle(.beatDue, at: at(Double(second)))
            _ = health.handle(.answered(generation: 2, beat: 22 + index), at: at(Double(second) + 0.05))
        }
        #expect(health.failureCount(skin) == 0)
    }

    @Test func aMissedBeatStartsTheHealthyTimeOver() {
        var health = SkinHealth()
        _ = health.handle(.delivered(skin: skin, generation: 1), at: at(0))
        _ = health.handle(.loadDeadline(generation: 1), at: at(3))
        _ = health.handle(.discarded, at: at(3))
        readyPage(&health, generation: 2, start: 10)
        var beat = 0
        for second in 10...49 {
            #expect(health.handle(.beatDue, at: at(Double(second))) == .sendBeat(beat + 1))
            beat += 1
            // One beat at 25 s goes unanswered.
            if second != 25 { _ = health.handle(.answered(generation: 2, beat: beat), at: at(Double(second) + 0.05)) }
        }
        // 26 → 49 s is 23 healthy seconds since the miss.
        #expect(health.failureCount(skin) == 1)
        for second in 50...57 {
            beat += 1
            _ = health.handle(.beatDue, at: at(Double(second)))
            _ = health.handle(.answered(generation: 2, beat: beat), at: at(Double(second) + 0.05))
        }
        #expect(health.failureCount(skin) == 0)
    }
}
