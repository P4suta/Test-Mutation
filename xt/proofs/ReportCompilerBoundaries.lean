import Std
import ReportCompilerBoundaryRules

namespace ReportCompilerBoundaries

inductive LockOutcome where
  | acquired
  | busy
  | failed
  deriving DecidableEq, Repr

theorem lockOutcomeExhaustive (outcome : LockOutcome) :
    outcome = .acquired ∨ outcome = .busy ∨ outcome = .failed := by
  cases outcome <;> simp

structure PublicationLock where
  issued : Bool
  exclusive : Bool
  live : Bool
  ownsDirectory : Bool
  bindingMatches : Bool
  issuerMatches : Bool
  deriving DecidableEq, Repr

def authorized (lock : PublicationLock) : Bool :=
  lock.issued && lock.exclusive && lock.live && lock.ownsDirectory &&
    lock.bindingMatches && lock.issuerMatches

def validLock : PublicationLock := ⟨true, true, true, true, true, true⟩

inductive PrimaryFault where
  | none
  | prepare
  | install
  deriving DecidableEq, Repr

inductive RollbackFault where
  | none
  | failed
  deriving DecidableEq, Repr

inductive PostCommitCleanupFault where
  | none
  | failed
  deriving DecidableEq, Repr

inductive TransactionOutcome where
  | committed
  | unchanged
  | indeterminate
  deriving DecidableEq, Repr

structure Generation where
  json : Nat
  html : Nat
  receipt : Nat
  deriving DecidableEq, Repr

inductive PublicationPhase where
  | stableOld
  | jsonInstalled
  | htmlInstalled
  | stableNew
  deriving DecidableEq, Repr

def visibleAt (phase : PublicationPhase) (previous staged : Generation) : Generation :=
  match phase with
  | .stableOld => previous
  | .jsonInstalled => ⟨staged.json, previous.html, previous.receipt⟩
  | .htmlInstalled => ⟨staged.json, staged.html, previous.receipt⟩
  | .stableNew => staged

structure ReaderLock where
  issued : Bool
  live : Bool
  identityMatches : Bool
  issuerMatches : Bool
  writerExcluded : Bool
  deriving DecidableEq, Repr

def readerAuthorized (lock : ReaderLock) : Bool :=
  lock.issued && lock.live && lock.identityMatches && lock.issuerMatches && lock.writerExcluded

def validReaderLock : ReaderLock := ⟨true, true, true, true, true⟩

def lockedReaderObservation (lock : ReaderLock) (phase : PublicationPhase)
    (previous staged : Generation) : Option Generation :=
  if readerAuthorized lock then
    match phase with
    | .stableOld => some (visibleAt phase previous staged)
    | .stableNew => some (visibleAt phase previous staged)
    | .jsonInstalled => none
    | .htmlInstalled => none
  else none

theorem lockedReaderObservesOneGeneration (lock : ReaderLock) (phase : PublicationPhase)
    (previous staged observed : Generation)
    (seen : lockedReaderObservation lock phase previous staged = some observed) :
    observed = previous ∨ observed = staged := by
  cases lock with
  | mk issued live identityMatches issuerMatches writerExcluded =>
      cases issued <;> cases live <;> cases identityMatches <;> cases issuerMatches <;>
        cases writerExcluded <;> cases phase <;>
          simp [lockedReaderObservation, readerAuthorized, visibleAt] at seen ⊢
      · exact Or.inl seen.symm
      · exact Or.inr seen.symm

theorem intermediateRenameCannotBeObserved (lock : ReaderLock) (previous staged : Generation) :
    lockedReaderObservation lock .jsonInstalled previous staged = none ∧
      lockedReaderObservation lock .htmlInstalled previous staged = none := by
  cases lock with
  | mk issued live identityMatches issuerMatches writerExcluded =>
      cases issued <;> cases live <;> cases identityMatches <;> cases issuerMatches <;>
        cases writerExcluded <;> simp [lockedReaderObservation, readerAuthorized]

theorem identityMismatchCannotObserve (issued live issuerMatches writerExcluded : Bool)
    (phase : PublicationPhase) (previous staged : Generation) :
    lockedReaderObservation ⟨issued, live, false, issuerMatches, writerExcluded⟩
      phase previous staged = none := by
  simp [lockedReaderObservation, readerAuthorized]

theorem forkedCapabilityCannotObserve (issued live identityMatches writerExcluded : Bool)
    (phase : PublicationPhase) (previous staged : Generation) :
    lockedReaderObservation ⟨issued, live, identityMatches, false, writerExcluded⟩
      phase previous staged = none := by
  simp [lockedReaderObservation, readerAuthorized]

inductive PublishedState where
  | coherent (generation : Generation)
  | indeterminate
  deriving DecidableEq, Repr

structure TransactionResult where
  outcome : TransactionOutcome
  state : PublishedState
  primaryFailed : Bool
  rollbackFailed : Bool
  cleanupFailed : Bool
  deriving DecidableEq, Repr

def cleanupFaultPresent : PostCommitCleanupFault → Bool
  | .none => false
  | .failed => true

def unchanged (previous : Generation) : TransactionResult :=
  ⟨.unchanged, .coherent previous, false, false, false⟩

def publish (outcome : LockOutcome) (lock : PublicationLock) (primary : PrimaryFault)
    (rollback : RollbackFault) (cleanup : PostCommitCleanupFault)
    (previous staged : Generation) : TransactionResult :=
  match outcome with
  | .acquired =>
      if authorized lock then
        match primary, rollback with
        | .none, _ =>
            ⟨.committed, .coherent staged, false, false, cleanupFaultPresent cleanup⟩
        | .prepare, _ =>
            ⟨.unchanged, .coherent previous, true, false, false⟩
        | .install, .none =>
            ⟨.unchanged, .coherent previous, true, false, false⟩
        | .install, .failed =>
            ⟨.indeterminate, .indeterminate, true, true, false⟩
      else unchanged previous
  | .busy => unchanged previous
  | .failed => unchanged previous

theorem successfulPublicationIff (outcome : LockOutcome) (lock : PublicationLock)
    (primary : PrimaryFault)
    (rollback : RollbackFault) (cleanup : PostCommitCleanupFault)
    (previous staged : Generation) :
    (publish outcome lock primary rollback cleanup previous staged).outcome = .committed ↔
      outcome = .acquired ∧ authorized lock = true ∧ primary = .none := by
  cases outcome <;>
    cases lock with
    | mk issued exclusive live ownsDirectory bindingMatches issuerMatches =>
      cases issued <;> cases exclusive <;> cases live <;> cases ownsDirectory <;>
        cases bindingMatches <;> cases issuerMatches <;> cases primary <;> cases rollback <;>
          cases cleanup <;> simp [publish, authorized, unchanged]

theorem unavailableLockPreservesGeneration (outcome : LockOutcome) (lock : PublicationLock)
    (primary : PrimaryFault) (rollback : RollbackFault)
    (cleanup : PostCommitCleanupFault) (previous staged : Generation)
    (unavailable : outcome = .busy ∨ outcome = .failed) :
    publish outcome lock primary rollback cleanup previous staged = unchanged previous := by
  rcases unavailable with busy | failed
  · subst busy
    simp [publish]
  · subst failed
    simp [publish]

theorem unauthorizedLockCannotPublish (outcome : LockOutcome) (lock : PublicationLock)
    (primary : PrimaryFault) (rollback : RollbackFault)
    (cleanup : PostCommitCleanupFault) (previous staged : Generation)
    (unauthorized : authorized lock = false) :
    publish outcome lock primary rollback cleanup previous staged = unchanged previous := by
  cases outcome <;> simp [publish, unauthorized]

theorem logicalBindingMismatchCannotPublish (outcome : LockOutcome) (lock : PublicationLock)
    (primary : PrimaryFault) (rollback : RollbackFault)
    (cleanup : PostCommitCleanupFault) (previous staged : Generation)
    (mismatch : lock.bindingMatches = false) :
    publish outcome lock primary rollback cleanup previous staged = unchanged previous := by
  apply unauthorizedLockCannotPublish
  cases lock with
  | mk issued exclusive live ownsDirectory bindingMatches issuerMatches =>
      simp_all [authorized]

theorem completedPublicationIsOneGeneration (previous staged : Generation) :
    publish .acquired validLock .none .none .none previous staged =
      ⟨.committed, .coherent staged, false, false, false⟩ := by
  rfl

theorem postCommitCleanupPreservesCommittedGeneration (previous staged : Generation) :
    publish .acquired validLock .none .none .failed previous staged =
      ⟨.committed, .coherent staged, false, false, true⟩ := by
  rfl

theorem recoveredPrimaryFailureIsUnchanged (previous staged : Generation) :
    publish .acquired validLock .install .none .none previous staged =
      ⟨.unchanged, .coherent previous, true, false, false⟩ := by
  rfl

theorem unrecoveredRollbackIsIndeterminate (previous staged : Generation) :
    publish .acquired validLock .install .failed .none previous staged =
      ⟨.indeterminate, .indeterminate, true, true, false⟩ := by
  rfl

theorem failureRolesRemainDistinct (previous staged : Generation) :
    let recovered := publish .acquired validLock .install .none .none previous staged
    let unrecovered := publish .acquired validLock .install .failed .none previous staged
    let cleanup := publish .acquired validLock .none .none .failed previous staged
    recovered.primaryFailed = true ∧ recovered.rollbackFailed = false ∧
      unrecovered.primaryFailed = true ∧ unrecovered.rollbackFailed = true ∧
      cleanup.primaryFailed = false ∧ cleanup.cleanupFailed = true := by
  simp [publish, cleanupFaultPresent, authorized, validLock]

/-!
The publisher marks its directory before the first rename and removes the mark after a commit or a complete rollback.
A reader that honors the mark refuses every state in between, including the state of a stopped publisher.
A commit keeps an earlier mark while the directory holds a report that the commit leaves,
since that report may come from the unfinished publication.
A report that resolves to the mark stops the publication, since removing the mark would remove that report.
-/

structure MarkedDirectory where
  installed : Nat
  marked : Bool
  /-- The directory holds a report that the publication leaves and that may come from an unfinished one. -/
  leftover : Bool
  deriving DecidableEq, Repr

inductive PublicationStep where
  | mark
  | install
  | restore
  | unmark
  deriving DecidableEq, Repr

def applyPublicationStep (directory : MarkedDirectory) : PublicationStep → MarkedDirectory
  | .mark => { directory with marked := true }
  | .install => { directory with installed := directory.installed + 1 }
  | .restore => { directory with installed := directory.installed - 1 }
  | .unmark => { directory with marked := false }

def runSteps (directory : MarkedDirectory) (steps : List PublicationStep) : MarkedDirectory :=
  steps.foldl applyPublicationStep directory

/-- The directory before a publication, with the mark of an earlier unfinished one and a report it leaves. -/
def startDirectory (earlier left : Bool) : MarkedDirectory :=
  ⟨0, earlier, earlier && left⟩

def markingSteps : List PublicationStep :=
  if ReportCompilerBoundaryRules.publicationMarksBeforeInstall then [.mark] else []

/-- A commit removes the mark unless an earlier mark stands beside a report that the commit leaves. -/
def commitUnmarkSteps (earlier left : Bool) : List PublicationStep :=
  if ReportCompilerBoundaryRules.commitKeepsUnfinishedMark && earlier && left then [] else [.unmark]

/-- A report that resolves to the mark disappears with the mark. -/
def committedSteps (count : Nat) (earlier left aliased : Bool) : List PublicationStep :=
  if aliased && ReportCompilerBoundaryRules.reportsNeverReplaceTheMark then []
  else
    let lost := if aliased then (commitUnmarkSteps earlier left).map (fun _ => PublicationStep.restore) else []
    if ReportCompilerBoundaryRules.commitUnmarksAfterInstall then
      markingSteps ++ List.replicate count .install ++ commitUnmarkSteps earlier left ++ lost
    else
      markingSteps ++ commitUnmarkSteps earlier left ++ List.replicate count .install ++ lost

/-- A rollback after `done` installations; the mark of an earlier unfinished publication stays. -/
def recoveredSteps (done : Nat) (earlier : Bool) : List PublicationStep :=
  if ReportCompilerBoundaryRules.rollbackUnmarksAfterRestore then
    markingSteps ++ List.replicate done .install ++ List.replicate done .restore ++
      (if earlier then [] else [.unmark])
  else
    markingSteps ++ List.replicate done .install ++ (if earlier then [] else [.unmark]) ++
      List.replicate done .restore

inductive MarkedObservation where
  | previous
  | staged
  | mixed
  | refused
  deriving DecidableEq, Repr

def markedReaderObservation (lock : ReaderLock) (count : Nat) (directory : MarkedDirectory) :
    MarkedObservation :=
  if readerAuthorized lock then
    if ReportCompilerBoundaryRules.lockedReadersRefuseIncompletePublication && directory.marked then .refused
    else if directory.leftover then .mixed
    else if directory.installed = 0 then .previous
    else if directory.installed = count then .staged
    else .mixed
  else .refused

theorem runStepsAppend (directory : MarkedDirectory) (first second : List PublicationStep) :
    runSteps directory (first ++ second) = runSteps (runSteps directory first) second := by
  simp [runSteps, List.foldl_append]

theorem runInstalls (directory : MarkedDirectory) (count : Nat) :
    runSteps directory (List.replicate count .install) =
      { directory with installed := directory.installed + count } := by
  induction count generalizing directory with
  | zero => simp [runSteps]
  | succ count ih =>
      rw [List.replicate_succ]
      simp only [runSteps, List.foldl_cons] at ih ⊢
      rw [ih]
      simp [applyPublicationStep] <;> omega

theorem runRestores (directory : MarkedDirectory) (count : Nat) :
    runSteps directory (List.replicate count .restore) =
      { directory with installed := directory.installed - count } := by
  induction count generalizing directory with
  | zero => simp [runSteps]
  | succ count ih =>
      rw [List.replicate_succ]
      simp only [runSteps, List.foldl_cons] at ih ⊢
      rw [ih]
      simp [applyPublicationStep] <;> omega

theorem markKeptWithoutUnmark (directory : MarkedDirectory) (steps : List PublicationStep)
    (kept : PublicationStep.unmark ∉ steps) (marked : directory.marked = true) :
    (runSteps directory steps).marked = true := by
  induction steps generalizing directory with
  | nil => simpa [runSteps] using marked
  | cons step rest ih =>
      simp only [List.mem_cons, not_or] at kept
      have next : (applyPublicationStep directory step).marked = true := by
        cases step <;> simp_all [applyPublicationStep]
      simpa [runSteps, List.foldl_cons] using ih (applyPublicationStep directory step) kept.2 next

theorem clearDirectoryNeverMixed (lock : ReaderLock) (count : Nat) (directory : MarkedDirectory)
    (clear : directory.installed = 0) (kept : directory.leftover = false) :
    markedReaderObservation lock count directory ≠ .mixed := by
  unfold markedReaderObservation
  split <;> (try split) <;> simp_all

theorem markedDirectoryNeverMixed (lock : ReaderLock) (count : Nat) (directory : MarkedDirectory)
    (refuses : ReportCompilerBoundaryRules.lockedReadersRefuseIncompletePublication = true)
    (marked : directory.marked = true) : markedReaderObservation lock count directory ≠ .mixed := by
  unfold markedReaderObservation
  split <;> simp_all

theorem startNeverMixed (lock : ReaderLock) (count : Nat) (earlier left : Bool)
    (refuses : ReportCompilerBoundaryRules.lockedReadersRefuseIncompletePublication = true) :
    markedReaderObservation lock count (startDirectory earlier left) ≠ .mixed := by
  cases earlier
  · exact clearDirectoryNeverMixed lock count _ rfl (by simp [startDirectory])
  · exact markedDirectoryNeverMixed lock count _ refuses rfl

/--
A run that marks first and unmarks only as its last step shows a reader a refusal, its start, or its end.
-/
theorem markedPrefixNeverMixed (lock : ReaderLock) (count : Nat) (directory : MarkedDirectory)
    (body finish : List PublicationStep) (prefixLength : Nat)
    (refuses : ReportCompilerBoundaryRules.lockedReadersRefuseIncompletePublication = true)
    (bodyKeeps : PublicationStep.unmark ∉ body) (finishShape : finish = [] ∨ finish = [.unmark])
    (startClear : markedReaderObservation lock count directory ≠ .mixed)
    (endClear : markedReaderObservation lock count
      (runSteps directory ([PublicationStep.mark] ++ body ++ finish)) ≠ .mixed) :
    markedReaderObservation lock count
      (runSteps directory (([PublicationStep.mark] ++ body ++ finish).take prefixLength)) ≠ .mixed := by
  by_cases short : prefixLength ≤ body.length + 1
  · rw [List.take_append_of_le_length (by simpa using short)]
    cases prefixLength with
    | zero => simpa [runSteps] using startClear
    | succ length =>
        have taken : ([PublicationStep.mark] ++ body).take (length + 1) =
            PublicationStep.mark :: body.take length := by
          simp
        rw [taken]
        apply markedDirectoryNeverMixed lock count _ refuses
        have kept : PublicationStep.unmark ∉ body.take length :=
          fun inside => bodyKeeps (List.mem_of_mem_take inside)
        simpa [runSteps, List.foldl_cons] using
          markKeptWithoutUnmark (applyPublicationStep directory .mark) (body.take length) kept rfl
  · have whole : ([PublicationStep.mark] ++ body ++ finish).length ≤ prefixLength := by
      rcases finishShape with empty | single <;> simp_all <;> omega
    rw [List.take_of_length_le whole]
    exact endClear

/-- A publication whose report resolves to the mark takes no step. -/
theorem reportOnTheMarkStopsPublication (count : Nat) (earlier left : Bool) :
    committedSteps count earlier left true = [] := by
  simp [committedSteps, ReportCompilerBoundaryRules.reportsNeverReplaceTheMark]

theorem committedPublicationNeverShowsMixedReports (lock : ReaderLock) (count prefixLength : Nat)
    (earlier left aliased : Bool) :
    markedReaderObservation lock count
      (runSteps (startDirectory earlier left) ((committedSteps count earlier left aliased).take prefixLength)) ≠
        .mixed := by
  have refuses : ReportCompilerBoundaryRules.lockedReadersRefuseIncompletePublication = true := by
    simp [ReportCompilerBoundaryRules.lockedReadersRefuseIncompletePublication]
  cases aliased
  · have steps : committedSteps count earlier left false =
        [PublicationStep.mark] ++ List.replicate count .install ++ commitUnmarkSteps earlier left := by
      simp [committedSteps, markingSteps, ReportCompilerBoundaryRules.publicationMarksBeforeInstall,
        ReportCompilerBoundaryRules.commitUnmarksAfterInstall]
    rw [steps]
    apply markedPrefixNeverMixed lock count _ _ _ prefixLength refuses
    · simp
    · unfold commitUnmarkSteps
      split <;> simp
    · exact startNeverMixed lock count earlier left refuses
    · rw [runStepsAppend, runStepsAppend, runInstalls]
      cases earlier <;> cases left <;>
        simp [commitUnmarkSteps, ReportCompilerBoundaryRules.commitKeepsUnfinishedMark, runSteps,
          applyPublicationStep, startDirectory, markedReaderObservation, refuses] <;>
        split <;> (try split) <;> simp_all
  · have stopped : committedSteps count earlier left true = [] := by
      simp [committedSteps, ReportCompilerBoundaryRules.reportsNeverReplaceTheMark]
    rw [stopped]
    simpa [runSteps] using startNeverMixed lock count earlier left refuses

theorem recoveredPublicationNeverShowsMixedReports (lock : ReaderLock) (count done prefixLength : Nat)
    (earlier left : Bool) :
    markedReaderObservation lock count
      (runSteps (startDirectory earlier left) ((recoveredSteps done earlier).take prefixLength)) ≠ .mixed := by
  have refuses : ReportCompilerBoundaryRules.lockedReadersRefuseIncompletePublication = true := by
    simp [ReportCompilerBoundaryRules.lockedReadersRefuseIncompletePublication]
  have steps : recoveredSteps done earlier =
      [PublicationStep.mark] ++ (List.replicate done .install ++ List.replicate done .restore) ++
        (if earlier then [] else [.unmark]) := by
    simp [recoveredSteps, markingSteps, ReportCompilerBoundaryRules.publicationMarksBeforeInstall,
      ReportCompilerBoundaryRules.rollbackUnmarksAfterRestore]
  rw [steps]
  apply markedPrefixNeverMixed lock count _ _ _ prefixLength refuses
  · simp
  · cases earlier <;> simp
  · exact startNeverMixed lock count earlier left refuses
  · rw [runStepsAppend, runStepsAppend, runStepsAppend, runInstalls, runRestores]
    cases earlier
    · apply clearDirectoryNeverMixed <;> simp [runSteps, applyPublicationStep, startDirectory]
    · apply markedDirectoryNeverMixed lock count _ refuses
      simp [runSteps, applyPublicationStep]

theorem finishedPublicationShowsStagedReports (count : Nat) (earlier left : Bool) (nonempty : 0 < count)
    (replaced : earlier = false ∨ left = false) :
    markedReaderObservation validReaderLock count
      (runSteps (startDirectory earlier left) (committedSteps count earlier left false)) = .staged := by
  have positive : count ≠ 0 := by omega
  have unmarks : commitUnmarkSteps earlier left = [.unmark] := by
    rcases replaced with chosen | chosen <;> simp [commitUnmarkSteps, chosen]
  have kept : (earlier && left) = false := by
    rcases replaced with chosen | chosen <;> simp [chosen]
  have steps : committedSteps count earlier left false =
      [PublicationStep.mark] ++ List.replicate count .install ++ commitUnmarkSteps earlier left := by
    simp [committedSteps, markingSteps, ReportCompilerBoundaryRules.publicationMarksBeforeInstall,
      ReportCompilerBoundaryRules.commitUnmarksAfterInstall]
  rw [steps, unmarks, runStepsAppend, runStepsAppend, runInstalls]
  simp [runSteps, applyPublicationStep, markedReaderObservation, readerAuthorized, validReaderLock,
    startDirectory, kept, positive]

/-- A commit beside a report that it leaves keeps the mark of an earlier unfinished publication. -/
theorem earlierMarkSurvivesPartialCommit (count : Nat) :
    markedReaderObservation validReaderLock count
      (runSteps (startDirectory true true) (committedSteps count true true false)) = .refused := by
  have steps : committedSteps count true true false =
      [PublicationStep.mark] ++ List.replicate count .install ++ commitUnmarkSteps true true := by
    simp [committedSteps, markingSteps, ReportCompilerBoundaryRules.publicationMarksBeforeInstall,
      ReportCompilerBoundaryRules.commitUnmarksAfterInstall]
  rw [steps, runStepsAppend, runStepsAppend, runInstalls]
  simp [commitUnmarkSteps, ReportCompilerBoundaryRules.commitKeepsUnfinishedMark, runSteps,
    applyPublicationStep, markedReaderObservation, readerAuthorized, validReaderLock, startDirectory,
    ReportCompilerBoundaryRules.lockedReadersRefuseIncompletePublication]

theorem recoveredPublicationShowsPreviousReports (count done : Nat) :
    markedReaderObservation validReaderLock count
      (runSteps (startDirectory false false) (recoveredSteps done false)) = .previous := by
  have steps : recoveredSteps done false =
      [PublicationStep.mark] ++ List.replicate done .install ++ List.replicate done .restore ++ [.unmark] := by
    simp [recoveredSteps, markingSteps, ReportCompilerBoundaryRules.publicationMarksBeforeInstall,
      ReportCompilerBoundaryRules.rollbackUnmarksAfterRestore]
  rw [steps, runStepsAppend, runStepsAppend, runStepsAppend, runInstalls, runRestores]
  simp [runSteps, applyPublicationStep, markedReaderObservation, readerAuthorized, validReaderLock,
    startDirectory]

theorem earlierMarkSurvivesRecovery (count done : Nat) (left : Bool) :
    markedReaderObservation validReaderLock count
      (runSteps (startDirectory true left) (recoveredSteps done true)) = .refused := by
  have steps : recoveredSteps done true =
      [PublicationStep.mark] ++ List.replicate done .install ++ List.replicate done .restore := by
    simp [recoveredSteps, markingSteps, ReportCompilerBoundaryRules.publicationMarksBeforeInstall,
      ReportCompilerBoundaryRules.rollbackUnmarksAfterRestore]
  rw [steps, runStepsAppend, runStepsAppend, runInstalls, runRestores]
  simp [runSteps, applyPublicationStep, markedReaderObservation, readerAuthorized, validReaderLock,
    startDirectory, ReportCompilerBoundaryRules.lockedReadersRefuseIncompletePublication]

theorem opaquePublicationCapabilityIsSourceBound :
    ReportCompilerBoundaryRules.opaquePublicationCapability = true := by
  simp [ReportCompilerBoundaryRules.opaquePublicationCapability]

theorem issuedPublicationCapabilityIsSourceBound :
    ReportCompilerBoundaryRules.issuedPublicationCapability = true := by
  simp [ReportCompilerBoundaryRules.issuedPublicationCapability]

theorem livePublicationCapabilityIsSourceBound :
    ReportCompilerBoundaryRules.livePublicationCapability = true := by
  simp [ReportCompilerBoundaryRules.livePublicationCapability]

theorem exclusivePublicationCapabilityIsSourceBound :
    ReportCompilerBoundaryRules.exclusivePublicationCapability = true := by
  simp [ReportCompilerBoundaryRules.exclusivePublicationCapability]

theorem ownedPublicationDirectoryIsSourceBound :
    ReportCompilerBoundaryRules.ownedPublicationDirectory = true := by
  simp [ReportCompilerBoundaryRules.ownedPublicationDirectory]

theorem logicalPublicationBindingIsSourceBound :
    ReportCompilerBoundaryRules.logicalPublicationBindingChecked = true := by
  simp [ReportCompilerBoundaryRules.logicalPublicationBindingChecked]

theorem publicationReleaseInvalidationIsSourceBound :
    ReportCompilerBoundaryRules.publicationReleaseInvalidatesCapability = true := by
  simp [ReportCompilerBoundaryRules.publicationReleaseInvalidatesCapability]

theorem capabilityIssuerIsSourceBound :
    ReportCompilerBoundaryRules.capabilityIssuerChecked = true := by
  simp [ReportCompilerBoundaryRules.capabilityIssuerChecked]

theorem readerDirectoryIdentityIsSourceBound :
    ReportCompilerBoundaryRules.readerDirectoryIdentityChecked = true := by
  simp [ReportCompilerBoundaryRules.readerDirectoryIdentityChecked]

theorem everyFormatInstallationIsSourceBound :
    ReportCompilerBoundaryRules.publicationInstallsEveryFormat = true := by
  simp [ReportCompilerBoundaryRules.publicationInstallsEveryFormat]

theorem lockedCriticalSectionsAreSourceBound :
    ReportCompilerBoundaryRules.lockedCriticalSectionsDoNotFork = true := by
  simp [ReportCompilerBoundaryRules.lockedCriticalSectionsDoNotFork]

theorem primaryFailureClassificationIsSourceBound :
    ReportCompilerBoundaryRules.primaryFailureClassified = true := by
  simp [ReportCompilerBoundaryRules.primaryFailureClassified]

theorem rollbackFailureClassificationIsSourceBound :
    ReportCompilerBoundaryRules.rollbackFailureClassified = true := by
  simp [ReportCompilerBoundaryRules.rollbackFailureClassified]

theorem cleanupFailureClassificationIsSourceBound :
    ReportCompilerBoundaryRules.cleanupFailureClassified = true := by
  simp [ReportCompilerBoundaryRules.cleanupFailureClassified]

theorem publicationFailureContextIsSourceBound :
    ReportCompilerBoundaryRules.publicationFailureContextPreserved = true := by
  simp [ReportCompilerBoundaryRules.publicationFailureContextPreserved]

theorem primaryFailurePrecedenceIsSourceBound :
    ReportCompilerBoundaryRules.primaryFailurePrecedesReleaseFailure = true := by
  simp [ReportCompilerBoundaryRules.primaryFailurePrecedesReleaseFailure]

theorem mergeSharedLockIsSourceBound :
    ReportCompilerBoundaryRules.mergeReaderUsesSharedLock = true := by
  simp [ReportCompilerBoundaryRules.mergeReaderUsesSharedLock]

theorem mergeFailureReleaseIsSourceBound :
    ReportCompilerBoundaryRules.mergeReaderReleasesAfterFailure = true := by
  simp [ReportCompilerBoundaryRules.mergeReaderReleasesAfterFailure]

theorem lockedReaderFailureContextIsSourceBound :
    ReportCompilerBoundaryRules.lockedReadersPreserveFailures = true := by
  simp [ReportCompilerBoundaryRules.lockedReadersPreserveFailures]

abbrev Path := String

def compilerInputs (insideKnownRoot : Path → Prop) (physical : Path → Path)
    (candidates : List Path) (binding target : Path) : Prop :=
  binding ∈ candidates ∧ target = physical binding ∧ ¬insideKnownRoot target

theorem compilerInputPermutation (insideKnownRoot : Path → Prop)
    (physical : Path → Path) {first second : List Path}
    (permutation : first.Perm second) :
    compilerInputs insideKnownRoot physical first =
      compilerInputs insideKnownRoot physical second := by
  funext binding target
  apply propext
  constructor
  · intro input
    exact ⟨permutation.mem_iff.mp input.1, input.2⟩
  · intro input
    exact ⟨permutation.mem_iff.mpr input.1, input.2⟩

theorem compilerBindingSurvivesRetarget (insideKnownRoot : Path → Prop)
    (before after : Path → Path) (binding : Path)
    (beforeOutside : ¬insideKnownRoot (before binding))
    (afterOutside : ¬insideKnownRoot (after binding)) :
    (∃ target, compilerInputs insideKnownRoot before [binding] binding target) ∧
      ∃ target, compilerInputs insideKnownRoot after [binding] binding target := by
  constructor
  · exact ⟨before binding, by simp [compilerInputs, beforeOutside]⟩
  · exact ⟨after binding, by simp [compilerInputs, afterOutside]⟩

def visibleCompilerInputs (dependency : Path) (candidates : List Path) : List Path :=
  candidates.filter (fun candidate => candidate != dependency)

theorem compilerProbePermutation (dependency : Path) {first second : List Path}
    (permutation : first.Perm second) :
    (visibleCompilerInputs dependency first).Perm
      (visibleCompilerInputs dependency second) := by
  exact permutation.filter _

theorem privateDependencyDoesNotStopCollection (dependency candidate : Path)
    (different : candidate ≠ dependency) :
    candidate ∈ visibleCompilerInputs dependency [dependency, candidate] := by
  simp [visibleCompilerInputs, different]

theorem compilerTargetCanonicalizationIsSourceBound :
    ReportCompilerBoundaryRules.compilerTargetCanonicalized = true := by
  simp [ReportCompilerBoundaryRules.compilerTargetCanonicalized]

theorem compilerBindingIdentityIsSourceBound :
    ReportCompilerBoundaryRules.compilerBindingIdentityRetained = true := by
  simp [ReportCompilerBoundaryRules.compilerBindingIdentityRetained]

theorem pathDependencyCacheOrderIsSourceBound :
    ReportCompilerBoundaryRules.pathDependencyCachedAfterRequire = true := by
  simp [ReportCompilerBoundaryRules.pathDependencyCachedAfterRequire]

theorem privatePathDependencySkipIsSourceBound :
    ReportCompilerBoundaryRules.privatePathDependencySkipped = true := by
  simp [ReportCompilerBoundaryRules.privatePathDependencySkipped]

theorem productionBoundariesAreSourceBound :
    ReportCompilerBoundaryRules.opaquePublicationCapability = true ∧
      ReportCompilerBoundaryRules.issuedPublicationCapability = true ∧
      ReportCompilerBoundaryRules.livePublicationCapability = true ∧
      ReportCompilerBoundaryRules.exclusivePublicationCapability = true ∧
      ReportCompilerBoundaryRules.ownedPublicationDirectory = true ∧
      ReportCompilerBoundaryRules.logicalPublicationBindingChecked = true ∧
      ReportCompilerBoundaryRules.publicationReleaseInvalidatesCapability = true ∧
      ReportCompilerBoundaryRules.capabilityIssuerChecked = true ∧
      ReportCompilerBoundaryRules.readerDirectoryIdentityChecked = true ∧
      ReportCompilerBoundaryRules.publicationInstallsEveryFormat = true ∧
      ReportCompilerBoundaryRules.lockedCriticalSectionsDoNotFork = true ∧
      ReportCompilerBoundaryRules.primaryFailureClassified = true ∧
      ReportCompilerBoundaryRules.rollbackFailureClassified = true ∧
      ReportCompilerBoundaryRules.cleanupFailureClassified = true ∧
      ReportCompilerBoundaryRules.publicationFailureContextPreserved = true ∧
      ReportCompilerBoundaryRules.primaryFailurePrecedesReleaseFailure = true ∧
      ReportCompilerBoundaryRules.mergeReaderUsesSharedLock = true ∧
      ReportCompilerBoundaryRules.mergeReaderReleasesAfterFailure = true ∧
      ReportCompilerBoundaryRules.lockedReadersPreserveFailures = true ∧
      ReportCompilerBoundaryRules.compilerTargetCanonicalized = true ∧
      ReportCompilerBoundaryRules.compilerBindingIdentityRetained = true ∧
      ReportCompilerBoundaryRules.pathDependencyCachedAfterRequire = true ∧
      ReportCompilerBoundaryRules.privatePathDependencySkipped = true ∧
      ReportCompilerBoundaryRules.publicationMarksBeforeInstall = true ∧
      ReportCompilerBoundaryRules.rollbackUnmarksAfterRestore = true ∧
      ReportCompilerBoundaryRules.commitUnmarksAfterInstall = true ∧
      ReportCompilerBoundaryRules.commitKeepsUnfinishedMark = true ∧
      ReportCompilerBoundaryRules.reportsNeverReplaceTheMark = true ∧
      ReportCompilerBoundaryRules.lockedReadersRefuseIncompletePublication = true := by
  simp [ReportCompilerBoundaryRules.opaquePublicationCapability,
    ReportCompilerBoundaryRules.issuedPublicationCapability,
    ReportCompilerBoundaryRules.livePublicationCapability,
    ReportCompilerBoundaryRules.exclusivePublicationCapability,
    ReportCompilerBoundaryRules.ownedPublicationDirectory,
    ReportCompilerBoundaryRules.logicalPublicationBindingChecked,
    ReportCompilerBoundaryRules.publicationReleaseInvalidatesCapability,
    ReportCompilerBoundaryRules.capabilityIssuerChecked,
    ReportCompilerBoundaryRules.readerDirectoryIdentityChecked,
    ReportCompilerBoundaryRules.publicationInstallsEveryFormat,
    ReportCompilerBoundaryRules.lockedCriticalSectionsDoNotFork,
    ReportCompilerBoundaryRules.primaryFailureClassified,
    ReportCompilerBoundaryRules.rollbackFailureClassified,
    ReportCompilerBoundaryRules.cleanupFailureClassified,
    ReportCompilerBoundaryRules.publicationFailureContextPreserved,
    ReportCompilerBoundaryRules.primaryFailurePrecedesReleaseFailure,
    ReportCompilerBoundaryRules.mergeReaderUsesSharedLock,
    ReportCompilerBoundaryRules.mergeReaderReleasesAfterFailure,
    ReportCompilerBoundaryRules.lockedReadersPreserveFailures,
    ReportCompilerBoundaryRules.compilerTargetCanonicalized,
    ReportCompilerBoundaryRules.compilerBindingIdentityRetained,
    ReportCompilerBoundaryRules.pathDependencyCachedAfterRequire,
    ReportCompilerBoundaryRules.privatePathDependencySkipped,
    ReportCompilerBoundaryRules.publicationMarksBeforeInstall,
    ReportCompilerBoundaryRules.rollbackUnmarksAfterRestore,
    ReportCompilerBoundaryRules.commitUnmarksAfterInstall,
    ReportCompilerBoundaryRules.commitKeepsUnfinishedMark,
    ReportCompilerBoundaryRules.reportsNeverReplaceTheMark,
    ReportCompilerBoundaryRules.lockedReadersRefuseIncompletePublication]

inductive NoVerdictReason where
  | loadedAroundHook
  | outsideCopy
  | noRecord
  | shimError
  | unstableTest
  | conflictingTest
  | projectChanged
  | buildCopyNotUpdated
  | slotNotRestored
  deriving DecidableEq, Repr

inductive AdvicePolicy where
  | evidence
  | stability
  deriving DecidableEq, Repr

def advice : NoVerdictReason → AdvicePolicy
  | .unstableTest => .stability
  | .conflictingTest => .stability
  | _ => .evidence

theorem terminalAdviceExhaustive (reason : NoVerdictReason) :
    advice reason = .evidence ∨ advice reason = .stability := by
  cases reason <;> simp [advice]

end ReportCompilerBoundaries
