import PatternFlagCore
import PatternFlagRules

/-!
A flag of a match reaches its result only through the leaves of its pattern.
A flag that no leaf reads leaves every end of every subpattern unchanged, so the mutant that removes it is equivalent.
The production tables decide which leaves read a flag, and the theorems below hold for those tables.
-/

namespace PatternFlags

open PatternFlagCore

/-- The production rule for one leaf: a flag reads a leaf whose spelling stands in the reader table of the flag. -/
def reads (l : Leaf) : Flag → Bool
  | .multiline => PatternFlagRules.lineReaders.contains l.spelling
  | .singleLine => PatternFlagRules.anyReaders.contains l.spelling

/-- The production rule for a pattern: no leaf reads the flag. -/
def unread (f : Flag) (p : Pattern) : Bool :=
  p.leaves.all fun l => !reads l f

/-- The token kinds that the model holds as the arrangement of its leaves. -/
def modeledTokens : List String := ["Comment", "Delimiter", "Greediness", "Quantifier", "Structure", "Whitespace"]
def modeledGroups : List String := ["Assertion", "BranchReset", "NamedCapture", "Subexpression"]
def modeledOperators : List String := ["-", "^", "|"]
def modeledControls : List String := ["\\E", "\\Q"]

/-- Every class and assertion in the production tables is a leaf of the model with the same spelling. -/
theorem knownSpellingsHaveLeaves :
    PatternFlagRules.classes.all (fun s => (classLeaf s).map Leaf.spelling == some s) = true ∧
    PatternFlagRules.assertions.all (fun s => (assertionLeaf s).map Leaf.spelling == some s) = true := by
  decide

/-- Every token that the production rule passes over as arrangement is one that the model builds patterns from. -/
theorem arrangementsAreModeled :
    PatternFlagRules.arrangingTokens.all modeledTokens.contains = true ∧
    PatternFlagRules.arrangingGroups.all modeledGroups.contains = true ∧
    PatternFlagRules.arrangingOperators.all modeledOperators.contains = true ∧
    PatternFlagRules.arrangingControls.all modeledControls.contains = true := by
  decide

/-- A leaf that doesn't read a flag takes the same step without it. -/
theorem unreadLeafKeepsStep (A : Alphabet) (l : Leaf) (f : Flag) (unread : reads l f = false)
    (flags : Flags) (s : List Char) (i : Nat) :
    l.step A flags s i = l.step A (flags.drop f) s i := by
  cases f <;> cases l <;> first
    | (simp [reads, Leaf.spelling, PatternFlagRules.lineReaders, PatternFlagRules.anyReaders] at unread; done)
    | simp [Leaf.step, Flags.drop]

private theorem unreadOf {f : Flag} {p q : Pattern} (h : unread f p = true)
    (inside : ∀ l ∈ q.leaves, l ∈ p.leaves) : unread f q = true := by
  simp only [unread, List.all_eq_true] at h ⊢
  exact fun l member => h l (inside l member)

private theorem leafOf {f : Flag} {p : Pattern} {l : Leaf} (h : unread f p = true) (inside : l ∈ p.leaves) :
    reads l f = false := by
  simp only [unread, List.all_eq_true] at h
  simpa using h l inside

private theorem anyCongr {α : Type} (xs : List α) (p q : α → Bool) (same : ∀ x ∈ xs, p x = q x) :
    xs.any p = xs.any q := by
  induction xs with
  | nil => rfl
  | cons x xs ih =>
    simp only [List.any_cons]
    rw [same x (by simp), ih (fun y member => same y (by simp [member]))]

/-- Removing a flag that no leaf reads leaves every end of every match unchanged. -/
theorem unreadFlagKeepsEnds (A : Alphabet) (f : Flag) (flags : Flags) (s : List Char) (fuel : Nat) :
    ∀ (p : Pattern) (i : Nat), unread f p = true →
      ends A flags s fuel p i = ends A (flags.drop f) s fuel p i := by
  induction fuel with
  | zero => intro p i _; simp [ends]
  | succ fuel ih =>
    intro p i h
    have sub : ∀ q : Pattern, (∀ l ∈ q.leaves, l ∈ p.leaves) →
        ends A flags s fuel q = ends A (flags.drop f) s fuel q :=
      fun q inside => funext fun j => ih q j (unreadOf h inside)
    cases p with
    | leaf l =>
      simp only [ends]
      rw [unreadLeafKeepsStep A l f (leafOf h (by simp [Pattern.leaves])) flags s i]
    | oneOf negated members =>
      have same : members.any (fun m => (m.step A flags s i).isSome) =
          members.any (fun m => (m.step A (flags.drop f) s i).isSome) :=
        anyCongr members _ _ fun m inside => by
          rw [unreadLeafKeepsStep A m f (leafOf h (by simpa [Pattern.leaves] using inside)) flags s i]
      simp only [ends, same]
    | empty => simp [ends]
    | seq a b =>
      simp only [ends, sub a (fun l m => by simp [Pattern.leaves, m]),
        sub b (fun l m => by simp [Pattern.leaves, m])]
    | alt a b =>
      simp only [ends, sub a (fun l m => by simp [Pattern.leaves, m]),
        sub b (fun l m => by simp [Pattern.leaves, m])]
    | star a =>
      simp only [ends, sub a (fun l m => by simpa [Pattern.leaves] using m), sub (.star a) (fun _ m => m)]
    | lazyStar a =>
      simp only [ends, sub a (fun l m => by simpa [Pattern.leaves] using m), sub (.lazyStar a) (fun _ m => m)]
    | atomic a => simp only [ends, sub a (fun l m => by simpa [Pattern.leaves] using m)]
    | ahead a => simp only [ends, sub a (fun l m => by simpa [Pattern.leaves] using m)]
    | notAhead a => simp only [ends, sub a (fun l m => by simpa [Pattern.leaves] using m)]
    | behind a => simp only [ends, sub a (fun l m => by simpa [Pattern.leaves] using m)]
    | notBehind a => simp only [ends, sub a (fun l m => by simpa [Pattern.leaves] using m)]

/-- The first end that a match finds stays the same without a flag that no leaf reads. -/
theorem unreadFlagKeepsMatch (A : Alphabet) (f : Flag) (flags : Flags) (s : List Char) (fuel : Nat)
    (p : Pattern) (i : Nat) (h : unread f p = true) :
    (ends A flags s fuel p i).head? = (ends A (flags.drop f) s fuel p i).head? := by
  rw [unreadFlagKeepsEnds A f flags s fuel p i h]

/-- The flag `m` looks up the table of line readers, and the flag `s` the table of any-character readers. -/
theorem readersByFlagIsSourceBound : PatternFlagRules.readersByFlag = true := by decide

/-- A class or an assertion has its spelling only when its table holds it, and every other token the rule knows has none. -/
theorem spellingsComeFromTheTablesIsSourceBound : PatternFlagRules.spellingsComeFromTheTables = true := by decide

/-- The rule reads every token of the pattern part alone, and a token that it doesn't know makes the pattern read every flag. -/
theorem unreadChecksEveryTokenIsSourceBound : PatternFlagRules.unreadChecksEveryToken = true := by decide

/-- A pattern that escapes a delimiter other than a slash reads every flag, since perl drops the backslash. -/
theorem escapedDelimiterReadsEveryFlagIsSourceBound : PatternFlagRules.escapedDelimiterReadsEveryFlag = true := by decide

/-- A group or an inline modifier that sets `m` or `s`, or resets them, makes the pattern read every flag. -/
theorem lineFlagModifierReadsEveryFlagIsSourceBound : PatternFlagRules.lineFlagModifierReadsEveryFlag = true := by decide

/-- A `qr` object shows its flags when it becomes a string, so the analysis finds none of them unread. -/
theorem regexpObjectsKeepFlagsIsSourceBound : PatternFlagRules.regexpObjectsKeepFlags = true := by decide

/-- The analysis marks a flag unread exactly when the rule finds it unread. -/
theorem flagFactFollowsTheRuleIsSourceBound : PatternFlagRules.flagFactFollowsTheRule = true := by decide

/-- The mutator skips a flag that the analysis marks unread, and removes every other flag. -/
theorem unreadFlagYieldsNoMutantIsSourceBound : PatternFlagRules.unreadFlagYieldsNoMutant = true := by decide

/-- Every flag that production skips is one whose removal leaves every match unchanged in the model. -/
theorem productionPatternFlagRulesAreSourceBound :
    PatternFlagRules.classes.all (fun s => (classLeaf s).map Leaf.spelling == some s) = true ∧
    PatternFlagRules.assertions.all (fun s => (assertionLeaf s).map Leaf.spelling == some s) = true ∧
    PatternFlagRules.arrangingTokens.all modeledTokens.contains = true ∧
    PatternFlagRules.arrangingGroups.all modeledGroups.contains = true ∧
    PatternFlagRules.arrangingOperators.all modeledOperators.contains = true ∧
    PatternFlagRules.arrangingControls.all modeledControls.contains = true ∧
    PatternFlagRules.readersByFlag = true ∧
    PatternFlagRules.spellingsComeFromTheTables = true ∧
    PatternFlagRules.unreadChecksEveryToken = true ∧
    PatternFlagRules.escapedDelimiterReadsEveryFlag = true ∧
    PatternFlagRules.lineFlagModifierReadsEveryFlag = true ∧
    PatternFlagRules.regexpObjectsKeepFlags = true ∧
    PatternFlagRules.flagFactFollowsTheRule = true ∧
    PatternFlagRules.unreadFlagYieldsNoMutant = true := by
  decide

end PatternFlags
