use v5.36;
use Test2::V0;
use File::Temp  ();
use Time::HiRes ();
use lib 't/lib';
use Capability;
use FixtureProcess qw(release_script);

# A process that cannot start and a handle that cannot close are rare, so two overrides provoke them.
# The close override closes the handle and then reports a failure to the subroutine that the pattern names.
our ( $fork_fails, $close_fails_in );    ## no critic (Variables::ProhibitPackageVars)

BEGIN {
    no warnings 'once';
    *CORE::GLOBAL::fork = sub {
        return CORE::fork() if !$fork_fails;
        $! = 35;    ## no critic (Variables::RequireLocalizedPunctuationVars)
        return;
    };
    *CORE::GLOBAL::close = sub : prototype(;*) (@handle) {
        my $closed = @handle ? CORE::close( $handle[0] ) : CORE::close();
        my $level  = 1;
        $level++ while ( ( caller $level )[3] || q{} ) eq '(eval)';
        my $caller = ( caller $level )[3]          || 'main';
        return $closed if !defined $close_fails_in || $caller !~ $close_fails_in;
        $! = 5;     ## no critic (Variables::RequireLocalizedPunctuationVars)
        return !1;
    };
}

use Test::Mutation::Pool;

Capability::need( 'posix-processes', $^O ne 'MSWin32', 'the POSIX supervisor uses fork, pipes and ps' );

my $dir = File::Temp::tempdir( CLEANUP => 1 );

# A broken pool may leave a test script behind, so each script ends on its own after a while.
my $OWN_END = "alarm 90;\n";

sub script ( $name, $code ) {
    my $path = "$dir/$name";
    open my $handle, '>', $path or die "open $path: $!";
    print {$handle} ( $name =~ /[.]t\z/ ? $OWN_END : q{} ), $code or die "print $path: $!";
    close $handle or die "close $path: $!";
    return $path;
}

sub pool_error (%task) {
    my @queue = ( { env => {}, cwd => $dir, timeout => 20, output_limit => 10_000_000, stop_on_failure => 0, %task } );
    return dies {
        Test::Mutation::Pool::run( jobs => 1, next => sub { shift @queue }, done => sub { return } )
    };
}

subtest 'a process that cannot start stops the pool' => sub {
    my $path  = script( 'unreached.t', 'exit 3;' );
    my $error = do {
        local $fork_fails = 1;
        pool_error( command => [ $^X, $path ] );
    };
    like $error, qr/\Acannot start a process: \S/, 'the error names the reason';
};

subtest 'a pipe that does not close stops the pool' => sub {
    my %place = ( 'the end of a test' => '_close_streams', 'the start of a test' => '_started' );
    for my $name ( sort keys %place ) {
        my $path  = script( "$place{$name}.t", qq{print "1..1\\nok 1\\n";\n} );
        my $error = do {
            local $close_fails_in = qr/::Pool::\Q$place{$name}\E\z/;
            pool_error( command => [ $^X, $path ] );
        };
        is [ $error->kind, $error->id ], [ 'environment', 'pipe-unclosable' ], "a failure in $name is typed";
        like $error->message, qr/\Acannot close a pipe: \S/, "and a failure in $name names the reason";
    }
};

subtest 'only complete process rows identify descendants' => sub {
    my $listing = script( 'ps', "#!$^X\n" . <<'PERL' );
print "PID PPID\nbad 43 40\n44 40 trailing\n 41\t40 \n42   41";
PERL
    chmod 0755, $listing or die "chmod $listing: $!";
    local $ENV{PATH} = $dir;
    my $scan = Test::Mutation::Pool->can('_descendants');
    my @children;
    is warnings { @children = $scan->( { work => {} }, 40 ) }, [], 'a listing header and malformed rows stay quiet';
    is [ sort { $a <=> $b } @children ], [ 41, 42 ], 'only the child and grandchild from complete rows are eligible';
};

subtest 'a process listing that does not close names no process to end' => sub {
    my $path = script( 'grand.t', <<'PERL' );
$| = 1;
if ( !fork ) {
    if ( !fork ) {
        setpgrp 0, 0;
        open my $out, '>', "$0.grandchild" or die $!;
        print {$out} $$;
        close $out or die $!;
        alarm 30;
        select undef, undef, undef, 0.01 while -e $0;
        open my $done, '>', "$0.released" or die $!;
        close $done or die $!;
        exit 0;
    }
    sleep 30;
    exit 0;
}
sleep 1 while !-s "$0.grandchild";
print "1..1\n";
sleep 30;
PERL
    my $error = do {
        local $close_fails_in = qr/::Pool::_descendants\z/;
        pool_error( command => [ $^X, $path ], timeout => 2 );
    };
    is $error, undef, 'the pool ends the test at its time limit';
    release_script( $path, 'grandchild' );
    for ( 1 .. 200 ) {
        last if -e "$path.released";
        Time::HiRes::sleep(0.01);
    }
    ok -e "$path.released", 'the unlisted grandchild acknowledged its release after the pool ended';
};

done_testing;
