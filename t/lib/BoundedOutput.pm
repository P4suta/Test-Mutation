package BoundedOutput;
use v5.36;
use Encode     ();
use File::Spec ();
use POSIX      ();
use Symbol     ();
use utf8       ();

sub new ( $class, %arg ) {
    return bless {
        limit   => $arg{limit},
        used    => 0,
        content => { stdout => q{}, stderr => q{} },
    }, $class;
}

sub _handle ( $self, $stream ) {
    my $handle = Symbol::gensym();
    open $handle, '>', File::Spec->devnull or die "open null descriptor: $!\n";
    tie *{$handle}, __PACKAGE__, $self, $stream, fileno $handle;
    return $handle;
}

sub handles ($self) {
    return map { $self->_handle($_) } qw(stdout stderr);
}

sub _byte_length ($content) {
    return length $content if !utf8::is_utf8($content);
    return length Encode::encode_utf8($content);
}

sub _append ( $self, $stream, @values ) {
    my $content = join q{}, @values;
    my $length  = _byte_length($content);
    die "captured output exceeds $self->{limit}-byte limit\n" if $self->{used} + $length > $self->{limit};
    $self->{content}{$stream} .= $content;
    $self->{used} += $length;
    return 1;
}

sub stdout ($self) {
    return $self->{content}{stdout};
}

sub stderr ($self) {
    return $self->{content}{stderr};
}

sub TIEHANDLE ( $class, $capture, $stream, $descriptor ) {
    return bless { capture => $capture, stream => $stream, descriptor => $descriptor }, $class;
}

sub PRINT ( $self, @values ) {
    die "captured $self->{stream} is closed\n" if $self->{closed};
    my $content = join( defined $, ? $, : q{}, @values );
    $content .= $\ if defined $\;
    $content = Encode::encode( 'UTF-8', $content )
      if defined $self->{layer} && $self->{layer} =~ /encoding[(]UTF-8[)]/i;
    return $self->{capture}->_append( $self->{stream}, $content );
}

sub PRINTF ( $self, $format, @values ) {
    die "captured $self->{stream} is closed\n" if $self->{closed};
    my $content = sprintf $format, @values;
    $content = Encode::encode( 'UTF-8', $content )
      if defined $self->{layer} && $self->{layer} =~ /encoding[(]UTF-8[)]/i;
    return $self->{capture}->_append( $self->{stream}, $content );
}

sub WRITE ( $self, $content, $length, $offset = 0 ) {
    my $slice = substr $content, $offset, $length;
    die "captured $self->{stream} is closed\n" if $self->{closed};
    $self->{capture}->_append( $self->{stream}, $slice );
    return length $slice;
}

sub BINMODE ( $self, $layer = undef ) {
    $self->{layer} = $layer;
    return 1;
}

sub FILENO ($self) {
    return $self->{closed} ? undef : $self->{descriptor};
}

sub CLOSE ($self) {
    return 1 if $self->{closed};
    $self->{closed} = 1;
    my $closed = POSIX::close( delete $self->{descriptor} );
    return defined $closed ? 1 : 0;
}

1;
