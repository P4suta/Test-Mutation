package Test::Mutation::Pool::Windows;
use v5.36;
use parent 'IO::Select';
use Encode                 ();
use File::Spec::Win32      ();
use POSIX                  ();
use Scalar::Util           ();
use XSLoader               ();
use Types::Standard        qw(ArrayRef Bool Dict HashRef InstanceOf Int Maybe Optional Ref Str Tuple Undef);
use Types::Common::Numeric qw(PositiveInt PositiveOrZeroNum);
use Type::Params           qw(signature_for);
use Test::Mutation::Witness;
use Test::Mutation::Signals;
use Test::Mutation::Windows::Path;

our $VERSION = '0.001';

my $LAUNCH = Dict [
    command     => ArrayRef [Str],
    cwd         => Str,
    env         => HashRef [ Maybe [Str] ],
    observation => Optional [ Dict [ directory => Str, descriptor => PositiveInt ] ],
];

signature_for selector => ( positional => [], returns => InstanceOf [__PACKAGE__] );

sub selector () {
    XSLoader::load( 'Test::Mutation', $VERSION ) unless __PACKAGE__->can('_new_port');
    return bless { observations => {}, port => _new_port(), streams => 0 }, __PACKAGE__;
}

signature_for can_read => ( method => 1, positional => [PositiveOrZeroNum], returns => Undef );

sub can_read ( $self, $seconds ) {
    _wait( $self->{port}, Test::Mutation::Signals::pending() ? 0 : POSIX::ceil( $seconds * 1000 ) );
    return;
}

signature_for count => ( method => 1, positional => [], returns => Int );

sub count ($self) {
    return 1 + $self->{streams};
}

signature_for spawn => (
    method     => 1,
    positional => [$LAUNCH],
    returns    => Tuple [ Maybe [ InstanceOf ['Test::Mutation::Pool::Windows::Process'] ], Int ],
);

sub spawn ( $self, $task ) {
    return _launch_task( $self, $task, 0 );
}

signature_for run_command => ( positional => [ ArrayRef [Str], Str ], returns => Tuple [ Int, Bool, Str ] );

sub run_command ( $command, $cwd ) {
    my $selector = selector();
    my ( $process, $code ) = _launch_task( $selector, { command => $command, cwd => $cwd, env => {} }, 1 )->@*;
    return [ -1, $code == 2 || $code == 3 ? 1 : 0, "Windows error $code" ] unless $process;
    my $exit;
    while ( !defined( $exit = $process->exit_code ) ) {
        $selector->can_read(1);
        Test::Mutation::Signals::check();
    }

    # The release of the process waits a bounded time for the job to hold no process, and a native owner keeps a job past it.
    $process->terminate_job;
    return [ $exit << 8, 0, q{} ];
}

sub _child_environment ($overrides) {
    my $characters = \&Test::Mutation::Windows::Path::characters;
    my @entries;
    my $inherited = Encode::decode( 'UTF-16LE', _environment_strings() );
    while ( $inherited =~ /(?:\A|(?<=\0))(=?[^=\0]+)=([^\0]*)\0/g ) {
        my ( $name, $value ) = ( $1, $2 );
        push @entries, [ _wide($name), $name, $value ];
    }
    for my $key ( sort keys %$overrides ) {
        my $name  = $characters->($key);
        my $value = $overrides->{$key};
        push @entries, [ _wide($name), $name, defined $value ? $characters->($value) : undef ];
    }

    # Perl's stable sort places a task override after its inherited entry.
    my ( @variables, $previous );
    my $search = q{};
    for my $entry ( reverse sort { _compare_names( $a->[0], $b->[0] ) } @entries ) {
        my ( $wide, $name, $value ) = @$entry;
        next if defined $previous && !_compare_names( $wide, $previous );
        $previous = $wide;
        next unless defined $value;
        push @variables, "$name=$value";
        $search = $value if $name =~ /\APATH\z/iaa;
    }
    return ( join( "\0", reverse @variables ), $search );
}

sub _launch_task ( $self, $task, $relay ) {
    my $characters = \&Test::Mutation::Windows::Path::characters;
    my ( $block, $search ) = _child_environment( $task->{env} );
    my $cwd     = $characters->( $task->{cwd} );
    my @command = map { $characters->($_) } $task->{command}->@*;
    my $program = $command[0];
    $program = File::Spec::Win32->rel2abs( $program, $cwd ) if $program =~ m{[/:\\]};
    my $path = join q{;}, map { File::Spec::Win32->rel2abs( $_, $cwd ) } $cwd, split /;/, $search;
    my ( $owner, $witness ) =
      $task->{observation} ? Test::Mutation::Witness::native_handle( $task->{observation}{directory} ) : ( undef, 0 );
    my ( $process, $code ) = _launch(
        $self->{port}, _wide($program), _wide($path),
        _wide( command_line( \@command ) ),
        _wide( $block . "\0" ),
        _wide($cwd), $witness, $relay, undef
    );

    if ($owner) {
        if ($process) { $self->{observations}{ Scalar::Util::refaddr($process) } = $owner }
        else          { Test::Mutation::Witness::release_native_handle($owner) }
    }
    return [ $process, $code ];
}

signature_for release_observation => ( method => InstanceOf [__PACKAGE__], positional => [Ref], returns => Undef );

sub release_observation ( $self, $process ) {
    my $address = Scalar::Util::refaddr($process);
    my $owner   = $self->{observations}{$address};
    if ($owner) {
        Test::Mutation::Witness::release_native_handle($owner);
        delete $self->{observations}{$address};
    }
    return;
}

sub _wide ($text) {
    return Encode::encode( 'UTF-16LE', $text . "\0" );
}

signature_for command_line => ( positional => [ ArrayRef [Str] ], returns => Str );

sub command_line ($command) {
    return join q{ }, map { _quote($_) } @$command;
}

sub _quote ($argument) {
    return $argument if length($argument) && $argument !~ /[\s"]/;
    $argument                                          =~ s{(\\*)"}{$1$1\\"}g;
    $argument                                          =~ s{(\\+)\z}{$1$1};
    return qq{"$argument"};
}

1;

__END__

=head1 NAME

Test::Mutation::Pool::Windows - run test commands in Windows job objects

=head1 DESCRIPTION

L<Test::Mutation::Pool> passes each argument to the Windows executable through its C runtime command line.

=head1 FUNCTIONS

=head2 selector

Opens the I/O completion port for a pool and loads the Windows adapter on first use.

=head2 command_line

Encodes an array of arguments as a Windows C runtime command line.

=head2 run_command

Runs a command in the requested working directory with the caller's standard input, output, and error handles.
Returns the wait status, whether a missing executable prevented launch, and the launch error message.

=head1 METHODS

=head2 spawn

Starts a task in a new Windows job and returns its process and process ID.
A failed launch returns an undefined process and a Windows error code.

=head2 can_read

Waits for a completion or the specified number of seconds.
The pool reads the completed operations from each process.

=head2 count

Returns the number of open streams plus the completion port.

=head2 release_observation

Releases the inherited directory handle after its native job and captured streams finish.

=cut
