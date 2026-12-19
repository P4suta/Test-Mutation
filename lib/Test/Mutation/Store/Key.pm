package Test::Mutation::Store::Key;
use v5.36;
use Config          qw(%Config);
use Cwd             ();
use Digest::SHA     ();
use Encode          ();
use Fcntl           qw(LOCK_SH);
use File::Basename  ();
use File::Spec      ();
use Time::HiRes     ();
use Types::Standard qw(ArrayRef Bool Dict HashRef Maybe Optional Slurpy Str);
use Type::Params    qw(signature_for);
use Test::Mutation::Error;
use Test::Mutation::Tree;

our $VERSION = '0.001';

my %last_file;
my %volatile = map { $_ => 1 } qw(
  PWD OLDPWD SHLVL _ TMPDIR HARNESS_ACTIVE HARNESS_VERSION
  GITHUB_RUN_ID GITHUB_RUN_NUMBER GITHUB_RUN_ATTEMPT GITHUB_STEP_SUMMARY GITHUB_ENV GITHUB_OUTPUT GITHUB_PATH GITHUB_STATE
  RUNNER_TEMP RUNNER_TRACKING_ID CI_JOB_ID CI_PIPELINE_ID
  TEST_MUTATION_ROOT TEST_MUTATION_GENERATION TEST_MUTATION_SPEC TEST_MUTATION_RECORD TEST_MUTATION_COMPILER_INPUTS
  TEST_MUTATION_COMPILER_READS
);

signature_for digest => ( positional => [ Slurpy [ ArrayRef [Str] ] ], returns => Str );

sub digest ($parts) {
    my $sha = Digest::SHA->new(256);
    for my $part (@$parts) {
        my $bytes = utf8::is_utf8($part) ? Encode::encode_utf8($part) : $part;
        $sha->add( length($bytes) . q{:} . $bytes );
    }
    return $sha->hexdigest;
}

signature_for environment => ( positional => [ HashRef [ Maybe [Str] ], Optional [ Maybe [Str] ] ], returns => Str );

sub environment ( $env, $project = undef ) {
    my @names = sort grep { defined $env->{$_} && !$volatile{$_} && $_ !~ /\ATEST_MUTATION_(?:SPEC|RECORD)_G[0-9]+\z/x }
      keys %$env;
    my %values = %$env;
    if ( defined $project ) {
        my $separator = $Config{path_sep};
        my $root      = Test::Mutation::Tree::physical($project)
          || ( $^O eq 'MSWin32' ? Test::Mutation::Tree::absolute($project) : $project );
        for my $name ( grep { defined $values{$_} } qw(PATH PERL5LIB PERLLIB) ) {
            $values{$name} =
              digest( map { _search_path( $project, $root, $_ ) } split /\Q$separator\E/, $values{$name}, -1 );
        }
    }
    return digest( map { ( $_, $values{$_} ) } @names );
}

sub _location ( $root, $path ) {
    my $comparison = $path;
    if ( $^O eq 'MSWin32' ) {
        require Test::Mutation::Windows::Path;
        ( $root, $path ) = map { Test::Mutation::Windows::Path::characters($_) } $root, $path;
        $root =~ tr{\\}{/};
        $comparison = $path =~ tr{\\}{/}r;
    }
    return ( 'project', q{} ) if $comparison eq $root;
    my $prefix = $root =~ m{/\z} ? $root : "$root/";
    return ( 'project', substr( $path, length($prefix) - 1 ) ) if index( $comparison, $prefix ) == 0;
    return ( 'path',    $path );
}

sub _comparison_path ($path) {
    return $path unless $^O eq 'MSWin32';
    require Test::Mutation::Windows::Path;
    return Test::Mutation::Windows::Path::forward_slashes($path);
}

sub _search_path ( $project, $root, $entry ) {
    my ( $kind, $spelling ) = _location( $project, $entry );
    if ( $^O eq 'MSWin32' ) {
        ( $project, $entry ) = map { Test::Mutation::Windows::Path::characters($_) } $project, $entry;
    }
    my $path = File::Spec->rel2abs( $entry, $project );
    my ( $directory, @missing ) = $path;
    my $resolved;
    while ( !defined( $resolved = Test::Mutation::Tree::physical($directory) ) ) {
        my $parent = File::Basename::dirname($directory);
        my $native = $^O eq 'MSWin32' ? Test::Mutation::Windows::Path::native($directory) : $directory;
        return ( 'unresolved', digest( $kind, $spelling, $path ) )
          if $parent eq $directory || -e $native || -l $native || $directory =~ m{(?:\A|/)\.\.(?:/|\z)};
        unshift @missing, File::Basename::basename($directory);
        $directory = $parent;
    }
    $resolved = File::Spec->catdir( _comparison_path($resolved), @missing ) if @missing;
    my ( $location, $target ) = _location( $root, _comparison_path($resolved) );
    return ( $kind,    $spelling ) if $kind eq $location && $spelling eq $target;
    return ( 'mapped', digest( $kind, $spelling, $location, $target ) );
}

signature_for file => ( positional => [Str], returns => Str );

sub file ($path) {
    my ( $identity, $changed ) = _file_identity($path);
    my $previous = $last_file{$path};
    return $previous->[1]
      if $previous && defined $identity && $previous->[0] eq $identity && $changed < Time::HiRes::time() - 2;
    for ( 1 .. 2 ) {
        open my $input, '<:raw', $path
          or Test::Mutation::Error::raise( 'file-unreadable', path => $path, reason => "$!" );
        my ($opened) = _file_identity($input);
        my $value    = Digest::SHA->new(256)->addfile($input)->hexdigest;
        my ($read)   = _file_identity($input);
        close $input or Test::Mutation::Error::raise( 'file-unclosable', path => $path, reason => "$!" );
        return $value unless defined $opened;
        my ($current) = _file_identity($path);
        next unless defined $read && defined $current && $opened eq $read && $current eq $read;
        $last_file{$path} = [ $read, $value ];
        return $value;
    }
    return Test::Mutation::Error::raise( 'measurement-inputs-changed', path => $path );
}

sub _file_identity ($source) {
    if ( $^O eq 'MSWin32' ) {
        require Test::Mutation::Windows::FileTime;
        my $stamp =
          ref $source
          ? Test::Mutation::Windows::FileTime::snapshot_handle($source)
          : Test::Mutation::Windows::FileTime::snapshot($source);
        return unless defined $stamp;
        return (
            Test::Mutation::Windows::FileTime::fingerprint($stamp),
            Test::Mutation::Windows::FileTime::changed($stamp)
        );
    }
    my @stat = Time::HiRes::stat($source) or return;
    return ( join( q{/}, @stat[ 0, 1, 2, 7, 9, 10 ] ), $stat[10] );
}

signature_for tree => ( positional => [ Str, ArrayRef [Str], Bool, { default => 0 } ], returns => Str );

sub tree ( $root, $skip, $omit_reports ) {
    return project( $root, $skip, [] )->{digest} if $omit_reports;
    return _tree( $root, $skip, undef );
}

signature_for project => (
    positional => [ Str, ArrayRef [Str], ArrayRef [Str] ],
    returns    => Dict [ digest => Str, outputs => ArrayRef [Str] ],
);

sub project ( $root, $skip, $links ) {
    return _project( $root, $skip, $links, 0 );
}

signature_for published_outputs => ( positional => [ Str, ArrayRef [Str], ArrayRef [Str] ], returns => ArrayRef [Str] );

sub published_outputs ( $root, $skip, $links ) {
    return _project( $root, $skip, $links, 1 )->{outputs};
}

sub _project ( $root, $skip, $links, $outputs_only ) {
    require Test::Mutation::Report::Publication;
    my $reports = { names => [], targets => {}, outputs_only => $outputs_only };
    $reports->{candidates} = { map { $_ => 1 } Test::Mutation::Report::Publication::names()->@* };
    my $digest  = _tree( $root, $skip, $reports, $links );
    my @targets = keys $reports->{targets}->%*;
    my @outputs = $reports->{unresolved} ? () : grep {
        my $path = _comparison_path($_) . '/';
        !grep { index( "$_/", $path ) == 0 || index( $path, "$_/" ) == 0 } @targets;
    } $reports->{names}->@*;
    $digest = _tree( $root, [ @$skip, @outputs ], undef, $links )
      if !$outputs_only && @outputs != $reports->{names}->@*;
    return { digest => $digest, outputs => \@outputs };
}

signature_for workspace =>
  ( positional => [ Str, ArrayRef [Str], ArrayRef [Str], Maybe [Str], { default => undef } ], returns => Str );

sub workspace ( $root, $skip, $links, $original ) {
    return _tree( $root, $skip, undef, $links, $original );
}

sub _tree ( $root, $skip, $reports, $links = [], $original = undef ) {
    return digest('absent') unless -d $root;
    my $state = { root => $root, files => [], skip => { map { $_ => 1 } @$skip }, parents => {} };
    $state->{physical_root} = Test::Mutation::Tree::physical($root) if $reports;
    $state->{links}         = { map { $_ => 1 } @$links };
    $state->{original}      = $original;
    _walk( $state, q{}, $reports );
    return digest( $state->{files}->@* );
}

sub _walk ( $state, $relative, $reports ) {
    my $root      = $state->{root};
    my $directory = length $relative ? "$root/$relative" : $root;
    my @inode     = ( stat $directory )[ 0, 1 ];
    my $identity  = join q{/}, @inode;
    return if $state->{parents}{$identity};
    local $state->{parents}{$identity} = 1;
    my ( $names, $observed ) = _directory_files( $directory, $relative, $reports, $state->{skip} );
    my $only_reports = @$names > 0;

    for my $name (@$names) {
        my $path   = length $relative ? "$relative/$name" : $name;
        my $output = !$state->{skip}{$path} && _node( $state, $path, $observed->{$name}, $reports );
        $only_reports = 0 unless $output;
    }
    return $only_reports;
}

sub _directory_files ( $directory, $relative, $reports, $skip ) {
    my $lock;
    if ($reports) {
        $lock = Test::Mutation::Report::Publication::blocking_directory_lock( $directory, LOCK_SH, $directory );
    }
    require Test::Mutation::Try;
    my $read = Test::Mutation::Try::attempt(
        sub {
            Test::Mutation::Report::Publication::validate_reader( $lock, $directory, $directory ) if $reports;
            opendir my $dir, $directory
              or Test::Mutation::Error::raise( 'directory-unopenable', path => $directory, reason => "$!" );
            my @names = sort grep { $_ ne q{.} && $_ ne q{..} } readdir $dir;
            closedir $dir or Test::Mutation::Error::raise( 'file-unclosable', path => $directory, reason => "$!" );
            return [ \@names, {} ] unless $reports;
            my %observed;
            my $prefix     = length $relative ? "$relative/" : q{};
            my @candidates = grep { $reports->{candidates}{$_} && !$skip->{"$prefix$_"} } @names;

            if ( @candidates && Test::Mutation::Report::Publication::complete( $lock, $directory, $directory ) ) {
                my $expected = Test::Mutation::Report::Publication::outputs( $directory, $relative );
                for my $name (@candidates) {
                    $observed{$name} =
                      _report_file( "$directory/$name", $name, $expected, $reports->{outputs_only} );
                }
            }
            Test::Mutation::Report::Publication::validate_reader( $lock, $directory, $directory );
            return [ \@names, \%observed ];
        }
    );
    if ( !$reports ) {
        die $read->{error} if exists $read->{error};    ## no critic (ErrorHandling::RequireCarping)
        return $read->{value}->@*;
    }
    my $released = Test::Mutation::Try::attempt(
        sub { return Test::Mutation::Report::Publication::release_lock( $lock, $directory ) } );
    require Test::Mutation::Report::Publication::Failure;
    my $failure =
      Test::Mutation::Report::Publication::Failure->from_locked_operation( $read->{error}, $released->{error} );
    die $failure if defined $failure;    ## no critic (ErrorHandling::RequireCarping)
    return $read->{value}->@*;
}

sub _report_file ( $path, $name, $expected, $outputs_only ) {
    return if -l $path || !-f $path;
    my $mode     = ( stat $path )[2] & oct '111';
    my $recorded = !$mode && exists $expected->{$name};
    return if $outputs_only && ( !$recorded || !-r $path );
    my $digest = file($path);
    my $output = $recorded && ( !defined $expected->{$name} || $digest eq $expected->{$name} );
    return [ $output, $mode, $digest ];
}

sub _node ( $state, $path, $observed, $reports ) {
    my $root     = $state->{root};
    my $absolute = "$root/$path";
    my $files    = $state->{files};
    my $linked   = $state->{links}{$path};
    if ( $linked && defined $state->{original} ) {
        my $expected = File::Spec->catfile( _comparison_path( $state->{original} ), _comparison_path($path) );
        $expected = Test::Mutation::Windows::Path::native($expected) if $^O eq 'MSWin32';
        Test::Mutation::Error::raise( 'measurement-inputs-changed', path => $path )
          unless -l $absolute && readlink($absolute) eq $expected;
        $absolute = $expected;
    }
    if ($observed) {
        if ( $observed->[0] && !$linked ) {
            push $reports->{names}->@*, $path;
            return 1;
        }
        push @$files, 'file', $path, $observed->@[ 1, 2 ];
        return 0;
    }
    if ( -l $absolute ) {
        push @$files, 'link', $path, readlink $absolute;
        _link_target( $state, $reports, $absolute ) if $reports;
        $linked = 1;
    }
    return 0         if $reports && $reports->{outputs_only} && ( $linked || !-x -r -d $absolute );
    $reports = undef if $linked;
    if ( !-d $absolute ) {
        push @$files, 'file', $path, ( ( stat $absolute )[2] & oct '111' ), file($absolute) if -f $absolute;
        return 0;
    }
    my $offset = @$files;
    push @$files, 'directory', $path;
    local $state->{skip} = $linked ? {} : $state->{skip};
    return 0 unless _walk( $state, $path, $reports );
    splice @$files, $offset;
    push $reports->{names}->@*, $path;
    return 1;
}

sub _link_target ( $state, $reports, $absolute ) {
    my $target = Test::Mutation::Tree::physical($absolute);
    if ( !defined $target || !defined $state->{physical_root} ) {
        $reports->{unresolved} = 1 if -e $absolute;
        return;
    }
    my ( $kind, $relative ) = _location( $state->{physical_root}, $target );
    return unless $kind eq 'project' && length $relative;
    my $identity = join q{/}, ( stat $absolute )[ 0, 1 ];
    $reports->{targets}{ _comparison_path( substr $relative, 1 ) } = 1 unless $state->{parents}{$identity};
    return;
}

signature_for interpreter => ( positional => [Str], returns => Str );

sub interpreter ($program) {
    my ( $path, $actual, $configuration ) = _interpreter($program);
    return digest( $path, file($path), $actual, file($actual), $configuration );
}

signature_for interpreter_build => ( positional => [Str], returns => Str );

sub interpreter_build ($program) {
    my ( $path, $actual, $configuration ) = _interpreter($program);
    return digest( file($path), file($actual), $configuration );
}

sub _interpreter ($program) {
    my $path = Cwd::abs_path($program);
    my ( $actual, $configuration );
    if ( $path eq Cwd::abs_path($^X) ) {
        ( $actual, $configuration ) = ( $path, Config::config_sh() );
    }
    else {
        require Test::Mutation::Environment;
        require Test::Mutation::Pool;
        require Test::Mutation::Try;
        my $command = [ $path, '-MConfig', '-e', 'print $^X, "\0", Config::config_sh()' ];
        my $attempt = Test::Mutation::Try::attempt(
            sub {
                return Test::Mutation::Environment::scoped( { PERL5OPT => undef },
                    sub { return Test::Mutation::Pool::capture( $command, Cwd::getcwd() ) } );
            }
        );
        my $result = $attempt->{value};
        Test::Mutation::Error::raise( 'interpreter-invalid', program => $program )
          if !$result || $result->{exit} || $result->{signal} || $result->{timed_out} || $result->{overflowed};
        ( $actual, $configuration ) = split /\0/, $result->{output}, 2;
        Test::Mutation::Error::raise( 'interpreter-invalid', program => $program )
          unless length($configuration) && -f $actual;
    }
    return ( $path, $actual, $configuration );
}

1;

__END__

=head1 NAME

Test::Mutation::Store::Key - fingerprint the inputs to a mutation measurement

=head1 FUNCTIONS

=head2 digest

Hashes each input with its byte length so different input boundaries stay distinct.

=head2 environment

Hashes the environment that a test inherits after removing driver assignments and volatile run identifiers.
With a project root, library and executable search paths within the project compare by their relative names.

=head2 file

Hashes the bytes of a regular file.

=head2 tree

Hashes relative names, executable bits, symlinks and contents below a directory.
The caller can exclude inputs that have separate keys.
An optional true third argument omits generated mutation reports and directories containing only those reports.

=head2 project

Returns the input digest and the published output paths to omit from an isolated copy.
Linked project inputs retain their visible contents.

=head2 published_outputs

Identifies the published paths to omit from an isolated copy even when a project input is unreadable.
The copy keeps linked inputs and files that lack a matching publication record.

=head2 workspace

Hashes the visible project inputs using the configured links.
When given the original root, verifies that each link in the copy leads back to its project path.

=head2 interpreter

Hashes both the selected executable and the Perl binary and configuration it runs.

=head2 interpreter_build

Identifies the selected executable, the Perl binary, and the compiled configuration across checkout locations.

=cut
