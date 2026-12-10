#!/usr/bin/perl

# Find the integers m in [A, B] (or the least m >= 1) for which all the linear forms
#
#   a_1*m + b_1,  a_2*m + b_2,  ...,  a_k*m + b_k
#
# are simultaneously prime (Dickson's conjecture / Schinzel's Hypothesis H).
#
# Method:
#   A prime p divides a_i*m + b_i only when m == -b_i/a_i (mod p).  The residues of m (mod p)
#   that avoid all k of these classes form the set S_p, of density |S_p|/p.
#
#   1. Wheel:   the CRT product of the sets S_p of the most selective primes gives all the
#               admissible residues r (mod M), M = prod(p), in sorted order; only m = base + r is visited.
#   2. Tables:  the next most selective primes are packed (Q = prod(p) <= 128 MB) into byte tables,
#               so that one lookup `table[m mod Q]` filters a whole group of primes at once.
#   3. Test:    the few survivors are tested with is_prime(), the largest form first.
#
#   Primes are ranked by selectivity log(p/|S_p|) / log(|S_p|): bits filtered per bit of wheel growth.
#   Wheel and tables adapt to the size of the range (M ~ range/|S_p|, table <= 5 * candidates), so
#   they only grow while that pays for itself.  The wheel is kept between calls with the same forms,
#   which makes find_first() (doubling ranges) free of any rebuilding.
#
#   Integers are native while everything stays below 2^61 and Math::GMPz otherwise: m, the forms,
#   M and the wheel residues are all exact, and M is never limited to 64 bits.
#
# Memory: wheel <= 16M residues (~1.1 GB while it is being built), <= 8 tables of <= 128 MB: under 3 GB.
#
# See also:
#   https://oeis.org/A088250
#   https://oeis.org/A318646
#   https://oeis.org/A372238/a372238.gp.txt
#   https://en.wikipedia.org/wiki/Dickson%27s_conjecture

# New terms found:
#   a(12) = 40066029815651840

use utf8;
use 5.036;
use ntheory    qw(:all);
use Math::GMPz qw(Rmpz_fdiv_ui);
use Test::More tests => 51;

use constant {
              NATIVE      => 1 << 61,    # above this, native integers are replaced by Math::GMPz
              MAX_WHEEL   => 1 << 26,    # maximum number of wheel residues
              TABLE_BYTES => 1 << 27,    # maximum size of one sieve table
              MAX_TABLES  => 16,
             };

# On 64-bit Windows (LLP64), Perl IV/UV is 64-bit while GMP's C long/ulong is 32-bit;
# always construct Math::GMPz from strings so 64-bit native integers are never truncated.
sub gmpz ($n) { ref $n eq 'Math::GMPz'      ? $n                    : Math::GMPz->new("$n") }
sub norm ($n) { (ref $n or length($n) > 18) ? Math::GMPz->new("$n") : $n + 0 }

sub umod ($n, $p) {
    return $n % $p unless ref $n;
    return $p < (~0) ? Rmpz_fdiv_ui($n, $p) : modint($n, $p);
}

# index of the first element >= x in the sorted array R
sub lower_bound ($R, $x) {
    $x = 0 + "$x" if ref $x && @$R && !ref $R->[0];
    my ($lo, $hi) = (0, scalar @$R);
    while ($lo < $hi) {
        my $mid = ($lo + $hi) >> 1;
        $R->[$mid] < $x ? ($lo = $mid + 1) : ($hi = $mid);
    }
    return $lo;
}

# Sieve state of a set of forms (coprime a, b; a != 0): the primes p, with their admissible
# residues S_p, most selective first, and the wheel (M, R) built so far from the first n of them.
sub new_sieve ($forms) {
    my @pool;
    foreach my $p (@{primes(nth_prime(@$forms + 64))}) {
        my %bad;
        foreach my $f (@$forms) {
            my $am = umod($f->[0], $p) or next;
            $bad{(($p - umod($f->[1], $p)) * invmod($am, $p)) % $p} = 1;    # m == -b/a (mod p)
        }
        my @S = grep { !$bad{$_} } 0 .. $p - 1;
        my $s = @S;
        next if $s == $p;
        push @pool, [$p, \@S, $s == 0 ? 2e9 : $s == 1 ? 1e9 - $p : log($p / $s) / log($s)];
    }
    return {pool => [sort { $b->[2] <=> $a->[2] } @pool], n => 0, M => 1, R => [0], tab => {}};
}

# Extend the wheel with the next prime p while that pays off: the new M * |S_p| residues
# have to cost less than the candidates they remove from a range of width W.
sub grow_wheel ($st, $W) {
    my $pool = $st->{pool};
    while ($st->{n} < @$pool) {
        my ($p, $S) = @{$pool->[$st->{n}]};
        my ($M, $R, $s) = (@$st{qw(M R)}, scalar @$S);
        last if @$R * $s > MAX_WHEEL;
        if (ref $M || ref $W || $M > ((~0) >> 2) || $W > ((~0) >> 2)) {
            last if gmpz($M) * gmpz($s * $p * 3) >= gmpz($W) * gmpz(($p - $s) * 10);
        }
        else {
            last if $M * $s * $p * 3 >= $W * ($p - $s) * 10;
        }

        my $big = ref $M || $M > NATIVE / $p;
        if ($big and !ref $M) {
            $M  = Math::GMPz->new("$M");
            @$R = map { Math::GMPz->new("$_") } @$R;
        }

        # CRT: x = r + M*t is in S_p (mod p) for t == (s - r)/M == sigma_s - rho_r (mod p).
        # Residues are bucketed by t, which yields the new wheel already sorted (x = r + M*t, r < M).
        my $Minv  = invmod(umod($M, $p), $p);
        my @sigma = map { $_ * $Minv % $p } @$S;
        my @Mt    = map { $M * $_ } 0 .. $p - 1;
        my @T     = map {
            my $rho = $_;
            [map { ($_ - $rho) % $p } @sigma]
        } 0 .. $p - 1;
        my @rho    = $big ? (map { Rmpz_fdiv_ui($_, $p) * $Minv % $p } @$R) : (map { $_ % $p * $Minv % $p } @$R);
        my @bucket = map { [] } 1 .. $p;

        my $i = 0;
        foreach my $r (@$R) {
            push @{$bucket[$_]}, $r + $Mt[$_] for @{$T[$rho[$i++]]};
        }

        $st->{R} = [map { @$_ } @bucket];
        $st->{M} = $M * $p;
        $st->{n}++;
        $st->{tab} = {};
    }
}

# Byte table of period Q = prod(p): 1 iff (i mod p) is in S_p for every prime p of the group.
sub make_table ($group) {
    my $Q = vecprod(map { $_->[0] } @$group);
    my $tab;
    foreach my $g (@$group) {
        my ($p, $S) = @$g;
        my $pattern = "\0" x $p;
        substr($pattern, $_, 1, "\1") for @$S;
        my $t = $pattern x ($Q / $p);
        $tab = defined $tab ? ($tab &. $t) : $t;
    }
    return [$Q, $tab];
}

sub all_prime ($m, $terms) {
    my $big =
         ref $m
      || (grep { ref $_->[0] || ref $_->[1] } @$terms)
      || abs($m) > (1 << 30)
      || (grep { abs($_->[0]) > (1 << 30) || abs($_->[1]) > (1 << 60) } @$terms);
    $m = gmpz($m) if $big;
    foreach my $t (@$terms) {
        my $v = $big ? gmpz($t->[0]) * $m + gmpz($t->[1]) : $t->[0] * $m + $t->[1];
        return 0 if !is_prime($v);
    }
    return 1;
}

# Sorted list of the m in [A, B] with a*m + b prime for every [a, b] in $terms.
# With $first true, the list has only the least such m (or none).
sub linear_form_primes_in_range ($A, $B, $terms, $first = 0) {
    ($A, $B) = (norm($A), norm($B));
    my $ab_big = ref $A || ref $B;
    return [] if ($ab_big ? gmpz($A) > gmpz($B) : $A > $B) || !@$terms;

    my @terms = map { [norm($_->[0]), norm($_->[1])] } @$terms;
    my @forms;
    foreach my $t (@terms) {
        my ($a, $b) = @$t;
        if ($a == 0) {    # constant form
            return [] if !is_prime($b);
            next;
        }
        my $g = norm(gcd($a, $b));
        if ($g > 1) {     # g | a*m + b: prime only if it equals g, which fixes m
            my $f_big = ref $a || ref $b || ref $g;
            my ($aa, $bb, $gg) = $f_big ? (gmpz($a), gmpz($b), gmpz($g)) : ($a, $b, $g);
            return [] if ($gg - $bb) % $aa;
            my $m0 = ($gg - $bb) / $aa;
            my $in_range =
                ($ab_big || ref $m0)
              ? (gmpz($A) <= gmpz($m0) && gmpz($m0) <= gmpz($B))
              : ($A <= $m0 && $m0 <= $B);
            return ($in_range && all_prime($m0, \@terms)) ? [$m0] : [];
        }
        push @forms, $t;
    }
    return [$A .. $B] unless @forms;

    state $key = '';
    state $st;
    my $k = join ';', map { "$_->[0],$_->[1]" } @forms;
    ($key, $st) = ($k, new_sieve(\@forms)) if $k ne $key;

    my $W =
      ($ab_big || abs($A) > (1 << 60) || abs($B) > (1 << 60))
      ? gmpz($B) - gmpz($A) + 1
      : $B - $A + 1;
    grow_wheel($st, $W);
    my ($M, $R, $pool) = @$st{qw(M R pool)};

    # Tables for the next most selective primes, as long as their size is within 5 * candidates.
    my (@tab, @Q, @used);
    @used = @{$pool}[0 .. $st->{n} - 1];
    if (!ref $M) {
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
            last if !@group || $pass > 0.9;
            my $t = ($st->{tab}{join ',', map { $_->[0] } @group} //= make_table(\@group));
            push @Q,    $t->[0];
            push @tab,  $t->[1];
            push @used, @group;
            $cand *= $pass;
        }
    }

    # native integers if every form value fits, Math::GMPz otherwise
    my $big = (grep { ref $_ } $M, $A, $B, map { @$_ } @forms) ? 1 : 0;
    if (!$big) {
        my ($am, $bm, $mm) = (0, 0, abs($A) > abs($B) ? abs($A) : abs($B));
        foreach my $f (@forms) {
            $am = abs($f->[0]) if abs($f->[0]) > $am;
            $bm = abs($f->[1]) if abs($f->[1]) > $bm;
        }
        $big = ($am > 0 && $mm >= NATIVE / $am) || $am * $mm + $bm >= NATIVE;
    }
    if ($big) {
        ($A, $B) = (Math::GMPz->new("$A"), Math::GMPz->new("$B"));
        @forms = map {
            [map { Math::GMPz->new("$_") } @$_]
        } @forms;
    }

    # is_prime(a_1*m + b_1) && ... && is_prime(a_k*m + b_k), largest form first
    my @F     = sort { abs($b->[0]) <=> abs($a->[0]) || abs($b->[1]) <=> abs($a->[1]) } @forms;
    my $chain = join ' && ', map { 'is_prime(' . ($big ? "\$F[$_][0]*\$m+\$F[$_][1]" : "$F[$_][0]*\$m+$F[$_][1]") . ')' } 0 .. $#F;
    my $test  = eval "sub (\$m) { $chain }" // die $@;

    # a sieve prime p may itself be the value of a form: m = (p - b)/a is not in the wheel
    my %exc;
    foreach my $g (@used) {
        my $p = $g->[0];
        foreach my $f (@forms) {
            my ($a, $b) = @$f;
            next if ($p - $b) % $a;
            my $m = ($p - $b) / $a;
            $exc{$m} = $m if $m >= $A && $m <= $B;
        }
    }
    my @sol = grep { $test->($_) } values %exc;

    # scan(): the wheel residues r of one period, rejected by the tables, then tested
    my @q;
    my $r_term  = ($big && !ref $M) ? 'Math::GMPz->new("$r")' : '$r';
    my $lookups = join "\n", map { "vec(\$tab[$_], (\$q[$_] + \$r) % $Q[$_], 8) or next;" } 0 .. $#tab;
    my $scan    = eval <<"CODE" // die $@;
    sub (\$lo, \$hi, \$base) {
        foreach my \$r (\@\$R[\$lo .. \$hi - 1]) {
            $lookups
            my \$m = \$base + $r_term;
            $chain or next;
            push \@sol, \$m;
            return 1 if \$first;
        }
        return 0;
    }
CODE

    my $M_step = $big ? gmpz($M) : $M;
    my $rem    = $A % $M_step;
    $rem += $M_step if $rem < 0;
    for (my $base = $A - $rem ; @$R && $base <= $B ; $base += $M_step) {
        my $lo = $base < $A           ? lower_bound($R, $A - $base)     : 0;
        my $hi = $B - $base < $M_step ? lower_bound($R, $B - $base + 1) : scalar(@$R);
        @q = map { umod($base, $_) } @Q;
        last if $scan->($lo, $hi, $base) && $first;
    }

    my %seen;
    my @out = sort { $a <=> $b } grep { !$seen{$_}++ } @sol;
    return $first ? [grep { defined } $out[0]] : \@out;
}

# The least m >= 1 such that all the forms are prime (the range doubles, the wheel is reused).
sub find_first ($forms) {
    my ($A, $B) = (1, 1 << 10);
    while (1) {
        say "Sieving: [$A, $B]";
        my $sol = linear_form_primes_in_range($A, $B, $forms, 1);
        return $sol->[0] if @$sol;
        ($A, $B) = ($B + 1, 2 * $B);
    }
}

# Least k such that (multiple*r)*k + alpha is prime for all r = 1..n
sub f ($n, $multiple = 1, $alpha = 1) {
    return find_first([map { [$multiple * $_, $alpha] } 1 .. $n]);
}

# Reference implementation, for the tests
sub brute ($A, $B, $terms) {
    my @terms = map { [norm($_->[0]), norm($_->[1])] } @$terms;
    my ($m, @sol) = (norm($A));
    for (my $end = norm($B) ; $m <= $end ; $m = $m + 1) {
        push @sol, $m if all_prime($m, \@terms);
    }
    return \@sol;
}

foreach my $n (10..12) {
    say "Searching for a($n)";
    my $v     = $n > 4 ? $n - 4 : 0;                                                        # 2^v | m: substitute m = 2^v * m', which also helps the wheel
    my $terms = [map { [$_ * (1 << $v), 1] } (6, 12, map { 9 * (1 << $_) } 1 .. $n - 2)];
    say "a($n) = ", gmpz(find_first($terms)) * (1 << $v);
}

__END__
a(12) = 40066029815651840
Searching for a(13)
Sieving: [1, 1024]
Sieving: [1025, 2048]
Sieving: [2049, 4096]
Sieving: [4097, 8192]
Sieving: [8193, 16384]
Sieving: [16385, 32768]
Sieving: [32769, 65536]
Sieving: [65537, 131072]
Sieving: [131073, 262144]
Sieving: [262145, 524288]
Sieving: [524289, 1048576]
Sieving: [1048577, 2097152]
Sieving: [2097153, 4194304]
Sieving: [4194305, 8388608]
Sieving: [8388609, 16777216]
Sieving: [16777217, 33554432]
Sieving: [33554433, 67108864]
Sieving: [67108865, 134217728]
Sieving: [134217729, 268435456]
Sieving: [268435457, 536870912]
Sieving: [536870913, 1073741824]
Sieving: [1073741825, 2147483648]
Sieving: [2147483649, 4294967296]
Sieving: [4294967297, 8589934592]
Sieving: [8589934593, 17179869184]
Sieving: [17179869185, 34359738368]
Sieving: [34359738369, 68719476736]
Sieving: [68719476737, 137438953472]
Sieving: [137438953473, 274877906944]
Sieving: [274877906945, 549755813888]
Sieving: [549755813889, 1099511627776]
Sieving: [1099511627777, 2199023255552]
Sieving: [2199023255553, 4398046511104]
Sieving: [4398046511105, 8796093022208]
Sieving: [8796093022209, 17592186044416]
Sieving: [17592186044417, 35184372088832]
Sieving: [35184372088833, 70368744177664]
Sieving: [70368744177665, 140737488355328]
Sieving: [140737488355329, 281474976710656]
Sieving: [281474976710657, 562949953421312]
Sieving: [562949953421313, 1125899906842624]
^C
perl dickson_linear_forms_prime_sieve_in_range_2.pl  11303.96s user 7.40s system 99% cpu 3:08:50.08 total
