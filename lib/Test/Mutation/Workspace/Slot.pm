package Test::Mutation::Workspace::Slot;
use v5.36;
use File::Basename  ();
use File::Temp      ();
use List::Util      qw(uniq);
use Types::Standard qw(ArrayRef Dict HashRef Str);
use Type::Params    qw(signature_for);
use Test::Mutation::Error;
use Test::Mutation::Source;
use Test::Mutation::Tree;
use Test::Mutation::Try;

our $VERSION = '0.001';

my $PRODUCTS = Dict [ twins => HashRef [Str], generated => HashRef [Str] ];

signature_for products => ( positional => [ Str, Str, Str ], returns => $PRODUCTS );

sub products ( $root, $path, $original ) {
    return _classify_products( $root, $path, $original );
}

sub _classify_products ( $root, $path, $original ) {
    my ( %headers, %generated );
    my @copies = ("blib/$path");
    if ( $path =~ m{\A(?:bin|script)/(.+)\z} ) {
        my $relative = $1;
        push @copies, "blib/script/$relative", 'blib/script/' . File::Basename::basename($relative);
    }
    for my $copy ( uniq @copies ) {
        next unless -f "$root/$copy";
        my $built = Test::Mutation::Source::read_bytes("$root/$copy");
        if ( $built eq $original ) {
            $headers{$copy} = q{};
        }
        elsif ( $copy =~ m{\Ablib/(?:bin|script)/} ) {
            my ( $head, $body ) = $built =~ /\A([#]![^\n]*\n)(.*)\z/s;
            my $source = $original =~ s/\A[#]![^\n]*\n//r;
            $headers{$copy} = $head if defined $body && $body eq $source && $original =~ /\A[#]!/;
        }
        $generated{$copy} = $built unless exists $headers{$copy};
    }
    return { twins => \%headers, generated => \%generated };
}

signature_for twins => ( positional => [ Str, Str, Str ], returns => HashRef [Str] );

sub twins ( $root, $path, $original ) {
    return _classify_products( $root, $path, $original )->{twins};
}

signature_for place => ( positional => [ Str, Str, Str, Str ], returns => ArrayRef [Str] );

sub place ( $root, $path, $original, $mutant ) {
    my $built = _classify_products( $root, $path, $original );
    return install( $root, $path, $mutant, $built->{twins} );
}

signature_for install => ( positional => [ Str, Str, Str, HashRef [Str] ], returns => ArrayRef [Str] );

sub install ( $root, $path, $mutant, $headers ) {
    my @paths = ( $path, sort keys %$headers );
    for my $file (@paths) {
        my $bytes = $mutant;
        $bytes =~ s/\A[#]![^\n]*\n/$headers->{$file}/ if $headers->{$file};
        _replace( $root, $file, $bytes );
    }
    return \@paths;
}

sub _replace ( $root, $relative, $bytes ) {
    my $path      = "$root/$relative";
    my $parent    = File::Basename::dirname($path);
    my $real_root = Test::Mutation::Tree::physical($root);
    my $real      = Test::Mutation::Tree::physical($parent);
    Test::Mutation::Error::raise(
        'file-unwritable',
        path   => $path,
        reason => 'target directory is outside the job copy'
    ) unless defined $real_root && defined $real && Test::Mutation::Tree::contains( $real_root, $real );
    my $target = "$real/" . File::Basename::basename($path);
    my @stat   = stat $target;
    Test::Mutation::Error::raise( 'file-unreadable', path => $path, reason => "$!" ) unless @stat;
    my $made =
      Test::Mutation::Try::attempt( sub { File::Temp->new( TEMPLATE => '.mutation-XXXXXX', DIR => $real ) } );
    Test::Mutation::Error::raise( 'file-unwritable', path => $path, reason => "$made->{error}" )
      if exists $made->{error};
    my $output = $made->{value};
    binmode $output;
    print {$output} $bytes or Test::Mutation::Error::raise( 'file-unwritable', path => $path, reason => "$!" );
    my $mode = $stat[2] & oct '7777';
    chmod $mode, $output->filename
      or Test::Mutation::Error::raise( 'file-mode-unsettable', path => $path, reason => "$!" );
    close $output or Test::Mutation::Error::raise( 'file-unclosable', path => $path, reason => "$!" );
    return if rename $output->filename, $target;
    my $reason = "$!";

    if ( $^O eq 'MSWin32' && !( $mode & oct '200' ) && !-l $target ) {
        require Test::Mutation::Windows::Path;
        require XSLoader;
        XSLoader::load( 'Test::Mutation', $VERSION ) unless __PACKAGE__->can('_replace_readonly');
        my $error = _replace_readonly( map { Test::Mutation::Windows::Path::wide($_) } $output->filename, $target );
        return unless $error;
        $reason = "Windows error $error";
    }
    return Test::Mutation::Error::raise( 'file-unrenamable', path => $path, reason => $reason );
}

1;

__END__

=head1 NAME

Test::Mutation::Workspace::Slot - install a mutation in a private job tree

=head1 FUNCTIONS

=head2 products

Classifies existing built files by content and keeps the original bytes of each generated product.

=head2 twins

Returns the relative paths of matching built files and any replacement interpreter line installed by the build.

=head2 install

Installs the new bytes in the source and the matching products listed by C<products>.

=head2 place

Replaces the source and matching built copies with the supplied bytes and returns their relative paths.
The replacement preserves executable and read-only modes.
On Windows, a read-only destination requires support for C<FileRenameInfoEx> with C<FILE_RENAME_FLAG_IGNORE_READONLY_ATTRIBUTE>.
Windows 10 version 1809 and Windows Server 2019 introduced the flag.
If Windows refuses the rename, the original file retains its contents and attributes.
A built script can retain its installed interpreter line.

=cut
