import Std

namespace ReportCompilerBoundaries

inductive LockOutcome where
  | acquired
  | busy
  | failed
  deriving DecidableEq, Repr

theorem lockOutcomeExhaustive (outcome : LockOutcome) :
    outcome = .acquired ∨ outcome = .busy ∨ outcome = .failed := by
  cases outcome <;> simp

inductive TransactionFault where
  | none
  | close
  | backup
  | install
  | rollback
  deriving DecidableEq, Repr

inductive TransactionOutcome where
  | committed
  | unchanged
  | recoveryFailed
  deriving DecidableEq, Repr

structure Generation where
  json : Nat
  html : Nat
  receipt : Nat
  deriving DecidableEq, Repr

inductive PublishedState where
  | coherent (generation : Generation)
  | indeterminate
  deriving DecidableEq, Repr

structure TransactionResult where
  outcome : TransactionOutcome
  state : PublishedState
  deriving DecidableEq, Repr

def publish (lock : LockOutcome) (fault : TransactionFault)
    (previous staged : Generation) : TransactionResult :=
  match lock, fault with
  | .acquired, .none => ⟨.committed, .coherent staged⟩
  | .acquired, .rollback => ⟨.recoveryFailed, .indeterminate⟩
  | .acquired, _ => ⟨.unchanged, .coherent previous⟩
  | .busy, _ => ⟨.unchanged, .coherent previous⟩
  | .failed, _ => ⟨.unchanged, .coherent previous⟩

theorem successfulPublicationIff (lock : LockOutcome) (fault : TransactionFault)
    (previous staged : Generation) :
    (publish lock fault previous staged).outcome = .committed ↔
      lock = .acquired ∧ fault = .none := by
  cases lock <;> cases fault <;> simp [publish]

theorem unavailableLockPreservesGeneration (lock : LockOutcome)
    (fault : TransactionFault) (previous staged : Generation)
    (unavailable : lock = .busy ∨ lock = .failed) :
    publish lock fault previous staged = ⟨.unchanged, .coherent previous⟩ := by
  rcases unavailable with busy | failed
  · subst busy
    simp [publish]
  · subst failed
    simp [publish]

theorem completedPublicationIsOneGeneration (previous staged : Generation) :
    publish .acquired .none previous staged = ⟨.committed, .coherent staged⟩ := by
  rfl

theorem unrecoveredRollbackCertifiesNoGeneration (previous staged : Generation) :
    publish .acquired .rollback previous staged = ⟨.recoveryFailed, .indeterminate⟩ := by
  rfl

abbrev Path := String

def compilerInputs (insideKnownRoot : Path → Prop) (physical : Path → Path)
    (candidates : List Path) (path : Path) : Prop :=
  path ∈ candidates.map physical ∧ ¬insideKnownRoot path

theorem compilerInputPermutation (insideKnownRoot : Path → Prop)
    (physical : Path → Path) {first second : List Path}
    (permutation : first.Perm second) :
    compilerInputs insideKnownRoot physical first =
      compilerInputs insideKnownRoot physical second := by
  funext path
  apply propext
  have mapped := permutation.map physical
  constructor
  · intro input
    exact ⟨mapped.mem_iff.mp input.1, input.2⟩
  · intro input
    exact ⟨mapped.mem_iff.mpr input.1, input.2⟩

theorem aliasesHaveOneIdentity (insideKnownRoot : Path → Prop)
    (physical : Path → Path) (left right : Path)
    (same : physical left = physical right) :
    compilerInputs insideKnownRoot physical [left] =
      compilerInputs insideKnownRoot physical [right] := by
  funext path
  apply propext
  simp [compilerInputs, same]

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
