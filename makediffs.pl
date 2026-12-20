#!/usr/bin/env perl

use strict;
use warnings;

use Cwd qw(getcwd);
use File::Copy qw(copy);
use File::Find qw(find);
use File::Path qw(make_path);
use File::Temp qw(tempdir tempfile);
use FindBin qw($RealBin);
use IO::Compress::Gzip qw($GzipError);
use JSON::PP ();

sub run_command {
    print join(' ', @_), "\n";
    my $status = system @_;
    $status == -1 and die "Could not execute @_: $!\n";
    $status & 127 and die "Command terminated by signal " . ($status & 127) . ": @_\n";
    $status == 0 or die "Command exited with status " . ($status >> 8) . ": @_\n";
}

sub prior_releases {
    my ($version) = @_;
    my @prior;
    my $source;

    if ($version =~ /\A5\.0(?:\.([1-4]))?\z/) {
        my $micro = $1 || 0;
        @prior = ('5.0', map { "5.0.$_" } 1 .. $micro - 1) if $micro;
        $source = '5.0-branch';
    }
    elsif ($version =~ /\A5\.0\.4\.([1-9][0-9]*)\z/) {
        @prior = ('5.0', (map { "5.0.$_" } 1 .. 4),
            (map { "5.0.4.$_" } 1 .. $1 - 1));
        $source = '5.0-branch';
    }
    elsif ($version eq '5.0.5') {
        $source = '5.2-branch';
    }
    elsif ($version eq '5.0.6') {
        @prior = ('5.0.5');
        $source = '5.2-branch';
    }
    elsif ($version =~ /\A5\.2(?:\.([1-9][0-9]*))?\z/) {
        my $micro = $1 || 0;
        @prior = ('5.0.5', '5.0.6');
        push @prior, ('5.2', map { "5.2.$_" } 1 .. $micro - 1) if $micro;
        $source = '5.2-branch';
    }
    else {
        die "Unsupported target version: $version (expected a stable 5.0.4.x or 5.2.x release)\n";
    }

    return ($source, @prior);
}

sub unpack_release {
    my ($version, $source, $download) = @_;
    my $directory = "bugzilla-$version";
    return if -d $directory && !-l $directory;
    -e $directory || -l $directory and die "$directory exists but is not a release directory\n";

    my $archive = "$directory.tar.gz";
    if (!-f $archive) {
        $download or die "Target release not found: $directory or $archive\n";
        my ($fh, $temporary) = tempfile('.download-XXXXXX', DIR => '.', UNLINK => 1);
        close $fh or die "Could not close $temporary: $!\n";
        my $url = "https://ftp.mozilla.org/pub/webtools/bugzilla/$source/$archive";
        run_command('curl', '--fail', '--location', '--silent', '--show-error',
            '--output', $temporary, $url);
        rename $temporary, $archive or die "Could not save $archive: $!\n";
    }

    open my $listing, '-|', 'tar', '-tzf', $archive
      or die "Could not list $archive: $!\n";
    while (my $entry = <$listing>) {
        chomp $entry;
        $entry =~ m{\A\Q$directory\E(?:/|\z)} && $entry !~ m{(?:\A|/)\.\.(?:/|\z)}
          or die "Unexpected archive entry in $archive: $entry\n";
    }
    close $listing or die "Could not list $archive successfully\n";

    my $staging = tempdir('.unpack-XXXXXX', DIR => '.', CLEANUP => 1);
    run_command('tar', '-xzf', $archive, '-C', $staging,
        '--no-same-owner', '--no-same-permissions');
    -d "$staging/$directory" && !-l "$staging/$directory"
      or die "$archive does not contain a $directory directory\n";
    rename "$staging/$directory", $directory
      or die "Could not install unpacked $directory: $!\n";
}

sub filtered_tree {
    my ($source, $destination, $nodocs) = @_;
    my %exclude = map { $_ => 1 } qw(.git .gitignore .gitattributes .gitmodules
        .gitconfig .git-blame-ignore-revs .github .gitlab .gitlab-ci.yml
        .circleci .travis.yml .editorconfig .bzr .bzrignore .hg .hgignore
        .hgtags CVS .cvsignore);
    $exclude{docs} = 1 if $nodocs;
    make_path($destination);

    find({no_chdir => 1, wanted => sub {
        my $path = $File::Find::name;
        return if $path eq $source;
        my $relative = substr($path, length($source) + 1);
        my ($basename) = $relative =~ m{([^/]+)\z};
        if ($exclude{$basename}) {
            $File::Find::prune = 1 if -d $path && !-l $path;
            return;
        }
        my $output = "$destination/$relative";
        if (-l $path) {
            my $link = readlink $path;
            defined $link or die "Could not read link $path: $!\n";
            symlink $link, $output or die "Could not create link $output: $!\n";
        }
        elsif (-d $path) {
            make_path($output);
        }
        elsif (-f $path) {
            if (!link $path, $output) {
                copy($path, $output) or die "Could not copy $path to $output: $!\n";
                my $mode = (stat $path)[2];
                defined $mode or die "Could not stat $path: $!\n";
                chmod($mode & 07777, $output) or die "Could not set permissions on $output: $!\n";
            }
        }
        else {
            die "Unsupported file type in release: $path\n";
        }
    }}, $source);
}

sub check_git_diff {
    my ($status) = @_;
    $status == -1 and die "Could not execute git diff: $!\n";
    $status & 127 and die "git diff terminated by signal " . ($status & 127) . "\n";
    ($status >> 8) <= 1 or die "git diff exited with status " . ($status >> 8) . "\n";
}

sub binary_changes {
    my (@command) = @_;
    open my $stats, '-|', @command, '--numstat', '-z', '--', 'old', 'new'
      or die "Could not execute git diff: $!\n";
    local $/ = "\0";
    my @changes;
    while (defined(my $record = <$stats>)) {
        chomp $record;
        my ($added, $removed, $path) = $record =~ /\A(-|\d+)\t(-|\d+)\t(.*)\z/s
          or die "Unexpected git diff numstat record\n";
        my ($old_path, $new_path);
        if ($path eq '') {
            $old_path = <$stats>;
            $new_path = <$stats>;
            defined $old_path && defined $new_path or die "Incomplete git diff numstat record\n";
            chomp($old_path, $new_path);
        }
        elsif ($path =~ m{\Aold/}) {
            $old_path = $path;
            $new_path = $path;
            $new_path =~ s{\Aold/}{new/};
        }
        elsif ($path =~ m{\Anew/}) {
            $new_path = $path;
            $old_path = $path;
            $old_path =~ s{\Anew/}{old/};
        }
        else {
            die "Unexpected path in git diff numstat: $path\n";
        }
        next unless $added eq '-' && $removed eq '-';

        my $action = $old_path eq '/dev/null' ? 'added'
                   : $new_path eq '/dev/null' ? 'deleted' : 'modified';
        my $relative = $action eq 'deleted' ? $old_path : $new_path;
        $relative =~ s{\A(?:old|new)/}{} or die "Unexpected binary path: $relative\n";
        push @changes, [$action, $relative];
    }
    close $stats;
    check_git_diff($?);
    return @changes;
}

sub make_diff {
    my ($prior, $target, $nodocs) = @_;
    my $output_dir = getcwd();
    my $old = "bugzilla-$prior";
    my $new = "bugzilla-$target";
    my $name = "$old-to-$target" . ($nodocs ? '-nodocs' : '') . '.diff.gz';
    -e $name || -l $name and die "$name already exists\n";

    my $staging = tempdir('bugzilla-diff-XXXXXX', TMPDIR => 1, CLEANUP => 1);
    filtered_tree("$output_dir/$old", "$staging/old", $nodocs);
    filtered_tree("$output_dir/$new", "$staging/new", $nodocs);

    my ($fh, $temporary) = tempfile('.diff-XXXXXX', DIR => $output_dir, UNLINK => 1);
    close $fh or die "Could not close $temporary: $!\n";
    my $gzip = IO::Compress::Gzip->new($temporary)
      or die "Could not create compressed patch $name: $GzipError\n";

    local $ENV{GIT_CONFIG_NOSYSTEM} = 1;
    local $ENV{GIT_CONFIG_GLOBAL} = '/dev/null';
    local $ENV{GIT_ATTR_NOSYSTEM} = 1;
    my @git = ('git', '-C', $staging, 'diff', '--no-index', '--no-renames', '--no-ext-diff',
        '--no-textconv', '--no-color');
    my @binaries = binary_changes(@git);

    my $header = "# Bugzilla $prior to $target" . ($nodocs ? ' (without docs)' : '') . "\n"
        . "# From the root of the $prior installation, apply the entire patch with:\n"
        . "#   gzip -dc /path/to/$name | git apply --no-index --whitespace=nowarn -p2\n"
        . "# Without Git, apply text changes with:\n"
        . "#   gzip -dc /path/to/$name | patch -p2\n"
        . "# Then copy added and modified binaries from the $target tarball and\n"
        . "# remove deleted binaries. Paths below are relative to the installation root.\n"
        . "# Traditional patch may also miss permission or symbolic-link changes;\n"
        . "# compare those with the target tarball.\n"
        . "# Binary changes (paths use JSON string escaping):\n";
    my $json = JSON::PP->new->ascii->allow_nonref;
    $header .= @binaries
      ? join('', map { "#   $_->[0] " . $json->encode($_->[1]) . "\n" } @binaries)
      : "#   none\n";
    $header .= "\n";
    $gzip->write($header) or die "Could not write patch header: $GzipError\n";

    print "Generating $name\n";
    open my $diff, '-|', @git, '--binary', '--', 'old', 'new'
      or die "Could not execute git diff: $!\n";
    while (1) {
        my $bytes = read $diff, my $buffer, 65536;
        defined $bytes or die "Could not read git diff output: $!\n";
        last if $bytes == 0;
        $gzip->write($buffer) or die "Could not compress $name: $GzipError\n";
    }
    close $diff;
    check_git_diff($?);
    $gzip->close or die "Could not finish $name: $GzipError\n";
    rename $temporary, $name or die "Could not save $name: $!\n";
}

@ARGV == 1 or die "Usage: $0 <target-version>\n";
my $target = $ARGV[0];
my ($source, @prior) = prior_releases($target);

my $output_dir = "$RealBin/output";
-d $output_dir or die "Output directory not found: $output_dir\n";
chdir $output_dir or die "Could not enter $output_dir: $!\n";

unpack_release($target, $source, 0);
for my $prior (@prior) {
    for my $suffix ('', '-nodocs') {
        my $patch = "bugzilla-$prior-to-$target$suffix.diff.gz";
        -e $patch || -l $patch and die "$patch already exists\n";
    }
}
for my $prior (@prior) {
    unpack_release($prior, $source, 1);
}
for my $prior (@prior) {
    make_diff($prior, $target, 0);
    make_diff($prior, $target, 1);
}
print @prior ? "Created patches for $target in $output_dir\n"
             : "No prior releases on this branch for $target\n";
