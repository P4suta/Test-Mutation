import Publication

open Publication

example :
    PublicationRules.rejectedCode = 4 ∧
    PublicationRules.ambiguousCode = 5 ∧
    PublicationRules.notSubmittedCode = 6 :=
  providerCodesAreBound

example : PublicationRules.cleanupCodes = [1, 4, 6] := cleanupCodesAreBound

example :
    PublicationRules.durableRetryStates = true ∧
    PublicationRules.claimedResumesSubmission = true ∧
    PublicationRules.attemptedReconciles = true ∧
    PublicationRules.ambiguousReconciles = true ∧
    PublicationRules.publicReleaseReconciles = true :=
  sourceTransitionsAreBound

example (control : Control) : (restart control).submitPermit = false :=
  restartClearsPermit control

example : transition (restart ⟨.claimed, false⟩) .begin = some ⟨.attempted, true⟩ :=
  cancelledClaimCanBegin

example : transition ⟨.attempted, true⟩ .post = some ⟨.attempted, false⟩ :=
  postConsumesPermit

example :
    transition ⟨.attempted, false⟩ .ambiguous = some ⟨.attempted, false⟩ ∧
    transition ⟨.attempted, false⟩ .post = none :=
  ambiguousBlocksAnotherPost

example :
    transition ⟨.attempted, false⟩ .rejected = some ⟨.rejected, false⟩ ∧
    transition ⟨.rejected, false⟩ .cleanup = some ⟨.claimed, false⟩ :=
  rejectedOutcomeRecovers

example :
    transition ⟨.attempted, false⟩ .notSubmitted = some ⟨.notSubmitted, false⟩ ∧
    transition ⟨.notSubmitted, false⟩ .cleanup = some ⟨.claimed, false⟩ :=
  notSubmittedOutcomeRecovers

example :
    transition (restart ⟨.publishedAttempted, false⟩) .post = none ∧
    transition (restart ⟨.publishedAttempted, false⟩) .reconcile =
      some ⟨.publishedAttempted, false⟩ :=
  publicReleaseIsReadOnly

#print axioms Publication.providerCodesAreBound
#print axioms Publication.cleanupCodesAreBound
#print axioms Publication.sourceTransitionsAreBound
#print axioms Publication.restartClearsPermit
#print axioms Publication.cancelledClaimCanBegin
#print axioms Publication.postConsumesPermit
#print axioms Publication.ambiguousBlocksAnotherPost
#print axioms Publication.rejectedOutcomeRecovers
#print axioms Publication.notSubmittedOutcomeRecovers
#print axioms Publication.publicReleaseIsReadOnly
