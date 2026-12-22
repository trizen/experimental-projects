#!/usr/bin/perl

# a(n) is the largest prime < 10^n obtained with the longest sum of consecutive primes.
# https://oeis.org/A342439
#
# K = A342440(n): longest length of consecutive primes summing to a prime < 10^n.
# First prime = A342453(n).

use 5.014;
use strict;
use warnings;

use ntheory 0.74 qw(:all);
use Math::GMPz;

prime_set_config(bigint => 'Math::GMPz');

my $MAX_N     = shift // 17;    # Increase if sufficient RAM is available (~80 MB at n=15, ~1.2 GB at n=17)
my @prime_sum = (0);
my $sieved_to = 1;

sub extend_prime_sum {
    my ($stop_cond) = @_;
    my $step = 1_000_000;

    while (!$stop_cond->()) {
        my $low  = $sieved_to + 1;
        my $high = $sieved_to + $step;

        forprimes {
            push @prime_sum, $prime_sum[-1] + $_;
        } $low, $high;

        $sieved_to = $high;
    }
}

# Largest index idx in @prime_sum such that $prime_sum[idx] < $limit
sub max_prefix_below {
    my ($limit) = @_;
    my ($lo, $hi) = (0, $#prime_sum);
    while ($lo < $hi) {
        my $mid = ($lo + $hi + 1) >> 1;
        if ($prime_sum[$mid] < $limit) {
            $lo = $mid;
        }
        else {
            $hi = $mid - 1;
        }
    }
    return $lo;
}

# Largest start index i >= 1 such that $prime_sum[i + k] - $prime_sum[i] < $limit
sub max_start_for_length {
    my ($k, $limit) = @_;
    my $max_i = $#prime_sum - $k;
    return 0 if $max_i < 1 || ($prime_sum[1 + $k] - $prime_sum[1]) >= $limit;

    my ($lo, $hi) = (1, $max_i);
    while ($lo < $hi) {
        my $mid = ($lo + $hi + 1) >> 1;
        if ($prime_sum[$mid + $k] - $prime_sum[$mid] < $limit) {
            $lo = $mid;
        }
        else {
            $hi = $mid - 1;
        }
    }
    return $lo;
}

foreach my $n (1 .. $MAX_N) {
    my $limit = powint(10, $n);

    # Promote prefix-sum accumulator to BigInt before 64-bit UV overflow (n >= 20)
    if ($n == 20 && !ref($prime_sum[-1])) {
        $prime_sum[-1] = Math::GMPz->new($prime_sum[-1]);
    }

    # 1. Ensure @prime_sum reaches at least $limit so m = max_prefix_below($limit) is exact
    extend_prime_sum(sub { $prime_sum[-1] >= $limit });

    my $m     = max_prefix_below($limit);
    my $k_max = $m;

    # 2. Find an immediate lower bound k_min within 0..$m
    my $k_min = 2;
    for (my $k = $k_max ; $k >= 2 ; --$k) {
        if ($k % 2 == 0) {
            if (is_prime($prime_sum[$k])) {
                $k_min = $k;
                last;
            }
        }
        elsif ($m >= $k + 1 && is_prime($prime_sum[$k + 1] - $prime_sum[1])) {
            $k_min = $k;
            last;
        }
    }

    # 3. Extend @prime_sum until no window of length >= $k_min can have sum < $limit
    extend_prime_sum(sub {
        $#prime_sum >= $k_min && ($prime_sum[-1] - $prime_sum[$#prime_sum - $k_min]) >= $limit;
    });

    # 4. Search lengths k from $k_max down to $k_min; first prime found is guaranteed optimal
    my ($best_k, $best_prime, $first_prime);

  LENGTH:
    for (my $k = $k_max ; $k >= $k_min ; --$k) {
        if ($k % 2 == 0) {
            # Even length >= 4: only i = 0 (starting at p_1 = 2) can yield an odd sum
            my $cand = $prime_sum[$k];
            if ($cand < $limit && is_prime($cand)) {
                ($best_k, $best_prime, $first_prime) = ($k, $cand, 2);
                last LENGTH;
            }
        }
        else {
            # Odd length >= 3: i = 0 is always even; scan i downward so largest sum wins first
            my $i_max = max_start_for_length($k, $limit);
            for (my $i = $i_max ; $i >= 1 ; --$i) {
                my $cand = $prime_sum[$i + $k] - $prime_sum[$i];
                if (is_prime($cand)) {
                    ($best_k, $best_prime, $first_prime) = ($k, $cand, $prime_sum[$i + 1] - $prime_sum[$i]);
                    last LENGTH;
                }
            }
        }
    }

    say "a($n) = $best_prime is the sum of $best_k consecutive primes with first prime = $first_prime";
}
