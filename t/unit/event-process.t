use v5.36;
use Test::Mutation::Event;

my ( $child, $clock, $events ) = ( undef, 0, 0 );
Test::Mutation::Event::during(
    sub { ++$events },
    sub {
        $clock += 5;
        $child = fork;
        die "fork: $!" unless defined $child;
        Test::Mutation::Event::checkpoint();
        return 1;
    },
    sub { return $clock }
);
exit $events unless $child;
waitpid $child, 0;
my $status = $?;

# Start the test harness after the interpreter has released the inherited progress watch.
require Test::More;
Test::More::is( $status, 0, 'the child leaves the inherited progress stream alone' );
Test::More::is( $events, 1, 'the parent publishes its own progress tick' );
Test::More::done_testing();
