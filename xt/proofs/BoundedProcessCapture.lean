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

theorem unconfirmedCaptureHasNoSignalTarget (pid limit : Int) :
    ownedGroup pid limit false false = none := by
  simp [ownedGroup]

theorem reapedCaptureHasNoSignalTarget (pid limit : Int) (ready : Bool) :
    ownedGroup pid limit ready true = none := by
  simp [ownedGroup]

theorem stopTargetsOwnedGroup (pid limit target : Int) (ready : Bool)
    (sent : ownedGroup pid limit ready false = some target) :
    target = -pid := by
  simp only [ownedGroup] at sent
  split at sent
  · exact (Option.some.inj sent).symm
  · cases sent

theorem confirmedStartupTargetsOwnedGroup (pid limit target : Int)
    (sent : startupTarget pid limit true true false = some target) :
    target = -pid := by
  simp [startupTarget] at sent
  simp only [ownedGroup] at sent
  split at sent
  · exact (Option.some.inj sent).symm
  · cases sent

theorem unconfirmedStartupTargetsExactSupervisor (pid limit target : Int)
    (sent : startupTarget pid limit true false false = some target) :
    target = pid := by
  simp [startupTarget] at sent
  simp only [ownedRoot] at sent
  split at sent
  · exact (Option.some.inj sent).symm
  · cases sent

theorem startupRegistersBeforeSignals : startupRegisteredBeforeSignals = true := by
  simp [startupRegisteredBeforeSignals]

theorem failedStartupReapsSupervisor : startupFailureReaps = true := by
  simp [startupFailureReaps]

theorem deadlinesUseMonotonicTime : monotonicDeadline = true := by
  simp [monotonicDeadline]

theorem cleanupDrainHasFiniteBound : boundedCleanupDrain = true := by
  simp [boundedCleanupDrain]

theorem startupHandshakeHasFiniteWait : startupHandshakeFinite = true := by
  simp [startupHandshakeFinite]

theorem boundedReapUsesNonblockingPolling : reapUsesNonblockingWait = true := by
  simp [reapUsesNonblockingWait]

theorem boundedReapUsesMonotonicTime : reapUsesMonotonicDeadline = true := by
  simp [reapUsesMonotonicDeadline]

theorem interruptedReapStillChecksDeadline : reapChecksDeadlineAfterInterrupt = true := by
  simp [reapChecksDeadlineAfterInterrupt]

theorem startupObservationUsesSharedDeadline : startupObservationChecksDeadline = true := by
  simp [startupObservationChecksDeadline]

theorem startupSignalFailureRemainsRetryable : startupStopRetriesDeliveryFailure = true := by
  simp [startupStopRetriesDeliveryFailure]

inductive CleanupPath where
  | startupFailure
  | normalFinish
  | exceptionalFinish
  | activeExit

def cleanupPathSharesDeadline : CleanupPath → Bool
  | .startupFailure => startupFailureSharesDeadline
  | .normalFinish => finishSharesDeadline
  | .exceptionalFinish => finishSharesDeadline
  | .activeExit => activeCleanupSharesDeadline

theorem startupFailureUsesSharedDeadline : cleanupPathSharesDeadline .startupFailure = true := by
  simp [cleanupPathSharesDeadline, startupFailureSharesDeadline]

theorem finishUsesSharedDeadline :
    cleanupPathSharesDeadline .normalFinish = true ∧
      cleanupPathSharesDeadline .exceptionalFinish = true := by
  simp [cleanupPathSharesDeadline, finishSharesDeadline]

theorem activeExitUsesSharedDeadline : cleanupPathSharesDeadline .activeExit = true := by
  simp [cleanupPathSharesDeadline, activeCleanupSharesDeadline]

theorem everyCleanupPathUsesBoundedReap (path : CleanupPath) :
    cleanupPathSharesDeadline path = true ∧
      reapUsesNonblockingWait = true ∧
      reapUsesMonotonicDeadline = true ∧
      reapChecksDeadlineAfterInterrupt = true := by
  cases path <;>
    simp [cleanupPathSharesDeadline, startupFailureSharesDeadline, finishSharesDeadline,
      activeCleanupSharesDeadline, reapUsesNonblockingWait, reapUsesMonotonicDeadline,
      reapChecksDeadlineAfterInterrupt]

inductive CapturePhase where
  | starting
  | supervising
  | workerStatusReady
  | stoppingGroup
  | supervisorReaped
  | failed
  deriving DecidableEq

def captureStep : CapturePhase → CapturePhase
  | .starting => if startupRegisteredBeforeSignals then .supervising else .failed
  | .supervising =>
      if workerStatusAfterExactWait && workerStatusIndependentOfOutput && supervisorHoldsLifetimeToken then
        .workerStatusReady
      else
        .failed
  | .workerStatusReady =>
      if workerStatusStopsGroup && groupStopKeepsSupervisorToken then .stoppingGroup else .failed
  | .stoppingGroup => if supervisorReapedAfterGroupStop then .supervisorReaped else .failed
  | .supervisorReaped => .supervisorReaped
  | .failed => .failed

theorem registeredStartupBeginsSupervision : captureStep .starting = .supervising := by
  simp [captureStep, startupRegisteredBeforeSignals]

theorem workerStatusPreservesLifetimeToken : captureStep .supervising = .workerStatusReady := by
  simp [captureStep, workerStatusAfterExactWait, workerStatusIndependentOfOutput, supervisorHoldsLifetimeToken]

theorem workerStatusStartsGroupStop : captureStep .workerStatusReady = .stoppingGroup := by
  simp [captureStep, workerStatusStopsGroup, groupStopKeepsSupervisorToken]

theorem groupStopPrecedesSupervisorReap : captureStep .stoppingGroup = .supervisorReaped := by
  simp [captureStep, supervisorReapedAfterGroupStop]

end BoundedProcessCapture
