import Std
import SelfMeasurementMemoryRules

namespace SelfMeasurementMemory

inductive CounterObservation where
  | same
  | changed
  | unreadable
  deriving DecidableEq, Repr

inductive CommandObservation where
  | running
  | exited (status : Nat)
  deriving DecidableEq, Repr

inductive GuardDecision where
  | continue
  | returnStatus (status : Nat)
  | stopAndFail
  deriving DecidableEq, Repr

def decide (command : CommandObservation) (counters : CounterObservation) : GuardDecision :=
  match command with
  | .exited status => .returnStatus status
  | .running =>
      match counters with
      | .same => .continue
      | .changed => .stopAndFail
      | .unreadable => .stopAndFail

theorem stableCountersContinue : decide .running .same = .continue := by
  rfl

theorem changedCountersFailClosed : decide .running .changed = .stopAndFail := by
  rfl

theorem unreadableCountersFailClosed : decide .running .unreadable = .stopAndFail := by
  rfl

theorem exitedCommandPreservesStatus (status : Nat) (counters : CounterObservation) :
    decide (.exited status) counters = .returnStatus status := by
  rfl

inductive StopStep where
  | termExact
  | observeNonblocking
  | killExact
  | reapExact
  deriving DecidableEq, Repr

def stopSequence (termExited : Bool) : List StopStep :=
  if termExited then
    [.termExact, .observeNonblocking, .reapExact]
  else
    [.termExact, .observeNonblocking, .killExact, .reapExact]

theorem stopSequenceAlwaysReaps (termExited : Bool) :
    (stopSequence termExited).getLast? = some .reapExact := by
  cases termExited <;> rfl

theorem stopSequenceIsBounded (termExited : Bool) :
    (stopSequence termExited).length ≤ 4 := by
  cases termExited <;> decide

theorem perProcessLimitIsSourceBound :
    SelfMeasurementMemoryRules.perProcessAddressSpaceBound = true ∧
      SelfMeasurementMemoryRules.processAddressSpaceBytes = 1073741824 := by
  decide

theorem aggregateLimitIsSourceBound :
    SelfMeasurementMemoryRules.aggregateMemoryBound = true ∧
      SelfMeasurementMemoryRules.containerMemoryBytes = 4294967296 ∧
      SelfMeasurementMemoryRules.processAddressSpaceBytes <
        SelfMeasurementMemoryRules.containerMemoryBytes := by
  decide

theorem liveCounterPollingIsSourceBound :
    SelfMeasurementMemoryRules.liveCountersObserved = true := by
  decide

theorem readFailureStopIsSourceBound :
    SelfMeasurementMemoryRules.readFailureStopsAndReaps = true := by
  decide

theorem changedCounterStopIsSourceBound :
    SelfMeasurementMemoryRules.changedCountersStopAndReap = true := by
  decide

theorem exactChildTargetIsSourceBound :
    SelfMeasurementMemoryRules.exactChildStopTarget = true := by
  decide

theorem boundedEscalationIsSourceBound :
    SelfMeasurementMemoryRules.boundedStopEscalation = true := by
  decide

theorem terminalReapIsSourceBound :
    SelfMeasurementMemoryRules.terminalReapRequired = true := by
  decide

theorem reportGateIsSourceBound :
    SelfMeasurementMemoryRules.reportRequiresMemoryCheck = true := by
  decide

theorem productionMemoryBoundariesAreSourceBound :
    SelfMeasurementMemoryRules.perProcessAddressSpaceBound = true ∧
      SelfMeasurementMemoryRules.aggregateMemoryBound = true ∧
      SelfMeasurementMemoryRules.liveCountersObserved = true ∧
      SelfMeasurementMemoryRules.readFailureStopsAndReaps = true ∧
      SelfMeasurementMemoryRules.changedCountersStopAndReap = true ∧
      SelfMeasurementMemoryRules.exactChildStopTarget = true ∧
      SelfMeasurementMemoryRules.boundedStopEscalation = true ∧
      SelfMeasurementMemoryRules.terminalReapRequired = true ∧
      SelfMeasurementMemoryRules.reportRequiresMemoryCheck = true := by
  decide

end SelfMeasurementMemory
