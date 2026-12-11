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

/-! The TAP reader keeps a bounded unfinished line, however a test prints and the pipe cuts its output. -/

/-- The reader of one test: the length of its unfinished line, and whether a line passed the bound. -/
structure TapReader where
  rest : Nat
  overlong : Bool
  deriving DecidableEq, Repr

def tapStart : TapReader := ⟨0, false⟩

/-- One byte as `Tap::feed` reads it, where `true` is a newline: `_take` checks a line when it ends. -/
def lazyStep (bound : Nat) (reader : TapReader) (newline : Bool) : TapReader :=
  if reader.overlong then reader
  else if newline then (if reader.rest > bound then ⟨0, true⟩ else ⟨0, false⟩)
  else ⟨reader.rest + 1, false⟩

/-- One piece of `Tap::feed`: whole lines first, then `_bounded` checks the unfinished line. -/
def feed (bound : Nat) (reader : TapReader) (piece : List Bool) : TapReader :=
  let after := piece.foldl (lazyStep bound) reader
  if after.overlong || Nat.blt bound after.rest then ⟨0, true⟩ else after

/-- The specification: a reader that stops at the first byte that takes a line past the bound. -/
def eagerStep (bound : Nat) (reader : TapReader) (newline : Bool) : TapReader :=
  if reader.overlong then reader
  else if newline then ⟨0, false⟩
  else if reader.rest + 1 > bound then ⟨0, true⟩
  else ⟨reader.rest + 1, false⟩

/-- A reachable reader holds no bytes once overlong, and at most the bound before. -/
def Held (bound : Nat) (reader : TapReader) : Prop :=
  reader = ⟨0, true⟩ ∨ (reader.overlong = false ∧ reader.rest ≤ bound)

private def Tracks (bound : Nat) (lazy eager : TapReader) : Prop :=
  (lazy = ⟨0, true⟩ ∧ eager = ⟨0, true⟩) ∨
    (lazy.overlong = false ∧ lazy.rest > bound ∧ eager = ⟨0, true⟩) ∨
    (lazy.overlong = false ∧ lazy.rest ≤ bound ∧ eager = lazy)

private theorem tracksStep (bound : Nat) (lazy eager : TapReader) (newline : Bool)
    (h : Tracks bound lazy eager) :
    Tracks bound (lazyStep bound lazy newline) (eagerStep bound eager newline) := by
  rcases lazy with ⟨rest, overlong⟩
  rcases h with ⟨hl, he⟩ | ⟨hl, hr, he⟩ | ⟨hl, hr, he⟩
  · cases hl
    subst he
    left
    simp [lazyStep, eagerStep]
  · simp at hl hr
    subst hl
    subst he
    cases newline
    · right; left
      simp [lazyStep, eagerStep]
      omega
    · left
      simp [lazyStep, eagerStep, hr]
  · simp at hl hr
    subst hl
    subst he
    cases newline
    · by_cases hb : rest + 1 > bound
      · right; left
        simp [lazyStep, eagerStep, hb]
      · right; right
        simp [lazyStep, eagerStep, hb]
        omega
    · right; right
      have : ¬ rest > bound := by omega
      simp [lazyStep, eagerStep, this]

private theorem tracksFold (bound : Nat) (piece : List Bool) :
    ∀ lazy eager, Tracks bound lazy eager →
      Tracks bound (piece.foldl (lazyStep bound) lazy) (piece.foldl (eagerStep bound) eager) := by
  induction piece with
  | nil => intro lazy eager h; exact h
  | cons byte rest ih =>
      intro lazy eager h
      exact ih _ _ (tracksStep bound lazy eager byte h)

/-- Within one piece, checking whole lines gives the reader that stops at the first byte past the bound. -/
theorem feedIsEager (bound : Nat) (reader : TapReader) (piece : List Bool) (held : Held bound reader) :
    feed bound reader piece = piece.foldl (eagerStep bound) reader := by
  have start : Tracks bound reader reader := by
    rcases held with h | ⟨ho, hr⟩
    · left; exact ⟨h, h⟩
    · right; right; exact ⟨ho, hr, rfl⟩
  have tracked := tracksFold bound piece reader reader start
  unfold feed
  rcases tracked with ⟨hl, he⟩ | ⟨hl, hr, he⟩ | ⟨hl, hr, he⟩
  · simp [hl, he]
  · have : Nat.blt bound (piece.foldl (lazyStep bound) reader).rest = true := Nat.blt_eq.mpr hr
    simp [hl, this, he]
  · have : Nat.blt bound (piece.foldl (lazyStep bound) reader).rest = false := by
      cases h : Nat.blt bound (piece.foldl (lazyStep bound) reader).rest
      · rfl
      · have := Nat.blt_eq.mp h; omega
    simp [hl, this, he]

theorem eagerStepHeld (bound : Nat) (reader : TapReader) (newline : Bool) (held : Held bound reader) :
    Held bound (eagerStep bound reader newline) := by
  rcases reader with ⟨rest, overlong⟩
  rcases held with h | ⟨ho, hr⟩
  · cases h
    left
    simp [eagerStep]
  · simp at ho hr
    subst ho
    cases newline
    · by_cases hb : rest + 1 > bound
      · left; simp [eagerStep, hb]
      · right; simp [eagerStep, hb]; omega
    · right; simp [eagerStep]

theorem eagerFoldHeld (bound : Nat) (piece : List Bool) :
    ∀ reader, Held bound reader → Held bound (piece.foldl (eagerStep bound) reader) := by
  induction piece with
  | nil => intro reader h; exact h
  | cons byte rest ih =>
      intro reader h
      exact ih _ (eagerStepHeld bound reader byte h)

/-- Feeding the pieces of a stream gives the reader of the whole stream. -/
theorem feedPiecesIsEager (bound : Nat) (pieces : List (List Bool)) :
    ∀ reader, Held bound reader →
      pieces.foldl (feed bound) reader = pieces.flatten.foldl (eagerStep bound) reader := by
  induction pieces with
  | nil => intro reader _; rfl
  | cons piece rest ih =>
      intro reader h
      simp only [List.foldl_cons, List.flatten_cons, List.foldl_append]
      rw [feedIsEager bound reader piece h]
      exact ih _ (eagerFoldHeld bound piece reader h)

theorem startHeld (bound : Nat) : Held bound tapStart := by
  right; simp [tapStart]

/-- Every way to cut one stream into pieces leaves the same reader. -/
theorem tapReaderIsCutIndependent (first second : List (List Bool))
    (sameStream : first.flatten = second.flatten) :
    first.foldl (feed SelfMeasurementMemoryRules.tapHeldBytes) tapStart =
      second.foldl (feed SelfMeasurementMemoryRules.tapHeldBytes) tapStart := by
  rw [feedPiecesIsEager _ first tapStart (startHeld _), feedPiecesIsEager _ second tapStart (startHeld _),
    sameStream]

/-- The unfinished line that the reader keeps never passes the production bound. -/
theorem tapReaderHoldsTheBound (pieces : List (List Bool)) :
    (pieces.foldl (feed SelfMeasurementMemoryRules.tapHeldBytes) tapStart).rest ≤
      SelfMeasurementMemoryRules.tapHeldBytes := by
  rw [feedPiecesIsEager _ pieces tapStart (startHeld _)]
  rcases eagerFoldHeld _ pieces.flatten tapStart (startHeld _) with h | ⟨_, hr⟩
  · rw [h]; exact Nat.zero_le _
  · exact hr

theorem tapReaderIsSourceBound :
    SelfMeasurementMemoryRules.tapCompleteLineBounded = true ∧
      SelfMeasurementMemoryRules.tapReadStopsAtOverlong = true ∧
      SelfMeasurementMemoryRules.tapOverlongIgnoresInput = true ∧
      SelfMeasurementMemoryRules.tapUnfinishedLineBounded = true := by
  decide

theorem tapBlockIsSourceBound : SelfMeasurementMemoryRules.tapBlockBounded = true := by
  decide

theorem poolBuffersAreSourceBound :
    SelfMeasurementMemoryRules.poolKeepsStreamTails = true ∧
      SelfMeasurementMemoryRules.poolReadsBoundedChunks = true ∧
      SelfMeasurementMemoryRules.poolDigestTailBounded = true := by
  decide

theorem overlongTestOverflowIsSourceBound :
    SelfMeasurementMemoryRules.overlongTestEndsAsOverflow = true := by
  decide

/-- The bytes that the pool keeps for one test between reads: two stream tails, the unfinished line,
the open YAML block, and the unfinished digest line. -/
def keptTestBytes : Nat :=
  2 * SelfMeasurementMemoryRules.poolKeptBytes + 2 * SelfMeasurementMemoryRules.tapHeldBytes +
    SelfMeasurementMemoryRules.poolChunkBytes

/-- By default the measurement runs one test fewer than its processors at once,
and the bytes that its tests keep fit its address space. -/
theorem keptTestBytesFitTheAddressSpace :
    0 < SelfMeasurementMemoryRules.tapHeldBytes ∧
      0 < SelfMeasurementMemoryRules.measureProcessors ∧
      SelfMeasurementMemoryRules.measureProcessors * keptTestBytes <
        SelfMeasurementMemoryRules.processAddressSpaceBytes := by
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
