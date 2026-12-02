use v5.36;
use Test2::V0;
use lib 't/lib';
use BoundedWindowsProcessCapture ();
use Encode                       ();

## no critic (Modules::RequireFilenameMatchesPackage)
{

    package Local::OrderedEnvironment;

    sub TIEHASH  ( $class, $pairs )   { return bless { pairs => $pairs, index => 0 }, $class }
    sub FIRSTKEY ($self)              { $self->{index} = 0; return $self->{pairs}[0][0] }
    sub NEXTKEY  ( $self, $previous ) { return $self->{pairs}[ ++$self->{index} ][0] }

    sub FETCH ( $self, $key ) {
        for my $pair ( $self->{pairs}->@* ) { return $pair->[1] if $pair->[0] eq $key }
        return;
    }
    sub SCALAR ($self) { return scalar $self->{pairs}->@* }
}
## use critic

sub Local::ReadyWindowsStreams::read_stream ( $self, $index ) {
    ++$self->{reads}[$index];
    return if $self->{reads}[$index] > 3;
    return 'x' x 64;
}

my $process = bless { reads => [ 0, 0 ] }, 'Local::ReadyWindowsStreams';
my $state   = {
    bytes      => [ q{}, q{} ],
    open       => [ 1,   1 ],
    remaining  => 64,
    overflowed => 0,
};
BoundedWindowsProcessCapture::_drain_streams( $process, $state );    ## no critic (Subroutines::ProtectPrivateSubs)
is $process->{reads},    [ 1, 1 ], 'one completion pass reads each ready stream once';
is $state->{overflowed}, 1,        'the second ready stream reports the shared limit';

is BoundedWindowsProcessCapture::_validate(                          ## no critic (Subroutines::ProtectPrivateSubs)
    command      => ['perl'],
    output_limit => 1,
    timeout      => 1
  ),
  undef,
  'omitted Windows input remains distinct from an explicit empty byte string';

{
    local %ENV = ();
    tie my %environment, 'Local::OrderedEnvironment', [ [ PATH => 'replacement' ], [ Path => undef ] ];
    my ( undef, undef, undef, $wide ) =
      BoundedWindowsProcessCapture::_launch_arguments( ['perl'], 'C:\\work', \%environment );    ## no critic (Subroutines::ProtectPrivateSubs)
    my @variables = grep { length } split /\0/, Encode::decode( 'UTF-16LE', $wide );
    is [ grep { /^PATH=/ } @variables ], ['PATH=replacement'],
      'an inherited case variant cannot delete an explicit Windows environment value';
}

done_testing;
