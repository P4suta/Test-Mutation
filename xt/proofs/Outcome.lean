import Std
import Measurement
import OutcomeRules

namespace Outcome

/-- The statuses of one result by their place in the score:
detected, undetected, timeouts, and the statuses that leave the run unfinished. -/
structure Counts where
  detected : Nat
  undetected : Nat
  timeouts : Nat
  incomplete : Nat
  deriving DecidableEq, Repr

/-- The facts of one result that `Test::Mutation::Outcome::of` reads. -/
structure Facts where
  interrupted : Bool
  baselineFailed : Bool
  invalidMutant : Bool
  problems : Bool
  shard : Bool
  emptyScope : Bool
  counts : Counts
  deriving DecidableEq, Repr

/-- A threshold of `num / den` percent. -/
structure Floor where
  num : Nat
  den : Nat
  deriving DecidableEq, Repr

inductive Exit where
  | success
  | belowGate
  | inconclusive
  | interrupted
  | baselineFailed
  | internal
  deriving DecidableEq, Repr

/-- The share `part / whole` stays below the threshold. -/
abbrev below (floor : Floor) (part whole : Nat) : Prop :=
  100 * part * floor.den < floor.num * whole

def valid (c : Counts) : Nat := c.detected + c.undetected

def unfinished (c : Counts) : Prop := 0 < c.incomplete ∨ (valid c = 0 ∧ 0 < c.timeouts)

instance (c : Counts) : Decidable (unfinished c) := by
  unfold unfinished
  infer_instance

/-- The count that both bounds divide by, as `Outcome::_bounds` computes it. -/
def boundWhole (c : Counts) : Nat :=
  valid c + if OutcomeRules.boundsCountEachTimeoutOnce then c.timeouts else 0

def lowerPart (c : Counts) : Nat :=
  c.detected + if OutcomeRules.lowerCountsTimeoutsUndetected then 0 else c.timeouts

def upperPart (c : Counts) : Nat :=
  c.detected + if OutcomeRules.upperCountsTimeoutsDetected then c.timeouts else 0

def failurePart (c : Counts) : Nat :=
  if OutcomeRules.failureReadsUpperBound then upperPart c else lowerPart c

def gate (c : Counts) (f : Floor) : Exit :=
  if below f (failurePart c) (boundWhole c) then .belowGate
  else if OutcomeRules.undecidedReadsLowerBound = true ∧ below f (lowerPart c) (boundWhole c) then
    .inconclusive
  else .success

def gated (c : Counts) (shard emptyScope : Bool) (f : Floor) : Exit :=
  if shard then .success
  else if valid c = 0 then (if emptyScope then .inconclusive else .success)
  else gate c f

def measured (c : Counts) (shard emptyScope : Bool) (floor : Option Floor) : Exit :=
  if OutcomeRules.incompleteIsInconclusive = true ∧ unfinished c then .inconclusive
  else match floor with
    | none => .success
    | some f => gated c shard emptyScope f

/-- The outcomes that `Outcome::_early_outcome` decides before the verdicts. -/
def early (facts : Facts) : Option Exit :=
  if OutcomeRules.earlyOutcomesStopTheRun = true ∧ facts.interrupted then some .interrupted
  else if OutcomeRules.earlyOutcomesStopTheRun = true ∧ facts.baselineFailed then some .baselineFailed
  else if OutcomeRules.earlyOutcomesStopTheRun = true ∧ facts.invalidMutant then some .internal
  else if OutcomeRules.earlyOutcomesStopTheRun = true ∧ facts.problems then some .inconclusive
  else none

def outcome (facts : Facts) (floor : Option Floor) : Exit :=
  match (if OutcomeRules.earlyOutcomesFirst then early facts else none) with
  | some e => e
  | none => measured facts.counts facts.shard facts.emptyScope floor

private theorem earlyNeverPassesOrFails (facts : Facts) (e : Exit) (h : early facts = some e) :
    e ≠ .success ∧ e ≠ .belowGate := by
  unfold early at h
  split at h
  · cases h; decide
  · split at h
    · cases h; decide
    · split at h
      · cases h; decide
      · split at h
        · cases h; decide
        · cases h

private theorem measuredSome (c : Counts) (shard emptyScope : Bool) (f : Floor) :
    measured c shard emptyScope (some f) =
      if OutcomeRules.incompleteIsInconclusive = true ∧ unfinished c then .inconclusive
      else gated c shard emptyScope f :=
  rfl

/-- A complete, whole, scored run without an earlier outcome leaves the decision to the gate. -/
theorem gateDecides (facts : Facts) (f : Floor) (quiet : early facts = none)
    (complete : facts.counts.incomplete = 0) (whole : facts.shard = false)
    (scored : 0 < valid facts.counts) :
    outcome facts (some f) = gate facts.counts f := by
  have finished : ¬ unfinished facts.counts := by
    unfold unfinished
    omega
  have nonzero : ¬ valid facts.counts = 0 := by omega
  have hm : measured facts.counts facts.shard facts.emptyScope (some f) = gate facts.counts f := by
    rw [measuredSome]
    simp [finished, gated, whole, nonzero]
  unfold outcome
  split
  · next e he =>
    split at he
    · rw [quiet] at he
      cases he
    · cases he
  · exact hm

/-- A passing run has no interruption, failing original test, invalid mutant, problem, or unfinished verdict. -/
theorem passingRunHasNoEarlierOutcome (facts : Facts) (floor : Option Floor)
    (h : outcome facts floor = .success) :
    facts.interrupted = false ∧ facts.baselineFailed = false ∧ facts.invalidMutant = false ∧
      facts.problems = false ∧ facts.counts.incomplete = 0 := by
  unfold outcome at h
  have quiet : early facts = none := by
    cases he : early facts with
    | none => rfl
    | some e =>
      simp only [OutcomeRules.earlyOutcomesFirst, he, ↓reduceIte] at h
      exact absurd h (earlyNeverPassesOrFails facts e he).1
  simp only [OutcomeRules.earlyOutcomesFirst, quiet, ↓reduceIte] at h
  unfold measured at h
  split at h
  · cases h
  · next hu =>
    simp only [OutcomeRules.incompleteIsInconclusive, true_and] at hu
    unfold unfinished at hu
    simp only [early, OutcomeRules.earlyOutcomesStopTheRun, true_and] at quiet
    split at quiet
    · cases quiet
    · split at quiet
      · cases quiet
      · split at quiet
        · cases quiet
        · split at quiet
          · cases quiet
          · refine ⟨?_, ?_, ?_, ?_, by omega⟩ <;> simp_all

/-- A passed gate has a lower bound, with every timeout counted as undetected, that meets the threshold. -/
theorem passedGateMeetsLowerBound (facts : Facts) (f : Floor)
    (h : outcome facts (some f) = .success) (whole : facts.shard = false)
    (scored : 0 < valid facts.counts) :
    ¬ below f facts.counts.detected
      (facts.counts.detected + facts.counts.undetected + facts.counts.timeouts) := by
  obtain ⟨hi, hb, hv, hp, complete⟩ := passingRunHasNoEarlierOutcome facts (some f) h
  have quiet : early facts = none := by simp [early, hi, hb, hv, hp]
  rw [gateDecides facts f quiet complete whole scored] at h
  unfold gate at h
  split at h
  · cases h
  · split at h
    · cases h
    · next lower =>
      simp only [lowerPart, boundWhole, valid, OutcomeRules.undecidedReadsLowerBound,
        OutcomeRules.lowerCountsTimeoutsUndetected, OutcomeRules.boundsCountEachTimeoutOnce, ↓reduceIte,
        true_and, Nat.add_zero] at lower
      exact lower

/-- A failed gate misses the threshold even with every timeout counted as detected. -/
theorem failedGateMissesUpperBound (facts : Facts) (f : Floor)
    (h : outcome facts (some f) = .belowGate) :
    below f (facts.counts.detected + facts.counts.timeouts)
      (facts.counts.detected + facts.counts.undetected + facts.counts.timeouts) := by
  have hm : measured facts.counts facts.shard facts.emptyScope (some f) = .belowGate := by
    unfold outcome at h
    split at h
    · next e he =>
      split at he
      · exact absurd h (earlyNeverPassesOrFails facts e he).2
      · cases he
    · exact h
  rw [measuredSome] at hm
  have hg : gate facts.counts f = .belowGate := by
    split at hm
    · cases hm
    · unfold gated at hm
      split at hm
      · cases hm
      · split at hm
        · split at hm <;> cases hm
        · exact hm
  unfold gate at hg
  split at hg
  · next upper =>
    simpa only [failurePart, upperPart, boundWhole, valid, OutcomeRules.failureReadsUpperBound,
      OutcomeRules.upperCountsTimeoutsDetected, OutcomeRules.boundsCountEachTimeoutOnce,
      ↓reduceIte] using upper
  · split at hg <;> cases hg

/-- A gate stays undecided only while the timeouts leave the score on both sides of the threshold. -/
theorem undecidedGateStraddlesThreshold (facts : Facts) (f : Floor) (quiet : early facts = none)
    (complete : facts.counts.incomplete = 0) (whole : facts.shard = false)
    (scored : 0 < valid facts.counts) (h : outcome facts (some f) = .inconclusive) :
    below f facts.counts.detected
        (facts.counts.detected + facts.counts.undetected + facts.counts.timeouts) ∧
      ¬ below f (facts.counts.detected + facts.counts.timeouts)
        (facts.counts.detected + facts.counts.undetected + facts.counts.timeouts) := by
  rw [gateDecides facts f quiet complete whole scored] at h
  unfold gate at h
  split at h
  · cases h
  · next upper =>
    split at h
    · next lower =>
      simp only [failurePart, upperPart, lowerPart, boundWhole, valid,
        OutcomeRules.failureReadsUpperBound, OutcomeRules.upperCountsTimeoutsDetected,
        OutcomeRules.lowerCountsTimeoutsUndetected, OutcomeRules.undecidedReadsLowerBound,
        OutcomeRules.boundsCountEachTimeoutOnce, ↓reduceIte, true_and, Nat.add_zero] at upper lower
      exact ⟨lower, upper⟩
    · cases h

/-- The threshold of a merge, or `none` when the merge refuses its reports. -/
def mergedFloor (requested : Option Floor) (parts : List (Option Floor)) : Option (Option Floor) :=
  match requested with
  | some f => some (some f)
  | none =>
    match parts with
    | [] => some none
    | first :: rest =>
      if rest.all (fun part => decide (part = first)) then some first
      else if OutcomeRules.mergeRefusesOtherFloor then none
      else some none

/-- A merge without its own threshold applies the threshold of every report, or refuses them. -/
theorem mergeKeepsEveryGate (parts : List (Option Floor)) (merged : Option Floor)
    (h : mergedFloor none parts = some merged) : ∀ part ∈ parts, part = merged := by
  cases parts with
  | nil => simp
  | cons first rest =>
    simp only [mergedFloor] at h
    split at h
    · next same =>
      cases h
      intro part member
      rcases List.mem_cons.mp member with here | later
      · exact here
      · simpa using List.all_eq_true.mp same part later
    · simp only [OutcomeRules.mergeRefusesOtherFloor, ↓reduceIte] at h
      cases h

/-- A requested threshold takes precedence over the thresholds of the reports. -/
theorem requestedFloorTakesPrecedence (f : Floor) (parts : List (Option Floor)) :
    mergedFloor (some f) parts = some (some f) :=
  rfl

/-- A merge decides as the whole run because its counts follow from the shards of one inventory.
`conclude` is the shared verdict function followed by the count.
The other facts stay hypotheses because the merge unions the observations of each path. -/
theorem mergeDecidesAsWhole {α : Type} (observations : List α) (width : Nat) (positive : 0 < width)
    (conclude : List α → Counts) (merged whole : Facts) (floor : Option Floor)
    (mergedCounts : merged.counts =
      conclude (Measurement.interleave observations.length width (Measurement.shard observations width)))
    (wholeCounts : whole.counts = conclude observations)
    (sameFacts : merged.interrupted = whole.interrupted ∧ merged.baselineFailed = whole.baselineFailed ∧
      merged.invalidMutant = whole.invalidMutant ∧ merged.problems = whole.problems ∧
      merged.shard = whole.shard ∧ merged.emptyScope = whole.emptyScope) :
    outcome merged floor = outcome whole floor := by
  have counts : merged.counts = whole.counts := by
    rw [mergedCounts, wholeCounts]
    exact Measurement.sameVerdicts observations width positive conclude
  obtain ⟨hi, hb, hv, hp, hs, he⟩ := sameFacts
  have same : merged = whole := by
    cases merged
    cases whole
    simp_all
  rw [same]

theorem earlyOutcomesAreSourceBound : OutcomeRules.earlyOutcomesFirst = true := by
  decide

theorem earlyOutcomeBranchesAreSourceBound : OutcomeRules.earlyOutcomesStopTheRun = true := by
  decide

theorem unfinishedRunsAreSourceBound : OutcomeRules.incompleteIsInconclusive = true := by
  decide

theorem boundDenominatorIsSourceBound : OutcomeRules.boundsCountEachTimeoutOnce = true := by
  decide

theorem lowerBoundIsSourceBound : OutcomeRules.lowerCountsTimeoutsUndetected = true := by
  decide

theorem upperBoundIsSourceBound : OutcomeRules.upperCountsTimeoutsDetected = true := by
  decide

theorem failureGateIsSourceBound : OutcomeRules.failureReadsUpperBound = true := by
  decide

theorem undecidedGateIsSourceBound : OutcomeRules.undecidedReadsLowerBound = true := by
  decide

theorem mergeFloorIsSourceBound : OutcomeRules.mergeRefusesOtherFloor = true := by
  decide

theorem productionOutcomeRulesAreSourceBound :
    OutcomeRules.earlyOutcomesFirst = true ∧ OutcomeRules.earlyOutcomesStopTheRun = true ∧
      OutcomeRules.incompleteIsInconclusive = true ∧ OutcomeRules.boundsCountEachTimeoutOnce = true ∧
      OutcomeRules.lowerCountsTimeoutsUndetected = true ∧ OutcomeRules.upperCountsTimeoutsDetected = true ∧
      OutcomeRules.failureReadsUpperBound = true ∧ OutcomeRules.undecidedReadsLowerBound = true ∧
      OutcomeRules.mergeRefusesOtherFloor = true := by
  decide

end Outcome
