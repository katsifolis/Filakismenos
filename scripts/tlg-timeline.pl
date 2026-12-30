#!/usr/bin/perl
# SPDX-License-Identifier: GPL-2.0-or-later
use strict;
use warnings;
use List::Util qw(min max);

@ARGV == 2 or die "Usage: $0 timeline.txt checked-gameplay.log\n";
open my $log, '<', $ARGV[1] or die "$ARGV[1]: $!\n";
my $last;
while (<$log>) {
    $last = $1 - 1 if /gnm-draw\] present #(\d+) from/;
}
die "Missing final gameplay window\n" unless $last && $last >= 900;
open my $trace, '<', $ARGV[0] or die "$ARGV[0]: $!\n";
my ($lo, $hi);
while (<$trace>) {
    next unless /^frame (\d+) \d+ (\d+)$/;
    $lo = $1 if $2 == $last - 600;
    $hi = $1 if $2 == $last;
}
die "Missing timeline boundaries\n" unless $lo && $hi && $hi > $lo;

# Sweep endpoints so overlapping command buffers and nested waits count only once per row.
my @events;
sub interval {
    my ($kind, $start, $end) = @_;
    return if $end <= $lo || $start >= $hi || $start >= $end;
    push @events, [max($lo, $start), $kind, 1], [min($hi, $end), $kind, -1];
}
seek $trace, 0, 0 or die "seek: $!";
while (<$trace>) {
    my ($kind, $start, $end, $detail) = split;
    next if $kind eq 'frame';
    if ($kind eq 'gpu') {
        die "Invalid Metal timestamps at submission $detail\n"
            if $detail >= $lo && $detail < $hi && (!$start || $end < $start);
        interval('queued', $detail, $start);
        push @events, [$detail, 'submit', 0] if $detail >= $lo && $detail < $hi;
    }
    interval($kind, $start, $end);
}
my (%active, %busy, %gap);
my $prev = $lo;
my $after_indirect = 0;
push @events, [$hi, 'end', 0];
for my $event (sort { $a->[0] <=> $b->[0] } @events) {
    my ($t, $kind, $delta) = @$event;
    my $ms = ($t - $prev) / 600e6;
    my $out = $active{gpu} ? \%busy : \%gap;
    $out->{frame} += $ms;
    $out->{$_} += $ms for keys %active;
    unless ($active{queued}) {
        $out->{unsubmitted} += $ms;
        $out->{after_indirect} += $ms if $after_indirect;
        my $host = $active{encoder} ? '  encoder batch' : $active{cp} ? '  CP only' : '  neither';
        $out->{$host} += $ms;
    }
    $after_indirect = 0 if $kind eq 'submit';
    $after_indirect = $delta < 0 if $kind eq 'indirect_args';
    delete $active{$kind} unless ($active{$kind} += $delta);
    $prev = $t;
}
die "Missing GPU, CP or encoder spans\n" unless $busy{gpu} && ($busy{cp} || $gap{cp}) && ($busy{encoder} || $gap{encoder});
printf "600 frames ending at %d, ms/frame. Rows overlap. GPU covers GNM command buffers only.\n", $last;
printf "%-18s %9s %9s %9s\n", 'Span', 'Total', 'GPU busy', 'GPU gap';
for my $name (qw(frame cp encoder indirect_args drain writer after_indirect queued unsubmitted),
              '  encoder batch', '  CP only', '  neither') {
    my ($on, $off) = ($busy{$name} // 0, $gap{$name} // 0);
    printf "%-18s %9.3f %9.3f %9.3f\n", $name, $on+$off, $on, $off;
}
print "Indented rows split time with no next buffer queued. CP and encoder include waits.\n";
print "after_indirect covers the gap from an indirect sync return to the next submission or indirect sync, excluding queued work.\n";
