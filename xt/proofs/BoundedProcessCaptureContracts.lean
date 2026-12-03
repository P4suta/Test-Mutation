import BoundedProcessCapture

open BoundedProcessCapture

example (budget : Nat) (state : Capture) (history : Reachable budget state) :
    retained state + state.remaining = budget :=
  sharedBudgetConserved budget state history

example (budget : Nat) (state : Capture) (history : Reachable budget state) :
    retained state ≤ budget :=
  retainedBytesWithinBudget budget state history

example (state : Capture) (stream : Stream) (count : Nat)
    (discarded : keepBytes count state.remaining < count) :
    (read state stream count).overflowed = true :=
  discardedReadReportsOverflow state stream count discarded

example (state : Capture) (first next : Stream) (count nextCount : Nat)
    (overflow : readOverflow count (keepBytes count state.remaining) = true) :
    retained (read (read state first count) next nextCount) = retained (read state first count) :=
  overflowStopsRetention state first next count nextCount overflow

example :
    let first := signalRequestStep .clear true
    let repeated := signalRequestStep first.1 true
    first.2 + repeated.2 = 1 :=
  stableSignalObservationDeliversOnce

example :
    let first := signalRequestStep .clear true
    let cleared := signalRequestStep first.1 false
    let rearmed := signalRequestStep cleared.1 true
    first.2 + cleared.2 + rearmed.2 = 2 :=
  clearedSignalObservationRearms

example : observerSnapshotDetached = true :=
  observerUsesDetachedSnapshot

example (pid limit : Int) :
    ownedGroup pid limit false false = none :=
  unconfirmedCaptureHasNoSignalTarget pid limit

example (pid limit : Int) (ready : Bool) :
    ownedGroup pid limit ready true = none :=
  reapedCaptureHasNoSignalTarget pid limit ready

example (pid limit : Int) (ready reaped : Bool) :
    activeCleanupGroup pid limit pid ready reaped = none :=
  observedExitHasNoCleanupTarget pid limit ready reaped

example (pid limit target : Int) (ready : Bool)
    (sent : ownedGroup pid limit ready false = some target) :
    target = -pid :=
  stopTargetsOwnedGroup pid limit target ready sent

example (pid limit target : Int)
    (sent : startupTarget pid limit true true false = some target) :
    target = -pid :=
  confirmedStartupTargetsOwnedGroup pid limit target sent

example (pid limit target : Int)
    (sent : startupTarget pid limit true false false = some target) :
    target = pid :=
  unconfirmedStartupTargetsExactSupervisor pid limit target sent

example : startupRegisteredBeforeSignals = true :=
  startupRegistersBeforeSignals

example : startupFailureReaps = true :=
  failedStartupReapsSupervisor

example : monotonicDeadline = true :=
  deadlinesUseMonotonicTime

example : boundedCleanupDrain = true :=
  cleanupDrainHasFiniteBound

example : startupHandshakeFinite = true :=
  startupHandshakeHasFiniteWait

example : reapUsesNonblockingWait = true :=
  boundedReapUsesNonblockingPolling

example : reapUsesMonotonicDeadline = true :=
  boundedReapUsesMonotonicTime

example : reapChecksDeadlineAfterInterrupt = true :=
  interruptedReapStillChecksDeadline

example : startupObservationChecksDeadline = true :=
  startupObservationUsesSharedDeadline

example : startupStopRetriesDeliveryFailure = true :=
  startupSignalFailureRemainsRetryable

example : cleanupPathSharesDeadline .startupFailure = true :=
  startupFailureUsesSharedDeadline

example : operationPhasesShareDeadline = true :=
  capturePhasesShareOperationDeadline

example :
    cleanupPathSharesDeadline .normalFinish = true ∧
      cleanupPathSharesDeadline .exceptionalFinish = true :=
  finishUsesSharedDeadline

example : cleanupPathSharesDeadline .activeExit = true :=
  activeExitUsesSharedDeadline

example (path : CleanupPath) :
    cleanupPathSharesDeadline path = true ∧
      reapUsesNonblockingWait = true ∧
      reapUsesMonotonicDeadline = true ∧
      reapChecksDeadlineAfterInterrupt = true :=
  everyCleanupPathUsesBoundedReap path

example : captureStep .starting = .supervising :=
  registeredStartupBeginsSupervision

example : captureStep .supervising = .workerStatusReady :=
  workerStatusPreservesLifetimeToken

example : captureStep .workerStatusReady = .stoppingGroup :=
  workerStatusStartsGroupStop

example : captureStep .stoppingGroup = .supervisorReaped :=
  groupStopPrecedesSupervisorReap

example : controlReaderCoversDescendantCleanup = true :=
  descendantCleanupRetainsControlReader

example : rootSignalsUseSupervisorChannel = true :=
  workerSignalsRequireSupervisorMediation

example : descendantCleanupSignalsCounted = true :=
  successfulCleanupSignalIsCounted

example : cleanupCountPreservedAfterReap = true :=
  cleanupCountSurvivesReap

example : cleanupCountPreservedAfterParse = true :=
  cleanupCountSurvivesParse

example : cleanupCountPreservedBeforeResult = true :=
  cleanupCountReachesPublicResult

example (limit : Nat) (actual : CleanupCount limit) :
    verifiedCleanupReport limit actual = .accepted (some actual.val) :=
  verifiedCleanupReportPreservesCount limit actual

example (limit : Nat) (positive : 1 ≤ limit) :
    verifiedCleanupReport limit ⟨1, positive⟩ = .accepted (some 1) :=
  oneVerifiedCleanupSignalRemainsObservable limit positive

example (limit : Nat) (actual : CleanupCount limit)
    (reported : verifiedCleanupReport limit actual = .accepted (some 0)) :
    actual.val = 0 :=
  zeroVerifiedCleanupReportMeansNoKillDelivery limit actual reported

example (actual : Nat) : encodeCleanup .unverified actual = .unknown :=
  unverifiedCleanupEncodesUnknown actual

example (limit : Nat) :
    parseCleanup limit .unverified .unknown = .accepted none :=
  unknownCleanupParsesAsUndef limit

example (limit : Nat) : unverifiedCleanupReport limit = .accepted none :=
  unverifiedCleanupReportsUnknown limit

example (limit : Nat) : parseCleanup limit .verified .unknown = .rejected :=
  verifiedCustodyRejectsUnknownRecord limit

example (limit value : Nat) :
    parseCleanup limit .unverified (.numeric value) = .rejected :=
  unverifiedCustodyRejectsNumericRecord limit value

example (limit : Nat) :
    parseCleanup limit .verified (.numeric limit) = .accepted (some limit) :=
  maximumCleanupRecordIsAccepted limit

example (limit : Nat) :
    parseCleanup limit .verified (.numeric (limit + 1)) = .rejected :=
  oversizedCleanupRecordIsRejected limit

example : cleanupRangeUsesIntMax = true :=
  cleanupRangeMatchesProductionLimit

example : publishedGuardianStep false = .running :=
  statusGuardianHoldsUntilRelease

example : releaseObservationFailureStep = .running :=
  releaseObservationFailureKeepsGuardianWaiting

example (drained : Bool) (exited : terminalExitStep drained = .released) : drained = true :=
  successfulTerminalCleanupRequiresDrain drained exited

example : terminalFailureStep = .reaping :=
  failedTerminalCleanupKeepsCustody

example : guardianRetryStep true false = .reaping :=
  cleanupFailureKeepsGuardianReaping

example (observedEchild : Nat → Bool)
    (eventual : ∃ attempt, observedEchild attempt = true) :
    ∃ attempt, guardianRetryStep false (observedEchild attempt) = .released :=
  eventualEchildReleasesGuardian observedEchild eventual

example : guardianReleaseEvidence = .observedEchild :=
  releasedGuardianHasObservedEchild

example (treeOwned released : Bool)
    (allowed : forceGroupStopAllowed treeOwned released = true) :
    treeOwned = false ∨ released = true :=
  forceGroupStopRequiresUnownedOrReleased treeOwned released allowed

example (treeOwned released reaped : Bool)
    (allowed : activeRemovalAllowed treeOwned released reaped = true) :
    reaped = true ∧ (treeOwned = false ∨ released = true) :=
  activeRemovalRequiresReapedAndReleasedCustody treeOwned released reaped allowed

example :
    let supervisor : ProcessNode := ⟨10, 10, 1⟩
    let detached : ProcessNode := ⟨12, 12, 10⟩
    groupTargeted supervisor detached = false :=
  groupOnlyStopMissesDetachedDescendant

example (supervisor descendant : ProcessNode) :
    directChild supervisor (adoptedBy supervisor descendant) = true :=
  adoptedDescendantIsDirectChild supervisor descendant

example (supervisor : ProcessNode) (processes : List ProcessNode) :
    (drainCustody supervisor processes).all (fun process => !directChild supervisor process) = true :=
  drainedCustodyHasNoDirectChild supervisor processes

example : treeStep .ownershipPending = .workerRunning :=
  ownershipConfirmationStartsWorker

example : treeStep .workerRunning = .stopRequested :=
  treeStopRequestsSupervisor

example (observedEchild : Nat → Bool)
    (eventual : ∃ attempt, observedEchild attempt = true) :
    treeStep .stopRequested = .reaping ∧
      ∃ attempt, treeReapStep (observedEchild attempt) = .descendantsDrained :=
  treeStopDrainsDescendants observedEchild eventual

example : descendantReapIterationChecksDeadline = true :=
  descendantReapIterationsStayBounded

example : descendantEintrRetryChecksDeadline = true :=
  descendantEintrRetriesStayBounded

example : descendantProcReadIterationChecksDeadline = true :=
  descendantProcReadsStayBounded

example : descendantPidValidationChecksDeadline = true :=
  descendantPidValidationStaysBounded

example : descendantSignalIterationChecksDeadline = true :=
  descendantSignalIterationsStayBounded

example : treeStep .descendantsDrained = .statusPublished :=
  descendantDrainPublishesStatus

example : treeStep .statusPublished = .supervisorReaped :=
  treeStatusPrecedesSupervisorReap

#print axioms BoundedProcessCapture.sharedBudgetConserved
#print axioms BoundedProcessCapture.retainedBytesWithinBudget
#print axioms BoundedProcessCapture.discardedReadReportsOverflow
#print axioms BoundedProcessCapture.overflowStopsRetention
#print axioms BoundedProcessCapture.stableSignalObservationDeliversOnce
#print axioms BoundedProcessCapture.clearedSignalObservationRearms
#print axioms BoundedProcessCapture.observerUsesDetachedSnapshot
#print axioms BoundedProcessCapture.unconfirmedCaptureHasNoSignalTarget
#print axioms BoundedProcessCapture.reapedCaptureHasNoSignalTarget
#print axioms BoundedProcessCapture.observedExitHasNoCleanupTarget
#print axioms BoundedProcessCapture.stopTargetsOwnedGroup
#print axioms BoundedProcessCapture.confirmedStartupTargetsOwnedGroup
#print axioms BoundedProcessCapture.unconfirmedStartupTargetsExactSupervisor
#print axioms BoundedProcessCapture.startupRegistersBeforeSignals
#print axioms BoundedProcessCapture.failedStartupReapsSupervisor
#print axioms BoundedProcessCapture.deadlinesUseMonotonicTime
#print axioms BoundedProcessCapture.cleanupDrainHasFiniteBound
#print axioms BoundedProcessCapture.startupHandshakeHasFiniteWait
#print axioms BoundedProcessCapture.boundedReapUsesNonblockingPolling
#print axioms BoundedProcessCapture.boundedReapUsesMonotonicTime
#print axioms BoundedProcessCapture.interruptedReapStillChecksDeadline
#print axioms BoundedProcessCapture.startupObservationUsesSharedDeadline
#print axioms BoundedProcessCapture.startupSignalFailureRemainsRetryable
#print axioms BoundedProcessCapture.startupFailureUsesSharedDeadline
#print axioms BoundedProcessCapture.capturePhasesShareOperationDeadline
#print axioms BoundedProcessCapture.finishUsesSharedDeadline
#print axioms BoundedProcessCapture.activeExitUsesSharedDeadline
#print axioms BoundedProcessCapture.everyCleanupPathUsesBoundedReap
#print axioms BoundedProcessCapture.registeredStartupBeginsSupervision
#print axioms BoundedProcessCapture.workerStatusPreservesLifetimeToken
#print axioms BoundedProcessCapture.workerStatusStartsGroupStop
#print axioms BoundedProcessCapture.groupStopPrecedesSupervisorReap
#print axioms BoundedProcessCapture.descendantCleanupRetainsControlReader
#print axioms BoundedProcessCapture.workerSignalsRequireSupervisorMediation
#print axioms BoundedProcessCapture.successfulCleanupSignalIsCounted
#print axioms BoundedProcessCapture.cleanupCountSurvivesReap
#print axioms BoundedProcessCapture.cleanupCountSurvivesParse
#print axioms BoundedProcessCapture.cleanupCountReachesPublicResult
#print axioms BoundedProcessCapture.verifiedCleanupReportPreservesCount
#print axioms BoundedProcessCapture.oneVerifiedCleanupSignalRemainsObservable
#print axioms BoundedProcessCapture.zeroVerifiedCleanupReportMeansNoKillDelivery
#print axioms BoundedProcessCapture.unverifiedCleanupEncodesUnknown
#print axioms BoundedProcessCapture.unknownCleanupParsesAsUndef
#print axioms BoundedProcessCapture.unverifiedCleanupReportsUnknown
#print axioms BoundedProcessCapture.verifiedCustodyRejectsUnknownRecord
#print axioms BoundedProcessCapture.unverifiedCustodyRejectsNumericRecord
#print axioms BoundedProcessCapture.maximumCleanupRecordIsAccepted
#print axioms BoundedProcessCapture.oversizedCleanupRecordIsRejected
#print axioms BoundedProcessCapture.cleanupRangeMatchesProductionLimit
#print axioms BoundedProcessCapture.statusGuardianHoldsUntilRelease
#print axioms BoundedProcessCapture.releaseObservationFailureKeepsGuardianWaiting
#print axioms BoundedProcessCapture.successfulTerminalCleanupRequiresDrain
#print axioms BoundedProcessCapture.failedTerminalCleanupKeepsCustody
#print axioms BoundedProcessCapture.cleanupFailureKeepsGuardianReaping
#print axioms BoundedProcessCapture.eventualEchildReleasesGuardian
#print axioms BoundedProcessCapture.releasedGuardianHasObservedEchild
#print axioms BoundedProcessCapture.forceGroupStopRequiresUnownedOrReleased
#print axioms BoundedProcessCapture.activeRemovalRequiresReapedAndReleasedCustody
#print axioms BoundedProcessCapture.groupOnlyStopMissesDetachedDescendant
#print axioms BoundedProcessCapture.adoptedDescendantIsDirectChild
#print axioms BoundedProcessCapture.drainedCustodyHasNoDirectChild
#print axioms BoundedProcessCapture.ownershipConfirmationStartsWorker
#print axioms BoundedProcessCapture.treeStopRequestsSupervisor
#print axioms BoundedProcessCapture.treeStopDrainsDescendants
#print axioms BoundedProcessCapture.descendantReapIterationsStayBounded
#print axioms BoundedProcessCapture.descendantEintrRetriesStayBounded
#print axioms BoundedProcessCapture.descendantProcReadsStayBounded
#print axioms BoundedProcessCapture.descendantPidValidationStaysBounded
#print axioms BoundedProcessCapture.descendantSignalIterationsStayBounded
#print axioms BoundedProcessCapture.descendantDrainPublishesStatus
#print axioms BoundedProcessCapture.treeStatusPrecedesSupervisorReap
