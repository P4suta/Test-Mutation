/-!
The elements of a Perl pattern and the flags `m` and `s` of its match.
The classes of the engine stay abstract, so the model claims nothing about the characters they hold.
The assumption test `t/assumptions/pattern-flags.t` checks perl against the steps below.
-/

namespace PatternFlagCore

/-- The flags whose removal the rule can refuse. -/
inductive Flag
  | multiline
  | singleLine
  deriving DecidableEq, Repr

structure Flags where
  multiline : Bool
  singleLine : Bool
  deriving DecidableEq, Repr

def Flags.drop (flags : Flags) : Flag → Flags
  | .multiline => { flags with multiline := false }
  | .singleLine => { flags with singleLine := false }

/-- What the engine matches for the elements whose meaning the flags `m` and `s` leave alone. -/
structure Alphabet where
  literal : String → Char → Bool
  posix : String → Char → Bool
  digit : Char → Bool
  space : Char → Bool
  word : Char → Bool
  horizontal : Char → Bool
  vertical : Char → Bool
  linebreak : List Char → Nat → Option Nat
  cluster : List Char → Nat → Option Nat

/-- An element that consumes text or tests a position. -/
inductive Leaf
  | literal (spelling : String)
  | posix (spelling : String)
  | any
  | notNewline
  | digit (negated : Bool)
  | space (negated : Bool)
  | word (negated : Bool)
  | horizontal (negated : Bool)
  | vertical (negated : Bool)
  | linebreak
  | cluster
  | lineStart
  | lineEnd
  | textStart
  | textEnd
  | textEndOrNewline
  | boundary (negated : Bool)
  deriving DecidableEq, Repr

/-- The spelling of a class or an assertion in a pattern, and the empty text for a literal or a POSIX class. -/
def Leaf.spelling : Leaf → String
  | .literal _ => ""
  | .posix _ => ""
  | .any => "."
  | .notNewline => "\\N"
  | .digit false => "\\d"
  | .digit true => "\\D"
  | .space false => "\\s"
  | .space true => "\\S"
  | .word false => "\\w"
  | .word true => "\\W"
  | .horizontal false => "\\h"
  | .horizontal true => "\\H"
  | .vertical false => "\\v"
  | .vertical true => "\\V"
  | .linebreak => "\\R"
  | .cluster => "\\X"
  | .lineStart => "^"
  | .lineEnd => "$"
  | .textStart => "\\A"
  | .textEnd => "\\z"
  | .textEndOrNewline => "\\Z"
  | .boundary false => "\\b"
  | .boundary true => "\\B"

/-- The leaf of a class that the rule knows by its spelling. -/
def classLeaf : String → Option Leaf
  | "." => some .any
  | "\\N" => some .notNewline
  | "\\d" => some (.digit false)
  | "\\D" => some (.digit true)
  | "\\s" => some (.space false)
  | "\\S" => some (.space true)
  | "\\w" => some (.word false)
  | "\\W" => some (.word true)
  | "\\h" => some (.horizontal false)
  | "\\H" => some (.horizontal true)
  | "\\v" => some (.vertical false)
  | "\\V" => some (.vertical true)
  | "\\R" => some .linebreak
  | "\\X" => some .cluster
  | _ => none

/-- The leaf of an assertion that the rule knows by its spelling. -/
def assertionLeaf : String → Option Leaf
  | "^" => some .lineStart
  | "$" => some .lineEnd
  | "\\A" => some .textStart
  | "\\z" => some .textEnd
  | "\\Z" => some .textEndOrNewline
  | "\\b" => some (.boundary false)
  | "\\B" => some (.boundary true)
  | _ => none

def consume (s : List Char) (i : Nat) (accept : Char → Bool) : Option Nat :=
  match s[i]? with
  | some d => if accept d then some (i + 1) else none
  | none => none

def holds (i : Nat) (condition : Bool) : Option Nat :=
  if condition then some i else none

def wordAt (A : Alphabet) (s : List Char) (i : Nat) : Bool :=
  (s[i]?.map A.word).getD false

/-- The end of one step of a leaf from a position, as perlre describes each element. -/
def Leaf.step (A : Alphabet) (flags : Flags) (s : List Char) (i : Nat) : Leaf → Option Nat
  | .literal spelling => consume s i (A.literal spelling)
  | .posix spelling => consume s i (A.posix spelling)
  | .any => consume s i fun d => d != '\n' || flags.singleLine
  | .notNewline => consume s i fun d => d != '\n'
  | .digit negated => consume s i fun d => A.digit d != negated
  | .space negated => consume s i fun d => A.space d != negated
  | .word negated => consume s i fun d => A.word d != negated
  | .horizontal negated => consume s i fun d => A.horizontal d != negated
  | .vertical negated => consume s i fun d => A.vertical d != negated
  | .linebreak => A.linebreak s i
  | .cluster => A.cluster s i
  | .lineStart => holds i (i == 0 || (flags.multiline && i < s.length && s[i - 1]? == some '\n'))
  | .lineEnd =>
      holds i (i == s.length || (i + 1 == s.length && s[i]? == some '\n') ||
        (flags.multiline && s[i]? == some '\n'))
  | .textStart => holds i (i == 0)
  | .textEnd => holds i (i == s.length)
  | .textEndOrNewline => holds i (i == s.length || (i + 1 == s.length && s[i]? == some '\n'))
  | .boundary negated => holds i (((i != 0 && wordAt A s (i - 1)) != wordAt A s i) != negated)

/-- A pattern built from leaves, classes, groups, alternation, repetition, and lookaround. -/
inductive Pattern
  | leaf (l : Leaf)
  | oneOf (negated : Bool) (members : List Leaf)
  | empty
  | seq (a b : Pattern)
  | alt (a b : Pattern)
  | star (a : Pattern)
  | lazyStar (a : Pattern)
  | atomic (a : Pattern)
  | ahead (a : Pattern)
  | notAhead (a : Pattern)
  | behind (a : Pattern)
  | notBehind (a : Pattern)

def Pattern.leaves : Pattern → List Leaf
  | .leaf l => [l]
  | .oneOf _ members => members
  | .empty => []
  | .seq a b => a.leaves ++ b.leaves
  | .alt a b => a.leaves ++ b.leaves
  | .star a => a.leaves
  | .lazyStar a => a.leaves
  | .atomic a => a.leaves
  | .ahead a => a.leaves
  | .notAhead a => a.leaves
  | .behind a => a.leaves
  | .notBehind a => a.leaves

/-- Every end of a match from a position, in the order of a backtracking engine, within a fuel. -/
def ends (A : Alphabet) (flags : Flags) (s : List Char) : Nat → Pattern → Nat → List Nat
  | 0, _, _ => []
  | _ + 1, .leaf l, i => (l.step A flags s i).toList
  | _ + 1, .oneOf negated members, i =>
      (consume s i fun _ => members.any (fun m => (m.step A flags s i).isSome) != negated).toList
  | _ + 1, .empty, i => [i]
  | fuel + 1, .seq a b, i => (ends A flags s fuel a i).flatMap (ends A flags s fuel b)
  | fuel + 1, .alt a b, i => ends A flags s fuel a i ++ ends A flags s fuel b i
  | fuel + 1, .star a, i => (ends A flags s fuel a i).flatMap (ends A flags s fuel (.star a)) ++ [i]
  | fuel + 1, .lazyStar a, i => i :: (ends A flags s fuel a i).flatMap (ends A flags s fuel (.lazyStar a))
  | fuel + 1, .atomic a, i => (ends A flags s fuel a i).take 1
  | fuel + 1, .ahead a, i => if (ends A flags s fuel a i).isEmpty then [] else [i]
  | fuel + 1, .notAhead a, i => if (ends A flags s fuel a i).isEmpty then [i] else []
  | fuel + 1, .behind a, i =>
      if (List.range (i + 1)).any (fun j => (ends A flags s fuel a j).contains i) then [i] else []
  | fuel + 1, .notBehind a, i =>
      if (List.range (i + 1)).any (fun j => (ends A flags s fuel a j).contains i) then [] else [i]

end PatternFlagCore
