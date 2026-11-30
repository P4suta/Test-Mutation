package BoundedWindowsProcessCapture::LaunchFailure;
use v5.36;
use overload q{""} => sub ( $self, @ ) { return $self->{message} }, fallback => 1;

sub new ( $class, $error ) {
    return bless { message => "start Windows capture: Windows error $error\n" }, $class;
}

1;
