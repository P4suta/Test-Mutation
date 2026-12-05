import PublicationRules

namespace Publication

inductive State where
  | empty
  | staged
  | claimed
  | attempted
  | rejected
  | notSubmitted
  | publishedClaimed
  | publishedAttempted
  deriving DecidableEq, Repr

structure Control where
  state : State
  submitPermit : Bool
  deriving DecidableEq, Repr

inductive Event where
  | stage
  | claim
  | begin
  | post
  | accepted
  | ambiguous
  | rejected
  | notSubmitted
  | cleanup
  | publish
  | reconcile
  deriving DecidableEq, Repr

def restart (control : Control) : Control := ⟨control.state, false⟩

def transition : Control → Event → Option Control
  | ⟨.empty, _⟩, .stage => some ⟨.staged, false⟩
  | ⟨.staged, _⟩, .claim => some ⟨.claimed, false⟩
  | ⟨.claimed, false⟩, .begin => some ⟨.attempted, true⟩
  | ⟨.attempted, true⟩, .post => some ⟨.attempted, false⟩
  | ⟨.attempted, _⟩, .accepted => some ⟨.attempted, false⟩
  | ⟨.attempted, _⟩, .ambiguous => some ⟨.attempted, false⟩
  | ⟨.attempted, _⟩, .rejected => some ⟨.rejected, false⟩
  | ⟨.attempted, _⟩, .notSubmitted => some ⟨.notSubmitted, false⟩
  | ⟨.rejected, _⟩, .cleanup => some ⟨.claimed, false⟩
  | ⟨.notSubmitted, _⟩, .cleanup => some ⟨.claimed, false⟩
  | ⟨.claimed, _⟩, .publish => some ⟨.publishedClaimed, false⟩
  | ⟨.attempted, _⟩, .publish => some ⟨.publishedAttempted, false⟩
  | ⟨.attempted, _⟩, .reconcile => some ⟨.attempted, false⟩
  | ⟨.publishedClaimed, _⟩, .reconcile => some ⟨.publishedClaimed, false⟩
  | ⟨.publishedAttempted, _⟩, .reconcile => some ⟨.publishedAttempted, false⟩
  | _, _ => none

theorem providerCodesAreBound :
    PublicationRules.rejectedCode = 4 ∧
    PublicationRules.ambiguousCode = 5 ∧
    PublicationRules.notSubmittedCode = 6 := by
  decide

theorem cleanupCodesAreBound : PublicationRules.cleanupCodes = [1, 4, 6] := rfl

theorem sourceTransitionsAreBound :
    PublicationRules.durableRetryStates = true ∧
    PublicationRules.claimedResumesSubmission = true ∧
    PublicationRules.attemptedReconciles = true ∧
    PublicationRules.ambiguousReconciles = true ∧
    PublicationRules.publicReleaseReconciles = true := by
  decide

theorem restartClearsPermit (control : Control) : (restart control).submitPermit = false := rfl

theorem cancelledClaimCanBegin :
    transition (restart ⟨.claimed, false⟩) .begin = some ⟨.attempted, true⟩ := rfl

theorem postConsumesPermit :
    transition ⟨.attempted, true⟩ .post = some ⟨.attempted, false⟩ := rfl

theorem ambiguousBlocksAnotherPost :
    transition ⟨.attempted, false⟩ .ambiguous = some ⟨.attempted, false⟩ ∧
    transition ⟨.attempted, false⟩ .post = none := by
  decide

theorem rejectedOutcomeRecovers :
    transition ⟨.attempted, false⟩ .rejected = some ⟨.rejected, false⟩ ∧
    transition ⟨.rejected, false⟩ .cleanup = some ⟨.claimed, false⟩ := by
  decide

theorem notSubmittedOutcomeRecovers :
    transition ⟨.attempted, false⟩ .notSubmitted = some ⟨.notSubmitted, false⟩ ∧
    transition ⟨.notSubmitted, false⟩ .cleanup = some ⟨.claimed, false⟩ := by
  decide

theorem publicReleaseIsReadOnly :
    transition (restart ⟨.publishedAttempted, false⟩) .post = none ∧
    transition (restart ⟨.publishedAttempted, false⟩) .reconcile =
      some ⟨.publishedAttempted, false⟩ := by
  decide

end Publication
