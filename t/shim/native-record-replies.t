use strict;
use warnings;
use Test::More;
use lib 't/shim/lib';
use ShimHarness          qw(lib_dir project run_bare write_file);
use Test::Mutation::Shim ();

my $root   = project();
my $script = lib_dir() . '/Test/Mutation/Shim.pm';

sub invoke {
    my @arguments = @_;
    return run_bare( root => $root, args => [ $script, @arguments ] );
}

sub reply_bytes {
    my ($path) = @_;
    return unless -f $path;
    open my $handle, '<:raw', $path or die "read reply: $!";
    local $/ = undef;
    my $bytes = <$handle>;
    close $handle or die "close reply: $!";
    return $bytes;
}

subtest 'the file identity command reports the requested file and publication failures' => sub {
    my $input = write_file( "$root/source", 'a measured file' );
    my @stat  = stat $input or die "stat source: $!";
    my $reply = "$root/identity";
    my $run   = invoke( '--file-identity', $input, $reply );
    is $run->{status}, $stat[1] ? 0 : 1, 'the command succeeds only for a usable file identity';
    is scalar reply_bytes($reply), $stat[1] ? join( '-', @stat[ 0, 1 ] ) : undef,
      'the reply contains the exact device and inode reported for the file';
    for my $case ( [ "$root/missing", "$root/absent" ], [ $input, "$root/missing/reply" ] ) {
        my $failed = invoke( '--file-identity', @$case );
        is $failed->{status}, 1,   'a missing input or unwritable reply directory returns failure';
        is $failed->{stderr}, q{}, 'the lookup protocol reports failure through its status';
        ok !-e $case->[1], 'a failed lookup leaves no reply';
    }
};

subtest 'only a standalone command with the expected arguments may write a reply' => sub {
    my $input = write_file( "$root/argument", 'example' );
    my $reply = "$root/unexpected";
    for my $arguments (
        [ '--unknown',                 $input, $reply ],
        [ '--file-identity',           $input, $reply, 'extra' ],
        [ '--native-record-directory', $input, $reply, 'extra' ],
      )
    {
        my $run = invoke(@$arguments);
        is $run->{status}, 0, 'unrecognized arguments leave the shim inert';
        ok !-e $reply, 'unrecognized arguments cannot publish a reply';
    }
    for my $operation (qw(--file-identity --native-record-directory)) {
        my $run = run_bare(
            root => $root,
            args => [
                '-I' . lib_dir(),
                '-e', 'require Test::Mutation::Shim; print "loaded"',
                '--', $operation, $input, $reply
            ]
        );
        is_deeply [ $run->{status}, $run->{stdout} ], [ 0, 'loaded' ],
          'loading the module preserves application arguments';
        ok !-e $reply, 'a module load cannot publish an application argument as a reply';
    }
};

subtest 'a rejected write cannot become a successful identity reply at close' => sub {
    write_file( "$root/RejectReply.pm", <<'PERL' );
package RejectReply;
use strict;
use warnings;
use Symbol ();
sub TIEHANDLE { return bless {}, shift }
sub PRINT { return 0 }
sub CLOSE { return 1 }
BEGIN {
    *CORE::GLOBAL::open = sub (*;$@) {
        if (@_ == 3 && $_[2] eq 'rejected-key') {
            $_[0] = Symbol::gensym();
            tie *{$_[0]}, 'RejectReply';
            return 1;
        }
        return @_ == 3 ? CORE::open($_[0], $_[1], $_[2]) : CORE::open($_[0], $_[1]);
    };
}
1;
PERL
    my $input = write_file( "$root/writing", 'measure this file' );
    my $run   = run_bare(
        root => $root,
        args => [ '-I' . $root, '-MRejectReply', $script, '--file-identity', $input, 'rejected-key' ]
    );
    is $run->{status}, 1,   'failed output is reported even if the handle can close';
    is $run->{stderr}, q{}, 'a rejected write uses the ordinary lookup protocol';
};

subtest 'a native marker requires one complete bounded read and a successful close' => sub {
    my $identity = Test::Mutation::Shim->can('_native_marker_identity');
    my $valid    = write_file( "$root/valid-marker", '7-101' );
    my $empty    = write_file( "$root/empty-marker", q{} );
    my $full     = write_file( "$root/full-marker",  '7-101' . ( 'x' x 123 ) );
    is $identity->($valid), '7-101', 'a closed marker containing one identity is accepted';
    is $identity->($empty), undef,   'an empty marker supplies no identity';
    is $identity->($full),  undef,   'a marker at the read bound supplies no identity';

    my @warnings;
    my $missing;
    {
        local $SIG{__WARN__} = sub { push @warnings, @_ };
        $missing = $identity->("$root/missing-marker");
    }
    is $missing, undef, 'an unavailable marker supplies no identity';
    is_deeply \@warnings, [], 'an unavailable marker starts no read or close';

    {
        no warnings 'redefine';
        my $reads = 0;
        local *Test::Mutation::Shim::_native_marker_read = sub {    ## no critic (Subroutines::ProtectPrivateSubs Variables::ProtectPrivateVars)
            $reads++;
            return;
        };
        is $identity->($valid), undef, 'a failed first read supplies no identity';
        is $reads,              1,     'a failed first read starts no lookahead read';
    }
    {
        no warnings 'redefine';
        my $reads = 0;
        local *Test::Mutation::Shim::_native_marker_read = sub {    ## no critic (Subroutines::ProtectPrivateSubs Variables::ProtectPrivateVars)
            my ( undef, $buffer ) = @_;
            $reads++;
            ${$buffer} = '7-101' if $reads == 1;
            return 0;
        };
        is $identity->($valid), undef, 'a zero-byte first read rejects bytes left in its buffer';
        is $reads,              2,     'a zero-byte first read receives one end-of-file check';
    }
    {
        no warnings 'redefine';
        my $reads = 0;
        local *Test::Mutation::Shim::_native_marker_read = sub {    ## no critic (Subroutines::ProtectPrivateSubs Variables::ProtectPrivateVars)
            my ( undef, $buffer ) = @_;
            $reads++;
            if ( $reads == 1 ) {
                ${$buffer} = '7-101';
                return 5;
            }
            return;
        };
        is $identity->($valid), undef, 'a failed lookahead read supplies no identity';
        is $reads,              2,     'a short first read receives one lookahead read';
    }
    {
        no warnings 'redefine';
        local *Test::Mutation::Shim::_native_marker_close = sub {    ## no critic (Subroutines::ProtectPrivateSubs Variables::ProtectPrivateVars)
            CORE::close( $_[0] );
            return 0;
        };
        is $identity->($valid), undef, 'a marker that fails to close supplies no identity';
    }
};

subtest 'the native command associates replies with one inherited recording directory' => sub {
    write_file( "$root/HandleFixture.pm", <<'PERL' );
package HandleFixture;
use strict;
use warnings;
use Scalar::Util qw(weaken);
our ( $closed_hints, @owners, %identities );
BEGIN {
    *CORE::GLOBAL::closedir = sub (*) {
        my $closed = CORE::closedir($_[0]);
        $closed_hints = $closed if caller eq 'Test::Mutation::Shim';
        return $closed;
    };
    *CORE::GLOBAL::readdir = sub (*) {
        if ( wantarray && caller eq 'Test::Mutation::Shim' ) {
            my @entries = CORE::readdir( $_[0] );
            return sort @entries;
        }
        return CORE::readdir( $_[0] );
    };
    *CORE::GLOBAL::stat = sub (;$) {
        my ($file) = @_;
        return CORE::stat($file) unless ref $file && defined fileno($file) && exists $identities{fileno($file)};
        my ($path, $inode) = @{$identities{fileno($file)}};
        my @stat = CORE::stat($path);
        @stat[0, 1] = (7, $inode) if @stat;
        return @stat;
    };
    $INC{'Win32API/File.pm'} = __FILE__;
}

package Win32API::File;
use strict;
use warnings;
my @roles = split /,/, $ENV{CANDIDATE_HANDLES};
my %identity = (
    first => ['first', 101], second => ['second', 102],
    unregistered => ['unregistered', 103], file => ['file', 104], zero => ['first', 0],
);
sub FILE_TYPE_DISK { return 1 }
sub GetFileType {
    my ($number) = @_;
    die "the hint directory is still open" unless $HandleFixture::closed_hints;
    for my $owner (@HandleFixture::owners) {
        die "an adopted handle closed during enumeration" unless defined $owner && defined fileno($owner);
    }
    return $roles[$number] eq 'pipe' ? 3 : 1;
}
sub OsFHandleOpen {
    my ($handle, $number, $mode) = @_;
    my $role = $roles[$number];
    die "adopted a non-disk handle" if $role eq 'pipe';
    return 0 if $role eq 'stale';
    die "unexpected access mode $mode" unless $mode eq 'rb';
    open $handle, '<', 'file' or die "open a handle: $!";
    $HandleFixture::identities{fileno($handle)} = $identity{$role};
    push @HandleFixture::owners, $handle;
    Scalar::Util::weaken($HandleFixture::owners[-1]);
    return 1;
}
1;
PERL
    for my $directory (qw(first second unregistered records/7-101 records/7-102 records/7-104 records/7-0)) {
        mkdir "$root/$directory" or die "create $directory: $!";
    }
    write_file( "$root/file", 'ordinary file' );
    my %identity = (
        first        => '7-101',
        second       => '7-102',
        unregistered => '7-103',
        file         => '7-104',
        zero         => '7-0',
        pipe         => '7-101',
        stale        => '7-101',
    );
    my @cases = ( [ 'first,first', '7-101' ], [ 'first,second', undef ], [ 'stale,pipe', undef ], );
    for my $invalid (qw(pipe stale file zero unregistered)) {
        push @cases, [ "$invalid,first", '7-101' ], [ "first,$invalid", '7-101' ];
    }
    push @cases, [ 'first,first', undef,   [ '7-102',     '7-102' ],     'reused marker numbers' ];
    push @cases, [ 'first,first', undef,   [ 'malformed', 'malformed' ], 'malformed marker identities' ];
    push @cases, [ 'first,first', '7-101', [ 'malformed', '7-101' ],     'an invalid marker before a valid marker' ];
    push @cases, [ 'first,first', '7-101', [ '7-102',     '7-101' ],     'a mismatched marker before a valid marker' ];
    my $sequence = 0;
    for my $case (@cases) {
        my ( $roles, $wanted, $markers, $label ) = @$case;
        my @roles = split /,/, $roles;
        $markers ||= [ map { $identity{$_} } @roles ];
        write_file( "$root/records/handle-$_", $markers->[$_] ) for 0, 1;
        my $reply = "$root/reply-" . $sequence++;
        my $run   = run_bare(
            root => $root,
            env  => { CANDIDATE_HANDLES => $roles },
            args => [ "-I$root", '-MHandleFixture', $script, '--native-record-directory', "$root/records", $reply ]
        );
        $label ||= $roles;
        is $run->{status}, defined($wanted) ? 0 : 1, "$label gives the expected resolver status" or diag $run->{stderr};
        is scalar reply_bytes($reply), $wanted,      "$label publishes only an unambiguous registered directory";
    }
};

done_testing;
