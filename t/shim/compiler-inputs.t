use strict;
use warnings;
use Config qw(%Config);
use Test::More;
use lib 't/shim/lib';
use ShimHarness                    qw(lib_dir project run_bare run_perl write_file);
use Test::Mutation::CompilerInputs ();

sub compile_record {
    my ( $root, $name, $operands, %environment ) = @_;
    my $record = "$root/records/$name";
    my $ran    = run_perl(
        root => $root,
        env  => { %environment, TEST_MUTATION_COMPILER_INPUTS => $record, TEST_MUTATION_COMPILER_READS => $operands },
        args => [ '-I' . lib_dir(), '-MTest::Mutation::CompilerInputs', '-c', 'probe.pl' ],
    );
    is $ran->{status}, 0, "$name compiles" or diag $ran->{stderr};
    return unless -f $record;
    open my $in, '<:raw', $record or die "open $record: $!";
    chomp( my @lines = <$in> );
    close $in or die "close $record: $!";
    return \@lines;
}

my $root    = project();
my $literal = write_file( "$root/literal input", "literal\n" );
my $config  = write_file( "$root/config",        "environment\n" );
write_file( "$root/probe.pl", <<'PERL' );
BEGIN {
    open my $literal, '<', 'literal input' or die "open literal: $!";
    open my $config, '<', $ENV{COMPILER_CONFIG} or die "open config: $!";
    die "wrong inputs" unless <$literal> eq "literal\n" && <$config> eq "environment\n";
}
PERL
my $named    = 'e' . unpack( 'H*', 'COMPILER_CONFIG' );
my $operands = join q{,}, 'f' . unpack( 'H*', 'literal input' ), $named;
my @lines    = @{ compile_record( $root, 'stable', $operands, COMPILER_CONFIG => $config ) || [] };
is pop(@lines), q{.}, 'the compiler terminates the complete input record';
my %lines = map { $_ => 1 } @lines;
ok $lines{ unpack 'H*', $literal }, 'the compiler records the absolute path of a literal read';
ok $lines{ unpack 'H*', $config },  'the compiler records the file named by the environment';

my $later_config = write_file( "$root/second config", "environment\n" );
my %later_inputs =
  map { $_ => 1 } @{ compile_record( $root, 'stable', $operands, COMPILER_CONFIG => $later_config ) || [] };
ok $later_inputs{ unpack 'H*', $later_config } && !$later_inputs{ unpack 'H*', $config },
  'a later successful compilation replaces the inputs at the same record path';

my $other = write_file( "$root/other config", "replacement\n" );
write_file( "$root/probe.pl", <<'PERL' );
BEGIN {
    $ENV{COMPILER_CONFIG} = $ENV{REPLACEMENT_CONFIG};
    open my $input, '<', $ENV{COMPILER_CONFIG} or die "open replacement: $!";
    die "wrong replacement" unless <$input> eq "replacement\n";
}
PERL
ok !defined compile_record( $root, 'rebound', $named, COMPILER_CONFIG => $config, REPLACEMENT_CONFIG => $other ),
  'rebinding an environment operand to another readable file leaves no record';
ok !defined compile_record(
    $root, 'unavailable', $named,
    COMPILER_CONFIG    => "$root/missing",
    REPLACEMENT_CONFIG => $other
  ),
  'an initially unavailable operand cannot acquire evidence later in compilation';

my $initial_setting = write_file( "$root/directory-setting", 'initial' );
write_file( "$root/changed/directory-setting", 'changed' );
write_file( "$root/probe.pl",                  <<'PERL' );
BEGIN {
    chdir 'changed' or die "enter changed directory: $!";
    open my $in, '<', $ENV{COMPILER_CONFIG} or die "open setting: $!";
    die "wrong setting" unless <$in> eq $ENV{EXPECTED_SETTING};
}
PERL
my %unchanged = map { $_ => 1 } @{
    compile_record(
        $root, 'absolute-setting', $named,
        COMPILER_CONFIG  => $initial_setting,
        EXPECTED_SETTING => 'initial'
      )
      || []
};
ok $unchanged{ unpack 'H*', $initial_setting }, 'an absolute setting survives a compiler directory change';
ok !defined compile_record(
    $root, 'relative-setting', $named,
    COMPILER_CONFIG  => 'directory-setting',
    EXPECTED_SETTING => 'changed'
  ),
  'an unchanged environment value can name a different file after the compiler changes its directory';

write_file( "$root/probe.pl", <<'PERL' );
BEGIN {
    if (open my $optional, '<', $ENV{COMPILER_CONFIG}) {
        close $optional or die "close optional config: $!";
    }
}
PERL
ok !defined compile_record( $root, 'absent', $named, COMPILER_CONFIG => "$root/missing" ),
  'a named file that does not exist cannot be recorded as a stable compiler input';

write_file( "$root/probe.pl", <<'PERL' );
BEGIN {
    open my $in, '<', $ENV{CONFIG_DIR} . '/config' or die "open indirect config: $!";
    die "wrong config" unless <$in> eq "environment\n";
}
PERL
ok !defined compile_record( $root, 'indirect', q{?}, CONFIG_DIR => $root ),
  'an opaque operand leaves no record even when its compiled read succeeds';
ok !defined compile_record( $root, 'stable', q{?}, CONFIG_DIR => $root ),
  'an opaque compilation invalidates an earlier complete record at the same path';

my $library = "$root/vendor";
my $loaded  = write_file( "$library/LibraryInput.pm",    "package LibraryInput; sub value { 5 } 1;\n" );
my $direct  = write_file( project() . '/DirectInput.pm', "package DirectInput; sub value { 7 } 1;\n" );
write_file( "$root/probe.pl", <<'PERL' );
BEGIN {
    unshift @INC, 'vendor';
    require LibraryInput;
    require $ENV{DIRECT_MODULE};
    die "wrong modules" unless LibraryInput::value() + DirectInput::value() == 12;
}
PERL
my %modules = map { $_ => 1 } @{ compile_record( $root, 'modules', q{}, DIRECT_MODULE => $direct ) || [] };
ok $modules{ unpack 'H*', $library },         'a directory added to the compiler search path is an input';
ok $modules{ 'm' . unpack( 'H*', $loaded ) }, 'a module in the added directory has a source record';
ok !$modules{ unpack 'H*', $loaded },         'the containing directory covers its module path';
ok $modules{ 'm' . unpack( 'H*', $direct ) } && $modules{ unpack 'H*', $direct },
  'a module outside the search path is both a source record and a file input';
ok !$modules{ unpack 'H*', lib_dir() }, 'the initial search directory is already known';
ok !$modules{ 'm' . unpack( 'H*', $INC{'Config.pm'} ) }, 'a Perl core module needs no source record';
ok !$modules{ 'm' . unpack( 'H*', lib_dir() . '/Test/Mutation/CompilerInputs.pm' ) },
  'the recorder excludes its own source';

{
    my ( @files, $observed, %paths );
    {
        ## no critic (Subroutines::ProtectPrivateSubs Variables::RequireLocalizedPunctuationVars)
        Test::Mutation::CompilerInputs::_load_windows_path();
        my $dependency = 'Test/Mutation/Windows/LexicalPath.pm';

        # The assertions run after the module table returns, since an older Test::More loads its helpers on first use.
        local %INC = ( $dependency => lib_dir() . "/$dependency" );
        for my $number ( 1 .. 128 ) {
            my $name = "Permutation$number.pm";
            push @files, write_file( "$root/permutation/$name", "package Permutation$number; 1;\n" );
            $INC{$name} = $files[-1];
            my @order = keys %INC;
            my ($at) = grep { $order[$_] eq $dependency } 0 .. $#order;
            last if defined $at && $at < $#order;
        }
        $observed = Test::Mutation::CompilerInputs::_modules( [], \%paths );
        ## use critic
    }
    is_deeply [ sort keys %$observed ], [ sort @files ], 'the private path dependency cannot hide later loaded modules';
    is_deeply [ sort keys %paths ],     [ sort @files ], 'every module outside the include roots remains an input';
}

my @optional = qw(FirstInput SecondInput);
for my $module (@optional) {
    write_file( "$library/$module.pm",
        qq{die "optional module disabled\n" if \$ENV{DISABLED_MODULE} eq '$module';\n1;\n} );
}
write_file( "$root/probe.pl", <<'PERL' );
BEGIN {
    unshift @INC, 'vendor';
    for my $module (qw(FirstInput SecondInput)) {
        my $file = "$module.pm";
        my $ok = eval { require $file; 1 };
        if ($module eq $ENV{DISABLED_MODULE}) {
            die "expected a failed require" unless !$ok && exists $INC{$file} && !defined $INC{$file};
        } else {
            die "load $module: $@" unless $ok;
        }
    }
}
PERL

# Swap the failed module while keeping the same hash traversal in both compilers.
for my $failed (@optional) {
    my ($available) = grep { $_ ne $failed } @optional;
    my %seen = map { $_ => 1 } @{
        compile_record(
            $root, "ignore-$failed", q{},
            DISABLED_MODULE   => $failed,
            PERL_HASH_SEED    => 0,
            PERL_PERTURB_KEYS => 0
          )
          || []
    };
    ok $seen{ 'm' . unpack( 'H*',  "$library/$available.pm" ) }, "$available is recorded when $failed fails to load";
    ok !$seen{ 'm' . unpack( 'H*', "$library/$failed.pm" ) },    "the failed $failed is excluded";
}

my $vanishing = write_file( project() . '/Transient.pm', "package Transient; sub value { 9 } 1;\n" );
write_file( "$root/probe.pl", <<'PERL' );
BEGIN {
    require $ENV{TRANSIENT_MODULE};
    unlink $ENV{TRANSIENT_MODULE} or die "unlink loaded module: $!";
    die "wrong module" unless Transient::value() == 9;
}
PERL
ok !defined compile_record( $root, 'removed', q{}, TRANSIENT_MODULE => $vanishing ),
  'a loaded file outside the search path must still exist when compilation finishes';

my $stream = write_file( "$root/module-stream", "package StreamedInput; sub value { 11 } 1;\n" );
write_file( "$root/probe.pl", <<'PERL' );
BEGIN {
    unshift @INC, sub {
        return unless $_[1] eq 'StreamedInput.pm';
        open my $in, '<', $ENV{MODULE_STREAM} or die "open module stream: $!";
        return $in;
    };
    require StreamedInput;
    die "expected the loader in %INC" unless ref $INC{'StreamedInput.pm'} && StreamedInput::value() == 11;
}
PERL
ok !defined compile_record( $root, 'streamed', q{}, MODULE_STREAM => $stream ),
  'a module provided by a loader without a file identity leaves no record';

write_file( "$root/output.pl", qq{BEGIN { warn "target diagnostic\\n" }\n} );
my $unwritable = run_perl(
    root => $root,
    env  => { TEST_MUTATION_COMPILER_INPUTS => "$root/missing/output", TEST_MUTATION_COMPILER_READS => q{} },
    args => [ '-I' . lib_dir(), '-MTest::Mutation::CompilerInputs', '-c', 'output.pl' ],
);
is_deeply [ @{$unwritable}{qw(status stderr)} ], [ 0, "target diagnostic\noutput.pl syntax OK\n" ],
  'an unavailable record destination preserves the target compiler diagnostics';

write_file( "$root/limited.pl", <<'PERL' );
BEGIN {
    *CORE::GLOBAL::syswrite = sub (*$;$$) {
        my ($out, $bytes, $length, $offset) = @_;
        return CORE::syswrite($out, $bytes, $length // length($bytes), $offset // 0)
            unless caller eq 'Test::Mutation::CompilerInputs';
        my $count = CORE::syswrite($out, $bytes, 1);
        warn "short record write\n" if defined $count && $count < length $bytes;
        return $count;
    };
}
use Test::Mutation::CompilerInputs ();
PERL
my $limited = "$root/records/limited";
my $result  = run_perl(
    root => $root,
    env  => { TEST_MUTATION_COMPILER_INPUTS => $limited, TEST_MUTATION_COMPILER_READS => q{} },
    args => [ '-I' . lib_dir(), '-c', 'limited.pl' ],
);
is $result->{status}, 0, 'a short record write preserves the target compilation' or diag $result->{stderr};
like $result->{stderr}, qr/short record write/, 'the compiler wrote a prefix of the input record';
ok !-e $limited, 'a partially written record is discarded';

write_file( "$root/closing.pl", <<'PERL' );
BEGIN {
    *CORE::GLOBAL::close = sub (;*) {
        my ($out) = @_;
        return CORE::close($out) unless caller eq 'Test::Mutation::CompilerInputs';
        CORE::close($out) or die "close record: $!";
        if (my $replacement = $ENV{REPLACE_RECORD_WITH}) {
            my $path = $ENV{TEST_MUTATION_COMPILER_INPUTS};
            rename $path, "$path.saved" or die "move record: $!" if -f $path;
            rename $replacement, $path or die "replace record: $!";
        }
        warn "record descriptor closed\n";
        return CORE::close($out);
    };
}
use Test::Mutation::CompilerInputs ();
PERL

sub close_record {
    my ( $directory, $path, $replacement, $perl ) = @_;
    my %run = (
        root => $directory,
        env  => {
            TEST_MUTATION_COMPILER_INPUTS => $path,
            TEST_MUTATION_COMPILER_READS  => q{},
            REPLACE_RECORD_WITH           => $replacement,
        },
        args => [ '-I' . lib_dir(), '-c', 'closing.pl' ],
    );
    return $perl ? run_bare( %run, perl => $perl ) : run_perl(%run);
}

my @targets = ( [ 'current', undef ] );
push @targets, [ 'selected', $ENV{TEST_MUTATION_SECOND_PERL} ] if $ENV{TEST_MUTATION_SECOND_PERL};
for my $target (@targets) {
    my ( $name, $perl ) = @{$target};
    subtest "$name compiler record handles" => sub {
        my $closed    = "$root/records/$name-closed";
        my $close_run = close_record( $root, $closed, q{}, $perl );
        is $close_run->{status}, 0, 'a record close error preserves the success of the target compilation';
        like $close_run->{stderr}, qr/record descriptor closed/, 'the compiler closed its record after writing';
        ok !-e $closed, 'a record with a failed close is discarded even if all bytes reached the file';

        for my $kind (qw(file symlink)) {
            my $replacement = "$root/$name-$kind-replacement";
            if ( $kind eq 'symlink' ) {
                my $linked = eval { symlink $literal, $replacement } ? 1 : 0;
                next
                  unless ShimHarness::has( 'file-symlinks', $linked,
                    'the test account cannot create file symbolic links', 3 );
            }
            else {
                write_file( $replacement, "literal\n" );
            }
            my $swapped  = "$root/records/$name-swapped-$kind";
            my $swap_run = close_record( $root, $swapped, $replacement, $perl );
            is $swap_run->{status}, 0, "a replacement $kind preserves the target compilation"
              or diag $swap_run->{stderr};
            my $line;
            if ( open my $saved, '<:raw', $swapped ) {
                $line = <$saved>;
                close $saved or die "close replacement: $!";
            }
            is $line, "literal\n", "discarding a failed output preserves the replacement $kind";
            ok -l $swapped, 'the replacement keeps its symbolic link' if $kind eq 'symlink';
        }
    };
}

write_file( "$root/publish.pl", <<'PERL' );
BEGIN {
    my $count = 0;
    *CORE::GLOBAL::close = sub (;*) {
        my ($out) = @_;
        if (caller eq 'Test::Mutation::CompilerInputs') {
            die "unfinished record visible" if ++$count == 1 && -f $ENV{TEST_MUTATION_COMPILER_INPUTS};
            CORE::close($out) if $ENV{FAIL_RECORD_CLOSE};
        }
        return CORE::close($out);
    };
}
use Test::Mutation::CompilerInputs ();
if ($^O ne 'MSWin32') {
    $INC{'Win32API/File.pm'} = __FILE__;
    *Win32API::File::MoveFile = sub { return link($_[0], $_[1]) && unlink($_[0]); };
}
{
    local $^O = 'MSWin32';
    Test::Mutation::CompilerInputs::_write_record("first\n.\n");
    Test::Mutation::CompilerInputs::_write_record("second\n.\n");
}
PERL
my $published   = "$root/records/published";
my $unconfirmed = "$root/records/unconfirmed";
for my $destination ( $published, $unconfirmed, "$root/missing/published" ) {
    my $published_run = run_perl(
        root => $root,
        env  => {
            TEST_MUTATION_COMPILER_INPUTS => $destination,
            TEST_MUTATION_COMPILER_READS  => q{?},
            FAIL_RECORD_CLOSE             => $destination eq $unconfirmed,
        },
        args => [ '-I' . lib_dir(), 'publish.pl' ],
    );
    is $published_run->{status}, 0, 'a record publication failure preserves the target exit'
      or diag $published_run->{stderr};
}
ok !-e $unconfirmed, 'bytes from a failed close never appear at the published path';
open my $first, '<:raw', $published or die "open published record: $!";
my $first_bytes = do { local $/ = undef; scalar <$first> };
is $first_bytes, "first\n.\n", 'a completed record survives a competing publication';
close $first or die "close published record: $!";
opendir my $records, "$root/records" or die "open record directory: $!";
is_deeply [ grep { /^(?:published|unconfirmed)[.]/ } readdir $records ], [],
  'the compiler removes its unpublished temporary files';
closedir $records or die "close record directory: $!";

my $blocked     = write_file( "$root/blocked-record", "unchanged\n" );
my $unavailable = run_perl(
    root => $root,
    env  => { TEST_MUTATION_COMPILER_INPUTS => "$blocked/inputs", TEST_MUTATION_COMPILER_READS => q{?} },
    args => [ '-I' . lib_dir(), 'publish.pl' ],
);
is $unavailable->{status}, 0, 'an unavailable record directory preserves compiler success'
  or diag $unavailable->{stderr};
is $unavailable->{stderr}, q{}, 'unavailable staging produces no write or close diagnostics';
ok !-e "$blocked/inputs", 'unavailable staging leaves no visible record';

write_file( "$root/backend/B/RecordInputs.pm", <<'PERL' );
package B::RecordInputs;
use Test::Mutation::CompilerInputs ();
sub compile { return Test::Mutation::CompilerInputs::compile(@_); }
1;
PERL
write_file( "$root/backend/B/Deparse.pm", <<'PERL' );
package B::Deparse;
sub compile {
    return sub { print -e $ENV{TEST_MUTATION_COMPILER_INPUTS} ? "published\n" : "pending\n"; };
}
1;
PERL
write_file( "$root/backend.pl", "1;\n" );
my $after_backend = "$root/records/after-backend";
my $backend_run   = run_perl(
    root => $root,
    env  => { TEST_MUTATION_COMPILER_INPUTS => $after_backend, TEST_MUTATION_COMPILER_READS => q{} },
    args => [ '-Ibackend', '-I' . lib_dir(), '-MO=RecordInputs', 'backend.pl' ],
);
is $backend_run->{status}, 0,           'the selected compiler backend completes' or diag $backend_run->{stderr};
is $backend_run->{stdout}, "pending\n", 'the deparser runs before the observer publishes its file';
ok -s $after_backend, 'the completed compiler publishes the captured inputs';

done_testing;
