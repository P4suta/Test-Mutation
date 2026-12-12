import ReportCompilerBoundaries

open ReportCompilerBoundaries

example (previous staged : Generation) :
    publish .acquired validLock .none .none .failed previous staged =
      ⟨.committed, .coherent staged, false, false, true⟩ :=
  postCommitCleanupPreservesCommittedGeneration previous staged

example (previous staged : Generation) :
    publish .acquired validLock .install .failed .none previous staged =
      ⟨.indeterminate, .indeterminate, true, true, false⟩ :=
  unrecoveredRollbackIsIndeterminate previous staged

example (previous staged observed : Generation)
    (seen : lockedReaderObservation validReaderLock .stableNew previous staged = some observed) :
    observed = previous ∨ observed = staged :=
  lockedReaderObservesOneGeneration validReaderLock .stableNew previous staged observed seen

example (count done prefixLength : Nat) (earlier left aliased : Bool) :
    markedReaderObservation validReaderLock count
        (runSteps (startDirectory earlier left)
          ((committedSteps count earlier left aliased).take prefixLength)) ≠ .mixed ∧
      markedReaderObservation validReaderLock count
        (runSteps (startDirectory earlier left) ((recoveredSteps done earlier).take prefixLength)) ≠ .mixed :=
  ⟨committedPublicationNeverShowsMixedReports validReaderLock count prefixLength earlier left aliased,
    recoveredPublicationNeverShowsMixedReports validReaderLock count done prefixLength earlier left⟩

example :
    markedReaderObservation validReaderLock 2
      (runSteps (startDirectory true false) (committedSteps 2 true false false)) = .staged :=
  finishedPublicationShowsStagedReports 2 true false (by decide) (Or.inr rfl)

example :
    markedReaderObservation validReaderLock 2
      (runSteps (startDirectory true true) (committedSteps 2 true true false)) = .refused :=
  earlierMarkSurvivesPartialCommit 2

example (earlier left : Bool) : committedSteps 2 earlier left true = [] :=
  reportOnTheMarkStopsPublication 2 earlier left

example :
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
      ReportCompilerBoundaryRules.lockedReadersRefuseIncompletePublication = true :=
  productionBoundariesAreSourceBound

#print axioms ReportCompilerBoundaries.lockOutcomeExhaustive
#print axioms ReportCompilerBoundaries.successfulPublicationIff
#print axioms ReportCompilerBoundaries.unavailableLockPreservesGeneration
#print axioms ReportCompilerBoundaries.unauthorizedLockCannotPublish
#print axioms ReportCompilerBoundaries.logicalBindingMismatchCannotPublish
#print axioms ReportCompilerBoundaries.completedPublicationIsOneGeneration
#print axioms ReportCompilerBoundaries.postCommitCleanupPreservesCommittedGeneration
#print axioms ReportCompilerBoundaries.recoveredPrimaryFailureIsUnchanged
#print axioms ReportCompilerBoundaries.unrecoveredRollbackIsIndeterminate
#print axioms ReportCompilerBoundaries.failureRolesRemainDistinct
#print axioms ReportCompilerBoundaries.lockedReaderObservesOneGeneration
#print axioms ReportCompilerBoundaries.intermediateRenameCannotBeObserved
#print axioms ReportCompilerBoundaries.identityMismatchCannotObserve
#print axioms ReportCompilerBoundaries.forkedCapabilityCannotObserve
#print axioms ReportCompilerBoundaries.committedPublicationNeverShowsMixedReports
#print axioms ReportCompilerBoundaries.recoveredPublicationNeverShowsMixedReports
#print axioms ReportCompilerBoundaries.finishedPublicationShowsStagedReports
#print axioms ReportCompilerBoundaries.recoveredPublicationShowsPreviousReports
#print axioms ReportCompilerBoundaries.earlierMarkSurvivesRecovery
#print axioms ReportCompilerBoundaries.earlierMarkSurvivesPartialCommit
#print axioms ReportCompilerBoundaries.reportOnTheMarkStopsPublication
#print axioms ReportCompilerBoundaries.compilerInputPermutation
#print axioms ReportCompilerBoundaries.compilerBindingSurvivesRetarget
#print axioms ReportCompilerBoundaries.compilerProbePermutation
#print axioms ReportCompilerBoundaries.privateDependencyDoesNotStopCollection
#print axioms ReportCompilerBoundaries.terminalAdviceExhaustive
#print axioms ReportCompilerBoundaries.opaquePublicationCapabilityIsSourceBound
#print axioms ReportCompilerBoundaries.issuedPublicationCapabilityIsSourceBound
#print axioms ReportCompilerBoundaries.livePublicationCapabilityIsSourceBound
#print axioms ReportCompilerBoundaries.exclusivePublicationCapabilityIsSourceBound
#print axioms ReportCompilerBoundaries.ownedPublicationDirectoryIsSourceBound
#print axioms ReportCompilerBoundaries.logicalPublicationBindingIsSourceBound
#print axioms ReportCompilerBoundaries.publicationReleaseInvalidationIsSourceBound
#print axioms ReportCompilerBoundaries.capabilityIssuerIsSourceBound
#print axioms ReportCompilerBoundaries.readerDirectoryIdentityIsSourceBound
#print axioms ReportCompilerBoundaries.everyFormatInstallationIsSourceBound
#print axioms ReportCompilerBoundaries.lockedCriticalSectionsAreSourceBound
#print axioms ReportCompilerBoundaries.primaryFailureClassificationIsSourceBound
#print axioms ReportCompilerBoundaries.rollbackFailureClassificationIsSourceBound
#print axioms ReportCompilerBoundaries.cleanupFailureClassificationIsSourceBound
#print axioms ReportCompilerBoundaries.publicationFailureContextIsSourceBound
#print axioms ReportCompilerBoundaries.primaryFailurePrecedenceIsSourceBound
#print axioms ReportCompilerBoundaries.mergeSharedLockIsSourceBound
#print axioms ReportCompilerBoundaries.mergeFailureReleaseIsSourceBound
#print axioms ReportCompilerBoundaries.lockedReaderFailureContextIsSourceBound
#print axioms ReportCompilerBoundaries.compilerTargetCanonicalizationIsSourceBound
#print axioms ReportCompilerBoundaries.compilerBindingIdentityIsSourceBound
#print axioms ReportCompilerBoundaries.pathDependencyCacheOrderIsSourceBound
#print axioms ReportCompilerBoundaries.privatePathDependencySkipIsSourceBound
#print axioms ReportCompilerBoundaries.productionBoundariesAreSourceBound
