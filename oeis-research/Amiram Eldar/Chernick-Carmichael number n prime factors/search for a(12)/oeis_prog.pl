#!/usr/bin/perl

# Daniel Suteu (with assistance from Google Gemini and Claude AI)
# Date: 10 December 2026
# https://oeis.org/A318646

# Least Chernick's "universal form" Carmichael number with n prime factors (OEIS A318646):
#
#   C_n(m) = (6*m + 1) * (12*m + 1) * Product_{i=1..n-2} (9 * 2^i * m + 1)
#
# By Chernick's theorem (1939), C_n(m) is a Carmichael number whenever all n linear factors
# are simultaneously prime and 2^max(0, n-4) | m. Substituting m = 2^max(0, n-4) * m' enforces
# this divisibility condition and reduces the search space for m'.
#
# Algorithm (Simultaneous Prime Linear Forms Sieve):
#   1. Modular admissibility & selectivity ranking (build_sieve):
#      A prime p divides a_i*m + b_i iff m == -b_i * a_i^(-1) (mod p). For each small prime p,
#      we compute the admissible residue set S_p of residues avoiding all linear forms, and rank
#      primes by selectivity log(p / |S_p|) / log(|S_p|) (bits filtered per bit of wheel growth).
#
#   2. Bucket-sorted CRT wheel lifting (grow_wheel):
#      Starting from the most selective primes, we lift admissible residues via the Chinese
#      Remainder Theorem into a sorted residue list R (mod M), M = prod(p). Grouping lifted
#      residues by quotient step t in 0..p-1 produces R in ascending order without sorting.
#      The sieve state is cached across calls with identical forms so find_first() reuses it
#      as the search interval doubles.
#
#   3. Packed bit-sieve table cascade (build_tables):
#      Subsequent primes are grouped into composite moduli Q = prod(p) <= 2^27, and their
#      combined admissibility masks are bit-packed into Q/8-byte strings for O(1) vec() lookups.
#
#   4. Hybrid primality testing (linear_form_primes_in_range):
#      Linear forms are partitioned into native 64-bit-safe forms (< 2^61, tested directly via
#      is_prime) and arbitrary-precision forms (pre-filtered via BPSW is_prob_prime before exact
#      is_prime), sorted smallest-first so composite candidates fail early. Any candidate m
#      where a_i*m + b_i equals a sieved prime p itself is checked separately.

use 5.036;
use ntheory qw(:all);
use Math::GMPz;

prime_set_config(bigint => 'Math::GMPz');

use constant {
              NATIVE_LIMIT => 1 << 61,    # upper bound ensuring a*m + b fits in signed 64-bit integers
              MAX_WHEEL    => 1 << 23,    # maximum number of residues stored in the CRT wheel
              TABLE_SIZE   => 1 << 27,    # maximum period Q of one bit-sieve table (Q/8 bytes)
              MAX_TABLES   => 8,          # maximum number of bit-sieve tables in the cascade
             };

# Binary search: returns the first index i where $sorted_vals->[i] >= $target.
sub lower_bound ($sorted_vals, $target) {
    my ($lo, $hi) = (0, scalar @$sorted_vals);
    while ($lo < $hi) {
        my $mid = ($lo + $hi) >> 1;
        cmpint($sorted_vals->[$mid], $target) < 0 ? ($lo = $mid + 1) : ($hi = $mid);
    }
    return $lo;
}

# Returns true iff a*m + b is prime for all native and multi-precision forms [a, b].
sub is_prime_tuple ($m, $native_forms, $big_forms) {
    for my $form (@$native_forms) {
        return 0 if !is_prime($form->[0] * $m + $form->[1]);
    }
    my @big_vals;
    for my $form (@$big_forms) {
        my $val = muladdint($form->[0], $m, $form->[1]);
        return 0 if !is_prob_prime($val);    # fast BPSW pre-filter before exact primality proof
        push @big_vals, $val;
    }
    for my $val (@big_vals) {
        return 0 if !is_prime($val);
    }
    return 1;
}

# Initializes sieve data for coprime linear forms: computes admissible residues mod p for small
# primes and sorts primes in descending order of selectivity.
sub build_sieve ($forms) {
    my @prime_pool;
    for my $prime (@{primes(nth_prime(2 * @$forms + 80))}) {
        my @forbidden;
        for my $form (@$forms) {
            my $a_mod_p = modint($form->[0], $prime) or next;

            # Exclude m == -b / a (mod p), where p divides a*m + b.
            my $bad_res = mulmod(subint($prime, modint($form->[1], $prime)), invmod($a_mod_p, $prime), $prime);
            $forbidden[$bad_res] = 1;
        }
        my @admissible     = grep { !$forbidden[$_] } 0 .. $prime - 1;
        my $num_admissible = @admissible;
        next if $num_admissible == $prime;    # prime imposes no modular constraint

        my $selectivity =
            $num_admissible == 0 ? 2e9
          : $num_admissible == 1 ? 1e9 - $prime
          :                        log($prime / $num_admissible) / log($num_admissible);

        push @prime_pool, [$prime, \@admissible, $selectivity];
    }

    return {
            primes      => [sort { $b->[2] <=> $a->[2] } @prime_pool],
            wheel_count => 0,
            modulus     => 1,
            residues    => [0],
            table_cache => {},
           };
}

# Extends the CRT wheel (modulus M, sorted residues R) with the next most selective primes
# while the expected candidate reduction outweighs the cost of expanding the wheel.
sub grow_wheel ($sieve, $range_width) {
    my $prime_pool = $sieve->{primes};

    while ($sieve->{wheel_count} < @$prime_pool && @{$sieve->{residues}}) {
        my ($prime, $admissible) = @{$prime_pool->[$sieve->{wheel_count}]};
        my ($modulus, $residues, $num_admissible) = (@$sieve{qw(modulus residues)}, scalar @$admissible);

        # Stop if the wheel would exceed MAX_WHEEL or if expansion cost exceeds filtering gain.
        last
          if @$residues * $num_admissible > MAX_WHEEL
          || cmpint(mulint(mulint($modulus, $num_admissible), $prime * 3), mulint($range_width, ($prime - $num_admissible) * 10)) >= 0;

        # Lift r (mod M) to x = r + M*t (mod M*p) with t in 0..p-1.
        # Requiring x == s (mod p) for s in S_p gives t == (s - r) * M^(-1) (mod p).
        # Bucketing by t keeps residues in [t*M, (t+1)*M - 1] sorted automatically.
        my $mod_inv          = invmod(modint($modulus, $prime), $prime);
        my @scaled_s         = map { mulmod($_, $mod_inv, $prime) } @$admissible;
        my @step_offsets     = map { mulint($modulus, $_) } 0 .. $prime - 1;
        my @valid_steps_from = map {
            my $scaled_r = $_;
            [map { modint(subint($_, $scaled_r), $prime) } @scaled_s]
        } 0 .. $prime - 1;

        my @buckets = map { [] } 1 .. $prime;
        for my $residue (@$residues) {
            my $scaled_r = mulmod(modint($residue, $prime), $mod_inv, $prime);
            push @{$buckets[$_]}, addint($residue, $step_offsets[$_]) for @{$valid_steps_from[$scaled_r]};
        }

        $sieve->{residues}    = [map { @$_ } @buckets];
        $sieve->{modulus}     = mulint($modulus, $prime);
        $sieve->{table_cache} = {};
        $sieve->{wheel_count}++;
    }
}

# Builds a bit-packed admissibility table of period Q = prod(p) for a group of primes.
# Bit i is 1 iff (i mod p) is admissible for every prime p in the group.
sub make_table ($prime_group) {
    my $period = vecprod(map { $_->[0] } @$prime_group);
    my $bitmask;
    for my $entry (@$prime_group) {
        my ($prime, $admissible) = @$entry;
        my $pattern = "\0" x $prime;
        substr($pattern, $_, 1, "\1") for @$admissible;
        my $repeated = $pattern x divint($period, $prime);
        $bitmask = defined $bitmask ? ($bitmask &. $repeated) : $repeated;
    }
    return [$period, pack('b*', $bitmask)];
}

# Groups remaining selective primes into bit-sieve tables while period Q <= 5 * expected candidates.
sub build_tables ($sieve, $range_width) {
    my ($modulus, $residues, $prime_pool, $wheel_count) = @$sieve{qw(modulus residues primes wheel_count)};
    my @sieved_primes = @{$prime_pool}[0 .. $wheel_count - 1];
    return ([], [], \@sieved_primes) if !@$residues;

    my $est_candidates = (0 + "$range_width") * @$residues / (0 + "$modulus");
    my (@periods, @tables);

    for (my $idx = $wheel_count ; $idx < @$prime_pool && @tables < MAX_TABLES ;) {
        my $max_period = $est_candidates * 5;
        $max_period = TABLE_SIZE if $max_period > TABLE_SIZE;

        my ($group_period, $pass_rate, @group) = (1, 1);
        while ($idx < @$prime_pool && $group_period * $prime_pool->[$idx][0] <= $max_period) {
            my $entry = $prime_pool->[$idx++];
            push @group, $entry;
            $group_period = mulint($group_period, $entry->[0]);
            $pass_rate *= @{$entry->[1]} / $entry->[0];
        }
        last if !@group || $pass_rate > 0.9;

        my $cache_key   = join ',', map { $_->[0] } @group;
        my $table_entry = ($sieve->{table_cache}{$cache_key} //= make_table(\@group));
        push @periods,       $table_entry->[0];
        push @tables,        $table_entry->[1];
        push @sieved_primes, @group;
        $est_candidates *= $pass_rate;
    }

    return (\@periods, \@tables, \@sieved_primes);
}

# Finds all integers m in [$min_m, $max_m] (or only the smallest if $only_first is true)
# such that a*m + b is prime for every [a, b] in $terms.
sub linear_form_primes_in_range ($min_m, $max_m, $terms, $only_first = 0) {
    ($min_m, $max_m) = (addint($min_m, 0), addint($max_m, 0));
    return [] if cmpint($min_m, $max_m) > 0 || !@$terms;

    # Normalize terms and handle degenerate forms (a == 0 or gcd(a, b) > 1).
    my @terms = map { [addint($_->[0], 0), addint($_->[1], 0)] } @$terms;
    my @forms;
    for my $term (@terms) {
        my ($a, $b) = @$term;
        if (cmpint($a, 0) == 0) {
            return [] if !is_prime($b);
            next;
        }
        my $common = gcd($a, $b);
        if (cmpint($common, 1) > 0) {

            # If g = gcd(a, b) > 1, then g | a*m + b, so a*m + b can be prime only if it equals g.
            my ($fixed_m, $rem) = divrem(subint($common, $b), $a);
            return [] if cmpint($rem, 0) != 0;
            return (cmpint($min_m, $fixed_m) <= 0 && cmpint($fixed_m, $max_m) <= 0 && is_prime_tuple($fixed_m, [], \@terms))
              ? [$fixed_m]
              : [];
        }
        push @forms, $term;
    }

    # If all forms were constant primes, every integer in [$min_m, $max_m] is a solution.
    if (!@forms) {
        my @all;
        for (my $m = $min_m ; cmpint($m, $max_m) <= 0 ; $m = addint($m, 1)) {
            push @all, $m;
            last if $only_first;
        }
        return \@all;
    }

    # Reuse the cached wheel and bit-sieve tables when called repeatedly on the same forms.
    state $cached_key = '';
    state $sieve;
    my $forms_key = join ';', map { "$_->[0],$_->[1]" } @forms;
    ($cached_key, $sieve) = ($forms_key, build_sieve(\@forms)) if $forms_key ne $cached_key;

    my $range_width = addint(subint($max_m, $min_m), 1);
    grow_wheel($sieve, $range_width);
    my ($modulus, $residues) = @$sieve{qw(modulus residues)};
    my ($periods, $tables, $sieved_primes) = build_tables($sieve, $range_width);

    # Partition forms into 64-bit-safe native forms and arbitrary-precision forms, sorted smallest-first.
    my $residue_is_native = cmpint($modulus, NATIVE_LIMIT) < 0;
    my $m_is_native       = $residue_is_native && cmpint(absint($min_m), NATIVE_LIMIT) < 0 && cmpint(absint($max_m), NATIVE_LIMIT) < 0;
    my $max_abs_m         = $m_is_native ? (cmpint(absint($min_m), absint($max_m)) > 0 ? absint($min_m) : absint($max_m)) : 0;

    my (@native_forms, @big_forms);
    for my $form (@forms) {
        my ($a, $b) = @$form;
        if (   $m_is_native
            && cmpint(absint($a), NATIVE_LIMIT) < 0
            && cmpint(absint($b), NATIVE_LIMIT) < 0
            && ($max_abs_m == 0 || cmpint(absint($a), divint(NATIVE_LIMIT - 1 - absint($b), $max_abs_m)) <= 0)) {
            push @native_forms, $form;
        }
        else {
            push @big_forms, $form;
        }
    }

    my $by_magnitude = sub { cmpint(absint($a->[0]), absint($b->[0])) || cmpint(absint($a->[1]), absint($b->[1])) };
    @native_forms = sort $by_magnitude @native_forms;
    @big_forms    = sort $by_magnitude @big_forms;
    @forms        = (@native_forms, @big_forms);

    # The sieve excludes m whenever p | a*m + b, which also removes the prime self-hit a*m + b = p.
    # Recover and test any integer m = (p - b) / a in [$min_m, $max_m] for sieved primes p.
    my %prime_hits;
    for my $entry (@$sieved_primes) {
        my $prime = $entry->[0];
        for my $form (@forms) {
            my ($cand_m, $rem) = divrem(subint($prime, $form->[1]), $form->[0]);
            next if cmpint($rem, 0) != 0;
            $prime_hits{$cand_m} = $cand_m if cmpint($cand_m, $min_m) >= 0 && cmpint($cand_m, $max_m) <= 0;
        }
    }
    my @solutions = grep { is_prime_tuple($_, \@native_forms, \@big_forms) } values %prime_hits;

    # Scan each wheel period [base, base + M - 1] intersecting [$min_m, $max_m].
    my @tables     = @$tables;
    my $num_tables = $#tables;
    my $offset     = modint($min_m, $modulus);

    for (my $base = subint($min_m, $offset) ; @$residues && cmpint($base, $max_m) <= 0 ; $base = addint($base, $modulus)) {
        my $lo_idx      = cmpint($base,                 $min_m) < 0   ? lower_bound($residues, subint($min_m, $base))            : 0;
        my $hi_idx      = cmpint(subint($max_m, $base), $modulus) < 0 ? lower_bound($residues, addint(subint($max_m, $base), 1)) : scalar(@$residues);
        my @base_mods   = map { modint($base, $_) } @$periods;
        my $found_first = 0;

      RESIDUE:
        for my $residue (@$residues[$lo_idx .. $hi_idx - 1]) {
            for my $i (0 .. $num_tables) {
                my $res_mod = $residue_is_native ? $residue : modint($residue, $periods->[$i]);
                vec($tables[$i], ($base_mods[$i] + $res_mod) % $periods->[$i], 1) or next RESIDUE;
            }
            my $cand_m = $m_is_native ? $base + $residue : addint($base, $residue);
            next if !is_prime_tuple($cand_m, \@native_forms, \@big_forms);
            push @solutions, $cand_m;
            if ($only_first) {
                $found_first = 1;
                last;
            }
        }
        last if $found_first;
    }

    my @sorted_solutions = sort { cmpint($a, $b) } @solutions;
    return $only_first ? (@sorted_solutions ? [$sorted_solutions[0]] : []) : \@sorted_solutions;
}

# Finds the least m >= $start such that all linear forms are simultaneously prime,
# doubling the search interval on each miss while reusing the cached wheel.
sub find_first ($forms, $start = 1) {
    my ($low, $high) = ($start, mulint($start, 2));
    while (1) {
        my $solutions = linear_form_primes_in_range($low, $high, $forms, 1);
        return $solutions->[0] if @$solutions;
        ($low, $high) = (addint($high, 1), mulint(2, $high));
    }
}

# Computes the least Chernick universal-form Carmichael number with n prime factors.
sub chernick_carmichael ($num_factors) {
    my $power_of_two = 1 << ($num_factors > 4 ? $num_factors - 4 : 0);
    my @base_coeffs  = (6, 12, map { mulint(9, 1 << $_) } 1 .. $num_factors - 2);
    my $scaled_forms = [map { [mulint($_, $power_of_two), 1] } @base_coeffs];
    my $m            = mulint(find_first($scaled_forms), $power_of_two);
    return vecprod(map { muladdint($m, $_, 1) } @base_coeffs);
}

say "a($_) = ", chernick_carmichael($_) for 3 .. 13;
