#!/usr/bin/perl
# Add an AVB hash footer to a boot partition image.
#
# The S10e bootloader understands AVB, and an image without a footer is
# not an image it has seen before. The stock boot image carries one, so
# ours does too: the same layout, the same partition name, the same
# salt and the same properties, only the hash differs because the
# content does.
#
# This is avbtool's "add_hash_footer" with an unsigned (algorithm NONE)
# vbmeta, which is what an unlocked bootloader expects, written out by
# hand so that the tree does not need a Python toolchain on the host
# that flashes the phone. The output is byte-identical to
#
#     avbtool add_hash_footer --image IMG --partition_size N \
#         --partition_name boot --algorithm NONE --salt HEX \
#         --prop k:v --prop k:v
#
# for the same inputs; that equivalence is checked by
# scripts/verify-avb.pl.
#
# usage: package-avb.pl --image <in> --out <out> --partition-size <bytes>
#                       [--partition-name boot] [--salt <hex>]
#                       [--prop key:value] [--prop key:value]...
#
# Without --salt and --prop, the values come from
# device-data/avb-params.txt, which carries what the stock image uses.

use strict;
use warnings;
use Digest::SHA qw(sha256);

my $BLOCK = 4096;          # avbtool's block size for regular files
my $FOOTER_SIZE = 64;      # AvbFooter::SIZE
my $HEADER_SIZE = 256;     # AvbVBMetaHeader

my ($image, $out, $partition_size, $partition_name, $salt_hex);
my @props;
my @argv = @ARGV;
while (@argv) {
	my $arg = shift @argv;
	if ($arg eq '--image') { $image = shift @argv; }
	elsif ($arg eq '--out') { $out = shift @argv; }
	elsif ($arg eq '--partition-size') { $partition_size = shift @argv; }
	elsif ($arg eq '--partition-name') { $partition_name = shift @argv; }
	elsif ($arg eq '--salt') { $salt_hex = shift @argv; }
	elsif ($arg eq '--prop') { push @props, split(/:/, shift @argv, 2); }
	elsif ($arg eq '--help' || $arg eq '-h') {
		print "usage: $0 --image <in> --out <out> --partition-size <bytes> [--partition-name boot] [--salt <hex>] [--prop k:v]\n";
		exit 0;
	} else {
		die "unknown argument: $arg\n";
	}
}

die "usage: $0 --image <in> --out <out> --partition-size <bytes>\n"
	unless defined $image && defined $out && defined $partition_size;

# The phone's own parameters, unless the caller says otherwise. The file
# sits in the repository root, one directory above this script.
my $script_dir = $0;
$script_dir =~ s{[^/\\]+$}{};
$script_dir =~ s{[/\\]+$}{};
my $repo_root = $script_dir;
$repo_root =~ s{[^/\\]+$}{};
$repo_root = '.' if $repo_root eq '';
my $params_file = "$repo_root/device-data/avb-params.txt";
if (-r $params_file) {
	open(my $pf, '<', $params_file) or die "cannot read $params_file: $!\n";
	while (my $line = <$pf>) {
		chomp $line;
		$line =~ s/#.*$//;
		$line =~ s/^\s+|\s+$//g;
		next unless length $line;
		my ($key, $value) = split(/\s*=\s*/, $line, 2);
		next unless defined $value;
		if ($key eq 'partition_name') { $partition_name = $value unless defined $partition_name; }
		elsif ($key eq 'salt') { $salt_hex = $value unless defined $salt_hex; }
		elsif ($key eq 'prop') { push @props, split(/:/, $value, 2); }
	}
	close($pf);
}
$partition_name = 'boot' unless defined $partition_name;

open(my $in, '<:raw', $image) or die "cannot read $image: $!\n";
my $body = do { local $/; <$in> };
close($in);
my $original_size = length $body;

my $salt = defined $salt_hex ? pack('H*', $salt_hex) : ("\0" x 32);
die "salt must be 32 bytes\n" unless length($salt) == 32;

my $digest = sha256($salt . $body);

# --- descriptors (the auxiliary block) -------------------------------------

# Hash descriptor: AvbHashDescriptor, tag 2.
my $hash_desc = pack('Q>Q>Q>a32NNNN',
	2,				# tag
	0,				# num_bytes_following, patched below
	$original_size,			# image size
	'sha256',			# hash algorithm
	length($partition_name),	# partition name length
	length($salt),			# salt length
	length($digest),		# digest length
	0);				# flags
$hash_desc .= "\0" x 60;		# reserved
$hash_desc .= $partition_name . $salt . $digest;
$hash_desc = fix_descriptor($hash_desc);

# Property descriptor: AvbPropertyDescriptor, tag 0.
my @prop_descs;
for my $i (0 .. $#props / 2) {
	my ($key, $value) = ($props[$i * 2], $props[$i * 2 + 1]);
	my $desc = pack('Q>Q>Q>Q>', 0, 0, length($key), length($value));
	$desc .= $key . "\0" . $value . "\0";
	$desc = fix_descriptor($desc);
	push @prop_descs, $desc;
}

my $descriptors = join('', $hash_desc, @prop_descs);
# The auxiliary block is padded to a multiple of 64 bytes and the padding
# counts towards its size; the descriptor size stays the real one.
my $desc_len = length($descriptors);
my $aux_size = ($desc_len + 63) & ~63;
my $aux = $descriptors . ("\0" x ($aux_size - $desc_len));

# --- vbmeta ---------------------------------------------------------------

my $release = 'avbtool 1.3.0';
# AvbVBMetaHeader: magic, two version words, the two block sizes, the
# algorithm, six offset/size pairs, the descriptor pair, the rollback
# index, flags, the rollback index location and the release string.
my $header = pack('a4NNQ>Q>' . 'N' . ('Q>' x 11) . 'NN' . 'a48',
	'AVB0',
	1, 0,			# required libavb version
	0,			# authentication data block size
	length($aux),		# auxiliary data block size
	0,			# algorithm type: NONE
	0, 0,			# hash offset and size
	0, 0,			# signature offset and size
	length($descriptors), 0,	# public key offset and size
	length($descriptors), 0,	# public key metadata offset and size
	0, length($descriptors),	# descriptors offset and size
	0,			# rollback index
	0,			# flags
	0,			# rollback index location
	$release);
$header .= "\0" x 80;
die "vbmeta header is " . length($header) . " bytes\n" unless length($header) == $HEADER_SIZE;

my $vbmeta = $header . $aux;

# --- write the image --------------------------------------------------------

my $padded = $body;
$padded .= "\0" x (($BLOCK - length($padded) % $BLOCK) % $BLOCK);

my $vbmeta_offset = length($padded);
my $vbmeta_padded = $vbmeta;
$vbmeta_padded .= "\0" x (($BLOCK - length($vbmeta_padded) % $BLOCK) % $BLOCK);
my $vbmeta_end = $vbmeta_offset + length($vbmeta_padded);

my $dont_care = $partition_size - $vbmeta_end - $BLOCK;
die "image does not fit the partition\n" if $dont_care < 0;
die "image does not fill the partition\n" if $dont_care % $BLOCK;

my $footer = pack('a4NNQ>Q>Q>x28',
	'AVBf',
	1, 0,			# version
	$original_size,		# original image size
	$vbmeta_offset,		# vbmeta offset
	length($vbmeta));	# vbmeta size

open(my $o, '>:raw', $out) or die "cannot write $out: $!\n";
print $o $padded;
print $o $vbmeta_padded;
print $o "\0" x $dont_care;
print $o ("\0" x ($BLOCK - $FOOTER_SIZE)), $footer;
close($o) or die "cannot write $out: $!\n";

printf "AVB_FOOTER_ADDED: %s\n", $out;
printf "  original size : %d bytes\n", $original_size;
printf "  digest        : %s\n", unpack('H*', $digest);
printf "  vbmeta        : offset %d size %d\n", $vbmeta_offset, length($vbmeta);
printf "  partition size: %d bytes\n", $partition_size;

sub fix_descriptor {
	my ($desc) = @_;
	# The header carries the number of bytes that follow it, rounded up
	# to a multiple of eight, and the descriptor is padded to that size.
	my $following = length($desc) - 16;
	my $rounded = ($following + 7) & ~7;
	substr($desc, 8, 8) = pack('Q>', $rounded);
	$desc .= "\0" x ($rounded - $following);
	return $desc;
}
