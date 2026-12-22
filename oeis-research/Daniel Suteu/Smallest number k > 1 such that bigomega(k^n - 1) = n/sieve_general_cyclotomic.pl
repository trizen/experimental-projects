#!/usr/bin/perl

# Daniel Suteu (with assistance from Google Gemini)
# Date: 22 December 2026
# https://oeis.org/A368163

=head1 ALGORITHM OVERVIEW

This program searches for the smallest integer base r >= 2 (optionally restricted
to prime r) such that m = r^n - 1 satisfies one of three prime-factorization goals
for a given integer exponent n >= 1:

  * 'bigomega'   : Omega(r^n - 1) = n                   (total prime factors with multiplicity)
  * 'omega'      : omega(r^n - 1) = n                   (distinct prime factors)
  * 'squarefree' : omega(r^n - 1) = Omega(r^n - 1) = n  (squarefree n-almost prime)

Calling is_almost_prime() or is_omega_prime() sequentially on r^n - 1 becomes
prohibitively slow as n grows. Instead, the solver combines six layers of filtering
and algebraic decomposition:

1. EXPONENT PARITY, LTE, AND UNSOLVABLE-CASE PRUNING

   Factor n = 2^a * u with u odd. For every odd base r, Lifting the Exponent (LTE)
   gives the exact 2-adic valuation of r^n - 1 without forming r^n - 1:
     * If n is odd  (a = 0): v_2(r^n - 1) = v_2(r - 1) >= 1.
     * If n is even (a >= 1): v_2(r^n - 1) = v_2(r - 1) + v_2(r + 1) + a - 1 >= a + 2 >= 3.

   From this, several classes are eliminated immediately before sieving:
     * r = 2 never works for any n >= 1 because every prime factor of 2^n - 1 is >= 3
       while 2^n - 1 < 3^n.
     * For even n in 'squarefree' mode, 8 divides r^n - 1 for every odd r, so odd r
       is skipped entirely.
     * In 'bigomega' mode, odd r always satisfies Omega(r^2 - 1) >= 3 and
       Omega(r^4 - 1) >= 5; for n = 6, primes r = 2, 3, 5 give Omega = 3, 5, 7 and
       primes r >= 7 satisfy 24 | (r^2 - 1) with extra odd factors, giving Omega >= 7.
     * When odd bases are ruled out and prime-only mode is requested, no solution
       exists and undef is returned immediately.

   In 'omega' and 'squarefree' modes, minimum starting bounds (lo_even, lo_odd) are
   computed from the ceiling n-th root of the smallest possible product of n distinct
   odd primes (or n - 1 odd primes times the minimum LTE power of 2 for odd r).

2. ONE-TIME PRECOMPUTATION (PER EXPONENT n)

   * Sieve factor base: for every odd prime p <= B (sieve_limit), collect log(p) and
     all gcd(n, p - 1) solutions to r^n == 1 (mod p). Fast paths handle gcd = 1 ([1])
     and gcd = 2 ([1, p - 1]); larger gcd values call allrootmod(1, n, p).
   * Cyclotomic metadata: for each divisor d | n, identify the sole candidate
     "intrinsic" prime p_d = P(d) (the largest prime factor of d). Writing
     d = m_d * p_d^e_d with p_d not dividing m_d, p_d can divide Phi_d(r) if and only
     if m_d | (p_d - 1) and ord_{p_d}(r) = m_d. For each d, also precompute
     q_min(d, B), the smallest odd prime > B satisfying q == 1 (mod d).
   * Minimum cofactor tables: lower bounds on any remaining un-sieved cofactor with k
     prime factors above B: p_next^k in 'bigomega' mode, or the product of the first k
     odd primes > B in 'omega' and 'squarefree' modes.

3. WINDOWED SEGMENTED PARITY SIEVE

   The search advances through contiguous windows [window_start, window_end] of width
   chunk_width. Odd bases are sieved first; if prime-only mode is disabled, even bases
   in the same window are then sieved (capped at best_hit - 1 if an odd hit occurred)
   to guarantee the globally smallest r is returned.

   Within each chunk, three parallel arrays track each candidate r:
     * factor_counts[idx]    : prime factors accumulated so far (with or without multiplicity)
     * log_product_sums[idx] : sum of e_p * log(p) for all stripped prime powers p^e_p
     * sieved_products[idx]  : exact product of all stripped prime powers (UV or Math::GMPz)

   For odd chunks, LTE populates the exact 2-adic contribution upfront (marking
   indices with v_2 >= 2 as disqualified in 'squarefree' mode). Each odd prime p <= B
   then steps through its root residue classes modulo 2*p. Whenever count <= n, exact
   p-adic multiplicity is found via powmod(r, n, p^e) == 1 (in 'squarefree' mode,
   p^2 | (r^n - 1) disqualifies the candidate immediately).

4. CHEAP NUMERICAL PRUNING ON SURVIVORS

   A candidate r survives the sieve only if remaining_factors = n - count >= 0 (and
   r passes is_prime when prime_bases_only is enabled):
     * remaining_factors == 0: check log(sieved_product) >= n*log(r - 1) - 1e-4, then
       confirm exact equality r^n - 1 == sieved_product.
     * remaining_factors > 0 : check n*log(r) - log(sieved_product) + 1e-4 >= log_min_cofactor,
       then divide out sieved_product exactly via Rmpz_divexact and verify the cofactor
       meets min_cofactor_table[remaining_factors].

5. ALGEBRAIC CYCLOTOMIC DECOMPOSITION OF SURVIVORS

   Surviving candidates exploit the factorization r^n - 1 = prod_{d | n} Phi_d(r):
     * In 'squarefree' mode, immediately reject if any intrinsic prime p_d > max(2, B)
       has znorder(r, p_d) == m_d (which forces p_d to divide both Phi_{m_d}(r) and
       Phi_d(r), so p_d^2 | (r^n - 1)).
     * Evaluate each Phi_d(r) using cached squarefree-kernel Mobius inversion.
     * Strip all powers of 2 from d <= 2 (already accounted for by LTE). For d >= 3,
       if the intrinsic prime p_d divides Phi_d(r), its exact exponent in Phi_d(r) is 1:
       reject immediately in 'squarefree' mode, divide it out, and decrement
       factors_remaining in 'bigomega' mode only if p_d > max(2, B) (since 2 and all
       primes <= B were already counted by the sieve).
     * Strip remaining odd sieved primes belonging to Phi_d(r) via gcd against the
       unassigned sieved product.

   Every leftover cofactor rem_d > 1 now consists purely of primitive prime divisors
   q == 1 (mod d) with q > B, so all leftover cofactors are strictly pairwise coprime
   and every prime factor of rem_d is at least q_min(d, B).

6. TWO-PASS COFACTOR RESOLUTION & CONSTRAINT PROPAGATION

   * Pass 1 (no full factorization): any cofactor with val < q_min^2 or is_prime(val)
     contributes exactly 1 factor. In 'omega' mode, is_prime_power(val) also resolves
     to 1 factor. Any cofactor < q_min^3 has at most 2 prime factors (rejecting squares
     in 'squarefree' mode, distinguishing p^2 vs p*q in 'omega' mode). Larger cofactors
     receive exact [min_factors, max_factors] bounds derived from 2 and q_min.
   * Pass 2 (recursive backtracking): unresolved cofactors are sorted smallest-first.
     At each step, feasible bounds [k_lo, k_hi] are intersected with what the remaining
     cofactors can absorb. Ranges of size 1 or 2 call is_almost_prime / is_omega_prime
     directly (no backtracking needed if k_lo succeeds, because a number's factor count
     is unique); ranges of size >= 3 factor the smallest cofactor once and recurse.

=cut

use v5.36;
use Config;

use Math::GMPz qw(:mpz);
use Math::Prime::Util 0.74 qw(:all);

prime_set_config(bigint => 'Math::GMPz');

# Safe operand ceiling so plain scalar multiplication never overflows a UV
my $MAX_SAFE_UV_FACTOR    = ($Config{uvsize} >= 8) ? 4_294_967_295 : 65_535;
my $MAX_UV_SHIFT_EXPONENT = ($Config{uvsize} >= 8) ? 31            : 15;

# Multiply two non-negative integers, promoting to Math::GMPz when needed to avoid UV overflow.
# Note: mutates $lhs in place if $lhs is already a Math::GMPz object; callers must own $lhs.
sub mul_promoting_to_gmpz ($lhs, $rhs) {

    if (!ref($lhs) && !ref($rhs) && $lhs <= $MAX_SAFE_UV_FACTOR && $rhs <= $MAX_SAFE_UV_FACTOR) {
        return $lhs * $rhs;
    }

    my $result = (ref($lhs) eq 'Math::GMPz') ? $lhs : Math::GMPz->new($lhs);

    # Cap Rmpz_mul_ui at 32 bits so it stays safe on platforms where C unsigned long is 32-bit
    if (!ref($rhs) && $rhs <= 0xFFFFFFFF) {
        Rmpz_mul_ui($result, $result, $rhs);
    }
    else {
        my $rhs_gmp = (ref($rhs) eq 'Math::GMPz') ? $rhs : Math::GMPz->new($rhs);
        Rmpz_mul($result, $result, $rhs_gmp);
    }
    return $result;
}

# Exact 2-adic valuation v_2(value): the largest k such that 2^k divides value (for value > 0)
sub two_adic_valuation ($value) {
    if (ref($value) eq 'Math::GMPz') {
        return 0 if Rmpz_sgn($value) == 0;
        return Rmpz_scan1($value, 0);
    }
    return 0 if $value == 0;

    my $exponent = 0;
    while (($value & 1) == 0) {
        $exponent++;
        $value >>= 1;
    }
    return $exponent;
}

# Compute base^exponent - 1 as a new Math::GMPz object
sub compute_power_minus_one ($base, $exponent) {
    my $result = Math::GMPz->new($base);
    Rmpz_pow_ui($result, $result, $exponent);
    Rmpz_sub_ui($result, $result, 1);
    return $result;
}

# Exact integer ceiling root: smallest integer r >= 1 such that r^degree >= value
sub ceil_integer_root ($value, $degree) {
    my $target = (ref($value) eq 'Math::GMPz') ? $value : Math::GMPz->new($value);
    return 1 if Rmpz_cmp_ui($target, 1) <= 0;

    my $root = Math::GMPz->new(rootint($target, $degree));
    my $check_power = Math::GMPz->new();
    Rmpz_pow_ui($check_power, $root, $degree);
    if (Rmpz_cmp($check_power, $target) < 0) {
        Rmpz_add_ui($root, $root, 1);
    }
    return Rmpz_fits_ulong_p($root) ? Rmpz_get_ui($root) : $root;
}

# Build (and cache) an evaluation plan for Phi_d(r) using squarefree-kernel Mobius inversion.
# Writing rad(d) = 2^b * m (m odd, squarefree) and s = d / rad(d):
#   * d = 1            : Phi_1(r) = r - 1
#   * m = 1 (d = 2^k)  : Phi_d(r) = r^s + 1
#   * m >= 3           : Phi_d(r) = prod_{k | m} (r^(s*m/k) +/- 1)^mu(k), using '+' iff b = 1
sub get_cyclotomic_eval_plan ($divisor) {
    state %plan_cache;
    return $plan_cache{$divisor} if exists $plan_cache{$divisor};

    if ($divisor == 1) {
        return $plan_cache{$divisor} = { kind => 'd1' };
    }

    my @prime_powers = factor_exp($divisor);
    my $radical = 1;
    $radical *= $_->[0] for @prime_powers;

    my $kernel_power_exp = divint($divisor, $radical);
    my $radical_is_even  = ($radical % 2 == 0) ? 1 : 0;
    my $odd_radical      = $radical_is_even ? divint($radical, 2) : $radical;

    if ($odd_radical == 1) {
        return $plan_cache{$divisor} = {
            kind             => 'pow2',
            kernel_power_exp => $kernel_power_exp,
        };
    }

    # Since odd_radical is squarefree, each divisor k has mu(k) = (-1)^omega(k)
    my (@numerator_exps, @denominator_exps);
    for my $rad_divisor (divisors($odd_radical)) {
        my @divisor_factors = factor_exp($rad_divisor);
        my $term_exponent   = divint($odd_radical, $rad_divisor);
        if (@divisor_factors % 2 == 0) {
            push @numerator_exps, $term_exponent;
        }
        else {
            push @denominator_exps, $term_exponent;
        }
    }

    return $plan_cache{$divisor} = {
        kind             => 'mobius',
        kernel_power_exp => $kernel_power_exp,
        radical_is_even  => $radical_is_even,
        numerator_exps   => \@numerator_exps,
        denominator_exps => \@denominator_exps,
    };
}

# Evaluate cyclotomic polynomial Phi_d(base) exactly as a Math::GMPz (for base >= 2, d >= 1)
sub eval_cyclotomic_polynomial ($divisor, $base) {
    my $plan     = get_cyclotomic_eval_plan($divisor);
    my $base_gmp = (ref($base) eq 'Math::GMPz') ? $base : Math::GMPz->new($base);

    if ($plan->{kind} eq 'd1') {
        my $result = Math::GMPz->new();
        Rmpz_sub_ui($result, $base_gmp, 1);
        return $result;
    }

    if ($plan->{kind} eq 'pow2') {
        my $result = Math::GMPz->new();
        Rmpz_pow_ui($result, $base_gmp, $plan->{kernel_power_exp});
        Rmpz_add_ui($result, $result, 1);
        return $result;
    }

    # Substitute x = base^(d / rad(d)) so the Mobius product runs only over odd_radical
    my $substituted_base = $base_gmp;
    if ($plan->{kernel_power_exp} > 1) {
        $substituted_base = Math::GMPz->new();
        Rmpz_pow_ui($substituted_base, $base_gmp, $plan->{kernel_power_exp});
    }

    my $numerator       = Math::GMPz->new(1);
    my $denominator     = Math::GMPz->new(1);
    my $term_value      = Math::GMPz->new();
    my $radical_is_even = $plan->{radical_is_even};

    # Every exponent e = odd_radical / k is odd, so Phi_{2m}(x) flips (x^e - 1) to (x^e + 1)
    for my $term_exp (@{ $plan->{numerator_exps} }) {
        Rmpz_pow_ui($term_value, $substituted_base, $term_exp);
        $radical_is_even ? Rmpz_add_ui($term_value, $term_value, 1)
                         : Rmpz_sub_ui($term_value, $term_value, 1);
        Rmpz_mul($numerator, $numerator, $term_value);
    }
    for my $term_exp (@{ $plan->{denominator_exps} }) {
        Rmpz_pow_ui($term_value, $substituted_base, $term_exp);
        $radical_is_even ? Rmpz_add_ui($term_value, $term_value, 1)
                         : Rmpz_sub_ui($term_value, $term_value, 1);
        Rmpz_mul($denominator, $denominator, $term_value);
    }

    # Phi_d(base) is a polynomial with integer coefficients, so division is guaranteed exact
    Rmpz_divexact($numerator, $numerator, $denominator);
    return $numerator;
}

# Decompose exponent >= 1 into (exp_two_val, odd_part) such that exponent = 2^exp_two_val * odd_part
sub factor_out_powers_of_two ($exponent) {
    die "exponent must be an integer >= 1" if $exponent < 1;
    my $exp_two_val = 0;
    my $odd_part    = $exponent;
    while ($odd_part % 2 == 0) {
        $exp_two_val++;
        $odd_part = divint($odd_part, 2);
    }
    return ($exp_two_val, $odd_part);
}

# Return an arrayref of the first $count odd primes strictly greater than $lower_bound
# satisfying p == 1 (mod $modulus)
sub find_next_primes_congruent_to_one ($lower_bound, $modulus, $count = 1) {
    # Ensure candidate progression visits only odd integers == 1 (mod $modulus)
    my $step      = ($modulus % 2 == 0) ? $modulus : (2 * $modulus);
    my $min_value = ($lower_bound < 2) ? 2 : $lower_bound;
    my $k_start   = ($min_value >= $step) ? (divint($min_value - 1, $step) + 1) : 1;
    while ($step * $k_start + 1 <= $min_value) {
        $k_start++;
    }

    my $candidate = $step * $k_start + 1;
    my @primes;
    while (@primes < $count) {
        push @primes, $candidate if is_prime($candidate);
        $candidate += $step;
    }
    return \@primes;
}

# True iff the multiplicative order of $base modulo prime $prime equals $target_order
sub has_multiplicative_order ($base, $target_order, $prime) {
    my $order = znorder($base, $prime);
    return (defined($order) && $order == $target_order) ? 1 : 0;
}

# Precompute per-divisor cyclotomic metadata for all d | $exponent:
#   * intrinsic_prime    : largest prime factor p_d of d if m_d | (p_d - 1), else 0
#   * intrinsic_order    : m_d = d / p_d^v_{p_d}(d), the exact order mod p_d forcing p_d | Phi_d(r)
#   * min_primitive_prime: smallest odd prime > $sieve_limit congruent to 1 (mod d)
sub precompute_cyclotomic_metadata ($exponent, $sieve_limit) {
    my @entries;

    for my $divisor (divisors($exponent)) {
        my ($intrinsic_prime, $intrinsic_order) = (0, 1);

        if ($divisor > 1) {
            my @prime_powers = factor_exp($divisor);
            my ($largest_prime_div, $largest_prime_exp) = @{ $prime_powers[-1] };
            my $order_part = divint($divisor, $largest_prime_div ** $largest_prime_exp);

            # p_d can divide Phi_d(r) only if some element mod p_d has order m_d, i.e., m_d | (p_d - 1)
            if (($largest_prime_div - 1) % $order_part == 0) {
                $intrinsic_prime = $largest_prime_div;
                $intrinsic_order = $order_part;
            }
        }

        my $min_primitive_prime = find_next_primes_congruent_to_one($sieve_limit, $divisor, 1)->[0];

        push @entries, {
            divisor             => $divisor,
            intrinsic_prime     => $intrinsic_prime,
            intrinsic_order     => $intrinsic_order,
            min_primitive_prime => $min_primitive_prime,
        };
    }

    return \@entries;
}

# Return all gcd(exponent, prime - 1) solutions to r^exponent == 1 (mod prime) for odd prime
sub roots_of_unity_mod_prime ($prime, $exponent) {
    my $prime_minus_one = $prime - 1;
    my $root_count      = gcd($exponent, $prime_minus_one);

    # Fast paths avoid invoking allrootmod when only +/-1 can occur
    return [1]                   if $root_count == 1;
    return [1, $prime_minus_one] if $root_count == 2;

    return [ allrootmod(1, $exponent, $prime) ];
}

# Build compact factor-base tuples [$prime, log($prime), $roots_aref] for all odd primes <= $sieve_limit
sub build_sieve_factor_base ($sieve_limit, $exponent) {
    my @factor_base;
    return \@factor_base if $sieve_limit < 3;

    forprimes {
        my $prime = $_;
        push @factor_base, [ $prime, log($prime), roots_of_unity_mod_prime($prime, $exponent) ];
    } 3, $sieve_limit;

    return \@factor_base;
}

# Test whether a stripped cofactor (> 1) has exactly $required_factors (>= 1) prime factors under $mode.
# Note: Math::Prime::Util takes ($k, $n) order (factor count first, number second).
sub cofactor_matches_factor_count ($cofactor, $required_factors, $mode) {
    if ($mode eq 'bigomega') {
        return is_almost_prime($required_factors, $cofactor);
    }
    if ($mode eq 'omega') {
        return is_omega_prime($required_factors, $cofactor);
    }

    # 'squarefree' mode: verify Omega count first, then squarefreeness only as needed
    return 0 unless is_almost_prime($required_factors, $cofactor);
    return 1 if $required_factors == 1;
    return !Rmpz_perfect_square_p($cofactor) if $required_factors == 2;
    return is_square_free($cofactor);
}

# Exact largest integer k >= 0 such that $min_prime^k <= $value (for $value >= 1, $min_prime >= 2)
sub max_prime_factor_count ($value, $min_prime) {
    my $count       = 0;
    my $prime_gmp   = Math::GMPz->new($min_prime);
    my $prime_power = Math::GMPz->new($min_prime);
    while (Rmpz_cmp($prime_power, $value) <= 0) {
        $count++;
        Rmpz_mul($prime_power, $prime_power, $prime_gmp);
    }
    return $count;
}

# Recursively verify whether the sorted unresolved cyclotomic cofactors can sum to $remaining_factors
sub match_remaining_cofactors ($cofactors, $index, $remaining_factors, $mode) {
    my $current      = $cofactors->[$index];
    my $value        = $current->{value};
    my $min_factors  = $current->{min_factors};
    my $max_factors  = $current->{max_factors};
    my $last_index   = $#$cofactors;

    if ($index == $last_index) {
        return 0 if $remaining_factors < $min_factors || $remaining_factors > $max_factors;
        return cofactor_matches_factor_count($value, $remaining_factors, $mode);
    }

    # Compute the total factor-count interval achievable by all later cofactors
    my ($tail_min_sum, $tail_max_sum) = (0, 0);
    for my $tail_index (($index + 1) .. $last_index) {
        $tail_min_sum += $cofactors->[$tail_index]{min_factors};
        $tail_max_sum += $cofactors->[$tail_index]{max_factors};
    }

    my $k_lo = ($remaining_factors - $tail_max_sum > $min_factors)
        ? ($remaining_factors - $tail_max_sum)
        : $min_factors;
    my $k_hi = ($remaining_factors - $tail_min_sum < $max_factors)
        ? ($remaining_factors - $tail_min_sum)
        : $max_factors;
    return 0 if $k_lo > $k_hi;

    if ($k_lo == $k_hi) {
        return 0 unless cofactor_matches_factor_count($value, $k_lo, $mode);
        return match_remaining_cofactors($cofactors, $index + 1, $remaining_factors - $k_lo, $mode);
    }

    # Because the true factor count of $value is unique, if $k_lo matches we never need to try $k_hi
    if ($k_hi - $k_lo == 1) {
        if (cofactor_matches_factor_count($value, $k_lo, $mode)) {
            return match_remaining_cofactors($cofactors, $index + 1, $remaining_factors - $k_lo, $mode);
        }
        return 0 unless cofactor_matches_factor_count($value, $k_hi, $mode);
        return match_remaining_cofactors($cofactors, $index + 1, $remaining_factors - $k_hi, $mode);
    }

    # When 3+ counts remain feasible, factor this smallest cofactor once rather than probing repeatedly
    my $actual_count;
    if ($mode eq 'omega') {
        my @prime_powers = factor_exp($value);
        $actual_count = scalar(@prime_powers);
    }
    elsif ($mode eq 'squarefree') {
        my @prime_powers = factor_exp($value);
        my $distinct_count = scalar(@prime_powers);
        $actual_count = 0;
        $actual_count += $_->[1] for @prime_powers;
        return 0 if $actual_count != $distinct_count;
    }
    else {
        my @prime_factors = factor($value);
        $actual_count = scalar(@prime_factors);
    }

    return 0 if $actual_count < $k_lo || $actual_count > $k_hi;
    return match_remaining_cofactors($cofactors, $index + 1, $remaining_factors - $actual_count, $mode);
}

# Verify a sieve survivor algebraically by decomposing r^n - 1 into cyclotomic factors Phi_d(r)
sub verify_candidate_cyclotomically ($base, $needed_factors, $sieved_product, $mode, $sieve_limit, $cyclotomic_entries) {
    my $is_bigomega_mode   = ($mode eq 'bigomega');
    my $is_squarefree_mode = ($mode eq 'squarefree');

    # In squarefree mode, reject immediately if any intrinsic prime p_d > max(2, B) divides Phi_d(r),
    # because it also divides Phi_{m_d}(r), guaranteeing p_d^2 | (r^n - 1) without evaluating Phi_d(r).
    if ($is_squarefree_mode) {
        for my $entry (@$cyclotomic_entries) {
            my $intrinsic_prime = $entry->{intrinsic_prime};
            if ($intrinsic_prime > 2 && $intrinsic_prime > $sieve_limit) {
                return 0 if has_multiplicative_order($base, $entry->{intrinsic_order}, $intrinsic_prime);
            }
        }
    }

    # Strip powers of 2 from the unassigned sieved product; d <= 2 handles all factors of 2 explicitly
    my $unassigned_sieved_product = Math::GMPz->new($sieved_product);
    my $prod_trailing_zeros       = Rmpz_scan1($unassigned_sieved_product, 0);
    if ($prod_trailing_zeros > 0) {
        Rmpz_fdiv_q_2exp($unassigned_sieved_product, $unassigned_sieved_product, $prod_trailing_zeros);
    }

    my $factors_remaining = $needed_factors;
    my @stripped_cofactors;
    my $common_divisor = Math::GMPz->new();

    for my $entry (@$cyclotomic_entries) {
        my $divisor  = $entry->{divisor};
        my $cofactor = eval_cyclotomic_polynomial($divisor, $base);

        if ($divisor <= 2) {
            my $trailing_zeros = Rmpz_scan1($cofactor, 0);
            Rmpz_fdiv_q_2exp($cofactor, $cofactor, $trailing_zeros) if $trailing_zeros > 0;
        }
        else {
            my $intrinsic_prime = $entry->{intrinsic_prime};
            if ($intrinsic_prime > 0 && Rmpz_divisible_ui_p($cofactor, $intrinsic_prime)) {
                return 0 if $is_squarefree_mode;

                # For d >= 3, p_d = P(d) divides Phi_d(r) to the exact first power whenever it divides at all
                Rmpz_divexact_ui($cofactor, $cofactor, $intrinsic_prime);

                # Count this copy in 'bigomega' mode only if p_d > max(2, B):
                # 2 is always counted by LTE, and odd primes <= B were fully counted by the sieve
                if ($is_bigomega_mode && $intrinsic_prime > 2 && $intrinsic_prime > $sieve_limit) {
                    $factors_remaining--;
                }
            }
        }

        return 0 if $factors_remaining < 0;

        # Strip all remaining odd primitive sieved primes <= B belonging to Phi_d(r)
        if (Rmpz_cmp_ui($cofactor, 1) > 0 && Rmpz_cmp_ui($unassigned_sieved_product, 1) > 0) {
            Rmpz_gcd($common_divisor, $cofactor, $unassigned_sieved_product);
            if (Rmpz_cmp_ui($common_divisor, 1) > 0) {
                Rmpz_divexact($cofactor, $cofactor, $common_divisor);
                Rmpz_divexact($unassigned_sieved_product, $unassigned_sieved_product, $common_divisor);
            }
        }

        if (Rmpz_cmp_ui($cofactor, 1) > 0) {
            push @stripped_cofactors, {
                value     => $cofactor,
                min_prime => $entry->{min_primitive_prime},
            };
            # Distinct remaining cofactors are pairwise coprime, so each contributes at least 1 prime factor
            return 0 if @stripped_cofactors > $factors_remaining;
        }
    }

    return ($factors_remaining == 0 ? 1 : 0) unless @stripped_cofactors;

    # Pass 1: resolve primes, prime powers (omega mode), and < q_min^3 composites without factoring
    my @unresolved_cofactors;
    my ($resolved_factor_count, $min_possible_sum, $max_possible_sum) = (0, 0, 0);

    for my $item (@stripped_cofactors) {
        my $value         = $item->{value};
        my $min_prime_gmp = Math::GMPz->new($item->{min_prime});
        my $min_prime_sq  = Math::GMPz->new();
        my $min_prime_cb  = Math::GMPz->new();
        Rmpz_mul($min_prime_sq, $min_prime_gmp, $min_prime_gmp);
        Rmpz_mul($min_prime_cb, $min_prime_sq,  $min_prime_gmp);

        if (Rmpz_cmp($value, $min_prime_sq) < 0 || is_prime($value)) {
            $resolved_factor_count++;
            return 0 if $resolved_factor_count + $min_possible_sum > $factors_remaining;
            next;
        }

        my $min_factors = 2;
        if ($is_squarefree_mode) {
            return 0 if Rmpz_perfect_square_p($value);
            if (Rmpz_cmp($value, $min_prime_cb) < 0) {
                $resolved_factor_count += 2;
                return 0 if $resolved_factor_count + $min_possible_sum > $factors_remaining;
                next;
            }
        }
        elsif ($is_bigomega_mode) {
            if (Rmpz_cmp($value, $min_prime_cb) < 0) {
                $resolved_factor_count += 2;
                return 0 if $resolved_factor_count + $min_possible_sum > $factors_remaining;
                next;
            }
        }
        else {
            # 'omega' mode: distinguish p^2 from p*q below q_min^3, and collapse higher prime powers
            if (Rmpz_cmp($value, $min_prime_cb) < 0) {
                $resolved_factor_count += Rmpz_perfect_square_p($value) ? 1 : 2;
                return 0 if $resolved_factor_count + $min_possible_sum > $factors_remaining;
                next;
            }
            if (is_prime_power($value)) {
                $resolved_factor_count++;
                return 0 if $resolved_factor_count + $min_possible_sum > $factors_remaining;
                next;
            }
        }

        my $max_factors = max_prime_factor_count($value, $min_prime_gmp);
        $min_possible_sum += $min_factors;
        $max_possible_sum += $max_factors;
        return 0 if $resolved_factor_count + $min_possible_sum > $factors_remaining;

        push @unresolved_cofactors, {
            value       => $value,
            min_factors => $min_factors,
            max_factors => $max_factors,
        };
    }

    my $target_factors = $factors_remaining - $resolved_factor_count;
    return ($target_factors == 0 ? 1 : 0) unless @unresolved_cofactors;
    return 0 if $target_factors < $min_possible_sum || $target_factors > $max_possible_sum;

    # Pass 2: sort smallest-first so easy factorizations prune hard cofactors early
    my @sorted_cofactors = sort { Rmpz_cmp($a->{value}, $b->{value}) } @unresolved_cofactors;
    return match_remaining_cofactors(\@sorted_cofactors, 0, $target_factors, $mode);
}

# Sieve a single parity slice [$range_start, $range_end] for r^exponent - 1
sub sieve_parity_chunk (
    $range_start,
    $range_end,
    $exponent,
    $exp_two_val,
    $mode,
    $prime_bases_only,
    $sieve_limit,
    $factor_base,
    $cyclotomic_entries,
    $min_cofactor_table,
    $log_min_cofactor_table,
    $search_odd_bases,
) {
    my $target_parity = $search_odd_bases ? 1 : 0;

    $range_start += 1 if ($range_start % 2) != $target_parity;
    $range_end   -= 1 if ($range_end   % 2) != $target_parity;
    return undef if $range_start > $range_end;

    # say "[$exponent] Sieving: [$range_start, $range_end] (mode: $mode)";

    my $slice_size         = divint($range_end - $range_start, 2) + 1;
    my @factor_counts      = (0)   x $slice_size;
    my @log_product_sums   = (0.0) x $slice_size;
    my @sieved_products    = (1)   x $slice_size;
    my $is_squarefree_mode = ($mode eq 'squarefree');
    my $is_bigomega_mode   = ($mode eq 'bigomega');

    # Initialize exact 2-adic contribution for odd bases via Lifting the Exponent (LTE)
    if ($search_odd_bases) {
        my $log2 = log(2);
        for my $idx (0 .. $slice_size - 1) {
            my $base    = $range_start + 2 * $idx;
            my $two_val = two_adic_valuation($base - 1);
            if ($exp_two_val >= 1) {
                $two_val += two_adic_valuation($base + 1) + $exp_two_val - 1;
            }

            if ($is_squarefree_mode && $two_val >= 2) {
                $factor_counts[$idx] = $exponent + 1;    # sentinel: disqualified (4 | r^n - 1)
            }
            else {
                $factor_counts[$idx]    = $is_bigomega_mode ? $two_val : 1;
                $log_product_sums[$idx] = $two_val * $log2;
                if ($two_val <= $MAX_UV_SHIFT_EXPONENT) {
                    $sieved_products[$idx] = 1 << $two_val;
                }
                else {
                    my $pow2_gmp = Math::GMPz->new();
                    Rmpz_ui_pow_ui($pow2_gmp, 2, $two_val);
                    $sieved_products[$idx] = $pow2_gmp;
                }
            }
        }
    }

    # Sieve using precomputed odd prime factors p <= $sieve_limit
    for my $entry (@$factor_base) {
        my ($prime, $log_prime, $roots) = @$entry;
        my $step = 2 * $prime;
        my $prime_gmp;    # lazily initialized only if prime powers outgrow native UV
        my $prime_sq = (!ref($prime) && $prime <= $MAX_SAFE_UV_FACTOR)
            ? ($prime * $prime)
            : do {
                $prime_gmp = Math::GMPz->new($prime);
                my $sq = Math::GMPz->new();
                Rmpz_mul($sq, $prime_gmp, $prime_gmp);
                $sq;
            };

        for my $root (@$roots) {
            my $first_hit = $range_start + (($root - ($range_start % $prime) + $prime) % $prime);
            if (($first_hit % 2) != $target_parity) {
                $first_hit += $prime;
            }

            my $base = $first_hit;
            while ($base <= $range_end) {
                my $idx = (!ref($base) && !ref($range_start))
                    ? (($base - $range_start) >> 1)
                    : int(divint($base - $range_start, 2));

                if ($factor_counts[$idx] <= $exponent) {
                    if ($is_squarefree_mode) {
                        if (powmod($base, $exponent, $prime_sq) == 1) {
                            $factor_counts[$idx] = $exponent + 1;    # disqualified (p^2 | r^n - 1)
                        }
                        else {
                            $factor_counts[$idx]    += 1;
                            $log_product_sums[$idx] += $log_prime;
                            $sieved_products[$idx]   = mul_promoting_to_gmpz($sieved_products[$idx], $prime);
                        }
                    }
                    else {
                        my $valuation         = 1;
                        my $prime_power_exact = $prime;
                        my $prime_power_test  = $prime_sq;
                        my $test_is_gmpz      = ref($prime_sq) ? 1 : 0;

                        while (powmod($base, $exponent, $prime_power_test) == 1) {
                            $valuation++;
                            $prime_power_exact = $prime_power_test;
                            if (!$test_is_gmpz && $prime_power_test <= $MAX_SAFE_UV_FACTOR && $prime <= $MAX_SAFE_UV_FACTOR) {
                                $prime_power_test = $prime_power_test * $prime;
                            }
                            else {
                                $prime_gmp //= Math::GMPz->new($prime);
                                my $next_power = Math::GMPz->new($prime_power_test);
                                Rmpz_mul($next_power, $next_power, $prime_gmp);
                                $prime_power_test = $next_power;
                                $test_is_gmpz     = 1;
                            }
                        }

                        $factor_counts[$idx]    += $is_bigomega_mode ? $valuation : 1;
                        $log_product_sums[$idx] += $valuation * $log_prime;
                        $sieved_products[$idx]   = mul_promoting_to_gmpz($sieved_products[$idx], $prime_power_exact);
                    }
                }
                $base += $step;
            }
        }
    }

    # Filter survivors with fast log/size bounds, then verify algebraically across Phi_d(r)
    for my $idx (0 .. $slice_size - 1) {
        my $needed_factors = $exponent - $factor_counts[$idx];
        next if $needed_factors < 0;

        my $base = $range_start + 2 * $idx;
        next if $prime_bases_only && !is_prime($base);

        if ($needed_factors == 0) {
            # Safe lower bound: r^n - 1 >= (r - 1)^n for all r >= 2, n >= 1 (1e-4 slack covers FP rounding)
            my $log_base_minus_one = log(ref($base) ? Rmpz_get_d($base) - 1 : $base - 1);
            next if $log_product_sums[$idx] < $exponent * $log_base_minus_one - 1e-4;

            my $product_gmp = (ref($sieved_products[$idx]) eq 'Math::GMPz')
                ? $sieved_products[$idx]
                : Math::GMPz->new($sieved_products[$idx]);
            return $base if Rmpz_cmp(compute_power_minus_one($base, $exponent), $product_gmp) == 0;
            next;
        }

        # Safe upper bound: r^n - 1 < r^n (1e-4 slack covers FP rounding in log sums)
        my $log_base = log(ref($base) ? Rmpz_get_d($base) : $base);
        next if $exponent * $log_base - $log_product_sums[$idx] + 1e-4 < $log_min_cofactor_table->[$needed_factors];

        my $product_gmp = (ref($sieved_products[$idx]) eq 'Math::GMPz')
            ? $sieved_products[$idx]
            : Math::GMPz->new($sieved_products[$idx]);
        my $full_value         = compute_power_minus_one($base, $exponent);
        my $remaining_cofactor = Math::GMPz->new();

        # Guaranteed exact division because every prime power in $product_gmp divides r^n - 1
        Rmpz_divexact($remaining_cofactor, $full_value, $product_gmp);
        next if Rmpz_cmp($remaining_cofactor, $min_cofactor_table->[$needed_factors]) < 0;

        return $base if verify_candidate_cyclotomically(
            $base, $needed_factors, $product_gmp, $mode, $sieve_limit, $cyclotomic_entries
        );
    }

    return undef;
}

# Core solver shared by all three public entry points.
# $mode must be one of: 'bigomega', 'omega', 'squarefree'.
sub find_smallest_base ($exponent, $mode, $prime_bases_only = 0, $sieve_limit = undef, $chunk_width = 100_000) {
    my ($exp_two_val) = factor_out_powers_of_two($exponent);

    # Identify exponents where odd bases can never satisfy the factor-count condition
    my $skip_odd = 0;
    if ($mode eq 'squarefree' && $exp_two_val >= 1) {
        $skip_odd = 1;    # 8 | (r^n - 1) for every odd r when n is even
    }
    elsif ($mode eq 'bigomega' && ($exponent == 2 || $exponent == 4)) {
        $skip_odd = 1;    # Omega(r^2 - 1) >= 3 and Omega(r^4 - 1) >= 5 for every odd r
    }
    elsif ($mode eq 'bigomega' && $exponent == 6 && $prime_bases_only) {
        return undef;     # r = 2, 3, 5 give Omega = 3, 5, 7; primes >= 7 give Omega >= 7
    }

    # r = 2 never works (2^n - 1 < 3^n for all n >= 1), so skipping odd bases leaves no primes
    return undef if $skip_odd && $prime_bases_only;

    $sieve_limit = 20_000 unless defined $sieve_limit;
    $sieve_limit = 0 if $sieve_limit < 0;

    my $smallest_odd_primes = find_next_primes_congruent_to_one(0, 1, $exponent);

    # Tight starting lower bound for even bases (requires n distinct odd primes in omega/squarefree modes)
    my $min_even_base = 4;
    if ($mode ne 'bigomega') {
        my $min_even_value = Math::GMPz->new(1);
        for my $odd_prime (@$smallest_odd_primes) {
            $min_even_value = mul_promoting_to_gmpz($min_even_value, $odd_prime);
        }
        Rmpz_add_ui($min_even_value, $min_even_value, 1);
        $min_even_base = ceil_integer_root($min_even_value, $exponent);
        $min_even_base = 4 if $min_even_base < 4;
        $min_even_base += 1 if $min_even_base % 2 != 0;
    }

    # Tight starting lower bound for odd bases (minimum LTE 2-adic factor plus n - 1 odd primes)
    my $min_odd_base = 3;
    if ($mode ne 'bigomega' && !$skip_odd) {
        my $min_odd_value = Math::GMPz->new(1);
        Rmpz_ui_pow_ui($min_odd_value, 2, ($exp_two_val >= 1) ? ($exp_two_val + 2) : 1);
        for my $prime_idx (0 .. $exponent - 2) {
            $min_odd_value = mul_promoting_to_gmpz($min_odd_value, $smallest_odd_primes->[$prime_idx]);
        }
        Rmpz_add_ui($min_odd_value, $min_odd_value, 1);
        $min_odd_base = ceil_integer_root($min_odd_value, $exponent);
        $min_odd_base = 3 if $min_odd_base < 3;
        $min_odd_base += 1 if $min_odd_base % 2 == 0;
    }

    my $factor_base        = build_sieve_factor_base($sieve_limit, $exponent);
    my $cyclotomic_entries = precompute_cyclotomic_metadata($exponent, $sieve_limit);
    my $tail_primes        = find_next_primes_congruent_to_one(
        $sieve_limit, 1, ($mode eq 'bigomega') ? 1 : $exponent
    );

    my @min_cofactor_table     = (Math::GMPz->new(1));
    my @log_min_cofactor_table = (0.0);
    if ($mode eq 'bigomega') {
        my $next_prime     = $tail_primes->[0];
        my $next_prime_gmp = Math::GMPz->new($next_prime);
        my $log_next_prime = log($next_prime);
        for my $needed (1 .. $exponent) {
            my $min_product = Math::GMPz->new();
            Rmpz_mul($min_product, $min_cofactor_table[-1], $next_prime_gmp);
            push @min_cofactor_table, $min_product;
            push @log_min_cofactor_table, $needed * $log_next_prime;
        }
    }
    else {
        for my $tail_prime (@$tail_primes) {
            my $min_product = Math::GMPz->new();
            Rmpz_mul($min_product, $min_cofactor_table[-1], Math::GMPz->new($tail_prime));
            push @min_cofactor_table, $min_product;
            push @log_min_cofactor_table, $log_min_cofactor_table[-1] + log($tail_prime);
        }
    }

    my $window_start = $skip_odd
        ? $min_even_base
        : (($prime_bases_only || $min_odd_base <= $min_even_base) ? $min_odd_base : $min_even_base);

    while (1) {
        my $window_end = $window_start + $chunk_width - 1;
        my $best_hit;

        if (!$skip_odd) {
            my $odd_start = ($min_odd_base > $window_start) ? $min_odd_base : $window_start;
            $best_hit = sieve_parity_chunk(
                $odd_start, $window_end, $exponent, $exp_two_val, $mode, $prime_bases_only,
                $sieve_limit, $factor_base, $cyclotomic_entries,
                \@min_cofactor_table, \@log_min_cofactor_table, 1
            );
        }

        if (!$prime_bases_only) {
            my $even_start = ($min_even_base > $window_start) ? $min_even_base : $window_start;
            # If an odd hit was found in this window, only check smaller even bases to confirm minimality
            my $even_end   = defined($best_hit) ? ($best_hit - 1) : $window_end;
            if ($even_start <= $even_end) {
                my $even_hit = sieve_parity_chunk(
                    $even_start, $even_end, $exponent, $exp_two_val, $mode, 0,
                    $sieve_limit, $factor_base, $cyclotomic_entries,
                    \@min_cofactor_table, \@log_min_cofactor_table, 0
                );
                $best_hit = $even_hit if defined $even_hit;
            }
        }

        return $best_hit if defined $best_hit;
        $window_start = $window_end + 1;
    }
}

# --- Public API ---

# Smallest r >= 2 with bigomega(r^n - 1) = n (or undef if none exists)
sub smallest_r_bigomega ($exponent, $prime_bases_only = 0, $sieve_limit = undef, $chunk_width = 5_000) {
    return find_smallest_base($exponent, 'bigomega', $prime_bases_only, $sieve_limit, $chunk_width);
}

# Smallest r >= 2 with omega(r^n - 1) = n (or undef if none exists)
sub smallest_r_omega ($exponent, $prime_bases_only = 0, $sieve_limit = undef, $chunk_width = 5_000) {
    return find_smallest_base($exponent, 'omega', $prime_bases_only, $sieve_limit, $chunk_width);
}

# Smallest r >= 2 with omega(r^n - 1) = bigomega(r^n - 1) = n (or undef if none exists)
sub smallest_r_squarefree ($exponent, $prime_bases_only = 0, $sieve_limit = undef, $chunk_width = 5_000) {
    return find_smallest_base($exponent, 'squarefree', $prime_bases_only, $sieve_limit, $chunk_width);
}

# Naive reference search for smallest r >= 1 with bigomega(r^n - 1) = n (no sieving or cyclotomic splitting)
sub find_smallest_base_bigomega_bruteforce ($exponent) {
    my $base  = Math::GMPz->new(1);
    my $value = Math::GMPz->new();
    while (1) {
        Rmpz_pow_ui($value, $base, $exponent);
        Rmpz_sub_ui($value, $value, 1);
        return $base if is_almost_prime($exponent, $value);
        Rmpz_add_ui($base, $base, 1);
    }
}

# Naive reference search for smallest r >= 1 with omega(r^n - 1) = n (no sieving or cyclotomic splitting)
sub find_smallest_base_omega_bruteforce ($exponent) {
    my $base  = Math::GMPz->new(1);
    my $value = Math::GMPz->new();
    while (1) {
        Rmpz_pow_ui($value, $base, $exponent);
        Rmpz_sub_ui($value, $value, 1);
        return $base if is_omega_prime($exponent, $value);
        Rmpz_add_ui($base, $base, 1);
    }
}

for my $n (1 .. 28) {
    my $term     = smallest_r_bigomega($n);
    my $term_str = defined($term) ? $term : 'undef';
    say "a($n) = $term_str";
}
