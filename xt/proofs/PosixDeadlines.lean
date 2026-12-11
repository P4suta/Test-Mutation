import Std
import PosixDeadlineRules

namespace PosixDeadlines

open PosixDeadlineRules

/-!
Times are whole milliseconds from the moment that a waiter starts its wait.
The relay margin covers what the source cannot bound: the preparation of the custodian,
the reap that ends a wait inside another wait, and the delivery of a reply over a local socket.
Each theorem therefore takes that margin as a hypothesis.
A deadline that the rules can't read becomes zero, so each theorem also requires its inner deadlines and the margin to be positive.
-/

inductive StartupEnd where
  | custodianFrame
  | driverDeadline
  deriving DecidableEq, Repr

/-- The driver reads a frame that arrives by its deadline, and ends its own wait otherwise. -/
def driverStartupEnd (frameAt : Nat) : StartupEnd :=
  if frameAt ≤ driverReadyMillis then .custodianFrame else .driverDeadline

/-- The custodian starts its wait `preparation` after the driver, and replies at its own deadline. -/
def custodianFrameAt (preparation relay : Nat) : Option Nat :=
  if custodianRepliesAtDeadline then some (preparation + custodianReadyMillis + relay) else none

theorem custodianFrameDecidesStartup (preparation relay : Nat) (margin : preparation + relay ≤ relayMillis) :
    0 < custodianReadyMillis ∧ 0 < relayMillis ∧
      ∃ frameAt, custodianFrameAt preparation relay = some frameAt ∧
        driverStartupEnd frameAt = .custodianFrame := by
  have replies : custodianRepliesAtDeadline = true := by decide
  have nested : custodianReadyMillis + relayMillis ≤ driverReadyMillis := by decide
  have arrives : preparation + custodianReadyMillis + relay ≤ driverReadyMillis := by omega
  refine ⟨by decide, by decide, preparation + custodianReadyMillis + relay, ?_, ?_⟩
  · simp [custodianFrameAt, replies]
  · simp [driverStartupEnd, arrives]

/-- A waiter receives every answer that the wait inside it gives within its deadline and the relay margin. -/
def contains (outer inner : Nat) : Prop :=
  ∀ answer delay, answer ≤ inner → delay ≤ relayMillis → answer + delay ≤ outer

theorem sessionStopContainsSessionCleanup :
    0 < descendantCleanupMillis ∧ 0 < relayMillis ∧ contains sessionStopMillis descendantCleanupMillis := by
  have nested : descendantCleanupMillis + relayMillis ≤ sessionStopMillis := by decide
  refine ⟨by decide, by decide, ?_⟩
  unfold contains
  intro answer delay answered relayed
  omega

theorem expiryContainsSessionStop :
    0 < sessionStopMillis ∧ 0 < relayMillis ∧ contains expiryMillis sessionStopMillis := by
  have nested : sessionStopMillis + relayMillis ≤ expiryMillis := by decide
  refine ⟨by decide, by decide, ?_⟩
  unfold contains
  intro answer delay answered relayed
  omega

theorem forcedFrameReachesPool :
    0 < descendantCleanupMillis ∧ 0 < relayMillis ∧
      contains endAllForceMillis descendantCleanupMillis ∧ contains superviseForceMillis descendantCleanupMillis := by
  have endAll : descendantCleanupMillis + relayMillis ≤ endAllForceMillis := by decide
  have supervised : descendantCleanupMillis + relayMillis ≤ superviseForceMillis := by decide
  refine ⟨by decide, by decide, ?_, ?_⟩
  · unfold contains
    intro answer delay answered relayed
    omega
  · unfold contains
    intro answer delay answered relayed
    omega

inductive Attempt where
  | started
  | unstarted
  | failed
  deriving DecidableEq, Repr

/-- The commands that one attempt released, where only a sent `S` releases one. -/
def released : Attempt → Nat
  | .started => 1
  | .unstarted => if startSendsStartLast && retryWrapsOnlyStart then 0 else 1
  | .failed => if startSendsStartLast && retryWrapsOnlyStart then 0 else 1

/-- The attempts of the pool with `fuel` attempts left, where `outcome` gives the outcome of each attempt in order. -/
def attempts : Nat → (Nat → Attempt) → List Attempt
  | 0, _ => []
  | fuel + 1, outcome =>
      match outcome 0 with
      | .unstarted => .unstarted :: attempts fuel (fun position => outcome (position + 1))
      | .started => [.started]
      | .failed => [.failed]

def spawn (outcome : Nat → Attempt) : List Attempt :=
  attempts startupAttempts outcome

theorem failureBeforeStartReleasedNoCommand : released .unstarted = 0 ∧ released .failed = 0 := by
  decide

theorem retriedStartupReleasesCommandAtMostOnce (fuel : Nat) (outcome : Nat → Attempt) :
    ((attempts fuel outcome).map released).sum ≤ 1 := by
  have unstarted : released .unstarted = 0 := by decide
  have failed : released .failed = 0 := by decide
  induction fuel generalizing outcome with
  | zero => simp [attempts]
  | succ fuel ih =>
      unfold attempts
      cases outcome 0 with
      | started => simp [released]
      | unstarted =>
          have rest := ih (fun position => outcome (position + 1))
          simp [unstarted]
          omega
      | failed => simp [failed]

theorem timedOutStartupIsRetried :
    ((spawn fun position => if position = 0 then .unstarted else .started).map released).sum = 1 := by
  decide

/-- The longest attempt: the wait for the readiness frame, the abort, and the expiry of a custodian that stays. -/
def attemptMillis : Nat := driverReadyMillis + abortMillis + expiryMillis

/-- The sum of the deadlines of the attempts to start one test, whatever the outcome of each attempt. -/
def startupBoundMillis : Nat := 18000

private theorem attemptsWithinFuel (fuel : Nat) (outcome : Nat → Attempt) :
    (attempts fuel outcome).length ≤ fuel := by
  induction fuel generalizing outcome with
  | zero => simp [attempts]
  | succ fuel ih =>
      unfold attempts
      cases outcome 0 with
      | started => simp
      | unstarted =>
          have rest := ih (fun position => outcome (position + 1))
          simp
          omega
      | failed => simp

private theorem sumWithinBound (durations : List Nat) (bound : Nat) (each : ∀ d ∈ durations, d ≤ bound) :
    durations.sum ≤ durations.length * bound := by
  induction durations with
  | nil => simp
  | cons first rest ih =>
      have head : first ≤ bound := each first (List.mem_cons_self ..)
      have tail : rest.sum ≤ rest.length * bound :=
        ih (fun later member => each later (List.mem_cons_of_mem first member))
      rw [List.sum_cons, List.length_cons, Nat.add_mul, Nat.one_mul]
      omega

theorem startupTimeBounded :
    retryBounded = true ∧ 0 < driverReadyMillis ∧ 0 < abortMillis ∧ 0 < expiryMillis ∧
      startupAttempts * attemptMillis ≤ startupBoundMillis ∧
      ∀ (outcome : Nat → Attempt) (durations : List Nat),
        durations.length = (spawn outcome).length → (∀ d ∈ durations, d ≤ attemptMillis) →
          durations.sum ≤ startupBoundMillis := by
  have bounded : retryBounded = true := by decide
  have fits : startupAttempts * attemptMillis ≤ startupBoundMillis := by decide
  refine ⟨bounded, by decide, by decide, by decide, fits, ?_⟩
  intro outcome durations counted each
  have within := sumWithinBound durations attemptMillis each
  have few : durations.length ≤ startupAttempts := by
    rw [counted]
    exact attemptsWithinFuel startupAttempts outcome
  have scaled : durations.length * attemptMillis ≤ startupAttempts * attemptMillis :=
    Nat.mul_le_mul_right attemptMillis few
  omega

end PosixDeadlines
