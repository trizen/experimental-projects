#!/usr/bin/env perl

# Find the smallest Carmichael number k such that phi(k) does not divide (k - 1)^n,
# where phi is Euler's totient function (n >= 1).
#
# Patched v3 solver (fixes !$has_s hi bound, loop bounds, and hex literal warning)
# based on smallest_carmichael_phi_not_div_km1_pow_v2.pl and v1,
# originally adapted from Daniel "Trizen" Suteu's Carmichael search scripts:
#   https://github.com/trizen
#
# Exact characterization
# ----------------------
# A Carmichael number k = p_1 * ... * p_r (distinct odd primes, r >= 3,
# (p_i - 1) | (k - 1) for every i) satisfies phi(k) !| (k - 1)^n iff there
# exists a prime q such that:
#
#   v_q(phi(k)) = sum_{i=1}^r v_q(p_i - 1) >= n * v_q(k - 1) + 1.
#
# Let s = max_i v_q(p_i - 1) >= 1 and e = v_q(k - 1) >= s. Then:
#   * r >= max(3, n + 1);
#   * every prime p_i satisfies p_i != q and v_q(p_i - 1) <= s;
#   * with deficit delta(p) = s - v_q(p - 1), sum delta(p_i) <= D = r*s - n*e_min - 1,
#     and at least one prime has delta(p_i) = 0 (i.e. v_q(p_i - 1) = s);
#   * whenever e_up = floor((V + rem*s - 1) / n) bounds v_q(k - 1) from above,
#     k - 1 cannot be divisible by q^(e_up + 1).
#
# Key improvements over v1
# ------------------------
#   1. Dynamic q^(e_up + 1) prohibition:
#      - Prunes whole nodes when q^(e_up + 1) | step and m*F == 1 (mod q^(e_up + 1)).
#      - For q = 2 with 2^e_up | step, 2^(e_up+1) !| step, and 2^e_up | (m*F - 1),
#        shifts F if needed and doubles the step BEFORE testing the forced threshold
#        (even when remD > 0, halving candidates on triples like q=2, s=2).
#      - For odd q with q^e_up | step, q^(e_up+1) !| step, and q^e_up | (m*F - 1),
#        computes the exact forbidden offset t_bad (mod q) so 1/q of candidates are
#        skipped in O(1) without GMP multiplies, and uses exact cnt_eff for the
#        forced threshold.
#      - Falls back to a native modular recurrence (or GMP check) when e_up > e_min
#        and q^e_up does not yet divide step.
#   2. Stronger terminal (tail) congruences:
#      - Checks gcd(m, p - 1) == 1 before GMP multiply / Rmpz_remove / lcm.
#      - Recognizes that a_val = v_q(m2 - 1) >= s forces v_q(p_r - 1) = s even when
#        remD_last > 0 (enabling q = 2 bit-s doubling more broadly).
#      - For q = 3, a_val == s, and e_up == s, forces p_r == m2 (mod 3^(s+1)),
#        tripling the terminal progression step (or pruning 2/3 when 3^(s+1) | L2).
#      - Adds a descending cofactor u = (m2 - 1) / (p_r - 1) fallback when m2 - 1
#        exceeds 64-bit native range and the cofactor window is small.
#      - Guards 64-bit unsigned addition overflow in the native progression loop.
#   3. Unconditional F <= qmax congruence pruning (even when --force-bits=0 or
#      --force-count=0), plus remD == 0 parity checks for q = 2 before Rmpz_invert.
#   4. Zero-allocation gcd-aware min_prod_le tightening in child nodes while keeping
#      the raw monotonic break in the parent loop.
#   5. Configurable --phase1-factor, --single-bits, --cofactor-max, and --show-triples.
#
# Usage:
#   perl smallest_carmichael_phi_not_div_km1_pow_v3.pl [options] [n | n_min n_max]
#
# Options:
#   --bound=B          Restrict search to k <= B (skips Phase 1 if set)
#   --phase1-factor=N  Growth factor for Phase 1 windows (default: 10; integer >= 2)
#   --force-bits=N     Max bit length for forced cofactor factoring (default: 64; 0 disables)
#   --single-bits=N    Max bit length for single-candidate forced test (default: 64; 0 disables)
#   --force-count=N    Always factor directly when at most N candidates remain (default: 16; 0 disables)
#   --force-ratio=X    Also factor directly when candidates <= X * estimated loop size (default: 0.75)
#   --step-div=N       Use divisors(m-1) when terminal progression has >= N steps (default: 64; 0 disables)
#   --cofactor-max=N   Use non-native cofactor loop when window <= N (default: 10000; 0 disables)
#   --show-triples     Print feasible (r, q, s) triples and DP bounds to STDERR
#   --factors          Print prime factorization and violating prime q for each term
#   --verbose          Print per-triple search statistics to STDERR
#   --help             Show this help
#
# Requires Math::Prime::Util >= 0.74 (divisors($n,$limit)) and Math::GMPz.

use v5.36;
use strict;
use warnings;

use Getopt::Long qw(GetOptions);
use Time::HiRes  qw(time);

use Math::GMPz qw(:mpz);
use Math::Prime::Util 0.74 qw(:all);

# ---------------------------------------------------------------------------
# Small GMP & native helpers
# ---------------------------------------------------------------------------

sub z_from_dec ($value) {
    my $z = Rmpz_init();
    Rmpz_set_str($z, "$value", 10);
    return $z;
}

sub z_string ($z) {
    return Rmpz_get_str($z, 10);
}

sub z_is_prime ($z) {
    return is_prime(Rmpz_fits_ulong_p($z) ? Rmpz_get_ui($z) : $z);
}

sub parse_nonnegative_native ($name, $value) {
    die "$name must be a non-negative integer\n"
      if !defined($value) || $value !~ /\A\d+\z/;

    my $z = z_from_dec($value);
    die "$name is too large for a native unsigned integer\n"
      if !Rmpz_fits_ulong_p($z);

    return Rmpz_get_ui($z);
}

sub parse_positive_native ($name, $value) {
    my $v = parse_nonnegative_native($name, $value);
    die "$name must be a positive integer\n" if $v < 1;
    return $v;
}

# Exact q-adic valuation of a native unsigned integer (safe up to 64-bit).
sub vp_ui ($x, $q, $tmp, $qz) {
    if ($x <= 9007199254740991) {    # <= 2^53 - 1: division is exact in double
        my $v = 0;
        while ($x % $q == 0) {
            $x = int($x / $q);
            ++$v;
        }
        return $v;
    }
    Rmpz_set_ui($tmp, $x);
    return Rmpz_remove($tmp, $tmp, $qz);
}

# Modular inverse of a mod q (prime q, 1 <= a < q), GMP-safe for arbitrary native q.
sub mod_inv_prime ($a, $q, $tmp_a, $tmp_q, $tmp_out) {
    return 1 if $a == 1;
    Rmpz_set_ui($tmp_a, $a);
    Rmpz_set_ui($tmp_q, $q);
    Rmpz_invert($tmp_out, $tmp_a, $tmp_q)
      or die "Internal error: modular inverse mod $q failed for $a\n";
    return Rmpz_get_ui($tmp_out);
}

# Product of the first $cnt odd primes (cached in GMP objects).
my @ODD_PRIMES;
my @ODD_PREF = (Rmpz_init_set_ui(1));

sub ensure_odd_primes ($cnt) {
    my $p = @ODD_PRIMES ? $ODD_PRIMES[-1] : 2;
    while (@ODD_PRIMES < $cnt) {
        $p = next_prime($p);
        push @ODD_PRIMES, $p;
        my $z = Rmpz_init();
        Rmpz_mul_ui($z, $ODD_PREF[-1], $p);
        push @ODD_PREF, $z;
    }
    return;
}

# Exact integer comparison: is ($vtot > $n * $ev)?
sub is_violation ($vtot, $ev, $n) {
    return 0 if $vtot <= 0;
    return 1 if $ev == 0;
    return ($vtot - 1) >= $n * $ev if $n <= 0x3FFF_FFFF && $ev <= 0x3FFF_FFFF;
    return int(($vtot - 1) / $ev) >= $n;
}

# Exact upper bound on floor((v_max - 1) / n).
sub e_max_from_v ($v_max, $n) {
    return -1 if $v_max < 1;
    my $z = Rmpz_init_set_ui($v_max - 1);
    Rmpz_fdiv_q_ui($z, $z, $n);
    return Rmpz_fits_ulong_p($z) ? Rmpz_get_ui($z) : undef;
}

# Minimum q-adic valuation of k - 1 for the triple (r, q, s).
# When q = 2, s = 1, and r is even, every prime is == 3 (mod 4), so
# k == 3^r == 1 (mod 4), forcing v_2(k - 1) >= 2.
sub triple_e_min ($r, $q, $s) {
    return ($q == 2 && $s == 1 && ($r % 2) == 0) ? 2 : $s;
}

# Collect up to $need smallest odd primes p != $q with p <= $limit and v_q(p - 1) == $v.
sub collect_bucket_primes ($q, $v, $need, $limit, $out_ref) {
    return if $need <= 0;

    if ($v == 0) {
        my $cand = Rmpz_init_set_ui(3);
        while (@$out_ref < $need && Rmpz_cmp($cand, $limit) <= 0) {
            if (Rmpz_cmp_ui($cand, $q) != 0 && Rmpz_fdiv_ui($cand, $q) != 1 && z_is_prime($cand)) {
                push @$out_ref, Rmpz_init_set($cand);
            }
            Rmpz_add_ui($cand, $cand, 2);
        }
        return;
    }

    my $step = Rmpz_init();
    Rmpz_ui_pow_ui($step, $q, $v);
    Rmpz_mul_2exp($step, $step, 1) if $q != 2;    # keep p odd

    my $cand = Rmpz_init_set_ui(1);
    Rmpz_add($cand, $cand, $step);

    my $kmod = 1;
    while (@$out_ref < $need && Rmpz_cmp($cand, $limit) <= 0) {
        if ($kmod != 0 && z_is_prime($cand)) {
            push @$out_ref, Rmpz_init_set($cand);
        }
        Rmpz_add($cand, $cand, $step);
        ++$kmod;
        $kmod = 0 if $kmod == $q;
    }
    return;
}

# ---------------------------------------------------------------------------
# Exact feasibility lower bound and non-terminal sieve limit for (r, q, s)
# ---------------------------------------------------------------------------

my $MAX_DP_DEFICIT = 256;

sub triple_bounds ($n, $r, $q, $s, $B) {
    my $e_min = triple_e_min($r, $q, $s);
    my $D     = $r * $s - $n * $e_min - 1;
    return () if $D < 0;

    my $v_min   = ($q == 2) ? 1 : 0;
    my $max_del = $s - $v_min;
    my $capD    = $D < $r * $max_del ? $D : $r * $max_del;

    my $tmp = Rmpz_init();
    my $inf = Rmpz_init();
    Rmpz_add_ui($inf, $B, 1);

    # Collect bucket 0 primes (v_q(p - 1) == s; at least one is required).
    my @b0;
    collect_bucket_primes($q, $s, ($capD == 0 ? $r : 1), $B, \@b0);
    return () if !@b0;
    my $a0 = $b0[0];

    # Zero-deficit fast path: all r primes have v_q(p - 1) == s.
    if ($capD == 0) {
        return () if @b0 < $r;
        my @pref = (Rmpz_init_set_ui(1));
        for my $j (1 .. $r) {
            my $z = Rmpz_init();
            Rmpz_mul($z, $pref[$j - 1], $b0[$j - 1]);
            return () if Rmpz_cmp($z, $B) > 0;
            push @pref, $z;
        }
        my $sm = Rmpz_init_set_ui(3);
        for my $d (0 .. $r - 2) {
            Rmpz_fdiv_q($tmp, $B, $pref[$d]);
            Rmpz_root($tmp, $tmp, $r - $d);
            Rmpz_set($sm, $tmp) if Rmpz_cmp($tmp, $sm) > 0;
        }
        die "Sieve limit exceeds native unsigned integer range\n" if !Rmpz_fits_ulong_p($sm);
        return ($pref[$r], Rmpz_get_ui($sm));
    }

    # Sound non-DP fallback if capD is unusually large.
    if ($capD > $MAX_DP_DEFICIT) {
        ensure_odd_primes($r + 2);
        my @small;
        for my $op (@ODD_PRIMES) {
            next if $op == $q || Rmpz_cmp_ui($a0, $op) == 0;
            push @small, $op;
            last if @small == $r - 1;
        }
        return () if @small < $r - 1;

        my $lb = Rmpz_init_set($a0);
        for my $op (@small) {
            Rmpz_mul_ui($lb, $lb, $op);
            return () if Rmpz_cmp($lb, $B) > 0;
        }

        my @small_all;
        for my $op (@ODD_PRIMES) {
            next if $op == $q;
            push @small_all, $op;
            last if @small_all == $r - 1;
        }

        my @pref_no0 = (Rmpz_init_set_ui(1));
        my @pref_h0  = (Rmpz_init_set($inf), Rmpz_init_set($a0));
        for my $j (1 .. $r - 1) {
            my $z = Rmpz_init();
            Rmpz_mul_ui($z, $pref_no0[$j - 1], $small_all[$j - 1]);
            push @pref_no0, $z;
            if ($j >= 2) {
                my $zh = Rmpz_init();
                Rmpz_mul_ui($zh, $pref_h0[$j - 1], $small[$j - 2]);
                push @pref_h0, $zh;
            }
        }

        my $sm  = Rmpz_init_set_ui(3);
        my $hi1 = Rmpz_init();
        my $hi2 = Rmpz_init();
        for my $d (0 .. $r - 2) {
            if (Rmpz_cmp($pref_h0[$d], $B) <= 0) {
                Rmpz_fdiv_q($hi1, $B, $pref_h0[$d]);
                Rmpz_root($hi1, $hi1, $r - $d);
                Rmpz_set($sm, $hi1) if Rmpz_cmp($hi1, $sm) > 0;
            }
            if (Rmpz_cmp($pref_no0[$d], $B) <= 0) {
                Rmpz_fdiv_q($hi1, $B, $pref_no0[$d]);
                Rmpz_root($hi1, $hi1, $r - $d);

                Rmpz_mul($tmp, $pref_no0[$d], $a0);
                if (Rmpz_cmp($tmp, $B) <= 0) {
                    Rmpz_fdiv_q($hi2, $B, $tmp);
                    Rmpz_root($hi2, $hi2, $r - $d - 1);
                    Rmpz_set($hi1, $hi2) if Rmpz_cmp($hi2, $hi1) < 0;
                    Rmpz_set($sm, $hi1) if Rmpz_cmp($hi1, $sm) > 0;
                }
            }
        }
        die "Sieve limit exceeds native unsigned integer range\n" if !Rmpz_fits_ulong_p($sm);
        return ($lb, Rmpz_get_ui($sm));
    }

    # Exact 0/1 knapsack DP over deficit buckets 0 .. min(max_del, capD).
    collect_bucket_primes($q, $s, $r, $B, \@b0);
    my $d_hi = $max_del < $capD ? $max_del : $capD;

    my @dp_no0 = map { [ map { Rmpz_init_set($inf) } 0 .. $capD ] } 0 .. $r;
    my @dp_h0  = map { [ map { Rmpz_init_set($inf) } 0 .. $capD ] } 0 .. $r;
    Rmpz_set_ui($dp_no0[0][0], 1);

    for my $pr (@b0) {
        for (my $j = $r ; $j >= 1 ; --$j) {
            if (Rmpz_cmp($dp_no0[$j - 1][0], $B) <= 0) {
                Rmpz_mul($tmp, $dp_no0[$j - 1][0], $pr);
                Rmpz_set($dp_h0[$j][0], $tmp) if Rmpz_cmp($tmp, $dp_h0[$j][0]) < 0;
            }
            if (Rmpz_cmp($dp_h0[$j - 1][0], $B) <= 0) {
                Rmpz_mul($tmp, $dp_h0[$j - 1][0], $pr);
                Rmpz_set($dp_h0[$j][0], $tmp) if Rmpz_cmp($tmp, $dp_h0[$j][0]) < 0;
            }
        }
    }

    for my $del (1 .. $d_hi) {
        my $need = int($capD / $del);
        $need = $r - 1 if $need > $r - 1;
        next if $need < 1;

        my @bd;
        collect_bucket_primes($q, $s - $del, $need, $B, \@bd);
        for my $pr (@bd) {
            for (my $j = $r ; $j >= 1 ; --$j) {
                for (my $u = $capD ; $u >= $del ; --$u) {
                    if (Rmpz_cmp($dp_no0[$j - 1][$u - $del], $B) <= 0) {
                        Rmpz_mul($tmp, $dp_no0[$j - 1][$u - $del], $pr);
                        Rmpz_set($dp_no0[$j][$u], $tmp) if Rmpz_cmp($tmp, $dp_no0[$j][$u]) < 0;
                    }
                    if (Rmpz_cmp($dp_h0[$j - 1][$u - $del], $B) <= 0) {
                        Rmpz_mul($tmp, $dp_h0[$j - 1][$u - $del], $pr);
                        Rmpz_set($dp_h0[$j][$u], $tmp) if Rmpz_cmp($tmp, $dp_h0[$j][$u]) < 0;
                    }
                }
            }
        }
    }

    my $lb = Rmpz_init_set($inf);
    for my $u (0 .. $capD) {
        Rmpz_set($lb, $dp_h0[$r][$u]) if Rmpz_cmp($dp_h0[$r][$u], $lb) < 0;
    }
    return () if Rmpz_cmp($lb, $B) > 0;

    my $sm  = Rmpz_init_set_ui(3);
    my $m0  = Rmpz_init();
    my $m1  = Rmpz_init();
    my $hi1 = Rmpz_init();
    my $hi2 = Rmpz_init();

    for my $d (0 .. $r - 2) {
        Rmpz_set($m0, $inf);
        Rmpz_set($m1, $inf);
        for my $u (0 .. $capD) {
            Rmpz_set($m0, $dp_no0[$d][$u]) if Rmpz_cmp($dp_no0[$d][$u], $m0) < 0;
            Rmpz_set($m1, $dp_h0[$d][$u])  if Rmpz_cmp($dp_h0[$d][$u], $m1) < 0;
        }
        if (Rmpz_cmp($m1, $B) <= 0) {
            Rmpz_fdiv_q($hi1, $B, $m1);
            Rmpz_root($hi1, $hi1, $r - $d);
            Rmpz_set($sm, $hi1) if Rmpz_cmp($hi1, $sm) > 0;
        }
        if (Rmpz_cmp($m0, $B) <= 0) {
            Rmpz_fdiv_q($hi1, $B, $m0);
            Rmpz_root($hi1, $hi1, $r - $d);

            Rmpz_mul($tmp, $m0, $a0);
            if (Rmpz_cmp($tmp, $B) <= 0) {
                Rmpz_fdiv_q($hi2, $B, $tmp);
                Rmpz_root($hi2, $hi2, $r - $d - 1);
                Rmpz_set($hi1, $hi2) if Rmpz_cmp($hi2, $hi1) < 0;
                Rmpz_set($sm, $hi1) if Rmpz_cmp($hi1, $sm) > 0;
            }
        }
    }

    die "Sieve limit exceeds native unsigned integer range\n" if !Rmpz_fits_ulong_p($sm);
    return ($lb, Rmpz_get_ui($sm));
}

# Enumerate all feasible (r, q, s) triples for k <= $B, sorted by exact lower bound.
sub find_feasible_triples ($n, $B, $skip_ref = {}) {
    my $r_min = ($n + 1 > 3) ? $n + 1 : 3;
    my $r_max = $r_min - 1;

    while (1) {
        ensure_odd_primes($r_max + 1);
        last if Rmpz_cmp($ODD_PREF[$r_max + 1], $B) > 0;
        ++$r_max;
    }

    return [] if $r_max < $r_min;

    my $bm1   = Rmpz_init();
    my $q_lim = Rmpz_init();
    my $q_pow = Rmpz_init();
    my $shift = Rmpz_init();
    Rmpz_sub_ui($bm1, $B, 1);

    my @triples;

    for my $r ($r_min .. $r_max) {

        # Case q = 2: 2^(n * e_min + 1) <= phi(k) < k <= B.
        for (my $s = 1 ; ; ++$s) {
            my $e_min = triple_e_min($r, 2, $s);
            my $exp   = $n * $s + 1;
            last if Rmpz_sizeinbase($bm1, 2) <= $exp;

            my $D = $r * $s - $n * $e_min - 1;
            next if $D < 0;
            next if Rmpz_sizeinbase($bm1, 2) <= ($n * $e_min + 1);

            my $key = "$r,$s,2";
            next if $skip_ref->{$key};

            my ($lb, $sm) = triple_bounds($n, $r, 2, $s, $B);
            next if !defined($lb);

            push @triples, {
                r     => $r,
                q     => 2,
                s     => $s,
                e_min => $e_min,
                D     => $D,
                lb    => $lb,
                sieve => $sm,
            };
        }

        # Case odd prime q: 2^r * q^(n * s + 1) <= phi(k) < k <= B.
        Rmpz_fdiv_q_2exp($shift, $bm1, $r);
        last if Rmpz_cmp_ui($shift, 1) < 0;

        Rmpz_root($q_lim, $shift, $n + 1);
        next if Rmpz_cmp_ui($q_lim, 3) < 0;
        die "Prime q bound exceeds native unsigned integer range\n"
          if !Rmpz_fits_ulong_p($q_lim);

        my $q_max = Rmpz_get_ui($q_lim);

        for (my $q = 3 ; $q <= $q_max ; $q = next_prime($q)) {
            for (my $s = 1 ; ; ++$s) {
                Rmpz_ui_pow_ui($q_pow, $q, $n * $s + 1);
                last if Rmpz_cmp($q_pow, $shift) > 0;

                my $D = $r * $s - $n * $s - 1;
                next if $D < 0;

                my $key = "$r,$s,$q";
                next if $skip_ref->{$key};

                my ($lb, $sm) = triple_bounds($n, $r, $q, $s, $B);
                next if !defined($lb);

                push @triples, {
                    r     => $r,
                    q     => $q,
                    s     => $s,
                    e_min => $s,
                    D     => $D,
                    lb    => $lb,
                    sieve => $sm,
                };
            }
        }
    }

    @triples = sort {
        Rmpz_cmp($a->{lb}, $b->{lb})
          || $a->{r} <=> $b->{r}
          || $a->{q} <=> $b->{q}
          || $a->{s} <=> $b->{s}
    } @triples;

    return \@triples;
}

# ---------------------------------------------------------------------------
# Search a single (r, q, s) triple for the smallest qualifying k in [A, B]
# ---------------------------------------------------------------------------

sub search_triple ($n, $triple, $A_in, $B_in, $opt) {
    my ($r, $q, $s, $D, $lb, $sieve_max) =
      @{$triple}{qw(r q s D lb sieve)};
    my $e_min = $triple->{e_min} // triple_e_min($r, $q, $s);

    my $started = time();
    my $B       = Rmpz_init_set($B_in);
    my $A       = Rmpz_init_set($A_in);

    my %stats = (
        nodes          => 0,
        tails          => 0,
        tail_primes    => 0,
        forced         => 0,
        factorizations => 0,
        skipped_eup    => 0,
        pruned_congr   => 0,
        terminal       => 0,
        cofactor_loops => 0,
        elapsed        => 0,
        sieve          => $sieve_max,
    );

    return (undef, \%stats) if Rmpz_cmp($A, $B) > 0 || Rmpz_cmp($lb, $B) > 0;

    my $force_bits   = $opt->{force_bits};
    my $single_bits  = $opt->{single_bits};
    my $force_count  = $opt->{force_count};
    my $force_ratio  = $opt->{force_ratio};
    my $step_div     = $opt->{step_div};
    my $cofactor_max = $opt->{cofactor_max};
    my $force_ok     = ($force_bits > 0 && $force_count > 0) ? 1 : 0;

    my $A_matters = (Rmpz_cmp($A, $lb) > 0) ? 1 : 0;
    Rmpz_set($A, $lb) if !$A_matters;

    my $v_min   = ($q == 2) ? 1 : 0;
    my $max_del = ($D == 0) ? 0 : ($s - $v_min);

    # Lazily cached powers q^v as GMP objects (capped by log_q(B) + 1).
    my $max_v_B = int(Rmpz_sizeinbase($B, 2) / (log($q) / log(2))) + 1;
    my $qz      = Rmpz_init_set_ui($q);
    my @q_pows;
    my $get_qpow = sub ($e) {
        return undef if $e < 0 || $e > $max_v_B;
        if (!defined($q_pows[$e])) {
            my $ze = Rmpz_init();
            Rmpz_ui_pow_ui($ze, $q, $e);
            $q_pows[$e] = $ze;
        }
        return $q_pows[$e];
    };
    my $q_s    = $get_qpow->($s);
    my $q_emin = $get_qpow->($e_min);
    die "Internal error: q^e_min exceeds search bound\n" if !defined($q_emin);
    $get_qpow->($_) for 0 .. $s;

    my $sm_plus1 = Rmpz_init_set_ui($sieve_max);
    Rmpz_add_ui($sm_plus1, $sm_plus1, 1);

    my $tmp_vp = Rmpz_init();

    # Build filtered list of odd primes <= sieve_max with p != q, v_q(p-1) <= s,
    # and delta(p) = s - v_q(p-1) <= D.
    my (@P, @VP, @DEL, @P0, @NEXT_Z);
    my $raw_primes = primes(3, $sieve_max);
    for my $p (@$raw_primes) {
        next if $p == $q;
        my $v = vp_ui($p - 1, $q, $tmp_vp, $qz);
        next if $v > $s;
        my $del = $s - $v;
        next if $del > $D;

        push @NEXT_Z, scalar(@P0);
        push @P0, $p if $del == 0;
        push @P, $p;
        push @VP, $v;
        push @DEL, $del;
    }
    my $nP_real = scalar(@P);
    my $nP0     = scalar(@P0);

    # Sentinel prime strictly larger than sieve_max.
    my $sent = next_prime($sieve_max);
    while ($sent == $q || vp_ui($sent - 1, $q, $tmp_vp, $qz) > $s) {
        $sent = next_prime($sent);
    }
    push @NEXT_Z, $nP0;
    push @P, $sent;
    push @VP, $s;
    push @DEL, 0;

    my $NULL = $Math::GMPz::NULL;

    # Sound lower bound on product of $rem distinct primes from @P[$i0..] with
    # total deficit <= $remD (and >= 1 deficit-0 prime if !$has_s).
    # When $gcd_m is defined (and > 1), skips primes with gcd($gcd_m, p - 1) != 1
    # without allocating a filtered prime list.
    my $min_prod_le = sub ($i0, $rem, $remD, $has_s, $limit, $out, $gcd_m = undef) {
        my $need0 = ($rem > $remD) ? ($rem - $remD) : ($has_s ? 0 : 1);
        return 0 if $need0 > $rem;

        my $use_gcd = (defined($gcd_m) && Rmpz_cmp_ui($gcd_m, 1) > 0) ? 1 : 0;
        Rmpz_set_ui($out, 1);

        if ($max_del == 0 || $need0 == 0) {
            my $idx = $i0;
            my $got = 0;
            while ($got < $rem) {
                if ($idx < $nP_real) {
                    my $pv = $P[$idx++];
                    next if $use_gcd && Rmpz_gcd_ui($NULL, $gcd_m, $pv - 1) != 1;
                    Rmpz_mul_ui($out, $out, $pv);
                }
                else {
                    Rmpz_mul($out, $out, $sm_plus1);
                }
                return 0 if Rmpz_cmp($out, $limit) > 0;
                ++$got;
            }
            return 1;
        }

        my $z  = $NEXT_Z[$i0];
        my @used0;
        my $got0 = 0;
        while ($got0 < $need0) {
            if ($z < $nP0) {
                my $pv = $P0[$z++];
                next if $use_gcd && Rmpz_gcd_ui($NULL, $gcd_m, $pv - 1) != 1;
                push @used0, $pv;
                Rmpz_mul_ui($out, $out, $pv);
            }
            else {
                Rmpz_mul($out, $out, $sm_plus1);
            }
            return 0 if Rmpz_cmp($out, $limit) > 0;
            ++$got0;
        }

        my $rem_other = $rem - $need0;
        if ($rem_other > 0) {
            my $idx   = $i0;
            my $zp    = 0;
            my $nused = scalar(@used0);
            my $got   = 0;
            while ($got < $rem_other) {
                if ($idx < $nP_real) {
                    my $pv = $P[$idx++];
                    if ($zp < $nused && $pv == $used0[$zp]) {
                        ++$zp;
                        next;
                    }
                    next if $use_gcd && Rmpz_gcd_ui($NULL, $gcd_m, $pv - 1) != 1;
                    Rmpz_mul_ui($out, $out, $pv);
                }
                else {
                    Rmpz_mul($out, $out, $sm_plus1);
                }
                return 0 if Rmpz_cmp($out, $limit) > 0;
                ++$got;
            }
        }
        return 1;
    };

    # Per-depth state
    my @M  = map { Rmpz_init() } 0 .. $r;
    my @LL = map { Rmpz_init() } 0 .. $r;
    my @QM = map { Rmpz_init() } 0 .. $r;
    my @QN = map { Rmpz_init() } 0 .. $r;
    my @AQ = map { Rmpz_init() } 0 .. $r;
    Rmpz_set_ui($M[0], 1);
    Rmpz_set($LL[0], $q_emin);

    # Scratch GMP variables
    my ($F, $ST, $T, $T2, $T3, $Q, $N1, $N) = map { Rmpz_init() } 1 .. 8;
    my ($L2, $M2, $H, $LO, $M2M1, $TT, $NN, $LIM) = map { Rmpz_init() } 1 .. 8;
    my ($INV_A, $INV_Q, $INV_OUT, $UMIN, $UMAX, $UCUR, $PR_U) = map { Rmpz_init() } 1 .. 7;

    my @stack = (0) x $r;
    my $best  = undef;

    my $record_best = sub ($N_val, $factors_ref, $vphi, $ev) {
        $best = {
            value   => Rmpz_init_set($N_val),
            q       => $q,
            s       => $s,
            vphi    => $vphi,
            ev      => $ev,
            factors => $factors_ref,
        };
        Rmpz_sub_ui($B, $N_val, 1);
        return;
    };

    # Upper bound on the next prime p (matching triple_bounds, including the
    # !$has_s bucket-0 constraint). Clobbers scratch variables $T and $T2.
    my $calc_hi = sub ($qmax_v, $rem_v, $i0_v, $has_s_v) {
        Rmpz_root($T, $qmax_v, $rem_v);
        return undef if !Rmpz_fits_ulong_p($T);
        my $h = Rmpz_get_ui($T);

        if (!$has_s_v) {
            if ($NEXT_Z[$i0_v] < $nP0) {
                Rmpz_fdiv_q_ui($T2, $qmax_v, $P0[$NEXT_Z[$i0_v]]);
            }
            else {
                Rmpz_fdiv_q($T2, $qmax_v, $sm_plus1);
            }
            return 0 if Rmpz_cmp_ui($T2, 0) == 0;
            Rmpz_root($T2, $T2, $rem_v - 1) if $rem_v > 2;
            if (Rmpz_fits_ulong_p($T2)) {
                my $h2 = Rmpz_get_ui($T2);
                $h = $h2 if $h2 < $h;
            }
        }

        return $h;
    };

    sub ($d, $i0, $rem, $V, $usedD, $has_s) {
        ++$stats{nodes};

        my $m    = $M[$d];
        my $L    = $LL[$d];
        my $qmax = $QM[$d];
        my $qmin = $QN[$d];
        my $aq   = $AQ[$d];

        return if Rmpz_cmp($A, $B) > 0;
        return if $i0 >= $nP_real;
        Rmpz_fdiv_q($qmax, $B, $m);

        my $lo = $P[$i0];
        my $hi = $calc_hi->($qmax, $rem, $i0, $has_s);
        return if !defined($hi) || $lo > $hi;

        my $remD = $D - $usedD;

        # Exact upper bound on v_q(k - 1) at this node.
        my $v_max = $V + $rem * $s;
        my $e_up  = e_max_from_v($v_max, $n);
        return if defined($e_up) && $e_up < $e_min;

        # Necessary congruence when remaining deficit is < s:
        # every remaining prime has v_q(p - 1) >= v_all, so Q == 1 (mod q^v_all),
        # forcing m == 1 (mod q^v_all).
        if ($remD < $s) {
            my $v_all = $s - $remD;
            $v_all = $v_min if $v_all < $v_min;
            if ($v_all > 0) {
                Rmpz_sub_ui($T3, $m, 1);
                return if !Rmpz_divisible_p($T3, $q_pows[$v_all]);
            }
        }

        # When q = 2 and remD == 0, every remaining prime is == 1 + 2^s (mod 2^(s+1)),
        # so bit s of Q equals (rem & 1).
        my $q2_rem0 = ($q == 2 && $remD == 0) ? 1 : 0;
        if ($q2_rem0) {
            my $want_q = $rem & 1;
            if ($e_min >= $s + 1 && Rmpz_tstbit($m, $s) != $want_q) {
                ++$stats{pruned_congr};
                return;
            }
            if (defined($e_up) && $e_up == $s && Rmpz_tstbit($m, $s) == $want_q) {
                ++$stats{pruned_congr};
                return;
            }
        }

        # Sound gcd-aware lower bound on cofactor Q (fills $qmin when <= $qmax).
        return if !$min_prod_le->($i0, $rem, $remD, $has_s, $qmax, $qmin, $m);

        if ($A_matters) {
            Rmpz_cdiv_q($aq, $A, $m);
            if (Rmpz_cmp($aq, $qmin) > 0) {
                Rmpz_set($qmin, $aq);
                return if Rmpz_cmp($qmin, $qmax) > 0;
            }
        }

        # ---- unconditional congruence pruning & forced completion ----------
        if (Rmpz_cmp_ui($L, 1) > 0) {
            Rmpz_invert($F, $m, $L) or die "Internal error: modular inverse does not exist\n";
            Rmpz_set($ST, $L);

            # Case 0: q = 2, remD = 0 => bit s of Q is (rem & 1).
            if ($q2_rem0) {
                my $want = $rem & 1;
                if (Rmpz_tstbit($L, $s)) {
                    Rmpz_add($F, $F, $L) if Rmpz_tstbit($F, $s) != $want;
                    Rmpz_mul_2exp($ST, $L, 1);
                }
                elsif (Rmpz_tstbit($F, $s) != $want) {
                    ++$stats{pruned_congr};
                    return;
                }
            }

            # Prepare q^(e_up + 1) prohibition (k - 1 cannot be divisible by q^(e_up + 1)).
            my $q_forb = undef;
            my $q_eup  = undef;
            if (defined($e_up) && $e_up + 1 <= $max_v_B) {
                my $qf_cand = $get_qpow->($e_up + 1);
                if (defined($qf_cand) && Rmpz_cmp($qf_cand, $B) <= 0) {
                    $q_forb = $qf_cand;
                    $q_eup  = $get_qpow->($e_up);
                }
            }

            if (defined($q_forb)) {
                # Case 1: q_forb | ST => all candidates share (m*F - 1) mod q_forb.
                if (Rmpz_divisible_p($ST, $q_forb)) {
                    Rmpz_mul($T3, $m, $F);
                    Rmpz_sub_ui($T3, $T3, 1);
                    if (Rmpz_divisible_p($T3, $q_forb)) {
                        ++$stats{pruned_congr};
                        return;
                    }
                    $q_forb = undef;    # already satisfied for entire progression
                }
                # Case 2: q == 2, 2^e_up | ST, 2^e_up | (m*F - 1), 2^(e_up+1) !| ST.
                # Every second term gives m*Q == 1 (mod 2^(e_up+1)), so shift & double ST.
                elsif ($q == 2 && defined($q_eup) && Rmpz_divisible_p($ST, $q_eup)) {
                    Rmpz_mul($T3, $m, $F);
                    Rmpz_sub_ui($T3, $T3, 1);
                    if (Rmpz_divisible_p($T3, $q_eup)) {
                        Rmpz_add($F, $F, $ST) if Rmpz_divisible_p($T3, $q_forb);
                        Rmpz_mul_2exp($ST, $ST, 1);
                        $q_forb = undef;    # already satisfied for entire doubled progression
                    }
                }
            }

            # Align F to the smallest term >= qmin (unconditional pruning).
            if (Rmpz_cmp($F, $qmin) < 0) {
                Rmpz_sub($T, $qmin, $F);
                Rmpz_cdiv_q($T, $T, $ST);
                Rmpz_addmul($F, $T, $ST);
            }

            if (Rmpz_cmp($F, $qmax) > 0) {
                ++$stats{pruned_congr};
                return;
            }

            Rmpz_sub($T, $qmax, $F);
            Rmpz_fdiv_q($T, $T, $ST);

            # Case 3 (exact skip counter) for odd q when q^e_up | ST and q^e_up | (m*F - 1).
            # Case 4 (mod recurrence / GMP check) when q^e_up does not yet divide ST.
            my $skip_mode = 0;    # 0=none, 1=exact skip_k, 2=native mod, 3=GMP div
            my $skip_k    = 0;
            my ($qf_ui, $mq_mod, $ms_mod) = (0, 0, 0);

            if (defined($q_forb)) {
                Rmpz_mul($T3, $m, $F);
                Rmpz_sub_ui($T3, $T3, 1);

                if (defined($q_eup) && Rmpz_divisible_p($ST, $q_eup) && Rmpz_divisible_p($T3, $q_eup)) {
                    # u = ((m*F - 1) / q^e_up) mod q, v = ((m*ST) / q^e_up) mod q.
                    Rmpz_fdiv_q($T2, $T3, $q_eup);
                    my $u_mod = Rmpz_fdiv_ui($T2, $q);

                    Rmpz_fdiv_q($T2, $ST, $q_eup);
                    my $st_q = Rmpz_fdiv_ui($T2, $q);
                    my $m_q  = Rmpz_fdiv_ui($m, $q);
                    my $v_mod = ($st_q * $m_q) % $q;
                    # Safety against native overflow if q is unusually large:
                    if ($q > 0xFFFF_FFFF) {
                        Rmpz_mul($T2, $m, $ST);
                        Rmpz_fdiv_q($T2, $T2, $q_eup);
                        $v_mod = Rmpz_fdiv_ui($T2, $q);
                    }

                    if ($v_mod != 0) {
                        my $t_bad = 0;
                        if ($u_mod != 0) {
                            my $inv_v = mod_inv_prime($v_mod, $q, $INV_A, $INV_Q, $INV_OUT);
                            my $neg_u = $q - $u_mod;
                            if ($neg_u <= 0xFFFF_FFFF && $inv_v <= 0xFFFF_FFFF) {
                                $t_bad = ($neg_u * $inv_v) % $q;
                            }
                            else {
                                Rmpz_set_ui($INV_A, $neg_u);
                                Rmpz_mul_ui($INV_A, $INV_A, $inv_v);
                                $t_bad = Rmpz_fdiv_ui($INV_A, $q);
                            }
                        }

                        if ($t_bad == 0) {
                            Rmpz_add($F, $F, $ST);
                            if (Rmpz_cmp($F, $qmax) > 0) {
                                ++$stats{pruned_congr};
                                return;
                            }
                            Rmpz_sub($T, $qmax, $F);
                            Rmpz_fdiv_q($T, $T, $ST);
                            $skip_k = $q - 1;
                        }
                        else {
                            $skip_k = $t_bad;
                        }
                        $skip_mode = 1;
                    }
                }
                elsif (Rmpz_cmp_ui($q_forb, 0x3FFF_FFFF) <= 0) {
                    $qf_ui = Rmpz_get_ui($q_forb);
                    $mq_mod = Rmpz_fdiv_ui($T3, $qf_ui);
                    $ms_mod = (Rmpz_fdiv_ui($m, $qf_ui) * Rmpz_fdiv_ui($ST, $qf_ui)) % $qf_ui;
                    $skip_mode = 2;
                }
                else {
                    $skip_mode = 3;
                }
            }

            if (($force_ok || $single_bits > 0) && Rmpz_fits_ulong_p($T)) {
                my $cnt_raw = Rmpz_get_ui($T) + 1;
                my $cnt_eff = $cnt_raw;
                if ($skip_mode == 1 && $cnt_raw > $skip_k) {
                    my $n_bad = 1 + int(($cnt_raw - 1 - $skip_k) / $q);
                    $cnt_eff = $cnt_raw - $n_bad;
                    if ($cnt_eff == 0) {
                        ++$stats{pruned_congr};
                        return;
                    }
                }

                my $qmax_bits = Rmpz_sizeinbase($qmax, 2);
                my $do_force  = 0;

                if ($cnt_eff == 1 && $single_bits > 0 && $qmax_bits <= $single_bits) {
                    $do_force = 1;
                }
                elsif ($force_ok && $qmax_bits <= $force_bits) {
                    my $thr = $force_count;
                    if ($force_ratio > 0) {
                        my $lo_l  = $lo > 2 ? $lo : 3;
                        my $N_est = $hi > $lo ? ($hi / log($hi) - $lo / log($lo_l)) : 1;
                        $N_est = 1 if $N_est < 1;
                        my $by_cost = $force_ratio * $N_est;
                        $thr = $by_cost if $by_cost > $thr;
                    }
                    $do_force = 1 if $cnt_eff <= $thr;
                }

                if ($do_force) {
                    ++$stats{forced};
                    Rmpz_set($Q, $F);

                    while (Rmpz_cmp($Q, $qmax) <= 0) {
                        if ($skip_mode == 1) {
                            if ($skip_k == 0) {
                                ++$stats{skipped_eup};
                                $skip_k = $q - 1;
                                Rmpz_add($Q, $Q, $ST);
                                next;
                            }
                            --$skip_k;
                        }
                        elsif ($skip_mode == 2) {
                            if ($mq_mod == 0) {
                                ++$stats{skipped_eup};
                                Rmpz_add($Q, $Q, $ST);
                                $mq_mod += $ms_mod;
                                $mq_mod -= $qf_ui if $mq_mod >= $qf_ui;
                                next;
                            }
                        }
                        elsif ($skip_mode == 3) {
                            Rmpz_mul($N, $m, $Q);
                            Rmpz_sub_ui($N1, $N, 1);
                            if (Rmpz_divisible_p($N1, $q_forb)) {
                                ++$stats{skipped_eup};
                                Rmpz_add($Q, $Q, $ST);
                                next;
                            }
                        }

                        ++$stats{factorizations};
                        my $qs = Rmpz_fits_ulong_p($Q) ? Rmpz_get_ui($Q) : Rmpz_get_str($Q, 10);

                        if (is_rough($qs, $lo) and is_almost_prime($rem, $qs)) {
                            my @f = factor_exp($qs);
                            if (@f == $rem && $f[0][0] >= $lo) {
                                my $ok   = 1;
                                my $vtot = $V;
                                Rmpz_mul($N, $m, $Q);
                                Rmpz_sub_ui($N1, $N, 1);

                                for my $pe (@f) {
                                    my ($pf, $pe_exp) = @$pe;
                                    if ($pe_exp != 1) { $ok = 0; last }
                                    Rmpz_set_str($T3, "$pf", 10);
                                    Rmpz_sub_ui($T3, $T3, 1);
                                    if (!Rmpz_divisible_p($N1, $T3)) { $ok = 0; last }
                                    $vtot += Rmpz_remove($T2, $T3, $qz);
                                }

                                if ($ok) {
                                    my $ev = Rmpz_remove($T3, $N1, $qz);
                                    if (is_violation($vtot, $ev, $n)) {
                                        my @fac = (@stack[0 .. $d - 1], map { "$_->[0]" } @f);
                                        $record_best->($N, \@fac, $vtot, $ev);
                                        return;
                                    }
                                }
                            }
                        }

                        Rmpz_add($Q, $Q, $ST);
                        if ($skip_mode == 2) {
                            $mq_mod += $ms_mod;
                            $mq_mod -= $qf_ui if $mq_mod >= $qf_ui;
                        }
                    }
                    return;
                }
            }
        }

        # ---- ordinary recursion -------------------------------------------
        if ($rem > 2) {
            my $child_m   = $M[$d + 1];
            my $child_lcm = $LL[$d + 1];

            for (my $i = $i0 ; $i < $nP_real ; ++$i) {
                my $p = $P[$i];
                last if $p > $hi;

                my $dp = $DEL[$i];
                next if $dp > $remD;

                # Raw monotonic lower bound allows immediate break when delta = 0.
                if ($dp == 0) {
                    Rmpz_fdiv_q_ui($LIM, $qmax, $p);
                    last if !$min_prod_le->($i + 1, $rem - 1, $remD, 1, $LIM, $T2);
                }

                my $pm1 = $p - 1;
                next if Rmpz_gcd_ui($NULL, $m, $pm1) != 1;

                Rmpz_lcm_ui($child_lcm, $L, $pm1);
                next if Rmpz_cmp($child_lcm, $B) >= 0;

                my $new_remD = $remD - $dp;
                Rmpz_mul_ui($child_m, $m, $p);

                # If all deficit is exhausted, every remaining prime has v_q(p-1) = s,
                # so child_m == 1 (mod q^s).
                if ($new_remD == 0) {
                    Rmpz_sub_ui($T3, $child_m, 1);
                    next if !Rmpz_divisible_p($T3, $q_s);
                }

                $stack[$d] = $p;
                __SUB__->($d + 1, $i + 1, $rem - 1, $V + $VP[$i], $usedD + $dp, $has_s || ($dp == 0));

                return if Rmpz_cmp($A, $B) > 0;
                Rmpz_fdiv_q($qmax, $B, $m);
                $hi = $calc_hi->($qmax, $rem, $i0, $has_s);
                last if !defined($hi) || $p > $hi;
            }
            return;
        }

        # ---- tail: two primes left, p and terminal prime p_r --------------
        ++$stats{tails};

        my $i;
        for ($i = $i0 ; $i < $nP_real ; ++$i) {
            my $p = $P[$i];
            last if $p > $hi;

            my $dp = $DEL[$i];
            next if $dp > $remD;

            my $remD_last  = $remD - $dp;
            my $has_s_last = $has_s || ($dp == 0);
            my $v_req      = $has_s_last ? ($s - $remD_last) : $s;
            $v_req = $v_min if $v_req < $v_min;

            my $vp_p   = $VP[$i];
            my $v_max2 = $V + $vp_p + $s;
            my $e_up2  = e_max_from_v($v_max2, $n);
            next if defined($e_up2) && $e_up2 < $e_min;

            # Check gcd(m, p - 1) == 1 before GMP mul/remove/lcm.
            my $pm1 = $p - 1;
            next if Rmpz_gcd_ui($NULL, $m, $pm1) != 1;

            Rmpz_mul_ui($M2, $m, $p);
            Rmpz_sub_ui($M2M1, $M2, 1);

            next if $v_req > 0 && !Rmpz_divisible_p($M2M1, $q_pows[$v_req]);

            # Inspect a_val = v_q(m2 - 1):
            #   * if a_val < s, then q^s | (m2*p_r - 1) forces v_q(p_r - 1) = a_val;
            #   * if a_val >= s, then q^s | (m2*p_r - 1) forces v_q(p_r - 1) = s
            #     even when remD_last > 0!
            my $a_val = Rmpz_remove($T3, $M2M1, $qz);
            next if $a_val < $v_req;
            if ($a_val < $s) {
                my $e_forced = e_max_from_v($V + $vp_p + $a_val, $n);
                next if defined($e_forced) && $e_forced < $e_min;
            }
            elsif ($q == 2 && $a_val == $s && defined($e_up2) && $e_up2 == $s) {
                next;
            }

            Rmpz_lcm_ui($L2, $L, $pm1);
            Rmpz_invert($TT, $M2, $L2) or next;
            Rmpz_set($ST, $L2);

            # Stronger terminal congruences when v_q(p_r - 1) == s is forced.
            if ($q == 2 && ($remD_last == 0 || $a_val >= $s)) {
                if (Rmpz_tstbit($L2, $s)) {
                    Rmpz_add($TT, $TT, $L2) if !Rmpz_tstbit($TT, $s);
                    Rmpz_mul_2exp($ST, $L2, 1);
                }
                else {
                    next if !Rmpz_tstbit($TT, $s);
                }
            }
            elsif (   $q == 3
                && $a_val == $s
                && defined($e_up2)
                && $e_up2 == $s
                && $s + 1 <= $max_v_B)
            {
                # m2 = 1 + u*3^s, p_r = 1 + w*3^s (u, w in {1, 2});
                # u + w != 0 (mod 3) uniquely forces w = u => p_r == m2 (mod 3^(s+1)).
                my $qs1 = $get_qpow->($s + 1);
                if (defined($qs1) && Rmpz_cmp($qs1, $B) <= 0) {
                    if (Rmpz_divisible_p($ST, $qs1)) {
                        Rmpz_sub($T2, $TT, $M2);
                        next if !Rmpz_divisible_p($T2, $qs1);
                    }
                    else {
                        my $found = 0;
                        for (0 .. 2) {
                            Rmpz_sub($T2, $TT, $M2);
                            if (Rmpz_divisible_p($T2, $qs1)) {
                                $found = 1;
                                last;
                            }
                            Rmpz_add($TT, $TT, $ST);
                        }
                        next if !$found;
                        Rmpz_mul_ui($ST, $ST, 3);
                    }
                }
            }

            # Optional q^(e_up2 + 1) prohibition on the terminal prime.
            my $q_forb_t = undef;
            if (defined($e_up2) && $e_up2 + 1 <= $max_v_B) {
                my $qf_cand = $get_qpow->($e_up2 + 1);
                if (defined($qf_cand) && Rmpz_cmp($qf_cand, $B) <= 0) {
                    if (Rmpz_divisible_p($ST, $qf_cand)) {
                        Rmpz_mul($T2, $M2, $TT);
                        Rmpz_sub_ui($T2, $T2, 1);
                        next if Rmpz_divisible_p($T2, $qf_cand);
                    }
                    else {
                        $q_forb_t = $qf_cand;
                    }
                }
            }

            Rmpz_fdiv_q_ui($H, $qmax, $p);
            next if Rmpz_cmp($TT, $H) > 0;

            # Single candidate in window.
            Rmpz_add($T2, $TT, $ST);
            if (Rmpz_cmp($T2, $H) > 0) {
                next if Rmpz_cmp_ui($TT, $p + 1) <= 0;
                Rmpz_sub_ui($T2, $TT, 1);
                next if !Rmpz_divisible_p($M2M1, $T2);
                Rmpz_mul($NN, $M2, $TT);
                next if Rmpz_cmp($NN, $A) < 0 || Rmpz_cmp($NN, $B) > 0;
                Rmpz_sub_ui($N1, $NN, 1);
                if (defined($q_forb_t) && Rmpz_divisible_p($N1, $q_forb_t)) {
                    ++$stats{skipped_eup};
                    next;
                }
                if (z_is_prime($TT)) {
                    ++$stats{terminal};
                    my $vpr = Rmpz_remove($T3, $T2, $qz);
                    my $ev  = Rmpz_remove($T3, $N1, $qz);
                    my $vt  = $V + $vp_p + $vpr;
                    if (is_violation($vt, $ev, $n)) {
                        my @fac = (@stack[0 .. $d - 1], $p, z_string($TT));
                        $record_best->($NN, \@fac, $vt, $ev);
                        return if Rmpz_cmp($A, $B) > 0;
                        Rmpz_fdiv_q($qmax, $B, $m);
                        $hi = $calc_hi->($qmax, 2, $i0, $has_s);
                        last if !defined($hi) || $p > $hi;
                    }
                }
                next;
            }

            # Multiple candidates: (p_r - 1) is a proper divisor of even m2 - 1.
            Rmpz_add_ui($T2, $M2, 1);
            Rmpz_fdiv_q_2exp($T2, $T2, 1);
            Rmpz_set($H, $T2) if Rmpz_cmp($T2, $H) < 0;

            Rmpz_set_ui($LO, $p + 2);
            if ($A_matters) {
                Rmpz_cdiv_q_ui($T2, $aq, $p);
                Rmpz_set($LO, $T2) if Rmpz_cmp($T2, $LO) > 0;
            }

            if (Rmpz_cmp($TT, $LO) < 0) {
                Rmpz_sub($T2, $LO, $TT);
                Rmpz_cdiv_q($T2, $T2, $ST);
                Rmpz_addmul($TT, $T2, $ST);
            }
            next if Rmpz_cmp($TT, $H) > 0;

            Rmpz_sub($T2, $H, $TT);
            Rmpz_fdiv_q($T2, $T2, $ST);

            my $native = Rmpz_fits_ulong_p($M2M1)
              && Rmpz_fits_ulong_p($H)
              && Rmpz_fits_ulong_p($ST);

            # Many steps, native range: enumerate divisors of m2 - 1 up to H - 1.
            if (   $native
                && $step_div > 0
                && Rmpz_fits_ulong_p($T2)
                && Rmpz_get_ui($T2) >= $step_div)
            {
                my $Hn = Rmpz_get_ui($H);
                my $Tn = Rmpz_get_ui($TT);
                my $Sn = Rmpz_get_ui($ST);

                foreach my $dv (divisors(Rmpz_get_ui($M2M1), $Hn - 1)) {
                    my $p4 = $dv + 1;
                    next if $p4 < $Tn;
                    last if $p4 > $Hn;
                    if (($p4 - $Tn) % $Sn == 0) {
                        Rmpz_mul_ui($NN, $M2, $p4);
                        last if Rmpz_cmp($NN, $B) > 0;
                        Rmpz_sub_ui($N1, $NN, 1);
                        if (defined($q_forb_t) && Rmpz_divisible_p($N1, $q_forb_t)) {
                            ++$stats{skipped_eup};
                            next;
                        }
                        if (is_prime($p4)) {
                            ++$stats{terminal};
                            my $vpr = vp_ui($dv, $q, $T2, $qz);
                            my $ev  = Rmpz_remove($T3, $N1, $qz);
                            my $vt  = $V + $vp_p + $vpr;
                            if (is_violation($vt, $ev, $n)) {
                                my @fac = (@stack[0 .. $d - 1], $p, $p4);
                                $record_best->($NN, \@fac, $vt, $ev);
                                return if Rmpz_cmp($A, $B) > 0;
                                Rmpz_fdiv_q($qmax, $B, $m);
                                $hi = $calc_hi->($qmax, 2, $i0, $has_s) // 0;
                                last;
                            }
                        }
                    }
                }
                last if $p > $hi;
                next;
            }

            # Few steps, native arithmetic (with 64-bit UV addition overflow guard).
            if ($native) {
                my ($tn, $hn, $sn, $mn) =
                  (Rmpz_get_ui($TT), Rmpz_get_ui($H), Rmpz_get_ui($ST), Rmpz_get_ui($M2M1));
                while ($tn <= $hn) {
                    if ($mn % ($tn - 1) == 0) {
                        Rmpz_mul_ui($NN, $M2, $tn);
                        last if Rmpz_cmp($NN, $B) > 0;
                        Rmpz_sub_ui($N1, $NN, 1);
                        if (defined($q_forb_t) && Rmpz_divisible_p($N1, $q_forb_t)) {
                            ++$stats{skipped_eup};
                        }
                        elsif (is_prime($tn)) {
                            ++$stats{terminal};
                            my $vpr = vp_ui($tn - 1, $q, $T2, $qz);
                            my $ev  = Rmpz_remove($T3, $N1, $qz);
                            my $vt  = $V + $vp_p + $vpr;
                            if (is_violation($vt, $ev, $n)) {
                                my @fac = (@stack[0 .. $d - 1], $p, $tn);
                                $record_best->($NN, \@fac, $vt, $ev);
                                return if Rmpz_cmp($A, $B) > 0;
                                Rmpz_fdiv_q($qmax, $B, $m);
                                $hi = $calc_hi->($qmax, 2, $i0, $has_s) // 0;
                                last;
                            }
                        }
                    }
                    last if $sn > $hn - $tn;
                    $tn += $sn;
                }
                last if $p > $hi;
                next;
            }

            # Non-native cofactor fallback: if u = (m2 - 1)/(p_r - 1) spans a small window,
            # iterate u downward (giving strictly ascending p_r).
            if ($cofactor_max > 0) {
                Rmpz_sub_ui($T3, $H, 1);
                Rmpz_cdiv_q($UMIN, $M2M1, $T3);
                Rmpz_set_ui($UMIN, 2) if Rmpz_cmp_ui($UMIN, 2) < 0;

                Rmpz_sub_ui($T3, $LO, 1);
                Rmpz_fdiv_q($UMAX, $M2M1, $T3);

                if (Rmpz_cmp($UMIN, $UMAX) <= 0) {
                    Rmpz_sub($T3, $UMAX, $UMIN);
                    if (   Rmpz_fits_ulong_p($T3)
                        && Rmpz_get_ui($T3) <= $cofactor_max
                        && Rmpz_cmp($T3, $T2) < 0)
                    {
                        ++$stats{cofactor_loops};
                        Rmpz_set($UCUR, $UMAX);
                        while (Rmpz_cmp($UCUR, $UMIN) >= 0) {
                            if (Rmpz_divisible_p($M2M1, $UCUR)) {
                                Rmpz_fdiv_q($PR_U, $M2M1, $UCUR);
                                Rmpz_add_ui($PR_U, $PR_U, 1);
                                if (   Rmpz_cmp($PR_U, $TT) >= 0
                                    && Rmpz_cmp($PR_U, $H) <= 0)
                                {
                                    Rmpz_sub($T3, $PR_U, $TT);
                                    if (Rmpz_divisible_p($T3, $ST)) {
                                        Rmpz_mul($NN, $M2, $PR_U);
                                        last if Rmpz_cmp($NN, $B) > 0;
                                        Rmpz_sub_ui($N1, $NN, 1);
                                        if (defined($q_forb_t) && Rmpz_divisible_p($N1, $q_forb_t)) {
                                            ++$stats{skipped_eup};
                                        }
                                        elsif (z_is_prime($PR_U)) {
                                            ++$stats{terminal};
                                            Rmpz_sub_ui($T3, $PR_U, 1);
                                            my $vpr = Rmpz_remove($T3, $T3, $qz);
                                            my $ev  = Rmpz_remove($T3, $N1, $qz);
                                            my $vt  = $V + $vp_p + $vpr;
                                            if (is_violation($vt, $ev, $n)) {
                                                my @fac = (@stack[0 .. $d - 1], $p, z_string($PR_U));
                                                $record_best->($NN, \@fac, $vt, $ev);
                                                return if Rmpz_cmp($A, $B) > 0;
                                                Rmpz_fdiv_q($qmax, $B, $m);
                                                $hi = $calc_hi->($qmax, 2, $i0, $has_s) // 0;
                                                last;
                                            }
                                        }
                                    }
                                }
                            }
                            Rmpz_sub_ui($UCUR, $UCUR, 1);
                        }
                        last if $p > $hi;
                        next;
                    }
                }
            }

            # GMP progression fallback.
            while (Rmpz_cmp($TT, $H) <= 0) {
                Rmpz_sub_ui($T2, $TT, 1);
                if (Rmpz_divisible_p($M2M1, $T2)) {
                    Rmpz_mul($NN, $M2, $TT);
                    last if Rmpz_cmp($NN, $B) > 0;
                    Rmpz_sub_ui($N1, $NN, 1);
                    if (defined($q_forb_t) && Rmpz_divisible_p($N1, $q_forb_t)) {
                        ++$stats{skipped_eup};
                    }
                    elsif (z_is_prime($TT)) {
                        ++$stats{terminal};
                        my $vpr = Rmpz_remove($T3, $T2, $qz);
                        my $ev  = Rmpz_remove($T3, $N1, $qz);
                        my $vt  = $V + $vp_p + $vpr;
                        if (is_violation($vt, $ev, $n)) {
                            my @fac = (@stack[0 .. $d - 1], $p, z_string($TT));
                            $record_best->($NN, \@fac, $vt, $ev);
                            return if Rmpz_cmp($A, $B) > 0;
                            Rmpz_fdiv_q($qmax, $B, $m);
                            $hi = $calc_hi->($qmax, 2, $i0, $has_s) // 0;
                            last;
                        }
                    }
                }
                Rmpz_add($TT, $TT, $ST);
            }
            last if $p > $hi;
        }

        $stats{tail_primes} += $i - $i0;
        return;
      }
      ->(0, 0, $r, 0, 0, 0);

    $stats{elapsed} = time() - $started;
    return ($best, \%stats);
}

# ---------------------------------------------------------------------------
# Phase 1 + Phase 2 solver for a single exponent n >= 1
# ---------------------------------------------------------------------------

sub min_zero_deficit_product ($r, $q) {
    my @b0;
    my $big = z_from_dec('1' . ('0' x 500));
    while (@b0 < $r) {
        @b0 = ();
        collect_bucket_primes($q, 1, $r, $big, \@b0);
        Rmpz_mul($big, $big, $big) if @b0 < $r;
    }
    my $prod = Rmpz_init_set_ui(1);
    Rmpz_mul($prod, $prod, $_) for @b0;
    return $prod;
}

sub log_triple_stats ($phase, $n, $t, $best_res, $st) {
    my $best_s = $best_res ? z_string($best_res->{value}) : 'none';
    printf STDERR
      "[%s] n=%d r=%d q=%d s=%d D=%d sieve=%d nodes=%d tails=%d tail_primes=%d forced=%d fact=%d skip_eup=%d prune_c=%d cof=%d term=%d best=%s time=%.3f s\n",
      $phase, $n, $t->{r}, $t->{q}, $t->{s}, $t->{D},
      $st->{sieve}, $st->{nodes}, $st->{tails}, $st->{tail_primes},
      $st->{forced}, $st->{factorizations}, $st->{skipped_eup},
      $st->{pruned_congr}, $st->{cofactor_loops}, $st->{terminal},
      $best_s, $st->{elapsed};
    return;
}

sub solve_for_n ($n, %opt) {
    my $started       = time();
    my $verbose       = $opt{verbose} // 0;
    my $show_triples  = $opt{show_triples} // 0;
    my $bound_str     = $opt{bound};
    my $phase1_factor = $opt{phase1_factor} // 10;

    my $best     = undef;
    my $search_B = undef;
    my %done;

    my ($total_triples, $total_nodes, $total_forced, $total_skipped) = (0, 0, 0, 0);

    # Phase 1: if no explicit --bound, grow B across the sparsest triples:
    # (r_min, 3, 1), plus (r_min, 2, 1) when n is even.
    if (!defined($bound_str)) {
        my $r_min = ($n + 1 > 3) ? $n + 1 : 3;
        my @p1_triples = ({ r => $r_min, q => 3, s => 1, e_min => 1, D => $r_min - $n - 1 });
        if ($n % 2 == 0) {
            push @p1_triples, { r => $r_min, q => 2, s => 1, e_min => 1, D => $r_min - $n - 1 };
        }
        $_->{min_p} = min_zero_deficit_product($r_min, $_->{q}) for @p1_triples;
        @p1_triples = sort { Rmpz_cmp($a->{min_p}, $b->{min_p}) } @p1_triples;

        my $cur_B  = Rmpz_init_set_ui(1000);
        my $min_p1 = $p1_triples[0]{min_p};
        while (Rmpz_cmp($cur_B, $min_p1) < 0) {
            Rmpz_mul_ui($cur_B, $cur_B, $phase1_factor);
        }
        Rmpz_mul_ui($cur_B, $cur_B, $phase1_factor);

        my $prev_B = Rmpz_init_set_ui(0);
        my $win_A  = Rmpz_init();
        my $win_B  = Rmpz_init();

        while (!defined($best)) {
            Rmpz_add_ui($win_A, $prev_B, 1);

            for my $pt (@p1_triples) {
                if (defined($best)) {
                    Rmpz_sub_ui($win_B, $best->{value}, 1);
                    last if Rmpz_cmp($win_A, $win_B) > 0;
                }
                else {
                    Rmpz_set($win_B, $cur_B);
                }

                my ($lb, $sm) = triple_bounds($n, $pt->{r}, $pt->{q}, $pt->{s}, $win_B);
                next if !defined($lb);

                my $t = {
                    %$pt,
                    lb    => $lb,
                    sieve => $sm,
                };
                my ($res, $st) = search_triple($n, $t, $win_A, $win_B, \%opt);
                ++$total_triples;
                $total_nodes   += $st->{nodes};
                $total_forced  += $st->{forced};
                $total_skipped += $st->{skipped_eup};
                log_triple_stats('phase1', $n, $t, $res, $st) if $verbose;

                if (defined($res)) {
                    $best = $res if !defined($best) || Rmpz_cmp($res->{value}, $best->{value}) < 0;
                }
            }

            Rmpz_set($prev_B, $cur_B);
            Rmpz_mul_ui($cur_B, $cur_B, $phase1_factor) if !defined($best);
        }

        for my $pt (@p1_triples) {
            $done{"$pt->{r},$pt->{s},$pt->{q}"} = 1;
        }

        $search_B = Rmpz_init();
        Rmpz_sub_ui($search_B, $best->{value}, 1);
    }
    else {
        $search_B = z_from_dec($bound_str);
    }

    # Phase 2: prove exact minimality over every remaining feasible (r, q, s) triple.
    my $triples = find_feasible_triples($n, $search_B, \%done);
    if ($show_triples || $verbose) {
        printf STDERR "[triples] n=%d B=%s count=%d\n", $n, z_string($search_B), scalar(@$triples);
        if ($show_triples) {
            for my $t (@$triples) {
                printf STDERR "  r=%d q=%d s=%d e_min=%d D=%d sieve=%d lb=%s\n",
                  $t->{r}, $t->{q}, $t->{s}, $t->{e_min}, $t->{D}, $t->{sieve}, z_string($t->{lb});
            }
        }
    }

    my $win_A = Rmpz_init_set_ui(1);

    for my $t (@$triples) {
        last if Rmpz_cmp_ui($search_B, 1) < 0;
        next if Rmpz_cmp($t->{lb}, $search_B) > 0;

        my ($res, $st) = search_triple($n, $t, $win_A, $search_B, \%opt);
        ++$total_triples;
        $total_nodes   += $st->{nodes};
        $total_forced  += $st->{forced};
        $total_skipped += $st->{skipped_eup};
        log_triple_stats('phase2', $n, $t, $res, $st) if $verbose;

        if (defined($res)) {
            if (!defined($best) || Rmpz_cmp($res->{value}, $best->{value}) < 0) {
                $best = $res;
                Rmpz_sub_ui($search_B, $best->{value}, 1);
            }
        }
    }

    if ($verbose) {
        my $elapsed = time() - $started;
        my $ans     = defined($best) ? z_string($best->{value}) : 'none';
        printf STDERR
          "[summary] n=%d ans=%s triples=%d nodes=%d forced=%d skip_eup=%d total_time=%.3f s\n",
          $n, $ans, $total_triples, $total_nodes, $total_forced, $total_skipped, $elapsed;
    }

    return $best;
}

# ---------------------------------------------------------------------------
# Command-line interface
# ---------------------------------------------------------------------------

sub usage () {
    print <<'USAGE';
Usage:
  perl smallest_carmichael_phi_not_div_km1_pow_v3.pl [options] [n | n_min n_max]

Find the smallest Carmichael number k such that phi(k) does not divide (k - 1)^n,
where phi is Euler's totient function (n >= 1).

With no positional arguments, computes terms for n = 1 .. 10.

Options:
  --bound=B          Restrict search to k <= B (skips Phase 1 if set)
  --phase1-factor=N  Growth factor for Phase 1 windows (default: 10; integer >= 2)
  --force-bits=N     Max bit length for forced cofactor factoring (default: 64; 0 disables)
  --single-bits=N    Max bit length for single-candidate forced test (default: 64; 0 disables)
  --force-count=N    Always factor directly when at most N candidates remain (default: 16; 0 disables)
  --force-ratio=X    Also factor directly when candidates <= X * estimated loop size (default: 0.75)
  --step-div=N       Use divisors(m-1) when terminal progression has >= N steps (default: 64; 0 disables)
  --cofactor-max=N   Use non-native cofactor loop when window <= N (default: 10000; 0 disables)
  --show-triples     Print feasible (r, q, s) triples and DP bounds to STDERR
  --factors          Print prime factorization and violating prime q for each term
  --verbose          Print per-triple search statistics to STDERR
  --help             Show this help
USAGE
}

my $bound         = undef;
my $phase1_factor = 10;
my $force_bits    = 64;
my $single_bits   = 64;
my $force_count   = 16;
my $force_ratio   = 0.75;
my $step_div      = 64;
my $cofactor_max  = 10000;
my $show_triples  = 0;
my $show_fact     = 0;
my $verbose       = 0;
my $help          = 0;

GetOptions(
    'bound=s'         => \$bound,
    'phase1-factor=s' => \$phase1_factor,
    'force-bits=s'    => \$force_bits,
    'single-bits=s'   => \$single_bits,
    'force-count=s'   => \$force_count,
    'force-ratio=s'   => \$force_ratio,
    'step-div=s'      => \$step_div,
    'cofactor-max=s'  => \$cofactor_max,
    'show-triples!'   => \$show_triples,
    'factors!'        => \$show_fact,
    'verbose!'        => \$verbose,
    'help|h'          => \$help,
) or die "Try --help for usage.\n";

if ($help) {
    usage();
    exit 0;
}

if (defined($bound)) {
    die "--bound must be a positive decimal integer\n"
      if $bound !~ /\A\d+\z/;
    my $bz = z_from_dec($bound);
    die "--bound must be a positive decimal integer\n"
      if Rmpz_cmp_ui($bz, 1) < 0;
}

$phase1_factor = parse_positive_native('--phase1-factor', $phase1_factor);
die "--phase1-factor must be >= 2\n" if $phase1_factor < 2;
$force_bits    = parse_nonnegative_native('--force-bits',   $force_bits);
$single_bits   = parse_nonnegative_native('--single-bits',  $single_bits);
$force_count   = parse_nonnegative_native('--force-count',  $force_count);
$step_div      = parse_nonnegative_native('--step-div',     $step_div);
$cofactor_max  = parse_nonnegative_native('--cofactor-max', $cofactor_max);
die "--force-ratio must be a non-negative number\n"
  if $force_ratio !~ /\A\d+(?:\.\d+)?\z/;

my ($n_min, $n_max);
if (@ARGV == 0) {
    ($n_min, $n_max) = (1, 20);
}
elsif (@ARGV == 1) {
    $n_min = $n_max = parse_positive_native('n', $ARGV[0]);
}
elsif (@ARGV == 2) {
    $n_min = parse_positive_native('n_min', $ARGV[0]);
    $n_max = parse_positive_native('n_max', $ARGV[1]);
    die "n_min must be <= n_max\n" if $n_min > $n_max;
}
else {
    die "Expected 0, 1, or 2 positional arguments: [n | n_min n_max]\n";
}

for my $n ($n_min .. $n_max) {
    my $res = solve_for_n(
        $n,
        bound         => $bound,
        phase1_factor => $phase1_factor,
        force_bits    => $force_bits,
        single_bits   => $single_bits,
        force_count   => $force_count,
        force_ratio   => $force_ratio,
        step_div      => $step_div,
        cofactor_max  => $cofactor_max,
        show_triples  => $show_triples,
        verbose       => $verbose,
    );

    if (!defined($res)) {
        say "a($n) = none (<= $bound)";
        next;
    }

    my $val_str = z_string($res->{value});
    if ($show_fact) {
        my $fac_str = join(' * ', @{$res->{factors}});
        say "a($n) = $val_str = $fac_str  [q=$res->{q}, s=$res->{s}, v_q(phi)=$res->{vphi}, v_q(k-1)=$res->{ev}]";
    }
    else {
        say "a($n) = $val_str";
    }
}
