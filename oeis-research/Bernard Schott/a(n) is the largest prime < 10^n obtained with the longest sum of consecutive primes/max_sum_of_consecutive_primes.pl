#!/usr/bin/perl

# Arbitrary-precision O(K) sliding-window solver using Math::GMPz for:
#   a(n) = A342439(n): largest prime < 10^n as a sum of K consecutive primes
#   K    = A342440(n): maximum number of consecutive primes (>= 2)
#   A342453(n):        first prime in the sum achieving a(n)
#
# Usage: perl a342439_gmpz.pl [start_n] [end_n]

use 5.014;
use strict;
use warnings;

use Math::GMPz qw(:mpz);
use ntheory qw(is_prime forprimes);

my $START_N = shift // 1;
my $END_N   = shift // 20;

# Segmented prime generator using O(1) memory (~1.5 MB transient buffer)
sub make_prime_stream {
    my $seg_size = 2_000_000;
    my $cursor   = 1;
    my @buf      = ();
    my $idx      = 0;

    return sub {
        while ($idx >= @buf) {
            @buf = ();
            $idx = 0;
            my $low  = $cursor + 1;
            my $high = $cursor + $seg_size;
            forprimes { push @buf, $_ } $low, $high;
            $cursor = $high;
        }
        return $buf[$idx++];
    };
}

# Log-space upper bound on K_max ~ 2.2 * sqrt(10^n / (n * ln 10)) (avoids float overflow)
sub estimate_k_max {
    my ($n) = @_;
    return 64 if $n <= 3;
    my $n_ln10 = $n * log(10);
    my $log_k  = log(2.2) + 0.5 * ($n_ln10 - log($n_ln10));
    return int(exp($log_k)) + 128;
}

foreach my $n ($START_N .. $END_N) {
    my $limit = Rmpz_init();
    Rmpz_ui_pow_ui($limit, 10, $n);

    my $cap  = estimate_k_max($n) + 4;
    my $ring = "\0" x (2 * $cap);    # 2 bytes per prime gap (uint16)

    my $next_prime = make_prime_stream();

    my $t          = 1;
    my $last_p     = $next_prime->();    # p_1 = 2
    my $prefix_sum = Math::GMPz->new($last_p);
    my $odd_cand   = Rmpz_init();
    my $best_prime = Rmpz_init();

    my ($best_k, $first_prime) = (0, 0);

    # Phase A: Stream primes until P_t >= 10^n to fix K_max and initial K_min
    while ($prefix_sum < $limit) {
        my $p   = $next_prime->();
        my $gap = $p - $last_p;

        if ($t >= $cap - 2) {
            $ring .= "\0" x (2 * $cap);
            $cap *= 2;
        }
        vec($ring, $t % $cap, 16) = $gap;

        $last_p      = $p;
        $prefix_sum += $p;
        ++$t;

        if ($prefix_sum < $limit && ($t % 2 == 0)) {
            # Even length t starting at p_1 = 2
            if (is_prime($prefix_sum)) {
                ($best_k, $first_prime) = ($t, 2);
                Rmpz_set($best_prime, $prefix_sum);
            }
            # Odd length t - 1 starting at p_2 = 3
            if ($t >= 4 && ($t - 1) > $best_k) {
                Rmpz_set($odd_cand, $prefix_sum);
                $odd_cand -= 2;
                if (is_prime($odd_cand)) {
                    ($best_k, $first_prime) = ($t - 1, 3);
                    Rmpz_set($best_prime, $odd_cand);
                }
            }
        }
    }

    my $k_max       = $t - 1;
    my $max_gap_idx = $k_max;
    my $k_min       = $best_k || 2;

    # Phase B: Slide window starting at p_2 = 3 while sum of K_min primes < 10^n
    if ($k_min < $k_max) {
        my $left_idx   = 2;
        my $left_prime = 3;

        my $sum_kmin  = Rmpz_init();
        my $cand      = Rmpz_init();
        my $end_idx   = $left_idx;
        my $end_prime = $left_prime;

        for (1 .. $k_min) {
            $sum_kmin  += $end_prime;
            $end_prime += vec($ring, $end_idx % $cap, 16);
            ++$end_idx;
        }

        while ($sum_kmin < $limit) {
            # Ensure gaps up to left_idx + k_max - 1 exist in the ring buffer
            my $needed_gap_idx = $left_idx + $k_max - 1;
            while ($max_gap_idx < $needed_gap_idx) {
                my $p = $next_prime->();
                ++$max_gap_idx;
                vec($ring, $max_gap_idx % $cap, 16) = $p - $last_p;
                $last_p = $p;
            }

            # Test odd lengths from k_min up to k_max while sum < limit
            Rmpz_set($cand, $sum_kmin);
            my $cur_idx   = $end_idx;
            my $cur_prime = $end_prime;

            for (my $len = $k_min ; $len <= $k_max ; ++$len) {
                if (($len % 2 == 1) && ($len > $best_k || ($len == $best_k && $cand > $best_prime))) {
                    if (is_prime($cand)) {
                        ($best_k, $first_prime) = ($len, $left_prime);
                        Rmpz_set($best_prime, $cand);

                        # Dynamically raise k_min so subsequent windows terminate earlier
                        if ($len > $k_min) {
                            $k_min = $len;
                            Rmpz_set($sum_kmin, $cand);
                            $end_idx   = $cur_idx;
                            $end_prime = $cur_prime;
                        }
                    }
                }

                $cand += $cur_prime;
                last if $cand >= $limit;
                $cur_prime += vec($ring, $cur_idx % $cap, 16);
                ++$cur_idx;
            }

            # Advance window by 1 prime in O(1)
            $sum_kmin   -= $left_prime;
            $sum_kmin   += $end_prime;
            $left_prime += vec($ring, $left_idx % $cap, 16);
            ++$left_idx;
            $end_prime  += vec($ring, $end_idx % $cap, 16);
            ++$end_idx;
        }
    }

    say "a($n) = $best_prime is the sum of $best_k consecutive primes with first prime = $first_prime";
}
