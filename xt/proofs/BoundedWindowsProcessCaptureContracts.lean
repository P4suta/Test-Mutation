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

example : endRequested .rootExit = true :=
  rootExitRequestsJobEnd

example :
    rootExitRequestsEnd = true ∧
      jobAssignedAtCreation = true ∧
      jobBreakawayDisabled = true ∧
      endJobCallsNativeStop = true ∧
      stopTerminatesJob = true ∧
      stopWaitsForRoot = true ∧
      stopWaitsForNoActiveProcesses = true :=
  rootExitUsesWholeJobDrain

#print axioms BoundedWindowsProcessCapture.sharedStreamBudgetConserved
#print axioms BoundedWindowsProcessCapture.retainedBytesWithinSharedBudget
#print axioms BoundedWindowsProcessCapture.outputLimitRequestsJobEnd
#print axioms BoundedWindowsProcessCapture.deadlineRequestsJobEnd
#print axioms BoundedWindowsProcessCapture.rootExitRequestsJobEnd
#print axioms BoundedWindowsProcessCapture.rootExitUsesWholeJobDrain
