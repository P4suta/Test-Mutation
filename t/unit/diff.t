use v5.36;
use Test2::V0;
use Test::Mutation::Diff;

my $diff = <<'DIFF';
diff --git a/lib/Calc.pm b/lib/Calc.pm
index 1111111..2222222 100644
--- a/lib/Calc.pm
+++ b/lib/Calc.pm
@@ -7 +7 @@ sub add {
-    return $x + $y;
+    return $x + $y + 0;
@@ -12,0 +13,3 @@ sub is_positive {
+    # three
+    # added
+    # lines
@@ -20,2 +23,0 @@ sub describe {
-    my ($n) = @_;
-    my $label = 'zero';
diff --git a/lib/New File.pm b/lib/New File.pm
new file mode 100644
index 0000000..3333333
--- /dev/null
+++ b/lib/New File.pm
@@ -0,0 +1,2 @@
+package New;
+1;
diff --git a/lib/Gone.pm b/lib/Gone.pm
deleted file mode 100644
index 4444444..0000000
--- a/lib/Gone.pm
+++ /dev/null
@@ -1,2 +0,0 @@
-package Gone;
-1;
DIFF

subtest 'changed_lines reads the new side of every hunk' => sub {
    is Test::Mutation::Diff::changed_lines($diff),
      { 'lib/Calc.pm' => [ [ 7, 7 ], [ 13, 15 ] ], 'lib/New File.pm' => [ [ 1, 2 ] ] },
      'modified and added lines by file, without deleted lines and deleted files';
    is Test::Mutation::Diff::changed_lines(q{}), {}, 'an empty diff';
};

subtest 'changed_lines reads every form of a new file name' => sub {
    my $names = join q{},
      map { "diff --git x y\n--- a/x\n+++ $_\n\@\@ -1 +1 \@\@\n-old\n+new\n" } 'b/with space.pm' . "\t",
      q{"b/caf\303\251 \"q\" \\\\ \t.pm"}, qq{"b/two words\\303\\251.pm"\t}, q{"b/\377.pm"}, '/dev/null';
    is Test::Mutation::Diff::changed_lines($names),
      {
        'with space.pm'              => [ [ 1, 1 ] ],
        qq{caf\xc3\xa9 "q" \\ \t.pm} => [ [ 1, 1 ] ],
        "two words\xc3\xa9.pm"       => [ [ 1, 1 ] ],
        "\xff.pm"                    => [ [ 1, 1 ] ],
      },
      'the space marker, C quoting, octal bytes, and deleted files';
};

subtest 'counted hunks keep header-like content inside their file' => sub {
    my $counted = <<'DIFF';
diff --git a/lib/A.pm b/lib/A.pm
index 1111111..2222222 100644
--- a/lib/A.pm
+++ b/lib/A.pm
@@ -2 +2,5 @@
-old
+++ b/lib/B.pm
+@@ -1 +1 @@
+diff --git a/lib/B.pm b/lib/B.pm
+-- a/lib/B.pm
+
\ No newline at end of file
@@ -9,2 +12,2 @@ sub tail {
 kept
-gone
+back
\ No newline at end of file
diff --git a/lib/Mode.pm b/lib/Mode.pm
old mode 100644
new mode 100755
diff --git a/bin/run b/bin/run
similarity index 90%
rename from bin/start
rename to bin/run
--- a/bin/start
+++ b/bin/run
@@ -3,0 +4 @@
+added
DIFF
    is Test::Mutation::Diff::changed_lines($counted),
      { 'lib/A.pm' => [ [ 2, 6 ], [ 12, 13 ] ], 'bin/run' => [ [ 4, 4 ] ] },
      'content lines, context lines, and no-newline markers stay in their hunk';
    is Test::Mutation::Diff::changed_lines("diff --git a/x b/x\n--- a/x\n+++ b/x\n\@\@ -1,2 +1,2 \@\@\n\n-a\n+b\n"),
      { x => [ [ 1, 2 ] ] }, 'an empty line is a context line whose space the settings removed';
};

subtest 'changed_lines refuses a patch it cannot read' => sub {
    my %unreadable = (
        "garbage\n"                                              => "line 1: the line doesn't belong to a file section",
        "diff --git x y\nweird header\n"                         => "line 2: the line doesn't belong to a file section",
        "diff --git x y\nweird index header\n"                   => "line 2: the line doesn't belong to a file section",
        "diff --git x y\n+++ b/x\n\@\@ -1 +1 \@\@\n-a\n+b\n+c\n" => "line 6: the line doesn't belong to a file section",
        "diff --git x y\n+++ b/x\n\@\@ -1 +1,2 \@\@\n+b\ndiff --git z w\n" =>
          'line 5: a hunk has fewer lines than its header counts',
        "diff --git x y\n+++ b/x\n\@\@ -0,0 +1 \@\@\n-a\n" => 'line 4: a hunk has more lines than its header counts',
        "diff --git x y\n+++ b/x\n\@\@ -1 +1,3 \@\@\n-a\n+b\n" =>
          'line 5: the last hunk has fewer lines than its header counts',
        "diff --git x y\n+++ c/x\n"            => 'line 2: the new file name lacks its b/ prefix',
        qq{diff --git x y\n+++ "b/\\q.pm"\n}   => 'line 2: a quoted file name has an unknown escape',
        qq{diff --git x y\n+++ "b/\\400.pm"\n} => 'line 2: a quoted file name has an unknown escape',
        "diff --git x y\n+++ b/x\n\@\@ -1 +1 \@\@\n-a\n+b\n\@\@ -9 +9 \@\@\n-c\n+d\n+++ b/y\n" =>
          "line 9: the line doesn't belong to a file section",
    );
    for my $patch ( sort keys %unreadable ) {
        is dies { Test::Mutation::Diff::changed_lines($patch) }, object {
            call id      => 'git-diff-unreadable';
            call message => "cannot read the changes from git diff: $unreadable{$patch}";
        }, $unreadable{$patch};
    }
};

subtest 'touches tells whether a line range meets a changed range' => sub {
    my $ranges = [ [ 7, 7 ], [ 13, 15 ] ];
    my @cases  = ( [ 7, 7, 1 ], [ 6, 6, 0 ], [ 8, 12, 0 ], [ 1, 30, 1 ], [ 15, 20, 1 ], [ 16, 20, 0 ], [ 12, 13, 1 ] );
    for my $case (@cases) {
        my ( $first, $last, $expected ) = $case->@*;
        is Test::Mutation::Diff::touches( $ranges, $first, $last ), $expected, "lines $first to $last";
    }
    is Test::Mutation::Diff::touches( [], 1, 100 ), 0, 'no changed range';
};

done_testing;
