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

example (pid limit : Int) :
    ownedGroup pid limit false false = none :=
  unconfirmedCaptureHasNoSignalTarget pid limit

example (pid limit : Int) (ready : Bool) :
    ownedGroup pid limit ready true = none :=
  reapedCaptureHasNoSignalTarget pid limit ready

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

example : captureStep .starting = .supervising :=
  registeredStartupBeginsSupervision

example : captureStep .supervising = .workerStatusReady :=
  workerStatusPreservesLifetimeToken

example : captureStep .workerStatusReady = .stoppingGroup :=
  workerStatusStartsGroupStop

example : captureStep .stoppingGroup = .supervisorReaped :=
  groupStopPrecedesSupervisorReap

#print axioms BoundedProcessCapture.sharedBudgetConserved
#print axioms BoundedProcessCapture.retainedBytesWithinBudget
#print axioms BoundedProcessCapture.discardedReadReportsOverflow
#print axioms BoundedProcessCapture.overflowStopsRetention
#print axioms BoundedProcessCapture.unconfirmedCaptureHasNoSignalTarget
#print axioms BoundedProcessCapture.reapedCaptureHasNoSignalTarget
#print axioms BoundedProcessCapture.stopTargetsOwnedGroup
#print axioms BoundedProcessCapture.confirmedStartupTargetsOwnedGroup
#print axioms BoundedProcessCapture.unconfirmedStartupTargetsExactSupervisor
#print axioms BoundedProcessCapture.startupRegistersBeforeSignals
#print axioms BoundedProcessCapture.failedStartupReapsSupervisor
#print axioms BoundedProcessCapture.deadlinesUseMonotonicTime
#print axioms BoundedProcessCapture.cleanupDrainHasFiniteBound
#print axioms BoundedProcessCapture.registeredStartupBeginsSupervision
#print axioms BoundedProcessCapture.workerStatusPreservesLifetimeToken
#print axioms BoundedProcessCapture.workerStatusStartsGroupStop
#print axioms BoundedProcessCapture.groupStopPrecedesSupervisorReap
