package FileTimeFixture;
use v5.36;
use Config         qw(%Config);
use File::Basename ();
use File::Spec     ();
use Time::HiRes    ();

my $script = File::Spec->rel2abs( File::Basename::dirname(__FILE__) . '/file-times.ps1' );

sub ticks ( $mode, $path, $epoch, @times ) {
    if ( $Config{osname} eq 'MSWin32' ) {
        open my $out, '-|', 'powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script, $mode,
          $path, $epoch, @times
          or die "run native file clock: $!";
        chomp( my @result = <$out> );
        close $out or die "native file clock failed with status $?";
        return @result;
    }
    if ( $mode eq 'set' ) {
        my @seconds = map { $epoch + $_ / 10_000_000 } @times;
        Time::HiRes::utime( $seconds[0], $seconds[1], $path ) or die "set subsecond times: $!";
        return;
    }
    return map { sprintf '%.0f', ( $_ - $epoch ) * 10_000_000 } ( Time::HiRes::stat($path) )[ 8, 9 ];
}

1;
