use v5.36;
use Test2::V0;
use File::Temp ();
use lib 't/lib', 't/contract/lib', 't/e2e/lib';
use Capability;
use Fixture qw(write_file);
use Samples;
use Test::Mutation::CLI;
use Test::Mutation::Report::Json;
use Test::Mutation::Report::Publication;
use Test::Mutation::Store::Key;

Capability::need( 'posix-processes', $^O ne 'MSWin32', 'the fixture replaces a locked directory in another process' );

sub wait_for ( $handle, $name ) {
    my $size = sysread $handle, my $byte, 1;
    die "read $name: $!\n" unless defined $size && $size == 1;
    return;
}

sub send_to ( $handle, $name ) {
    my $size = syswrite $handle, q{.};
    die "write $name: $!\n" unless defined $size && $size == 1;
    return;
}

sub replaced_while_locking ($read) {
    my $parent      = File::Temp::tempdir( CLEANUP => 1 );
    my $directory   = "$parent/reports";
    my $replacement = "$parent/replacement";
    my $retired     = "$parent/retired";
    mkdir $directory   or die "create report directory: $!";
    mkdir $replacement or die "create replacement directory: $!";

    my $old = Samples::result( statuses => ['Killed'] );
    my $new = Samples::result( statuses => ['Survived'] );
    write_file( "$directory/mutation.json", Test::Mutation::Report::Json::render( $old, high => 80, low => 60 ) );
    write_file( "$replacement/mutation.json", Test::Mutation::Report::Json::render( $new, high => 80, low => 60 ) );

    pipe my $request_reader, my $request_writer or die "create replacement request pipe: $!";
    pipe my $reply_reader,   my $reply_writer   or die "create replacement reply pipe: $!";
    my $pid = fork;
    die "fork directory replacer: $!" unless defined $pid;
    if ( !$pid ) {
        close $request_writer or die "close child request writer: $!";
        close $reply_reader   or die "close child reply reader: $!";
        wait_for( $request_reader, 'replacement request' );
        rename $directory,   $retired   or die "retire locked directory: $!";
        rename $replacement, $directory or die "install replacement directory: $!";
        send_to( $reply_writer, 'replacement reply' );
        exit 0;
    }
    close $request_reader or die "close parent request reader: $!";
    close $reply_writer   or die "close parent reply writer: $!";

    my $directory_lock = \&Test::Mutation::Report::Publication::directory_lock;
    my $failure;
    {
        no warnings 'redefine';
        local *Test::Mutation::Report::Publication::directory_lock = sub (@arguments) {
            my $locked = $directory_lock->(@arguments);
            send_to( $request_writer, 'replacement request' );
            wait_for( $reply_reader, 'replacement reply' );
            return $locked;
        };
        $failure = dies { $read->($directory) };
    }
    close $request_writer or die "close replacement request: $!";
    close $reply_reader   or die "close replacement reply: $!";
    waitpid $pid, 0;
    is $?, 0, 'the directory replacer exits successfully';
    return $failure;
}

subtest 'merge rejects a replacement for its locked report directory' => sub {
    my $failure = replaced_while_locking(
        sub ($directory) {
            return Test::Mutation::CLI->can('_read_report')->( "$directory/mutation.json", $directory );
        }
    );
    like $failure, qr/report lock does not own/, 'the merge reader rejects another directory generation';
};

subtest 'prior-report selection rejects a replacement for its locked directory' => sub {
    my $failure = replaced_while_locking(
        sub ($directory) {
            return Test::Mutation::CLI->can('_previous_report')->( $directory, sub ($report) { return $report } );
        }
    );
    like $failure, qr/report lock does not own/, 'the prior-report reader rejects another directory generation';
};

subtest 'input discovery rejects a replacement for its locked report directory' => sub {
    my $failure = replaced_while_locking(
        sub ($directory) {
            return Test::Mutation::Store::Key->can('_directory_files')->(
                $directory,
                q{},
                { candidates => { 'mutation.json' => 1 }, outputs_only => 0 },
                {}
            );
        }
    );
    like $failure, qr/report lock does not own/, 'the input reader rejects another directory generation';
};

done_testing;
