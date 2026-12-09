package Test::Mutation::Try;
use v5.36;
use Scalar::Util    ();
use Types::Standard qw(CodeRef Defined Dict Enum Optional);
use Type::Params    qw(signature_for);
use Test::Mutation::Signals;

our $VERSION = '0.001';

signature_for attempt => (
    positional => [ CodeRef, Enum [qw(failure interruption)], { default => 'failure' } ],
    returns    => Dict [ value => Defined ] | Dict [ error => Defined ],
);

sub _outcome ( $code, $catches ) {
    my $value;
    my $lived = eval { $value = $code->(); 1 };
    return { value => $value } if $lived;
    my $error       = $@;
    my $interrupted = Scalar::Util::blessed($error) && $error->isa('Test::Mutation::Interrupted');
    die $error if $catches eq 'failure' && $interrupted;    ## no critic (ErrorHandling::RequireCarping)
    return { error => $error };
}

sub attempt ( $code, $catches ) {
    return _outcome( $code, $catches );
}

signature_for attempt_effect => (
    positional => [ CodeRef, Enum [qw(failure interruption)], { default => 'failure' } ],
    returns    => Dict [ error => Optional [Defined] ],
);

sub attempt_effect ( $code, $catches ) {
    my $outcome = _outcome( sub { $code->(); return }, $catches );
    delete $outcome->{value};
    return $outcome;
}

signature_for with_cleanup => ( positional => [ CodeRef, CodeRef ], returns => Defined );

sub with_cleanup ( $code, $cleanup ) {
    my $owner   = $$;
    my $attempt = _outcome( $code, 'interruption' );

    # A process that the code started holds no part of what the cleanup releases.
    # A deferral passes a value on, so the list of what the cleanup returns stands in for its value.
    Test::Mutation::Signals::deferred( sub { return [ $cleanup->() ] } ) if $$ == $owner;
    die $attempt->{error}                                                if exists $attempt->{error};    ## no critic (ErrorHandling::RequireCarping)
    return Defined->assert_return( $attempt->{value} );
}

1;

__END__

=head1 NAME

Test::Mutation::Try - the one place of the driver that catches an exception

=head1 SYNOPSIS

    my $attempt = Test::Mutation::Try::attempt( sub { return read_settings($path) } );
    my $settings = exists $attempt->{error} ? {} : $attempt->{value};

    my $result = Test::Mutation::Try::with_cleanup( sub { return measure($copy) }, sub { remove($copy) } );

=head1 DESCRIPTION

Code that catches an error decides what the error means, and a catch in many places decides it in many ways.
The driver catches in this module alone.
An interruption by a signal passes every catch that did not ask for it, so no place turns it into another error.

=head1 FUNCTIONS

=head2 attempt

Runs the code and returns a hash with its C<value>, or with the C<error> that ended it.
The code returns a defined value.
The second argument names what the call catches, and C<failure> is its default.
An interruption dies on through such a call, and the word C<interruption> returns it as the error too.

=head2 attempt_effect

Runs the callback in void context and returns an empty hash reference on success.
On failure, the C<error> field holds the original exception.
The second argument controls interruptions as in C<attempt>.

=head2 with_cleanup

Runs the code, then the cleanup, and returns the value of the code or dies with its error.
The cleanup runs after a value, an error, and an interruption alike, and a signal waits until it has ended.
It runs in the process that made the call alone.
A cleanup that dies ends the call with its own error.

=cut
