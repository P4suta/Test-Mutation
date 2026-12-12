import Outcome

open Outcome

example (facts : Facts) (f : Floor) (h : outcome facts (some f) = .success) (whole : facts.shard = false)
    (scored : 0 < valid facts.counts) :
    ¬ below f facts.counts.detected
      (facts.counts.detected + facts.counts.undetected + facts.counts.timeouts) :=
  passedGateMeetsLowerBound facts f h whole scored

example (facts : Facts) (f : Floor) (h : outcome facts (some f) = .belowGate) :
    below f (facts.counts.detected + facts.counts.timeouts)
      (facts.counts.detected + facts.counts.undetected + facts.counts.timeouts) :=
  failedGateMissesUpperBound facts f h

example (parts : List (Option Floor)) (merged : Option Floor) (h : mergedFloor none parts = some merged) :
    ∀ part ∈ parts, part = merged :=
  mergeKeepsEveryGate parts merged h

#print axioms Outcome.gateDecides
#print axioms Outcome.passingRunHasNoEarlierOutcome
#print axioms Outcome.passedGateMeetsLowerBound
#print axioms Outcome.failedGateMissesUpperBound
#print axioms Outcome.undecidedGateStraddlesThreshold
#print axioms Outcome.mergeKeepsEveryGate
#print axioms Outcome.requestedFloorTakesPrecedence
#print axioms Outcome.mergeDecidesAsWhole
#print axioms Outcome.earlyOutcomesAreSourceBound
#print axioms Outcome.earlyOutcomeBranchesAreSourceBound
#print axioms Outcome.unfinishedRunsAreSourceBound
#print axioms Outcome.boundDenominatorIsSourceBound
#print axioms Outcome.lowerBoundIsSourceBound
#print axioms Outcome.upperBoundIsSourceBound
#print axioms Outcome.failureGateIsSourceBound
#print axioms Outcome.undecidedGateIsSourceBound
#print axioms Outcome.mergeFloorIsSourceBound
#print axioms Outcome.productionOutcomeRulesAreSourceBound
