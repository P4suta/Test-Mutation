use v5.36;
use Test2::V0;
use File::Temp ();
use Fcntl      qw(LOCK_EX);
use POSIX      ();
use Storable   ();
use lib 't/lib';
use Capability;
use Test::Mutation::Report::Publication;
use Test::Mutation::Try;

my $directory = File::Temp::tempdir( CLEANUP => 1 );

sub staged () {
    my $file = File::Temp->new( DIR => $directory, TEMPLATE => '.publication-stage-XXXXXXXXXX' );
    print {$file} "replacement\n" or die "write staged report: $!";
    return [
        {
            path         => "$directory/mutation.json",
            logical_path => "$directory/mutation.json",
            name         => 'mutation.json',
            file         => $file
        }
    ];
}

sub child_result ($action) {
    pipe my $reader, my $writer or die "create capability result pipe: $!";
    my $pid = fork;
    die "fork capability user: $!" unless defined $pid;
    if ( !$pid ) {
        close $reader or die "close capability result reader: $!";
        my $attempt = Test::Mutation::Try::attempt($action);
        my $result  = exists $attempt->{error} ? $attempt->{error} : $attempt->{value};
        my $text    = "$result";
        my $written = syswrite $writer, $text;
        POSIX::_exit( defined $written && $written == length $text ? 0 : 1 );
    }
    close $writer or die "close capability result writer: $!";
    my $text = q{};
    while (1) {
        my $size = sysread $reader, my $chunk, 4096;
        die "read capability result: $!" unless defined $size;
        last                             unless $size;
        $text .= $chunk;
    }
    close $reader or die "close capability result: $!";
    waitpid $pid, 0;
    is $?, 0, 'the capability child reports its result';
    return $text;
}

subtest 'a forged lock object cannot authorize publication' => sub {
    my $token  = 0;
    my $forged = bless \$token, 'Test::Mutation::Report::Publication::Lock';
    my $outcome;
    ok lives { $outcome = Test::Mutation::Report::Publication::publish( $forged, staged() ) },
      'the publisher classifies forged evidence';
    is $outcome && $outcome->{outcome}, 'Unchanged', 'forged evidence changes no public path';
    like $outcome && $outcome->{primary}, qr/report lock was not issued/, 'the refusal identifies invalid evidence';
    ok !-e "$directory/mutation.json", 'the forged capability installs no report';
};

subtest 'a copy of a released lock has no issuing identity' => sub {
    my $lock = Test::Mutation::Report::Publication::blocking_directory_lock( $directory, LOCK_EX, $directory );
    Test::Mutation::Report::Publication::release_lock( $lock, $directory );
    my $copy = Storable::dclone($lock);

    is dies { Test::Mutation::Report::Publication::release_lock( $lock, $directory ) },
      object { call id => 'report-lock-released' }, 'the issuer recognizes the original released lock';
    is dies { Test::Mutation::Report::Publication::release_lock( $copy, $directory ) },
      object { call id => 'report-lock-invalid' }, 'the issuer rejects the copied lock';
};

subtest 'the lock class opts out of interpreter cloning' => sub {
    ok Test::Mutation::Report::Publication::Lock->CLONE_SKIP, 'Perl must skip lock objects when cloning an interpreter';
    isa_ok dies { Test::Mutation::Report::Publication::Lock::CLONE_SKIP( [] ) }, ['Error::TypeTiny'];
};

subtest 'a capability cannot outlive its underlying handle' => sub {
    my ( $handle, $identity );
    if ( $^O eq 'MSWin32' ) {
        require Test::Mutation::Report::Windows;
        $handle   = Test::Mutation::Report::Windows::directory_lock( $directory, LOCK_EX, $directory );
        $identity = Test::Mutation::Report::Windows::directory_identity($handle);
    }
    else {
        $handle = File::Temp->new( DIR => $directory );
        my @identity = stat $directory;
        $identity = join q{:}, @identity[ 0, 1 ];
    }
    no warnings 'redefine';
    ## no critic (Variables::ProtectPrivateVars)
    local *Test::Mutation::Report::Publication::_directory_handle =
      sub (@) { return { handle => $handle, identity => $identity } };    ## no critic (Subroutines::ProtectPrivateSubs)
    ## use critic
    my $acquired = Test::Mutation::Report::Publication::directory_lock( $directory, LOCK_EX, $directory );
    close $handle or die "close injected handle: $!";
    my $outcome = Test::Mutation::Report::Publication::publish( $acquired->{lock}, staged() );
    is $outcome->{outcome}, 'Unchanged', 'lost kernel ownership changes no public path';
    like $outcome->{primary}, qr/report lock is no longer held/, 'the refusal identifies the lost handle';
    ok !-e "$directory/mutation.json", 'the expired capability installs no report';
};

subtest 'a forked process cannot use its inherited capability' => sub {
    return if !Capability::has( 'posix-processes', $^O ne 'MSWin32', 'the test needs native fork inheritance' );
    my $acquired = Test::Mutation::Report::Publication::directory_lock( $directory, LOCK_EX, $directory );
    is $acquired->{outcome}, 'Acquired', 'the parent acquires exclusive publication authority';
    my $lock = $acquired->{lock};

    my $published = child_result(
        sub {
            my $outcome = Test::Mutation::Report::Publication::publish( $lock, staged() );
            return join "\n", $outcome->{outcome}, ( $outcome->{primary} || q{} );
        }
    );
    like $published, qr/\AUnchanged\n.*different process/s,
      'a forked publisher changes no public path and identifies foreign authority';

    my $validated = child_result(
        sub {
            Test::Mutation::Report::Publication::validate_reader( $lock, $directory, $directory );
            return 'accepted';
        }
    );
    like $validated, qr/different process/, 'a forked reader cannot validate inherited authority';

    my $released = child_result(
        sub {
            Test::Mutation::Report::Publication::release_lock( $lock, $directory );
            return 'accepted';
        }
    );
    like $released, qr/different process/, 'a forked process cannot release its parent capability';
    ok Test::Mutation::Report::Publication::validate_reader( $lock, $directory, $directory ),
      'the capability remains live in its issuing process';
    ok Test::Mutation::Report::Publication::release_lock( $lock, $directory ),
      'the issuing process releases its capability';
};

done_testing;
