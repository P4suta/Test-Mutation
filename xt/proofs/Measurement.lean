import Std
import Rules

namespace Measurement

def shard (xs : List α) (width lane row : Nat) : Option α :=
  let position := lane + width * row
  if lane < width ∧ selected position width (lane + 1) then xs[position]? else none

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
  simpa [interleave, shard, selected, Nat.mod_lt _ positive, Nat.mod_add_div] using readAll xs

structure Work where
  single : Nat
  confirming : Nat

inductive Step (jobs : Nat) : Work → Work → Prop where
  | admit (s c : Nat) (fits : room (s + c) jobs) : Step jobs ⟨s, c⟩ ⟨s + 1, c⟩
  | confirm (s c : Nat) : Step jobs ⟨s + 1, c⟩ ⟨s, c + 1⟩
  | reset (s c : Nat) : Step jobs ⟨s, c + 1⟩ ⟨s + 1, c⟩
  | keep (state : Work) : Step jobs state state
  | publishSingle (s c : Nat) : Step jobs ⟨s + 1, c⟩ ⟨s, c⟩
  | publishRepeat (s c : Nat) : Step jobs ⟨s, c + 1⟩ ⟨s, c⟩
  | interrupt (state : Work) : Step jobs state ⟨0, 0⟩

inductive Reachable (jobs : Nat) : Work → Prop where
  | empty : Reachable jobs ⟨0, 0⟩
  | next {before after : Work} :
      Reachable jobs before → Step jobs before after → Reachable jobs after

theorem preparedBound (jobs : Nat) (state : Work) (history : Reachable jobs state) :
    state.single + state.confirming ≤ jobs ∧ state.single + 2 * state.confirming ≤ 2 * jobs := by
  induction history with
  | empty => simp
  | next _ transition ih =>
    cases transition <;> simp_all [room] <;> omega

theorem twoConfirmations : Reachable 2 ⟨0, 2⟩ :=
  Reachable.empty
    |>.next (.admit 0 0 (by simp [room]))
    |>.next (.admit 1 0 (by simp [room]))
    |>.next (.confirm 1 0)
    |>.next (.confirm 0 1)

theorem specificProcessTargets (pid limit : Int) (valid : child pid limit) :
    2 ≤ waitTarget pid ∧ waitTarget pid ≤ limit ∧ -limit ≤ groupTarget pid ∧ groupTarget pid ≤ -2 := by
  simp only [child] at valid
  simp only [waitTarget, groupTarget]
  omega

end Measurement
