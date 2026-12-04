import CacheVerification

open CacheVerification

example (n k sequence i : Nat)
    (hn : 0 < n) (hk : 0 < k) (positive : 0 < sequence)
    (inside : i < n) :
    CacheVerificationRules.boundedRotation = true ∧
      ∃ step, step < rounds n k ∧
        ∃ j, j < k ∧ productionIndex n k sequence step j = i :=
  stableInventoryGenerationCoveredWithinRounds n k sequence i hn hk positive inside

example (state : State) (pending : Pending)
    (sameGeneration : pending.generation = state.generation)
    (token : Token) (ids : List MutantId) :
    beginVerification { state with pending := some pending }
      pending.inventory token ids =
      ⟨{ state with pending := some pending }, pending.evidence⟩ :=
  interruptionReplaysPending state pending sameGeneration token ids

example (state : State) : interrupt state = state :=
  interruptedStateIsUnchanged state

example (state : State) (snapshot : Snapshot) (inventory : Inventory)
    (token : Token) (ids : List MutantId) (result : BeginResult)
    (accepted : beginFromSnapshot state snapshot inventory token ids = some result) :
    snapshot.generation = state.generation :=
  acceptedSnapshotUsesSameGeneration state snapshot inventory token ids result accepted

example (state : State) (snapshot : Snapshot) (inventory : Inventory)
    (token : Token) (ids : List MutantId)
    (stale : snapshot.generation ≠ state.generation) :
    beginFromSnapshot state snapshot inventory token ids = none :=
  staleSnapshotCannotBegin state snapshot inventory token ids stale

example (state : State) (snapshot : Snapshot) (inventory : Inventory)
    (token : Token) (ids : List MutantId)
    (stale : snapshot.generation ≠ state.generation) :
    let result := beginFromSnapshot state snapshot inventory token ids
    beginMayPublish result = false ∧ beginUsesCacheFreeQueue result = true :=
  staleSnapshotCannotPublish state snapshot inventory token ids stale

example (state : State) (pending : Pending) :
    let before := { state with
      generation := pending.generation
      pending := some pending }
    let result := verify before pending.evidence true true false
      pending.generation true
    result.completion = .agreed ∧
      result.state.pending = none ∧
      result.state.reusable = before.reusable :=
  completeAgreementClearsPending state pending

example (state : State) (pending : Pending) (token : Token)
    (ids : List MutantId) :
    let before := { state with
      sequence := pending.sequence
      generation := pending.generation
      pending := some pending }
    let agreement := finishAgreement before pending.evidence true
    let next := beginVerification agreement.state pending.inventory token ids
    next.evidence.sequence = pending.sequence + 1 :=
  nextAcceptedSampleUsesSuccessorSequence state pending token ids

example (state : State) (evidence : Evidence) (nextGeneration : Generation) :
    verify state evidence true false false nextGeneration true = retry state :=
  partialAgreementRetries state evidence nextGeneration

example (state : State) (evidence : Evidence) (nextGeneration : Generation) :
    verify state evidence false false false nextGeneration true = retry state :=
  malformedAgreementRetries state evidence nextGeneration

example (state : State) (evidence : Evidence)
    (nextGeneration : Generation)
    (sameGeneration : state.generation = evidence.generation) :
    let result := verify state evidence true false true nextGeneration true
    result.completion = .invalidated ∧
      result.state.pending = none ∧
      result.state.reusable = false ∧
      result.state.baseline = false :=
  partialMismatchInvalidates state evidence nextGeneration sameGeneration

example (state : State) (evidence : Evidence)
    (nextGeneration : Generation)
    (sameGeneration : state.generation = evidence.generation) :
    let result := verify state evidence false false true nextGeneration true
    result.completion = .invalidated ∧
      result.state.pending = none ∧
      result.state.reusable = false ∧
      result.state.baseline = false :=
  malformedPartialMismatchInvalidates state evidence nextGeneration sameGeneration

example (state : State) (pending : Pending)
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
      mismatch.state.baseline = false :=
  lateSameGenerationMismatchInvalidates state pending nextGeneration

example (state : State) (evidence : Evidence)
    (nextGeneration : Generation)
    (stale : state.generation ≠ evidence.generation) :
    finishAgreement state evidence true = retry state ∧
      finishMismatch state evidence nextGeneration true = retry state :=
  staleGenerationCompletionIsNoOp state evidence nextGeneration stale

example (state : State) (evidence : Evidence)
    (nextGeneration : Generation) :
    (finishAgreement state evidence false).state = state ∧
      (finishMismatch state evidence nextGeneration false).state = state :=
  rollbackIdentity state evidence nextGeneration

example (result : FinishResult) (published : publishes result = true) :
    result.completion = .agreed :=
  publicationRequiresAcceptedAgreement result published

example (state : State) (evidence : Evidence)
    (stale : state.generation ≠ evidence.generation) :
    let result := finishAgreement state evidence true
    result.completion = .retry ∧ usesCacheFreeQueue result = true :=
  staleCompletionRetriesWithoutCache state evidence stale

#print axioms CacheVerification.stableInventoryGenerationCoveredWithinRounds
#print axioms CacheVerification.interruptionReplaysPending
#print axioms CacheVerification.interruptedStateIsUnchanged
#print axioms CacheVerification.acceptedSnapshotUsesSameGeneration
#print axioms CacheVerification.staleSnapshotCannotBegin
#print axioms CacheVerification.staleSnapshotCannotPublish
#print axioms CacheVerification.completeAgreementClearsPending
#print axioms CacheVerification.nextAcceptedSampleUsesSuccessorSequence
#print axioms CacheVerification.partialAgreementRetries
#print axioms CacheVerification.malformedAgreementRetries
#print axioms CacheVerification.partialMismatchInvalidates
#print axioms CacheVerification.malformedPartialMismatchInvalidates
#print axioms CacheVerification.lateSameGenerationMismatchInvalidates
#print axioms CacheVerification.staleGenerationCompletionIsNoOp
#print axioms CacheVerification.rollbackIdentity
#print axioms CacheVerification.publicationRequiresAcceptedAgreement
#print axioms CacheVerification.staleCompletionRetriesWithoutCache
#print axioms CacheVerification.generationCoverageIsSourceBound
#print axioms CacheVerification.snapshotReadIsSourceBound
#print axioms CacheVerification.snapshotBeginIsSourceBound
#print axioms CacheVerification.snapshotRetryIsSourceBound
#print axioms CacheVerification.serializedTransactionIsSourceBound
#print axioms CacheVerification.replayGenerationIsSourceBound
#print axioms CacheVerification.tokenIdentityIsSourceBound
#print axioms CacheVerification.agreementGuardIsSourceBound
#print axioms CacheVerification.mismatchGuardIsSourceBound
#print axioms CacheVerification.atomicRejectionIsSourceBound
#print axioms CacheVerification.rollbackIsSourceBound
#print axioms CacheVerification.interruptionIsSourceBound
#print axioms CacheVerification.observationSetIsSourceBound
#print axioms CacheVerification.completeSampleIsSourceBound
#print axioms CacheVerification.mismatchDominanceIsSourceBound
#print axioms CacheVerification.publicationGateIsSourceBound
#print axioms CacheVerification.staleRetryIsSourceBound
