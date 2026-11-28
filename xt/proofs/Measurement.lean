import Std

namespace Measurement

def shard (xs : List α) (width lane row : Nat) : Option α :=
  if lane < width then xs[lane + width * row]? else none

def interleave (count width : Nat) (read : Nat → Nat → Option α) : List α :=
  (List.range count).filterMap fun i => read (i % width) (i / width)

theorem shardPosition (width lane row : Nat) (inside : lane < width) :
    (lane + width * row) % width = lane ∧ (lane + width * row) / width = row := by
  have positive : 0 < width := Nat.zero_lt_of_lt inside
  simp [Nat.mod_eq_of_lt inside, Nat.add_mul_div_left _ _ positive, Nat.div_eq_of_lt inside]

private theorem readAll (xs : List α) :
    (List.range xs.length).filterMap (fun i => xs[i]?) = xs := by
  induction xs with
  | nil => rfl
  | cons a xs ih =>
    simp [List.range_succ_eq_map, List.filterMap_map, Function.comp_def, ih]

theorem sameVerdicts (xs : List α) (width : Nat) (positive : 0 < width)
    (conclude : List α → β) :
    conclude (interleave xs.length width (shard xs width)) = conclude xs := by
  apply congrArg conclude
  simpa [interleave, shard, Nat.mod_lt _ positive, Nat.mod_add_div] using readAll xs

end Measurement
