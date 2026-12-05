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
      ReportCompilerBoundaryRules.privatePathDependencySkipped = true := by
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
    ReportCompilerBoundaryRules.privatePathDependencySkipped]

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
