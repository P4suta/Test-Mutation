use v5.36;
use Test2::V0;
use lib 't/lib', 'xt/discovery/lib';
use Discovery::Faults;
use Gate;

my %state;
is Discovery::Faults::repeated_signal_request( \%state, 'TERM', 1, 0 ), 'TERM',
  'the first reached moment requests the signal';
ok !$state{again}, 'the second delivery is not credited with the first request';
is Discovery::Faults::repeated_signal_request( \%state, 'TERM', 1, 1 ), undef,
  'an undefined observation rearms delivery even when cleanup is already visible';
ok !$state{again}, 'rearming alone does not credit the cleanup request';
is Discovery::Faults::repeated_signal_request( \%state, 'TERM', 1, 1 ), 'TERM',
  'the cleanup moment requests the signal after rearming';
ok $state{again}, 'the delivered cleanup request receives credit';
is Discovery::Faults::repeated_signal_request( \%state, 'TERM', 1, 1 ), undef,
  'the completed state makes no third request';

subtest 'the transition rejects cleanup before the first request' => sub {
    my %early;
    is Discovery::Faults::repeated_signal_request( \%early, 'TERM', 0, 1 ), undef,
      'cleanup cannot receive credit before the first request';
    ok !$early{again}, 'an early cleanup observation remains uncredited';
};

my %transient;
is Discovery::Faults::repeated_signal_request( \%transient, 'TERM', 1, 0 ), 'TERM',
  'a transient sequence starts with the first request';
is Discovery::Faults::repeated_signal_request( \%transient, 'TERM', 1, 1 ), undef,
  'a transient cleanup observation still rearms delivery';
is Discovery::Faults::repeated_signal_request( \%transient, 'TERM', 1, 0 ), undef,
  'an ended cleanup moment cannot receive the second signal';
ok !$transient{again}, 'an ended cleanup moment remains uncredited';
is Discovery::Faults::repeated_signal_request( \%transient, 'TERM', 1, 1 ), 'TERM',
  'a later active cleanup moment receives the second signal';
ok $transient{again}, 'the latched cleanup request receives credit';

Gate::checked( 'signal request transitions', 15, at_least => 15 );
done_testing;
