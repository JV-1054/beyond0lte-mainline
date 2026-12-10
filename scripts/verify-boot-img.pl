#!/usr/bin/env perl
# Verify a mainline S10e boot.img the way S-Boot and uniLoader will consume it.
#
# Host-side simulator for the flash and early-boot path:
#   1. Parses the Android boot header v1 exactly as S-Boot and
#      scripts/package-boot-img.py define it, validates alignment, zero
#      padding, partition headroom, and recomputes the mkbootimg SHA-1 id.
#   2. Validates the uniLoader PIC relocation header (branch, TEXT_BASE,
#      self-copy length == kernel_size, beyond0lte board tag) and locates
#      the page-aligned embedded Image, DTB, and ramdisk blobs in order.
#   3. Validates the ARM64 Linux Image header ("ARM\x64" magic at +0x38,
#      text_offset, image_size, kernel banner).
#   4. Parses the embedded FDT per IEEE 1275 / Devicetree Spec (#address-cells
#      and #size-cells non-inheritance), validates every node's reg cell
#      count and empty ranges, checks enabled Exynos USI nodes for
#      samsung,mode, checks per-parent sibling reg disjointness, simulates
#      the full uniLoader memory map (TEXT_BASE, RAMDISK_ENTRY, PAYLOAD_ENTRY,
#      FRAMEBUFFER_BASE) against DT /memory and no-map /reserved-memory,
#      checks simple-framebuffer geometry, ramoops, dwmmc2, and bootargs
#      (including V11/V12 tmr_atboot=0/1 and diagnostic flags).
#   5. Decompresses and walks the initramfs CPIO, verifying exec readiness
#      (/init executable + #!/bin/sh + LF-only, /bin/sh symlink/exec,
#      /bin/busybox executable ELF64 AArch64 statically linked with no
#      PT_INTERP), BCM4775 firmware, modules, and /init markers.
#   6. Optionally byte-compares embedded blobs against build artifacts in
#      --artifacts DIR (and inspects kernel.config when present).
#
# Usage: verify-boot-img.pl <boot.img> [--artifacts <dir>]
#
# Exit status: 0 = every FAIL-level check passed (WARNs allowed),
#              1 = at least one FAIL, 2 = usage/IO error.
#
# Constants mirror scripts/package-boot-img.py and patches/0003
# (uniLoader beyond0lte config). Perl core modules only (Digest::SHA,
# IO::Uncompress::Gunzip), so it runs anywhere perl does.

use strict;
use warnings;
use Digest::SHA qw(sha1 sha256_hex);
use IO::Uncompress::Gunzip qw(gunzip $GunzipError);

my $fail_count = 0;
my $warn_count = 0;

sub pass  { my ($name, $detail) = @_; printf "[PASS] %s%s\n", $name, defined $detail ? " - $detail" : ""; }
sub fail  { my ($name, $detail) = @_; printf "[FAIL] %s%s\n", $name, defined $detail ? " - $detail" : ""; $fail_count++; }
sub warnf { my ($name, $detail) = @_; printf "[WARN] %s%s\n", $name, defined $detail ? " - $detail" : ""; $warn_count++; }
sub info  { my ($msg) = @_; printf "[INFO] %s\n", $msg; }
sub check { my ($cond, $name, $detail) = @_; $cond ? pass($name, $detail) : fail($name, $detail); return $cond; }

sub slurp {
    my ($path) = @_;
    open(my $fh, '<:raw', $path) or die "cannot read $path: $!";
    local $/;
    my $data = <$fh>;
    close $fh;
    return defined $data ? $data : "";
}

sub align_up { my ($n, $a) = @_; return int(($n + $a - 1) / $a) * $a; }
sub all_zero { my ($s) = @_; return defined($s) && $s !~ /[^\0]/s; }
sub hex32    { return sprintf("0x%08x", $_[0]); }
sub hex64    { return sprintf("0x%x", $_[0]); }
sub ranges_overlap {
    my ($a0, $a1, $b0, $b1) = @_;
    return $a0 < $b1 && $b0 < $a1;
}

# Constants from scripts/package-boot-img.py and patches/0003-uniloader-beyond0lte.patch
my $PAGE_SIZE        = 2048;
my $HEADER_V1_SIZE   = 1648;
my $BOOT_PART_LIMIT  = 57_671_680 - 2 * 1024 * 1024;
my $BOOT_PART_SIZE   = 57_671_680;
my $UL_TEXT_BASE     = 0x89000000;
my $UL_PAYLOAD_ENTRY = 0x90000000;
my $UL_RAMDISK_ENTRY = 0x84000000;
my $UL_FB_BASE       = 0xca000000;
my $UL_FB_WIDTH      = 1080;
my $UL_FB_HEIGHT     = 2280;
my $UL_FB_BPP        = 4;
my $UL_FB_STRIDE     = $UL_FB_WIDTH * $UL_FB_BPP;
my $UL_FB_SIZE       = $UL_FB_STRIDE * $UL_FB_HEIGHT;

# ---------------------------------------------------------------- args
my $img_path;
my $artifacts_dir;
while (@ARGV) {
    my $a = shift @ARGV;
    if ($a eq '--artifacts') {
        $artifacts_dir = shift @ARGV;
        die "usage: --artifacts needs a directory\n" unless defined $artifacts_dir;
    } elsif ($a =~ /^-/) {
        die "usage: verify-boot-img.pl <boot.img> [--artifacts <dir>]\n";
    } else {
        $img_path = $a;
    }
}
die "usage: verify-boot-img.pl <boot.img> [--artifacts <dir>]\n" unless defined $img_path;

my $img = eval { slurp($img_path) };
if ($@) { print "[FAIL] read boot.img - $@"; exit 2; }
my $file_size = length $img;
info("file $img_path ($file_size bytes)");

# ------------------------------------------------------ Android header v1
# Layout mirror of package-boot-img.py build_header() (1648 bytes total).
my %H;
my $have_header = check($file_size >= $HEADER_V1_SIZE,
                        'file large enough for Android header v1',
                        "$file_size >= $HEADER_V1_SIZE");
if ($have_header) {
    ($H{magic}, $H{kernel_size}, $H{kernel_addr}, $H{ramdisk_size},
     $H{ramdisk_addr}, $H{second_size}, $H{second_addr}, $H{tags_addr},
     $H{page_size}, $H{header_version}, $H{os_version})
        = unpack("a8 V10", substr($img, 0, 48));
    $H{name}    = substr($img, 48, 16);
    $H{cmdline} = substr($img, 64, 512);
    $H{id}      = substr($img, 576, 32);
    $H{extra}   = substr($img, 608, 1024);
    ($H{recovery_dtbo_size}, $H{recovery_dtbo_offset}, $H{header_size})
        = unpack("V Q< V", substr($img, 1632, 16));
}

my $magic = $H{magic} // '';
check($magic eq 'ANDROID!', 'header magic', length($magic) ? $magic : '(file too small)');
check(($H{page_size} // 0) == $PAGE_SIZE, "page_size == $PAGE_SIZE", $H{page_size} // 0);
check(($H{header_size} // 0) == $HEADER_V1_SIZE, "header_size == $HEADER_V1_SIZE", $H{header_size} // 0);
check(($H{header_version} // 0) == 1, 'header_version == 1', $H{header_version} // 0);
check(($H{os_version} // 0) == 0x200001ab, 'os_version == 0x200001ab', hex32($H{os_version} // 0));
check(($H{kernel_addr} // 0) == 0x10008000, 'kernel_addr == 0x10008000', hex32($H{kernel_addr} // 0));
check(($H{ramdisk_addr} // 0) == 0x11000000, 'ramdisk_addr == 0x11000000', hex32($H{ramdisk_addr} // 0));
check(($H{tags_addr} // 0) == 0x10000100, 'tags_addr == 0x10000100', hex32($H{tags_addr} // 0));
check(($H{second_size} // 0) == 0 && ($H{second_addr} // 0) == 0, 'second stage empty');
check(($H{recovery_dtbo_size} // 1) == 0 && ($H{recovery_dtbo_offset} // 1) == 0,
      'recovery_dtbo empty (v1 trailer)');
check(all_zero($H{name} // "\1"), 'board name empty');
my $cmdline = $H{cmdline} // "";
$cmdline =~ s/\0.*\z//s;
# The bootloader hands the boot image's command line to the kernel and
# overwrites the device tree's chosen/bootargs with it. Anything the
# bring-up needs has to be in here, or it is not there at all.
for my $want ('androidboot.super_partition=system',
              'androidboot.boot_devices=13d60000.ufs',
              'console=tty0',
              'loglevel=7',
              'printk.devkmsg=on',
              'pause_on_oops=1',
              's3c2410_wdt.tmr_atboot=0') {
    check(index($cmdline, $want) >= 0, "header cmdline carries $want", "\"$cmdline\"");
}
check(length($cmdline) <= 511, 'header cmdline fits the 512-byte field', length($cmdline));
check(all_zero($H{extra} // "\1"), 'header extra field zero-filled');

my $ksize       = $H{kernel_size}  // 0;
my $rsize       = $H{ramdisk_size} // 0;
my $kr_off      = align_up($HEADER_V1_SIZE, $PAGE_SIZE);
my $rd_off      = $kr_off + align_up($ksize, $PAGE_SIZE);
my $expect_size = $rd_off + align_up($rsize, $PAGE_SIZE);
# The image is the header, the kernel and the ramdisk. With an AVB
# footer on top the file is padded out to the whole partition, because
# the footer has to sit in the last 64 bytes of it.
my $has_avb_footer = ($file_size >= 64 && substr($img, $file_size - 64, 4) eq 'AVBf');
check($have_header && ($file_size == $expect_size ||
                       ($has_avb_footer && $file_size == $BOOT_PART_SIZE)),
      'file size is the content, or the content padded to the partition for AVB',
      "actual $file_size content $expect_size avb_footer " . ($has_avb_footer ? 1 : 0));
check($expect_size <= $BOOT_PART_LIMIT,
      'within boot partition limit (2 MiB margin)',
      "$expect_size <= $BOOT_PART_LIMIT");

my ($kernel_slot, $ramdisk_slot);
if ($have_header && $file_size >= $kr_off) {
    check(all_zero(substr($img, $HEADER_V1_SIZE, $kr_off - $HEADER_V1_SIZE)),
          'header padding zero-filled');
} else {
    fail('header padding zero-filled', 'file truncated before page 1');
}

my $slots_in_bounds = $have_header && $ksize > 0 && $rsize > 0
    && $rd_off <= $file_size && $expect_size <= $file_size;
if ($slots_in_bounds) {
    $kernel_slot  = substr($img, $kr_off, $ksize);
    $ramdisk_slot = substr($img, $rd_off, $rsize);
    check(all_zero(substr($img, $kr_off + $ksize, $rd_off - $kr_off - $ksize)),
          'kernel padding zero-filled');
    check(all_zero(substr($img, $rd_off + $rsize, $expect_size - $rd_off - $rsize)),
          'ramdisk padding zero-filled');
    my $digest = sha1($kernel_slot . pack("V", length $kernel_slot)
                    . $ramdisk_slot . pack("V", length $ramdisk_slot)
                    . pack("V", 0) . pack("V", 0));
    check(substr($H{id}, 0, 20) eq $digest, 'mkbootimg id matches kernel+ramdisk SHA1');
    check(all_zero(substr($H{id}, 20, 12)), 'id field tail zero-filled');
} else {
    fail('kernel and ramdisk slots within file bounds',
         "ksize=$ksize rsize=$rsize file=$file_size");
}

# ------------------------------------------------------- payload blob hunt
# Layout (uniLoader linker order): uniLoader PIC entry + code, then
# 4 KiB-aligned Image, DTB, ramdisk blobs in that order, then .rodata/.data.
sub find_fdt {
    my ($buf, $from) = @_;
    my $len = length $buf;
    my $off = $from // 0;
    while (1) {
        my $pos = index($buf, "\xd0\x0d\xfe\xed", $off);
        return -1 if $pos < 0;
        if ($pos % 4096 == 0 && $pos + 40 <= $len) {
            my ($magic_w, $tot, $off_s, $off_str, $off_rsv, $ver, $lcomp, $bcpu, $sz_str, $sz_s)
                = unpack("N10", substr($buf, $pos, 40));
            if ($magic_w == 0xd00dfeed
                && $tot >= 40 && $pos + $tot <= $len
                && $ver >= 16 && $lcomp <= $ver
                && $off_s >= 40 && $off_s + $sz_s <= $tot
                && $off_str >= 40 && $off_str + $sz_str <= $tot) {
                return $pos;
            }
        }
        $off = $pos + 1;
    }
}

sub find_gzip {
    my ($buf, $from) = @_;
    my $len = length $buf;
    my $off = $from // 0;
    while (1) {
        my $pos = index($buf, "\x1f\x8b\x08", $off);
        return -1 if $pos < 0;
        if ($pos % 4096 == 0 && $pos + 18 <= $len) {
            my $tail = substr($buf, $pos);
            my $out = "";
            if (gunzip(\$tail => \$out) && length($out) >= 110 && substr($out, 0, 6) eq "070701") {
                return $pos;
            }
        }
        $off = $pos + 1;
    }
}

sub find_image {
    my ($buf, $before) = @_;
    my $len = length $buf;
    my $off = 0;
    while (1) {
        my $pos = index($buf, "ARM\x64", $off);
        return -1 if $pos < 0;
        my $base = $pos - 0x38;
        last if $base >= $before;
        if ($base >= 0 && $base % 4096 == 0 && $base + 64 <= $len) {
            my ($text_off, $image_size) = unpack("Q< Q<", substr($buf, $base + 8, 16));
            if ($text_off < 0x100000 && $image_size > 1024 * 1024
                && $base + $image_size <= $len + 32 * 1024 * 1024) {
                return $base;
            }
        }
        $off = $pos + 1;
    }
    return -1;
}

my ($dtb_blob, $rd_blob, $im_blob, $im_image_size);
my $plen = defined $kernel_slot ? length $kernel_slot : 0;
if (defined $kernel_slot && $plen >= 64) {
    my $payload = $kernel_slot;
    info("uniLoader payload: $plen bytes (" . hex64($plen) . ")");

    # uniLoader PIC _start header:
    #   +0x00: adr x1, ...
    #   +0x04: b   ...       (opcode bits 31..26 == 0x05)
    #   +0x08: u64 relocation target (CONFIG_TEXT_BASE + offset)
    #   +0x10: u64 self-copy size (must equal payload/kernel_size)
    my ($insn0, $insn1, $reloc_target, $self_size) = unpack("V2 Q< Q<", substr($payload, 0, 24));
    my $reloc_page = $reloc_target & ~0xfff;
    check(($insn1 >> 26) == 0x05, 'uniLoader entry has ARM64 branch over PIC header',
          sprintf("insn0=0x%08x insn1=0x%08x", $insn0, $insn1));
    check($reloc_page == $UL_TEXT_BASE,
          'uniLoader PIC TEXT_BASE == ' . hex32($UL_TEXT_BASE),
          sprintf("target=%s", hex64($reloc_target)));
    check($self_size == $plen, 'uniLoader self-copy size == kernel_size',
          sprintf("hdr=%d slot=%d", $self_size, $plen));
    check(index($payload, "samsung-beyond0lte\0") >= 0,
          'uniLoader compiled for board samsung-beyond0lte');

    my $dtb_off = find_fdt($payload, 0);
    check($dtb_off >= 0, 'embedded DTB located (valid FDT header, 4 KiB-aligned)',
          $dtb_off >= 0 ? "payload+$dtb_off" : 'not found');
    my $rd_off_p = $dtb_off >= 0 ? find_gzip($payload, $dtb_off) : -1;
    check($rd_off_p >= 0, 'embedded ramdisk located (4 KiB-aligned gzip CPIO)',
          $rd_off_p >= 0 ? "payload+$rd_off_p" : 'not found');
    my $im_off = $dtb_off >= 0 ? find_image($payload, $dtb_off) : -1;
    check($im_off >= 0 && $rd_off_p > $dtb_off && $dtb_off > $im_off,
          'payload blob order Image < DTB < ramdisk',
          sprintf("image@%d dtb@%d ramdisk@%d", $im_off, $dtb_off, $rd_off_p));
    info(sprintf("uniLoader code region: %d bytes before Image blob", $im_off)) if $im_off >= 0;

    if ($im_off >= 0 && $dtb_off > $im_off) {
        $im_blob = substr($payload, $im_off, $dtb_off - $im_off);
        my ($efi_sig) = substr($payload, $im_off, 2);
        my ($text_off, $image_size, $flags) = unpack("Q< Q< Q<", substr($payload, $im_off + 8, 24));
        my $arm_magic = substr($payload, $im_off + 0x38, 4);
        $im_image_size = $image_size;
        check($arm_magic eq "ARM\x64", 'kernel Image ARM64 magic at +0x38', unpack("H*", $arm_magic));
        check($text_off == 0, 'kernel Image text_offset == 0', hex64($text_off));
        check($image_size >= 1024 * 1024, 'kernel Image image_size sane', hex64($image_size));
        info(sprintf("kernel Image flags=%s efi=%s", hex64($flags), $efi_sig eq 'MZ' ? 'yes' : 'no'));
        if ($im_blob =~ /(Linux version [^\0\n]{1,220})/) {
            my $banner = $1;
            check(scalar($banner =~ /7\.2\.0-rc2-beyond0lte-mainline-s10e/),
                  'kernel banner matches 7.2.0-rc2-beyond0lte-mainline-s10e', $banner);
        } else {
            warnf('kernel banner string not found in Image');
        }
    }
    if ($dtb_off >= 0 && $rd_off_p > $dtb_off) {
        my ($tot) = unpack("N", substr($payload, $dtb_off + 4, 4));
        $dtb_blob = substr($payload, $dtb_off, $tot);
        check($tot >= 40 && $dtb_off + $tot <= $rd_off_p, 'DTB totalsize fits before ramdisk blob',
              "$tot bytes");
    }
    if ($rd_off_p >= 0) {
        my $tail = substr($payload, $rd_off_p);
        my $out = "";
        my $ok = gunzip(\$tail => \$out);
        check($ok, 'embedded ramdisk gunzips completely',
              $ok ? length($out) . ' bytes uncompressed' : $GunzipError);
        check($rd_off_p + length($ramdisk_slot) <= $plen
              && substr($payload, $rd_off_p, length($ramdisk_slot)) eq $ramdisk_slot,
              'embedded ramdisk == boot.img ramdisk slot (sha256 ' .
              substr(sha256_hex($ramdisk_slot), 0, 12) . ')');
        $rd_blob = $ramdisk_slot;
    }
}

# ------------------------------------------------------------ FDT parsing
# Per Devicetree Spec §2.3.5: #address-cells and #size-cells are NOT
# inherited from grandparents; omitted values default to (2, 1).
sub parse_fdt {
    my ($buf) = @_;
    die "short FDT\n" if length($buf) < 40;
    my ($magic_w, $tot, $off_struct, $off_strings, $off_rsv, $ver, $lastcomp,
        $bootcpu, $size_strings, $size_struct) = unpack("N10", substr($buf, 0, 40));
    die "bad FDT magic\n" if $magic_w != 0xd00dfeed;
    die "totalsize mismatch\n" if $tot != length($buf);
    die "struct block out of bounds\n"
        if $off_struct < 40 || $off_struct + $size_struct > $tot;
    die "strings block out of bounds\n"
        if $off_strings < 40 || $off_strings + $size_strings > $tot;

    my $strings = substr($buf, $off_strings, $size_strings);
    my $getstr = sub {
        my ($o) = @_;
        die "string offset $o out of bounds\n" if $o >= length($strings);
        my $e = index($strings, "\0", $o);
        die "unterminated string at $o\n" if $e < 0;
        return substr($strings, $o, $e - $o);
    };

    my (%nodes, @stack, @cells);
    my $pos = $off_struct;
    my $end = $off_struct + $size_struct;
    while ($pos + 4 <= $end) {
        my ($tok) = unpack("N", substr($buf, $pos, 4)); $pos += 4;
        if ($tok == 1) {  # FDT_BEGIN_NODE
            my $e = index($buf, "\0", $pos);
            die "unterminated node name at $pos\n" if $e < 0 || $e >= $end;
            my $name = substr($buf, $pos, $e - $pos);
            $pos = $off_struct + int(($e - $off_struct + 4) / 4) * 4;
            push @stack, $name;
            my $path = "/" . join("/", grep { length } @stack);
            my ($pac, $psc) = @cells ? @{$cells[-1]} : (2, 1);
            $nodes{$path} = { props => {}, pac => $pac, psc => $psc, ac => 2, sc => 1 };
            push @cells, [2, 1];
        } elsif ($tok == 2) {  # FDT_END_NODE
            die "unexpected FDT_END_NODE\n" unless @stack;
            pop @stack; pop @cells;
        } elsif ($tok == 3) {  # FDT_PROP
            die "truncated FDT_PROP at $pos\n" if $pos + 8 > $end;
            my ($len, $nameoff) = unpack("N2", substr($buf, $pos, 8)); $pos += 8;
            die "property payload out of bounds at $pos\n" if $pos + $len > $end;
            my $path = "/" . join("/", grep { length } @stack);
            my $pn = $getstr->($nameoff);
            my $val = substr($buf, $pos, $len);
            $nodes{$path}{props}{$pn} = $val;
            if ($pn eq '#address-cells' && $len == 4) {
                my $v = unpack("N", $val);
                $cells[-1][0] = $v;
                $nodes{$path}{ac} = $v;
            }
            if ($pn eq '#size-cells' && $len == 4) {
                my $v = unpack("N", $val);
                $cells[-1][1] = $v;
                $nodes{$path}{sc} = $v;
            }
            $pos += int(($len + 3) / 4) * 4;
        } elsif ($tok == 4) { next; }  # FDT_NOP
        elsif ($tok == 9) { last; }    # FDT_END
        else { die "bad FDT token $tok at $pos\n"; }
    }
    die "unclosed nodes at FDT_END\n" if @stack;
    my $root = $nodes{"/"}{props} // {};
    my $ac = exists $root->{"#address-cells"} ? unpack("N", $root->{"#address-cells"}) : 2;
    my $sc = exists $root->{"#size-cells"} ? unpack("N", $root->{"#size-cells"}) : 1;
    return (\%nodes, $ac, $sc);
}

sub be_cells { my ($s) = @_; return unpack("N*", $s); }
sub cells_to_u64 {
    my ($cells) = @_; my $v = 0; $v = ($v << 32) | $_ for @$cells; return $v;
}
sub node_status {
    my ($nd) = @_;
    return 'okay' unless exists $nd->{props}{status};
    my $s = $nd->{props}{status};
    $s =~ s/\0.*\z//s;
    return $s;
}
sub node_enabled {
    my ($nd) = @_;
    my $s = node_status($nd);
    return ($s eq 'okay' || $s eq 'ok');
}
sub parse_reg_pairs {
    my ($nd) = @_;
    return () unless exists $nd->{props}{reg};
    my @c = be_cells($nd->{props}{reg});
    my $step = $nd->{pac} + $nd->{psc};
    return () if $step == 0 || @c == 0 || (@c % $step) != 0;
    my @out;
    while (@c >= $step) {
        my $addr = cells_to_u64([splice(@c, 0, $nd->{pac})]);
        my $size = $nd->{psc} ? cells_to_u64([splice(@c, 0, $nd->{psc})]) : 0;
        push @out, [$addr, $size];
    }
    return @out;
}

if (defined $dtb_blob) {
    my ($nodes, $ac, $sc);
    if (eval { ($nodes, $ac, $sc) = parse_fdt($dtb_blob); 1 }) {
        pass('DTB FDT structure parses', scalar(keys %$nodes) . " nodes");

        # --- Structural DT correctness checks ---
        # 1. Every reg property must be a non-empty multiple of (parent ac + sc).
        # 2. Every empty `ranges;` must have parent #address-cells == child #address-cells.
        # 3. Every enabled samsung,exynos850-usi node must specify samsung,mode
        #    (missing mode causes exynos_usi_parse_dt() to fail -EINVAL / -22).
        my (@bad_reg, @bad_ranges, @bad_usi);
        for my $p (sort keys %$nodes) {
            my $nd = $nodes->{$p};
            if (exists $nd->{props}{reg}) {
                my $len = length($nd->{props}{reg});
                my $stride = ($nd->{pac} + $nd->{psc}) * 4;
                if ($stride == 0 || $len == 0 || ($len % $stride) != 0) {
                    push @bad_reg, sprintf("%s (%d cells, parent expects multiple of %d=%d+%d)",
                        $p, $len / 4, $nd->{pac} + $nd->{psc}, $nd->{pac}, $nd->{psc});
                }
            }
            if (exists $nd->{props}{ranges} && length($nd->{props}{ranges}) == 0) {
                if ($nd->{pac} != $nd->{ac}) {
                    push @bad_ranges, sprintf("%s (parent ac=%d != child ac=%d)",
                        $p, $nd->{pac}, $nd->{ac});
                }
            }
            my $compat = $nd->{props}{compatible} // "";
            if ($compat =~ /samsung,exynos850-usi/ && node_enabled($nd)) {
                if (!exists $nd->{props}{'samsung,mode'} || length($nd->{props}{'samsung,mode'}) != 4) {
                    push @bad_usi, $p;
                }
            }
        }
        check(!@bad_reg, 'all DT reg properties match parent #address-cells/#size-cells',
              @bad_reg ? join('; ', @bad_reg) : 'all valid');
        check(!@bad_ranges, 'all empty DT ranges have matching #address-cells',
              @bad_ranges ? join('; ', @bad_ranges) : 'all valid');
        check(!@bad_usi, 'all enabled Exynos USI nodes define samsung,mode',
              @bad_usi ? "missing samsung,mode on: " . join(', ', @bad_usi) : 'all valid');

        # --- Key S10e board hardware nodes ---
        my ($dwmmc_path) = grep { m{/(?:dwmmc2|mmc)\@13d00000\z} } sort keys %$nodes;
        if (defined $dwmmc_path) {
            my $st = node_status($nodes->{$dwmmc_path});
            my @pairs = parse_reg_pairs($nodes->{$dwmmc_path});
            my $sz = @pairs ? $pairs[0][1] : 0;
            pass('dwmmc2 SD host node present',
                 sprintf("%s status=%s reg_size=%s", $dwmmc_path, $st, hex64($sz)));
            check($sz > 0 && $sz <= 0x10000,
                  'dwmmc2 reg window <= 0x10000 (does not swallow UFS/PCIe)',
                  hex64($sz));
        } else {
            warnf('dwmmc2 SD host node absent (pre-V5 image?)');
        }

        # The S10e sensor hub sits on the same SPI port as on the S10,
        # but the board's routing is not proven, and a wrong pin
        # assignment is worse than no node at all for a bring-up boot.
        # The driver stays enabled in the configuration; the node is a
        # follow-up.
        my ($shub_path) = grep { m{/sensorhub\@0\z} } sort keys %$nodes;
        if (defined $shub_path) {
            check(1, 'BCM4775 sensorhub DT node present', $shub_path);
        } else {
            warnf('BCM4775 sensorhub DT node absent', 'driver enabled, no device to bind to');
        }

        # --- /chosen bootargs ---
        my $bootargs = "";
        for my $p (keys %$nodes) {
            if ($p =~ m{/chosen\z} && $nodes->{$p}{props}{bootargs}) {
                $bootargs = $nodes->{$p}{props}{bootargs}; $bootargs =~ s/\0.*\z//s;
            }
        }
        info("DTB bootargs: $bootargs");
        check(scalar($bootargs =~ /\bconsole=tty0\b/), 'bootargs has console=tty0');
        if ($bootargs =~ /\bpause_on_oops=1\b/) {
            pass('bootargs pause_on_oops=1 present');
        } else {
            warnf('bootargs pause_on_oops=1 absent (pre-V5 image?)');
        }
        if ($bootargs =~ /\bs3c2410_wdt\.tmr_atboot=([01])\b/) {
            my $v = $1;
            pass("bootargs s3c2410_wdt.tmr_atboot=$v present",
                 $v eq '0' ? 'cluster wdt stopped at probe (V11+ diag)' : 'cluster wdt armed at probe');
        } else {
            warnf('bootargs s3c2410_wdt.tmr_atboot absent (pre-V5 image?)');
        }
        if ($bootargs =~ /\bloglevel=(\d+)\b/) {
            info("bootargs loglevel=$1" . ($bootargs =~ /\binitcall_debug\b/ ? ' (initcall_debug ON)' : ''));
        }

        # --- Memory map & reserved-memory simulation ---
        my @mem_ranges;
        for my $p (sort keys %$nodes) {
            next unless $p =~ m{/memory[^/]*\z} && $nodes->{$p}{props}{reg};
            for my $pair (parse_reg_pairs($nodes->{$p})) {
                push @mem_ranges, [$pair->[0], $pair->[0] + $pair->[1]] if $pair->[1];
            }
        }
        my @nomap_rsv;
        for my $p (sort keys %$nodes) {
            next unless $p =~ m{^/reserved-memory/.+};
            my $nd = $nodes->{$p};
            if ($p =~ m{/ramoops\@}) {
                my @rp = parse_reg_pairs($nd);
                my $csz = $nd->{props}{'console-size'} ? unpack("N", $nd->{props}{'console-size'}) : 0;
                my $psz = $nd->{props}{'pmsg-size'}    ? unpack("N", $nd->{props}{'pmsg-size'})    : 0;
                my $rsz = $nd->{props}{'record-size'}  ? unpack("N", $nd->{props}{'record-size'})  : 0;
                if (@rp) {
                    pass('ramoops reserved-memory present',
                         sprintf("%s base=%s size=%s (console=%s pmsg=%s record=%s)",
                             $p, hex64($rp[0][0]), hex64($rp[0][1]), hex64($csz), hex64($psz), hex64($rsz)));
                }
                check($rp[0][0] == 0xeb308000, 'ramoops at the proven 0xeb308000 (stock-readable window)',
                      hex64($rp[0][0]));
                check($csz == 0x4000, 'ramoops console-size 0x4000 (larger rings break stock readback)',
                      hex64($csz));
                check($psz == 0x4000, 'ramoops pmsg-size 0x4000', hex64($psz));
                check($rsz == 0x4000, 'ramoops record-size 0x4000', hex64($rsz));
            }
            next unless exists $nd->{props}{'no-map'} && exists $nd->{props}{reg};
            for my $pair (parse_reg_pairs($nd)) {
                push @nomap_rsv, [$pair->[0], $pair->[0] + $pair->[1], $p] if $pair->[1];
            }
        }

        my $span_in_mem = sub {
            my ($base, $size) = @_;
            return 0 if $size <= 0;
            my $end = $base + $size;
            return scalar(grep { $base >= $_->[0] && $end <= $_->[1] } @mem_ranges);
        };

        # --- S10e memory layout assertions (stock handover DT ground truth) ---
        # sec_debug.dram_info=01,07,00,6G; five banks, high DRAM at
        # 0x880000000/0x900000000 (NOT 0x100000000 like the S10+ 12G maps).
        my $mem_total = 0;
        my $has_bank = sub {
            my ($base, $size) = @_;
            return scalar(grep { $_->[0] == $base && $_->[1] == $base + $size } @mem_ranges);
        };
        $mem_total += $_->[1] - $_->[0] for @mem_ranges;
        check($mem_total == 0x179200000,
              'DT memory totals 6 GB (0x179200000, harvest-derived S10e layout)', hex64($mem_total));
        check($has_bank->(0x80000000, 0x3ab00000) == 1, 'memory bank 0x80000000 + 933 MB',
              hex64($mem_total));
        check($has_bank->(0xc0000000, 0x20000000) == 1, 'memory bank 0xc0000000 + 512 MB');
        check($has_bank->(0xe1900000, 0x1e700000) == 1, 'memory bank 0xe1900000 + 487 MB');
        check($has_bank->(0x880000000, 0x80000000) == 1, 'memory bank 0x880000000 + 2 GB (high)');
        check($has_bank->(0x900000000, 0x80000000) == 1, 'memory bank 0x900000000 + 2 GB (high)');
        check(!(grep { $_->[0] == 0x100000000 } @mem_ranges),
              'no phantom 0x100000000 bank (S10+ layout regression trap)');
        for my $need (['camera_contig@98200000', 0x98200000, 0xe00000],
                      ['camera@99000000',         0x99000000, 0xe400000],
                      ['el2_earlymem',            0x97e000000, 0x2000000],
                      ['sec_rdx_bootdev',         0x880000000, 0xad00000]) {
            my ($name, $base, $size) = @$need;
            my $ok = grep { $_->[2] =~ /\Q$name\E/ && $_->[0] == $base && $_->[1] == $base + $size } @nomap_rsv;
            check($ok, "stock carveout reserved no-map: $name", $ok ? '' : 'missing');
        }
        my $nomap_hits = sub {
            my ($base, $size, $ignore_re) = @_;
            my $end = $base + $size;
            my @hits;
            for my $r (@nomap_rsv) {
                next if defined($ignore_re) && $r->[2] =~ $ignore_re;
                if (ranges_overlap($base, $end, $r->[0], $r->[1])) {
                    push @hits, sprintf("%s (%s..%s)", $r->[2], hex64($r->[0]), hex64($r->[1]));
                }
            }
            return @hits;
        };

        info("kernel staging addr 0x10008000 in DT memory: " . ($span_in_mem->(0x10008000, 1) ? 'yes' : 'no (expected)'));
        info("tags addr 0x10000100 in DT memory: " . ($span_in_mem->(0x10000100, 1) ? 'yes' : 'no (expected)'));

        # Simulate uniLoader runtime memory map from patches/0003-uniloader-beyond0lte.patch:
        #   TEXT_BASE     = 0x89000000 (len = $plen)
        #   RAMDISK_ENTRY = 0x84000000 (len = $rsize)
        #   PAYLOAD_ENTRY = 0x90000000 (len = $im_image_size)
        #   FB_BASE       = 0xca000000 (len = 1080*2280*4 = 0x964b00)
        if ($plen > 0) {
            check($span_in_mem->($UL_TEXT_BASE, $plen),
                  'uniLoader TEXT_BASE span inside DTB memory',
                  sprintf("%s..%s", hex64($UL_TEXT_BASE), hex64($UL_TEXT_BASE + $plen)));
            check(!ranges_overlap($UL_TEXT_BASE, $UL_TEXT_BASE + $plen,
                                  $UL_PAYLOAD_ENTRY, $UL_PAYLOAD_ENTRY + ($im_image_size // 1)),
                  'uniLoader TEXT_BASE does not overlap kernel PAYLOAD_ENTRY',
                  sprintf("end %s < %s", hex64($UL_TEXT_BASE + $plen), hex64($UL_PAYLOAD_ENTRY)));
            my @thits = $nomap_hits->($UL_TEXT_BASE, $plen);
            check(!@thits, 'uniLoader TEXT_BASE avoids no-map reserved-memory',
                  @thits ? join(', ', @thits) : 'clear');
        }
        if ($rsize > 0) {
            check($span_in_mem->($UL_RAMDISK_ENTRY, $rsize),
                  'uniLoader RAMDISK_ENTRY span inside DTB memory',
                  sprintf("%s..%s", hex64($UL_RAMDISK_ENTRY), hex64($UL_RAMDISK_ENTRY + $rsize)));
            check(!ranges_overlap($UL_RAMDISK_ENTRY, $UL_RAMDISK_ENTRY + $rsize,
                                  $UL_TEXT_BASE, $UL_TEXT_BASE + $plen),
                  'uniLoader RAMDISK_ENTRY does not overlap TEXT_BASE',
                  sprintf("end %s < %s", hex64($UL_RAMDISK_ENTRY + $rsize), hex64($UL_TEXT_BASE)));
            my @rhits = $nomap_hits->($UL_RAMDISK_ENTRY, $rsize);
            check(!@rhits, 'uniLoader RAMDISK_ENTRY avoids no-map reserved-memory',
                  @rhits ? join(', ', @rhits) : 'clear');
        }
        if (defined $im_image_size && $im_image_size > 0) {
            check($span_in_mem->($UL_PAYLOAD_ENTRY, $im_image_size),
                  'kernel PAYLOAD_ENTRY span inside DTB memory',
                  sprintf("%s..%s", hex64($UL_PAYLOAD_ENTRY), hex64($UL_PAYLOAD_ENTRY + $im_image_size)));
            check(!ranges_overlap($UL_PAYLOAD_ENTRY, $UL_PAYLOAD_ENTRY + $im_image_size,
                                  $UL_FB_BASE, $UL_FB_BASE + $UL_FB_SIZE),
                  'kernel PAYLOAD_ENTRY does not overlap framebuffer');
            my @khits = $nomap_hits->($UL_PAYLOAD_ENTRY, $im_image_size);
            if (@khits) {
                warnf('kernel PAYLOAD_ENTRY span overlaps no-map reserved-memory', join(', ', @khits));
            } else {
                pass('kernel PAYLOAD_ENTRY avoids no-map reserved-memory');
            }
        } else {
            check($span_in_mem->($UL_PAYLOAD_ENTRY, 1), 'uniLoader payload entry 0x90000000 inside DTB memory');
        }

        check($span_in_mem->($UL_FB_BASE, $UL_FB_SIZE),
              'framebuffer span 0xca000000..+0x964b00 inside DTB memory');

        # simple-framebuffer vs uniLoader config
        my ($fbpath) = sort { length($a) <=> length($b) } grep { m{/framebuffer\@} } keys %$nodes;
        if (defined $fbpath) {
            my $fp = $nodes->{$fbpath}{props};
            my ($w) = $fp->{width}  ? be_cells($fp->{width})  : (0);
            my ($h) = $fp->{height} ? be_cells($fp->{height}) : (0);
            my ($stride) = $fp->{stride} ? be_cells($fp->{stride}) : (0);
            my $fmt = $fp->{format} // ""; $fmt =~ s/\0.*\z//s;
            my @fb_reg = parse_reg_pairs($nodes->{$fbpath});
            check($w == $UL_FB_WIDTH && $h == $UL_FB_HEIGHT && $stride == $UL_FB_STRIDE,
                  "simplefb is ${UL_FB_WIDTH}x${UL_FB_HEIGHT} stride=$UL_FB_STRIDE (uniLoader config)",
                  "path $fbpath ${w}x${h} stride=$stride format=$fmt");
            check(@fb_reg && $fb_reg[0][0] == $UL_FB_BASE && $fb_reg[0][1] >= $UL_FB_SIZE,
                  'simplefb reg matches uniLoader FB base and size',
                  @fb_reg ? sprintf("%s size=%s", hex64($fb_reg[0][0]), hex64($fb_reg[0][1])) : 'missing reg');
            my @fb_rsv = grep { $_->[2] =~ m{framebuffer}i && $UL_FB_BASE >= $_->[0] && ($UL_FB_BASE + $UL_FB_SIZE) <= $_->[1] } @nomap_rsv;
            check(scalar(@fb_rsv) > 0, 'simplefb covered by no-map framebuffer reserved-memory',
                  @fb_rsv ? $fb_rsv[0][2] : 'not reserved');
        } else {
            fail('simple-framebuffer node present in DTB');
        }

        # --- Overlapping device reg windows ---
        # Sibling windows (same parent bus) must be disjoint -> FAIL (V5
        # dwmmc2 2 MiB window swallowed UFS+PCIe regs -> -EBUSY).
        # Group by parent so a wider cross-parent window can never mask a
        # sibling overlap underneath it.
        my (%by_parent, @all_regs);
        for my $p (sort keys %$nodes) {
            next if $p =~ m{/reserved-memory(/|\z)} || $p =~ m{/memory[^/]*\z};
            next if $p =~ m{/(syscon|system-controller|sram)[^/]*\z};
            my $nd = $nodes->{$p};
            next unless exists $nd->{props}{reg};
            (my $parent = $p) =~ s{/[^/]*\z}{};
            $parent = '/' if $parent eq '';
            for my $pair (parse_reg_pairs($nd)) {
                my ($addr, $size) = @$pair;
                next unless $size > 0;
                my $rec = [$addr, $addr + $size, $p, $parent, node_status($nd)];
                push @{$by_parent{$parent}}, $rec;
                push @all_regs, $rec;
            }
        }
        my @sib;
        for my $par (sort keys %by_parent) {
            my @list = sort { $a->[0] <=> $b->[0] || $b->[1] <=> $a->[1] } @{$by_parent{$par}};
            my ($maxend, $maxr) = (0, undef);
            for my $r (@list) {
                if (defined $maxr && $r->[0] < $maxend) {
                    push @sib, sprintf("%s vs %s at %s", $maxr->[2], $r->[2], hex64($r->[0]));
                }
                if (!defined $maxr || $r->[1] > $maxend) { $maxend = $r->[1]; $maxr = $r; }
            }
        }
        @all_regs = sort { $a->[0] <=> $b->[0] || $b->[1] <=> $a->[1] } @all_regs;
        my ($gmaxend, $gmaxr, @cross) = (0, undef);
        for my $r (@all_regs) {
            if (defined $gmaxr && $r->[0] < $gmaxend && $gmaxr->[3] ne $r->[3]) {
                push @cross, sprintf("%s vs %s at %s", $gmaxr->[2], $r->[2], hex64($r->[0]));
            }
            if (!defined $gmaxr || $r->[1] > $gmaxend) { $gmaxend = $r->[1]; $gmaxr = $r; }
        }
        for my $c (@cross[0 .. ($#cross < 4 ? $#cross : 4)]) { info("cross-parent reg overlap (noted): $c"); }
        check(!@sib, 'no sibling DT reg overlaps',
              @sib ? join('; ', @sib[0 .. ($#sib < 2 ? $#sib : 2)])
                   : scalar(@all_regs) . ' regions checked, ' . scalar(@cross) . ' cross-parent noted');
    } else {
        fail('DTB FDT structure parses', $@);
    }
}

# -------------------------------------------------------- initramfs cpio
sub check_elf_aarch64_static {
    my ($buf) = @_;
    return (0, 'too small for ELF64 header') if length($buf) < 64;
    my ($elf, $cls, $data, $ver, $osabi, $type, $mach, $ever, $entry,
        $phoff, $shoff, $flags, $ehsz, $phentsz, $phnum)
        = unpack("a4 C4 x8 v v V Q< Q< Q< V v v v", substr($buf, 0, 64));
    return (0, 'bad ELF magic')            unless $elf eq "\x7fELF";
    return (0, "not ELF64 (class=$cls)")   unless $cls == 2;
    return (0, "not little-endian ($data)") unless $data == 1;
    return (0, "not AArch64 (e_machine=$mach)") unless $mach == 183;
    return (0, "unexpected e_type=$type")  unless $type == 2 || $type == 3;
    my $has_interp = 0;
    if ($phnum > 0 && $phentsz >= 4 && $phoff + $phnum * $phentsz <= length($buf)) {
        for my $i (0 .. $phnum - 1) {
            my ($pt) = unpack("V", substr($buf, $phoff + $i * $phentsz, 4));
            if ($pt == 3) { $has_interp = 1; last; }  # PT_INTERP
        }
    }
    return (0, 'dynamically linked (has PT_INTERP)') if $has_interp;
    return (1, sprintf("ELF64 AArch64 static (%d phdrs)", $phnum));
}

if (defined $rd_blob) {
    my $tail = $rd_blob; my $cpio = "";
    if (gunzip(\$tail => \$cpio)) {
        my (%seen, %body);
        my $pos = 0;
        my $saw_trailer = 0;
        while ($pos + 110 <= length $cpio) {
            my $hdr = substr($cpio, $pos, 110);
            last unless substr($hdr, 0, 6) eq "070701";
            my @f = map { hex } unpack("A8" x 13, substr($hdr, 6, 104));
            my ($mode, $filesize, $namesize) = @f[1, 6, 11];
            last if $namesize == 0 || $pos + 110 + $namesize > length $cpio;
            my $name = substr($cpio, $pos + 110, $namesize - 1);
            $name =~ s{^\./}{};
            $pos += 110 + $namesize;
            $pos += (4 - ($pos % 4)) % 4;
            if ($name eq "TRAILER!!!") { $saw_trailer = 1; last; }
            last if $pos + $filesize > length $cpio;
            $seen{$name} = $mode;
            if ($name eq 'init' || $name eq 'bin/busybox' || $name eq 'bin/sh') {
                $body{$name} = substr($cpio, $pos, $filesize);
            }
            $pos += $filesize;
            $pos += (4 - ($pos % 4)) % 4;
        }
        my @names = sort keys %seen;
        check($saw_trailer, 'initramfs CPIO has valid TRAILER!!!', scalar(@names) . " entries");
        check(exists $seen{'init'}, 'initramfs has init',
              exists $seen{'init'} ? sprintf("mode=%06o", $seen{'init'}) : 'missing');
        if (exists $seen{'init'}) {
            my $m = $seen{'init'};
            check(($m & 0170000) == 0100000 && ($m & 0111) != 0,
                  '/init is executable regular file', sprintf("mode=%06o", $m));
            my $initdata = $body{'init'} // "";
            my ($firstline) = split /\n/, $initdata, 2;
            $firstline //= '';
            check(scalar($firstline =~ m{^#!/bin/sh\z}), '/init has clean #!/bin/sh shebang (no CR)',
                  sprintf("line1=%s", $firstline));
            check(index($initdata, "\r") < 0, '/init has LF-only line endings');
            check(index($initdata, "INIT_START") >= 0, '/init has INIT_START marker');
            if (index($initdata, "s10e-boot.log") >= 0) { pass('/init has SD log capture'); }
            else { warnf('/init SD log capture absent (pre-V4 image?)'); }
            if (index($initdata, "ALIVE") >= 0) { info('/init has ALIVE heartbeat loop (V11+)'); }
        }
        check(exists $seen{'bin/sh'}, 'initramfs has bin/sh',
              exists $seen{'bin/sh'} ? sprintf("mode=%06o target=%s", $seen{'bin/sh'}, $body{'bin/sh'} // '') : 'missing');
        check(exists $seen{'bin/busybox'}, 'initramfs has bin/busybox',
              exists $seen{'bin/busybox'} ? sprintf("mode=%06o %d bytes", $seen{'bin/busybox'}, length($body{'bin/busybox'} // '')) : 'missing');
        if (exists $seen{'bin/busybox'}) {
            my $bm = $seen{'bin/busybox'};
            check(($bm & 0170000) == 0100000 && ($bm & 0111) != 0,
                  'bin/busybox is executable regular file', sprintf("mode=%06o", $bm));
            my ($elf_ok, $elf_detail) = check_elf_aarch64_static($body{'bin/busybox'} // '');
            check($elf_ok, 'bin/busybox is static ELF64 AArch64', $elf_detail);
        }
        check(exists $seen{'lib/firmware/brcm/bcm4775-shub.patch'},
              'initramfs has BCM4775 hub firmware');
        my $nmod = grep { m{^lib/modules/} } @names;
        check($nmod > 0, 'initramfs has kernel modules', "$nmod entries");
    } else {
        fail('embedded ramdisk gunzips for cpio parse', $GunzipError);
    }
}

# ------------------------------------------------- artifact cross-checks
if (defined $artifacts_dir) {
    my %want = (
        Image                            => $im_blob,
        "exynos9820-beyond0lte.dtb"      => $dtb_blob,
        "beyond0lte-test-initramfs.cpio.gz" => $rd_blob,
    );
    for my $name (sort keys %want) {
        my $want = $want{$name};
        if (!defined $want) { fail("artifact $name", 'embedded blob not located'); next; }
        my $path = "$artifacts_dir/$name";
        my $got = eval { slurp($path) };
        if ($@) { fail("artifact $name readable", $@); next; }
        # embedded Image span includes trailing zero page padding;
        # prefix-compare against the artifact file.
        my $eq = length($want) >= length($got) && substr($want, 0, length($got)) eq $got;
        check($eq, "embedded $name byte-identical to artifact",
              sprintf("artifact %d bytes, sha256 %s", length($got), substr(sha256_hex($got), 0, 12)));
    }
    my $cfg_path = "$artifacts_dir/kernel.config";
    if (-f $cfg_path) {
        my $cfg = eval { slurp($cfg_path) };
        if (defined $cfg) {
            my $cfg_val = sub {
                my ($sym) = @_;
                return $1 if $cfg =~ /^\Q$sym\E=(.*)$/m;
                return 'n' if $cfg =~ /^# \Q$sym\E is not set$/m;
                return '(missing)';
            };
            # The S10e's own fingerprint sensor is the ET5XX (the S10+ tree
            # carries the QBT2000 instead), so its driver belongs in the
            # configuration even though the node still has to be written.
            # KPM is not in this tree at all: it was a KernelSU-Next
            # backport in the old project, not a kernel symbol.
            for my $req (qw(CONFIG_ARM64 CONFIG_KSU CONFIG_SENSORS_ET5XX CONFIG_IIO_BCM4775_SHUB)) {
                check($cfg_val->($req) eq 'y', "kernel.config $req=y", $cfg_val->($req));
            }
            info(sprintf("kernel.config diag flags: DECON_KMS=%s PSTORE_COMPRESS=%s BRCMFMAC=%s",
                $cfg_val->('CONFIG_DRM_EXYNOS9820_DECON_KMS'),
                $cfg_val->('CONFIG_PSTORE_COMPRESS'),
                $cfg_val->('CONFIG_BRCMFMAC')));
        }
    }
}

# ---------------------------------------------------------------- summary
printf "\nRESULT: %s (%d FAIL, %d WARN)\n",
    $fail_count ? "FAIL" : "PASS", $fail_count, $warn_count;
exit($fail_count ? 1 : 0);
