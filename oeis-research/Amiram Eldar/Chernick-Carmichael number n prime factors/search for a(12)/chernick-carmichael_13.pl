#!/usr/bin/perl

# Find the integers m in [A, B] (or the least m >= 1) for which all the linear forms
#
#   a_1*m + b_1,  a_2*m + b_2,  ...,  a_k*m + b_k
#
# are simultaneously prime (Dickson's conjecture / Schinzel's Hypothesis H).
#
# Tuned for n = 13 Chernick's universal form Carmichael numbers:
#   - Decouples m-precision from form-value precision: m, M, R, and table lookups stay in
#     native 64-bit integer mode (`use integer`) all the way up to 2^61 even when a_i*m + b_i
#     exceeds 2^64 (evaluated directly via XS muladdint() without Math::GMPz object overhead).
#   - Expands the prime pool and table budget (MAX_TABLES = 22) for k = 13 forms.
#   - Uses native integer arithmetic in grow_wheel() and eliminates temporary @rho allocations.

# New terms found:
#   a(12) = 40066029815651840
#   a(13) = 415088406105584640

use utf8;
use 5.036;
use ntheory     qw(:all);
use Time::HiRes qw(time);
use Test::More  tests => 44;

use Math::GMPz;
prime_set_config(bigint => 'Math::GMPz');

use constant {
    NATIVE      => 1 << 61,    # native 64-bit IV threshold
    MAX_WHEEL   => 1 << 25,    # maximum number of wheel residues (covers p <= 37 for n = 13: |R| = 21.9M)
    TABLE_BYTES => 1 << 27,    # maximum size of one sieve table (128 MB)
    MAX_TABLES  => 22,         # pack primes up to ~389 for k = 13 forms
};

# Index of the first element >= x in the sorted array R
sub lower_bound ($R, $x, $native = 1) {
    my ($lo, $hi) = (0, scalar @$R);
    if ($native) {
        while ($lo < $hi) {
            my $mid = ($lo + $hi) >> 1;
            $R->[$mid] < $x ? ($lo = $mid + 1) : ($hi = $mid);
        }
    }
    else {
        while ($lo < $hi) {
            my $mid = ($lo + $hi) >> 1;
            cmpint($R->[$mid], $x) < 0 ? ($lo = $mid + 1) : ($hi = $mid);
        }
    }
    return $lo;
}

# Sieve state of a set of forms (coprime a, b; a != 0): the primes p, with their admissible
# residues S_p, most selective first, and the wheel (M, R) built so far from the first n of them.
sub new_sieve ($forms) {
    my @pool;
    my $prime_limit = nth_prime(@$forms*2 + 4 * MAX_TABLES + 12);
    foreach my $p (@{primes($prime_limit)}) {
        my %bad;
        foreach my $f (@$forms) {
            my $am = modint($f->[0], $p) or next;
            $bad{mulmod($p - modint($f->[1], $p), invmod($am, $p), $p)} = 1;    # m == -b/a (mod p)
        }
        my @S = grep { !$bad{$_} } 0 .. $p - 1;
        my $s = @S;
        next if $s == $p;
        push @pool, [$p, \@S, $s == 0 ? 2e9 : $s == 1 ? 1e9 - $p : log($p / $s) / log($s)];
    }
    return {pool => [sort { $b->[2] <=> $a->[2] } @pool], n => 0, M => 1, R => [0], tab => {}};
}

# Extend the wheel with the next prime p while that pays off
sub grow_wheel ($st, $W) {
    my $pool = $st->{pool};
    while ($st->{n} < @$pool) {
        my ($p, $S) = @{$pool->[$st->{n}]};
        my ($M, $R, $s) = (@$st{qw(M R)}, scalar @$S);
        last if @$R * $s > MAX_WHEEL;
        last if cmpint(mulint($M, $s * $p * 3), mulint($W, ($p - $s) * 10)) >= 0;

        my $Minv   = invmod(modint($M, $p), $p);
        my @sigma  = map { mulmod($_, $Minv, $p) } @$S;
        my @Mt     = map { mulint($M, $_) } 0 .. $p - 1;
        my @T      = map {
            my $rho = $_;
            [map { ($_ - $rho) % $p } @sigma]
        } 0 .. $p - 1;
        my @bucket = map { [] } 1 .. $p;

        if (cmpint(mulint($M, $p), NATIVE) < 0) {
            foreach my $r (@$R) {
                push @{$bucket[$_]}, $r + $Mt[$_] for @{$T[($r % $p) * $Minv % $p]};
            }
        }
        else {
            foreach my $r (@$R) {
                my $rho = mulmod(modint($r, $p), $Minv, $p);
                push @{$bucket[$_]}, addint($r, $Mt[$_]) for @{$T[$rho]};
            }
        }

        $st->{R}   = [map { @$_ } @bucket];
        $st->{M}   = mulint($M, $p);
        $st->{tab} = {};
        $st->{n}++;
    }
}

# Byte table of period Q = prod(p): 1 iff (i mod p) is in S_p for every prime p of the group.
sub make_table ($group) {
    my $Q   = vecprod(map { $_->[0] } @$group);
    my $tab = "\1" x $Q;
    foreach my $g (@$group) {
        my ($p, $S) = @$g;
        my $pattern = "\0" x $p;
        substr($pattern, $_, 1, "\1") for @$S;
        $tab &.= $pattern x ($Q / $p);
    }
    return [$Q, $tab];
}

sub all_prime ($m, $terms) {
    foreach my $t (@$terms) {
        return 0 if !is_prime(muladdint($t->[0], $m, $t->[1]));
    }
    return 1;
}

# Sorted list of the m in [A, B] with a*m + b prime for every [a, b] in $terms.
# With $first true, the list has only the least such m (or none).
sub linear_form_primes_in_range ($A, $B, $terms, $first = 0) {
    ($A, $B) = (addint($A, 0), addint($B, 0));
    return [] if cmpint($A, $B) > 0 || !@$terms;

    my @terms = map { [addint($_->[0], 0), addint($_->[1], 0)] } @$terms;
    my @forms;
    foreach my $t (@terms) {
        my ($a, $b) = @$t;
        if (cmpint($a, 0) == 0) {    # constant form
            return [] if !is_prime($b);
            next;
        }
        my $g = gcd($a, $b);
        if (cmpint($g, 1) > 0) {     # g | a*m + b: prime only if it equals g, which fixes m
            my ($m0, $rem) = divrem(subint($g, $b), $a);
            return [] if cmpint($rem, 0) != 0;
            my $in_range = cmpint($A, $m0) <= 0 && cmpint($m0, $B) <= 0;
            return ($in_range && all_prime($m0, \@terms)) ? [$m0] : [];
        }
        push @forms, $t;
    }
    if (!@forms) {
        return [$A] if $first;
        my @all;
        for (my $m = $A ; cmpint($m, $B) <= 0 ; $m = addint($m, 1)) {
            push @all, $m;
        }
        return \@all;
    }

    state $key = '';
    state $st;
    my $k = join ';', map { "$_->[0],$_->[1]" } @forms;
    ($key, $st) = ($k, new_sieve(\@forms)) if $k ne $key;

    my $W = addint(subint($B, $A), 1);
    grow_wheel($st, $W);
    my ($M, $R, $pool) = @$st{qw(M R pool)};

    # Largest forms first for fastest primality rejection
    my @F = reverse sort { cmpint(absint($b->[0]), absint($a->[0])) || cmpint(absint($b->[1]), absint($a->[1])) } @forms;

    # Separate m-native (base, r, m fit in signed 63-bit IV) from form-native (a*m + b fits in 63-bit IV)
    my $m_native = cmpint(absint($A), NATIVE) < 0
                && cmpint(absint($B), NATIVE) < 0
                && cmpint(addint(absint($B), $M), NATIVE) < 0;

    my $form_native = 0;
    if ($m_native) {
        ($A, $B, $M) = (0 + "$A", 0 + "$B", 0 + "$M");
        my $mm = abs($A) > abs($B) ? abs($A) : abs($B);
        $form_native = 1;
        foreach my $f (@F) {
            if (   cmpint(absint($f->[0]), 1 << 30) >= 0
                || cmpint(absint($f->[1]), NATIVE) >= 0
                || cmpint(addint(mulint(absint($f->[0]), $mm), absint($f->[1])), NATIVE) >= 0)
            {
                $form_native = 0;
                last;
            }
        }
    }

    # Tables for the next most selective primes, as long as their size is within 5 * candidates.
    my $max_pass = $form_native ? 0.86 : 0.92;
    my (@tab, @Q);
    my @used = @{$pool}[0 .. $st->{n} - 1];
    if ($m_native) {
        my $cand = (0 + "$W") * @$R / $M;
        my $i    = $st->{n};
        while ($i < @$pool and @tab < MAX_TABLES) {
            my $Qmax = $cand * 5;
            $Qmax = TABLE_BYTES if $Qmax > TABLE_BYTES;
            my @group;
            my ($Qg, $pass) = (1, 1);
            while ($i < @$pool and $Qg * $pool->[$i][0] <= $Qmax) {
                my $g = $pool->[$i++];
                push @group, $g;
                $Qg   *= $g->[0];
                $pass *= @{$g->[1]} / $g->[0];
            }
            last if !@group || $pass > $max_pass;
            my $t = ($st->{tab}{join ',', map { $_->[0] } @group} //= make_table(\@group));
            push @Q,    $t->[0];
            push @tab,  $t->[1];
            push @used, @group;
            $cand *= $pass;
        }
    }

    my $chain = $form_native
      ? join(' && ', map { "is_prime($F[$_][0]*\$m+$F[$_][1])" } 0 .. $#F)
      : join(' && ', map { "is_prime(muladdint('$F[$_][0]',\$m,'$F[$_][1]'))" } 0 .. $#F);
    my $test = eval "sub (\$m) { $chain }" // die $@;

    # A sieve prime p may itself be the value of a form: m = (p - b)/a is not in the wheel
    my %exc;
    foreach my $g (@used) {
        my $p = $g->[0];
        foreach my $f (@forms) {
            my ($a, $b) = @$f;
            my ($m, $rem) = divrem(subint($p, $b), $a);
            next if cmpint($rem, 0) != 0;
            $exc{$m} = $m if cmpint($m, $A) >= 0 && cmpint($m, $B) <= 0;
        }
    }
    my @sol = grep { $test->($_) } values %exc;

    # scan(): the wheel residues r of one period, rejected by the tables, then tested
    my @q;
    my $m_expr  = $m_native ? '$base + $r'     : 'addint($base, $r)';
    my $lookups = join "\n", map { "vec(\$tab[$_], (\$q[$_] + \$r) % $Q[$_], 8) or next;" } 0 .. $#tab;
    my $scan    = eval <<"CODE" // die $@;
    sub (\$lo, \$hi, \$base) {
        foreach my \$r (\@\$R[\$lo .. \$hi - 1]) {
            $lookups
            my \$m = $m_expr;
            $chain or next;
            push \@sol, \$m;
            return 1 if \$first;
        }
        return 0;
    }
CODE

    my $rem = modint($A, $M);
    if ($m_native) {
        for (my $base = $A - $rem ; @$R && $base <= $B ; $base += $M) {
            my $lo = $base < $A      ? lower_bound($R, $A - $base, 1)      : 0;
            my $hi = $B - $base < $M ? lower_bound($R, $B - $base + 1, 1)  : scalar(@$R);
            @q = map { $base % $_ } @Q;
            last if $scan->($lo, $hi, $base) && $first;
        }
    }
    else {
        for (my $base = subint($A, $rem) ; @$R && cmpint($base, $B) <= 0 ; $base = addint($base, $M)) {
            my $lo = cmpint($base, $A) < 0 ? lower_bound($R, subint($A, $base), 0) : 0;
            my $hi = cmpint(subint($B, $base), $M) < 0 ? lower_bound($R, addint(subint($B, $base), 1), 0) : scalar(@$R);
            @q = map { modint($base, $_) } @Q;
            last if $scan->($lo, $hi, $base) && $first;
        }
    }

    my %seen;
    my @out = sort { cmpint($a, $b) } grep { !$seen{$_}++ } @sol;
    return $first ? [grep { defined } $out[0]] : \@out;
}

# The least m >= A such that all the forms are prime (the range doubles, the wheel is reused).
sub find_first ($forms, $A = 1) {
    my $B = cmpint($A, 1 << 10) < 0 ? (1 << 10) : mulint(2, $A);
    while (1) {
        my $t0  = time();
        say "Sieving: [$A, $B]";
        my $sol = linear_form_primes_in_range($A, $B, $forms, 1);
        printf "  elapsed: %.2fs\n", time() - $t0;
        return $sol->[0] if @$sol;
        ($A, $B) = (addint($B, 1), mulint(2, $B));
    }
}

# Least k such that (multiple*r)*k + alpha is prime for all r = 1..n
sub f ($n, $multiple = 1, $alpha = 1) {
    return find_first([map { [$multiple * $_, $alpha] } 1 .. $n]);
}

# Reference implementation, for the tests
sub brute ($A, $B, $terms) {
    my @sol;
    for (my $m = addint($A, 0) ; cmpint($m, $B) <= 0 ; $m = addint($m, 1)) {
        push @sol, $m if all_prime($m, $terms);
    }
    return \@sol;
}

is_deeply(linear_form_primes_in_range(1, 41, [[1, 41]]),                                           [2, 6, 12, 18, 20, 26, 30, 32, 38]);
is_deeply(linear_form_primes_in_range(1, 50, [[1, 1]]),                                            [1, 2, 4, 6, 10, 12, 16, 18, 22, 28, 30, 36, 40, 42, 46]);
is_deeply(linear_form_primes_in_range(1, 100, [[1, 1], [2, 1]]),                                   [1, 2, 6, 18, 30, 36, 78, 96]);
is_deeply(linear_form_primes_in_range(1, 1000, [[1, 1], [2, 1], [3, 1]]),                          [2, 6, 36, 210, 270, 306, 330, 336, 600, 726]);
is_deeply(linear_form_primes_in_range(1, 10000, [[1, 1], [2, 1], [3, 1], [4, 1]]),                 [330, 1530, 3060, 4260, 4950, 6840]);
is_deeply(linear_form_primes_in_range(1, 12000, [[1, 1], [2, 1], [3, 1], [4, 1], [5, 1]]),         [10830]);
is_deeply(linear_form_primes_in_range(9538620, 9993270, [[1, 1], [2, 1], [3, 1], [4, 1], [5, 1]]), [9538620, 9780870, 9783060, 9993270]);
is_deeply(linear_form_primes_in_range(9538620 + 1, 9993270, [[1, 1], [2, 1], [3, 1], [4, 1], [5, 1]]), [9780870, 9783060, 9993270]);
is_deeply(linear_form_primes_in_range(1, 1000, [[1, -1], [2, -1], [3, -1]]),           [4, 6, 24, 30, 84, 90, 174, 234, 240, 294, 420, 660, 954]);
is_deeply(linear_form_primes_in_range(1, 10000, [[1, -1], [2, -1], [3, -1], [4, -1]]), [6, 90, 1410, 1890]);
is_deeply(linear_form_primes_in_range(1, 500, [[2, -1], [4, -1], [6, -1]]),            [2, 3, 12, 15, 42, 45, 87, 117, 120, 147, 210, 330, 477]);
is_deeply(linear_form_primes_in_range(1, 500, [[2, 1], [4, 3], [8, 7]]),               [2, 5, 20, 44, 89, 179, 254, 359]);
is_deeply(linear_form_primes_in_range(1, 500, [[2, -1], [4, -1], [8, -1]]),            [3, 6, 21, 45, 90, 180, 255, 360]);
is_deeply(linear_form_primes_in_range(1, 500, [[2, -1], [4, -1], [8, -1], [16, -1]]),  [3, 45, 90, 180, 255]);
is_deeply(linear_form_primes_in_range(1, 500, [[17, 1], [23, 5]]),                     [18, 24, 66, 126, 186, 216, 378, 384, 426]);
#<<<
is_deeply(linear_form_primes_in_range(1, 500, [[17, 4], [15, -8], [19, 2]]), [5, 9, 11, 65, 75, 105, 125, 159, 191, 221, 231, 291, 341, 369, 419, 461, 471, 479]);
is_deeply(linear_form_primes_in_range(1, 500, [[17, 4], [15, +8], [19, 2]]), [5, 11, 45, 65, 105, 159, 161, 189, 221, 275, 291, 299, 431, 479]);
#>>>

# Edge-case regression tests (large negative offset, constant forms, non-coprime forms)
is_deeply(linear_form_primes_in_range(1_000_000, 1_000_010, [[1, -1_000_000]]), [1_000_002, 1_000_003, 1_000_005, 1_000_007]);
is_deeply(linear_form_primes_in_range(600, 603, [[0, 2]]),                      [600, 601, 602, 603]);
is_deeply(linear_form_primes_in_range(600, 603, [[0, 4]]),                      []);
is_deeply(linear_form_primes_in_range(-5, 5, [[2, 4], [1, 2]]),                 []);
is_deeply(linear_form_primes_in_range(-5, 5, [[2, 4], [1, 3]]),                 [-1]);
is_deeply([map { f($_, 1,  +1) } 1 .. 8], [1, 1, 2, 330,  10830, 25410,  512820,  512820]);                                                          # A088250
is_deeply([map { f($_, 1,  -1) } 1 .. 8], [3, 3, 4, 6,    6,     154770, 2894220, 2894220]);                                                         # A088651
is_deeply([map { f($_, 9,  +1) } 1 .. 8], [2, 2, 4, 170,  9860,  23450,  56980,   56980]);                                                           # A372238
is_deeply([map { f($_, 2,  -1) } 1 .. 8], [2, 2, 2, 3,    3,     77385,  1447110, 1447110]);                                                         # A124492
is_deeply([map { f($_, 2,  +1) } 1 .. 8], [1, 1, 1, 165,  5415,  12705,  256410,  256410]);                                                          # A071576
is_deeply([map { f($_, $_, +1) } 1 .. 8], [1, 1, 2, 765,  2166,  4235,   73260,   2780085]);
is_deeply([map { f($_, $_, -1) } 1 .. 8], [3, 2, 2, 3225, 18,    25795,  413460,  7505190]);
is_deeply([map { f($_, $_, -13) } 1 .. 6],                               [15, 8, 6, 15, 24, 2800]);
is_deeply([map { f($_, $_, +13) } 1 .. 6],                               [4, 12, 10, 90, 18, 40705]);
is_deeply([map { f($_, $_, -23) } 1 .. 6],                               [25, 13, 10, 255, 6, 5]);
is_deeply([map { f($_, $_, +23) } 1 .. 6],                               [6, 9, 10, 60, 48, 13300]);
is_deeply([map { f($_, 1, +23) } 1 .. 6],                                [6, 18, 30, 210, 240, 79800]);
is_deeply([map { f($_, 1, -23) } 1 .. 8],                                [25, 26, 30, 30, 30, 30, 142380, 1319010]);
is_deeply([map { f($_, 1, +101) } 1 .. 6],                               [2, 6, 96, 180, 3990, 1683990]);
is_deeply([map { f($_, 1, -101) } 1 .. 6],                               [103, 104, 104, 240, 3630, 78540]);
is_deeply(linear_form_primes_in_range(1, 1e3, [[2, 1], [4, 1], [6, 1]]), [1, 3, 18, 105, 135, 153, 165, 168, 300, 363, 585, 618, 648, 765, 828]);    # A124408
is_deeply(linear_form_primes_in_range(1, 1e4, [[2, 1], [4, 1], [6, 1], [8, 1]]),          [165, 765, 1530, 2130, 2475, 3420, 5415, 7695, 9060]);     # A124409
is_deeply(linear_form_primes_in_range(1, 1e5, [[2, 1], [4, 1], [6, 1], [8, 1], [10, 1]]), [5415, 12705, 13020, 44370, 82950, 98280]);                # A124410
is_deeply(linear_form_primes_in_range(1, 1e6, [[2, 1], [4, 1], [6, 1], [8, 1], [10, 1], [12, 1]]), [12705, 13020, 105525, 256410, 966840]);          # A124411

# Edge cases: a sieve prime that is a form value, impossible residues, huge values
is_deeply(linear_form_primes_in_range(1, 100, [[1, 0], [1, 1]]), [2]);
is_deeply(linear_form_primes_in_range(1,   100, [[1,  0], [1,  2], [1, 6]]), brute( 1,  100, [[1,  0], [1,  2], [1, 6]]));
is_deeply(linear_form_primes_in_range(-50, 50,  [[-3, 7], [2, -1], [5, 4]]), brute(-50, 50,  [[-3, 7], [2, -1], [5, 4]]));

my $from = 2251799813685257;
foreach my $n (14) {
    say "Searching for a($n)";
    my $v     = $n > 4 ? $n - 4 : 0;    # 2^v | m: substitute m = 2^v * m', which also helps the wheel
    my $terms = [map { [$_ * (1 << $v), 1] } (6, 12, map { 9 * (1 << $_) } 1 .. $n - 2)];
    say "a($n) = ", mulint(find_first($terms, $from), 1 << $v);
}

__END__
a(13) = 415088406105584640
# Looks like you planned 51 tests but ran 44.
perl chernick-carmichael_13.pl  2215.95s user 1.82s system 99% cpu 36:59.71 total

Searching for a(14)
Sieving: [562949953421314, 1125899906842628]
  elapsed: 1755.54s
Sieving: [1125899906842629, 2251799813685256]
  elapsed: 3375.85s
Sieving: [2251799813685257, 4503599627370512]
^C
perl chernick-carmichael_13.pl  8737.01s user 0.96s system 99% cpu 2:25:45.83 total

Searching for a(14)
Sieving: [2251799813685257, 4503599627370514]
  elapsed: 6639.31s
Sieving: [4503599627370515, 9007199254741028]
  elapsed: 12938.17s
Sieving: [9007199254741029, 18014398509482056]
^C
perl chernick-carmichael_13.pl  34829.13s user 1.60s system 99% cpu 9:40:44.10 total
