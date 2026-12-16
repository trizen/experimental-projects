#!/usr/bin/perl

# a(n) is the largest prime < 10^n obtained with the longest sum of consecutive primes (OEIS A342439)
# k(n) is the longest length of consecutive primes summing to a prime < 10^n (OEIS A342440)

use 5.010;
use strict;
use warnings;
use ntheory qw(:all);

foreach my $n (1 .. 19) {
    my $limit = powint(10, $n);

    # 1. Find the maximum possible length k starting from p_1 = 2 where sum < limit
    my $k   = 0;
    my $sum = 0;
    my $p   = 2;

    while (1) {
        my $next_sum = $sum + $p;
        last if $next_sum >= $limit;
        $sum = $next_sum;
        $k++;
        $p = next_prime($p);
    }

    my $max_prime  = 0;
    my $best_k     = 0;
    my $best_start = 0;

    # 2. Decrease k until we find at least one prime sum < limit
    while ($k >= 2) {
        if ($k % 2 == 0) {
            # If k is even, only the window starting at 2 can sum to an odd number
            if (is_prime($sum)) {
                $max_prime  = $sum;
                $best_k     = $k;
                $best_start = 2;
                last;
            }
        }
        else {
            # If k is odd, starting at 2 gives an even sum (> 2), so start at p_2 = 3
            my $left_p  = 3;
            my $right_p = $p; # ($k + 1)-th prime
            my $win_sum = $sum - 2 + $right_p;

            while ($win_sum < $limit) {
                if (is_prime($win_sum)) {
                    # Since win_sum strictly increases as we slide right,
                    # the last valid prime found in this loop is the maximum.
                    $max_prime  = $win_sum;
                    $best_k     = $k;
                    $best_start = $left_p;
                }

                # Slide window right by 1 prime: any k consecutive odd primes have an odd sum
                $right_p  = next_prime($right_p);
                $win_sum += $right_p - $left_p;
                $left_p   = next_prime($left_p);
            }

            last if $max_prime > 0;
        }

        # Shrink the base window (which always starts at 2) by dropping its last prime
        $p   = prev_prime($p);
        $sum -= $p;
        $k--;
    }

    say "$n $max_prime is the sum of $best_k consecutive primes with first prime = $best_start";
}

