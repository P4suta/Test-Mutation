use v5.36;
use Test2::V0;
use Digest::SHA ();
use Errno       ();
use File::Temp  ();

## no critic (Variables::ProhibitPackageVars)
our ( $close_at, $close_calls, $deny_rollback_source, $deny_source, $deny_target, $rename_denials, $short_stage_write );
## use critic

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
        my $denied = (
            !$rename_denials && ( ( defined $deny_source && $source eq $deny_source )
                || ( defined $deny_target && $target eq $deny_target ) )
          )
          || ( $rename_denials == 1 && defined $deny_rollback_source && $source eq $deny_rollback_source );
        return CORE::rename( $source, $target ) unless $denied;
        $rename_denials++;
        $! = Errno::EACCES();    ## no critic (Variables::RequireLocalizedPunctuationVars)
        return 0;
    };
    *CORE::GLOBAL::syswrite = sub : prototype(*$;$$) (@arguments) {
        if ( $short_stage_write && caller eq 'Test::Mutation::CLI' ) {
            $! = Errno::EIO();    ## no critic (Variables::RequireLocalizedPunctuationVars)
            return 1;
        }
        return CORE::syswrite( $arguments[0], $arguments[1] ) if @arguments == 2;
        return CORE::syswrite( $arguments[0], $arguments[1], $arguments[2] ) if @arguments == 3;
        return CORE::syswrite( $arguments[0], $arguments[1], $arguments[2], $arguments[3] );
    };
}

use lib 't/contract/lib', 't/e2e/lib';
use Fixture qw(write_file);
use Samples;
use Test::Mutation::CLI;
use Test::Mutation::Report::Publication;
use Test::Mutation::Settings;
use Test::Mutation::Source;
use Test::Mutation::Tree;

my $root      = File::Temp::tempdir( CLEANUP => 1 );
my $directory = "$root/reports";
my $config    = Test::Mutation::Settings::of_call( { root => $root, report_dir => 'reports' } );
my $result    = Samples::result( statuses => ['Killed'] );
my @paths     = ( ( map { "$directory/mutation.$_" } qw(json html) ), "$directory/.test-mutation-outputs" );

sub seed () {
    my @previous = ( "previous json\n", "previous html\n" );
    write_file( $paths[$_], $previous[$_] ) for 0 .. $#previous;
    Test::Mutation::Report::Publication::record(
        $root,
        $directory,
        {
            'mutation.json' => Digest::SHA::sha256_hex( $previous[0] ),
            'mutation.html' => Digest::SHA::sha256_hex( $previous[1] )
        }
    );
    return [ map { Test::Mutation::Source::read_bytes($_) } @paths ];
}

sub publish () {
    return [ Test::Mutation::CLI->can('_file_reports')->( $result, $config, [qw(json html)] ) ];
}

sub stable () {
    return [ map { -e $_ || -l $_ ? Test::Mutation::Source::read_bytes($_) : undef } @paths ];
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

subtest 'a recoverable rollback failure retains the original transaction error' => sub {
    my $before = seed();
    local $deny_target          = $paths[1];
    local $deny_rollback_source = $paths[0];
    local $rename_denials       = 0;
    like dies { publish() }, qr/cannot rename reports\/mutation[.]html/,
      'the failed install remains the transaction error';
    is stable(),        $before, 'the preceding generation replaces an installed report that could not move aside';
    is $rename_denials, 2,       'the injected install and rollback failures both occurred';
};

subtest 'a rollback removes an installed format with no preceding file' => sub {
    seed();
    unlink $paths[0] or die "remove preceding JSON report: $!";
    unlink $paths[2] or die "remove preceding publication receipt: $!";
    Test::Mutation::Report::Publication::record( $root, $directory,
        { 'mutation.html' => Digest::SHA::sha256_hex( Test::Mutation::Source::read_bytes( $paths[1] ) ) } );
    my $before = stable();
    local $deny_target          = $paths[1];
    local $deny_rollback_source = $paths[0];
    local $rename_denials       = 0;
    like dies { publish() }, qr/cannot rename reports\/mutation[.]html/,
      'the failed install remains the transaction error';
    is stable(), $before, 'rollback removes a newly introduced report that could not move back to its stage';
};

subtest 'the publication receipt closes before any stable path changes' => sub {
    my $before = seed();
    local $close_at    = 3;
    local $close_calls = 0;
    like dies { publish() }, qr/cannot close .*?[.]test-mutation-outputs/,
      'the failed receipt close reaches the caller';
    is stable(), $before, 'a failed receipt close preserves the preceding report generation';
};

subtest 'a partial staged write preserves the preceding generation' => sub {
    my $before = seed();
    local $short_stage_write = 1;
    like dies { publish() }, qr/cannot write reports\/mutation[.](?:json|html)/, 'the partial write reaches the caller';
    is stable(), $before, 'no stable path changes after a partial write';
};

subtest 'a receipt install failure restores every report and the receipt' => sub {
    my $before = seed();
    local $deny_target    = Test::Mutation::Tree::physical($directory) . '/.test-mutation-outputs';
    local $rename_denials = 0;
    like dies { publish() }, qr/cannot rename .*?[.]test-mutation-outputs/,
      'the failed receipt install reaches the caller';
    is stable(), $before, 'the receipt and every report roll back together';
};

done_testing;
