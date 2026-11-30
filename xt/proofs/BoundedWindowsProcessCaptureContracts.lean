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

#print axioms BoundedWindowsProcessCapture.sharedStreamBudgetConserved
#print axioms BoundedWindowsProcessCapture.retainedBytesWithinSharedBudget
#print axioms BoundedWindowsProcessCapture.outputLimitRequestsJobEnd
#print axioms BoundedWindowsProcessCapture.deadlineRequestsJobEnd
#print axioms BoundedWindowsProcessCapture.deadlineUsesMonotonicTime
#print axioms BoundedWindowsProcessCapture.rootExitRequestsJobEnd
#print axioms BoundedWindowsProcessCapture.creationContainsRoot
#print axioms BoundedWindowsProcessCapture.activeDescendantsRetry
#print axioms BoundedWindowsProcessCapture.zeroActiveCompletesDrain
#print axioms BoundedWindowsProcessCapture.rootExitUsesWholeJobDrain
