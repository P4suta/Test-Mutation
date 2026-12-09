import Publication

open Publication

example :
    PublicationRules.rejectedCode = 4 ∧
    PublicationRules.ambiguousCode = 5 ∧
    PublicationRules.notSubmittedCode = 6 :=
  providerCodesAreBound

example : PublicationRules.cleanupCodes = [1, 4, 6] := cleanupCodesAreBound

example (control : Control) : (restart control).phase = .idle :=
  restartClearsPermit control

example (control next : Control) (event : Event)
    (step : transition control event = some next) (permitted : next.phase = .permitted) :
    control.state = .claimed ∧ event = .begin ∧ next.state = .attempted :=
  permitOnlyFromRecordedBegin control next event step permitted

example (control sent : Control) (step : transition control .post = some sent) :
    control.phase = .permitted ∧ sent.phase = .posted ∧ transition sent .post = none :=
  onePostPerBegin control sent step

example (control : Control) : transition (restart control) .post = none :=
  restartAdmitsNoPost control

example (control next : Control) (event : Event)
    (attempt : control.state = .attempted) (step : transition (restart control) event = some next) :
    event = .reconcile ∨ event = .publish :=
  restartedAttemptOnlyReconciles control next event attempt step

example (control next : Control) (step : transition control .ambiguous = some next) :
    next.state = .attempted ∧ next.phase = .idle :=
  ambiguousReplyBlocksRetry control next step

example (state : State) (archive : Option Nat) :
    transition ⟨state, .posted, archive⟩ .rejected = some ⟨.rejected, .idle, archive⟩ :=
  rejectedReplyRecovers state archive

example (state : State) (archive : Option Nat) :
    transition ⟨state, .permitted, archive⟩ .unstarted = some ⟨.notSubmitted, .idle, archive⟩ :=
  unstartedRequestRecovers state archive

example (control next : Control) (event : Event) (step : transition control event = some next) :
    control.archive = none ∨ next.archive = control.archive :=
  stagedArchiveIsStable control next event step

example (phase : Phase) (archive : Option Nat) :
    run (restart ⟨.claimed, phase, archive⟩) [.begin, .post, .accepted, .publish] =
      some ⟨.publishedAttempted, .idle, archive⟩ ∧
    run (restart ⟨.rejected, phase, archive⟩) [.cleanup, .begin, .post, .accepted, .publish] =
      some ⟨.publishedAttempted, .idle, archive⟩ ∧
    run (restart ⟨.notSubmitted, phase, archive⟩) [.cleanup, .begin, .post, .accepted, .publish] =
      some ⟨.publishedAttempted, .idle, archive⟩ :=
  retryableStatesPublish phase archive

example (control next : Control) (event : Event)
    (published : control.state = .publishedClaimed ∨ control.state = .publishedAttempted)
    (step : transition (restart control) event = some next) :
    event = .reconcile ∧ next = restart control :=
  publicReleaseIsReadOnly control next event published step

#print axioms Publication.providerCodesAreBound
#print axioms Publication.cleanupCodesAreBound
#print axioms Publication.restartClearsPermit
#print axioms Publication.permitOnlyFromRecordedBegin
#print axioms Publication.onePostPerBegin
#print axioms Publication.restartAdmitsNoPost
#print axioms Publication.restartedAttemptOnlyReconciles
#print axioms Publication.ambiguousReplyBlocksRetry
#print axioms Publication.rejectedReplyRecovers
#print axioms Publication.unstartedRequestRecovers
#print axioms Publication.stagedArchiveIsStable
#print axioms Publication.retryableStatesPublish
#print axioms Publication.publicReleaseIsReadOnly
