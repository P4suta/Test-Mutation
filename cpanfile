use strict;
use warnings;
requires 'perl', '5.036';

requires 'Cpanel::JSON::XS',                 '4.83';
requires 'DateTime::TimeZone::Local::Win32', '2.06' if $^O eq 'MSWin32';
requires 'DBI',                              '1.656';
requires 'DBD::SQLite',                      '1.78';
requires 'Moo',                              '2.005005';
requires 'PPI',                              '1.291';
requires 'PPIx::QuoteLike',                  '0.024';
requires 'PPIx::Regexp',                     '0.092';
requires 'TAP::Parser',                      '3.52';
requires 'TOML::Tiny',                       '0.22';
requires 'Type::Tiny',                       '2.010001';

on test => sub {
    requires 'Test2::Suite', '0.000162';
    requires 'Win32::Process' if $^O eq 'MSWin32';
};

on develop => sub {
    requires 'App::cpm',           'v1.1.7';
    requires 'CPAN::Audit',        '20240000';
    requires 'Carton',             '1.0.35';
    requires 'Devel::Cover',       '1.52';
    requires 'JSON::Schema::Tiny', '0.036';
    requires 'Perl::Critic',       '1.156';
    requires 'Perl::Tidy',         '20240903';
    requires 'Test::Pod',          '1.52';

    # Keep build helpers in local/ so Carton can record them when cpm reuses prebuilt distributions.
    requires 'File::ShareDir::Install', '0.14';
    requires 'Module::Build',           '0.4234';
};
