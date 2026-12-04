package Test::Mutation::Witness;
use v5.36;
use Digest::SHA            ();
use Encode                 ();
use Fcntl                  ();
use Hash::Util::FieldHash  qw(fieldhash);
use POSIX                  ();
use Types::Standard        qw(FileHandle Int Maybe Str StrMatch Tuple Undef);
use Types::Common::Numeric qw(PositiveOrZeroInt PositiveInt);
use Type::Params           qw(signature_for);
use Test::Mutation::Error;
use Test::Mutation::Tree;
use Test::Mutation::Witness::MarkerLease;

our $VERSION = '0.001';

fieldhash my %HANDLE_LEASE;
my %MARKER_OWNERS;

signature_for insert =>
  ( positional => [ Str, PositiveOrZeroInt, PositiveInt, PositiveOrZeroInt, Str, PositiveInt ], returns => Str );

sub insert ( $text, $offset, $generation, $index, $records, $descriptor ) {
    my $package   = "Test::Mutation::Shim::G$generation";
    my $work      = Test::Mutation::Tree::parent($records);
    my $trace     = trace_package($work);
    my $preloaded = _preloaded( $generation, $work );
    my $directory = _directory( $generation, $records, $descriptor );
    my $statement =
        _load_native_resolver( $generation, $work )
      . "UNITCHECK{package DB;unless((defined&${trace}::seen&&${trace}::seen($index))||"
      . "($preloaded&&defined&${package}::seen&&${package}::seen($index))){"
      . $directory
      . 'if(length($d)&&CORE::open(my$h,q{>>:raw},"$d/blind-$$.rec")){CORE::syswrite($h,"blind\t'
      . $index
      . '\n");CORE::close($h)}}}';
    substr $text, $offset, 0, $statement;
    return $text;
}

sub _path_bytes ($path) {
    return utf8::is_utf8($path) ? Encode::encode_utf8($path) : $path;
}

sub _identity_bytes ($path) {
    if ( $^O eq 'MSWin32' ) {
        require Test::Mutation::Windows::Path;
        $path = Test::Mutation::Windows::Path::characters($path);
    }
    return _path_bytes($path);
}

sub _literal ($path) {
    my $hex = unpack 'H*', _path_bytes($path);
    return 'CORE::pack(q{H*},q{' . $hex . '})';
}

sub _preloaded ( $generation, $work ) {
    my $module = "Test/Mutation/Shim/G$generation.pm";
    return '($INC{q{' . $module . '}}||q{}) eq ' . _literal("$work/shim/$module");
}

sub _load_native_resolver ( $generation, $work ) {
    return q{} unless $^O eq 'MSWin32';
    my $trace = trace_package($work);
    return
        'BEGIN{package DB;unless(defined&'
      . $trace
      . '::native_record_directory||'
      . _preloaded( $generation, $work )
      . '){my$f='
      . _literal("$work/trace.pl")
      . ';local$INC{$f};delete$INC{$f};CORE::require($f)}}';
}

sub _directory ( $generation, $records, $descriptor ) {
    my $variable = "TEST_MUTATION_RECORD_G$generation";
    return 'my($d)=keys%{+{($ENV{' . $variable . '}||q{}),1}};' unless defined $descriptor;
    if ( $^O eq 'MSWin32' ) {
        my $work   = Test::Mutation::Tree::parent($records);
        my $script = _literal("$work/trace.pl");
        my $trace  = trace_package($work);
        my $lookup = $trace . '::native_record_directory';
        return
            'my$d=defined$ENV{'
          . $variable
          . '}?$ENV{'
          . $variable . '}:'
          . '(defined&'
          . $lookup . '?\&'
          . $lookup
          . ':\&Test::Mutation::Shim::G'
          . $generation
          . '::native_record_directory)->('
          . join( ',', _literal($records), _literal($^X), $script ) . ');';
    }
    return
        'my($d)=keys%{+{(defined$ENV{'
      . $variable
      . '}?$ENV{'
      . $variable
      . '}:do{my@k;'
      . 'if(CORE::open(my$i,q{<&},'
      . $descriptor
      . ')){@k=(CORE::stat($i))[0,1];CORE::close($i)}'
      . _literal($records)
      . '.q{/}.join(q{-},@k)}),1}};';
}

signature_for binding => (
    positional => [ StrMatch [qr/\A(?:[^\W\d]\w*::)*[^\W\d]\w*\z/], PositiveInt, Str, Str, Maybe [PositiveInt] ],
    returns    => Str,
);

sub binding ( $name, $generation, $target, $records, $descriptor ) {
    my $autoload = $name =~ s/[^:]+\z/AUTOLOAD/r;
    my $missing  = 'unless(defined&' . $name . '||defined&' . $autoload . '){';
    my $write =
        'local$!;local$?;local$@;'
      . _directory( $generation, $records, $descriptor )
      . 'if(length($d)&&CORE::open(my$h,q{>>:raw},"$d/call-$$.rec")){CORE::syswrite($h,"seen\t".'
      . _literal($target);
    my $prepare =
      defined $descriptor ? _load_native_resolver( $generation, Test::Mutation::Tree::parent($records) ) : q{};
    return $prepare . join q{},
      map { $_->[0] . '{' . $missing . $write . '."\t' . $_->[1] . '\n");CORE::close($h)}}}' }
      [ 'UNITCHECK', 'unresolved' ], [ 'END', 'unresolved-at-exit' ];
}

signature_for trace => (
    named => [
        text       => Str,
        offset     => PositiveOrZeroInt,
        generation => PositiveInt,
        index      => PositiveOrZeroInt,
        target     => Str,
        work       => Str,
        descriptor => PositiveInt,
        line       => PositiveInt
    ],
    returns => Str,
);

sub trace ($arg) {
    my $generation = $arg->generation;
    my $package    = "Test::Mutation::Shim::G$generation";
    my $trace      = trace_package( $arg->work );
    my $preloaded  = _preloaded( $generation, $arg->work );
    my $statement =
        'BEGIN{package DB;my$t;if('
      . $preloaded
      . '){$t=\&'
      . $package
      . '::trace_source}'
      . 'else{unless(defined&'
      . $trace
      . '::trace_source){my$f='
      . _literal( $arg->work . '/trace.pl' ) . ';'
      . 'local$INC{$f};delete$INC{$f};CORE::require($f)}$t=\&'
      . $trace
      . '::trace_source}'
      . _directory( $generation, $arg->work . '/records', $arg->descriptor ) . '$t->('
      . join( ',', $arg->index, _literal( $arg->target ), '__FILE__', '$d', $arg->line . '-__LINE__' ) . ')}';
    my $text = $arg->text;
    substr $text, $arg->offset, 0, $statement;
    return $text;
}

signature_for trace_package => ( positional => [Str], returns => Str );

sub trace_package ($work) {
    return 'Test::Mutation::Shim::Trace_' . Digest::SHA::sha256_hex( _identity_bytes($work) );
}

signature_for reserve => ( positional => [Str], returns => FileHandle );

sub reserve ($path) {
    my $number = POSIX::open( $path, Fcntl::O_RDONLY() );
    my %streams;
    for my $standard ( 0 .. 2 ) {
        next unless defined $number && $number == $standard;
        $streams{$standard} = 1;
        $number = POSIX::dup($number);
    }
    my $duplicate_error = defined $number ? undef : "$!";
    if ( defined $number && $number <= 2 ) {
        $streams{ 0 + $number } = 1;
        $duplicate_error = 'cannot reserve a standard descriptor';
    }
    POSIX::close($_) for keys %streams;
    Test::Mutation::Error::raise( 'file-unreadable', path => $path, reason => $duplicate_error )
      if defined $duplicate_error;
    my $file;
    unless ( open $file, '<&=', $number ) {    ## no critic (InputOutput::RequireBriefOpen)
        my $reason = "$!";
        POSIX::close($number);
        Test::Mutation::Error::raise( 'file-unreadable', path => $path, reason => $reason );
    }
    return $file;
}

signature_for inherit => ( positional => [ Str, PositiveInt ], returns => Int );

sub inherit ( $directory, $descriptor ) {
    sysopen my $identity, $directory, Fcntl::O_RDONLY()
      or Test::Mutation::Error::raise( 'directory-unopenable', path => $directory, reason => "$!" );
    my $bound = POSIX::dup2( fileno($identity), $descriptor );
    Test::Mutation::Error::raise( 'test-streams-unset', reason => "$!" ) unless defined $bound;
    return $bound;
}

signature_for native_handle =>
  ( positional => [Str], returns => FileHandle, returns_list => Tuple [ FileHandle, PositiveInt ] );

sub native_handle ($directory) {
    require IO::File;
    require Win32API::File;
    require Test::Mutation::Windows::Path;
    my $sharing =
      Win32API::File::FILE_SHARE_READ() | Win32API::File::FILE_SHARE_WRITE() | Win32API::File::FILE_SHARE_DELETE();
    my $native = Win32API::File::CreateFileW(
        Test::Mutation::Windows::Path::wide($directory),
        Win32API::File::GENERIC_READ(),
        $sharing, [],
        Win32API::File::OPEN_EXISTING(),
        Win32API::File::FILE_FLAG_BACKUP_SEMANTICS(), []
    ) or Test::Mutation::Error::raise( 'directory-unopenable', path => $directory, reason => "$^E" );
    my $handle = IO::File->new;
    unless ( Win32API::File::OsFHandleOpen( $handle, $native, 'rb' ) ) {
        my $error = "$^E";
        Win32API::File::CloseHandle($native);
        Test::Mutation::Error::raise( 'test-streams-unset', reason => $error );
    }
    my $inherit = Win32API::File::HANDLE_FLAG_INHERIT();
    Win32API::File::SetHandleInformation( $native, $inherit, $inherit )
      or Test::Mutation::Error::raise( 'test-streams-unset', reason => "$^E" );
    my @identity = stat $handle;
    Test::Mutation::Error::raise( 'test-streams-unset', reason => 'the directory handle has no stable identity' )
      unless @identity && $identity[1];
    my $published = join '-', @identity[ 0, 1 ];
    my $work      = Test::Mutation::Tree::parent( Test::Mutation::Tree::parent($directory) );
    my $hint      = "$work/records/handle-$native";
    my $lease;
    sysopen my $marker, $hint, Fcntl::O_WRONLY() | Fcntl::O_CREAT() | Fcntl::O_TRUNC(), oct '600'
      or Test::Mutation::Error::raise( 'file-unwritable', path => $hint, reason => "$!" );
    $lease = Test::Mutation::Witness::MarkerLease->new( path => $hint, owners => \%MARKER_OWNERS );
    my $written = syswrite $marker, $published, length $published;
    Test::Mutation::Error::raise(
        'file-unwritable',
        path   => $hint,
        reason => defined $written ? "wrote $written of " . length($published) . ' bytes' : "$!"
    ) unless defined $written && $written == length $published;
    close $marker or Test::Mutation::Error::raise( 'file-unclosable', path => $hint, reason => "$!" );
    $HANDLE_LEASE{$handle} = $lease;
    return wantarray ? ( $handle, $native ) : $handle;
}

signature_for release_native_handle => ( positional => [FileHandle], returns => Undef );

sub release_native_handle ($handle) {
    my $lease = $HANDLE_LEASE{$handle};
    return unless $lease;
    $lease->release;
    delete $HANDLE_LEASE{$handle};
    return;
}

1;

__END__

=head1 NAME

Test::Mutation::Witness - record the compilation of a copied Perl source file

=head1 FUNCTIONS

=head2 insert

Inserts a C<UNITCHECK> block at a character offset without adding a line.
The block records the target index through the shim or in the record directory of the current test.

=head2 binding

Checks the function name introduced by a replacement in its lexical scope when Perl finishes compiling the file and when the process exits.
A package with an autoloader can resolve the call at run time.

=head2 trace

Places a line tracer before the first statement of a diagnostic copy.

=head2 trace_package

Returns the package name for the tracer in a single workspace.

=head2 reserve

Reserves a descriptor above the standard streams for the duration of the run.

=head2 inherit

Binds the reserved descriptor to the private directory of one test before C<exec>.
A descendant that clears its environment can still identify its test by the device and inode of the directory.

=head2 native_handle

Opens the directory of a Windows test and returns its Perl filehandle and inheritable native handle.
The pool passes the native handle to the new process and keeps the Perl filehandle until the native job and its descendants complete.
A scalar caller receives the Perl filehandle.

=head2 release_native_handle

Invalidates the marker before releasing its native directory handle.
An unsuccessful removal leaves the marker owned for a checked retry.

=cut
