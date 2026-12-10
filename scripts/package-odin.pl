#!/usr/bin/perl
# Package partition images the way Odin v3.14.4 accepts them.
#
# Odin reports "md5 error! Binary is invalid" for archives that are legal
# tar files but carry GNU tar's 10240 byte block padding, and for archives
# with a trailing md5. Both are Odin bugs, not checksum bugs. The layout
# it accepts is exactly:
#
#     for each member: 512-byte ustar header + data padded up to 512
#     1024 bytes of zero (two zero blocks, end of archive)
#     optionally 32 bytes of lowercase hex md5 over everything above
#
# Nothing after that, and no slack before it. tar(1) and tarfile emit
# 10240-byte padding, which is what this script exists to avoid.
#
# usage: package-odin.pl --out <file.tar> [--with-md5] <member> [member ...]

use strict;
use warnings;
use Digest::MD5 qw(md5_hex);

my $out;
my $with_md5 = 0;
my @members;

while (@ARGV) {
	my $arg = shift @ARGV;
	if ($arg eq '--out') {
		$out = shift @ARGV;
	} elsif ($arg eq '--with-md5') {
		$with_md5 = 1;
	} elsif ($arg eq '--help' || $arg eq '-h') {
		print "usage: $0 --out <file.tar> [--with-md5] <member> [member ...]\n";
		exit 0;
	} else {
		push @members, $arg;
	}
}

die "usage: $0 --out <file.tar> [--with-md5] <member> [member ...]\n"
	unless defined $out && @members;

for my $m (@members) {
	die "missing member: $m\n" unless -f $m;
}

my $BLOCK = 512;

sub pad512 {
	my ($n) = @_;
	return int(($n + $BLOCK - 1) / $BLOCK) * $BLOCK;
}

# POSIX ustar header, the way Samsung's own archives carry them.
sub tar_header {
	my ($name, $size) = @_;
	my $h = "\0" x $BLOCK;

	my $put = sub {
		my ($off, $data) = @_;
		substr($h, $off, length($data)) = $data;
	};

	$put->(0,    substr($name, 0, 100));
	$put->(100, sprintf("%07o\0", 0644));
	$put->(108, "0000000\0");
	$put->(116, "0000000\0");
	$put->(124, sprintf("%011o\0", $size));
	$put->(136, sprintf("%011o\0", 0));
	$put->(148, "        ");		# checksum placeholder
	$put->(156, "0");			# regular file
	$put->(257, "ustar\00000");
	$put->(265, "root");
	$put->(297, "root");

	my $chksum = 0;
	$chksum += $_ for unpack("C*", $h);
	$put->(148, sprintf("%06o\0 ", $chksum));

	return $h;
}

my $md5 = Digest::MD5->new;

open(my $fh, '>', $out) or die "cannot write $out: $!\n";
binmode($fh);

for my $m (@members) {
	my ($base) = $m =~ m{([^/]+)$};
	my $size = -s $m;
	my $hdr = tar_header($base, $size);
	print $fh $hdr;
	$md5->add($hdr);
	printf "  %-24s %10d bytes\n", $base, $size;

	open(my $src, '<', $m) or die "cannot read $m: $!\n";
	binmode($src);
	my $left = $size;
	while ($left > 0) {
		my $chunk;
		my $got = read($src, $chunk, $left > (1 << 20) ? (1 << 20) : $left);
		die "short read on $m\n" unless defined $got && $got > 0;
		print $fh $chunk;
		$md5->add($chunk);
		$left -= $got;
	}
	close($src);

	my $slack = pad512($size) - $size;
	if ($slack) {
		my $z = "\0" x $slack;
		print $fh $z;
		$md5->add($z);
	}
}

my $term = "\0" x (2 * $BLOCK);
print $fh $term;
$md5->add($term);

my $digest = $md5->hexdigest;
print $fh $digest if $with_md5;
close($fh);

# Verify what we wrote, the same way Odin will read it.
my $final = -s $out;
my $expected = 0;
$expected += $BLOCK + pad512(-s $_) for @members;
$expected += 2 * $BLOCK;
$expected += 32 if $with_md5;
die "size mismatch: expected $expected, got $final\n" unless $final == $expected;

open(my $in, '<', $out) or die "cannot read back $out: $!\n";
binmode($in);
my $body_len = $final - ($with_md5 ? 32 : 0);
my $body = '';
read($in, $body, $body_len);
my $trailer = '';
read($in, $trailer, $final - $body_len);
close($in);

die "body changed while writing\n" unless md5_hex($body) eq $digest;
die "md5 trailer does not match body\n"
	if $with_md5 && $trailer ne $digest;
die "body does not end with a 1024-byte zero terminator\n"
	unless substr($body, -1024) eq ("\0" x 1024);
die "more than 1024 bytes of terminator padding; Odin rejects this\n"
	if length($body) >= 2048 && substr($body, -2048, 1024) eq ("\0" x 1024);

printf "wrote %s: %d bytes, %d member%s, md5 %s%s\n",
	$out, $final, scalar(@members), (@members == 1 ? '' : 's'),
	$digest, ($with_md5 ? ' (appended)' : ' (not appended)');
printf "verified: terminator is exactly 1024 bytes%s\n",
	($with_md5 ? ', md5 matches' : '');
exit 0;
