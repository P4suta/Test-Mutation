import Std
import BoundedWindowsProcessCaptureRules

namespace BoundedWindowsProcessCapture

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

theorem sharedStreamBudgetConserved (budget : Nat) (state : Capture) (history : Reachable budget state) :
    retained state + state.remaining = budget := by
  induction history with
  | initial => simp [initial, retained]
  | next history stream count ih =>
    exact (readConservesSharedBudget _ stream count).trans ih

theorem retainedBytesWithinSharedBudget (budget : Nat) (state : Capture) (history : Reachable budget state) :
    retained state ≤ budget := by
  have conserved := sharedStreamBudgetConserved budget state history
  omega

inductive JobEndReason where
  | outputLimit
  | deadline
  | rootExit

def endRequested : JobEndReason → Bool
  | .outputLimit => overflowRequestsEnd
  | .deadline => deadlineRequestsEnd
  | .rootExit => rootExitRequestsEnd

theorem outputLimitRequestsJobEnd : endRequested .outputLimit = true := by
  simp [endRequested, overflowRequestsEnd]

theorem deadlineRequestsJobEnd : endRequested .deadline = true := by
  simp [endRequested, deadlineRequestsEnd]

theorem deadlineUsesMonotonicTime : monotonicDeadline = true := by
  simp [monotonicDeadline]

theorem rootExitRequestsJobEnd : endRequested .rootExit = true := by
  simp [endRequested, rootExitRequestsEnd]

inductive JobCreationState where
  | detached
  | contained
  deriving DecidableEq

def creationState : JobCreationState :=
  if jobAssignedAtCreation && extendedStartupInfoPresent && jobBreakawayDisabled then
    .contained
  else
    .detached

theorem creationContainsRoot : creationState = .contained := by
  simp [creationState, jobAssignedAtCreation, extendedStartupInfoPresent, jobBreakawayDisabled]

inductive JobDrainPhase where
  | running
  | terminationRequested
  | rootWaited
  | polling
  | drained
  | failed
  deriving DecidableEq

def jobDrainStep (phase : JobDrainPhase) (active : Nat) : JobDrainPhase :=
  match phase with
  | .running => if stopTerminatesJob then .terminationRequested else .failed
  | .terminationRequested => if stopWaitsForRoot then .rootWaited else .failed
  | .rootWaited => .polling
  | .polling =>
      if active = 0 then
        if stopWaitsForNoActiveProcesses then .drained else .failed
      else if activeProcessesRetry then .polling else .failed
  | .drained => .drained
  | .failed => .failed

theorem activeDescendantsRetry (active : Nat) (positive : 0 < active) :
    jobDrainStep .polling active = .polling := by
  simp [jobDrainStep, Nat.ne_of_gt positive, activeProcessesRetry]

theorem zeroActiveCompletesDrain : jobDrainStep .polling 0 = .drained := by
  simp [jobDrainStep, stopWaitsForNoActiveProcesses]

theorem rootExitUsesWholeJobDrain :
    rootExitRequestsEnd = true ∧
      jobAssignedAtCreation = true ∧
      extendedStartupInfoPresent = true ∧
      jobBreakawayDisabled = true ∧
      endJobCallsNativeStop = true ∧
      stopTerminatesJob = true ∧
      stopWaitsForRoot = true ∧
      stopWaitsForNoActiveProcesses = true ∧
      activeProcessesRetry = true := by
  simp [rootExitRequestsEnd, jobAssignedAtCreation, extendedStartupInfoPresent, jobBreakawayDisabled,
    endJobCallsNativeStop, stopTerminatesJob, stopWaitsForRoot, stopWaitsForNoActiveProcesses,
    activeProcessesRetry]

end BoundedWindowsProcessCapture
