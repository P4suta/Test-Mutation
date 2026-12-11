import PatternFlags

open PatternFlagCore PatternFlags

example :
    PatternFlagRules.classes.all (fun s => (classLeaf s).map Leaf.spelling == some s) = true ∧
    PatternFlagRules.assertions.all (fun s => (assertionLeaf s).map Leaf.spelling == some s) = true :=
  knownSpellingsHaveLeaves

example :
    PatternFlagRules.arrangingTokens.all modeledTokens.contains = true ∧
    PatternFlagRules.arrangingGroups.all modeledGroups.contains = true ∧
    PatternFlagRules.arrangingOperators.all modeledOperators.contains = true ∧
    PatternFlagRules.arrangingControls.all modeledControls.contains = true :=
  arrangementsAreModeled

example (A : Alphabet) (l : Leaf) (f : Flag) (h : reads l f = false) (flags : Flags) (s : List Char) (i : Nat) :
    l.step A flags s i = l.step A (flags.drop f) s i :=
  unreadLeafKeepsStep A l f h flags s i

example (A : Alphabet) (f : Flag) (flags : Flags) (s : List Char) (fuel : Nat) (p : Pattern) (i : Nat)
    (h : PatternFlags.unread f p = true) :
    ends A flags s fuel p i = ends A (flags.drop f) s fuel p i :=
  unreadFlagKeepsEnds A f flags s fuel p i h

example (A : Alphabet) (f : Flag) (flags : Flags) (s : List Char) (fuel : Nat) (p : Pattern) (i : Nat)
    (h : PatternFlags.unread f p = true) :
    (ends A flags s fuel p i).head? = (ends A (flags.drop f) s fuel p i).head? :=
  unreadFlagKeepsMatch A f flags s fuel p i h

example : PatternFlagRules.readersByFlag = true := readersByFlagIsSourceBound
example : PatternFlagRules.spellingsComeFromTheTables = true := spellingsComeFromTheTablesIsSourceBound
example : PatternFlagRules.flagFactFollowsTheRule = true := flagFactFollowsTheRuleIsSourceBound
example : PatternFlagRules.unreadChecksEveryToken = true := unreadChecksEveryTokenIsSourceBound
example : PatternFlagRules.escapedDelimiterReadsEveryFlag = true := escapedDelimiterReadsEveryFlagIsSourceBound
example : PatternFlagRules.lineFlagModifierReadsEveryFlag = true := lineFlagModifierReadsEveryFlagIsSourceBound
example : PatternFlagRules.regexpObjectsKeepFlags = true := regexpObjectsKeepFlagsIsSourceBound
example : PatternFlagRules.unreadFlagYieldsNoMutant = true := unreadFlagYieldsNoMutantIsSourceBound

#print axioms PatternFlags.knownSpellingsHaveLeaves
#print axioms PatternFlags.arrangementsAreModeled
#print axioms PatternFlags.unreadLeafKeepsStep
#print axioms PatternFlags.unreadFlagKeepsEnds
#print axioms PatternFlags.unreadFlagKeepsMatch
#print axioms PatternFlags.readersByFlagIsSourceBound
#print axioms PatternFlags.spellingsComeFromTheTablesIsSourceBound
#print axioms PatternFlags.flagFactFollowsTheRuleIsSourceBound
#print axioms PatternFlags.productionPatternFlagRulesAreSourceBound
#print axioms PatternFlags.unreadChecksEveryTokenIsSourceBound
#print axioms PatternFlags.escapedDelimiterReadsEveryFlagIsSourceBound
#print axioms PatternFlags.lineFlagModifierReadsEveryFlagIsSourceBound
#print axioms PatternFlags.regexpObjectsKeepFlagsIsSourceBound
#print axioms PatternFlags.unreadFlagYieldsNoMutantIsSourceBound
