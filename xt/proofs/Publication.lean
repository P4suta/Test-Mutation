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

-- A run keeps its submission permit and the provider reply in memory, so a restart forgets both.
inductive Phase where
  | idle
  | permitted
  | posted
  deriving DecidableEq, Repr

structure Control where
  state : State
  phase : Phase
  archive : Option Nat
  deriving DecidableEq, Repr

inductive Event where
  | stage (digest : Nat)
  | claim
  | begin
  | post
  | unstarted
  | accepted
  | ambiguous
  | rejected
  | notSubmitted
  | cleanup
  | publish
  | reconcile
  deriving DecidableEq, Repr

def restart (control : Control) : Control := { control with phase := .idle }

-- The workflow removes the attempt only for exit codes in its cleanup cases.
def outcome (code : Nat) (retry : State) (archive : Option Nat) : Control :=
  if code ∈ PublicationRules.cleanupCodes then ⟨retry, .idle, archive⟩ else ⟨.attempted, .idle, archive⟩

def beginFrom (reconciles : Bool) (archive : Option Nat) : Option Control :=
  if reconciles then none else some ⟨.attempted, .permitted, archive⟩

def cleanupFrom (archive : Option Nat) : Option Control :=
  if PublicationRules.durableRetryStates then some ⟨.claimed, .idle, archive⟩ else none

def transition : Control → Event → Option Control
  | ⟨.empty, _, none⟩, .stage digest => some ⟨.staged, .idle, some digest⟩
  | ⟨.staged, _, archive⟩, .claim => some ⟨.claimed, .idle, archive⟩
  | ⟨.claimed, .idle, archive⟩, .begin =>
      if PublicationRules.claimedResumesSubmission then
        some ⟨if PublicationRules.durableAttemptBeforePost then .attempted else .claimed, .permitted, archive⟩
      else none
  | ⟨.attempted, .idle, archive⟩, .begin => beginFrom PublicationRules.attemptedReconciles archive
  | ⟨.publishedClaimed, .idle, archive⟩, .begin => beginFrom PublicationRules.publicReleaseReconciles archive
  | ⟨.publishedAttempted, .idle, archive⟩, .begin => beginFrom PublicationRules.publicReleaseReconciles archive
  | ⟨state, .permitted, archive⟩, .post => some ⟨state, .posted, archive⟩
  | ⟨_, .permitted, archive⟩, .unstarted =>
      some (outcome
        (if PublicationRules.unstartedRequestIsNotSubmitted then PublicationRules.notSubmittedCode
         else PublicationRules.ambiguousCode)
        .notSubmitted archive)
  | ⟨_, .permitted, archive⟩, .notSubmitted => some (outcome PublicationRules.notSubmittedCode .notSubmitted archive)
  | ⟨_, .permitted, archive⟩, .accepted => some ⟨.attempted, .idle, archive⟩
  | ⟨_, .posted, archive⟩, .accepted => some ⟨.attempted, .idle, archive⟩
  | ⟨_, .posted, archive⟩, .ambiguous => some (outcome PublicationRules.ambiguousCode .notSubmitted archive)
  | ⟨_, .posted, archive⟩, .rejected => some (outcome PublicationRules.rejectedCode .rejected archive)
  | ⟨.attempted, .idle, archive⟩, .rejected =>
      if PublicationRules.retryNeedsProviderOutcome then none else some ⟨.rejected, .idle, archive⟩
  | ⟨.rejected, _, archive⟩, .cleanup => cleanupFrom archive
  | ⟨.notSubmitted, _, archive⟩, .cleanup => cleanupFrom archive
  | ⟨.claimed, .idle, archive⟩, .publish => some ⟨.publishedClaimed, .idle, archive⟩
  | ⟨.attempted, .idle, archive⟩, .publish => some ⟨.publishedAttempted, .idle, archive⟩
  | ⟨.attempted, .idle, archive⟩, .reconcile => some ⟨.attempted, .idle, archive⟩
  | ⟨.publishedClaimed, _, archive⟩, .reconcile => some ⟨.publishedClaimed, .idle, archive⟩
  | ⟨.publishedAttempted, _, archive⟩, .reconcile => some ⟨.publishedAttempted, .idle, archive⟩
  | _, _ => none

def run : Control → List Event → Option Control
  | control, [] => some control
  | control, event :: events => (transition control event).bind (run · events)

-- Every proof unfolds the same definitions, so one script checks the production rules and each counterexample.
attribute [local simp] restart outcome beginFrom cleanupFrom transition run
  PublicationRules.rejectedCode PublicationRules.ambiguousCode PublicationRules.notSubmittedCode
  PublicationRules.cleanupCodes PublicationRules.durableAttemptBeforePost
  PublicationRules.claimedResumesSubmission PublicationRules.attemptedReconciles
  PublicationRules.publicReleaseReconciles PublicationRules.retryNeedsProviderOutcome
  PublicationRules.unstartedRequestIsNotSubmitted PublicationRules.durableRetryStates

theorem providerCodesAreBound :
    PublicationRules.rejectedCode = 4 ∧
    PublicationRules.ambiguousCode = 5 ∧
    PublicationRules.notSubmittedCode = 6 := by
  decide

theorem cleanupCodesAreBound : PublicationRules.cleanupCodes = [1, 4, 6] := by
  decide

theorem restartClearsPermit (control : Control) : (restart control).phase = .idle := rfl

-- Only the begin step of a claimed release grants the one request, and it records the attempt first.
theorem permitOnlyFromRecordedBegin (control next : Control) (event : Event)
    (step : transition control event = some next) (permitted : next.phase = .permitted) :
    control.state = .claimed ∧ event = .begin ∧ next.state = .attempted := by
  rcases control with ⟨state, phase, archive⟩
  cases state <;> cases phase <;> cases archive <;> cases event <;> simp at step <;>
    subst step <;> simp_all

-- A request consumes the permit, so a second request needs another recorded begin.
theorem onePostPerBegin (control sent : Control) (step : transition control .post = some sent) :
    control.phase = .permitted ∧ sent.phase = .posted ∧ transition sent .post = none := by
  rcases control with ⟨state, phase, archive⟩
  cases phase <;> simp at step <;> subst step <;> simp

theorem restartAdmitsNoPost (control : Control) : transition (restart control) .post = none := by
  rcases control with ⟨state, phase, archive⟩
  cases state <;> simp

-- A restarted attempt has lost any provider reply, so it can only reconcile or publish.
theorem restartedAttemptOnlyReconciles (control next : Control) (event : Event)
    (attempt : control.state = .attempted) (step : transition (restart control) event = some next) :
    event = .reconcile ∨ event = .publish := by
  rcases control with ⟨state, phase, archive⟩
  subst attempt
  cases archive <;> cases event <;> simp at step ⊢

theorem ambiguousReplyBlocksRetry (control next : Control) (step : transition control .ambiguous = some next) :
    next.state = .attempted ∧ next.phase = .idle := by
  rcases control with ⟨state, phase, archive⟩
  cases phase <;> simp at step <;> subst step <;> simp

theorem rejectedReplyRecovers (state : State) (archive : Option Nat) :
    transition ⟨state, .posted, archive⟩ .rejected = some ⟨.rejected, .idle, archive⟩ := by
  cases state <;> simp

theorem unstartedRequestRecovers (state : State) (archive : Option Nat) :
    transition ⟨state, .permitted, archive⟩ .unstarted = some ⟨.notSubmitted, .idle, archive⟩ := by
  cases state <;> simp

-- Staging fixes the archive digest, and no later step replaces it.
theorem stagedArchiveIsStable (control next : Control) (event : Event)
    (step : transition control event = some next) :
    control.archive = none ∨ next.archive = control.archive := by
  rcases control with ⟨state, phase, archive⟩
  cases archive
  · exact Or.inl rfl
  · right
    cases state <;> cases phase <;> cases event <;> simp at step <;>
      (try split at step) <;> (try split at step) <;> simp_all <;>
      first
        | (subst step; rfl)
        | (obtain ⟨_, rfl⟩ := step; rfl)

theorem retryableStatesPublish (phase : Phase) (archive : Option Nat) :
    run (restart ⟨.claimed, phase, archive⟩) [.begin, .post, .accepted, .publish] =
      some ⟨.publishedAttempted, .idle, archive⟩ ∧
    run (restart ⟨.rejected, phase, archive⟩) [.cleanup, .begin, .post, .accepted, .publish] =
      some ⟨.publishedAttempted, .idle, archive⟩ ∧
    run (restart ⟨.notSubmitted, phase, archive⟩) [.cleanup, .begin, .post, .accepted, .publish] =
      some ⟨.publishedAttempted, .idle, archive⟩ := by
  simp

theorem publicReleaseIsReadOnly (control next : Control) (event : Event)
    (published : control.state = .publishedClaimed ∨ control.state = .publishedAttempted)
    (step : transition (restart control) event = some next) :
    event = .reconcile ∧ next = restart control := by
  rcases control with ⟨state, phase, archive⟩
  rcases published with published | published <;> subst published <;>
    cases archive <;> cases event <;> simp at step ⊢ <;> exact step.symm

end Publication
