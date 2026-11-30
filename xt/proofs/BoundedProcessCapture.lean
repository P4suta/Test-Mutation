import Std
import BoundedProcessCaptureRules

namespace BoundedProcessCapture

inductive Stream where
  | stdout
  | stderr

structure Capture where
  stdout : Nat
  stderr : Nat
  remaining : Nat
  overflowed : Bool

def retained (state : Capture) : Nat :=
  state.stdout + state.stderr

def initial (budget : Nat) : Capture :=
  ⟨0, 0, budget, false⟩

def read (state : Capture) (stream : Stream) (count : Nat) : Capture :=
  let kept := keepBytes count state.remaining
  let left := remainingBytes state.remaining kept
  let overflowed := state.overflowed || readOverflow count kept
  match stream with
  | .stdout => { state with stdout := state.stdout + kept, remaining := left, overflowed }
  | .stderr => { state with stderr := state.stderr + kept, remaining := left, overflowed }

inductive Reachable (budget : Nat) : Capture → Prop where
  | initial : Reachable budget (initial budget)
  | next {before : Capture} :
      Reachable budget before → (stream : Stream) → (count : Nat) → Reachable budget (read before stream count)

private theorem readConservesSharedBudget (state : Capture) (stream : Stream) (count : Nat) :
    retained (read state stream count) + (read state stream count).remaining =
      retained state + state.remaining := by
  cases stream <;> by_cases small : count < state.remaining <;>
    simp [read, retained, keepBytes, remainingBytes, small] <;> omega

theorem sharedBudgetConserved (budget : Nat) (state : Capture) (history : Reachable budget state) :
    retained state + state.remaining = budget := by
  induction history with
  | initial => simp [initial, retained]
  | next history stream count ih =>
    exact (readConservesSharedBudget _ stream count).trans ih

theorem retainedBytesWithinBudget (budget : Nat) (state : Capture) (history : Reachable budget state) :
    retained state ≤ budget := by
  have conserved := sharedBudgetConserved budget state history
  omega

theorem discardedReadReportsOverflow (state : Capture) (stream : Stream) (count : Nat)
    (discarded : keepBytes count state.remaining < count) :
    (read state stream count).overflowed = true := by
  cases stream <;> simp [read, readOverflow, discarded]

theorem overflowStopsRetention (state : Capture) (first next : Stream) (count nextCount : Nat)
    (overflow : readOverflow count (keepBytes count state.remaining) = true) :
    retained (read (read state first count) next nextCount) = retained (read state first count) := by
  cases first <;> cases next <;> by_cases small : count < state.remaining <;>
    simp [read, retained, keepBytes, remainingBytes, readOverflow, small] at overflow ⊢ <;> omega

inductive CapturePhase where
  | running
  | stopping
  | completed
  | reaped

inductive SignalRequest where
  | stopGroup
  | signalRoot

def signalTarget (phase : CapturePhase) (request : SignalRequest) (pid limit : Int)
    (ready : Bool) : Option Int :=
  match phase, request with
  | .running, .signalRoot => ownedRoot pid limit ready false
  | .stopping, .stopGroup => ownedGroup pid limit ready false
  | .completed, .stopGroup => if normalStop = true then ownedGroup pid limit ready false else none
  | .reaped, .stopGroup => ownedGroup pid limit ready true
  | .reaped, .signalRoot => ownedRoot pid limit ready true
  | _, _ => none

theorem activeCleanupRequiresLiveObservation (pid limit observed target : Int) (ready reaped : Bool)
    (sent : activeCleanupGroup pid limit observed ready reaped = some target) :
    observed = 0 := by
  simp only [activeCleanupGroup] at sent
  split at sent
  · assumption
  · cases sent

theorem activeCleanupTargetsOwnedUnreapedGroup (pid limit observed target : Int) (ready reaped : Bool)
    (sent : activeCleanupGroup pid limit observed ready reaped = some target) :
    observed = 0 ∧ captureChild pid limit ∧ ready = true ∧ reaped = false ∧ target = -pid := by
  simp only [activeCleanupGroup] at sent
  split at sent
  · rename_i live
    simp only [ownedGroup] at sent
    split at sent
    · rename_i owned
      exact ⟨live, owned.1, owned.2.1, owned.2.2, (Option.some.inj sent).symm⟩
    · cases sent
  · cases sent

theorem observedExitHasNoCleanupTarget (pid limit : Int) (ready reaped : Bool) :
    activeCleanupGroup pid limit pid ready reaped = none := by
  by_cases zero : pid = 0
  · subst pid
    simp [activeCleanupGroup, ownedGroup, captureChild]
  · simp [activeCleanupGroup, zero]

theorem unconfirmedCaptureHasNoSignalTarget (pid limit : Int) :
    signalTarget .stopping .stopGroup pid limit false = none := by
  simp [signalTarget, ownedGroup]

theorem reapedCaptureHasNoSignalTarget (pid limit : Int) (ready : Bool) (request : SignalRequest) :
    signalTarget .reaped request pid limit ready = none := by
  cases request <;> simp [signalTarget, ownedGroup, ownedRoot]

theorem stopTargetsOwnedGroup (pid limit target : Int) (ready : Bool)
    (sent : signalTarget .stopping .stopGroup pid limit ready = some target) :
    target = -pid := by
  simp only [signalTarget, ownedGroup] at sent
  split at sent
  · exact (Option.some.inj sent).symm
  · cases sent

theorem normalCompletionSendsNoSignal (pid limit : Int) (ready : Bool) (request : SignalRequest) :
    signalTarget .completed request pid limit ready = none := by
  cases request <;> simp [signalTarget, normalStop]

end BoundedProcessCapture
