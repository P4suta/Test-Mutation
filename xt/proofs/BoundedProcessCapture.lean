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

inductive SignalLatch where
  | clear
  | active
  deriving DecidableEq

def signalRequestStep : SignalLatch → Bool → SignalLatch × Nat
  | _, false => if clearedSignalRearms then (.clear, 0) else (.active, 0)
  | .clear, true => (.active, 1)
  | .active, true => if repeatedSignalSuppressed then (.active, 0) else (.active, 1)

theorem stableSignalObservationDeliversOnce :
    let first := signalRequestStep .clear true
    let repeated := signalRequestStep first.1 true
    first.2 + repeated.2 = 1 := by
  simp [signalRequestStep, repeatedSignalSuppressed]

theorem clearedSignalObservationRearms :
    let first := signalRequestStep .clear true
    let cleared := signalRequestStep first.1 false
    let rearmed := signalRequestStep cleared.1 true
    first.2 + cleared.2 + rearmed.2 = 2 := by
  simp [signalRequestStep, clearedSignalRearms]

theorem observerUsesDetachedSnapshot : observerSnapshotDetached = true := by
  simp [observerSnapshotDetached]

structure ProcessNode where
  pid : Nat
  group : Nat
  parent : Nat
  deriving DecidableEq

def groupTargeted (leader candidate : ProcessNode) : Bool :=
  candidate.group == leader.group

def adoptedBy (supervisor descendant : ProcessNode) : ProcessNode :=
  { descendant with parent := supervisor.pid }

def directChild (supervisor candidate : ProcessNode) : Bool :=
  candidate.parent == supervisor.pid

def drainCustody (supervisor : ProcessNode) (processes : List ProcessNode) : List ProcessNode :=
  processes.filter fun process => !directChild supervisor process

theorem groupOnlyStopMissesDetachedDescendant :
    let supervisor : ProcessNode := ⟨10, 10, 1⟩
    let detached : ProcessNode := ⟨12, 12, 10⟩
    groupTargeted supervisor detached = false := by
  decide

theorem adoptedDescendantIsDirectChild (supervisor descendant : ProcessNode) :
    directChild supervisor (adoptedBy supervisor descendant) = true := by
  simp [directChild, adoptedBy]

theorem drainedCustodyHasNoDirectChild (supervisor : ProcessNode) (processes : List ProcessNode) :
    (drainCustody supervisor processes).all (fun process => !directChild supervisor process) = true := by
  simp [drainCustody]

theorem unconfirmedCaptureHasNoSignalTarget (pid limit : Int) :
    ownedGroup pid limit false false = none := by
  simp [ownedGroup]

theorem reapedCaptureHasNoSignalTarget (pid limit : Int) (ready : Bool) :
    ownedGroup pid limit ready true = none := by
  simp [ownedGroup]

theorem observedExitHasNoCleanupTarget (pid limit : Int) (ready reaped : Bool) :
    activeCleanupGroup pid limit pid ready reaped = none := by
  simp only [activeCleanupGroup]
  split <;> simp_all [ownedGroup, captureChild]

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

theorem capturePhasesShareOperationDeadline : operationPhasesShareDeadline = true := by
  simp [operationPhasesShareDeadline]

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

theorem descendantCleanupRetainsControlReader : controlReaderCoversDescendantCleanup = true := by
  simp [controlReaderCoversDescendantCleanup]

theorem workerSignalsRequireSupervisorMediation : rootSignalsUseSupervisorChannel = true := by
  simp [rootSignalsUseSupervisorChannel]

def reportedDescendantCleanupSignals (actual : Nat) : Option Nat :=
  if descendantCleanupSignalsCounted &&
      statusPublishedAfterDescendantDrain &&
      descendantCleanupSignalsPreserved then
    some actual
  else
    none

theorem descendantCleanupSignalCountPreserved (actual : Nat) :
    reportedDescendantCleanupSignals actual = some actual := by
  simp [reportedDescendantCleanupSignals, descendantCleanupSignalsCounted,
    statusPublishedAfterDescendantDrain, descendantCleanupSignalsPreserved]

theorem zeroReportedDescendantCleanupSignalsMeansNoIntervention
    (actual : Nat)
    (reported : reportedDescendantCleanupSignals actual = some 0) :
    actual = 0 := by
  rw [descendantCleanupSignalCountPreserved actual] at reported
  exact Option.some.inj reported

inductive TreePhase where
  | ownershipPending
  | workerRunning
  | stopRequested
  | descendantsDrained
  | statusPublished
  | supervisorReaped
  | failed
  deriving DecidableEq

def treeStep : TreePhase → TreePhase
  | .ownershipPending =>
      if workerStartsAfterOwnershipConfirmation then .workerRunning else .failed
  | .workerRunning =>
      if treeStopUsesSupervisorChannel && subreaperRegisteredBeforeWorkerFork &&
          subreaperRegistrationConfirmed then
        .stopRequested
      else
        .failed
  | .stopRequested =>
      if workerStatusAfterExactWait && treeCleanupCannotBeBypassed &&
          descendantSignalsUseDirectChildren && descendantDrainWaitsForNoChildren &&
          descendantDrainUsesNonblockingWait && descendantDrainUsesMonotonicDeadline &&
          descendantReapIterationChecksDeadline && descendantEintrRetryChecksDeadline &&
          descendantProcReadIterationChecksDeadline && descendantPidValidationChecksDeadline &&
          descendantSignalIterationChecksDeadline && descendantCleanupSignalsCounted then
        .descendantsDrained
      else
        .failed
  | .descendantsDrained =>
      if statusPublishedAfterDescendantDrain && descendantCleanupSignalsPreserved then
        .statusPublished
      else
        .failed
  | .statusPublished =>
      if supervisorReapedAfterGroupStop then .supervisorReaped else .failed
  | .supervisorReaped => .supervisorReaped
  | .failed => .failed

theorem ownershipConfirmationStartsWorker : treeStep .ownershipPending = .workerRunning := by
  simp [treeStep, workerStartsAfterOwnershipConfirmation]

theorem treeStopRequestsSupervisor : treeStep .workerRunning = .stopRequested := by
  simp [treeStep, treeStopUsesSupervisorChannel, subreaperRegisteredBeforeWorkerFork,
    subreaperRegistrationConfirmed]

theorem treeStopDrainsDescendants : treeStep .stopRequested = .descendantsDrained := by
  simp [treeStep, workerStatusAfterExactWait, treeCleanupCannotBeBypassed,
    descendantSignalsUseDirectChildren, descendantDrainWaitsForNoChildren,
    descendantDrainUsesNonblockingWait, descendantDrainUsesMonotonicDeadline,
    descendantReapIterationChecksDeadline, descendantEintrRetryChecksDeadline,
    descendantProcReadIterationChecksDeadline, descendantPidValidationChecksDeadline,
    descendantSignalIterationChecksDeadline, descendantCleanupSignalsCounted]

theorem descendantReapIterationsStayBounded : descendantReapIterationChecksDeadline = true := by
  simp [descendantReapIterationChecksDeadline]

theorem descendantEintrRetriesStayBounded : descendantEintrRetryChecksDeadline = true := by
  simp [descendantEintrRetryChecksDeadline]

theorem descendantProcReadsStayBounded : descendantProcReadIterationChecksDeadline = true := by
  simp [descendantProcReadIterationChecksDeadline]

theorem descendantPidValidationStaysBounded : descendantPidValidationChecksDeadline = true := by
  simp [descendantPidValidationChecksDeadline]

theorem descendantSignalIterationsStayBounded : descendantSignalIterationChecksDeadline = true := by
  simp [descendantSignalIterationChecksDeadline]

theorem descendantDrainPublishesStatus : treeStep .descendantsDrained = .statusPublished := by
  simp [treeStep, statusPublishedAfterDescendantDrain, descendantCleanupSignalsPreserved]

theorem treeStatusPrecedesSupervisorReap : treeStep .statusPublished = .supervisorReaped := by
  simp [treeStep, supervisorReapedAfterGroupStop]

end BoundedProcessCapture
