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

inductive CaptureCleanupPhase where
  | running
  | jobEnded
  | drainingStreams
  | complete
  | failed
  deriving DecidableEq

def captureCleanupStep : CaptureCleanupPhase → CaptureCleanupPhase
  | .running => .jobEnded
  | .jobEnded => if boundedStreamCleanup then .drainingStreams else .failed
  | .drainingStreams => .complete
  | .complete => .complete
  | .failed => .failed

theorem jobEndBoundsStreamDrain : captureCleanupStep .jobEnded = .drainingStreams := by
  simp [captureCleanupStep, boundedStreamCleanup]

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

theorem sourceOwnedTranslationUnitIsBound : sourceOwnedTranslationUnitBound = true := by
  simp [sourceOwnedTranslationUnitBound]

theorem criticalNativeSourceIsBound : criticalNativeSourceBound = true := by
  simp [criticalNativeSourceBound]

theorem criticalXsSourceIsBound : criticalXsSourceBound = true := by
  simp [criticalXsSourceBound]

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

inductive NativeReleasePhase where
  | stoppingJob
  | unregisteringCallback
  | drainingStreams
  | released
  | retained
  deriving DecidableEq

def nativeReleaseStep (phase : NativeReleasePhase) (quiesced : Bool) : NativeReleasePhase :=
  match phase with
  | .stoppingJob => if releaseSharesDeadline then .unregisteringCallback else .retained
  | .unregisteringCallback =>
      if releaseUnregisterUsesCompletionEvent && releaseCallbackWaitIsBounded then
        if quiesced then .drainingStreams else .retained
      else
        .retained
  | .drainingStreams =>
      if releaseStreamsWaitIsBounded && releaseObservationIsNonblocking then
        if quiesced then .released else .retained
      else
        .retained
  | .released => .released
  | .retained => .retained

theorem nativeReleaseWaitsAreBounded :
    releaseUnregisterUsesCompletionEvent = true ∧
      releaseCallbackWaitIsBounded = true ∧
      releaseObservationIsNonblocking = true ∧
      releaseStreamsWaitIsBounded = true ∧
      releaseSharesDeadline = true := by
  simp [releaseUnregisterUsesCompletionEvent, releaseCallbackWaitIsBounded,
    releaseObservationIsNonblocking, releaseStreamsWaitIsBounded, releaseSharesDeadline]

theorem jobStopAdvancesNativeRelease : nativeReleaseStep .stoppingJob true = .unregisteringCallback := by
  simp [nativeReleaseStep, releaseSharesDeadline]

theorem callbackCompletionAdvancesRelease :
    nativeReleaseStep .unregisteringCallback true = .drainingStreams := by
  simp [nativeReleaseStep, releaseUnregisterUsesCompletionEvent, releaseCallbackWaitIsBounded]

theorem streamCompletionAdvancesRelease : nativeReleaseStep .drainingStreams true = .released := by
  simp [nativeReleaseStep, releaseStreamsWaitIsBounded, releaseObservationIsNonblocking]

theorem failedCallbackQuiescenceRetainsStorage :
    nativeReleaseStep .unregisteringCallback false = .retained ∧
      quiesceFailureRetainsStorage = true := by
  simp [nativeReleaseStep, releaseUnregisterUsesCompletionEvent, releaseCallbackWaitIsBounded,
    quiesceFailureRetainsStorage]

theorem failedStreamQuiescenceRetainsStorage :
    nativeReleaseStep .drainingStreams false = .retained ∧
      quiesceFailureRetainsStorage = true := by
  simp [nativeReleaseStep, releaseStreamsWaitIsBounded, releaseObservationIsNonblocking,
    quiesceFailureRetainsStorage]

inductive ProcessOwner where
  | perl
  | deferred
  | released
  | orphaned
  deriving DecidableEq

structure ProcessReleaseState where
  phase : NativeReleasePhase
  owner : ProcessOwner
  primaryPreserved : Bool
  deriving DecidableEq

def incompleteUnregisterPhase : NativeReleasePhase :=
  nativeReleaseStep .unregisteringCallback false

def successfulNativeReleaseState : ProcessReleaseState :=
  ⟨.released, .perl, true⟩

def incompleteNativeReleaseState : ProcessReleaseState :=
  ⟨.retained, .perl, true⟩

def orphanProcess (state : ProcessReleaseState) : ProcessReleaseState :=
  { state with owner := .orphaned }

def nativeReleaseReport (state : ProcessReleaseState) : ProcessReleaseState :=
  if nativeReleaseReportsOwnership then
    match state.phase with
    | .released => { state with owner := .released }
    | .retained => state
    | _ => orphanProcess state
  else
    orphanProcess state

def explicitReleaseTransition (state : ProcessReleaseState) : ProcessReleaseState :=
  if explicitReleaseKeepsPointerUntilReleased then
    nativeReleaseReport state
  else
    orphanProcess state

def cleanupWarningTransition (state : ProcessReleaseState) : ProcessReleaseState :=
  if cleanupWarningPreservesException then
    state
  else
    { state with primaryPreserved := false }

def captureSuccessTransition (state : ProcessReleaseState) : ProcessReleaseState :=
  if captureSuccessReleasesOwner then
    explicitReleaseTransition state
  else
    orphanProcess state

def captureFailureTransition (state : ProcessReleaseState) : ProcessReleaseState :=
  let failed := { state with primaryPreserved := captureFailurePreservesPrimary }
  let released :=
    if captureFailureReleasesOwner then
      explicitReleaseTransition failed
    else
      orphanProcess failed
  cleanupWarningTransition released

def destructorReleaseTransition (state : ProcessReleaseState) : ProcessReleaseState :=
  let reported := nativeReleaseReport state
  match reported.owner with
  | .perl =>
      if destructorDefersIncompleteRelease then
        { reported with owner := .deferred }
      else
        orphanProcess reported
  | _ => reported

def deferredRetryTransition
    (state : ProcessReleaseState) (completed : Bool) : ProcessReleaseState :=
  match state.owner with
  | .deferred =>
      if completed then
        nativeReleaseReport { state with phase := .released }
      else if deferredRetryKeepsIncompleteOwner && deferredOwnerIsUnique then
        { state with phase := .retained }
      else
        orphanProcess state
  | _ => orphanProcess state

def deferredRetryBatchCount (pending limit : Nat) : Nat :=
  if deferredRetryBatchIsBounded then min pending limit else pending

def nativeOwnerCount : ProcessOwner → Nat
  | .perl => 1
  | .deferred => 1
  | .released => 0
  | .orphaned => 0

inductive LifecycleBoundary where
  | newPort
  | launch
  | portDestroy

def lifecycleRetriesDeferredCleanup : LifecycleBoundary → Bool
  | .newPort => newPortRetriesDeferredCleanup
  | .launch => launchRetriesDeferredCleanup
  | .portDestroy => portDestroyRetriesDeferredCleanup

theorem captureSuccessReleasesNativeOwner :
    captureSuccessTransition successfulNativeReleaseState =
      { phase := .released, owner := .released, primaryPreserved := true } := by
  simp [captureSuccessTransition, successfulNativeReleaseState,
    explicitReleaseTransition, nativeReleaseReport,
    captureSuccessReleasesOwner, explicitReleaseKeepsPointerUntilReleased,
    nativeReleaseReportsOwnership]

theorem captureFailureReleasesNativeOwner :
    captureFailureTransition successfulNativeReleaseState =
      { phase := .released, owner := .released, primaryPreserved := true } := by
  decide

theorem captureFailurePreservesPrimaryError :
    (captureFailureTransition incompleteNativeReleaseState).primaryPreserved = true := by
  decide

theorem incompleteUnregisterRetainsEvent :
    incompleteUnregisterPhase = .retained ∧
      unregisterEventSurvivesIncompleteWait = true := by
  simp [incompleteUnregisterPhase, nativeReleaseStep, unregisterEventSurvivesIncompleteWait]

theorem successfulNativeReleaseReportsCompletion :
    nativeReleaseReport successfulNativeReleaseState =
      { phase := .released, owner := .released, primaryPreserved := true } := by
  simp [nativeReleaseReport, successfulNativeReleaseState, nativeReleaseReportsOwnership]

theorem explicitReleaseRetainsPointerOnFailure :
    explicitReleaseTransition incompleteNativeReleaseState = incompleteNativeReleaseState := by
  simp [explicitReleaseTransition, incompleteNativeReleaseState, nativeReleaseReport,
    explicitReleaseKeepsPointerUntilReleased, nativeReleaseReportsOwnership]

theorem destructorTransfersIncompleteOwner :
    destructorReleaseTransition incompleteNativeReleaseState =
      { phase := .retained, owner := .deferred, primaryPreserved := true } := by
  simp [destructorReleaseTransition, incompleteNativeReleaseState,
    nativeReleaseReport, destructorDefersIncompleteRelease, nativeReleaseReportsOwnership]

theorem incompleteDeferredRetryRetainsOwner :
    deferredRetryTransition
        (destructorReleaseTransition incompleteNativeReleaseState) false =
      destructorReleaseTransition incompleteNativeReleaseState := by
  decide

theorem completedDeferredRetryReleasesOwner :
    deferredRetryTransition
        (destructorReleaseTransition incompleteNativeReleaseState) true =
      { phase := .released, owner := .released, primaryPreserved := true } := by
  simp [deferredRetryTransition, destructorReleaseTransition, incompleteNativeReleaseState,
    nativeReleaseReport, destructorDefersIncompleteRelease, nativeReleaseReportsOwnership]

theorem deferredRetryLimitPlusOneLeavesOne :
    Nat.succ deferredRetryBatchLimit -
        deferredRetryBatchCount (Nat.succ deferredRetryBatchLimit) deferredRetryBatchLimit = 1 := by
  decide

theorem deferredRetryLimitIsPositive :
    0 < deferredRetryBatchLimit ∧ deferredRetryBatchLimitPositive = true := by
  decide

theorem lifecycleBoundariesRetryDeferredCleanup (boundary : LifecycleBoundary) :
    lifecycleRetriesDeferredCleanup boundary = true ∧
      deferredRetryRunsAtLifecycleBoundaries = true := by
  cases boundary <;>
    simp [lifecycleRetriesDeferredCleanup, newPortRetriesDeferredCleanup,
      launchRetriesDeferredCleanup, portDestroyRetriesDeferredCleanup,
      deferredRetryRunsAtLifecycleBoundaries]

theorem deferredCleanupPreservesExclusiveOwnership :
    nativeOwnerCount
          (destructorReleaseTransition incompleteNativeReleaseState).owner = 1 ∧
      (destructorReleaseTransition incompleteNativeReleaseState).owner = .deferred ∧
      deferredOwnerIsUnique = true := by
  simp [nativeOwnerCount, destructorReleaseTransition, incompleteNativeReleaseState,
    nativeReleaseReport, destructorDefersIncompleteRelease, deferredOwnerIsUnique,
    nativeReleaseReportsOwnership]

theorem cleanupWarningPreservesPrimaryException :
    (cleanupWarningTransition
          (captureFailureTransition incompleteNativeReleaseState)).primaryPreserved = true ∧
      cleanupWarningPreservesException = true := by
  decide

theorem processKeepsPortRetryBoundary :
    processRetainsPortCleanupBoundary = true ∧
      destructorDefersIncompleteRelease = true ∧
      portDestroyRetriesDeferredCleanup = true := by
  simp [processRetainsPortCleanupBoundary, destructorDefersIncompleteRelease,
    portDestroyRetriesDeferredCleanup]

inductive MarkerRemoval where
  | succeeded
  | failed
  deriving DecidableEq

structure ObservationLeaseState where
  owners : Nat
  markerPresent : Bool
  deriving DecidableEq

def markerInvariant (state : ObservationLeaseState) : Prop :=
  state.markerPresent = decide (0 < state.owners)

def acquireObservationLease (state : ObservationLeaseState) : ObservationLeaseState :=
  ⟨state.owners + 1, true⟩

def releaseObservationLease
    (state : ObservationLeaseState) (removal : MarkerRemoval) : ObservationLeaseState :=
  if state.owners = 0 then
    state
  else if state.owners = 1 then
    match removal with
    | .succeeded => ⟨0, false⟩
    | .failed => state
  else
    ⟨state.owners - 1, true⟩

def uncheckedReleaseObservationLease
    (state : ObservationLeaseState) (removal : MarkerRemoval) : ObservationLeaseState :=
  if state.owners = 0 then
    state
  else if state.owners = 1 then
    match removal with
    | .succeeded => ⟨0, false⟩
    | .failed => ⟨0, true⟩
  else
    ⟨state.owners - 1, true⟩

theorem acquirePreservesMarkerInvariant (state : ObservationLeaseState) :
    markerInvariant (acquireObservationLease state) := by
  simp [markerInvariant, acquireObservationLease]

theorem releasePreservesMarkerInvariant
    (state : ObservationLeaseState) (removal : MarkerRemoval) (valid : markerInvariant state) :
    markerInvariant (releaseObservationLease state removal) := by
  by_cases empty : state.owners = 0
  · have marker : state.markerPresent = false := by
      simpa [markerInvariant, empty] using valid
    simp [releaseObservationLease, markerInvariant, empty, marker]
  by_cases last : state.owners = 1
  · have marker : state.markerPresent = true := by
      simpa [markerInvariant, last] using valid
    cases removal <;> simp [releaseObservationLease, markerInvariant, last, marker]
  · have remaining : 0 < state.owners - 1 := by omega
    simp [releaseObservationLease, markerInvariant, empty, last, remaining]

theorem failedCheckedReleasePreservesLease :
    releaseObservationLease ⟨1, true⟩ .failed = ⟨1, true⟩ := by
  simp [releaseObservationLease]

theorem retryAfterRemovalFailureReleasesLease :
    releaseObservationLease (releaseObservationLease ⟨1, true⟩ .failed) .succeeded = ⟨0, false⟩ := by
  simp [releaseObservationLease]

theorem sharedCandidateSurvivesOneRelease (additionalOwners : Nat) :
    releaseObservationLease ⟨additionalOwners + 2, true⟩ .succeeded =
      ⟨additionalOwners + 1, true⟩ := by
  simp [releaseObservationLease] <;> omega

theorem lastOwnerRemovesCandidate :
    releaseObservationLease ⟨1, true⟩ .succeeded = ⟨0, false⟩ := by
  simp [releaseObservationLease]

structure DirectoryIdentity where
  volume : Nat
  file : Nat
  deriving DecidableEq

structure ObservationCandidate where
  handleNumber : Nat
  identity : DirectoryIdentity
  deriving DecidableEq

def identityMarkerAuthorizes
    (published : Option ObservationCandidate) (candidate : ObservationCandidate) : Bool :=
  decide (published = some candidate)

def numberOnlyMarkerAuthorizes
    (published : Option Nat) (candidate : ObservationCandidate) : Bool :=
  decide (published = some candidate.handleNumber)

def removeIdentityMarker (_published : Option ObservationCandidate) : Option ObservationCandidate :=
  none

def uncheckedIdentityMarker
    (published : Option ObservationCandidate) (removal : MarkerRemoval) : Option ObservationCandidate :=
  match removal with
  | .succeeded => none
  | .failed => published

theorem uncheckedFailureDiscardsGhostOwner (candidate : ObservationCandidate) :
    uncheckedReleaseObservationLease ⟨1, true⟩ .failed = ⟨0, true⟩ ∧
      uncheckedIdentityMarker (some candidate) .failed = some candidate := by
  simp [uncheckedReleaseObservationLease, uncheckedIdentityMarker]

theorem reacquireAfterUncheckedFailureRemovesMarker (candidate : ObservationCandidate) :
    releaseObservationLease
          (acquireObservationLease (uncheckedReleaseObservationLease ⟨1, true⟩ .failed)) .succeeded =
        ⟨0, false⟩ ∧
      removeIdentityMarker (uncheckedIdentityMarker (some candidate) .failed) = none := by
  simp [uncheckedReleaseObservationLease, acquireObservationLease, releaseObservationLease,
    removeIdentityMarker]

theorem releasedCandidateCannotAuthorizeReuse (completed reused : ObservationCandidate) :
    identityMarkerAuthorizes (removeIdentityMarker (some completed)) reused = false := by
  simp [identityMarkerAuthorizes, removeIdentityMarker]

theorem identityBoundMarkerRejectsStaleCandidate :
    identityMarkerAuthorizes
      (some ⟨7, ⟨1, 1⟩⟩) ⟨7, ⟨1, 2⟩⟩ = false := by
  decide

theorem numberOnlyMarkerAuthorizesStaleCandidate :
    let completed : ObservationCandidate := ⟨7, ⟨1, 1⟩⟩
    let reused : ObservationCandidate := ⟨7, ⟨1, 2⟩⟩
    completed.identity ≠ reused.identity ∧
      numberOnlyMarkerAuthorizes (some completed.handleNumber) reused = true := by
  decide

theorem markerReferenceCountIsSourceBound : markerReferenceCounted = true := by
  simp [markerReferenceCounted]

theorem lastOwnerRemovalIsSourceBound : lastOwnerRemovesMarker = true := by
  simp [lastOwnerRemovesMarker]

theorem checkedReleaseIsSourceBound : checkedReleaseReportsFailure = true := by
  simp [checkedReleaseReportsFailure]

theorem failedReleaseRetryIsSourceBound : failedReleaseRetainsOwner = true := by
  simp [failedReleaseRetainsOwner]

theorem destructorFallbackIsSourceBound : destructorRetriesUnreleasedMarker = true := by
  simp [destructorRetriesUnreleasedMarker]

theorem publicationCleanupIsSourceBound : publicationFailureRemovesMarker = true := by
  simp [publicationFailureRemovesMarker]

theorem nativeHandleReleaseOrderIsSourceBound : nativeHandleReleasePrecedesLeaseDrop = true := by
  simp [nativeHandleReleasePrecedesLeaseDrop]

theorem nativeOwnerRetentionIsSourceBound : nativeJobRetainsObservationOwner = true := by
  simp [nativeJobRetainsObservationOwner]

theorem launchFailureCleanupIsSourceBound : launchFailureReleasesObservationOwner = true := by
  simp [launchFailureReleasesObservationOwner]

theorem observationReleaseOrderIsSourceBound : observationReleasePrecedesOwnerDrop = true := by
  simp [observationReleasePrecedesOwnerDrop]

theorem poolCleanupOrderIsSourceBound : poolCleanupReleasesBeforeStateChange = true := by
  simp [poolCleanupReleasesBeforeStateChange]

theorem completionReleaseIsSourceBound : nativeJobCompletionReleasesObservationOwner = true := by
  simp [nativeJobCompletionReleasesObservationOwner]

theorem markerIdentityIsSourceBound : markerBindsDirectoryIdentity = true := by
  simp [markerBindsDirectoryIdentity]

theorem resolverIdentityIsSourceBound : resolverValidatesMarkerIdentity = true := by
  simp [resolverValidatesMarkerIdentity]

theorem uncheckedFailureDiscardIsSourceBound : uncheckedFailureDiscardsOwner = true := by
  simp [uncheckedFailureDiscardsOwner]

def productionObservationRules : Prop :=
  markerReferenceCounted = true ∧
    lastOwnerRemovesMarker = true ∧
    checkedReleaseReportsFailure = true ∧
    failedReleaseRetainsOwner = true ∧
    destructorRetriesUnreleasedMarker = true ∧
    uncheckedFailureDiscardsOwner = true ∧
    publicationFailureRemovesMarker = true ∧
    nativeHandleReleasePrecedesLeaseDrop = true ∧
    nativeJobRetainsObservationOwner = true ∧
    launchFailureReleasesObservationOwner = true ∧
    observationReleasePrecedesOwnerDrop = true ∧
    poolCleanupReleasesBeforeStateChange = true ∧
    nativeJobCompletionReleasesObservationOwner = true ∧
    markerBindsDirectoryIdentity = true ∧
    resolverValidatesMarkerIdentity = true

def emptyObservationLease : ObservationLeaseState :=
  ⟨0, false⟩

def sharedObservationLease : ObservationLeaseState :=
  acquireObservationLease (acquireObservationLease emptyObservationLease)

theorem productionObservationLeaseLifecycle :
    productionObservationRules ∧
      markerInvariant sharedObservationLease ∧
      releaseObservationLease sharedObservationLease .succeeded = ⟨1, true⟩ ∧
      releaseObservationLease
          (releaseObservationLease sharedObservationLease .succeeded) .succeeded = emptyObservationLease := by
  simp [productionObservationRules, markerReferenceCounted, lastOwnerRemovesMarker,
    checkedReleaseReportsFailure, failedReleaseRetainsOwner, destructorRetriesUnreleasedMarker,
    uncheckedFailureDiscardsOwner, publicationFailureRemovesMarker, nativeHandleReleasePrecedesLeaseDrop,
    nativeJobRetainsObservationOwner, launchFailureReleasesObservationOwner,
    observationReleasePrecedesOwnerDrop, poolCleanupReleasesBeforeStateChange,
    nativeJobCompletionReleasesObservationOwner, markerBindsDirectoryIdentity,
    resolverValidatesMarkerIdentity, markerInvariant, sharedObservationLease, emptyObservationLease,
    acquireObservationLease, releaseObservationLease]

end BoundedWindowsProcessCapture
