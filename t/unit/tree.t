use v5.36;
use Test2::V0;
use File::Glob  ();
use Config      qw(%Config);
use File::Path  ();
use File::Spec  ();
use File::Temp  ();
use List::Util  ();
use Time::HiRes ();
use lib 't/lib';
use Bounded;
use Capability;
use FixtureProcess qw(deliver_signal);
use Raised;
use Test::Mutation::Signals;
use Test::Mutation::Tree;

# The modes of the trees below follow from one mask, whatever mask the caller of the test has.
umask oct '022';
my $file_links      = Capability::has_file_symlinks();
my $directory_links = Capability::has_directory_symlinks();
my @linked_modules  = $directory_links ? ('local') : ();

sub tree (%files) {
    my $root = File::Temp::tempdir( CLEANUP => 1 );
    for my $path ( sort keys %files ) {
        my ($directory) = "$root/$path" =~ m{\A(.*)/};
        File::Path::make_path($directory);
        open my $handle, '>', "$root/$path" or die "write $path: $!";
        print {$handle} $files{$path} or die "write $path: $!";
        close $handle                 or die "close $path: $!";
    }
    return $root;
}

sub snapshot ( $root, @skip ) {
    return Test::Mutation::Tree::snapshot( root => $root, skip => \@skip, known => {} );
}

sub restore (%arguments) {
    my ( $ended, $count ) = Bounded::ended( 3, sub { return Test::Mutation::Tree::restore(%arguments) } );
    die "restoration did not finish walking the changed paths\n" unless $ended;
    return $count;
}

subtest 'the state names every file, directory, and link below the root' => sub {
    my $root = tree( 'lib/A.pm' => "1;\n", 't/a.t' => 'ok', '.mutation/run/x' => 'work', '.git/HEAD' => 'ref' );
    mkdir "$root/empty" or die "mkdir: $!";
    my @link = $file_links ? ('link') : ();
    if ($file_links) {
        symlink 'lib/A.pm', "$root/link" or die "symlink: $!";
    }
    is [ sort keys snapshot($root)->%* ],
      [
        '.git', '.git/HEAD', '.mutation', '.mutation/run', '.mutation/run/x', 'empty',
        'lib',  'lib/A.pm',  @link,       't',             't/a.t'
      ],
      'paths from the root, hidden ones included';
    is [ sort keys snapshot( $root, '.git', '.mutation' )->%* ], [ 'empty', 'lib', 'lib/A.pm', @link, 't', 't/a.t' ],
      'a skipped directory is left out with all it holds';
    is [ sort keys snapshot( $root, 'lib/A.pm', 't' )->%* ],
      [ '.git', '.git/HEAD', '.mutation', '.mutation/run', '.mutation/run/x', 'empty', 'lib', @link ],
      'a skipped path may lie below the top';
};

subtest 'a snapshot records a file that disappears during traversal' => sub {
    my $root  = tree( vanished => 'temporary' );
    my $lstat = \&Time::HiRes::lstat;
    no warnings 'redefine';
    local *Time::HiRes::lstat = sub ($path) {
        if ( File::Spec->canonpath($path) eq File::Spec->canonpath("$root/vanished") && -e $path ) {
            unlink $path or die "remove $path: $!";
        }
        return $lstat->($path);
    };
    is snapshot($root), { vanished => 'gone' }, 'the directory entry remains visible with its missing-file signature';
};

subtest 'changes names what was created, removed, and changed' => sub {
    my $root =
      tree( 'lib/A.pm' => "1;\n", 'data/kept.txt' => 'kept', 'data/gone.txt' => 'gone', 'data/grown.txt' => 'a' );
    my $before = snapshot($root);
    is Test::Mutation::Tree::changes( $before, snapshot($root) ), [], 'an untouched tree has no change';

    unlink "$root/data/gone.txt" or die "unlink: $!";
    tree_file( "$root/data/grown.txt", 'longer text' );
    tree_file( "$root/stray",          q{} );
    mkdir "$root/made" or die "mkdir: $!";
    is Test::Mutation::Tree::changes( $before, snapshot($root) ),
      [ 'removed data/gone.txt', 'changed data/grown.txt', 'created made', 'created stray' ],
      'one line for each path, in the order of the paths';
};

sub tree_file ( $path, $text ) {
    open my $handle, '>', $path or die "write $path: $!";
    print {$handle} $text or die "write $path: $!";
    close $handle         or die "close $path: $!";
    return;
}

subtest 'two snapshots compare the digests only when both recorded the file contents' => sub {
    for my $pair ( [ 'metadata', "metadata\0first" ], [ "metadata\0first", 'metadata' ] ) {
        is Test::Mutation::Tree::changes( { x => $pair->[0] }, { x => $pair->[1] } ), [],
          'the same metadata stays equal as its digest ages out of a snapshot';
    }
    is Test::Mutation::Tree::changes( { x => "metadata\0first" }, { x => "metadata\0other" } ), ['changed x'],
      'two recent signatures expose a rewrite with identical metadata';
};

subtest 'a file with new content of the same size counts by its time' => sub {
    my $root   = tree( 'data.txt' => 'first' );
    my $before = snapshot($root);
    tree_file( "$root/data.txt", 'other' );
    utime 1_000_000_000, 1_000_000_000, "$root/data.txt" or die "utime: $!";
    is Test::Mutation::Tree::changes( $before, snapshot($root) ), ['changed data.txt'],
      'another modification time is a change';
};

subtest 'the snapshot reads contents when either file time is recent' => sub {
    my $root  = tree( 'stable' => 'stable', 'modified' => 'new time' );
    my $later = int( Time::HiRes::time() ) + 60;
    utime $later, $later, "$root/modified" or die "utime: $!";
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Time::HiRes::time = sub { return $later };
    my $files = snapshot($root);
    unlike $files->{stable}, qr/\0/,               'the metadata suffices for older files';
    like $files->{modified}, qr/\0[0-9a-f]{64}\z/, 'a recent modification time includes the content digest';
};

# A file system with whole-second times gives a rewrite within the same second the times of the first write.
sub whole_second_times ( $tick, $code ) {
    my $lstat = \&Time::HiRes::lstat;
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Time::HiRes::lstat = sub ($file) {
        my @status = $lstat->($file);
        @status[ 9, 10 ] = ( $tick, $tick ) if @status;
        return @status;
    };
    return $code->();
}

sub observe ( $root, $known ) {
    return Test::Mutation::Tree::snapshot( root => $root, skip => [], known => $known );
}

subtest 'a rewrite within the tick of a recent observation stays visible after the tick' => sub {
    my $tick = int Time::HiRes::time();
    my $now  = $tick;
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Time::HiRes::time = sub { return $now };
    my $root = tree( 'data.txt' => 'first' );
    whole_second_times(
        $tick,
        sub {
            my $before = observe( $root, {} );
            like $before->{'data.txt'}, qr/\0[0-9a-f]{64}\z/, 'the recent observation reads the contents';
            tree_file( "$root/data.txt", 'other' );
            $now = $tick + 60;
            is Test::Mutation::Tree::changes( $before, observe( $root, $before ) ), ['changed data.txt'],
              'the same-size rewrite within the tick is a change';
        }
    );
};

subtest 'a file whose contents match after its tick settles' => sub {
    my $tick = int Time::HiRes::time();
    my $now  = $tick;
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Time::HiRes::time = sub { return $now };
    my $root = tree( 'data.txt' => 'first' );
    whole_second_times(
        $tick,
        sub {
            my $before = observe( $root, {} );
            my $recent = $before->{'data.txt'};
            $now = $tick + 60;
            my $after = observe( $root, $before );
            is Test::Mutation::Tree::changes( $before, $after ), [], 'the same contents are no change';
            is $after->{'data.txt'},  $recent =~ s/\0.*\z//sr,       'the settled signature holds the metadata alone';
            is $before->{'data.txt'}, $after->{'data.txt'},          'the earlier state takes the settled signature';
            my $reads   = 0;
            my $addfile = \&Digest::SHA::addfile;
            local *Digest::SHA::addfile = sub (@arguments) { $reads++; return $addfile->(@arguments) };
            observe( $root, $before );
            is $reads, 0, 'the next snapshot of a settled file reads no contents';
        }
    );
};

subtest 'a directory in place of a file with read contents is a change' => sub {
    my $root = tree( 'data.txt' => 'first' );
    my $now  = ( Time::HiRes::lstat("$root/data.txt") )[9];
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Time::HiRes::time = sub { return $now };
    my $before = observe( $root, {} );
    my $file   = $before->{'data.txt'};
    like $file, qr/\0[0-9a-f]{64}\z/, 'the recent observation reads the contents';
    unlink "$root/data.txt" or die "unlink data.txt: $!";
    mkdir "$root/data.txt"  or die "mkdir data.txt: $!";
    is Test::Mutation::Tree::changes( $before, observe( $root, $before ) ), ['changed data.txt'],
      'the directory is a change';
    is $before->{'data.txt'}, $file, 'the earlier state keeps the signature of the file';
};

subtest 'a same-size rewrite or a replacement with a preserved modification time is visible' => sub {
    my $root = tree( 'data.txt' => 'first', 'replace.txt' => 'first' );
    my $path = "$root/data.txt";
    my $time = 1_000_000_000;
    utime $time, $time, $path, "$root/replace.txt" or die "utime: $!";
    my $now   = int Time::HiRes::time();
    my $lstat = \&Time::HiRes::lstat;
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Time::HiRes::lstat = sub ($file) {
        my @status = $lstat->($file);
        $status[10] = $now if @status;
        return @status;
    };
    my $before = snapshot($root);
    tree_file( $path, 'other' );
    utime $time, $time, $path or die "utime: $!";
    tree_file( "$root/new.txt", 'first' );
    utime $time, $time, "$root/new.txt" or die "utime: $!";
    rename "$root/new.txt", "$root/replace.txt" or die "rename: $!";
    is Test::Mutation::Tree::changes( $before, snapshot($root) ), [ 'changed data.txt', 'changed replace.txt' ],
      'both the same inode with new content and a replacement inode count';
};

subtest 'another mode of a file or a directory is a change' => sub {
    my $root = tree( 'bin/tool' => "#!perl\n", 'data/list.txt' => 'a' );
    chmod oct '644', "$root/bin/tool" or die "chmod: $!";
    chmod oct '755', "$root/data"     or die "chmod: $!";
    my $before = snapshot($root);
    my ( $file_mode, $directory_mode ) = $^O eq 'MSWin32' ? qw(444 555) : qw(755 700);
    chmod oct $file_mode,      "$root/bin/tool" or die "chmod: $!";
    chmod oct $directory_mode, "$root/data"     or die "chmod: $!";
    is Test::Mutation::Tree::changes( $before, snapshot($root) ), [ 'changed bin/tool', 'changed data' ],
      'the snapshot records both permission changes';
};

subtest 'a path that changes its kind is a change' => sub {
    my $root   = tree( 'thing' => 'a file' );
    my $before = snapshot($root);
    unlink "$root/thing" or die "unlink: $!";
    mkdir "$root/thing"  or die "mkdir: $!";
    is Test::Mutation::Tree::changes( $before, snapshot($root) ), ['changed thing'], 'a file that became a directory';

    return unless $file_links;
    my $linked = tree( 'target' => 'x' );
    symlink 'target', "$linked/link" or die "symlink: $!";
    my $earlier = snapshot($linked);
    unlink "$linked/link" or die "unlink: $!";
    symlink 'elsewhere', "$linked/link" or die "symlink: $!";
    is Test::Mutation::Tree::changes( $earlier, snapshot($linked) ), ['changed link'], 'a link with another target';
};

# The kind of every path below a root with the content of a file and the target of a link.
sub content ( $root, @skip ) {
    my %content;
    for my $path ( sort keys snapshot( $root, @skip )->%* ) {
        my $full = "$root/$path";
        if ( -l $full ) {
            $content{$path} = 'link to ' . readlink $full;
        }
        elsif ( -d $full ) {
            $content{$path} = sprintf 'directory %04o', ( stat $full )[2] & oct '7777';
        }
        else {
            open my $handle, '<', $full or die "read $path: $!";
            $content{$path} = sprintf 'file %04o %s', ( stat $handle )[2] & oct '7777',
              do { local $/ = undef; readline $handle };
            close $handle or die "close $path: $!";
        }
    }
    return \%content;
}

sub project_tree () {
    my $root = tree(
        'lib/A.pm'             => "1;\n",
        'bin/tool'             => "#!perl\n",
        't/a.t'                => 'ok',
        't/data/deep/list.txt' => "a\nb\n",
        'docs/guide.txt'       => 'read me',
        '.git/HEAD'            => 'ref',
        '.mutation/run/x'      => 'work',
        'local/lib/perl5/B.pm' => "1;\n",
    );
    my ( $file_mode, $directory_mode ) = $^O eq 'MSWin32' ? qw(444 555) : qw(755 750);
    chmod oct $file_mode,      "$root/bin/tool" or die "chmod: $!";
    chmod oct $directory_mode, "$root/t/data"   or die "chmod: $!";
    mkdir "$root/empty" or die "mkdir: $!";
    if ($file_links) {
        symlink 'lib/A.pm', "$root/link" or die "symlink: $!";
    }
    if ($directory_links) {
        symlink 'lib',  "$root/library" or die "symlink: $!";
        symlink 'docs', "$root/mirror"  or die "symlink: $!";
    }
    utime 1_000_000_000, 1_000_000_000, "$root/lib/A.pm" or die "utime: $!";
    return $root;
}

sub copy_of ( $root, %arg ) {
    my $to = File::Temp::tempdir( CLEANUP => 1 ) . '/deep/copy';
    Test::Mutation::Tree::copy( from => $root, to => $to, skip => [], link => [], %arg );
    return $to;
}

subtest 'copy reproduces the files, directories, and links of a tree' => sub {
    my $root = project_tree();
    my $copy = copy_of( $root, skip => [ '.git', '.mutation' ], link => [ @linked_modules, 'absent' ] );
    is content( $copy, 'local' ), content( $root, '.git', '.mutation', 'local' ),
      'the same paths, kinds, contents, modes, and link targets, without the skipped paths';
    my ( $file_mode, $directory_mode ) = $^O eq 'MSWin32' ? qw(0444 0555) : qw(0755 0750);
    is content($copy)->{'bin/tool'}, "file $file_mode #!perl\n",  'the copied file keeps its mode';
    is content($copy)->{'t/data'},   "directory $directory_mode", 'the copied directory keeps its mode';
    if ($directory_links) {
        is File::Spec->canonpath( readlink "$copy/local" ), File::Spec->canonpath("$root/local"),
          'a linked path points at the original';
    }
    is [ ( stat "$copy/lib/A.pm" )[9] ], [1_000_000_000], 'a file keeps its modification time';
    ok !-e "$copy/absent" && !-l "$copy/absent", 'a linked name that the tree lacks adds nothing';
    is content( copy_of($root) ), content($root), 'without a skip or a link, the copy holds everything';
    my $counted = File::Temp::tempdir( CLEANUP => 1 ) . '/copy';
    is Test::Mutation::Tree::copy(
        from => $root,
        to   => $counted,
        skip => [ '.git', '.mutation' ],
        link => \@linked_modules
      ),
      scalar( keys content( $counted, @linked_modules )->%* ), 'the number of copied paths excludes linked modules';
};

sub add_fifo_if_supported ($path) {
    return unless $Config{d_mkfifo};
    require POSIX;
    POSIX::mkfifo( $path, oct '600' ) or die "mkfifo: $!";
    return;
}

subtest 'copy keeps a link as a link and leaves out what is no file' => sub {
    my $root     = tree( 'real/file.txt' => 'x' );
    my %expected = (
        'real'          => content($root)->{real},
        'real/file.txt' => sprintf( 'file %04o x', ( stat "$root/real/file.txt" )[2] & oct '7777' )
    );
    if ($directory_links) {
        symlink 'real', "$root/inside" or die "symlink: $!";
        $expected{inside} = 'link to real';
    }
    if ($file_links) {
        symlink '/nonexistent/at', "$root/dangles" or die "symlink: $!";
        $expected{dangles} = 'link to ' . readlink("$root/dangles");
    }
    add_fifo_if_supported("$root/pipe");
    my $copy = copy_of($root);
    is content($copy), \%expected, 'the copy preserves ordinary files and links and omits the pipe';
    my $counted = File::Temp::tempdir( CLEANUP => 1 ) . '/copy';
    my $count;
    is warns { $count = Test::Mutation::Tree::copy( from => $root, to => $counted, skip => [], link => [] ) }, 0,
      'the pipe draws no warning';
    is $count, scalar keys %expected, 'the pipe contributes no copied path';
};

subtest 'restore undoes what was created, removed, and changed' => sub {

    # The source of the restore holds a link that leads out of it, as a copy of a project does for its modules.
    my $project  = project_tree();
    my $original = content($project);
    my $master   = copy_of( $project, skip => [ '.git', '.mutation' ], link => \@linked_modules );
    my $slot     = copy_of($master);
    my $before   = snapshot($slot);
    my $wanted   = content($slot);

    # A directory takes the place of that link, with a file that has the name of a file behind the link.
    if ($directory_links) {
        unlink "$slot/local" or die "unlink: $!";
        File::Path::make_path("$slot/local/lib/perl5");
    }
    tree_file( "$slot/local/lib/perl5/B.pm", "0;\n" );

    tree_file( "$slot/stray", 'left behind' );
    File::Path::make_path("$slot/made/deeper");
    tree_file( "$slot/made/deeper/file", 'x' );
    unlink "$slot/t/a.t" or die "unlink: $!";
    File::Path::remove_tree("$slot/t/data");
    tree_file( "$slot/lib/A.pm", "0;\n# changed\n" );
    chmod oct '555', "$slot/t" or die "chmod: $!";
    my ( $lib_mode, $docs_mode ) = $^O eq 'MSWin32' ? qw(555 555) : qw(711 700);
    chmod oct $lib_mode,  "$slot/lib"  or die "chmod: $!";
    chmod oct $docs_mode, "$slot/docs" or die "chmod: $!";

    if ($directory_links) {
        unlink "$slot/library" or die "unlink: $!";
        symlink 'docs', "$slot/library" or die "symlink: $!";
        unlink "$slot/mirror" or die "unlink: $!";
        mkdir "$slot/mirror"  or die "mkdir: $!";
        tree_file( "$slot/mirror/guide.txt", 'another text' );
    }
    unlink "$slot/bin/tool" or die "unlink: $!";
    mkdir "$slot/bin/tool"  or die "mkdir: $!";
    tree_file( "$slot/bin/tool/inner", 'x' );
    rmdir "$slot/empty" or die "rmdir: $!";
    tree_file( "$slot/empty", 'now a file' );
    if ($file_links) {
        unlink "$slot/link" or die "unlink: $!";
        symlink 'elsewhere', "$slot/link" or die "symlink: $!";
    }

    my $changes = Test::Mutation::Tree::changes( $before, snapshot($slot) );
    my @paths   = qw(bin/tool bin/tool/inner docs empty lib lib/A.pm local/lib/perl5/B.pm
      made made/deeper made/deeper/file stray t t/a.t t/data t/data/deep t/data/deep/list.txt);
    push @paths, qw(library local local/lib local/lib/perl5 mirror mirror/guide.txt) if $directory_links;
    push @paths, 'link'                                                              if $file_links;
    is [ map { s/\A\w+ //r } $changes->@* ],                         [ sort @paths ], 'the changes of the trial';
    is restore( from => $master, to => $slot, changes => $changes ), scalar @paths,   'one restored path for each';
    is content($slot),                                               $wanted,         'the tree is as it was';
    is [ grep { !/\Achanged / } Test::Mutation::Tree::changes( $before, snapshot($slot) )->@* ], [],
      'and no path is missing or left over';
    is restore( from => $master, to => $slot, changes => [] ), 0, 'no change, no work';
    is content($project), $original,                              'and the tree behind the link keeps every file';
};

subtest 'remove takes a tree away, whatever rights its directories give' => sub {
    my $root = tree( 'keep/file.txt' => 'kept', 'gone/inner/file.txt' => 'x', 'gone/plain.txt' => 'y' );
    if ($directory_links) {
        symlink '../keep', "$root/gone/link" or die "symlink: $!";
    }
    chmod 0,         "$root/gone/inner" or die "chmod: $!";
    chmod oct '500', "$root/gone"       or die "chmod: $!";
    my $kept = content( $root, 'gone' );
    is Test::Mutation::Tree::remove("$root/gone"), $directory_links ? 5 : 4, 'the number of removed paths';
    is content($root),                             $kept, 'the tree is gone, and the target of its link stays';
    is Test::Mutation::Tree::remove("$root/gone"), 0,     'an absent path counts nothing';

    if ($directory_links) {
        symlink 'keep', "$root/alias" or die "symlink: $!";
        is Test::Mutation::Tree::remove("$root/alias"), 1,     'a directory link counts once';
        is content($root),                              $kept, 'removing a directory link leaves the directory';
    }
    if ($file_links) {
        symlink '/nonexistent', "$root/dangling" or die "symlink: $!";
        is Test::Mutation::Tree::remove("$root/dangling"), 1, 'a dangling link counts once';
    }
    is Test::Mutation::Tree::remove("$root/keep/file.txt"), 1,        'a single file';
    is [ sort keys content($root)->%* ],                    ['keep'], 'and nothing else';
};

like dies { Test::Mutation::Tree::remove() },          qr/Wrong number of parameters/, 'remove checks its arguments';
like dies { Test::Mutation::Tree::copy( from => 1 ) }, qr/Wrong number of parameters/, 'copy checks its arguments';
like dies { restore( from => 1 ) },                    qr/Wrong number of parameters/, 'restore checks its arguments';
subtest 'make creates a directory with every parent that it lacks' => sub {
    my $root = tree( 'plain.txt' => 'a file' );
    is Test::Mutation::Tree::make( "$root/a/b/c", "$root/a/d" ), 4, 'the number of new directories';
    ok -d "$root/a/b/c" && -d "$root/a/d", 'each directory stands';
    is Test::Mutation::Tree::make( "$root/a/b", $root ), 0, 'a directory that stands counts nothing';
    is Test::Mutation::Tree::make(),                     0, 'and neither does no directory at all';
    {
        my $ancestor = "$root/shared";
        my $leaf     = "$ancestor/leaf";
        my $make     = Test::Mutation::Tree->can('_make');
        no warnings 'redefine';                               ## no critic (TestingAndDebugging::ProhibitNoWarnings)
        local *Test::Mutation::Tree::_make = sub ($path) {    ## no critic (Variables::ProtectPrivateVars)
            my $made = $make->($path);
            mkdir $leaf or die "create competing directory: $!" if $path eq $ancestor;
            return $made;
        };
        is Test::Mutation::Tree::make($leaf), 1,
          'a competing mkdir preserves the count of parents created by the caller';
        ok -d $leaf, 'the concurrently created leaf is available to the caller';
    }
    is Raised::error( sub { Test::Mutation::Tree::make("$root/plain.txt/below") } ),
      [ 'environment', 'directory-uncreatable', "cannot create $root/plain.txt: File exists" ],
      'a file in the way is named with the reason of the system';
};

subtest 'temporary creates a new directory for its caller alone' => sub {
    my $root  = tree();
    my @paths = map { Test::Mutation::Tree::temporary( $root, 'run-' ) } 1 .. 3;
    like \@paths, [ map { qr{\A\Q$root\E/run-[[:alnum:]]{6}\z} } 1 .. 3 ], 'a name with the prefix and six letters';
    is [ List::Util::uniq(@paths) ], \@paths, 'each call gives another name';
    ok !( grep { !-d $_ } @paths ), 'each returned name identifies a directory';
    if ( $^O ne 'MSWin32' ) {
        is [ map { sprintf '%04o', ( stat $_ )[2] & oct '7777' } @paths ], [ ('0700') x 3 ],
          'the directory is open to its owner alone';
    }
    my $last_path;
    my $error = do {
        my $first = \&List::Util::first;
        no warnings 'redefine';
        local *List::Util::first = sub : prototype(&@) ( $try, @paths ) {
            return $first->( sub { $last_path = $_; return $try->() }, @paths );
        };
        Raised::error( sub { Test::Mutation::Tree::temporary( "$root/absent", 'run-' ) } );
    };
    like $last_path, qr{\A\Q$root\E/absent/run-[[:alnum:]]{6}\z}, 'the last attempted name uses the requested parent';
    my @reasons = ('No such file or directory');
    if ( $^O eq 'MSWin32' ) {
        @reasons = ();
        for my $code ( 2, 3 ) {    # ERROR_FILE_NOT_FOUND and ERROR_PATH_NOT_FOUND.
            local $^E = $code;
            push @reasons, "$^E";
        }
    }
    is $error, [ 'environment', 'directory-uncreatable', in_set( map { "cannot create $last_path: $_" } @reasons ) ],
      'the error names the directory whose creation produced the reported system error';
};

subtest 'a failure of the system is an error of the environment with the path' => sub {
    my $root  = tree( 'from/dir/file.txt' => 'x', 'from/linked/file.txt' => 'y', 'in-the-way' => 'a file' );
    my $error = sub (%arg) {
        return Raised::error(
            sub { Test::Mutation::Tree::copy( from => "$root/from", skip => [], link => [], %arg ) } );
    };
    is $error->( from => '/nonexistent/at/all', to => "$root/x" ),
      [ 'environment', 'directory-missing', 'cannot read /nonexistent/at/all: no such directory' ],
      'copy names a tree that it cannot read';
    is $error->( to => "$root/in-the-way/copy" ),
      [ 'environment', 'directory-uncreatable', "cannot create $root/in-the-way: File exists" ],
      'copy names a target that it cannot create';

    File::Path::make_path("$root/taken/dir");
    is $error->( to => "$root/taken" ),
      [ 'environment', 'directory-uncreatable', "cannot create $root/taken/dir: File exists" ],
      'copy names a directory that stands in the target';
    File::Path::make_path("$root/held/linked");
    symlink "$root/from/linked", "$root/held/linked" and die "the occupied link destination was replaced\n";
    my $reason = "$!";
    is $error->( to => "$root/held", link => ['linked'] ),
      [ 'environment', 'file-unlinkable', "cannot link $root/held/linked: $reason" ],
      'copy names a link that it cannot make';
};

subtest 'a copy ends at a signal that waits' => sub {
    my $root  = tree( map { ( "f$_.txt" => 'x' ) } 1 .. 5 );
    my $error = dies {
        Test::Mutation::Signals::watch(
            sub {
                deliver_signal('TERM');
                Test::Mutation::Tree::copy( from => $root, to => "$root-copy", skip => [], link => [] );
            }
        )
    };
    isa_ok $error, ['Test::Mutation::Interrupted'], 'the copy dies with the interruption';
    is [ File::Glob::bsd_glob("$root-copy/*") ], [], 'before it copies a file';
    Test::Mutation::Tree::remove("$root-copy");
};

subtest 'a path that the system refuses to change is named' => sub {
    Capability::has( 'unprivileged', $> != 0, 'the superuser changes every path' ) or return;
    my $root = tree( 'from/sealed.txt' => 'x', 'closed/inner/file.txt' => 'y' );
    chmod 0, "$root/from/sealed.txt" or die "chmod: $!";
    like snapshot("$root/from")->{'sealed.txt'}, qr/\Afile 0000 [^\0]+\z/,
      'a recent unreadable file still has its metadata identity';
    like Raised::error(
        sub { Test::Mutation::Tree::copy( from => "$root/from", to => "$root/to", skip => [], link => [] ) } ),
      [
        'environment', 'file-uncopyable',
        qr{\Acannot copy \Q$root\E/from/sealed[.]txt to \Q$root\E/to/sealed[.]txt: Permission denied\z}
      ],
      'a file without the right to read';

    chmod oct '500', "$root/closed" or die "chmod: $!";
    is Raised::error( sub { Test::Mutation::Tree::remove("$root/closed/inner") } ),
      [ 'environment', 'file-unremovable', "cannot remove $root/closed/inner: Permission denied" ],
      'a directory whose parent keeps its entries';
    chmod oct '700', "$root/closed" or die "chmod: $!";
};
like dies { Test::Mutation::Tree::snapshot( root => 1 ) }, qr/Wrong number of parameters/,
  'snapshot checks its arguments';
like dies { Test::Mutation::Tree::changes( {}, [] ) }, qr/did not pass type constraint/, 'changes checks its arguments';

subtest 'the copy records the same state as an independent snapshot and retains it after restoration' => sub {
    my $source = project_tree();
    add_fifo_if_supported("$source/unused.pipe");
    my $state = {};
    my $copy  = copy_of( $source, skip => [ '.git', '.mutation' ], link => \@linked_modules, state => $state );
    is $state, snapshot($copy), 'the state represents files, completed directory modes and the selected link';
    my $working = "$copy/lib/A.pm";
    tree_file( $working,          "changed\n" );
    tree_file( "$copy/transient", "new\n" );
    my $changes = Test::Mutation::Tree::changes( $state, snapshot($copy) );
    is $changes, [ 'changed lib/A.pm', 'created transient' ], 'a file replacement and a new file are distinguished';
    restore( from => $source, to => $copy, changes => $changes, state => $state );
    is $state, snapshot($copy), 'the restored inode and metadata become the reference for reuse';
    ok !exists $state->{transient}, 'a temporary file is absent from the restored reference';
    tree_file( $working, "another\n" );
    is Test::Mutation::Tree::changes( $state, snapshot($copy) ), ['changed lib/A.pm'],
      'the next job can detect another change';
};
done_testing;
