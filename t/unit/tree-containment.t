use v5.36;
use Test2::V0;
use File::Spec::Unix  ();
use File::Spec::Win32 ();
use Test::Mutation::Tree;

isa_ok dies { Test::Mutation::Tree::physical( [] ) }, ['Error::TypeTiny'], 'a physical path requires a filesystem name';
isa_ok dies { Test::Mutation::Tree::relative( '/project', [] ) }, ['Error::TypeTiny'],
  'a relative path requires a filesystem name for the source';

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
done_testing;
