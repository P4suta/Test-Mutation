import Measurement

open Measurement

example (observations : List α) (width : Nat) (positive : 0 < width)
    (conclude : List α → β) :
    conclude (interleave observations.length width (shard observations width)) =
      conclude observations :=
  sameVerdicts observations width positive conclude

example (width lane row : Nat) (inside : lane < width) :
    (lane + width * row) % width = lane ∧ (lane + width * row) / width = row :=
  shardPosition width lane row inside

example (jobs : Nat) (state : Work) (history : Reachable jobs state) :
    state.single + state.confirming ≤ jobs ∧ state.single + 2 * state.confirming ≤ 2 * jobs :=
  preparedBound jobs state history

example : Reachable 2 ⟨0, 2⟩ := twoConfirmations

example (pid limit : Int) (valid : child pid limit) :
    2 ≤ waitTarget pid ∧ waitTarget pid ≤ limit ∧ -limit ≤ groupTarget pid ∧ groupTarget pid ≤ -2 :=
  specificProcessTargets pid limit valid

#print axioms Measurement.sameVerdicts
#print axioms Measurement.shardPosition
#print axioms Measurement.preparedBound
#print axioms Measurement.twoConfirmations
#print axioms Measurement.specificProcessTargets
