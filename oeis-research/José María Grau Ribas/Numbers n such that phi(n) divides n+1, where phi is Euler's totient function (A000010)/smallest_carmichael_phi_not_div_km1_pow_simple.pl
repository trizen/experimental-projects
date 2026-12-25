#!/usr/bin/env perl

# Daniel Suteu (with assistance from Google Gemini)
# Date: 25 December 2026
# https://oeis.org/A207080

# OEIS A207080: Smallest Carmichael number k such that phi(k) does not divide
# (k - 1)^n, where phi is Euler's totient function (n >= 1).
#
# Mathematical characterization
# ---------------------------
# By Korselt's criterion, an integer k is a Carmichael number iff it is a
# product of r >= 3 distinct odd primes k = p_1 * ... * p_r with
# (p_i - 1) | (k - 1) for every i. Since phi(k) = prod_{i=1}^r (p_i - 1),
# we have phi(k) !| (k - 1)^n iff there exists a prime q such that:
#
#     v_q(phi(k)) = sum_{i=1}^r v_q(p_i - 1) > n * v_q(k - 1),
#
# where v_q(x) is the q-adic valuation (largest t with q^t | x).
#
# Fixing a violating prime q, let s = max_i v_q(p_i - 1) >= 1, let
# e = v_q(k - 1), and let v_min = 1 for q = 2 (since every p_i is odd) or 0
# for odd q. Then the triple (r, q, s) satisfies:
#
#   1. Disjointness: p_i != q for all i, because some p_j has
#      q | (p_j - 1) | (k - 1), so q cannot divide k.
#   2. Additive structure in 1 + q^s Z / q^(s+1) Z ~= (Z/qZ, +):
#      since 2s >= s + 1 for every s >= 1,
#          (1 + a*q^s)(1 + b*q^s) == 1 + (a + b)*q^s (mod q^(s+1)).
#      In particular, when q = 2, s = 1, and r is even, every p_i == 3 (mod 4),
#      so k == 1 + r*2 == 1 (mod 4), forcing e >= e_min = 2 (otherwise e_min = s).
#   3. Factor count: n*s + 1 <= v_q(phi(k)) <= r*s implies r >= max(3, n + 1).
#   4. Deficit budget: setting delta(p) = s - v_q(p - 1) in [0, s - v_min],
#      at least one factor has delta(p_i) = 0 and
#          sum_{i=1}^r delta(p_i) <= D = min(r*s - n*e_min - 1, r*(s - v_min)).
#   5. Dynamic valuation ceiling: given accumulated valuation V and `rem`
#      primes remaining, v_q(phi(k)) <= V + rem*s, so
#          e <= e_max = floor((V + rem*s - 1) / n),
#      which forbids q^(e_max + 1) | (k - 1).
#   6. Exact terminal valuation: writing k = m_2 * p_r with p_r the last prime,
#      Korselt forces v_q(k - 1) >= s and v_q(p_r - 1) <= s, which uniquely forces
#          v_q(p_r - 1) = min(v_q(m_2 - 1), s).
#      Moreover, when v_q(m_2 - 1) = s and e_max = s, writing
#      m_2 == 1 + u*q^s and p_r == 1 + w*q^s (mod q^(s+1)) with u, w in {1..q-1},
#      we need u + w != 0 (mod q), leaving 0 choices for q = 2 (impossible)
#      and the unique lift p_r == m_2 (mod 3^(s+1)) for q = 3.
#   7. Size bounds from phi(k) < k <= B:
#        q = 2:  2^(n*e_min + 1) <= B - 1,
#        odd q:  2^r * q^(n*s + 1) <= B - 1.
#
# Search algorithm
# ----------------
# For each n >= 1, the solver finds the provably smallest k in two phases:
#   * Phase 1 (upper bound): expands bound windows on the sparsest triple
#     (r_min, q = 3, s = 1) — plus (r_min, q = 2, s = 1) whenever r_min is odd,
#     where r_min = max(3, n + 1) — until a qualifying k is found.
#   * Phase 2 (minimality proof): sets B = best - 1 and searches all remaining
#     feasible (r, q, s) triples with lower bound <= B, sorted by ascending
#     lower bound, tightening B whenever a smaller qualifying k is found.
#
# For each triple (r, q, s) and bound B:
#   * triple_bounds() runs a unified 0/1 knapsack DP over deficit buckets
#     (state: [has_deficit_0][count][deficit] -> min product) to obtain an
#     exact lower bound on k and maximum non-terminal prime p_{r-1} to sieve.
#   * search_triple() performs depth-first branch-and-bound on the prefix
#     m = p_1 * ... * p_d and L = lcm(q^e_min, p_1 - 1, ..., p_d - 1), enforcing
#     gcd(m, p - 1) = 1, q-adic congruence constraints lifted modulo q^(s+1),
#     q^(e_max + 1) non-divisibility, and direct factoring of the cofactor
#     Q = k / m == m^(-1) (mod L) when few <= 64-bit candidates remain.
#   * With two primes (p, p_r) left, Korselt reduces to (p_r - 1) | (m*p - 1),
#     p_r == (m*p)^(-1) (mod L_2), and p_r <= (m*p + 1) / 2. The tail either
#     scans divisors(m*p - 1) (many native steps) or walks the progression.
#
# Requires Perl 5.36+, Math::GMPz, and Math::Prime::Util >= 0.74.

use v5.36;

use Math::GMPz qw(:mpz);
use Math::Prime::Util 0.74 qw(:all);

# ---------------------------------------------------------------------------
# Pure GMP and number-theory primitives
# ---------------------------------------------------------------------------

sub is_big_prime ($z) {
    return is_prime(Rmpz_fits_ulong_p($z) ? Rmpz_get_ui($z) : $z);
}

sub q_valuation_ui ($x, $q_gmp, $tmp) {
    Rmpz_set_ui($tmp, $x);
    return Rmpz_remove($tmp, $tmp, $q_gmp);
}

# Exact test for n * v_q(k - 1) < v_q(phi(k)).
sub is_violation ($phi_val, $km1_val, $n) {
    return 0 if $phi_val <= 0;
    return 1 if $km1_val == 0;
    my $rhs = Rmpz_init_set_ui($km1_val);
    Rmpz_mul_ui($rhs, $rhs, $n);
    return Rmpz_cmp_ui($rhs, $phi_val) < 0;
}

# Exact floor((max_phi_val - 1) / n), bounding v_q(k - 1) from above.
sub max_km1_valuation ($max_phi_val, $n) {
    return -1 if $max_phi_val < 1;
    my $q = Rmpz_init_set_ui($max_phi_val - 1);
    Rmpz_fdiv_q_ui($q, $q, $n);
    return Rmpz_fits_ulong_p($q) ? Rmpz_get_ui($q) : undef;
}

# Minimum possible v_q(k - 1) from the additive group 1 + q^s Z / q^(s+1) Z.
sub min_km1_valuation ($num_factors, $q, $max_val) {
    return ($q == 2 && $max_val == 1 && ($num_factors % 2) == 0) ? 2 : $max_val;
}

# Append up to $need smallest odd primes p != $q with v_q(p - 1) == $val
# (and p <= $limit when $limit is defined).
sub collect_primes_with_val ($q, $val, $need, $limit, $out_ref) {
    return if $need <= 0;
    my $within = sub ($z) { !defined($limit) || Rmpz_cmp($z, $limit) <= 0 };

    if ($val == 0) {
        my $cand = Rmpz_init_set_ui(3);
        while (@$out_ref < $need && $within->($cand)) {
            if (Rmpz_cmp_ui($cand, $q) != 0 && Rmpz_fdiv_ui($cand, $q) != 1 && is_big_prime($cand)) {
                push @$out_ref, Rmpz_init_set($cand);
            }
            Rmpz_add_ui($cand, $cand, 2);
        }
        return;
    }

    # Step by 2*q^val for odd q (or 2^val for q = 2) so cand = 1 + t*step is odd;
    # then v_q(cand - 1) == val iff q does not divide t.
    my $step = Rmpz_init();
    Rmpz_ui_pow_ui($step, $q, $val);
    Rmpz_mul_2exp($step, $step, 1) if $q != 2;

    my $cand = Rmpz_init_set_ui(1);
    Rmpz_add($cand, $cand, $step);

    my $t_mod_q = 1;
    while (@$out_ref < $need && $within->($cand)) {
        push @$out_ref, Rmpz_init_set($cand) if $t_mod_q != 0 && is_big_prime($cand);
        Rmpz_add($cand, $cand, $step);
        ++$t_mod_q;
        $t_mod_q = 0 if $t_mod_q == $q;
    }
    return;
}

# Hensel-style lift of x == $first (mod $step) to x == $target (mod $mod),
# assuming $mod = q^t with q^(t-1) | $step and $first == $target (mod q^(t-1)).
# Returns 0 if the refined progression is empty, 1 otherwise.
sub refine_progression ($first, $step, $target, $q, $mod, $tmp) {
    if (Rmpz_divisible_p($step, $mod)) {
        Rmpz_sub($tmp, $first, $target);
        return Rmpz_divisible_p($tmp, $mod) ? 1 : 0;
    }
    for (1 .. $q) {
        Rmpz_sub($tmp, $first, $target);
        if (Rmpz_divisible_p($tmp, $mod)) {
            Rmpz_mul_ui($step, $step, $q);
            return 1;
        }
        Rmpz_add($first, $first, $step);
    }
    return 0;
}

# ---------------------------------------------------------------------------
# Triple feasibility, knapsack DP lower bounds, and sieve limit
# ---------------------------------------------------------------------------

sub triple_bounds ($n, $num_factors, $q, $max_val, $max_deficit, $bound, $max_dp_deficit) {
    my $min_val           = ($q == 2) ? 1 : 0;
    my $max_prime_deficit = $max_val - $min_val;
    my $cap_deficit       = $max_deficit;
    my $need_b0           = $cap_deficit > $max_dp_deficit ? 1 : $num_factors;

    my @bucket0;
    collect_primes_with_val($q, $max_val, $need_b0, $bound, \@bucket0);
    return () if !@bucket0;
    my $min_b0 = $bucket0[0];

    my $tmp       = Rmpz_init();
    my $inf       = Rmpz_init();
    my $sieve_max = Rmpz_init_set_ui(3);
    my ($hi1, $hi2) = (Rmpz_init(), Rmpz_init());
    Rmpz_add_ui($inf, $bound, 1);

    # For depth d (rem = r - d >= 2 primes remaining), bound the smallest remaining prime.
    # Without a deficit-0 prime yet, at least one remaining prime is >= min_b0.
    my $update_sieve_max = sub ($min_without, $min_with, $rem) {
        if (Rmpz_cmp($min_with, $bound) <= 0) {
            Rmpz_fdiv_q($hi1, $bound, $min_with);
            Rmpz_root($hi1, $hi1, $rem);
            Rmpz_set($sieve_max, $hi1) if Rmpz_cmp($hi1, $sieve_max) > 0;
        }
        if (Rmpz_cmp($min_without, $bound) <= 0) {
            Rmpz_fdiv_q($hi1, $bound, $min_without);
            Rmpz_root($hi1, $hi1, $rem);

            Rmpz_mul($tmp, $min_without, $min_b0);
            if (Rmpz_cmp($tmp, $bound) <= 0) {
                Rmpz_fdiv_q($hi2, $bound, $tmp);
                Rmpz_root($hi2, $hi2, $rem - 1);
                Rmpz_set($hi1, $hi2) if Rmpz_cmp($hi2, $hi1) < 0;
                Rmpz_set($sieve_max, $hi1) if Rmpz_cmp($hi1, $sieve_max) > 0;
            }
        }
    };

    # Sound non-DP fallback if the deficit dimension is unusually large.
    if ($cap_deficit > $max_dp_deficit) {
        my (@small_excl, @small_all);
        for (my $p = 3 ; @small_excl < $num_factors - 1 || @small_all < $num_factors - 1 ; $p = next_prime($p)) {
            next if $p == $q;
            push @small_all, $p if @small_all < $num_factors - 1;
            push @small_excl, $p if @small_excl < $num_factors - 1 && Rmpz_cmp_ui($min_b0, $p) != 0;
        }

        my $lower_bound = Rmpz_init_set($min_b0);
        for my $p (@small_excl) {
            Rmpz_mul_ui($lower_bound, $lower_bound, $p);
            return () if Rmpz_cmp($lower_bound, $bound) > 0;
        }

        my @pref_without = (Rmpz_init_set_ui(1));
        my @pref_with    = (Rmpz_init_set($inf), Rmpz_init_set($min_b0));
        for my $j (1 .. $num_factors - 1) {
            my $p_no = Rmpz_init();
            Rmpz_mul_ui($p_no, $pref_without[$j - 1], $small_all[$j - 1]);
            push @pref_without, $p_no;
            if ($j >= 2) {
                my $p_yes = Rmpz_init();
                Rmpz_mul_ui($p_yes, $pref_with[$j - 1], $small_excl[$j - 2]);
                push @pref_with, $p_yes;
            }
        }

        $update_sieve_max->($pref_without[$_], $pref_with[$_], $num_factors - $_)
          for 0 .. $num_factors - 2;

        die "Sieve limit exceeds native unsigned integer range\n" if !Rmpz_fits_ulong_p($sieve_max);
        return ($lower_bound, Rmpz_get_ui($sieve_max));
    }

    # Exact 0/1 knapsack DP (also handles cap_deficit == 0 directly):
    # dp[has_b0][count][deficit] = min product of `count` distinct primes <= bound.
    my @dp = map {
        [ map { [ map { Rmpz_init_set($inf) } 0 .. $cap_deficit ] } 0 .. $num_factors ]
    } 0 .. 1;
    Rmpz_set_ui($dp[0][0][0], 1);

    my $relax_min = sub ($prev, $prime, $cell) {
        return if Rmpz_cmp($prev, $bound) > 0;
        Rmpz_mul($tmp, $prev, $prime);
        Rmpz_set($cell, $tmp) if Rmpz_cmp($tmp, $cell) < 0;
    };

    # Process deficit-0 primes first (while only deficit == 0 cells are reachable),
    # iterating count and deficit downward so each prime is used at most once.
    for my $prime (@bucket0) {
        for (my $j = $num_factors ; $j >= 1 ; --$j) {
            $relax_min->($dp[0][$j - 1][0], $prime, $dp[1][$j][0]);
            $relax_min->($dp[1][$j - 1][0], $prime, $dp[1][$j][0]);
        }
    }

    my $max_bucket_deficit = $max_prime_deficit < $cap_deficit ? $max_prime_deficit : $cap_deficit;
    for my $deficit (1 .. $max_bucket_deficit) {
        my $need = int($cap_deficit / $deficit);
        $need = $num_factors - 1 if $need > $num_factors - 1;
        next if $need < 1;

        my @bucket;
        collect_primes_with_val($q, $max_val - $deficit, $need, $bound, \@bucket);
        for my $prime (@bucket) {
            for (my $j = $num_factors ; $j >= 1 ; --$j) {
                for (my $u = $cap_deficit ; $u >= $deficit ; --$u) {
                    for my $has_b0 (0, 1) {
                        $relax_min->($dp[$has_b0][$j - 1][$u - $deficit], $prime, $dp[$has_b0][$j][$u]);
                    }
                }
            }
        }
    }

    my $lower_bound = Rmpz_init_set($inf);
    for my $u (0 .. $cap_deficit) {
        Rmpz_set($lower_bound, $dp[1][$num_factors][$u])
          if Rmpz_cmp($dp[1][$num_factors][$u], $lower_bound) < 0;
    }
    return () if Rmpz_cmp($lower_bound, $bound) > 0;

    my ($min_without, $min_with) = (Rmpz_init(), Rmpz_init());
    for my $d (0 .. $num_factors - 2) {
        Rmpz_set($min_without, $inf);
        Rmpz_set($min_with, $inf);
        for my $u (0 .. $cap_deficit) {
            Rmpz_set($min_without, $dp[0][$d][$u]) if Rmpz_cmp($dp[0][$d][$u], $min_without) < 0;
            Rmpz_set($min_with, $dp[1][$d][$u])    if Rmpz_cmp($dp[1][$d][$u], $min_with) < 0;
        }
        $update_sieve_max->($min_without, $min_with, $num_factors - $d);
    }

    die "Sieve limit exceeds native unsigned integer range\n" if !Rmpz_fits_ulong_p($sieve_max);
    return ($lower_bound, Rmpz_get_ui($sieve_max));
}

sub make_triple ($n, $num_factors, $q, $max_val, $bound, $skip_ref, $max_dp_deficit) {
    return undef if $skip_ref->{"$num_factors,$max_val,$q"};

    my $min_e       = min_km1_valuation($num_factors, $q, $max_val);
    my $raw_deficit = $num_factors * $max_val - $n * $min_e - 1;
    return undef if $raw_deficit < 0;

    if ($q == 2) {
        my $bound_m1 = Rmpz_init();
        Rmpz_sub_ui($bound_m1, $bound, 1);
        return undef if Rmpz_sizeinbase($bound_m1, 2) <= $n * $min_e + 1;
    }

    my $min_val     = ($q == 2) ? 1 : 0;
    my $max_cap     = $num_factors * ($max_val - $min_val);
    my $max_deficit = $raw_deficit < $max_cap ? $raw_deficit : $max_cap;

    my ($lb, $sieve_max) = triple_bounds($n, $num_factors, $q, $max_val, $max_deficit, $bound, $max_dp_deficit);
    return undef if !defined($lb);

    return {
        num_factors => $num_factors,
        q           => $q,
        max_val     => $max_val,
        min_e       => $min_e,
        max_deficit => $max_deficit,
        lower_bound => $lb,
        sieve_max   => $sieve_max,
    };
}

sub find_feasible_triples ($n, $bound, $skip_ref, $max_dp_deficit) {
    my $r_min = ($n + 1 > 3) ? $n + 1 : 3;

    # Compute largest r such that the product of the first r odd primes <= bound.
    my $prod  = Rmpz_init_set_ui(1);
    my $p     = 2;
    my $r_max = 0;
    while (1) {
        $p = next_prime($p);
        Rmpz_mul_ui($prod, $prod, $p);
        last if Rmpz_cmp($prod, $bound) > 0;
        ++$r_max;
    }
    return [] if $r_max < $r_min;

    my ($bound_m1, $q_limit, $q_pow, $shifted) = map { Rmpz_init() } 1 .. 4;
    Rmpz_sub_ui($bound_m1, $bound, 1);

    my @triples;
    for my $r ($r_min .. $r_max) {
        for (my $s = 1 ; ; ++$s) {
            last if Rmpz_sizeinbase($bound_m1, 2) <= $n * $s + 1;
            my $t = make_triple($n, $r, 2, $s, $bound, $skip_ref, $max_dp_deficit);
            push @triples, $t if defined($t);
        }

        Rmpz_fdiv_q_2exp($shifted, $bound_m1, $r);
        last if Rmpz_cmp_ui($shifted, 1) < 0;

        Rmpz_root($q_limit, $shifted, $n + 1);
        next if Rmpz_cmp_ui($q_limit, 3) < 0;
        die "Prime q bound exceeds native unsigned integer range\n" if !Rmpz_fits_ulong_p($q_limit);

        my $q_max = Rmpz_get_ui($q_limit);
        for (my $q = 3 ; $q <= $q_max ; $q = next_prime($q)) {
            for (my $s = 1 ; ; ++$s) {
                Rmpz_ui_pow_ui($q_pow, $q, $n * $s + 1);
                last if Rmpz_cmp($q_pow, $shifted) > 0;
                my $t = make_triple($n, $r, $q, $s, $bound, $skip_ref, $max_dp_deficit);
                push @triples, $t if defined($t);
            }
        }
    }

    @triples = sort {
        Rmpz_cmp($a->{lower_bound}, $b->{lower_bound})
          || $a->{num_factors} <=> $b->{num_factors}
          || $a->{q} <=> $b->{q}
          || $a->{max_val} <=> $b->{max_val}
    } @triples;

    return \@triples;
}

# ---------------------------------------------------------------------------
# Branch-and-bound search for a single (r, q, s) triple in [low_in, high_in]
# ---------------------------------------------------------------------------

sub search_triple ($n, $triple, $low_in, $high_in, $cfg) {
    my ($num_factors, $q, $max_val, $min_e, $max_deficit, $triple_lb, $sieve_max) =
      @{$triple}{qw(num_factors q max_val min_e max_deficit lower_bound sieve_max)};

    my $low_bound   = Rmpz_init_set($low_in);
    my $upper_bound = Rmpz_init_set($high_in);
    return undef if Rmpz_cmp($low_bound, $upper_bound) > 0 || Rmpz_cmp($triple_lb, $upper_bound) > 0;

    my $use_low_bound = Rmpz_cmp($low_bound, $triple_lb) > 0 ? 1 : 0;
    Rmpz_set($low_bound, $triple_lb) if !$use_low_bound;

    my $min_val = ($q == 2) ? 1 : 0;

    # Lazily cached powers of q up to log_q(upper_bound) + 2.
    my $max_exp = int(Rmpz_sizeinbase($upper_bound, 2) / (log($q) / log(2))) + 2;
    my $q_gmp   = Rmpz_init_set_ui($q);
    my @q_pows;
    my $get_q_pow = sub ($exp) {
        return undef if $exp < 0 || $exp > $max_exp;
        if (!defined($q_pows[$exp])) {
            my $pow = Rmpz_init();
            Rmpz_ui_pow_ui($pow, $q, $exp);
            $q_pows[$exp] = $pow;
        }
        return $q_pows[$exp];
    };
    $get_q_pow->($_) for 0 .. $max_val;
    my $q_max_val = $q_pows[$max_val];
    my $q_min_e   = $get_q_pow->($min_e)
      or die "Internal error: q^min_e exceeds search bound\n";

    my $sieve_plus_1 = Rmpz_init_set_ui($sieve_max);
    Rmpz_add_ui($sieve_plus_1, $sieve_plus_1, 1);

    # Sieve and classify odd primes p <= sieve_max with p != q, v_q(p-1) <= s, delta(p) <= D.
    my (@primes, @prime_vals, @prime_deficits, @max_val_primes, @next_max_val_idx);
    my $gcd_tmp = Rmpz_init();
    for my $p (@{ primes(3, $sieve_max) }) {
        next if $p == $q;
        my $val = q_valuation_ui($p - 1, $q_gmp, $gcd_tmp);
        next if $val > $max_val;
        my $deficit = $max_val - $val;
        next if $deficit > $max_deficit;

        push @next_max_val_idx, scalar(@max_val_primes);
        push @max_val_primes, $p if $deficit == 0;
        push @primes, $p;
        push @prime_vals, $val;
        push @prime_deficits, $deficit;
    }
    my $num_primes         = scalar(@primes);
    my $num_max_val_primes = scalar(@max_val_primes);

    # True if the minimum product of $rem distinct primes from @primes[$start_idx..]
    # within deficit budget $rem_deficit (and coprime p - 1 to $prefix_gcd) is <= $limit.
    my $min_product_le = sub ($start_idx, $rem, $rem_deficit, $has_max_val, $limit, $out, $prefix_gcd = undef) {
        my $need_max = ($rem > $rem_deficit) ? ($rem - $rem_deficit) : ($has_max_val ? 0 : 1);
        return 0 if $need_max > $rem;

        my $use_gcd = (defined($prefix_gcd) && Rmpz_cmp_ui($prefix_gcd, 1) > 0) ? 1 : 0;
        Rmpz_set_ui($out, 1);

        my $z_idx = $next_max_val_idx[$start_idx] // $num_max_val_primes;
        my @used_max;
        for (1 .. $need_max) {
            my $picked = 0;
            while ($z_idx < $num_max_val_primes) {
                my $p = $max_val_primes[$z_idx++];
                next if $use_gcd && Rmpz_gcd_ui($gcd_tmp, $prefix_gcd, $p - 1) != 1;
                push @used_max, $p;
                Rmpz_mul_ui($out, $out, $p);
                $picked = 1;
                last;
            }
            Rmpz_mul($out, $out, $sieve_plus_1) if !$picked;
            return 0 if Rmpz_cmp($out, $limit) > 0;
        }

        my ($idx, $used_pos, $num_used) = ($start_idx, 0, scalar(@used_max));
        for (1 .. $rem - $need_max) {
            my $picked = 0;
            while ($idx < $num_primes) {
                my $p = $primes[$idx++];
                if ($used_pos < $num_used && $p == $used_max[$used_pos]) {
                    ++$used_pos;
                    next;
                }
                next if $use_gcd && Rmpz_gcd_ui($gcd_tmp, $prefix_gcd, $p - 1) != 1;
                Rmpz_mul_ui($out, $out, $p);
                $picked = 1;
                last;
            }
            Rmpz_mul($out, $out, $sieve_plus_1) if !$picked;
            return 0 if Rmpz_cmp($out, $limit) > 0;
        }
        return 1;
    };

    my @prefix_at = map { Rmpz_init() } 0 .. $num_factors;
    my @lcm_at    = map { Rmpz_init() } 0 .. $num_factors;
    my @qmax_at   = map { Rmpz_init() } 0 .. $num_factors;
    my @qmin_at   = map { Rmpz_init() } 0 .. $num_factors;
    my @low_q_at  = map { Rmpz_init() } 0 .. $num_factors;
    Rmpz_set_ui($prefix_at[0], 1);
    Rmpz_set($lcm_at[0], $q_min_e);

    my ($first_q, $step, $target, $tmp, $tmp2, $tmp3, $cand_q, $km1, $cand_k) = map { Rmpz_init() } 1 .. 9;
    my ($lcm2, $prefix2, $m2_minus_1, $first_p, $high_p, $low_p, $cand_k_tail, $limit_q) = map { Rmpz_init() } 1 .. 8;

    my $best = undef;
    my $record_best = sub ($val) {
        $best = Rmpz_init_set($val);
        Rmpz_sub_ui($upper_bound, $val, 1);
        return;
    };

    my $calc_hi = sub ($qmax_val, $rem_val, $start_idx, $has_max_val) {
        Rmpz_root($tmp, $qmax_val, $rem_val);
        return undef if !Rmpz_fits_ulong_p($tmp);
        my $hi = Rmpz_get_ui($tmp);

        if (!$has_max_val) {
            if ($next_max_val_idx[$start_idx] < $num_max_val_primes) {
                Rmpz_fdiv_q_ui($tmp2, $qmax_val, $max_val_primes[$next_max_val_idx[$start_idx]]);
            }
            else {
                Rmpz_fdiv_q($tmp2, $qmax_val, $sieve_plus_1);
            }
            return 0 if Rmpz_cmp_ui($tmp2, 0) == 0;
            Rmpz_root($tmp2, $tmp2, $rem_val - 1) if $rem_val > 2;
            if (Rmpz_fits_ulong_p($tmp2)) {
                my $hi2 = Rmpz_get_ui($tmp2);
                $hi = $hi2 if $hi2 < $hi;
            }
        }
        return $hi;
    };

    sub ($depth, $start_idx, $rem, $phi_val, $used_deficit, $has_max_val) {
        return if Rmpz_cmp($low_bound, $upper_bound) > 0 || $start_idx >= $num_primes;

        my $prefix = $prefix_at[$depth];
        my $lcm    = $lcm_at[$depth];
        my $qmax   = $qmax_at[$depth];
        my $qmin   = $qmin_at[$depth];
        my $low_q  = $low_q_at[$depth];

        Rmpz_fdiv_q($qmax, $upper_bound, $prefix);
        my $lo = $primes[$start_idx];
        my $hi = $calc_hi->($qmax, $rem, $start_idx, $has_max_val);
        return if !defined($hi) || $lo > $hi;

        my $rem_deficit = $max_deficit - $used_deficit;
        my $max_e       = max_km1_valuation($phi_val + $rem * $max_val, $n);
        return if defined($max_e) && $max_e < $min_e;

        # Every remaining prime satisfies p == 1 (mod q^v_all), forcing prefix == 1 (mod q^v_all).
        if ($rem_deficit < $max_val) {
            my $v_all = $max_val - $rem_deficit;
            $v_all = $min_val if $v_all < $min_val;
            if ($v_all > 0) {
                Rmpz_sub_ui($tmp3, $prefix, 1);
                return if !Rmpz_divisible_p($tmp3, $q_pows[$v_all]);
            }
        }

        # For q = 2 and rem_deficit = 0, every remaining prime is == 1 + 2^s (mod 2^(s+1)),
        # so Q == 1 + (rem & 1)*2^s (mod 2^(s+1)) and bit_s(k) = bit_s(prefix) xor (rem & 1).
        my $q2_zero_deficit = ($q == 2 && $rem_deficit == 0) ? 1 : 0;
        if ($q2_zero_deficit) {
            my $want_q = $rem & 1;
            return if $min_e > $max_val && Rmpz_tstbit($prefix, $max_val) != $want_q;
            return if defined($max_e) && $max_e == $max_val && Rmpz_tstbit($prefix, $max_val) == $want_q;
        }

        return if !$min_product_le->($start_idx, $rem, $rem_deficit, $has_max_val, $qmax, $qmin, $prefix);

        if ($use_low_bound) {
            Rmpz_cdiv_q($low_q, $low_bound, $prefix);
            if (Rmpz_cmp($low_q, $qmin) > 0) {
                Rmpz_set($qmin, $low_q);
                return if Rmpz_cmp($qmin, $qmax) > 0;
            }
        }

        # Build the congruence progression Q == first_q (mod step) for cofactor Q = k / prefix.
        Rmpz_invert($first_q, $prefix, $lcm)
          or die "Internal error: modular inverse does not exist\n";
        Rmpz_set($step, $lcm);

        if ($q2_zero_deficit) {
            Rmpz_set_ui($target, 1);
            Rmpz_add($target, $target, $q_max_val) if $rem & 1;
            if (defined(my $q_s1 = $get_q_pow->($max_val + 1))) {
                return if !refine_progression($first_q, $step, $target, 2, $q_s1, $tmp3);
            }
        }

        # Forbid q^(max_e + 1) | (prefix * Q - 1).
        if (defined($max_e) && defined(my $q_forb = $get_q_pow->($max_e + 1))) {
            if (Rmpz_cmp($q_forb, $upper_bound) <= 0) {
                if (Rmpz_divisible_p($step, $q_forb)) {
                    Rmpz_mul($tmp3, $prefix, $first_q);
                    Rmpz_sub_ui($tmp3, $tmp3, 1);
                    return if Rmpz_divisible_p($tmp3, $q_forb);
                }
                elsif ($q == 2) {
                    my $q_eup = $get_q_pow->($max_e);
                    if (defined($q_eup) && Rmpz_divisible_p($step, $q_eup)) {
                        Rmpz_mul($tmp3, $prefix, $first_q);
                        Rmpz_sub_ui($tmp3, $tmp3, 1);
                        if (Rmpz_divisible_p($tmp3, $q_eup)) {
                            Rmpz_add($first_q, $first_q, $step) if Rmpz_divisible_p($tmp3, $q_forb);
                            Rmpz_mul_2exp($step, $step, 1);
                        }
                    }
                }
            }
        }

        if (Rmpz_cmp($first_q, $qmin) < 0) {
            Rmpz_sub($tmp, $qmin, $first_q);
            Rmpz_cdiv_q($tmp, $tmp, $step);
            Rmpz_addmul($first_q, $tmp, $step);
        }
        return if Rmpz_cmp($first_q, $qmax) > 0;

        # Factor candidate cofactors directly when few <= force_bits values remain.
        if (Rmpz_sizeinbase($qmax, 2) <= $cfg->{force_bits}) {
            Rmpz_sub($tmp, $qmax, $first_q);
            Rmpz_fdiv_q($tmp, $tmp, $step);

            my $est_primes = $hi > $lo ? ($hi / log($hi) - $lo / log($lo)) : 1;
            $est_primes = 1 if $est_primes < 1;
            my $ratio_thr = $cfg->{force_ratio} * $est_primes;
            my $threshold = $ratio_thr > $cfg->{force_count} ? $ratio_thr : $cfg->{force_count};

            if ($threshold >= 1 && Rmpz_cmp_ui($tmp, int($threshold) - 1) <= 0) {
                Rmpz_set($cand_q, $first_q);
                while (Rmpz_cmp($cand_q, $qmax) <= 0) {
                    my $qs = Rmpz_fits_ulong_p($cand_q) ? Rmpz_get_ui($cand_q) : Rmpz_get_str($cand_q, 10);
                    if (is_rough($qs, $lo) && is_almost_prime($rem, $qs)) {
                        my @factors = factor_exp($qs);
                        if (@factors == $rem && $factors[0][0] >= $lo) {
                            my $ok      = 1;
                            my $total_v = $phi_val;
                            Rmpz_mul($cand_k, $prefix, $cand_q);
                            Rmpz_sub_ui($km1, $cand_k, 1);

                            for my $pe (@factors) {
                                my ($pf, $exp) = @$pe;
                                if ($exp != 1) { $ok = 0; last }
                                Rmpz_set_str($tmp3, "$pf", 10);
                                Rmpz_sub_ui($tmp3, $tmp3, 1);
                                if (!Rmpz_divisible_p($km1, $tmp3)) { $ok = 0; last }
                                $total_v += Rmpz_remove($tmp2, $tmp3, $q_gmp);
                            }

                            if ($ok && is_violation($total_v, Rmpz_remove($tmp3, $km1, $q_gmp), $n)) {
                                $record_best->($cand_k);
                                return;
                            }
                        }
                    }
                    Rmpz_add($cand_q, $cand_q, $step);
                }
                return;
            }
        }

        # Recursive branching when more than two primes remain.
        if ($rem > 2) {
            my $child_prefix = $prefix_at[$depth + 1];
            my $child_lcm    = $lcm_at[$depth + 1];

            for (my $i = $start_idx ; $i < $num_primes ; ++$i) {
                my $p = $primes[$i];
                last if $p > $hi;

                my $dp = $prime_deficits[$i];
                next if $dp > $rem_deficit;

                # When dp = 0, remaining lower bounds increase monotonically with i.
                if ($dp == 0) {
                    Rmpz_fdiv_q_ui($limit_q, $qmax, $p);
                    last if !$min_product_le->($i + 1, $rem - 1, $rem_deficit, 1, $limit_q, $tmp2);
                }

                my $pm1 = $p - 1;
                next if Rmpz_gcd_ui($gcd_tmp, $prefix, $pm1) != 1;

                Rmpz_lcm_ui($child_lcm, $lcm, $pm1);
                next if Rmpz_cmp($child_lcm, $upper_bound) >= 0;

                Rmpz_mul_ui($child_prefix, $prefix, $p);
                if ($rem_deficit == $dp) {
                    Rmpz_sub_ui($tmp3, $child_prefix, 1);
                    next if !Rmpz_divisible_p($tmp3, $q_max_val);
                }

                __SUB__->(
                    $depth + 1,
                    $i + 1,
                    $rem - 1,
                    $phi_val + $prime_vals[$i],
                    $used_deficit + $dp,
                    $has_max_val || ($dp == 0),
                );

                return if Rmpz_cmp($low_bound, $upper_bound) > 0;
                Rmpz_fdiv_q($qmax, $upper_bound, $prefix);
                $hi = $calc_hi->($qmax, $rem, $start_idx, $has_max_val);
                last if !defined($hi) || $p > $hi;
            }
            return;
        }

        # Tail step: two primes left, p and terminal prime p_r.
        my $refresh_after_best = sub {
            return 0 if Rmpz_cmp($low_bound, $upper_bound) > 0;
            Rmpz_fdiv_q($qmax, $upper_bound, $prefix);
            $hi = $calc_hi->($qmax, 2, $start_idx, $has_max_val) // 0;
            return 1;
        };

        my $try_native_tail = sub ($cand_p, $vp_p) {
            Rmpz_mul_ui($cand_k_tail, $prefix2, $cand_p);
            return -1 if Rmpz_cmp($cand_k_tail, $upper_bound) > 0;
            return 0  if !is_prime($cand_p);

            Rmpz_sub_ui($km1, $cand_k_tail, 1);
            my $pr_val  = q_valuation_ui($cand_p - 1, $q_gmp, $tmp2);
            my $km1_val = Rmpz_remove($tmp3, $km1, $q_gmp);
            if (is_violation($phi_val + $vp_p + $pr_val, $km1_val, $n)) {
                $record_best->($cand_k_tail);
                return 1;
            }
            return 0;
        };

        for (my $i = $start_idx ; $i < $num_primes ; ++$i) {
            my $p = $primes[$i];
            last if $p > $hi;

            my $dp = $prime_deficits[$i];
            next if $dp > $rem_deficit;

            my $rem_deficit_last = $rem_deficit - $dp;
            my $has_max_val_last = $has_max_val || ($dp == 0);
            my $v_req            = $has_max_val_last ? ($max_val - $rem_deficit_last) : $max_val;
            $v_req = $min_val if $v_req < $min_val;

            my $vp_p   = $prime_vals[$i];
            my $max_e2 = max_km1_valuation($phi_val + $vp_p + $max_val, $n);
            next if defined($max_e2) && $max_e2 < $min_e;

            my $pm1 = $p - 1;
            next if Rmpz_gcd_ui($gcd_tmp, $prefix, $pm1) != 1;

            Rmpz_mul_ui($prefix2, $prefix, $p);
            Rmpz_sub_ui($m2_minus_1, $prefix2, 1);
            next if $v_req > 0 && !Rmpz_divisible_p($m2_minus_1, $q_pows[$v_req]);

            # Exact terminal valuation law: v_q(p_r - 1) = min(v_q(m2 - 1), s).
            my $m2_val        = Rmpz_remove($tmp3, $m2_minus_1, $q_gmp);
            my $forced_pr_val = $m2_val < $max_val ? $m2_val : $max_val;
            if ($forced_pr_val < $max_val) {
                $max_e2 = max_km1_valuation($phi_val + $vp_p + $forced_pr_val, $n);
                next if defined($max_e2) && $max_e2 < $min_e;
            }
            next if $q == 2 && $m2_val == $max_val && defined($max_e2) && $max_e2 == $max_val;

            Rmpz_lcm_ui($lcm2, $lcm, $pm1);
            Rmpz_invert($first_p, $prefix2, $lcm2) or next;
            Rmpz_set($step, $lcm2);

            # Lift p_r modulo q^(s+1) for the two small primes where u + w != 0 (mod q)
            # leaves at most one residue class (q = 2: bit s is 1; q = 3: p_r == m2).
            if ($q == 2 && $forced_pr_val == $max_val) {
                Rmpz_add_ui($target, $q_max_val, 1);
                if (defined(my $q_s1 = $get_q_pow->($max_val + 1))) {
                    next if !refine_progression($first_p, $step, $target, 2, $q_s1, $tmp2);
                }
            }
            elsif ($q == 3 && $m2_val == $max_val && defined($max_e2) && $max_e2 == $max_val) {
                if (defined(my $q_s1 = $get_q_pow->($max_val + 1))) {
                    next if !refine_progression($first_p, $step, $prefix2, 3, $q_s1, $tmp2);
                }
            }

            # Since m2 is composite, p_r - 1 is a proper divisor of m2 - 1, so p_r <= (m2 + 1) / 2.
            Rmpz_fdiv_q_ui($high_p, $qmax, $p);
            Rmpz_add_ui($tmp2, $prefix2, 1);
            Rmpz_fdiv_q_2exp($tmp2, $tmp2, 1);
            Rmpz_set($high_p, $tmp2) if Rmpz_cmp($tmp2, $high_p) < 0;
            next if Rmpz_cmp($first_p, $high_p) > 0;

            Rmpz_set_ui($low_p, $p + 2);
            if ($use_low_bound) {
                Rmpz_cdiv_q_ui($tmp2, $low_q, $p);
                Rmpz_set($low_p, $tmp2) if Rmpz_cmp($tmp2, $low_p) > 0;
            }
            if (Rmpz_cmp($first_p, $low_p) < 0) {
                Rmpz_sub($tmp2, $low_p, $first_p);
                Rmpz_cdiv_q($tmp2, $tmp2, $step);
                Rmpz_addmul($first_p, $tmp2, $step);
            }
            next if Rmpz_cmp($first_p, $high_p) > 0;

            Rmpz_sub($tmp2, $high_p, $first_p);
            Rmpz_fdiv_q($tmp2, $tmp2, $step);

            my $native = Rmpz_fits_ulong_p($m2_minus_1)
              && Rmpz_fits_ulong_p($high_p)
              && Rmpz_fits_ulong_p($step);

            if ($native && $cfg->{step_div_threshold} > 0 && Rmpz_cmp_ui($tmp2, $cfg->{step_div_threshold}) >= 0) {
                my ($high_ui, $first_ui, $step_ui) =
                  (Rmpz_get_ui($high_p), Rmpz_get_ui($first_p), Rmpz_get_ui($step));

                for my $div (divisors(Rmpz_get_ui($m2_minus_1), $high_ui - 1)) {
                    my $cand_p = $div + 1;
                    next if $cand_p < $first_ui;
                    last if $cand_p > $high_ui;
                    next if ($cand_p - $first_ui) % $step_ui != 0;

                    my $status = $try_native_tail->($cand_p, $vp_p);
                    if ($status != 0) {
                        return if $status == 1 && !$refresh_after_best->();
                        last;
                    }
                }
            }
            elsif ($native) {
                my ($cand_p, $high_ui, $step_ui, $m2m1_ui) =
                  (Rmpz_get_ui($first_p), Rmpz_get_ui($high_p), Rmpz_get_ui($step), Rmpz_get_ui($m2_minus_1));

                while ($cand_p <= $high_ui) {
                    if ($m2m1_ui % ($cand_p - 1) == 0) {
                        my $status = $try_native_tail->($cand_p, $vp_p);
                        if ($status != 0) {
                            return if $status == 1 && !$refresh_after_best->();
                            last;
                        }
                    }
                    last if $step_ui > $high_ui - $cand_p;
                    $cand_p += $step_ui;
                }
            }
            else {
                while (Rmpz_cmp($first_p, $high_p) <= 0) {
                    Rmpz_sub_ui($tmp2, $first_p, 1);
                    if (Rmpz_divisible_p($m2_minus_1, $tmp2)) {
                        Rmpz_mul($cand_k_tail, $prefix2, $first_p);
                        last if Rmpz_cmp($cand_k_tail, $upper_bound) > 0;
                        if (is_big_prime($first_p)) {
                            Rmpz_sub_ui($km1, $cand_k_tail, 1);
                            my $pr_val  = Rmpz_remove($tmp3, $tmp2, $q_gmp);
                            my $km1_val = Rmpz_remove($tmp3, $km1, $q_gmp);
                            if (is_violation($phi_val + $vp_p + $pr_val, $km1_val, $n)) {
                                $record_best->($cand_k_tail);
                                return if !$refresh_after_best->();
                                last;
                            }
                        }
                    }
                    Rmpz_add($first_p, $first_p, $step);
                }
            }
            last if $p > $hi;
        }
        return;
      }
      ->(0, 0, $num_factors, 0, 0, 0);

    return $best;
}

# ---------------------------------------------------------------------------
# Two-phase solver and entry point
# ---------------------------------------------------------------------------

sub min_zero_deficit_product ($num_factors, $q) {
    my @primes;
    collect_primes_with_val($q, 1, $num_factors, undef, \@primes);
    my $prod = Rmpz_init_set_ui(1);
    Rmpz_mul($prod, $prod, $_) for @primes;
    return $prod;
}

sub solve_for_n ($n, $cfg) {
    my $r_min = ($n + 1 > 3) ? $n + 1 : 3;

    # Phase 1: search (r_min, 3, 1), plus (r_min, 2, 1) when r_min is odd (so e_min = 1).
    my @phase1_specs = ([$r_min, 3, 1]);
    push @phase1_specs, [$r_min, 2, 1] if $r_min % 2 == 1;

    my @phase1 = sort { Rmpz_cmp($a->{min_prod}, $b->{min_prod}) } map {
        { r => $_->[0], q => $_->[1], s => $_->[2], min_prod => min_zero_deficit_product($_->[0], $_->[1]) }
    } @phase1_specs;

    my $cur_bound = Rmpz_init_set_ui(1000);
    while (Rmpz_cmp($cur_bound, $phase1[0]{min_prod}) < 0) {
        Rmpz_mul_ui($cur_bound, $cur_bound, $cfg->{phase1_factor});
    }
    Rmpz_mul_ui($cur_bound, $cur_bound, $cfg->{phase1_factor});

    my $best       = undef;
    my $prev_bound = Rmpz_init_set_ui(0);
    my ($win_low, $win_high) = (Rmpz_init(), Rmpz_init());

    while (!defined($best)) {
        Rmpz_add_ui($win_low, $prev_bound, 1);
        for my $spec (@phase1) {
            if (defined($best)) {
                Rmpz_sub_ui($win_high, $best, 1);
                last if Rmpz_cmp($win_low, $win_high) > 0;
            }
            else {
                Rmpz_set($win_high, $cur_bound);
            }

            my $triple = make_triple($n, $spec->{r}, $spec->{q}, $spec->{s}, $win_high, {}, $cfg->{max_dp_deficit});
            next if !defined($triple);

            my $res = search_triple($n, $triple, $win_low, $win_high, $cfg);
            $best = $res if defined($res) && (!defined($best) || Rmpz_cmp($res, $best) < 0);
        }
        Rmpz_set($prev_bound, $cur_bound);
        Rmpz_mul_ui($cur_bound, $cur_bound, $cfg->{phase1_factor}) if !defined($best);
    }

    # Phase 2: prove minimality over all remaining feasible (r, q, s) triples <= best - 1.
    my %done         = map { ("$_->{r},$_->{s},$_->{q}" => 1) } @phase1;
    my $search_bound = Rmpz_init();
    Rmpz_sub_ui($search_bound, $best, 1);
    my $one = Rmpz_init_set_ui(1);

    for my $triple (@{ find_feasible_triples($n, $search_bound, \%done, $cfg->{max_dp_deficit}) }) {
        last if Rmpz_cmp_ui($search_bound, 1) < 0 || Rmpz_cmp($triple->{lower_bound}, $search_bound) > 0;

        my $res = search_triple($n, $triple, $one, $search_bound, $cfg);
        if (defined($res) && Rmpz_cmp($res, $best) < 0) {
            $best = $res;
            Rmpz_sub_ui($search_bound, $best, 1);
        }
    }

    return $best;
}

my %cfg = (
    phase1_factor      => 10,    # Growth factor for Phase 1 windows
    max_dp_deficit     => 256,   # Cap on deficit dimension in knapsack DP
    force_bits         => 128,   # Max cofactor bit length for direct factoring
    force_count        => 16,    # Always factor directly when <= this many candidates remain
    force_ratio        => 0.75,  # Also factor when candidates <= ratio * estimated prime count
    step_div_threshold => 64,    # Use divisors(m*p - 1) when tail progression has >= this many steps
);

for my $n (1 .. 20) {
    say "a($n) = ", solve_for_n($n, \%cfg);
}
