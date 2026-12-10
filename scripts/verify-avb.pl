#!/usr/bin/perl
# Check the AVB footer of a boot partition image.
#
# The bootloader on this phone knows AVB, so the image has to carry a
# footer that is not merely present but correct: the hash in the vbmeta
# has to be the hash of the image, or an unlocked bootloader that
# decides to look will find a mismatch.
#
# usage: verify-avb.pl <image>

use strict;
use warnings;
use Digest::SHA qw(sha256);

my $image = shift @ARGV;
die "usage: $0 <image>\n" unless defined $image;

my $fail = 0;
sub check {
	my ($cond, $name, $detail) = @_;
	if ($cond) {
		printf "[PASS] %s%s\n", $name, defined $detail ? " - $detail" : "";
	} else {
		printf "[FAIL] %s%s\n", $name, defined $detail ? " - $detail" : "";
		$fail++;
	}
	return $cond;
}

open(my $fh, '<:raw', $image) or die "cannot read $image: $!\n";
my $data = do { local $/; <$fh> };
close($fh);

my $size = length $data;
check($size >= 4096, 'image is large enough to hold a footer', "$size bytes");

# --- the footer -------------------------------------------------------------

my $footer = substr($data, $size - 64, 64);
my ($magic, $major, $minor, $orig_size, $vbmeta_off, $vbmeta_size) =
	unpack('a4N N Q> Q> Q>', $footer);
check($magic eq 'AVBf', 'footer magic is AVBf', $magic);
check($major == 1 && $minor == 0, 'footer version is 1.0', "$major.$minor");
check($vbmeta_off > 0 && $vbmeta_off + $vbmeta_size <= $size - 64,
      'vbmeta lies inside the image', sprintf("offset %d size %d", $vbmeta_off, $vbmeta_size));
check($orig_size > 0 && $orig_size <= $size, 'original image size is sane', "$orig_size");

# --- the vbmeta -------------------------------------------------------------

my $vbmeta = substr($data, $vbmeta_off, $vbmeta_size);
my ($vmagic, $ver_major, $ver_minor, $auth_size, $aux_size, $alg_type);
my ($hash_off, $hash_size, $sig_off, $sig_size);
my ($pk_off, $pk_size, $pkm_off, $pkm_size, $desc_off, $desc_size);
my ($rollback_index, $flags, $rollback_loc, $release);
($vmagic, $ver_major, $ver_minor, $auth_size, $aux_size, $alg_type,
 $hash_off, $hash_size, $sig_off, $sig_size,
 $pk_off, $pk_size, $pkm_off, $pkm_size, $desc_off, $desc_size,
 $rollback_index, $flags, $rollback_loc, $release) =
	unpack('a4N N Q> Q> N Q> Q> Q> Q> Q> Q> Q> Q> Q> Q> Q> N N N a48', $vbmeta);

check($vmagic eq 'AVB0', 'vbmeta magic is AVB0', $vmagic);
check($alg_type == 0, 'vbmeta algorithm is NONE (unlocked bootloader)', $alg_type);
check($auth_size == 0, 'no authentication block', $auth_size);
check($ver_major == 1, 'required libavb version is 1.x', "$ver_major.$ver_minor");
check(length($data) >= 256 + $aux_size, 'auxiliary block fits');

my $aux = substr($vbmeta, 256, $aux_size);
check(length($aux) == $aux_size, 'auxiliary block readable', "$aux_size bytes");
check($desc_off == 0 && $desc_size > 0 && $desc_size <= $aux_size,
      'descriptors start at the beginning of the auxiliary block',
      sprintf("offset %d size %d", $desc_off, $desc_size));

# --- the hash descriptor ----------------------------------------------------

my $desc = substr($aux, $desc_off, $desc_size);
my ($tag, $nbf, $image_size, $algorithm, $name_len, $salt_len, $digest_len) =
	unpack('Q> Q> Q> a32 N N N', $desc);
check($tag == 2, 'first descriptor is a hash descriptor', $tag);
$algorithm =~ s/\0+$//;
check($algorithm eq 'sha256', 'hash algorithm is sha256', $algorithm);

# The descriptor body: image size, algorithm, four lengths, flags, 60
# reserved bytes, then the partition name, the salt and the digest.
my $off = 132;
my $partition_name = substr($desc, $off, $name_len);
$off += $name_len;
my $salt = substr($desc, $off, $salt_len);
$off += $salt_len;
my $digest = substr($desc, $off, $digest_len);

check($partition_name eq 'boot', 'partition name is boot', $partition_name);
check($digest_len == 32, 'digest length is 32 bytes', $digest_len);
check($image_size == $orig_size,
      'descriptor image size matches the footer original size',
      sprintf("%d vs %d", $image_size, $orig_size));

# The hash covers the salt followed by the image content.
my $computed = sha256($salt . substr($data, 0, $image_size));
check($computed eq $digest, 'digest matches the image content',
      unpack('H*', $computed));

# --- the properties ---------------------------------------------------------

my $props = 0;
my $rest = substr($desc, 132 + $name_len + $salt_len + $digest_len);
while (length($rest) >= 32 + 16) {
	my ($ptag, $pnbf, $key_size, $value_size) = unpack('Q> Q> Q> Q>', $rest);
	last if $ptag != 0;
	my $key = substr($rest, 32, $key_size);
	my $value = substr($rest, 32 + $key_size + 1, $value_size);
	printf "[INFO] prop: %s -> %s\n", $key, $value;
	$props++;
	last if $pnbf == 0;
	$rest = substr($rest, 16 + $pnbf);
}
check($props >= 1, 'vbmeta carries the stock properties', "$props properties");
check(unpack('H*', $salt) eq
      '4cccd5684d688c3da6d516e5391b532196ed96a2a80be735cd5d58242b786ae5',
      'salt is the stock salt', unpack('H*', $salt));

printf "\nRESULT: %s (%d FAIL)\n", $fail ? 'FAIL' : 'PASS', $fail;
exit($fail ? 1 : 0);
