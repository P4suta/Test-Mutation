package LibraryCoverage;
use v5.36;

sub bounded_database ($directory) {
    require Devel::Cover::DB;

    opendir my $handle, "$directory/runs" or die "read coverage runs: $!\n";
    my @paths = map { "$directory/runs/$_" } sort grep { !/\A[.]?[.]\z/ } readdir $handle;
    closedir $handle or die "close coverage runs: $!\n";
    die "no coverage runs found\n" if !@paths;

    my $database = Devel::Cover::DB->new( base => $directory, runs => {}, changed_files => {} );
    my ( %digests, $criteria );
    for my $path (@paths) {
        my $raw   = Devel::Cover::DB->new( base => $directory, db => $path );
        my @names = keys $raw->{runs}->%*;
        die "coverage run $path must contain one witness\n" if @names != 1;
        my $run = $raw->{runs}{ $names[0] };
        die "coverage run $path has no collected criteria\n" if ref $run->{collected} ne 'ARRAY';
        die "coverage run $path has no counts\n"             if ref $run->{count} ne 'HASH';
        die "coverage run $path has no source digests\n"     if ref $run->{digests} ne 'HASH';

        my @collected = sort $run->{collected}->@*;
        my %unique    = map { $_ => 1 } @collected;
        die "coverage run $path repeats a criterion\n" if keys(%unique) != @collected;
        $criteria = \@collected unless defined $criteria;
        die "coverage criteria changed in $path\n" if join( "\0", @$criteria ) ne join( "\0", @collected );

        for my $file ( sort keys $run->{digests}->%* ) {
            my $digest = $run->{digests}{$file};
            die "coverage run $path has no digest for $file\n" if !defined $digest || !length $digest;
            die "coverage source changed for $file\n"
              if exists $digests{$file} && $digests{$file} ne $digest;
            $digests{$file} = $digest;
        }

        my $normalized = Devel::Cover::DB->new(
            base => $directory,
            runs => {
                bounded => {
                    collected => [@$criteria],
                    count     => $run->{count},
                    digests   => $run->{digests},
                }
            }
        );
        $database->merge($normalized);
        die "coverage source changed while merging $path\n" if keys $database->{changed_files}->%*;
    }
    die "coverage aggregation exceeded one witness\n" if keys( $database->{runs}->%* ) != 1;
    return $database;
}

sub sources ( $modules, $measured, $root ) {
    my %needed = map { $_ => 1 } @$modules;
    my %selected;
    for my $path (@$measured) {
        my $relative = $path =~ s{^\Q$root/\E}{}r;
        next unless $needed{$relative};
        die "duplicate coverage for $relative\n" if exists $selected{$relative};
        $selected{$relative} = $path;
    }
    for my $path (@$modules) {
        die "missing coverage for $path\n" unless exists $selected{$path};
    }
    return [ @selected{@$modules} ];
}

sub floors ($lines) {
    my %floors;
    for my $line (@$lines) {
        chomp $line;
        my ( $criterion, $covered, $total ) = $line =~ /\A(statement|branch)\t(0|[1-9][0-9]*)\t([1-9][0-9]*)\z/;
        die "invalid coverage floor: $line\n"       if !defined $criterion || $covered > $total;
        die "duplicate $criterion coverage floor\n" if exists $floors{$criterion};
        $floors{$criterion} = [ 0 + $covered, 0 + $total ];
    }
    for my $criterion (qw(statement branch)) {
        die "missing $criterion coverage floor\n" unless exists $floors{$criterion};
    }
    return \%floors;
}

sub findings ( $counts, $floors ) {
    my @found;
    for my $criterion (qw(statement branch)) {
        my ( $covered,  $total ) = $counts->{$criterion}->@*;
        my ( $required, $base )  = $floors->{$criterion}->@*;
        if ( !$total ) {
            push @found, "$criterion coverage has no observations";
        }
        elsif ( $covered * $base < $required * $total ) {
            push @found, "$criterion coverage $covered/$total is below $required/$base";
        }
    }
    return \@found;
}

1;
