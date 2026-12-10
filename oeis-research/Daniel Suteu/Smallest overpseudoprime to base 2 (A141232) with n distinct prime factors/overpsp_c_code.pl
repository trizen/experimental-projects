#!/usr/bin/env perl

# Smallest Fermat overpseudoprime to base 2 with exactly n distinct prime factors
# (OEIS A141232 / A353409).
#
# Usage:
#   perl overpsp_c_code.pl [options] [n ...]
#
#   --bound=N       look only for terms <= N (a known upper bound / claimed value);
#                   the result is then the exact minimum <= N (or "none").  With
#                   --bound=<claimed value - 1> this proves that nothing smaller exists.
#   --max-scan=N    longest progression (number of candidates) scanned directly
#                   per lambda in phase 2 (default 2e8); longer ones are deferred until
#                   the bound has dropped, then completed with --deep-scan
#   --deep-scan=N   same limit for the deferred ones in phase 3 (default 3e9)
#   --factor-bits=N factor a cyclotomic cofactor only if it has <= N bits (default 140)
#   --cyclo-bits=N  only build Phi_lambda(2) when phi(lambda) <= N (default 300000)
#   --no-c          disable Inline::C accelerator and use pure-Perl fallback
#   --verbose       statistics on STDERR
#
# Requires Math::GMPz, Math::Prime::Util (>= 0.74), Math::Prime::Util::GMP,
# and optionally Inline::C (strongly recommended for n >= 8).

use v5.36;
use strict;
use warnings;

use Sidef;
use Sidef::Types::Number::Number;

$Sidef::Types::Number::Number::USE_FACTORDB = 1;
$Sidef::Types::Number::Number::VERBOSE      = 1;

use Math::Sidef;

use Config;
use Getopt::Long qw(GetOptions);
use Time::HiRes  qw(time);

use Math::GMPz             qw(:mpz);
use Math::Prime::Util      qw(:all);
use Math::Prime::Util::GMP ();

my ($opt_bound, $max_scan, $deep_scan, $factor_bits, $cyclo_bits, $use_c, $verbose) =
  (undef, 2e8, 3e9, 2000, 10628204, 1, 0);

GetOptions(
           'bound=s'       => \$opt_bound,
           'max-scan=f'    => \$max_scan,
           'deep-scan=f'   => \$deep_scan,
           'factor-bits=i' => \$factor_bits,
           'cyclo-bits=i'  => \$cyclo_bits,
           'c!'            => \$use_c,
           'verbose!'      => \$verbose,
          )
  or die "Bad options\n";

my $HAS_64BIT_UV = ($Config{uvsize} >= 8) ? 1 : 0;
my $HAS_INLINE_C = 0;

if ($use_c && $HAS_64BIT_UV) {
    $HAS_INLINE_C = eval {
        require Inline;
        Inline->import(
            C => <<'END_C',
#include <stdint.h>
#include <string.h>

typedef uint64_t u64;
typedef unsigned __int128 u128;

#define BLOCK  (1u << 18)
#define NSIEVE 8192

static inline u64 redc(u128 t, u64 m, u64 ninv) {
    u64 u = (u64)t * ninv;
    u128 r = (t + (u128)u * m) >> 64;
    u64 x = (u64)r;
    return x >= m ? x - m : x;
}

static inline u64 mmul(u64 a, u64 b, u64 m, u64 ninv) {
    return redc((u128)a * b, m, ninv);
}

/* 2^e mod m, as a Montgomery residue */
static u64 pow2_mod(u64 e, u64 m, u64 ninv, u64 one) {
    if (e == 0) return one;
    int b = 63 - __builtin_clzll(e);
    u64 x = one << 1;
    if (x >= m) x -= m;
    for (b--; b >= 0; b--) {
        x = mmul(x, x, m, ninv);
        if ((e >> b) & 1) {
            x <<= 1;
            if (x >= m) x -= m;
        }
    }
    return x;
}

static u64 powmod_n(u64 a, u64 e, u64 m) {
    u64 r = 1;
    a %= m;
    while (e) {
        if (e & 1) r = (u128)r * a % m;
        a = (u128)a * a % m;
        e >>= 1;
    }
    return r;
}

static int is_prime64(u64 n) {
    if (n < 2) return 0;
    static const u64 bs[] = {2, 3, 5, 7, 11, 13, 17, 19, 23, 29, 31, 37};
    for (int i = 0; i < 12; i++) {
        if (n == bs[i]) return 1;
        if (n % bs[i] == 0) return 0;
    }
    u64 d = n - 1;
    int s = 0;
    while (!(d & 1)) { d >>= 1; s++; }
    for (int i = 0; i < 12; i++) {
        u64 x = powmod_n(bs[i], d, n);
        if (x == 1 || x == n - 1) continue;
        int ok = 0;
        for (int r = 1; r < s; r++) {
            x = (u128)x * x % n;
            if (x == n - 1) { ok = 1; break; }
        }
        if (!ok) return 0;
    }
    return 1;
}

static u64 inv_mod_small(u64 a, u64 p) {
    u64 r = 1, e = p - 2;
    a %= p;
    while (e) {
        if (e & 1) r = r * a % p;
        a = a * a % p;
        e >>= 1;
    }
    return r;
}

/* Finds the smallest prime q = j*lam + 1, j0 <= j <= j1, with ord_q(2) == lam.
 * Returns 0 when none exists in [j0, j1]. q must stay below 2^63. */
UV overpsp_scan_c(UV lam_uv, UV j0_uv, UV j1_uv, AV *lam_primes_av) {
    u64 lam = (u64)lam_uv;
    u64 j0  = (u64)j0_uv;
    u64 j1  = (u64)j1_uv;

    if (j0 < 1) j0 = 1;
    if (j0 > j1) return 0;
    if (j1 > (((u64)1 << 63) - 2) / lam) {
        croak("overpsp_scan_c: range too large for 63-bit Montgomery arithmetic");
    }

    SSize_t top = av_len(lam_primes_av);
    int nsub = (int)(top + 1);
    if (nsub > 64) croak("overpsp_scan_c: too many prime factors of lambda");

    u64 sub[64];
    for (int i = 0; i < nsub; i++) {
        SV **svp = av_fetch(lam_primes_av, i, 0);
        u64 r = svp ? (u64)SvUV(*svp) : 1;
        sub[i] = lam / r;
    }

    /* Cache odd primes <= NSIEVE once */
    static int sv_ready = 0;
    static unsigned all_primes[1100];
    static int n_all_primes = 0;
    if (!sv_ready) {
        static unsigned char sv[NSIEVE + 1];
        for (unsigned i = 3; i <= NSIEVE; i += 2) {
            if (sv[i]) continue;
            all_primes[n_all_primes++] = i;
            for (unsigned k = i * i; k <= NSIEVE; k += 2 * i) sv[k] = 1;
        }
        sv_ready = 1;
    }

    int np = 0;
    unsigned sp[1100];
    u64 root[1100];
    for (int k = 0; k < n_all_primes; k++) {
        unsigned p = all_primes[k];
        if (lam % p == 0) continue;
        sp[np]   = p;
        root[np] = (p - inv_mod_small(lam % p, p)) % p;
        np++;
    }

    /* Allowed j mod 8: j odd <=> 2 non-residue (q = 3,5 mod 8); j even <=> q = 1,7 mod 8 */
    unsigned char ok8[8];
    for (int r = 0; r < 8; r++) {
        unsigned q8 = (unsigned)((r * (lam & 7) + 1) & 7);
        ok8[r] = (r & 1) ? (q8 == 3 || q8 == 5) : (q8 == 1 || q8 == 7);
    }

    static unsigned char comp[BLOCK];
    for (u64 b0 = j0; b0 <= j1; b0 += BLOCK) {
        u64 n = j1 - b0 + 1;
        if (n > BLOCK) n = BLOCK;

        for (u64 i = 0; i < n; i++) {
            comp[i] = !ok8[(b0 + i) & 7];
        }

        int small = (b0 * lam + 1 <= NSIEVE);
        if (!small) {
            for (int t = 0; t < np; t++) {
                u64 p   = sp[t];
                u64 off = (root[t] + p - b0 % p) % p;
                for (u64 i = off; i < n; i += p) comp[i] = 1;
            }
        }

        for (u64 i = 0; i < n; i++) {
            if (comp[i]) continue;
            u64 q = (b0 + i) * lam + 1;
            if (!(q & 1)) continue;

            u64 x = q;
            for (int k = 0; k < 6; k++) x *= 2 - q * x;
            u64 ninv = (u64)0 - x;
            u64 one  = (u64)(0 - q) % q;

            if (pow2_mod(lam, q, ninv, one) != one) continue;

            int good = 1;
            for (int s = 0; s < nsub; s++) {
                if (pow2_mod(sub[s], q, ninv, one) == one) {
                    good = 0;
                    break;
                }
            }
            if (!good) continue;
            if (!is_prime64(q)) continue;

            return (UV)q;
        }
    }

    return 0;
}
END_C
        );
        1;
    } // 0;
}

if ($verbose) {
    say STDERR $HAS_INLINE_C
      ? "Inline::C Montgomery/sieve scanner active"
      : "Inline::C unavailable; using pure-Perl scanner (slower for n >= 8)";
}

my $LN2        = log(2);
my $MAX_U64_Q  = 9_223_372_036_854_775_806;                                  # 2^63 - 2 (C scanner upper bound)
my $MAX_PERL_Q = $HAS_64BIT_UV ? 4_000_000_000_000_000_000 : 9_007_199_254_740_991;

# Windows LLP64 has 32-bit unsigned long even on 64-bit builds, so GMP's *_ui / *_ulong_p
# functions truncate at 2^32 - 1. These helpers bypass 32-bit unsigned long limits safely.
my $GMP_MAX_U32  = Rmpz_init_set_str('4294967295', 10);
my $GMP_MAX_UV   = Rmpz_init_set_str($HAS_64BIT_UV ? '18446744073709551615' : '4294967295', 10);
my $GMP_MAX_SCAN = Rmpz_init_set_str($HAS_INLINE_C ? "$MAX_U64_Q" : "$MAX_PERL_Q", 10);
my $GMP_TMP      = Rmpz_init();

sub mpz_fits_uv_p ($z) {
    return Rmpz_sgn($z) >= 0 && Rmpz_cmp($z, $GMP_MAX_UV) <= 0;
}

sub mpz_get_uv ($z) {
    return Rmpz_get_ui($z) if Rmpz_cmp($z, $GMP_MAX_U32) <= 0;
    return 0 + Rmpz_get_str($z, 10);
}

sub mpz_cmp_u64 ($z, $u) {
    return Rmpz_cmp_ui($z, $u) if $u <= 0xFFFFFFFF;
    Rmpz_set_str($GMP_TMP, "$u", 10);
    return Rmpz_cmp($z, $GMP_TMP);
}

sub mpz_mul_u64 ($rop, $op1, $u) {
    if ($u <= 0xFFFFFFFF) {
        Rmpz_mul_ui($rop, $op1, $u);
    }
    else {
        Rmpz_set_str($GMP_TMP, "$u", 10);
        Rmpz_mul($rop, $op1, $GMP_TMP);
    }
}

sub mpz_log ($z) {
    my ($d, $e) = Rmpz_get_d_2exp($z);
    return log($d) + $e * $LN2;
}

# ---------------------------------------------------------------------------------------------
# Smallest overpseudoprime with $k distinct prime factors that is <= $B_in
# ---------------------------------------------------------------------------------------------

sub overpsp_search ($k, $B_in) {

    my $B = Rmpz_init_set_str("$B_in", 10);

    my ($best, $best_lam, @best_facs) = (undef, 0);
    my $logB = mpz_log($B);

    my ($T1, $T2) = map { Rmpz_init() } 1 .. 2;

    # ---- sweep limits ---------------------------------------------------------------------
    my $Q1z = Rmpz_init();
    Rmpz_root($Q1z, $B, $k);
    my $Q2z = Rmpz_init();
    Rmpz_tdiv_q_ui($T1, $B, 3);
    Rmpz_root($Q2z, $T1, $k - 1);

    die "bound too large for this machine\n" if !mpz_fits_uv_p($Q2z);

    my $Q1 = mpz_get_uv($Q1z);
    my $Q2 = mpz_get_uv($Q2z);
    $Q2 = $Q1 if $Q2 < $Q1;

    my $t0 = time();
    printf STDERR "k=%d: B=%s  Q1=%s  Q2=%s\n", $k, $B_in, $Q1, $Q2 if $verbose;

    my sub record ($P, $lam, $facs) {
        return if Rmpz_cmp($P, $B) > 0;
        $best      = Rmpz_init_set($P);
        $best_lam  = $lam;
        @best_facs = @$facs;
        Rmpz_sub_ui($B, $P, 1);    # only strictly smaller values matter from now on
        $logB = mpz_log($B);
    }

    # ---- minimal possible log(product): q, q+s, ..., q+(r-1)s ------------------------------
    my sub min_log ($q, $s, $r) {
        my $t = 0.0;
        $t += log($q + $_ * $s) for 0 .. $r - 1;
        return $t;
    }

    # ===== phase 1: sweep over the primes ========================================================
    my $seen  = '';          # bit lambda: lambda has an admitted first prime
    my %later;               # lambda => [primes after the first one, increasing]
    my ($n_primes, $n_first, $n_later) = (0, 0, 0);

    my $chunk = 4_000_000;
    for (my $lo = 3 ; $lo <= $Q2 ; $lo += $chunk) {
        my $hi = $lo + $chunk - 1;
        $hi = $Q2 if $hi > $Q2;

        foreach my $q (@{primes($lo, $hi)}) {
            my $lam = znorder(2, $q);
            ++$n_primes;

            if (vec($seen, $lam, 1)) {
                push @{$later{$lam}}, $q;
                ++$n_later;
                next;
            }
            next if $q > $Q1;

            # first prime of lambda: is the cheapest completion q, q+s, ... within the bound?
            my $s = ($lam & 1) ? 2 * $lam : $lam;
            next if min_log($q, $s, $k) > $logB + 1e-9;

            vec($seen, $lam, 1) = 1;
            ++$n_first;
        }
    }

    printf STDERR "sweep: %d primes, %d admitted lambdas, %d repeated, %d with >= 2 primes (%.1fs)\n",
      $n_primes, $n_first, $n_later, scalar(keys %later), time() - $t0
      if $verbose;

    undef $seen;

    # ===== phase 2: lambdas with at least two primes ===========================================
    my @deferred;
    my @unresolved;
    my ($n_scanned_cand, $n_cyclo) = (0, 0);

    my sub step_of ($lam) { ($lam & 1) ? 2 * $lam : $lam }

    # Pure-Perl fallback progression scanner for [j0, j1]
    my sub perl_scan_range ($lam, $j0, $j1, $lamps_ref) {
        my $js     = ($lam & 1) ? 2 : 1;
        my $s      = $js * $lam;
        my @subord = map { divint($lam, $_) } @$lamps_ref;

        $j0 = 1 if $j0 < 1;
        $j0++ if ($lam & 1) && ($j0 & 1);
        my $q = $j0 * $lam + 1;

        for (my $jj = $j0 ; $jj <= $j1 ; $jj += $js, $q += $s) {
            my $r8 = (($jj & 7) * ($lam & 7) + 1) & 7;
            if ($jj & 1) { next if $r8 != 3 && $r8 != 5 }
            else         { next if $r8 != 1 && $r8 != 7 }

            if ($HAS_64BIT_UV || $q <= 0xFFFFFFFF) {
                if ($q > 13) {
                    next if $q % 3 == 0 || $q % 5 == 0 || $q % 7 == 0 || $q % 11 == 0 || $q % 13 == 0;
                }

                next if powmod(2, $lam, $q) != 1;

                my $ok = 1;
                foreach my $so (@subord) {
                    if (powmod(2, $so, $q) == 1) { $ok = 0; last }
                }
                next if !$ok;
                next if !is_prime($q);
            }
            else {
                my $qs = "$q";
                next if powmod(2, $lam, $qs) != 1;

                my $ok = 1;
                foreach my $so (@subord) {
                    if (powmod(2, $so, $qs) == 1) { $ok = 0; last }
                }
                next if !$ok;
                next if !is_prime($qs);
            }
            return $q;
        }
        return 0;
    }

    # first element of S_lambda (strictly smaller than the first repeated prime)
    my sub first_prime ($lam, $below) {
        my $j0    = ($lam & 1) ? 2 : 1;
        my $j1    = divint($below - 2, $lam);
        my @lamps = map { $_->[0] } factor_exp($lam);

        my $q = ($HAS_INLINE_C && $below - 1 <= $MAX_U64_Q)
          ? overpsp_scan_c($lam, $j0, $j1, \@lamps)
          : perl_scan_range($lam, $j0, $j1, \@lamps);

        return $q if $q > 0;
        die "internal error: first prime of lambda=$lam not found below $below\n";
    }

    # Phi_lambda(2) with the known primes (and the primes of lambda) divided out
    my sub cyclotomic_cofactor ($lam, $known) {
        my @lp = map { $_->[0] } factor_exp($lam);
        my ($num, $den) = (Rmpz_init_set_ui(1), Rmpz_init_set_ui(1));
        my $t = Rmpz_init();
        foreach my $mask (0 .. (1 << @lp) - 1) {
            my ($d, $bits) = ($lam, 0);
            foreach my $i (0 .. $#lp) {
                if (($mask >> $i) & 1) { $d = divint($d, $lp[$i]); ++$bits }
            }
            Rmpz_set_ui($t, 1);
            Rmpz_mul_2exp($t, $t, $d);
            Rmpz_sub_ui($t, $t, 1);
            if   ($bits & 1) { Rmpz_mul($den, $den, $t) }
            else             { Rmpz_mul($num, $num, $t) }
        }
        my $c = Rmpz_init();
        Rmpz_divexact($c, $num, $den);
        my $f = Rmpz_init();
        foreach my $p (@lp, @$known) {
            Rmpz_set_str($f, "$p", 10);
            while (Rmpz_divisible_p($c, $f)) { Rmpz_divexact($c, $c, $f) }
        }
        return $c;
    }

    # Returns 1 when the lambda is completely decided, 0 when the cyclotomic route is not usable.
    my sub cofactor_route ($lam, $st) {
        return 0 if euler_phi($lam) > $cyclo_bits;
        ++$n_cyclo;

        my $c = cyclotomic_cofactor($lam, $st->{lst});
        return 1 if Rmpz_cmp_ui($c, 1) == 0;

        my $r    = $st->{rem};
        my $bits = Rmpz_sizeinbase($c, 2);

        # If c is prime (checked when <= 4096 bits), no further factors exist in S_lambda.
        if ($bits <= 4096) {
            my $str = Rmpz_get_str($c, 10);
            if (Math::Prime::Util::GMP::is_prime($str)) {
                if ($r == 1) {
                    Rmpz_mul($T2, $st->{P}, $c);
                    record($T2, $lam, [@{$st->{lst}}, $str]);
                }
                return 1;
            }
        }

        return 0 if $bits > $factor_bits;

        my $str = Rmpz_get_str($c, 10);
        my %u;
        $u{$_} = 1 for grep { is_prime($_) } Math::Sidef::factor_upto($str, powint(10, 15));
        my @f = sort { Rmpz_cmp($a, $b) } map { Rmpz_init_set_str($_, 10) } keys %u;
        return 1 if @f < $r;
        Rmpz_set($T2, $st->{P});
        Rmpz_mul($T2, $T2, $f[$_]) for 0 .. $r - 1;
        record($T2, $lam, [@{$st->{lst}}, map { Rmpz_get_str($_, 10) } @f[0 .. $r - 1]]);
        return 1;
    }

    # largest x with min_log(x, s, r) <= T
    my sub next_limit ($T, $s, $r, $x) {
        my $lo  = $x;
        my $arg = $T / $r;
        return 1e300 if $arg > 700;
        my $hi = exp($arg) + 1.0;
        return $hi if $hi <= $lo;
        for (1 .. 120) {
            my $mid = 0.5 * ($lo + $hi);
            my $f   = 0.0;
            $f += log($mid + $_ * $s) for 0 .. $r - 1;
            if ($f <= $T) { $lo = $mid } else { $hi = $mid }
            last if $hi - $lo <= 1e-12 * $hi;
        }
        return $hi;
    }

    # Scan the progression of lambda for the remaining primes. Returns 'done' or 'deferred'.
    my sub advance ($lam, $st, $limit_scan) {
        my $s          = step_of($lam);
        my $js         = ($lam & 1) ? 2 : 1;
        my @lamps      = map { $_->[0] } factor_exp($lam);
        my $max_native = $HAS_INLINE_C ? $MAX_U64_Q : $MAX_PERL_Q;

        while (1) {
            my $P = $st->{P};
            my $r = $st->{rem};
            my $x = $st->{x};    # smallest candidate still to test (== 1 mod lambda)

            # align: x = j*lambda + 1 with the right parity of j
            my $j = divint($x - 1 + $lam - 1, $lam);
            $j = 1 if $j < 1;
            $j++ if ($lam & 1) && ($j & 1);
            $x = $j * $lam + 1;

            # upper limit for the next prime
            my $X;
            if ($r == 1) {
                Rmpz_tdiv_q($T1, $B, $P);
                return 'done' if mpz_cmp_u64($T1, $x) < 0;
                $X = (Rmpz_cmp($T1, $GMP_MAX_SCAN) <= 0) ? mpz_get_uv($T1) : 1e30;
            }
            else {
                my $T = $logB - mpz_log($P) + 1e-9;
                return 'done' if min_log($x, $s, $r) > $T;
                my $lim = next_limit($T, $s, $r, $x);
                return 'done' if $lim < $x;
                $X = $lim;
            }

            my $cost = ($X - $x) / $s;

            # Defer long scans until B has dropped, trying the cyclotomic route once first.
            if ($cost > $limit_scan || $X > $max_native) {
                if ($st->{try_cyclo}) {
                    $st->{try_cyclo} = 0;
                    return 'done' if cofactor_route($lam, $st);
                }
                $st->{x} = $x;
                return 'deferred';
            }

            my $X_cap = int($X);
            $X_cap = $max_native if $X_cap > $max_native;
            my $j1 = divint($X_cap - 1, $lam);
            $j1-- if ($lam & 1) && ($j1 & 1);
            return 'done' if $j1 < $j;

            my $steps = divint($j1 - $j, $js) + 1;
            my $q     = $HAS_INLINE_C
              ? overpsp_scan_c($lam, $j, $j1, \@lamps)
              : perl_scan_range($lam, $j, $j1, \@lamps);

            $n_scanned_cand += $steps;

            if ($q > 0) {
                push @{$st->{lst}}, $q;
                mpz_mul_u64($P, $P, $q);
                $st->{rem} = $r - 1;
                $st->{x}   = $q + $s;

                if ($st->{rem} == 0) {
                    record($P, $lam, $st->{lst});
                    return 'done';
                }
                next;
            }

            return 'done';
        }
    }

    my sub finish_lambda ($lam, $lst) {
        my $m = scalar(@$lst);

        my $P = Rmpz_init_set_ui(1);
        mpz_mul_u64($P, $P, $lst->[$_]) for 0 .. ($m >= $k ? $k : $m) - 1;

        if ($m >= $k) {
            record($P, $lam, [@$lst[0 .. $k - 1]]);
            return;
        }

        my $r = $k - $m;
        my $s = step_of($lam);

        # the remaining primes are all > Q2
        my $x = $Q2 + 1;

        # cheapest possible completion
        my $T = $logB - mpz_log($P);
        return if min_log($x, $s, $r) > $T + 1e-9;

        my $st  = {lst => [@$lst], P => $P, rem => $r, x => $x, try_cyclo => 1};
        my $res = advance($lam, $st, $max_scan);
        push @deferred, [$lam, $st] if $res eq 'deferred';
    }

    # process the lambdas with the smallest products first (they lower the bound quickly)
    my @order;
    foreach my $lam (keys %later) {
        my $first = first_prime($lam, $later{$lam}[0]);
        unshift @{$later{$lam}}, $first;
        my $lg = 0.0;
        $lg += log($_) for @{$later{$lam}}[0 .. (@{$later{$lam}} < $k ? $#{$later{$lam}} : $k - 1)];
        push @order, [$lg, $lam];
    }
    @order = sort { $a->[0] <=> $b->[0] } @order;

    foreach my $o (@order) {
        my $lam = $o->[1];
        finish_lambda($lam, delete $later{$lam});
    }

    printf STDERR "phase 2: %d deferred, best so far = %s (%.1fs)\n", scalar(@deferred),
      (defined($best) ? Rmpz_get_str($best, 10) : 'none'), time() - $t0
      if $verbose;

    # ===== phase 3: the deferred (long) scans, with the bound as low as it is now ================
    @deferred = sort { Rmpz_cmp($a->[1]{P}, $b->[1]{P}) } @deferred;

    foreach my $d (@deferred) {
        my ($lam, $st) = @$d;
        my $T = $logB - mpz_log($st->{P});
        next if min_log($st->{x}, step_of($lam), $st->{rem}) > $T + 1e-9;

        if ($verbose && $st->{rem} == 1) {
            Rmpz_tdiv_q($T1, $B, $st->{P});
            printf STDERR "  deep scan lambda=%d (rem=1, x=%s .. %s)\n",
              $lam, $st->{x}, Rmpz_get_str($T1, 10);
        }

        my $res = advance($lam, $st, $deep_scan);
        push @unresolved, [$lam, $st] if $res eq 'deferred';
    }

    # unresolved lambdas that the final bound has made hopeless are dropped
    my @still;
    foreach my $u (@unresolved) {
        my ($lam, $st) = @$u;
        my $T = $logB - mpz_log($st->{P});
        push @still, $u if min_log($st->{x}, step_of($lam), $st->{rem}) <= $T + 1e-9;
    }

    printf STDERR "done in %.1fs (scanned %.3e candidates, %d cyclotomics)\n",
      time() - $t0, $n_scanned_cand, $n_cyclo
      if $verbose;

    return ($best, $best_lam, \@best_facs, \@still);
}

# ---------------------------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------------------------

my @ks = @ARGV ? @ARGV : (2 .. 7);

foreach my $k (@ks) {
    die "n must be an integer >= 2\n" if $k !~ /\A\d+\z/ || $k < 2;

    my ($best, $lam, $facs, $unres);

    if (defined $opt_bound) {
        ($best, $lam, $facs, $unres) = overpsp_search($k, $opt_bound);
    }
    else {
        # doubling bound
        my $bits = int($k * ($k + 3) / 2) + 2;
        while (1) {
            my $B = Rmpz_init_set_ui(1);
            Rmpz_mul_2exp($B, $B, $bits);
            ($best, $lam, $facs, $unres) = overpsp_search($k, Rmpz_get_str($B, 10));
            last if defined $best;
            $bits += $k;
        }
    }

    if (!defined $best) {
        say "a($k): no overpseudoprime <= $opt_bound";
    }
    else {
        say "a($k) = ", Rmpz_get_str($best, 10), "   (lambda = $lam, factors = ", join(' * ', @$facs), ")";
    }

    foreach my $u (@$unres) {
        my ($l, $st) = @$u;
        say "  UNRESOLVED lambda=$l: known primes ", join(' ', @{$st->{lst}}),
          "; still need $st->{rem} more primes >= $st->{x}";
    }
}
