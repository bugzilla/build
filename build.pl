#!/usr/bin/env perl

use warnings;
use strict;

use Cwd qw(getcwd);
use File::Temp qw(tempdir);
use FindBin qw($RealBin);
use Getopt::Long;

our %switch;
GetOptions(\%switch, 'docs|d', 'devel|x=s') or die "Usage: $0 [--docs] [--devel <version>] security-<branch>\n";

my $security_branch = shift @ARGV
  or die "Usage: $0 [--docs] [--devel <version>] security-<branch>\n";
@ARGV and die "Usage: $0 [--docs] [--devel <version>] security-<branch>\n";
$security_branch =~ /\Asecurity-[A-Za-z0-9][A-Za-z0-9.-]*\z/
  or die "Invalid security branch name: $security_branch\n";

sub do_command {
    print join(' ', @_), "\n";
    my $status = system @_;
    $status == -1 and die "Could not execute @_: $!\n";
    $status & 127 and die "Command terminated by signal " . ($status & 127) . ": @_\n";
    my $exit_code = $status >> 8;
    $exit_code == 0 or die "Command exited with status $exit_code: @_\n";
}

sub read_file {
    my ($path) = @_;
    open my $fh, '<', $path or die "Could not read $path: $!\n";
    my $contents = do { local $/; <$fh> };
    close $fh or die "Could not close $path: $!\n";
    return $contents;
}

my $git_url = 'https://github.com/bugzilla/bugzilla-security.git';
my $temp_dir = tempdir('bugzilla-release-XXXXXX', TMPDIR => 1, CLEANUP => 1);
my $checkout_dir = "$temp_dir/checkout";

do_command('git', 'clone', '--single-branch', '--depth', '1',
    '--branch', $security_branch, $git_url, $checkout_dir);

my $constants_file = "$checkout_dir/Bugzilla/Constants.pm";
open my $constants_fh, '<', $constants_file
  or die "Could not read $constants_file: $!\n";
my $constants = do { local $/; <$constants_fh> };
close $constants_fh or die "Could not close $constants_file: $!\n";

my $version;
if ($constants =~ /^\s*use\s+constant\s+BUGZILLA_VERSION\s*=>\s*(['"])([^'"]+)\1/m) {
    $version = $2;
}
elsif ($constants =~ /^\s*my\s+\$bugzilla_version\s*=\s*(['"])([^'"]+)\1\s*;/m) {
    $version = $2;
}
$version or die "Could not find BUGZILLA_VERSION in $constants_file\n";
if ($switch{'devel'}) {
  $version = $switch{'devel'};
} else {
  $version =~ /\A\d+(?:\.\d+)+\z/
    or die "BUGZILLA_VERSION is not a final release number: $version\n";
}

my $bugzilla_dir = "bugzilla-$version";
my $output_dir = "$RealBin/output";
-d $output_dir or mkdir $output_dir or die "Could not create $output_dir: $!\n";
my $archive_file = "$output_dir/$bugzilla_dir.tar.gz";
-e $bugzilla_dir and die "$bugzilla_dir already exists\n";
-e $archive_file and die "$archive_file already exists\n";

if ($switch{'docs'} && $security_branch eq 'security-5.3') {
    print "Skipping documentation build for $security_branch; documentation is disabled on this branch.\n";
}
elsif ($switch{'docs'}) {
    my $original_dir = getcwd();
    my $perl_lib_dir = "$original_dir/.perl-libs/$bugzilla_dir";
    my $rtd_config_file;
    for my $filename ('.readthedocs.yaml', '.readthedocs.yml') {
        my $path = "$checkout_dir/$filename";
        if (-f $path) {
            $rtd_config_file = $path;
            last;
        }
    }
    $rtd_config_file or die "No Read the Docs configuration found in $security_branch\n";

    my $rtd_config = read_file($rtd_config_file);
    my ($python_version) = $rtd_config =~ /^\s+python:\s*["']?(\d+\.\d+)["']?\s*$/m;
    $python_version or die "Could not find Python version in $rtd_config_file\n";
    my ($requirements_file) = $rtd_config =~ /^\s*-\s+requirements:\s*([^\s#]+)/m;
    $requirements_file or die "Could not find Python requirements in $rtd_config_file\n";
    $requirements_file !~ m{(?:\A|/)\.\.(?:/|\z)}
      or die "Invalid Python requirements path in $rtd_config_file\n";
    my $requirements_path = "$checkout_dir/$requirements_file";
    -f $requirements_path or die "Python requirements file not found: $requirements_path\n";

    my $python_venv_dir = "$original_dir/.python-venvs/$bugzilla_dir";
    if (!-x "$python_venv_dir/bin/python") {
        do_command("python$python_version", '-m', 'venv', $python_venv_dir);
    }
    do_command("$python_venv_dir/bin/python", '-m', 'pip', 'install',
        '-r', $requirements_path);

    my %debian_perl_modules = (
        'libfile-copy-recursive-perl' => 'File::Copy::Recursive',
    );
    my %perl_modules;
    while ($rtd_config =~ /^\s*-\s*(lib[\w.+-]*-perl)\s*$/mg) {
        my $package = $1;
        exists $debian_perl_modules{$package}
          or die "No CPAN module mapping for RTD package $package\n";
        $perl_modules{$debian_perl_modules{$package}} = 1;
    }

    my $docs_script = read_file("$checkout_dir/docs/makedocs.pl");
    while ($docs_script =~ /^\s*use\s+([A-Za-z_]\w*(?:::\w+)*)/mg) {
        my $module = $1;
        next if $module =~ /\A(?:base|constant|feature|lib|open|parent|strict|utf8|warnings)\z/;
        next if $module =~ /\ABugzilla::/ || $module =~ /::Bugzilla\z/;
        $perl_modules{$module} = 1;
    }

    do_command('cpanm', '-l', $perl_lib_dir, sort keys %perl_modules);

    {
        local $ENV{PATH} = "$python_venv_dir/bin:" . ($ENV{PATH} // '');
        chdir $checkout_dir or die "Could not enter $checkout_dir: $!\n";
        print "Building docs...\n";
        do_command('perl', "-I$perl_lib_dir/lib/perl5", './docs/makedocs.pl');
        chdir $original_dir or die "Could not return to $original_dir: $!\n";
    }
}

my $release_dir = "$temp_dir/$bugzilla_dir";
rename $checkout_dir, $release_dir
  or die "Could not rename $checkout_dir to $release_dir: $!\n";

do_command('tar', '-czf', $archive_file,
    '--exclude=.git', '--exclude=.bzr', '--exclude=.hg', '--exclude=CVS',
    '--exclude=.github', '-C', $temp_dir, $bugzilla_dir);

print "Created $archive_file from $security_branch ($version)\n";
