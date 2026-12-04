import Std
import CacheVerificationRules

namespace CacheVerification

open CacheVerificationRules

abbrev Token := Nat
abbrev Generation := Nat
abbrev Inventory := Nat
abbrev MutantId := Nat

def rounds (n k : Nat) : Nat :=
  if n = 0 then 0 else 1 + (n - 1) / k

def rotationOffset (n k sequence : Nat) : Nat :=
  (((sequence - 1) % n) * k) % n

def productionIndex (n k sequence step j : Nat) : Nat :=
  (((((sequence + step - 1) % n) * k) % n) + j) % n

def sampleIndex (n k offset step j : Nat) : Nat :=
  (offset + step * k + j) % n

private theorem mulModLeft (a b n : Nat) :
    (a % n * b) % n = (a * b) % n := by
  rw [Nat.mul_mod a b n, Nat.mul_mod (a % n) b n, Nat.mod_mod]

private theorem addModLeft (a b n : Nat) :
    (a % n + b) % n = (a + b) % n := by
  rw [Nat.add_mod a b n, Nat.add_mod (a % n) b n, Nat.mod_mod]

private theorem productionIndexEq (n k sequence step j : Nat)
    (positive : 0 < sequence) :
    productionIndex n k sequence step j =
      sampleIndex n k (rotationOffset n k sequence) step j := by
  have epoch : sequence + step - 1 = (sequence - 1) + step := by omega
  rw [productionIndex, rotationOffset, sampleIndex, epoch]
  rw [mulModLeft ((sequence - 1) + step) k n]
  rw [addModLeft (((sequence - 1) + step) * k) j n]
  rw [mulModLeft (sequence - 1) k n]
  rw [show ((sequence - 1) * k) % n + step * k + j =
      ((sequence - 1) * k) % n + (step * k + j) by omega]
  rw [addModLeft ((sequence - 1) * k) (step * k + j) n]
  simp only [Nat.add_mul, Nat.add_assoc]

private theorem roundsBound (n k : Nat) (hn : 0 < n) (hk : 0 < k) :
    n ≤ rounds n k * k := by
  have split := Nat.mod_add_div (n - 1) k
  have rem := Nat.mod_lt (n - 1) hk
  have comm : k * ((n - 1) / k) = ((n - 1) / k) * k := Nat.mul_comm _ _
  simp [rounds, Nat.ne_of_gt hn, Nat.add_mul]
  omega

private theorem ringDistance (n offset i : Nat)
    (ho : offset < n) (hi : i < n) :
    ∃ d, d < n ∧ (offset + d) % n = i := by
  by_cases h : offset ≤ i
  · refine ⟨i - offset, by omega, ?_⟩
    have sum : offset + (i - offset) = i := by omega
    rw [sum, Nat.mod_eq_of_lt hi]
  · refine ⟨n - offset + i, by omega, ?_⟩
    have sum : offset + (n - offset + i) = n + i := by omega
    rw [sum, Nat.add_mod]
    simp [Nat.mod_eq_of_lt hi]

private theorem arbitraryOffsetCoverage
    (n k offset i : Nat) (hn : 0 < n) (hk : 0 < k)
    (ho : offset < n) (hi : i < n) :
    ∃ step, step < rounds n k ∧
      ∃ j, j < k ∧ sampleIndex n k offset step j = i := by
  obtain ⟨d, hd, target⟩ := ringDistance n offset i ho hi
  have capacity := roundsBound n k hn hk
  have dCapacity : d < rounds n k * k := by omega
  have stepBound : d / k < rounds n k :=
    (Nat.div_lt_iff_lt_mul hk).2 dCapacity
  have jBound : d % k < k := Nat.mod_lt d hk
  refine ⟨d / k, stepBound, d % k, jBound, ?_⟩
  have split := Nat.mod_add_div d k
  have comm : k * (d / k) = (d / k) * k := Nat.mul_comm _ _
  have sum : offset + d / k * k + d % k = offset + d := by omega
  simpa only [sampleIndex, sum] using target

theorem stableInventoryGenerationCoveredWithinRounds
    (n k sequence i : Nat)
    (hn : 0 < n) (hk : 0 < k) (positive : 0 < sequence)
    (inside : i < n) :
    boundedRotation = true ∧
      ∃ step, step < rounds n k ∧
        ∃ j, j < k ∧ productionIndex n k sequence step j = i := by
  constructor
  · simp [boundedRotation]
  · have offsetBound : rotationOffset n k sequence < n := Nat.mod_lt _ hn
    obtain ⟨step, stepBound, j, jBound, found⟩ :=
      arbitraryOffsetCoverage n k (rotationOffset n k sequence) i
        hn hk offsetBound inside
    refine ⟨step, stepBound, j, jBound, ?_⟩
    rw [productionIndexEq n k sequence step j positive]
    exact found

structure Evidence where
  sequence : Nat
  token : Token
  generation : Generation
  ids : List MutantId
  deriving DecidableEq

structure Pending extends Evidence where
  inventory : Inventory
  deriving DecidableEq

structure State where
  sequence : Nat
  generation : Generation
  pending : Option Pending
  reusable : Bool
  baseline : Bool
  deriving DecidableEq

structure Snapshot where
  generation : Generation
  deriving DecidableEq

structure BeginResult where
  state : State
  evidence : Evidence
  deriving DecidableEq

def Pending.evidence (pending : Pending) : Evidence :=
  ⟨pending.sequence, pending.token, pending.generation, pending.ids⟩

def freshBegin (state : State) (inventory : Inventory)
    (token : Token) (ids : List MutantId) : BeginResult :=
  let sequence := state.sequence + 1
  let evidence : Evidence := ⟨sequence, token, state.generation, ids⟩
  let pending : Pending := { evidence with inventory }
  ⟨{ state with sequence, pending := some pending }, evidence⟩

def beginVerification (state : State) (inventory : Inventory)
    (token : Token) (ids : List MutantId) : BeginResult :=
  match state.pending with
  | some pending =>
      if pending.inventory == inventory &&
          pending.generation == state.generation
      then ⟨state, pending.evidence⟩
      else freshBegin state inventory token ids
  | none => freshBegin state inventory token ids

def beginFromSnapshot (state : State) (snapshot : Snapshot)
    (inventory : Inventory) (token : Token)
    (ids : List MutantId) : Option BeginResult :=
  if snapshot.generation == state.generation then
    some (beginVerification state inventory token ids)
  else none

def beginMayPublish : Option BeginResult → Bool
  | some _ => true
  | none => false

def beginUsesCacheFreeQueue : Option BeginResult → Bool
  | some _ => false
  | none => true

def interrupt (state : State) : State := state

inductive Completion where
  | retry
  | agreed
  | invalidated
  deriving DecidableEq

structure FinishResult where
  state : State
  completion : Completion
  deriving DecidableEq

def retry (state : State) : FinishResult := ⟨state, .retry⟩

def commitTransition (before after : State) (completion : Completion)
    (committed : Bool) : FinishResult :=
  if committed then ⟨after, completion⟩ else retry before

def sameEvidence (pending : Pending) (evidence : Evidence) : Bool :=
  pending.sequence == evidence.sequence &&
    pending.token == evidence.token &&
    pending.generation == evidence.generation

def finishAgreement (state : State) (evidence : Evidence)
    (committed : Bool) : FinishResult :=
  if state.generation == evidence.generation then
    match state.pending with
    | some pending =>
        if sameEvidence pending evidence then
          commitTransition state { state with pending := none }
            .agreed committed
        else retry state
    | none => retry state
  else retry state

def finishMismatch (state : State) (evidence : Evidence)
    (nextGeneration : Generation) (committed : Bool) : FinishResult :=
  if state.generation == evidence.generation then
    commitTransition state
      { state with
        generation := nextGeneration
        pending := none
        reusable := false
        baseline := false }
      .invalidated committed
  else retry state

def verify (state : State) (evidence : Evidence)
    (wellFormed complete mismatchFound : Bool)
    (nextGeneration : Generation) (committed : Bool) : FinishResult :=
  if mismatchFound then
    finishMismatch state evidence nextGeneration committed
  else if !wellFormed then retry state
  else if !complete then retry state
  else finishAgreement state evidence committed

def publishes (result : FinishResult) : Bool :=
  result.completion == .agreed

def usesCacheFreeQueue (result : FinishResult) : Bool :=
  result.completion != .agreed

theorem interruptionReplaysPending (state : State) (pending : Pending)
    (sameGeneration : pending.generation = state.generation)
    (token : Token) (ids : List MutantId) :
    beginVerification { state with pending := some pending }
      pending.inventory token ids =
      ⟨{ state with pending := some pending }, pending.evidence⟩ := by
  simp [beginVerification, sameGeneration]

theorem acceptedSnapshotUsesSameGeneration (state : State)
    (snapshot : Snapshot) (inventory : Inventory) (token : Token)
    (ids : List MutantId) (result : BeginResult)
    (accepted : beginFromSnapshot state snapshot inventory token ids = some result) :
    snapshot.generation = state.generation := by
  simp [beginFromSnapshot] at accepted
  exact accepted.1

theorem staleSnapshotCannotBegin (state : State) (snapshot : Snapshot)
    (inventory : Inventory) (token : Token) (ids : List MutantId)
    (stale : snapshot.generation ≠ state.generation) :
    beginFromSnapshot state snapshot inventory token ids = none := by
  simp [beginFromSnapshot, stale]

theorem staleSnapshotCannotPublish (state : State) (snapshot : Snapshot)
    (inventory : Inventory) (token : Token) (ids : List MutantId)
    (stale : snapshot.generation ≠ state.generation) :
    let result := beginFromSnapshot state snapshot inventory token ids
    beginMayPublish result = false ∧ beginUsesCacheFreeQueue result = true := by
  simp [beginFromSnapshot, stale, beginMayPublish, beginUsesCacheFreeQueue]

theorem interruptedStateIsUnchanged (state : State) :
    interrupt state = state := rfl

theorem completeAgreementClearsPending (state : State)
    (pending : Pending) :
    let before := { state with
      generation := pending.generation
      pending := some pending }
    let result := verify before pending.evidence true true false
      pending.generation true
    result.completion = .agreed ∧
      result.state.pending = none ∧
      result.state.reusable = before.reusable := by
  simp [verify, finishAgreement, Pending.evidence, sameEvidence,
    commitTransition]

theorem nextAcceptedSampleUsesSuccessorSequence (state : State)
    (pending : Pending) (token : Token) (ids : List MutantId) :
    let before := { state with
      sequence := pending.sequence
      generation := pending.generation
      pending := some pending }
    let agreement := finishAgreement before pending.evidence true
    let next := beginVerification agreement.state pending.inventory token ids
    next.evidence.sequence = pending.sequence + 1 := by
  simp [finishAgreement, beginVerification, freshBegin,
    Pending.evidence, sameEvidence, commitTransition]

theorem partialAgreementRetries (state : State) (evidence : Evidence)
    (nextGeneration : Generation) :
    verify state evidence true false false nextGeneration true = retry state := by
  simp [verify]

theorem malformedAgreementRetries (state : State) (evidence : Evidence)
    (nextGeneration : Generation) :
    verify state evidence false false false nextGeneration true = retry state := by
  simp [verify]

theorem partialMismatchInvalidates (state : State)
    (evidence : Evidence) (nextGeneration : Generation)
    (sameGeneration : state.generation = evidence.generation) :
    let result := verify state evidence true false true nextGeneration true
    result.completion = .invalidated ∧
      result.state.pending = none ∧
      result.state.reusable = false ∧
      result.state.baseline = false := by
  simp [verify, finishMismatch, sameGeneration, commitTransition]

theorem malformedPartialMismatchInvalidates (state : State)
    (evidence : Evidence) (nextGeneration : Generation)
    (sameGeneration : state.generation = evidence.generation) :
    let result := verify state evidence false false true nextGeneration true
    result.completion = .invalidated ∧
      result.state.pending = none ∧
      result.state.reusable = false ∧
      result.state.baseline = false := by
  simp [verify, finishMismatch, sameGeneration, commitTransition]

theorem lateSameGenerationMismatchInvalidates
    (state : State) (pending : Pending)
    (nextGeneration : Generation) :
    let before := { state with
      generation := pending.generation
      pending := some pending
      reusable := true
      baseline := true }
    let agreement := finishAgreement before pending.evidence true
    let mismatch := finishMismatch agreement.state pending.evidence
      nextGeneration true
    mismatch.completion = .invalidated ∧
      mismatch.state.pending = none ∧
      mismatch.state.reusable = false ∧
      mismatch.state.baseline = false := by
  simp [finishAgreement, finishMismatch, Pending.evidence,
    sameEvidence, commitTransition]

theorem staleGenerationCompletionIsNoOp (state : State)
    (evidence : Evidence) (nextGeneration : Generation)
    (stale : state.generation ≠ evidence.generation) :
    finishAgreement state evidence true = retry state ∧
      finishMismatch state evidence nextGeneration true = retry state := by
  simp [finishAgreement, finishMismatch, stale]

theorem rollbackIdentity (state : State) (evidence : Evidence)
    (nextGeneration : Generation) :
    (finishAgreement state evidence false).state = state ∧
      (finishMismatch state evidence nextGeneration false).state = state := by
  constructor
  · cases h : state.pending <;>
      simp [finishAgreement, h, commitTransition, retry]
  · simp [finishMismatch, commitTransition, retry]

theorem publicationRequiresAcceptedAgreement (result : FinishResult)
    (published : publishes result = true) :
    result.completion = .agreed := by
  simpa [publishes] using published

theorem staleCompletionRetriesWithoutCache (state : State)
    (evidence : Evidence) (stale : state.generation ≠ evidence.generation) :
    let result := finishAgreement state evidence true
    result.completion = .retry ∧ usesCacheFreeQueue result = true := by
  simp [finishAgreement, stale, usesCacheFreeQueue, retry]

theorem generationCoverageIsSourceBound :
    generationCoversReusableContent = true := by
  simp [generationCoversReusableContent]

theorem snapshotReadIsSourceBound :
    recordsAndGenerationShareSnapshot = true := by
  simp [recordsAndGenerationShareSnapshot]

theorem snapshotBeginIsSourceBound :
    beginRequiresSnapshotGeneration = true := by
  simp [beginRequiresSnapshotGeneration]

theorem snapshotRetryIsSourceBound :
    staleSnapshotRetriesWithoutCache = true := by
  simp [staleSnapshotRetriesWithoutCache]

theorem serializedTransactionIsSourceBound :
    verificationUsesSerializedTransaction = true := by
  simp [verificationUsesSerializedTransaction]

theorem replayGenerationIsSourceBound :
    pendingReplayRequiresGeneration = true := by
  simp [pendingReplayRequiresGeneration]

theorem tokenIdentityIsSourceBound :
    tokenBindsInventoryGenerationSequence = true := by
  simp [tokenBindsInventoryGenerationSequence]

theorem agreementGuardIsSourceBound :
    agreementRequiresCurrentPending = true := by
  simp [agreementRequiresCurrentPending]

theorem mismatchGuardIsSourceBound :
    mismatchRequiresCurrentGeneration = true := by
  simp [mismatchRequiresCurrentGeneration]

theorem atomicRejectionIsSourceBound : rejectionIsAtomic = true := by
  simp [rejectionIsAtomic]

theorem rollbackIsSourceBound : rollbackRestoresState = true := by
  simp [rollbackRestoresState]

theorem interruptionIsSourceBound : interruptionPrecedesCompletion = true := by
  simp [interruptionPrecedesCompletion]

theorem observationSetIsSourceBound : observationSetValidated = true := by
  simp [observationSetValidated]

theorem completeSampleIsSourceBound : completeSampleRequired = true := by
  simp [completeSampleRequired]

theorem mismatchDominanceIsSourceBound : mismatchDominatesMalformed = true := by
  simp [mismatchDominatesMalformed]

theorem publicationGateIsSourceBound :
    CacheVerificationRules.publicationRequiresAcceptedAgreement = true := by
  simp [CacheVerificationRules.publicationRequiresAcceptedAgreement]

theorem staleRetryIsSourceBound :
    CacheVerificationRules.staleCompletionRetriesWithoutCache = true := by
  simp [CacheVerificationRules.staleCompletionRetriesWithoutCache]

end CacheVerification
