#!/usr/bin/perl
# SPDX-License-Identifier: GPL-2.0-or-later
use strict;
use warnings;
use File::Basename qw(basename);

my $check = @ARGV && $ARGV[0] eq '--check';
shift if $check;
my ($size, $fx) = ($ENV{TLG_RES} // 1080) == 720 ? ('1280x720', 'on') : ('1920x1080', 'off');
die "Usage: $0 [--check] [previous.log] current.log\n" unless @ARGV == 1 || @ARGV == 2;
my $windows = $ENV{TLG_WINDOWS} // 3;
my $baseline;
for my $path (@ARGV) {
    open my $log, '<', $path or die "$path: $!\n";
    my (@perf, @queue, @frames, @clean);
    my $dispatches = 0;
    my ($size_ok, $loaded, $fx_ok, $pending) = (0, 0, 0, 0);
    printf "\n%s  (300 presents per row, gameplay estimate >=500 dispatches/frame)\n", basename($path);
    print "   frames     FPS  GPUms  waitms  CPwall  encCPU  skips  asyncGPUms  sampled\n";
    while (<$log>) {
        if ($check) {
            $size_ok = 1 if /present #.*\($size /;
            $fx_ok = 1 if /MetalFX upscaling $fx\b/;
            $loaded = 1 if /sceSaveDataSetupSaveDataMemory2: Slot 0 loaded 1048576 bytes/;
            $pending += $1 if /gnm-draw\] perf: .*pending compile (\d+)/;
        }
        if (/gnm-draw\] perf: ([\d.]+) fps over last 300 presents.*?([\d.]+) ms waiting, ([\d.]+) ms GPU busy, ([\d.]+) ms CP .*?encoder ([\d.]+) ms CPU.*?skipped (\d+)/) {
            @perf = ($1, $3, $2, $4, $5, $6);
            @queue = ('-', '-');
            $dispatches = 0;
        } elsif (/async compute: .*?async ([\d.]+) ms per frame, sampled (\d+)/) {
            @queue = ($1, $2);
        } elsif (@perf && /compute encoders, ([\d.]+) dispatches,/) {
            $dispatches = $1;
        } elsif (@perf && /gnm-draw\] present #(\d+) from/) {
            my @row = (@perf, @queue);
            @perf = ();
            next if $dispatches < 500 || !$row[0];
            die "Nonconsecutive gameplay windows in $path\n" if $check && @frames && $frames[-1][-1] + 300 != $1;
            push @frames, [@row, $1];
            push @clean, \@row unless $row[5];
            printf "%5d-%-5d %5.1f %6.1f %7.1f %7.1f %7.1f %6d %11s %8s\n", $1-300, $1-1, @row;
        }
    }
    close $log;
    if ($check) {
        die "Invalid comparison: missing $size, MetalFX $fx or save load in $path\n" unless $size_ok && $fx_ok && $loaded;
        die "Invalid comparison: $pending pending compilation skips in $path\n" if $pending;
        die "Expected $windows gameplay windows without skips in $path\n" unless @frames == $windows && @clean == $windows;
        shift @frames; # Discard the transition into gameplay.
    }
    if (!@frames) {
        print "No complete gameplay windows yet. Play through the intro and wait for 300 gameplay frames.\n";
        next;
    }
    my $fps = summarize($check ? 'Gameplay excluding first window' : 'All gameplay', @frames);
    summarize('Zero skips', @clean) if @clean && !$check;
    if (defined $baseline) {
        printf "Change vs first log: %+.2f FPS (%+.1f%%). Compare the same scene and camera.\n",
            $fps - $baseline, 100 * ($fps / $baseline - 1);
    }
    $baseline = $fps;
}

sub summarize {
    my ($label, @rows) = @_;
    my ($seconds, $gpu, $wait, $cp, $cpu, $skips) = (0) x 6;
    for my $r (@rows) {
        $seconds += 300 / $r->[0];
        $gpu += $r->[1];
        $wait += $r->[2];
        $cp += $r->[3];
        $cpu += $r->[4];
        $skips += $r->[5];
    }
    my $n = scalar @rows;
    my $fps = 300 * $n / $seconds;
    printf "%s (%d frames): %.2f FPS, %.2f ms/frame, GPU %.2f ms, waits %.2f ms, CP wall %.2f ms, encoder CPU %.2f ms, %d skipped draws/dispatches\n",
        $label, 300*$n, $fps, 1000/$fps, $gpu/$n, $wait/$n, $cp/$n, $cpu/$n, $skips;
    return $fps;
}
