use v5.36;
use Test2::V0;
use File::Spec::Unix  ();
use File::Spec::Win32 ();
use Test::Mutation::Tree;

isa_ok dies { Test::Mutation::Tree::physical( [] ) }, ['Error::TypeTiny'], 'a physical path requires a filesystem name';
isa_ok dies { Test::Mutation::Tree::relative( '/project', [] ) }, ['Error::TypeTiny'],
  'a relative path requires a filesystem name for the source';
for my $name (qw(absolute parent name contains find_root find_entries)) {
    my $operation = Test::Mutation::Tree->can($name);
    isa_ok dies { $operation->() }, ['Error::TypeTiny'], "$name requires its path arguments";
}

for my $case (
    [ 'File::Spec::Unix',  '/project',        '/project',            1 ],
    [ 'File::Spec::Unix',  '/project',        '/project/..lib',      1 ],
    [ 'File::Spec::Unix',  '/project',        '/project-foreign',    0 ],
    [ 'File::Spec::Unix',  '/project',        '/neighbor/lib',       0 ],
    [ 'File::Spec::Win32', 'C:/work/project', 'C:\work\project\lib', 1 ],
    [ 'File::Spec::Win32', 'C:/work/project', 'C:\work\other\lib',   0 ],
    [ 'File::Spec::Win32', 'C:/work/project', 'D:\work\project\lib', 0 ],
    [ 'File::Spec::Win32', '//host/data/p',   '//host/data/p/lib',   1 ],
    [ 'File::Spec::Win32', '//host/data/p',   '//host/other/p/lib',  0 ],
  )
{
    my ( $flavor, $root, $file, $contained ) = @$case;
    local @File::Spec::ISA = ($flavor);    ## no critic (Variables::ProtectPrivateVars)
    is !!Test::Mutation::Tree::contains( $root, $file ), !!$contained, "$root contains $file = $contained";
}
subtest 'the Windows relative path splits characters at real directory boundaries' => sub {
    local $^O              = 'MSWin32';
    local @File::Spec::ISA = ('File::Spec::Win32');    ## no critic (Variables::ProtectPrivateVars)
    local $INC{'Win32.pm'} = __FILE__;
    no warnings qw(once redefine);
    local *Win32::GetACP = sub { return 932 };
    my $name = "\x83\x5c";
    local $File::Basename::Fileparse_fstype = 'MSWin32';    ## no critic (Variables::ProhibitPackageVars)
    is Test::Mutation::Tree::absolute( "$name/lib", 'Q:/work' ), "Q:\\work\\$name\\lib",
      'the absolute path keeps both the trailing multibyte character and its separator';
    is Test::Mutation::Tree::absolute( $name, 'Q:/work' ), "Q:\\work\\$name",
      'an absolute operand can end in a multibyte component';
    local *Cwd::getcwd = sub { return "Q:/work/$name" };
    is Test::Mutation::Tree::absolute('lib'), "Q:\\work\\$name\\lib",
      'resolving against the current directory decodes its native bytes';
    my @drives;
    local *Cwd::getdcwd = sub ($volume) {
        push @drives, $volume;
        return "D:/sources/$name" if $volume eq 'D:';
        return;
    };
    my $relative = Test::Mutation::Tree::absolute('D:project');
    is $relative, "D:\\sources\\$name\\project", 'a drive-relative project uses the current directory of its own drive';
    is Test::Mutation::Tree::absolute( 'D:project', q{} ), $relative,
      'an empty base still resolves the path on its own drive';
    @drives = ();
    is Test::Mutation::Tree::absolute( 'D:project', 'Q:/chosen' ), 'Q:\\chosen\\project',
      'an explicit base retains the native path resolution rules';
    is Test::Mutation::Tree::absolute('D:/fixed'), 'D:\\fixed', 'a full drive path needs no working directory';
    is \@drives, [], 'an explicit base and a full path never query the drive directory';
    is Test::Mutation::Tree::absolute('Q:local'), "Q:\\work\\$name\\local",
      'the current drive uses the process directory when the drive query is unavailable';
    is dies { Test::Mutation::Tree::absolute('E:missing') }, object { call id => 'directory-unopenable' },
      'an unavailable drive cannot select a different project on the current drive';
    is Test::Mutation::Tree::parent("Q:/work/$name/lib"), "Q:/work/$name",
      'the parent of a new directory retains the final character of its name';
    is Test::Mutation::Tree::name("Q:/work/$name"), $name,
      'the last filename component can end in a multibyte character';
    is Test::Mutation::Tree::relative( 'Q:/work', "Q:/work/$name/lib" ), "$name/lib",
      'the relative path retains the original bytes of each component';
    ok Test::Mutation::Tree::contains( "Q:/work/$name", "Q:/work/$name/lib" ), 'a directory contains its child';
    ok !Test::Mutation::Tree::contains( "Q:/work/$name", "Q:/work/${name}other" ),
      'a sibling with the same first character has a distinct component';
};
done_testing;
