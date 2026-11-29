use v5.36;
use Test::Mutation;
use Cpanel::JSON::XS;
use DBI;
use DBD::SQLite;

print "$INC{$_}\n" for qw(Test/Mutation.pm Cpanel/JSON/XS.pm DBI.pm DBD/SQLite.pm);
