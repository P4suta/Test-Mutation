import Measurement

open Measurement

example (point : α) (runs : List (CoverageWitness α)) :
    compactCoverage runs point = true ↔ ∃ run ∈ runs, run point = true :=
  compactCoverageMembership point runs

example (left right : CoverageWitness α) :
    coverageMerge left right = coverageMerge right left :=
  coverageMergeCommutative left right

example (left middle right : CoverageWitness α) :
    coverageMerge (coverageMerge left middle) right = coverageMerge left (coverageMerge middle right) :=
  coverageMergeAssociative left middle right

example (witness : CoverageWitness α) : coverageMerge witness witness = witness :=
  coverageMergeIdempotent witness

example (runs : List α) : compactedRunCount runs ≤ 1 :=
  compactedRunCountBound runs

example (observations : List α) (width : Nat) (positive : 0 < width)
    (conclude : List α → β) :
    conclude (interleave observations.length width (shard observations width)) =
      conclude observations :=
  sameVerdicts observations width positive conclude

example (width lane row : Nat) (inside : lane < width) :
    (lane + width * row) % width = lane ∧ (lane + width * row) / width = row :=
  shardPosition width lane row inside

example (jobs : Nat) (state : Work) (history : Reachable jobs state) :
    state.single + state.confirming ≤ jobs ∧ state.single + 2 * state.confirming ≤ 2 * jobs :=
  preparedBound jobs state history

example : Reachable 2 ⟨0, 2⟩ := twoConfirmations

example (pid limit : Int) (valid : child pid limit) :
    2 ≤ waitTarget pid ∧ waitTarget pid ≤ limit ∧ -limit ≤ groupTarget pid ∧ groupTarget pid ≤ -2 :=
  specificProcessTargets pid limit valid

example : afterFalseReadiness = .observing :=
  falseReadinessRetriesObservation

example : afterLostWake = .observing :=
  lostWakeRetriesObservationWithinBound

example : afterReadySessionClock = .waiting :=
  readySessionWaitsForCustodianStart

example : afterExpiredStartWithQueuedMessage = .queued :=
  queuedStartRemainsObservableAtDeadline

example : afterSessionEof = .typedFailure :=
  sessionEofPublishesTypedFailure

example (frame : Vector UInt8 6) : terminalAfterClosedStop frame = some frame :=
  closedStopRelaysQueuedReply frame

example : sessionFailureEffects = [.publishFailure, .awaitRelease, .exit] :=
  sessionFailurePrecedesCustodianExit

example : afterLostSessionReap = .failed :=
  lostSessionReapCannotExitCleanly

example : afterFailedSessionReply = .failed :=
  failedSessionReplyCannotExitCleanly

example : afterFailedStart = .typedFailure :=
  failedStartPublishesTypedFailure

example (pid limit : Int) (request : SignalRequest) :
    signalTarget (.driver pid) request limit = none ∧
    signalTarget (.collected pid) request limit = none ∧
    signalTarget (.leaseObserver pid) request limit = none ∧
    signalTarget (.sessionSupervisor pid pid) request limit = none :=
  passiveProcessTargets pid limit request

example (forked pid waited limit target : Int) :
    signalTarget (.custodian forked pid waited) .command limit = some target ↔
      (child pid limit ∧ forked = pid ∧ waited = 0) ∧ target = pid :=
  exactCustodianTarget forked pid waited limit target

example (pid session limit : Int) :
    dedicatedSession pid session limit ↔ child pid limit ∧ session = pid :=
  dedicatedSessionIdentity pid session limit

example (pid group limit target : Int) (pending : Option Int) :
    signalTarget (.commandSupervisor pid group pending) .group limit = some target ↔
      (child pid limit ∧ group = pid) ∧ target = -pid :=
  ownedGroupTarget pid group limit target pending

example (pid group limit target : Int) (pending : Option Int) :
    signalTarget (.commandSupervisor pid group pending) .cleanupGroup limit = some target ↔
      pending = some pid ∧ child pid limit ∧ target = -pid :=
  portableGroupCleanupBeforeReap pid group limit target pending

example (pid group limit target : Int) (pending : Option Int) :
    signalTarget (.commandSupervisor pid group pending) .command limit = some target ↔
      pending = some target ∧ child target limit :=
  unreapedCommandTarget pid group limit target pending

example (pid limit reported target : Int) (ok term : Bool) :
    linuxGroup pid limit reported ok term = some target ↔
      (child pid limit ∧ ok = true ∧ (reported = 0 ∨ reported = pid ∧ term = false)) ∧ target = -pid :=
  reservedCommandGroup pid limit reported target ok term

example (pid limit reported group target : Int) (ok : Bool) :
    linuxDirect pid limit reported group ok = some target ↔
      (child pid limit ∧ ok = true ∧ reported = 0 ∧ group ≠ pid) ∧ target = pid :=
  liveCommandFallback pid limit reported group target ok

example (pid limit waited target : Int) :
    adoptedTarget pid limit waited = some target ↔
      (child pid limit ∧ waited = 0) ∧ target = pid :=
  confirmedAdoptedChild pid limit waited target

example (error noChild : Int) (nonzero : noChild ≠ 0) (listing : List Int) :
    linuxDrained error noChild listing ↔ error = noChild :=
  exhaustedChildWait error noChild nonzero listing

#print axioms Measurement.sameVerdicts
#print axioms Measurement.shardPosition
#print axioms Measurement.preparedBound
#print axioms Measurement.twoConfirmations
#print axioms Measurement.specificProcessTargets
#print axioms Measurement.falseReadinessRetriesObservation
#print axioms Measurement.lostWakeRetriesObservationWithinBound
#print axioms Measurement.readySessionWaitsForCustodianStart
#print axioms Measurement.queuedStartRemainsObservableAtDeadline
#print axioms Measurement.sessionEofPublishesTypedFailure
#print axioms Measurement.closedStopRelaysQueuedReply
#print axioms Measurement.sessionFailurePrecedesCustodianExit
#print axioms Measurement.lostSessionReapCannotExitCleanly
#print axioms Measurement.failedSessionReplyCannotExitCleanly
#print axioms Measurement.failedStartPublishesTypedFailure
#print axioms Measurement.passiveProcessTargets
#print axioms Measurement.exactCustodianTarget
#print axioms Measurement.dedicatedSessionIdentity
#print axioms Measurement.ownedGroupTarget
#print axioms Measurement.portableGroupCleanupBeforeReap
#print axioms Measurement.unreapedCommandTarget
#print axioms Measurement.reservedCommandGroup
#print axioms Measurement.liveCommandFallback
#print axioms Measurement.confirmedAdoptedChild
#print axioms Measurement.exhaustedChildWait
#print axioms Measurement.compactCoverageMembership
#print axioms Measurement.coverageMergeCommutative
#print axioms Measurement.coverageMergeAssociative
#print axioms Measurement.coverageMergeIdempotent
#print axioms Measurement.compactedRunCountBound
