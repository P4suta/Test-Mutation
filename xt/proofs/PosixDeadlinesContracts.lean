import PosixDeadlines

open PosixDeadlines

example (preparation relay : Nat) (margin : preparation + relay ≤ PosixDeadlineRules.relayMillis) :
    0 < PosixDeadlineRules.custodianReadyMillis ∧ 0 < PosixDeadlineRules.relayMillis ∧
      ∃ frameAt, custodianFrameAt preparation relay = some frameAt ∧ driverStartupEnd frameAt = .custodianFrame :=
  custodianFrameDecidesStartup preparation relay margin

example :
    0 < PosixDeadlineRules.descendantCleanupMillis ∧ 0 < PosixDeadlineRules.relayMillis ∧
      contains PosixDeadlineRules.sessionStopMillis PosixDeadlineRules.descendantCleanupMillis :=
  sessionStopContainsSessionCleanup

example :
    0 < PosixDeadlineRules.sessionStopMillis ∧ 0 < PosixDeadlineRules.relayMillis ∧
      contains PosixDeadlineRules.expiryMillis PosixDeadlineRules.sessionStopMillis :=
  expiryContainsSessionStop

example :
    0 < PosixDeadlineRules.descendantCleanupMillis ∧ 0 < PosixDeadlineRules.relayMillis ∧
      contains PosixDeadlineRules.endAllForceMillis PosixDeadlineRules.descendantCleanupMillis ∧
      contains PosixDeadlineRules.superviseForceMillis PosixDeadlineRules.descendantCleanupMillis :=
  forcedFrameReachesPool

example : released .unstarted = 0 ∧ released .failed = 0 :=
  failureBeforeStartReleasedNoCommand

example (fuel : Nat) (outcome : Nat → Attempt) : ((attempts fuel outcome).map released).sum ≤ 1 :=
  retriedStartupReleasesCommandAtMostOnce fuel outcome

example : ((spawn fun position => if position = 0 then .unstarted else .started).map released).sum = 1 :=
  timedOutStartupIsRetried

example :
    PosixDeadlineRules.retryBounded = true ∧ 0 < PosixDeadlineRules.driverReadyMillis ∧
      0 < PosixDeadlineRules.abortMillis ∧ 0 < PosixDeadlineRules.expiryMillis ∧
      PosixDeadlineRules.startupAttempts * attemptMillis ≤ startupBoundMillis ∧
      ∀ (outcome : Nat → Attempt) (durations : List Nat),
        durations.length = (spawn outcome).length → (∀ d ∈ durations, d ≤ attemptMillis) →
          durations.sum ≤ startupBoundMillis :=
  startupTimeBounded

#print axioms PosixDeadlines.custodianFrameDecidesStartup
#print axioms PosixDeadlines.sessionStopContainsSessionCleanup
#print axioms PosixDeadlines.expiryContainsSessionStop
#print axioms PosixDeadlines.forcedFrameReachesPool
#print axioms PosixDeadlines.failureBeforeStartReleasedNoCommand
#print axioms PosixDeadlines.retriedStartupReleasesCommandAtMostOnce
#print axioms PosixDeadlines.timedOutStartupIsRetried
#print axioms PosixDeadlines.startupTimeBounded
