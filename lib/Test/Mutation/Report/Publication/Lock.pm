package Test::Mutation::Report::Publication::Lock;
use v5.36;

our $VERSION = '0.001';

sub CLONE_SKIP ($self) { return 1 }

1;
