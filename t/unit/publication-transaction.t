use v5.36;
use Test2::V0;
use Errno      ();
use File::Temp ();

our ( $close_at, $close_calls, $deny_source, $deny_target, $rename_denials );    ## no critic (Variables::ProhibitPackageVars)

BEGIN {
    no warnings 'once';
    *CORE::GLOBAL::close = sub : prototype(;*) (@handle) {
        my $closed = @handle ? CORE::close( $handle[0] ) : CORE::close();
        my $caller = ( caller 1 )[3] || 'main';
        return $closed unless defined $close_at && $caller =~ /::(?:CLI::_publish_report|Publication::publish)\z/;
        return $closed unless ++$close_calls == $close_at;
        $! = Errno::EIO();    ## no critic (Variables::RequireLocalizedPunctuationVars)
        return 0;
    };
    *CORE::GLOBAL::rename = sub : prototype($$) ( $source, $target ) {
        my $denied = !$rename_denials
          && ( ( defined $deny_source && $source eq $deny_source )
            || ( defined $deny_target && $target eq $deny_target ) );
        return CORE::rename( $source, $target ) unless $denied;
        $rename_denials++;
        $! = Errno::EACCES();    ## no critic (Variables::RequireLocalizedPunctuationVars)
        return 0;
    };
}

use lib 't/contract/lib', 't/e2e/lib';
use Fixture qw(write_file);
use Samples;
use Test::Mutation::CLI;
use Test::Mutation::Report::Publication;
use Test::Mutation::Settings;
use Test::Mutation::Source;

my $root      = File::Temp::tempdir( CLEANUP => 1 );
my $directory = "$root/reports";
my $config    = Test::Mutation::Settings::of_call( { root => $root, report_dir => 'reports' } );
my $result    = Samples::result( statuses => ['Killed'] );
my @paths     = map { "$directory/mutation.$_" } qw(json html);

sub seed () {
    write_file( $paths[0], "previous json\n" );
    write_file( $paths[1], "previous html\n" );
    return [ map { Test::Mutation::Source::read_bytes($_) } @paths ];
}

sub publish () {
    return [ Test::Mutation::CLI->can('_file_reports')->( $result, $config, [qw(json html)] ) ];
}

sub stable () {
    return [ map { Test::Mutation::Source::read_bytes($_) } @paths ];
}

subtest 'every staged format closes before any stable path changes' => sub {
    my $before = seed();
    local $close_at    = 2;
    local $close_calls = 0;
    like dies { publish() }, qr/cannot close reports\/mutation[.]html/, 'the second failed close reaches the caller';
    is stable(), $before, 'a failed close preserves every preceding report';
};

subtest 'an install failure restores every report generation' => sub {
    my $before = seed();
    local $deny_target    = $paths[1];
    local $rename_denials = 0;
    like dies { publish() }, qr/cannot rename reports\/mutation[.]html/, 'the failed install names its public path';
    is stable(), $before, 'the earlier install rolls back to the preceding generation';
};

subtest 'a backup failure restores the reports already moved aside' => sub {
    my $before = seed();
    local $deny_source    = $paths[1];
    local $rename_denials = 0;
    like dies { publish() }, qr/cannot rename reports\/mutation[.]html/, 'the failed backup names its public path';
    is stable(), $before, 'the earlier backup returns to its public path';
};

done_testing;
