import BoundedWindowsProcessCapture

open BoundedWindowsProcessCapture

example (budget : Nat) (state : Capture) (history : Reachable budget state) :
    retained state + state.remaining = budget :=
  sharedStreamBudgetConserved budget state history

example (budget : Nat) (state : Capture) (history : Reachable budget state) :
    retained state ≤ budget :=
  retainedBytesWithinSharedBudget budget state history

example : endRequested .outputLimit = true :=
  outputLimitRequestsJobEnd

example : endRequested .deadline = true :=
  deadlineRequestsJobEnd

example : monotonicDeadline = true :=
  deadlineUsesMonotonicTime

example : endRequested .rootExit = true :=
  rootExitRequestsJobEnd

example : captureCleanupStep .jobEnded = .drainingStreams :=
  jobEndBoundsStreamDrain

example : creationState = .contained :=
  creationContainsRoot

example : sourceOwnedTranslationUnitBound = true :=
  sourceOwnedTranslationUnitIsBound

example : criticalNativeSourceBound = true :=
  criticalNativeSourceIsBound

example : criticalXsSourceBound = true :=
  criticalXsSourceIsBound

example (active : Nat) (positive : 0 < active) :
    jobDrainStep .polling active = .polling :=
  activeDescendantsRetry active positive

example : jobDrainStep .polling 0 = .drained :=
  zeroActiveCompletesDrain

example :
    rootExitRequestsEnd = true ∧
      jobAssignedAtCreation = true ∧
      extendedStartupInfoPresent = true ∧
      jobBreakawayDisabled = true ∧
      endJobCallsNativeStop = true ∧
      stopTerminatesJob = true ∧
      stopWaitsForRoot = true ∧
      stopWaitsForNoActiveProcesses = true ∧
      activeProcessesRetry = true :=
  rootExitUsesWholeJobDrain

example :
    releaseUnregisterUsesCompletionEvent = true ∧
      releaseCallbackWaitIsBounded = true ∧
      releaseObservationIsNonblocking = true ∧
      releaseStreamsWaitIsBounded = true ∧
      releaseSharesDeadline = true :=
  nativeReleaseWaitsAreBounded

example : nativeReleaseStep .stoppingJob true = .unregisteringCallback :=
  jobStopAdvancesNativeRelease

example : nativeReleaseStep .unregisteringCallback true = .drainingStreams :=
  callbackCompletionAdvancesRelease

example : nativeReleaseStep .drainingStreams true = .released :=
  streamCompletionAdvancesRelease

example :
    nativeReleaseStep .unregisteringCallback false = .retained ∧
      quiesceFailureRetainsStorage = true :=
  failedCallbackQuiescenceRetainsStorage

example :
    nativeReleaseStep .drainingStreams false = .retained ∧
      quiesceFailureRetainsStorage = true :=
  failedStreamQuiescenceRetainsStorage

example :
    captureSuccessTransition successfulNativeReleaseState =
      { phase := .released, owner := .released, primaryPreserved := true } :=
  captureSuccessReleasesNativeOwner

example :
    captureFailureTransition successfulNativeReleaseState =
      { phase := .released, owner := .released, primaryPreserved := true } :=
  captureFailureReleasesNativeOwner

example :
    (captureFailureTransition incompleteNativeReleaseState).primaryPreserved = true :=
  captureFailurePreservesPrimaryError

example :
    incompleteUnregisterPhase = .retained ∧
      unregisterEventSurvivesIncompleteWait = true :=
  incompleteUnregisterRetainsEvent

example :
    nativeReleaseReport successfulNativeReleaseState =
      { phase := .released, owner := .released, primaryPreserved := true } :=
  successfulNativeReleaseReportsCompletion

example : explicitReleaseTransition incompleteNativeReleaseState = incompleteNativeReleaseState :=
  explicitReleaseRetainsPointerOnFailure

example :
    destructorReleaseTransition incompleteNativeReleaseState =
      { phase := .retained, owner := .deferred, primaryPreserved := true } :=
  destructorTransfersIncompleteOwner

example :
    deferredRetryTransition
        (destructorReleaseTransition incompleteNativeReleaseState) false =
      destructorReleaseTransition incompleteNativeReleaseState :=
  incompleteDeferredRetryRetainsOwner

example :
    deferredRetryTransition
        (destructorReleaseTransition incompleteNativeReleaseState) true =
      { phase := .released, owner := .released, primaryPreserved := true } :=
  completedDeferredRetryReleasesOwner

example :
    Nat.succ deferredRetryBatchLimit -
        deferredRetryBatchCount (Nat.succ deferredRetryBatchLimit) deferredRetryBatchLimit = 1 :=
  deferredRetryLimitPlusOneLeavesOne

example : 0 < deferredRetryBatchLimit ∧ deferredRetryBatchLimitPositive = true :=
  deferredRetryLimitIsPositive

example (boundary : LifecycleBoundary) :
    lifecycleRetriesDeferredCleanup boundary = true ∧
      deferredRetryRunsAtLifecycleBoundaries = true :=
  lifecycleBoundariesRetryDeferredCleanup boundary

example :
    nativeOwnerCount
          (destructorReleaseTransition incompleteNativeReleaseState).owner = 1 ∧
      (destructorReleaseTransition incompleteNativeReleaseState).owner = .deferred ∧
      deferredOwnerIsUnique = true :=
  deferredCleanupPreservesExclusiveOwnership

example :
    (cleanupWarningTransition
          (captureFailureTransition incompleteNativeReleaseState)).primaryPreserved = true ∧
      cleanupWarningPreservesException = true :=
  cleanupWarningPreservesPrimaryException

example :
    processRetainsPortCleanupBoundary = true ∧
      destructorDefersIncompleteRelease = true ∧
      portDestroyRetriesDeferredCleanup = true :=
  processKeepsPortRetryBoundary

example (state : ObservationLeaseState) :
    markerInvariant (acquireObservationLease state) :=
  acquirePreservesMarkerInvariant state

example (state : ObservationLeaseState) (removal : MarkerRemoval)
    (valid : markerInvariant state) :
    markerInvariant (releaseObservationLease state removal) :=
  releasePreservesMarkerInvariant state removal valid

example : releaseObservationLease ⟨1, true⟩ .failed = ⟨1, true⟩ :=
  failedCheckedReleasePreservesLease

example :
    releaseObservationLease (releaseObservationLease ⟨1, true⟩ .failed) .succeeded = ⟨0, false⟩ :=
  retryAfterRemovalFailureReleasesLease

example (additionalOwners : Nat) :
    releaseObservationLease ⟨additionalOwners + 2, true⟩ .succeeded =
      ⟨additionalOwners + 1, true⟩ :=
  sharedCandidateSurvivesOneRelease additionalOwners

example : releaseObservationLease ⟨1, true⟩ .succeeded = ⟨0, false⟩ :=
  lastOwnerRemovesCandidate

example (completed reused : ObservationCandidate) :
    identityMarkerAuthorizes (removeIdentityMarker (some completed)) reused = false :=
  releasedCandidateCannotAuthorizeReuse completed reused

example :
    identityMarkerAuthorizes
      (some ⟨7, ⟨1, 1⟩⟩) ⟨7, ⟨1, 2⟩⟩ = false :=
  identityBoundMarkerRejectsStaleCandidate

example :
    let completed : ObservationCandidate := ⟨7, ⟨1, 1⟩⟩
    let reused : ObservationCandidate := ⟨7, ⟨1, 2⟩⟩
    completed.identity ≠ reused.identity ∧
      numberOnlyMarkerAuthorizes (some completed.handleNumber) reused = true :=
  numberOnlyMarkerAuthorizesStaleCandidate

example (candidate : ObservationCandidate) :
    uncheckedReleaseObservationLease ⟨1, true⟩ .failed = ⟨0, true⟩ ∧
      uncheckedIdentityMarker (some candidate) .failed = some candidate :=
  uncheckedFailureDiscardsGhostOwner candidate

example (candidate : ObservationCandidate) :
    releaseObservationLease
          (acquireObservationLease (uncheckedReleaseObservationLease ⟨1, true⟩ .failed)) .succeeded =
        ⟨0, false⟩ ∧
      removeIdentityMarker (uncheckedIdentityMarker (some candidate) .failed) = none :=
  reacquireAfterUncheckedFailureRemovesMarker candidate

#print axioms BoundedWindowsProcessCapture.sharedStreamBudgetConserved
#print axioms BoundedWindowsProcessCapture.retainedBytesWithinSharedBudget
#print axioms BoundedWindowsProcessCapture.outputLimitRequestsJobEnd
#print axioms BoundedWindowsProcessCapture.deadlineRequestsJobEnd
#print axioms BoundedWindowsProcessCapture.deadlineUsesMonotonicTime
#print axioms BoundedWindowsProcessCapture.rootExitRequestsJobEnd
#print axioms BoundedWindowsProcessCapture.jobEndBoundsStreamDrain
#print axioms BoundedWindowsProcessCapture.creationContainsRoot
#print axioms BoundedWindowsProcessCapture.sourceOwnedTranslationUnitIsBound
#print axioms BoundedWindowsProcessCapture.criticalNativeSourceIsBound
#print axioms BoundedWindowsProcessCapture.criticalXsSourceIsBound
#print axioms BoundedWindowsProcessCapture.activeDescendantsRetry
#print axioms BoundedWindowsProcessCapture.zeroActiveCompletesDrain
#print axioms BoundedWindowsProcessCapture.rootExitUsesWholeJobDrain
#print axioms BoundedWindowsProcessCapture.nativeReleaseWaitsAreBounded
#print axioms BoundedWindowsProcessCapture.jobStopAdvancesNativeRelease
#print axioms BoundedWindowsProcessCapture.callbackCompletionAdvancesRelease
#print axioms BoundedWindowsProcessCapture.streamCompletionAdvancesRelease
#print axioms BoundedWindowsProcessCapture.failedCallbackQuiescenceRetainsStorage
#print axioms BoundedWindowsProcessCapture.failedStreamQuiescenceRetainsStorage
#print axioms BoundedWindowsProcessCapture.captureSuccessReleasesNativeOwner
#print axioms BoundedWindowsProcessCapture.captureFailureReleasesNativeOwner
#print axioms BoundedWindowsProcessCapture.captureFailurePreservesPrimaryError
#print axioms BoundedWindowsProcessCapture.incompleteUnregisterRetainsEvent
#print axioms BoundedWindowsProcessCapture.successfulNativeReleaseReportsCompletion
#print axioms BoundedWindowsProcessCapture.explicitReleaseRetainsPointerOnFailure
#print axioms BoundedWindowsProcessCapture.destructorTransfersIncompleteOwner
#print axioms BoundedWindowsProcessCapture.incompleteDeferredRetryRetainsOwner
#print axioms BoundedWindowsProcessCapture.completedDeferredRetryReleasesOwner
#print axioms BoundedWindowsProcessCapture.deferredRetryLimitPlusOneLeavesOne
#print axioms BoundedWindowsProcessCapture.deferredRetryLimitIsPositive
#print axioms BoundedWindowsProcessCapture.lifecycleBoundariesRetryDeferredCleanup
#print axioms BoundedWindowsProcessCapture.deferredCleanupPreservesExclusiveOwnership
#print axioms BoundedWindowsProcessCapture.cleanupWarningPreservesPrimaryException
#print axioms BoundedWindowsProcessCapture.processKeepsPortRetryBoundary
#print axioms BoundedWindowsProcessCapture.acquirePreservesMarkerInvariant
#print axioms BoundedWindowsProcessCapture.releasePreservesMarkerInvariant
#print axioms BoundedWindowsProcessCapture.failedCheckedReleasePreservesLease
#print axioms BoundedWindowsProcessCapture.retryAfterRemovalFailureReleasesLease
#print axioms BoundedWindowsProcessCapture.sharedCandidateSurvivesOneRelease
#print axioms BoundedWindowsProcessCapture.lastOwnerRemovesCandidate
#print axioms BoundedWindowsProcessCapture.releasedCandidateCannotAuthorizeReuse
#print axioms BoundedWindowsProcessCapture.identityBoundMarkerRejectsStaleCandidate
#print axioms BoundedWindowsProcessCapture.numberOnlyMarkerAuthorizesStaleCandidate
#print axioms BoundedWindowsProcessCapture.uncheckedFailureDiscardsGhostOwner
#print axioms BoundedWindowsProcessCapture.reacquireAfterUncheckedFailureRemovesMarker
#print axioms BoundedWindowsProcessCapture.markerReferenceCountIsSourceBound
#print axioms BoundedWindowsProcessCapture.lastOwnerRemovalIsSourceBound
#print axioms BoundedWindowsProcessCapture.checkedReleaseIsSourceBound
#print axioms BoundedWindowsProcessCapture.failedReleaseRetryIsSourceBound
#print axioms BoundedWindowsProcessCapture.destructorFallbackIsSourceBound
#print axioms BoundedWindowsProcessCapture.publicationCleanupIsSourceBound
#print axioms BoundedWindowsProcessCapture.nativeHandleReleaseOrderIsSourceBound
#print axioms BoundedWindowsProcessCapture.nativeOwnerRetentionIsSourceBound
#print axioms BoundedWindowsProcessCapture.launchFailureCleanupIsSourceBound
#print axioms BoundedWindowsProcessCapture.observationReleaseOrderIsSourceBound
#print axioms BoundedWindowsProcessCapture.poolCleanupOrderIsSourceBound
#print axioms BoundedWindowsProcessCapture.completionReleaseIsSourceBound
#print axioms BoundedWindowsProcessCapture.markerIdentityIsSourceBound
#print axioms BoundedWindowsProcessCapture.resolverIdentityIsSourceBound
#print axioms BoundedWindowsProcessCapture.uncheckedFailureDiscardIsSourceBound
#print axioms BoundedWindowsProcessCapture.productionObservationLeaseLifecycle
