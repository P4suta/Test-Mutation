import SelfMeasurementMemory

open SelfMeasurementMemory

example : decide .running .same = .continue :=
  stableCountersContinue

example : decide .running .changed = .stopAndFail :=
  changedCountersFailClosed

example : decide .running .unreadable = .stopAndFail :=
  unreadableCountersFailClosed

example (status : Nat) (counters : CounterObservation) :
    decide (.exited status) counters = .returnStatus status :=
  exitedCommandPreservesStatus status counters

example (termExited : Bool) :
    (stopSequence termExited).getLast? = some .reapExact :=
  stopSequenceAlwaysReaps termExited

example (termExited : Bool) :
    (stopSequence termExited).length ≤ 4 :=
  stopSequenceIsBounded termExited

example :
    SelfMeasurementMemoryRules.perProcessAddressSpaceBound = true ∧
      SelfMeasurementMemoryRules.aggregateMemoryBound = true ∧
      SelfMeasurementMemoryRules.liveCountersObserved = true ∧
      SelfMeasurementMemoryRules.readFailureStopsAndReaps = true ∧
      SelfMeasurementMemoryRules.changedCountersStopAndReap = true ∧
      SelfMeasurementMemoryRules.exactChildStopTarget = true ∧
      SelfMeasurementMemoryRules.boundedStopEscalation = true ∧
      SelfMeasurementMemoryRules.terminalReapRequired = true ∧
      SelfMeasurementMemoryRules.reportRequiresMemoryCheck = true :=
  productionMemoryBoundariesAreSourceBound

example (first second : List (List Bool)) (sameStream : first.flatten = second.flatten) :
    first.foldl (feed SelfMeasurementMemoryRules.tapHeldBytes) tapStart =
      second.foldl (feed SelfMeasurementMemoryRules.tapHeldBytes) tapStart :=
  tapReaderIsCutIndependent first second sameStream

example (pieces : List (List Bool)) :
    (pieces.foldl (feed SelfMeasurementMemoryRules.tapHeldBytes) tapStart).rest ≤
      SelfMeasurementMemoryRules.tapHeldBytes :=
  tapReaderHoldsTheBound pieces

example :
    0 < SelfMeasurementMemoryRules.tapHeldBytes ∧
      0 < SelfMeasurementMemoryRules.measureProcessors ∧
      SelfMeasurementMemoryRules.measureProcessors * keptTestBytes <
        SelfMeasurementMemoryRules.processAddressSpaceBytes :=
  keptTestBytesFitTheAddressSpace

#print axioms SelfMeasurementMemory.stableCountersContinue
#print axioms SelfMeasurementMemory.changedCountersFailClosed
#print axioms SelfMeasurementMemory.unreadableCountersFailClosed
#print axioms SelfMeasurementMemory.exitedCommandPreservesStatus
#print axioms SelfMeasurementMemory.stopSequenceAlwaysReaps
#print axioms SelfMeasurementMemory.stopSequenceIsBounded
#print axioms SelfMeasurementMemory.perProcessLimitIsSourceBound
#print axioms SelfMeasurementMemory.aggregateLimitIsSourceBound
#print axioms SelfMeasurementMemory.liveCounterPollingIsSourceBound
#print axioms SelfMeasurementMemory.readFailureStopIsSourceBound
#print axioms SelfMeasurementMemory.changedCounterStopIsSourceBound
#print axioms SelfMeasurementMemory.exactChildTargetIsSourceBound
#print axioms SelfMeasurementMemory.boundedEscalationIsSourceBound
#print axioms SelfMeasurementMemory.terminalReapIsSourceBound
#print axioms SelfMeasurementMemory.reportGateIsSourceBound
#print axioms SelfMeasurementMemory.productionMemoryBoundariesAreSourceBound
#print axioms SelfMeasurementMemory.tapReaderIsCutIndependent
#print axioms SelfMeasurementMemory.tapReaderHoldsTheBound
#print axioms SelfMeasurementMemory.tapReaderIsSourceBound
#print axioms SelfMeasurementMemory.tapBlockIsSourceBound
#print axioms SelfMeasurementMemory.poolBuffersAreSourceBound
#print axioms SelfMeasurementMemory.overlongTestOverflowIsSourceBound
#print axioms SelfMeasurementMemory.keptTestBytesFitTheAddressSpace
