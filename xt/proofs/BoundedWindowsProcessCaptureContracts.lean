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

#print axioms BoundedWindowsProcessCapture.sharedStreamBudgetConserved
#print axioms BoundedWindowsProcessCapture.retainedBytesWithinSharedBudget
#print axioms BoundedWindowsProcessCapture.outputLimitRequestsJobEnd
#print axioms BoundedWindowsProcessCapture.deadlineRequestsJobEnd
#print axioms BoundedWindowsProcessCapture.deadlineUsesMonotonicTime
#print axioms BoundedWindowsProcessCapture.rootExitRequestsJobEnd
#print axioms BoundedWindowsProcessCapture.jobEndBoundsStreamDrain
#print axioms BoundedWindowsProcessCapture.creationContainsRoot
#print axioms BoundedWindowsProcessCapture.activeDescendantsRetry
#print axioms BoundedWindowsProcessCapture.zeroActiveCompletesDrain
#print axioms BoundedWindowsProcessCapture.rootExitUsesWholeJobDrain
#print axioms BoundedWindowsProcessCapture.nativeReleaseWaitsAreBounded
#print axioms BoundedWindowsProcessCapture.jobStopAdvancesNativeRelease
#print axioms BoundedWindowsProcessCapture.callbackCompletionAdvancesRelease
#print axioms BoundedWindowsProcessCapture.streamCompletionAdvancesRelease
#print axioms BoundedWindowsProcessCapture.failedCallbackQuiescenceRetainsStorage
#print axioms BoundedWindowsProcessCapture.failedStreamQuiescenceRetainsStorage
