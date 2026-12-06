import Std
import Rules

namespace Measurement

abbrev CoverageWitness (α : Type u) := α → Bool

def coverageMerge (left right : CoverageWitness α) : CoverageWitness α :=
  fun point => left point || right point

def compactCoverage : List (CoverageWitness α) → CoverageWitness α
  | [] => fun _ => false
  | run :: runs => coverageMerge run (compactCoverage runs)

theorem compactCoverageMembership (point : α) (runs : List (CoverageWitness α)) :
    compactCoverage runs point = true ↔ ∃ run ∈ runs, run point = true := by
  induction runs with
  | nil => simp [compactCoverage]
  | cons run runs ih => simp [compactCoverage, coverageMerge, ih]

theorem coverageMergeCommutative (left right : CoverageWitness α) :
    coverageMerge left right = coverageMerge right left := by
  funext point
  simp [coverageMerge, Bool.or_comm]

theorem coverageMergeAssociative (left middle right : CoverageWitness α) :
    coverageMerge (coverageMerge left middle) right = coverageMerge left (coverageMerge middle right) := by
  funext point
  simp [coverageMerge, Bool.or_assoc]

theorem coverageMergeIdempotent (witness : CoverageWitness α) : coverageMerge witness witness = witness := by
  funext point
  simp [coverageMerge]

def compactedRunCount (runs : List α) : Nat :=
  if runs.isEmpty then 0 else 1

theorem compactedRunCountBound (runs : List α) : compactedRunCount runs ≤ 1 := by
  cases runs <;> simp [compactedRunCount]

def shard (xs : List α) (width lane row : Nat) : Option α :=
  let position := lane + width * row
  if lane < width ∧ selected position width (lane + 1) then xs[position]? else none

def interleave (count width : Nat) (read : Nat → Nat → Option α) : List α :=
  (List.range count).filterMap fun i => read (i % width) (i / width)

theorem shardPosition (width lane row : Nat) (inside : lane < width) :
    (lane + width * row) % width = lane ∧ (lane + width * row) / width = row := by
  have positive : 0 < width := Nat.zero_lt_of_lt inside
  simp [Nat.mod_eq_of_lt inside, Nat.add_mul_div_left _ _ positive, Nat.div_eq_of_lt inside]

private theorem readAll (xs : List α) :
    (List.range xs.length).filterMap (fun i => xs[i]?) = xs := by
  induction xs with
  | nil => rfl
  | cons a xs ih =>
    simp [List.range_succ_eq_map, List.filterMap_map, Function.comp_def, ih]

theorem sameVerdicts (xs : List α) (width : Nat) (positive : 0 < width)
    (conclude : List α → β) :
    conclude (interleave xs.length width (shard xs width)) = conclude xs := by
  apply congrArg conclude
  simpa [interleave, shard, selected, Nat.mod_lt _ positive, Nat.mod_add_div] using readAll xs

structure Work where
  single : Nat
  confirming : Nat

inductive Step (jobs : Nat) : Work → Work → Prop where
  | admit (s c : Nat) (fits : room (s + c) jobs) : Step jobs ⟨s, c⟩ ⟨s + 1, c⟩
  | confirm (s c : Nat) : Step jobs ⟨s + 1, c⟩ ⟨s, c + 1⟩
  | reset (s c : Nat) : Step jobs ⟨s, c + 1⟩ ⟨s + 1, c⟩
  | keep (state : Work) : Step jobs state state
  | publishSingle (s c : Nat) : Step jobs ⟨s + 1, c⟩ ⟨s, c⟩
  | publishRepeat (s c : Nat) : Step jobs ⟨s, c + 1⟩ ⟨s, c⟩
  | interrupt (state : Work) : Step jobs state ⟨0, 0⟩

inductive Reachable (jobs : Nat) : Work → Prop where
  | empty : Reachable jobs ⟨0, 0⟩
  | next {before after : Work} :
      Reachable jobs before → Step jobs before after → Reachable jobs after

theorem preparedBound (jobs : Nat) (state : Work) (history : Reachable jobs state) :
    state.single + state.confirming ≤ jobs ∧ state.single + 2 * state.confirming ≤ 2 * jobs := by
  induction history with
  | empty => simp
  | next _ transition ih =>
    cases transition <;> simp_all [room] <;> omega

theorem twoConfirmations : Reachable 2 ⟨0, 2⟩ :=
  Reachable.empty
    |>.next (.admit 0 0 (by simp [room]))
    |>.next (.admit 1 0 (by simp [room]))
    |>.next (.confirm 1 0)
    |>.next (.confirm 0 1)

theorem specificProcessTargets (pid limit : Int) (valid : child pid limit) :
    2 ≤ waitTarget pid ∧ waitTarget pid ≤ limit ∧ -limit ≤ groupTarget pid ∧ groupTarget pid ≤ -2 := by
  simp only [child] at valid
  simp only [waitTarget, groupTarget]
  omega

inductive ReadinessPhase where
  | waiting
  | observing
  | blocked
  deriving DecidableEq

def afterFalseReadiness : ReadinessPhase :=
  if readinessRetrySafe = true then .observing else .blocked

theorem falseReadinessRetriesObservation : afterFalseReadiness = .observing := by
  simp [afterFalseReadiness, readinessRetrySafe]

def afterLostWake : ReadinessPhase :=
  if lostWakeObservationBounded = true then .observing else .blocked

theorem lostWakeRetriesObservationWithinBound : afterLostWake = .observing := by
  simp [afterLostWake, lostWakeObservationBounded]

inductive ReadySessionState where
  | waiting
  | expired
  deriving DecidableEq

def afterReadySessionClock : ReadySessionState :=
  if custodianOwnsStartDeadline = true then .waiting else .expired

theorem readySessionWaitsForCustodianStart : afterReadySessionClock = .waiting := by
  simp [afterReadySessionClock, custodianOwnsStartDeadline]

inductive ExpiredStartObservation where
  | queued
  | lost
  deriving DecidableEq

def afterExpiredStartWithQueuedMessage : ExpiredStartObservation :=
  if expiredStartChecksQueue = true then .queued else .lost

theorem queuedStartRemainsObservableAtDeadline : afterExpiredStartWithQueuedMessage = .queued := by
  simp [afterExpiredStartWithQueuedMessage, expiredStartChecksQueue]

inductive SessionTerminalObservation where
  | typedFailure
  | missingResult
  deriving DecidableEq

def afterSessionEof : SessionTerminalObservation :=
  if sessionEofHasTypedFailure = true then .typedFailure else .missingResult

theorem sessionEofPublishesTypedFailure : afterSessionEof = .typedFailure := by
  simp [afterSessionEof, sessionEofHasTypedFailure]

def terminalAfterClosedStop (frame : Vector UInt8 6) : Option (Vector UInt8 6) :=
  if closedStopDrainsReply then some frame else none

theorem closedStopRelaysQueuedReply (frame : Vector UInt8 6) :
    terminalAfterClosedStop frame = some frame := by
  simp [terminalAfterClosedStop, closedStopDrainsReply]

inductive SessionFailureEffect where
  | publishFailure
  | awaitRelease
  | exit
  deriving DecidableEq

def sessionFailureEffects : List SessionFailureEffect :=
  if sessionFailurePublishPrecedesExit = true then
    [.publishFailure, .awaitRelease, .exit]
  else
    [.exit]

theorem sessionFailurePrecedesCustodianExit :
    sessionFailureEffects = [.publishFailure, .awaitRelease, .exit] := by
  simp [sessionFailureEffects, sessionFailurePublishPrecedesExit]

inductive SessionFailureExit where
  | failed
  | clean
  deriving DecidableEq

def afterLostSessionReap : SessionFailureExit :=
  if sessionFailureRejectsLostReap = true then .failed else .clean

theorem lostSessionReapCannotExitCleanly : afterLostSessionReap = .failed := by
  simp [afterLostSessionReap, sessionFailureRejectsLostReap]

def afterFailedSessionReply : SessionFailureExit :=
  if sessionFailureRejectsFailedReply = true then .failed else .clean

theorem failedSessionReplyCannotExitCleanly : afterFailedSessionReply = .failed := by
  simp [afterFailedSessionReply, sessionFailureRejectsFailedReply]

def afterFailedStart : SessionTerminalObservation :=
  if failedStartHasTypedFailure = true then .typedFailure else .missingResult

theorem failedStartPublishesTypedFailure : afterFailedStart = .typedFailure := by
  simp [afterFailedStart, failedStartHasTypedFailure]

private theorem conditionalTarget (condition : Prop) [Decidable condition] (value target : Int) :
    (if condition then some value else none) = some target ↔ condition ∧ target = value := by
  by_cases holds : condition <;> simp [holds, eq_comm]

inductive ProcessState where
  | driver (received : Int)
  | custodian (forked pid waited : Int)
  | sessionSupervisor (pid session : Int)
  | commandSupervisor (pid group : Int) (unreaped : Option Int)
  | collected (former : Int)
  | leaseObserver (listed : Int)

inductive SignalRequest where
  | group
  | cleanupGroup
  | command

def signalTarget (state : ProcessState) (request : SignalRequest) (limit : Int) : Option Int :=
  match state with
  | .driver received => driverTarget received
  | .custodian forked pid waited => custodianTarget forked pid waited limit
  | .sessionSupervisor _ _ => none
  | .collected former => collectedTarget former
  | .leaseObserver listed => leaseTarget listed
  | .commandSupervisor pid group unreaped =>
    match request with
    | .group => portableGroup pid group limit false
    | .cleanupGroup => if unreaped = some pid then portableGroup pid group limit true else none
    | .command => directCommand unreaped limit

theorem passiveProcessTargets (pid limit : Int) (request : SignalRequest) :
    signalTarget (.driver pid) request limit = none ∧
    signalTarget (.collected pid) request limit = none ∧
    signalTarget (.leaseObserver pid) request limit = none ∧
    signalTarget (.sessionSupervisor pid pid) request limit = none := by
  exact ⟨rfl, rfl, rfl, rfl⟩

theorem exactCustodianTarget (forked pid waited limit target : Int) :
    signalTarget (.custodian forked pid waited) .command limit = some target ↔
      (child pid limit ∧ forked = pid ∧ waited = 0) ∧ target = pid := by
  simp [signalTarget, custodianTarget, child, and_assoc, eq_comm]

theorem dedicatedSessionIdentity (pid session limit : Int) :
    dedicatedSession pid session limit ↔ child pid limit ∧ session = pid := by
  simp [dedicatedSession, child, and_assoc]

theorem ownedGroupTarget (pid group limit target : Int) (pending : Option Int) :
    signalTarget (.commandSupervisor pid group pending) .group limit = some target ↔
      (child pid limit ∧ group = pid) ∧ target = -pid := by
  simp [signalTarget, portableGroup, groupTarget, child, and_assoc, eq_comm]

theorem unreapedCommandTarget (pid group limit target : Int) (pending : Option Int) :
    signalTarget (.commandSupervisor pid group pending) .command limit = some target ↔
      pending = some target ∧ child target limit := by
  cases pending with
  | none => simp [signalTarget, directCommand]
  | some command =>
    simp only [signalTarget, directCommand, Option.bind, child]
    split
    · rename_i valid
      constructor
      · intro sent
        cases sent
        exact ⟨rfl, valid⟩
      · intro eligible
        exact eligible.1
    · rename_i invalid
      constructor
      · intro sent
        cases sent
      · rintro ⟨same, valid⟩
        cases same
        exact False.elim (invalid valid)

theorem portableGroupCleanupBeforeReap (pid group limit target : Int) (pending : Option Int) :
    signalTarget (.commandSupervisor pid group pending) .cleanupGroup limit = some target ↔
      pending = some pid ∧ child pid limit ∧ target = -pid := by
  by_cases reserved : pending = some pid
  · simp [signalTarget, reserved, portableGroup, groupTarget, child, and_assoc, eq_comm]
  · simp [signalTarget, reserved]

theorem reservedCommandGroup (pid limit reported target : Int) (ok term : Bool) :
    linuxGroup pid limit reported ok term = some target ↔
      (child pid limit ∧ ok = true ∧ (reported = 0 ∨ reported = pid ∧ term = false)) ∧ target = -pid :=
  conditionalTarget _ _ _

theorem liveCommandFallback (pid limit reported group target : Int) (ok : Bool) :
    linuxDirect pid limit reported group ok = some target ↔
      (child pid limit ∧ ok = true ∧ reported = 0 ∧ group ≠ pid) ∧ target = pid :=
  conditionalTarget _ _ _

theorem confirmedAdoptedChild (pid limit waited target : Int) :
    adoptedTarget pid limit waited = some target ↔
      (child pid limit ∧ waited = 0) ∧ target = pid :=
  conditionalTarget _ _ _

theorem exhaustedChildWait (error noChild : Int) (nonzero : noChild ≠ 0) (listing : List Int) :
    linuxDrained error noChild listing ↔ error = noChild := by
  constructor
  · intro h
    exact h.2
  · rintro rfl
    exact ⟨nonzero, rfl⟩

end Measurement
