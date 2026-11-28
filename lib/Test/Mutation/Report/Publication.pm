package Test::Mutation::Report::Publication;
use v5.36;
use Cwd             ();
use Digest::SHA     ();
use Fcntl           qw(LOCK_EX LOCK_NB O_CREAT O_EXCL O_NOFOLLOW O_NONBLOCK O_RDONLY O_RDWR SEEK_SET S_ISREG);
use File::Spec      ();
use Types::Standard qw(ArrayRef Dict GlobRef HashRef Int Maybe Optional Str StrMatch Undef);
use Type::Params    qw(signature_for);
use Test::Mutation::Error;

our $VERSION = '0.001';

my $NAME      = '.test-mutation-outputs';
my @FILES     = qw(mutation.json mutation.html);
my $HEX       = qr/[0-9a-f]{64}/;
my $DIGEST    = StrMatch [qr/\A$HEX\z/];
my $RECORD    = Dict [ map { ( $_ => Optional [$DIGEST] ) } @FILES ];
my $MAX_BYTES = 256;

signature_for directory_lock => ( positional => [ Str, Int, Str ], returns => Maybe [GlobRef] );

sub directory_lock ( $directory, $mode, $display ) {
    if ( $^O eq 'MSWin32' ) {
        require Test::Mutation::Report::Windows;
        return Test::Mutation::Report::Windows::directory_lock( $directory, $mode, $display );
    }
    sysopen my $handle, $directory, O_RDONLY
      or Test::Mutation::Error::raise( 'directory-unopenable', path => $display, reason => "$!" );
    return $handle if flock $handle, $mode;
    return if $mode & LOCK_NB && ( $!{EWOULDBLOCK} || $!{EAGAIN} );
    return Test::Mutation::Error::raise( 'file-unwritable', path => $display, reason => "$!" ) if $mode & LOCK_EX;
    return Test::Mutation::Error::raise( 'file-unreadable', path => $display, reason => "$!" );
}

sub _seal ( $relative, @digests ) {
    my $path = length $relative ? $relative : q{.};
    if ( $^O eq 'MSWin32' ) {
        require Test::Mutation::Windows::Path;
        $path = Test::Mutation::Windows::Path::characters($path);
    }
    utf8::encode($path) if utf8::is_utf8($path);
    return Digest::SHA::sha256_hex( join "\0", $path, @digests );
}

signature_for names => ( positional => [], returns => ArrayRef [Str] );

sub names () {
    return [ $NAME, @FILES ];
}

signature_for outputs => ( positional => [ Str, Str ], returns => HashRef [ Maybe [Str] ] );

sub outputs ( $directory, $relative ) {
    my $path   = "$directory/$NAME";
    my $input  = _marker( $path, O_RDONLY ) or return {};
    my $values = _outputs( $input, $relative );
    close $input or Test::Mutation::Error::raise( 'file-unclosable', path => $path, reason => "$!" );
    return $values;
}

sub _marker ( $path, $mode ) {
    my $create = $mode & O_CREAT;
    if ( $^O eq 'MSWin32' ) {
        require Test::Mutation::Report::Windows;
        return Test::Mutation::Report::Windows::marker( $path, $mode & O_RDWR ? 1 : 0, $create ? 1 : 0 );
    }
    my $flags = $create ? $mode | O_EXCL : $mode | O_NOFOLLOW | O_NONBLOCK;
    my $handle;
    return $handle if sysopen $handle, $path, $flags, oct '600';
    return if !$create || $!{EEXIST};
    return Test::Mutation::Error::raise( 'file-unwritable', path => $path, reason => "$!" );
}

sub _outputs ( $input, $relative ) {
    my ( $mode, $links ) = ( stat $input )[ 2, 3 ];
    return {} unless S_ISREG($mode);
    return {} if $links != 1 || $mode & oct '111';
    my $size = sysread( $input, my $text, $MAX_BYTES );
    return {} if !defined $size || $size >= $MAX_BYTES;
    my ( $seal, @values ) = split /\n/, $text, -1;
    return {} unless @values == 3 && pop(@values) eq q{} && $seal eq _seal( $relative, @values );
    return {} if grep { $_ ne q{-} && $_ !~ /\A$HEX\z/ } @values;
    return { $NAME => undef, map { $values[$_] ne q{-} ? ( $FILES[$_] => $values[$_] ) : () } 0 .. $#FILES };
}

signature_for record => ( positional => [ Str, Str, $RECORD ], returns => Undef );

sub record ( $root, $directory, $digests ) {
    my $relative = File::Spec->abs2rel( Cwd::abs_path($directory), Cwd::abs_path($root) );
    my @parts    = File::Spec->splitdir($relative);
    return if File::Spec->file_name_is_absolute($relative) || @parts && $parts[0] eq File::Spec->updir;
    $relative = join q{/}, @parts;
    my $path = "$directory/$NAME";
    my $old  = {};
    my $file = _marker( $path, O_RDWR | O_CREAT );
    if ( !$file ) {
        $file = _marker( $path, O_RDWR ) or return;
        $old  = _outputs( $file, $relative );
        return unless exists $old->{$NAME};
        sysseek $file, 0, SEEK_SET or Test::Mutation::Error::raise( 'file-unwritable', path => $path, reason => "$!" );
    }
    my %values = ( %$old, %$digests );
    my @slots  = map { $values{$_} || q{-} } @FILES;
    my $text   = join "\n", _seal( $relative, @slots ), @slots, q{};
    my $size   = syswrite $file, $text;
    Test::Mutation::Error::raise( 'file-unwritable', path => $path, reason => "$!" )
      if !defined $size || $size != length $text;
    close $file or Test::Mutation::Error::raise( 'file-unclosable', path => $path, reason => "$!" );
    return;
}

1;

__END__

=head1 NAME

Test::Mutation::Report::Publication - identify unchanged reports at their published paths

=head1 FUNCTIONS

=head2 directory_lock

Acquires a shared or exclusive lock for a report directory until the caller closes the handle.
A nonblocking request returns an undefined value when another lock excludes it.

=head2 names

Returns the names a publisher can change while holding its directory lock.

=head2 record

Records the SHA-256 digests of published UTF-8 bytes in the report directory under the publisher's directory lock.
The project-relative directory and both digests identify the record.
An external report directory or an unrelated file at the metadata path receives no record.

=head2 outputs

Returns the expected digest of each published report in the supplied project-relative directory.
A recognized metadata file has an undefined digest in the returned hash.

=cut
