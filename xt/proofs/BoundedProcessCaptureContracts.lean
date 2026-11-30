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
    signalTarget .stopping .stopGroup pid limit false = none :=
  unconfirmedCaptureHasNoSignalTarget pid limit

example (pid limit : Int) (ready : Bool) (request : SignalRequest) :
    signalTarget .reaped request pid limit ready = none :=
  reapedCaptureHasNoSignalTarget pid limit ready request

example (pid limit target : Int) (ready : Bool)
    (sent : signalTarget .stopping .stopGroup pid limit ready = some target) :
    target = -pid :=
  stopTargetsOwnedGroup pid limit target ready sent

example (pid limit : Int) (ready : Bool) (request : SignalRequest) :
    signalTarget .completed request pid limit ready = none :=
  normalCompletionSendsNoSignal pid limit ready request

#print axioms BoundedProcessCapture.sharedBudgetConserved
#print axioms BoundedProcessCapture.retainedBytesWithinBudget
#print axioms BoundedProcessCapture.discardedReadReportsOverflow
#print axioms BoundedProcessCapture.overflowStopsRetention
#print axioms BoundedProcessCapture.unconfirmedCaptureHasNoSignalTarget
#print axioms BoundedProcessCapture.reapedCaptureHasNoSignalTarget
#print axioms BoundedProcessCapture.stopTargetsOwnedGroup
#print axioms BoundedProcessCapture.normalCompletionSendsNoSignal
