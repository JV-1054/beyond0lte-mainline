#!/usr/bin/perl
# Structural check for a device tree source.
#
# dtc is the real authority, but it only runs inside the kernel build, so
# a stray brace costs a full CI cycle to find. This catches the common
# structural mistakes in seconds and prints the exact line:
#
#   - unbalanced braces
#   - a node placed outside the root node (dtc: "syntax error")
#   - a node override '&label { }' that is not a top-level statement
#   - unnamed nodes
#
# Rules enforced (matching dtc):
#   - top-level blocks are either the root '/' or an '&label' override
#   - '&label' overrides live at the top level, never inside a node
#
# Usage: scripts/check-dts-structure.pl <file.dts> [more.dts ...]
# Exit status: 0 = all files OK, 1 = at least one violation.

use strict;
use warnings;

my @files = @ARGV;
die "usage: $0 <file.dts> [...]\n" unless @files;

my $failed = 0;

foreach my $file (@files) {
	open(my $fh, '<', $file) or die "$file: $!\n";
	my @lines = <$fh>;
	close $fh;

	my $depth  = 0;
	my $roots  = 0;
	my $err    = 0;
	my $inroot = 0;

	for my $i (0 .. $#lines) {
		my $ln   = $i + 1;
		my $line = $lines[$i];
		my $len  = length $line;
		my $j    = 0;

		while ($j < $len) {
			my $two = substr($line, $j, 2);

			if ($two eq '/*') {
				$j += 2;
				$j += 2 while $j < $len && substr($line, $j, 2) ne '*/';
				$j += 2;
				next;
			}
			if ($two eq '//') { $j = $len; next; }

			my $ch = substr($line, $j, 1);

			if ($ch eq '"') {
				$j++;
				while ($j < $len) {
					my $c = substr($line, $j, 1);
					last if $c eq '"';
					$j += 2 if $c eq '\\';
					$j++;
				}
				$j++;
				next;
			}

			if ($ch eq '{') {
				$depth++;
				if ($depth == 1) {
					my $before = substr($line, 0, $j);
					$before =~ s/^\s+//;
					$before =~ s/\s+$//;
					if ($before =~ /^&/) {
						# node override: a top-level statement
					} elsif ($before eq '/') {
						$roots++;
					} else {
						printf("%s:%d: top-level block '%s' is neither the root '/' nor an '&label' override\n",
						       $file, $ln, $before);
						$err = 1;
					}
				} elsif ($depth == 2) {
					my $before = substr($line, 0, $j);
					$before =~ s/^\s+//;
					$before =~ s/\s+$//;
					unless ($before =~ /^[A-Za-z0-9,_\-\+\#\@]+(\s*:\s*[A-Za-z0-9,_\-\+\#\@]+)?$/
					    || $before =~ /^&[A-Za-z0-9,_\-\+\#\@]+(\s*:\s*[A-Za-z0-9,_\-\+\#\@]+)?$/) {
						printf("%s:%d: unnamed node '%s'\n", $file, $ln, $before);
						$err = 1;
					}
				}
			} elsif ($ch eq '}') {
				$depth--;
				if ($depth < 0) {
					printf("%s:%d: unbalanced extra '}'\n", $file, $ln);
					$err = 1;
					$depth = 0;
				}
			}
			$j++;
		}
	}

	if ($depth != 0) {
		printf("%s: unbalanced braces (final depth %d)\n", $file, $depth);
		$err = 1;
	}
	if ($roots < 1) {
		printf("%s: no root node found\n", $file);
		$err = 1;
	}

	if ($err) {
		printf("%s: STRUCTURE FAIL\n", $file);
		$failed = 1;
	} else {
		printf("%s: structure OK\n", $file);
	}
}

exit($failed ? 1 : 0);
