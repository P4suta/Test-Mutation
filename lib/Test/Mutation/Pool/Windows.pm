package Test::Mutation::Pool::Windows;
use v5.36;
use parent 'IO::Select';
use Encode                 ();
use File::Spec::Win32      ();
use POSIX                  ();
use XSLoader               ();
use Types::Standard        qw(ArrayRef Bool Defined HashRef InstanceOf Int Maybe Str Tuple Undef);
use Types::Common::Numeric qw(PositiveOrZeroNum);
use Type::Params           qw(signature_for);
use Test::Mutation::Witness;
use Test::Mutation::Signals;

our $VERSION = '0.001';

signature_for selector => ( positional => [], returns => InstanceOf [__PACKAGE__] );

sub selector () {
    XSLoader::load( 'Test::Mutation', $VERSION ) unless __PACKAGE__->can('_new_port');
    return bless { port => _new_port(), streams => 0 }, __PACKAGE__;
}

signature_for can_read => ( method => 1, positional => [PositiveOrZeroNum], returns => Undef );

sub can_read ( $self, $seconds ) {
    _wait( $self->{port}, POSIX::ceil( $seconds * 1000 ) );
    return;
}

signature_for count => ( method => 1, positional => [], returns => Int );

sub count ($self) {
    return 1 + $self->{streams};
}

signature_for spawn => (
    method     => 1,
    positional => [ HashRef [Defined] ],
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
    $process->end_job;
    return [ $exit << 8, 0, q{} ];
}

sub _launch_task ( $self, $task, $relay ) {
    my %env = map { uc($_) => $ENV{$_} } keys %ENV;
    for my $key ( keys $task->{env}->%* ) {
        if ( defined $task->{env}{$key} ) { $env{ uc $key } = $task->{env}{$key} }
        else                              { delete $env{ uc $key } }
    }
    my $block   = join "\0", map { "$_=$env{$_}" } sort keys %env;
    my $cwd     = $task->{cwd};
    my $program = $task->{command}[0];
    $program = File::Spec::Win32->rel2abs( $program, $cwd ) if $program =~ m{[/:\\]};
    my $search = defined $env{PATH} ? $env{PATH} : q{};
    my $path   = join q{;}, map { File::Spec::Win32->rel2abs( $_, $cwd ) } $cwd, split /;/, $search;
    my ( $owner, $witness ) =
      $task->{observation} ? Test::Mutation::Witness::native_handle( $task->{observation}{directory} ) : ( undef, 0 );
    return [
        _launch(
            $self->{port}, _wide($program), _wide($path),
            _wide( command_line( $task->{command} ) ),
            _wide( $block . "\0" ),
            _wide( $task->{cwd} ),
            $witness, $relay
        )
    ];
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

=cut
