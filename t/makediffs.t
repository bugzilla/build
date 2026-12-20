use strict;
use warnings;

use Cwd qw(getcwd);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use IO::Uncompress::Gunzip qw(gunzip $GunzipError);
use Test::More;

sub setup {
    my $root = tempdir(CLEANUP => 1);
    make_path("$root/output", "$root/mirror", "$root/bin");
    copy("$Bin/../makediffs.pl", "$root/makediffs.pl") or die $!;
    open my $curl, '>', "$root/bin/curl" or die $!;
    print {$curl} <<'CURL';
#!/usr/bin/env perl
use strict;
use warnings;
use File::Copy qw(copy);
my ($output, $url);
while (@ARGV) {
    my $arg = shift @ARGV;
    $output = shift @ARGV if $arg eq '--output';
    $url = $arg if $arg =~ m{^https://};
}
$url =~ m{([^/]+)$} or die "Missing download URL\n";
open my $log, '>>', $ENV{TEST_CURL_LOG} or die $!;
print {$log} "$url\n";
close $log or die $!;
copy("$ENV{TEST_MIRROR}/$1", $output) or die "Download failed: $!\n";
CURL
    close $curl or die $!;
    chmod 0755, "$root/bin/curl" or die $!;
    return $root;
}

sub write_release {
    my ($base, $version) = @_;
    my $dir = "$base/bugzilla-$version";
    make_path("$dir/lib", "$dir/docs", "$dir/.github");
    for my $file ('lib/example.txt', 'docs/manual.txt', '.gitignore',
        '.gitattributes', '.bzrignore', '.editorconfig', '.github/workflow.yml') {
        open my $fh, '>', "$dir/$file" or die $!;
        print {$fh} "$version\n";
        close $fh or die $!;
    }
}

sub make_archive {
    my ($root, $version, $destination) = @_;
    my $staging = "$root/fixtures";
    write_release($staging, $version);
    system('tar', '-czf', "$destination/bugzilla-$version.tar.gz",
        '-C', $staging, "bugzilla-$version") == 0 or die "tar failed\n";
}

sub run_builder {
    my ($root, @args) = @_;
    local $ENV{PATH} = "$root/bin:$ENV{PATH}";
    local $ENV{TEST_MIRROR} = "$root/mirror";
    local $ENV{TEST_CURL_LOG} = "$root/downloads.log";
    system($^X, "$root/makediffs.pl", @args);
    return $?;
}

sub read_gzip {
    my ($path) = @_;
    gunzip $path => \my $contents or die "gunzip failed: $GunzipError";
    return $contents;
}

subtest '5.0.4 branch progression and exclusions' => sub {
    my $root = setup();
    my @prior = ('5.0', '5.0.1', '5.0.2', '5.0.3', '5.0.4', '5.0.4.1');
    write_release("$root/output", $_) for (@prior, '5.0.4.2');
    is(run_builder($root, '5.0.4.2'), 0, 'generates patches');
    for my $version (@prior) {
        for my $suffix ('', '-nodocs') {
            ok(-f "$root/output/bugzilla-$version-to-5.0.4.2$suffix.diff.gz",
                "patch for $version$suffix exists");
        }
    }
    my $full = read_gzip("$root/output/bugzilla-5.0-to-5.0.4.2.diff.gz");
    my $nodocs = read_gzip("$root/output/bugzilla-5.0-to-5.0.4.2-nodocs.diff.gz");
    like($full, qr{lib/example\.txt}, 'full patch includes lib');
    like($full, qr{docs/manual\.txt}, 'full patch includes docs');
    like($nodocs, qr{lib/example\.txt}, 'no-docs patch includes lib');
    unlike($nodocs, qr{docs/manual\.txt}, 'no-docs patch omits docs');
    unlike($full, qr{^--- \S+/(?:\.gitignore|\.gitattributes|\.bzrignore|\.editorconfig|\.github)(?:/|\s)}m,
        'repository configuration excluded');
    isnt(run_builder($root, '5.0.4.2'), 0, 'refuses existing patches');
};

subtest '5.2 branch progression, extraction and downloads' => sub {
    my $root = setup();
    make_archive($root, '5.2.1', "$root/output");
    make_archive($root, '5.0.5', "$root/output");
    make_archive($root, '5.0.6', "$root/mirror");
    write_release("$root/output", '5.2');
    is(run_builder($root, '5.2.1'), 0, 'generates patches from mixed inputs');
    for my $version ('5.0.5', '5.0.6', '5.2') {
        ok(-f "$root/output/bugzilla-$version-to-5.2.1.diff.gz",
            "patch for $version exists");
        ok(-f "$root/output/bugzilla-$version-to-5.2.1-nodocs.diff.gz",
            "no-docs patch for $version exists");
    }
    ok(-d "$root/output/bugzilla-5.2.1", 'unpacks target archive');
    ok(-d "$root/output/bugzilla-5.0.5", 'unpacks existing prior archive');
    ok(-f "$root/output/bugzilla-5.0.6.tar.gz", 'retains downloaded archive');
    open my $log, '<', "$root/downloads.log" or die $!;
    my @downloads = <$log>;
    close $log or die $!;
    is_deeply(\@downloads,
        ["https://ftp.mozilla.org/pub/webtools/bugzilla/5.2-branch/bugzilla-5.0.6.tar.gz\n"],
        'downloads only missing release from correct branch');
};

subtest 'invalid and missing releases fail' => sub {
    my $root = setup();
    isnt(run_builder($root, '5.3.4'), 0, 'rejects development release');
    isnt(run_builder($root, '5.2.1'), 0, 'rejects missing target');
    write_release("$root/output", '5.2');
    isnt(run_builder($root, '5.2'), 0, 'reports missing prior download');
    ok(!-e "$root/output/bugzilla-5.0.5-to-5.2.diff.gz", 'no patch after failed download');
};

subtest 'binary patches and manual fallback' => sub {
    my $root = setup();
    write_release("$root/output", $_) for ('5.0.5', '5.0.6');
    write_release("$root/legacy", '5.0.5');
    for my $item (
        ["$root/output/bugzilla-5.0.5", 'changed file.dat', 'old'],
        ["$root/output/bugzilla-5.0.5", 'deleted.dat', 'deleted'],
        ["$root/output/bugzilla-5.0.6", 'changed file.dat', 'new'],
        ["$root/output/bugzilla-5.0.6", 'added.dat', 'added'],
        ["$root/legacy/bugzilla-5.0.5", 'changed file.dat', 'old'],
        ["$root/legacy/bugzilla-5.0.5", 'deleted.dat', 'deleted'],
    ) {
        open my $fh, '>', "$item->[0]/lib/$item->[1]" or die $!;
        binmode $fh;
        print {$fh} "\0$item->[2]\n";
        close $fh or die $!;
    }
    chmod 0755, "$root/output/bugzilla-5.0.6/lib/example.txt" or die $!;
    symlink 'example.txt', "$root/output/bugzilla-5.0.6/lib/link" or die $!;
    is(run_builder($root, '5.0.6'), 0, 'generates binary-capable patches');
    my $patch = read_gzip("$root/output/bugzilla-5.0.5-to-5.0.6.diff.gz");
    like($patch, qr/^#   added "lib\/added\.dat"$/m, 'lists added binary');
    like($patch, qr/^#   modified "lib\/changed file\.dat"$/m, 'lists modified binary with space');
    like($patch, qr/^#   deleted "lib\/deleted\.dat"$/m, 'lists deleted binary');
    like($patch, qr/git apply --no-index --whitespace=nowarn -p2/, 'includes Git application instructions');
    like($patch, qr/patch -p2/, 'includes traditional patch instructions');
    open my $fh, '>', "$root/change.patch" or die $!;
    print {$fh} $patch;
    close $fh or die $!;

    my $original = getcwd();
    chdir "$root/output/bugzilla-5.0.5" or die $!;
    is(system('git', 'apply', '--no-index', '--whitespace=nowarn', '-p2', "$root/change.patch"), 0,
        'git apply succeeds without repository metadata');
    is(system('cmp', '-s', 'lib/changed file.dat',
        "$root/output/bugzilla-5.0.6/lib/changed file.dat"), 0, 'git applies modified binary');
    is(system('cmp', '-s', 'lib/added.dat',
        "$root/output/bugzilla-5.0.6/lib/added.dat"), 0, 'git applies added binary');
    ok(!-e 'lib/deleted.dat', 'git applies binary deletion');
    is(system('cmp', '-s', 'lib/example.txt',
        "$root/output/bugzilla-5.0.6/lib/example.txt"), 0, 'git applies text');
    ok(-x 'lib/example.txt', 'git applies executable permission');
    is(readlink('lib/link'), 'example.txt', 'git creates symbolic link');

    chdir "$root/legacy/bugzilla-5.0.5" or die $!;
    is(system('patch', '--batch', '-p2', '-i', "$root/change.patch"), 0,
        'traditional patch accepts preamble and applies text');
    is(system('cmp', '-s', 'lib/example.txt',
        "$root/output/bugzilla-5.0.6/lib/example.txt"), 0, 'traditional patch applies text');
    isnt(system('cmp', '-s', 'lib/changed file.dat',
        "$root/output/bugzilla-5.0.6/lib/changed file.dat"), 0,
        'traditional patch leaves listed binary for manual replacement');
    chdir $original or die $!;
};

done_testing();
