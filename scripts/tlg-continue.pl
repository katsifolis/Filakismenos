#!/usr/bin/perl
# SPDX-License-Identifier: GPL-2.0-or-later
# The Last Guardian, native 1080p. Match title and gameplay windows from the
# renderer instead of sleeping through a variable shader warm-up.
use strict;
use warnings;
use Time::HiRes qw(sleep);
my ($mode, $pid, $log) = @ARGV;
open my $in, '<', $log or die "$log: $!";
open my $pad, '>>', $ENV{PS4_PAD_CTL} or die "pad: $!";
$pad->autoflush(1);
my $windows = $ENV{TLG_WINDOWS} // 3;
my ($loaded, $title, $playing, $skips) = (0, 0, 0, 0);
my $deadline = time + 240 + 20 * $windows;
my ($next_thermal, $hot) = (0, 0);
while (kill 0, $pid) {
    last if time > $deadline;
    if (time >= $next_thermal) {
        $next_thermal = time + 2;
        my ($level) = `notifyutil -g com.apple.system.thermalpressurelevel` =~ /(\d+)\s*$/;
        $hot = $level if defined $level && $level > $hot;
    }
    my $line = <$in>;
    unless (defined $line) {
        sleep 0.2;
        seek $in, 0, 1 or die "log seek: $!";
        next;
    }
    $loaded = 1 if $line =~ /sceSaveDataSetupSaveDataMemory2: Slot 0 loaded 1048576 bytes/;
    $skips = $1 if $line =~ /gnm-draw\] perf: .* skipped (\d+) /;
    next unless $line =~ /compute encoders, ([\d.]+) dispatches,/;
    my $calls = $1;
    # shortcut: this title's saved-game menu has a distinctive workload. Recheck after a menu change.
    if (!$playing && $loaded && $title < 5 && $calls >= 300 && $calls <= 320) {
        ++$title;
        if ($title <= 2 || $title == 5) {
            print $pad "pf 4000 5\n";
            print STDERR "Sent Cross at title window $title.\n";
        }
    } elsif ($title) {
        $title = 5; # Never resume tapping after the menu has disappeared.
    }
    next unless $calls >= 500;
    ++$playing;
    print STDERR "Gameplay window $playing, $calls dispatches/frame, $skips skips, peak thermal level $hot\n";
    $hot = 0;
    exit 0 if $mode eq 'resume';
    # Capture the scene before timing two full windows with no input.
    print $pad "shot\n" if $playing == 1;
    if ($playing == $windows) {
        print $pad "shot\nwf 30\nclose\n";
        exit 0;
    }
}
exit 0 if $mode eq 'resume';
die "Comparison incomplete. Check $log\n";
