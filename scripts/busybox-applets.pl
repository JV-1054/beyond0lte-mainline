#!/usr/bin/perl
# SPDX-License-Identifier: GPL-2.0-only
#
# Print a busybox binary's applet names, without executing it.
#
# build-test-initramfs.sh links every applet it needs to the busybox it
# puts on the image, and a name that busybox does not carry becomes a
# dangling symlink that only fails minutes into a boot on the handset.
# The obvious check is "busybox --list", and that is what the script
# does when it can. It usually cannot: the image is arm64 and the build
# machine is amd64, so executing the target binary fails with ENOEXEC,
# and under "set -e" that failure inside a command substitution takes
# the whole build down with it. That is a build that tells you nothing
# about the kernel.
#
# So read the names out of the file instead. "--list" prints the
# applet_names string literal, one run of NUL-separated names in the
# binary's read-only data, in alphabetical order. Locating that run by
# a name every build carries and widening to its NUL boundaries gives
# exactly the same list, as data.
#
#   perl scripts/busybox-applets.pl path/to/busybox > applets.txt
#
# Exits non-zero if no plausible table is found, so a caller that pipes
# this into a file cannot silently proceed with an empty list.
use strict;
use warnings;

my $f = shift or die "usage: $0 busybox-binary\n";
open my $fh, '<:raw', $f or die "$f: $!\n";
local $/;
my $d = <$fh>;
close $fh;

# switch_root is in every busybox this project ships, it appears in the
# applet table exactly once, and it is long enough not to collide with
# help text.
my $at = index($d, "switch_root\0");
die "no applet table found in $f\n" if $at < 0;

# Widen to the whole run of NUL-separated names containing that name.
my ($s, $e) = ($at, $at);
while ($s > 0) {
    my $c = ord(substr($d, $s - 1, 1));
    last unless $c > 32 || $c == 0;
    $s--;
}
while ($e < length($d)) {
    my $c = ord(substr($d, $e, 1));
    last unless $c > 32 || $c == 0;
    $e++;
}

my @n = grep { /^[a-zA-Z0-9_.\[\]-]+$/ } split /\0/, substr($d, $s, $e - $s);
die "implausible applet count (" . scalar(@n) . ") in $f\n"
  if @n < 50 || @n > 5000;

print join("\n", @n), "\n";
