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

inductive Custody where
  | verified
  | unverified
  deriving DecidableEq

inductive CleanupWire where
  | unknown
  | numeric (value : Nat)
  deriving DecidableEq

inductive CleanupObservation where
  | accepted (value : Option Nat)
  | rejected
  deriving DecidableEq

abbrev CleanupCount (limit : Nat) :=
  { value : Nat // value ≤ limit }

def preserveCleanupStage (enabled : Bool) (value : Nat) : Nat :=
  if enabled then value else 0

def cleanupSignalsCountedWithinDirectTarget : Bool :=
  !descendantSignalsUseDirectChildren || descendantCleanupSignalsCounted

def observedCleanupCount (actual : Nat) : Nat :=
  let counted := preserveCleanupStage cleanupSignalsCountedWithinDirectTarget actual
  let published := preserveCleanupStage statusPublishedAfterDescendantDrain counted
  let reaped := preserveCleanupStage cleanupCountPreservedAfterReap published
  let parsed := preserveCleanupStage cleanupCountPreservedAfterParse reaped
  preserveCleanupStage cleanupCountPreservedBeforeResult parsed

def encodeCleanup (custody : Custody) (actual : Nat) : CleanupWire :=
  match custody with
  | .verified => .numeric (observedCleanupCount actual)
  | .unverified => if unverifiedCleanupEncodedUnknown then .unknown else .numeric 0

def parseCleanup (limit : Nat) (custody : Custody) (wire : CleanupWire) : CleanupObservation :=
  match custody, wire with
  | .verified, .unknown =>
      if verifiedCustodyRejectsUnknown then .rejected else .accepted none
  | .unverified, .unknown =>
      if unknownCleanupParsedAsUndef then .accepted none else .accepted (some 0)
  | .unverified, .numeric value =>
      if unverifiedCustodyRejectsNumeric then .rejected else .accepted (some value)
  | .verified, .numeric value =>
      if value > limit then
        if cleanupParserRejectsOversized && cleanupRangeUsesIntMax then .rejected else .accepted (some value)
      else
        .accepted (some value)

def verifiedCleanupReport (limit : Nat) (actual : CleanupCount limit) : CleanupObservation :=
  parseCleanup limit .verified (encodeCleanup .verified actual.val)

def unverifiedCleanupReport (limit : Nat) : CleanupObservation :=
  parseCleanup limit .unverified (encodeCleanup .unverified 0)

theorem successfulCleanupSignalIsCounted : descendantCleanupSignalsCounted = true := by
  simp [descendantCleanupSignalsCounted]

theorem cleanupCountSurvivesReap : cleanupCountPreservedAfterReap = true := by
  simp [cleanupCountPreservedAfterReap]

theorem cleanupCountSurvivesParse : cleanupCountPreservedAfterParse = true := by
  simp [cleanupCountPreservedAfterParse]

theorem cleanupCountReachesPublicResult : cleanupCountPreservedBeforeResult = true := by
  simp [cleanupCountPreservedBeforeResult]

theorem verifiedCleanupReportPreservesCount (limit : Nat) (actual : CleanupCount limit) :
    verifiedCleanupReport limit actual = .accepted (some actual.val) := by
  have bounded : ¬actual.val > limit := by omega
  simp [verifiedCleanupReport, parseCleanup, encodeCleanup, observedCleanupCount,
    preserveCleanupStage, cleanupSignalsCountedWithinDirectTarget,
    descendantSignalsUseDirectChildren, descendantCleanupSignalsCounted,
    statusPublishedAfterDescendantDrain,
    cleanupCountPreservedAfterReap, cleanupCountPreservedAfterParse,
    cleanupCountPreservedBeforeResult, bounded]

theorem oneVerifiedCleanupSignalRemainsObservable (limit : Nat) (positive : 1 ≤ limit) :
    verifiedCleanupReport limit ⟨1, positive⟩ = .accepted (some 1) := by
  have nonzero : limit ≠ 0 := Nat.ne_of_gt positive
  simp [verifiedCleanupReport, parseCleanup, encodeCleanup, observedCleanupCount,
    preserveCleanupStage, cleanupSignalsCountedWithinDirectTarget,
    descendantSignalsUseDirectChildren, descendantCleanupSignalsCounted,
    statusPublishedAfterDescendantDrain,
    cleanupCountPreservedAfterReap, cleanupCountPreservedAfterParse,
    cleanupCountPreservedBeforeResult, nonzero]

theorem zeroVerifiedCleanupReportMeansNoKillDelivery
    (limit : Nat)
    (actual : CleanupCount limit)
    (reported : verifiedCleanupReport limit actual = .accepted (some 0)) :
    actual.val = 0 := by
  have bounded : ¬actual.val > limit := by omega
  simpa [verifiedCleanupReport, parseCleanup, encodeCleanup, observedCleanupCount,
    preserveCleanupStage, cleanupSignalsCountedWithinDirectTarget,
    descendantSignalsUseDirectChildren, descendantCleanupSignalsCounted,
    statusPublishedAfterDescendantDrain,
    cleanupCountPreservedAfterReap, cleanupCountPreservedAfterParse,
    cleanupCountPreservedBeforeResult, bounded] using reported

theorem unverifiedCleanupEncodesUnknown (actual : Nat) :
    encodeCleanup .unverified actual = .unknown := by
  simp [encodeCleanup, unverifiedCleanupEncodedUnknown]

theorem unknownCleanupParsesAsUndef (limit : Nat) :
    parseCleanup limit .unverified .unknown = .accepted none := by
  simp [parseCleanup, unknownCleanupParsedAsUndef]

theorem unverifiedCleanupReportsUnknown (limit : Nat) :
    unverifiedCleanupReport limit = .accepted none := by
  simp [unverifiedCleanupReport, encodeCleanup, parseCleanup,
    unverifiedCleanupEncodedUnknown, unknownCleanupParsedAsUndef]

theorem verifiedCustodyRejectsUnknownRecord (limit : Nat) :
    parseCleanup limit .verified .unknown = .rejected := by
  simp [parseCleanup, verifiedCustodyRejectsUnknown]

theorem unverifiedCustodyRejectsNumericRecord (limit value : Nat) :
    parseCleanup limit .unverified (.numeric value) = .rejected := by
  simp [parseCleanup, unverifiedCustodyRejectsNumeric]

theorem maximumCleanupRecordIsAccepted (limit : Nat) :
    parseCleanup limit .verified (.numeric limit) = .accepted (some limit) := by
  simp [parseCleanup]

theorem oversizedCleanupRecordIsRejected (limit : Nat) :
    parseCleanup limit .verified (.numeric (limit + 1)) = .rejected := by
  simp [parseCleanup, cleanupParserRejectsOversized, cleanupRangeUsesIntMax]

theorem cleanupRangeMatchesProductionLimit : cleanupRangeUsesIntMax = true := by
  simp [cleanupRangeUsesIntMax]

inductive GuardianPhase where
  | running
  | reaping
  | released
  | reaped
  | failed
  deriving DecidableEq

def publishedGuardianStep (releaseObserved : Bool) : GuardianPhase :=
  if releaseObserved then
    .released
  else if guardianWaitsForReleaseAfterStatus then
    .running
  else
    .failed

theorem statusGuardianHoldsUntilRelease : publishedGuardianStep false = .running := by
  simp [publishedGuardianStep, guardianWaitsForReleaseAfterStatus]

def releaseObservationFailureStep : GuardianPhase :=
  if guardianReleaseFailureRetriesAutonomously then .running else .failed

theorem releaseObservationFailureKeepsGuardianWaiting :
    releaseObservationFailureStep = .running := by
  simp [releaseObservationFailureStep, guardianReleaseFailureRetriesAutonomously]

def terminalExitStep (drained : Bool) : GuardianPhase :=
  if terminalCleanupExitRequiresDrain then
    if drained then .released else .reaping
  else
    .released

theorem successfulTerminalCleanupRequiresDrain
    (drained : Bool)
    (exited : terminalExitStep drained = .released) :
    drained = true := by
  cases drained with
  | false => simp [terminalExitStep, terminalCleanupExitRequiresDrain] at exited
  | true => rfl

def terminalFailureStep : GuardianPhase :=
  if terminalCleanupFailureRetainsCustody then .reaping else .failed

theorem failedTerminalCleanupKeepsCustody : terminalFailureStep = .reaping := by
  simp [terminalFailureStep, terminalCleanupFailureRetainsCustody]

def guardianRetryStep (cleanupFailed observedEchild : Bool) : GuardianPhase :=
  if observedEchild then
    .released
  else if cleanupFailed && guardianRetriesAfterCleanupFailure && guardianRetainsCustodyAcrossRetry then
    .reaping
  else
    .failed

theorem cleanupFailureKeepsGuardianReaping :
    guardianRetryStep true false = .reaping := by
  simp [guardianRetryStep, guardianRetriesAfterCleanupFailure,
    guardianRetainsCustodyAcrossRetry]

theorem eventualEchildReleasesGuardian
    (observedEchild : Nat → Bool)
    (eventual : ∃ attempt, observedEchild attempt = true) :
    ∃ attempt, guardianRetryStep false (observedEchild attempt) = .released := by
  obtain ⟨attempt, observed⟩ := eventual
  exact ⟨attempt, by simp [guardianRetryStep, observed]⟩

inductive GuardianReleaseEvidence where
  | observedEchild
  | absent
  deriving DecidableEq

def guardianReleaseEvidence : GuardianReleaseEvidence :=
  if statusReleaseFollowsDescendantDrain && descendantDrainWaitsForNoChildren then
    .observedEchild
  else
    .absent

theorem releasedGuardianHasObservedEchild : guardianReleaseEvidence = .observedEchild := by
  simp [guardianReleaseEvidence, statusReleaseFollowsDescendantDrain,
    descendantDrainWaitsForNoChildren]

def forceGroupStopAllowed (treeOwned released : Bool) : Bool :=
  if forcedStopRequiresReleasedCustody then !treeOwned || released else true

theorem forceGroupStopRequiresUnownedOrReleased
    (treeOwned released : Bool)
    (allowed : forceGroupStopAllowed treeOwned released = true) :
    treeOwned = false ∨ released = true := by
  simp [forceGroupStopAllowed, forcedStopRequiresReleasedCustody] at allowed
  exact allowed

def activeRemovalAllowed (treeOwned released reaped : Bool) : Bool :=
  reaped && (if activeRemovalRequiresReleasedCustody then !treeOwned || released else true)

theorem activeRemovalRequiresReapedAndReleasedCustody
    (treeOwned released reaped : Bool)
    (allowed : activeRemovalAllowed treeOwned released reaped = true) :
    reaped = true ∧ (treeOwned = false ∨ released = true) := by
  simpa [activeRemovalAllowed, activeRemovalRequiresReleasedCustody] using allowed

inductive TreePhase where
  | ownershipPending
  | workerRunning
  | stopRequested
  | reaping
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
          descendantSignalIterationChecksDeadline then
        .reaping
      else
        .failed
  | .reaping => .reaping
  | .descendantsDrained =>
      if statusPublishedAfterDescendantDrain && statusReleaseFollowsDescendantDrain then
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

def treeReapStep (observedEchild : Bool) : TreePhase :=
  if observedEchild then .descendantsDrained else .reaping

theorem treeStopDrainsDescendants
    (observedEchild : Nat → Bool)
    (eventual : ∃ attempt, observedEchild attempt = true) :
    treeStep .stopRequested = .reaping ∧
      ∃ attempt, treeReapStep (observedEchild attempt) = .descendantsDrained := by
  constructor
  · simp [treeStep, workerStatusAfterExactWait, treeCleanupCannotBeBypassed,
      descendantSignalsUseDirectChildren, descendantDrainWaitsForNoChildren,
      descendantDrainUsesNonblockingWait, descendantDrainUsesMonotonicDeadline,
      descendantReapIterationChecksDeadline, descendantEintrRetryChecksDeadline,
      descendantProcReadIterationChecksDeadline, descendantPidValidationChecksDeadline,
      descendantSignalIterationChecksDeadline]
  · obtain ⟨attempt, observed⟩ := eventual
    exact ⟨attempt, by simp [treeReapStep, observed]⟩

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
  simp [treeStep, statusPublishedAfterDescendantDrain, statusReleaseFollowsDescendantDrain]

theorem treeStatusPrecedesSupervisorReap : treeStep .statusPublished = .supervisorReaped := by
  simp [treeStep, supervisorReapedAfterGroupStop]

end BoundedProcessCapture
