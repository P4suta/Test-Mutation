use v5.36;
use Test2::V0;
use Config      qw(%Config);
use Fcntl       qw(LOCK_EX LOCK_NB);
use Time::HiRes ();
use lib 't/lib', 'xt/discovery/lib';
use Capability;

BEGIN {
    no warnings 'once';
    *CORE::GLOBAL::alarm = sub ($seconds) { return CORE::alarm( $seconds == 30 ? 2 : $seconds ) };
}

use Discovery::Project;

my $plugin = <<'PERL';
package App::Prove::Plugin::Holder;
use strict;
use warnings;
use Fcntl qw(LOCK_SH);
use POSIX ();
sub load {
    my ( $class, $options ) = @_;
    open my $lease, '<', 'holder' or die "open holder: $!";
    flock $lease, LOCK_SH or die "lock holder: $!";
    my $child = fork;
    die "fork: $!" unless defined $child;
    if ( !$child ) {
        $SIG{TERM} = 'IGNORE';
        alarm 10;
        select undef, undef, undef, 0.01 while -e 'holder' && !-e 'release';
        POSIX::_exit(0);
    }
    close $lease or die "close holder: $!";
    open my $started, '>', 'started' or die "open started: $!";
    print {$started} $options->{args}[0] or die "write started: $!";
    close $started or die "close started: $!";
    if ( $options->{args}[0] eq 'blocked' ) {
        $SIG{TERM} = 'IGNORE';
        select undef, undef, undef, 0.01 while -e 'holder' && !-e 'release';
    }
    return;
}
1;
PERL

sub released ($path) {
    open my $observer, '<', $path or die "open $path: $!";
    for ( 1 .. 40 ) {
        return 1 if flock $observer, LOCK_EX | LOCK_NB;
        Time::HiRes::sleep(0.01);
    }
    return 0;
}

subtest 'prove releases its process group after completion and at its deadline' => sub {
    Capability::has( 'posix-processes', $^O ne 'MSWin32', 'a prove extension forks a background pipe holder' )
      or return;
    for my $mode (qw(completed blocked)) {
        my $project = Discovery::Project->new;
        my $holder  = $project->write( 'holder', q{} );
        $project->write( 'lib/App/Prove/Plugin/Holder.pm', $plugin );
        $project->write( 't/pass.t',                       qq{print "1..1\\nok 1\\n";\n} );
        $project->write( 't/fail.t',                       qq{print "1..1\\nnot ok 1\\n";\n} );
        local $ENV{PERL5LIB} = join $Config{path_sep}, $project->root . '/lib', grep { defined } $ENV{PERL5LIB};

        my $verdicts = $project->proves_with( "-PHolder=$mode", qw(t/pass.t t/fail.t) );
        my $expected = $mode eq 'completed' ? { 't/pass.t' => 'pass', 't/fail.t' => 'fail' } : {};
        is $project->text('started'), $mode,     "$mode launched the pipe holder through App::Prove";
        is $verdicts,                 $expected, "$mode prove returns the verdicts it completed";
        ok released($holder), "$mode prove releases a background process holding its result pipe";
        $project->write( 'release', q{} );
        ok released($holder), "$mode fixture can release its lock independently";
        $project->discard;
    }
};

done_testing;
