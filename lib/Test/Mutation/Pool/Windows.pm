package Test::Mutation::Pool::Windows;
use v5.36;

our $VERSION = '0.001';

sub _command_line ($command) {
    return join q{ }, map { _quote($_) } @$command;
}

sub _quote ($argument) {
    return $argument if length($argument) && $argument !~ /[\s"]/;
    $argument =~ s{(\\*)"}{$1$1\\"}g;
    $argument =~ s{(\\+)\z}{$1$1};
    return qq{"$argument"};
}

1;

__END__

=head1 NAME

Test::Mutation::Pool::Windows - run test commands in Windows job objects

=head1 DESCRIPTION

L<Test::Mutation::Pool> passes each argument to the Windows executable through its C runtime command line.

=cut
