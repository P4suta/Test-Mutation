use strict;
use warnings;
use Test::More;
use lib 't/shim/lib';
use ShimHarness qw(project write_file run_bare);

# Experiment E10: does an END block run after a compile error in the main program?
# The shim writes its end record from an END block, so the answer decides what a process without that record means.

my $root = project();
write_file( "$root/lib/Ender.pm", <<'PERL' );
package Ender;
use strict;
use warnings;
END { syswrite STDOUT, "module-end status=$?\n" }
1;
PERL
write_file( "$root/lib/Broken.pm", "package Broken;\nsub value { 1 +* }\n1;\n" );

# The lines that the program and the END blocks wrote, then how the process ended.
sub ending {
    my ( $script, @switches ) = @_;
    write_file( "$root/script.pl", $script );
    my ( $run, $error );
    eval { $run = run_bare( root => $root, args => [ '-Ilib', '-MEnder', @switches, 'script.pl' ] ); 1 }
      or $error = $@;
    return $error if defined $error;
    return join q{ }, ( map { "$_;" } split /\n/, $run->{stdout} ), "exit=$run->{status}", "signal=$run->{signal}";
}

my $say_ran        = qq{syswrite STDOUT, "ran\\n";\n};
my $main_end       = qq{END { syswrite STDOUT, "main-end\\n" }\n};
my $error_line     = "my \$broken = ;\n";
my $compile_exit   = $^O eq 'MSWin32' ? qr/[1-9][0-9]*/ : qr/255/;
my $module_failure = qr/module-end status=($compile_exit); exit=\1 signal=0/;

like ending( $say_ran . $error_line ), qr/\A$module_failure\z/,
  'after a compile error in the main program the END block of a -M module reads the exit status';
like ending( $main_end . $error_line ), qr/\Amain-end; $module_failure\z/,
  'an END block of the main program that stands before the error runs too';
like ending( $error_line . $main_end ), qr/\A$module_failure\z/,
  'an END block that stands after the error never compiled and does not run';
like ending("use Broken;\n$say_ran"), qr/\A$module_failure\z/,
  'after a compile error in a module that the main program uses the END block runs';
is ending("BEGIN { exit 4 }\n$say_ran"), 'module-end status=4; exit=4 signal=0',
  'after an exit during the compilation the END block runs and reads the status of the exit';

is ending( $say_ran, '-c' ), 'exit=0 signal=0', 'under -c no END block runs after a program that compiles';
like ending( $error_line, '-c' ), qr/\Aexit=$compile_exit signal=0\z/,
  'under -c no END block runs after a compile error';

is ending($say_ran),    'ran; module-end status=0; exit=0 signal=0', 'a program that ends runs the END block';
is ending("exit 3;\n"), 'module-end status=3; exit=3 signal=0',      'an exit runs the END block with its status';
is ending("\$! = 0;\ndie qq{stop\\n};\n"), 'module-end status=255; exit=255 signal=0',
  'a die runs the END block with the status 255';

is ending("use POSIX ();\nPOSIX::_exit(5);\n"), 'exit=5 signal=0', 'POSIX::_exit runs no END block';
write_file( "$root/replaced.pl", "syswrite STDOUT, qq{replaced\\n};\n" );
write_file( "$root/exec.pl",     "exec { \$^X } \$^X, 'replaced.pl' or die qq{exec: \$!};\n" );

# The reader keeps the job alive until the replacement process on Windows closes the inherited output pipe.
write_file( "$root/read-exec.pl", <<'PERL' );
open my $pipe, '-|', $^X, '-Ilib', '-MEnder', 'exec.pl' or die "start interpreter: $!";
while (my $line = <$pipe>) { print $line or die "write output: $!"; }
close $pipe or die "interpreter exit: $?";
PERL
my $replaced = run_bare( root => $root, args => ['read-exec.pl'] );
is_deeply [ @{$replaced}{qw(stdout status signal)} ], [ "replaced\n", 0, 0 ],
  'a process that replaced its program runs no END block';
if ( $^O eq 'MSWin32' ) {
    is ending("use POSIX ();\nPOSIX::_exit(21);\n"), 'exit=21 signal=0', 'a native abrupt exit writes no END record';
}
else {
    like ending("kill 'TERM', \$\$;\nsleep 5;\n"), qr/was not contained: terminated by signal 15/,
      'a process that a signal ended is rejected';
}

done_testing;
