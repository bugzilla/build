# Bugzilla Release Tools

## Purpose

This set of tools is intended to generate the release artifacts for a Bugzilla release.

## Generated artifacts

For each release:

* A tar.gz file containing the to-be-released version of Bugzilla.
  * This tarball should be generated from the security repo for the given branch, which should have the final release notes and version bumps already committed. After the release actually happens, the security repo will be pushed out to the public one (not by these tools, not yet, anyway).
  * This tarball should exclude any source control droppings such as .git or .bzr, and repository tooling such as .github
* Stable release versions should produce individual gzipped diff files containing the diff from each prior version on the same branch, with and without documentation included in the diff. The diff files should also exclude source control and repository management droppings. Development branches don't need these diffs.

## Release map:

Branch version | Git Branch | Tarball source
---|---|---
5.0.4.x | security-5.0.4 | https://ftp.mozilla.org/pub/webtools/bugzilla/5.0-branch/
5.2.x   | security-5.2   | https://ftp.mozilla.org/pub/webtools/bugzilla/5.2-branch/
5.3.x   | security-5.3   | https://ftp.mozilla.org/pub/webtools/bugzilla/developer-preview/
5.9.x   | security-6.0   | https://ftp.mozilla.org/pub/webtools/bugzilla/developer-preview/

### Special handling:

The 5.0.4.x branch starts at 5.0, then goes to 5.0.4.1 after 5.0.4 and stays as 5.0.4.x after that.
The 5.2.x branch starts at 5.0.5, then 5.0.6 then 5.2, then 5.2.x after that.

## Building a tarball

Run `perl build.pl security-<branch>` from this directory, using the security
branch from the release map above. Add `--docs` to build HTML and text
documentation before packaging; PDF documentation is not built.
When `--docs` is specified, `cpanm` must be available.

The script clones the tip of that branch and reads the release number from
`Bugzilla/Constants.pm`. It supports both the `BUGZILLA_VERSION` constant used
by the stable branches and the fallback version assignment used by
`security-6.0`. The repo must be in its final form, with the version bump
already completed.

A version with a development `+` suffix is rejected unless you
pass `--devel <version>` to override it, which will replace the version number
with the one you supply. This should only be used for testing, make sure you
don't upload a tarball created this way. It would probably be smart to delete
it immediately after you're done testing.

For the docs build, Perl modules are installed with cpanm into
`.perl-libs/bugzilla-<version>`, which is ignored by Git and kept separate for
each version. The script uses the Perl package entries in the branch's
Read the Docs configuration, supplemented by the modules imported by
`docs/makedocs.pl`; it does not install Debian packages. Passing `--docs`
attempts the build even if the branch's Read the Docs configuration disables
its own docs job, except on `security-5.3`, where documentation is skipped.

The RTD Python version and requirements file are used to create a matching
virtual environment in `.python-venvs/bugzilla-<version>`, also ignored by
Git. The requirements are installed there, and the environment is placed first
on `PATH` while building docs so the matching Sphinx tools are used. The
specified Python interpreter must be installed locally.

The output is written to the Git-ignored `output/bugzilla-<version>.tar.gz`.
The archive excludes source control metadata and `.github` repository tooling.

## Building the patch files

Run `perl makediffs.pl <target-version>` after building the target tarball.
The script uses the branch progression above to produce gzipped patches, with
and without documentation, from each earlier release to the target in `output/`.
Development releases are not supported.

Existing unpacked release directories and tarballs in `output/` are reused.
Missing earlier tarballs are downloaded from the appropriate public tarball
source above and unpacked; the target must already be present. Existing patches
are not overwritten. Source-control metadata and configuration are excluded
from both patch variants.

The patches use Git's binary-capable format. From the root of the older
installation, use
`gzip -dc /path/to/patch.diff.gz | git apply --no-index --whitespace=nowarn -p2`
to apply the patch without changing whitespace; the installation does not need
to be a Git checkout.
Alternatively, the patch preamble explains how to use `patch -p2` for text
changes and lists binary files to copy from the target tarball or remove.
Traditional `patch` may also miss permission and symbolic-link changes, which
must be checked against the target tarball.
