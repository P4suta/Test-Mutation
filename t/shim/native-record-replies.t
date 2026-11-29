use strict;
use warnings;
use Test::More;
use lib 't/shim/lib';
use ShimHarness qw(lib_dir project run_bare write_file);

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

done_testing;
