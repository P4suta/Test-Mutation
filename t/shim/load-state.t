use strict;
use warnings;
use Test::More;
use lib 't/shim/lib';
use ShimHarness qw(project write_file write_spec run_perl records lib_dir);

my $original = "package Foo::Bar;\nsub answer { return 42 }\n1;\n";

sub run_with_mutant {
    my (%case) = @_;
    my $root = project();
    write_file( "$root/lib/Foo/Bar.pm", $original );
    write_file( "$root/mutant.pm",      $case{mutant} );
    write_file( "$root/script.pl",      $case{script} );
    write_spec( "$root/spec", targets => [ [ "$root/lib/Foo/Bar.pm", "$root/mutant.pm" ] ] );
    my ( $run, $error );
    eval {
        $run = run_perl(
            root => $root,
            env  => { TEST_MUTATION_SPEC => "$root/spec", TEST_MUTATION_RECORD => "$root/records" },
            args => [ '-I' . lib_dir(), '-MTest::Mutation::Shim', '-Ilib', 'script.pl' ],
        );
        1;
    } or $error = $@;
    return ( $run, [ map { join q{ }, $_->[0], defined $_->[2] ? $_->[2] : () } @{ records($root) } ], $root, $error );
}

sub assert_abrupt_exit {
    my ( $run, $error, $label ) = @_;
    if ( $^O eq 'MSWin32' ) {
        is $error, undef, "$label has no containment error on Windows";
        ok $run && $run->{status}, "$label has a nonzero Windows exit status";
        is $run && $run->{signal}, 0, "$label does not synthesize a POSIX signal on Windows";
        return;
    }
    like $error, qr/was not contained: terminated by signal 9/, "$label reports its POSIX signal";
    return;
}

subtest 'a mutant that fails to compile is recorded as a load failure' => sub {
    my ( $run, $kinds ) = run_with_mutant(
        mutant => "package Foo::Bar;\nsub answer { return 42 +* }\n1;\n",
        script => "use Foo::Bar;\nprint Foo::Bar::answer();\n",
    );
    isnt $run->{status}, 0, 'the program fails';
    like $run->{stderr}, qr{syntax error at lib/Foo/Bar\.pm line 3}, 'the error names the original file and line';
    is_deeply $kinds, [ 'seen opened', 'seen failed', 'end' ], 'the target failed before its compilation witness';
};

subtest 'a compile failure is visible in a process that never reaches its end' => sub {
    my ( $run, $kinds, undef, $error ) = run_with_mutant(
        mutant => "package Foo::Bar;\nsub answer { return 42 +* }\n1;\n",
        script => "my \$ok = eval { require Foo::Bar; 1 };\nkill 'KILL', \$\$;\n",
    );
    assert_abrupt_exit( $run, $error, 'the compile failure' );
    is_deeply $kinds, ['seen opened'], 'the hook opened the file before the process died';

    ( $run, $kinds, undef, $error ) = run_with_mutant(
        mutant => "package Foo::Bar;\nsub answer { return 41 }\n1;\n",
        script => "require Foo::Bar;\nkill 'KILL', \$\$;\n",
    );
    assert_abrupt_exit( $run, $error, 'the successful compile' );
    is_deeply $kinds, [ 'seen opened', 'seen' ], 'a mutant that compiles is recorded when it compiles';
};

subtest 'a mutant that dies while loading is recorded as a load failure' => sub {
    my ( $run, $kinds ) = run_with_mutant(
        mutant => "package Foo::Bar;\ndie 'boom';\n1;\n",
        script => "my \$ok = eval { require Foo::Bar; 1 };\nprint \$ok ? 'loaded' : 'failed';\n",
    );
    is $run->{status}, 0,        'the program survives the trapped failure';
    is $run->{stdout}, 'failed', 'the require failed';
    is_deeply $kinds, [ 'seen opened', 'seen', 'seen failed', 'end' ], 'compilation succeeded before require failed';
};

subtest 'a successful load leaves no failure line' => sub {
    my ( $run, $kinds ) = run_with_mutant(
        mutant => "package Foo::Bar;\nsub answer { return 41 }\n1;\n",
        script => "use Foo::Bar;\nprint Foo::Bar::answer();\n",
    );
    is $run->{stdout}, '41', 'mutated behavior';
    is_deeply $kinds, [ 'seen opened', 'seen', 'end' ], 'record kinds';
};

subtest 'a target loaded by absolute path is recorded as a bypass' => sub {
    my ( $run, $kinds ) = run_with_mutant(
        mutant => "package Foo::Bar;\nsub answer { return 41 }\n1;\n",
        script => "use Cwd ();\nrequire( Cwd::getcwd() . '/lib/Foo/Bar.pm' );\nprint Foo::Bar::answer();\n",
    );
    is $run->{stdout}, '42', 'the original ran';
    is_deeply $kinds, [ 'around', 'end' ], 'record kinds';
};

subtest 'a target that is never required leaves an end line alone' => sub {
    my ( $run, $kinds ) = run_with_mutant(
        mutant => "package Foo::Bar;\nsub answer { return 41 }\n1;\n",
        script => "print 'idle';\n",
    );
    is $run->{stdout}, 'idle', 'the program ran';
    is_deeply $kinds, ['end'], 'record kinds';
};

subtest 'a program that replaces @INC and loads the target bypasses the hook' => sub {
    my ( $run, $kinds ) = run_with_mutant(
        mutant => "package Foo::Bar;\nsub answer { return 41 }\n1;\n",
        script => "BEGIN { \@INC = ('lib') }\nuse Foo::Bar;\nprint Foo::Bar::answer();\n",
    );
    is $run->{stdout}, '42', 'the original ran';
    is_deeply $kinds, [ 'around', 'end' ], 'record kinds';
};

done_testing;
