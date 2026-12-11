package NoVanishedSharedTemporaries;
use strict;
use warnings;
use Cwd            ();
use File::Basename ();
use File::Spec     ();
use File::Temp     ();
use Scalar::Util   ();

# The harness loads this module into every test process through HARNESS_PERL_SWITCHES.
# Test2 seeds srand with the local date, so parallel test processes draw the same File::Temp names in the shared temporary directory.
# A registered path that vanishes early can return as another process's path, and File::Temp then removes that path.
# A test that lets code remove its temporary paths points TMPDIR at a root that the test owns.

my $owner    = $$;
my $switches = $ENV{HARNESS_PERL_SWITCHES};
my $shared   = Cwd::abs_path( File::Spec->tmpdir );
my ( @registered, %objects, @vanished );

# Processes that the test starts, such as a nested prove in a fixture project, run without this module and its library.
# The library switch goes first and whole, since its directory can hold a space.
if ( defined $switches && $switches =~ /-MNoVanishedSharedTemporaries\b/ ) {
    ( my $library = $INC{'NoVanishedSharedTemporaries.pm'} ) =~ s{/NoVanishedSharedTemporaries[.]pm\z}{};
    ( my $others  = $switches )                              =~ s{(?:\A|\s)-Mlib=\Q$library\E(?=\s|\z)}{ }g;
    my @kept = grep { $_ ne '-MNoVanishedSharedTemporaries' } split q{ }, $others;
    if (@kept) { $ENV{HARNESS_PERL_SWITCHES} = join q{ }, @kept }    ## no critic (Variables::RequireLocalizedPunctuationVars)
    else       { delete $ENV{HARNESS_PERL_SWITCHES} }
}

sub _entry {
    my ( $kind, $path ) = @_;
    return if $$ != $owner || !defined $path || !defined $shared;
    my $absolute = File::Spec->rel2abs($path);
    my $parent   = Cwd::abs_path( File::Basename::dirname($absolute) );
    return if !defined $parent || $parent ne $shared;
    return { kind => $kind, path => File::Spec->catfile( $shared, File::Basename::basename($absolute) ) };
}

sub _vanished {
    my ($entry) = @_;
    return !-e $entry->{path} && !-l $entry->{path};
}

sub _register_object {
    my ( $kind, $object, $path ) = @_;
    my $entry = _entry( $kind, $path ) or return;
    $entry->{object} = $object;
    Scalar::Util::weaken( $entry->{object} );
    $objects{ Scalar::Util::refaddr($object) } = $entry;
    return;
}

sub _release_object {
    my ($object) = @_;
    return if $$ != $owner;
    my $entry = delete $objects{ Scalar::Util::refaddr($object) } or return;
    push @vanished, $entry if $object->unlink_on_destroy && _vanished($entry);
    return;
}

sub _options {
    my @arguments = @_;
    shift @arguments if @arguments % 2;
    return {@arguments};
}

my %original = (
    tempdir  => \&File::Temp::tempdir,
    tempfile => \&File::Temp::tempfile,
    cleanup  => \&File::Temp::cleanup,
    new      => \&File::Temp::new,
    destroy  => \&File::Temp::DESTROY,
);
@original{qw(newdir directory_destroy)} = ( \&File::Temp::newdir, \&File::Temp::Dir::DESTROY )
  if defined &File::Temp::newdir && defined &File::Temp::Dir::DESTROY;
{
    no warnings 'redefine';
    *File::Temp::tempdir = sub {
        my $path = $original{tempdir}->(@_);
        if ( _options(@_)->{CLEANUP} ) {
            my $entry = _entry( 'tempdir', $path );
            push @registered, $entry if $entry;
        }
        return $path;
    };
    *File::Temp::tempfile = sub {
        return $original{tempfile}->(@_) if !wantarray;
        my @made = $original{tempfile}->(@_);
        if ( _options(@_)->{UNLINK} ) {
            my $entry = _entry( 'tempfile', $made[1] );
            push @registered, $entry if $entry;
        }
        return @made;
    };
    *File::Temp::cleanup = sub {
        if ( $$ == $owner ) {
            push @vanished, grep { _vanished($_) } @registered;
            @registered = ();
        }
        return $original{cleanup}->(@_);
    };
    *File::Temp::new = sub {
        my $object = $original{new}->(@_);
        _register_object( 'File::Temp object', $object, $object->filename );
        return $object;
    };
    *File::Temp::DESTROY = sub {
        _release_object( $_[0] );
        return $original{destroy}->(@_);
    };
    if ( $original{newdir} ) {
        *File::Temp::newdir = sub {
            my $object = $original{newdir}->(@_);
            _register_object( 'File::Temp directory', $object, $object->dirname );
            return $object;
        };
        *File::Temp::Dir::DESTROY = sub {
            _release_object( $_[0] );
            return $original{directory_destroy}->(@_);
        };
    }
}

# File::Temp defines its exit cleanup before this block, so this block runs first.
END {
    if ( $$ == $owner ) {
        my @live  = grep { defined $_->{object} && $_->{object}->unlink_on_destroy } values %objects;
        my @found = sort { $a->{path} cmp $b->{path} } @vanished, grep { _vanished($_) } @registered, @live;
        print STDERR
          "# A temporary path in the shared directory vanished before File::Temp removed it: $_->{path} ($_->{kind})\n"
          for @found;
        if (@found) {
            print STDERR "# Point TMPDIR at a temporary root that the test owns.\n";
            $? = 255 if !$?;    ## no critic (Variables::RequireLocalizedPunctuationVars)
        }
    }
}

1;
