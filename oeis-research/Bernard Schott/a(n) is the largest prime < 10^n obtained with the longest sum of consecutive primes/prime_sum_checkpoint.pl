#!/usr/bin/perl

# Arbitrary-precision O(K) sliding-window solver with progress logging & checkpointing:
#   a(n) = A342439(n): largest prime < 10^n as a sum of K consecutive primes
#   K    = A342440(n): maximum number of consecutive primes (>= 2)
#   A342453(n):        first prime in the sum achieving a(n)
#
# Usage:
#   perl a342439_gmpz_ckpt.pl [options] [start_n] [end_n]
#
# Options:
#   --start N              First n to compute (default: 20)
#   --end N                Last n to compute  (default: 20)
#   --ckpt-file PATH       Checkpoint file path (default: a342439_checkpoint.dat)
#   --ckpt-interval SEC    Seconds between checkpoints (default: 60)
#   --log-interval SEC     Seconds between progress logs (default: 10)
#   --fresh                Ignore any existing checkpoint and start fresh

use 5.014;
use strict;
use warnings;

use Getopt::Long qw(GetOptions);
use Time::HiRes qw(time);
use Math::GMPz qw(:mpz);
use ntheory qw(is_prime forprimes);

STDOUT->autoflush(1);
STDERR->autoflush(1);

my $START_N       = 20;
my $END_N         = 20;
my $CKPT_FILE     = 'a342439_checkpoint.dat';
my $CKPT_INTERVAL = 60;
my $LOG_INTERVAL  = 10;
my $FRESH         = 0;

GetOptions(
    'start=i'         => \$START_N,
    'end=i'           => \$END_N,
    'ckpt-file=s'     => \$CKPT_FILE,
    'ckpt-interval=i' => \$CKPT_INTERVAL,
    'log-interval=i'  => \$LOG_INTERVAL,
    'fresh!'          => \$FRESH,
) or die "Invalid command-line options.\n";

$START_N = shift if @ARGV;
$END_N   = shift if @ARGV;

my $STOP_REQUESTED = 0;
$SIG{INT}  = sub { $STOP_REQUESTED = 1; warn "\n[SIGNAL] SIGINT received; saving checkpoint...\n"; };
$SIG{TERM} = sub { $STOP_REQUESTED = 1; warn "\n[SIGNAL] SIGTERM received; saving checkpoint...\n"; };

sub fmt_int {
    my ($val) = @_;
    my $s = "$val";
    1 while $s =~ s/^(-?\d+)(\d{3})/$1,$2/;
    return $s;
}

sub fmt_dur {
    my ($sec) = @_;
    return '0s' if !defined($sec) || $sec < 0;
    my $s = int($sec + 0.5);
    my $h = int($s / 3600);
    my $m = int(($s % 3600) / 60);
    $s %= 60;
    return $h > 0 ? sprintf('%dh%02dm%02ds', $h, $m, $s)
         : $m > 0 ? sprintf('%dm%02ds', $m, $s)
         :          sprintf('%ds', $s);
}

# Segmented prime generator starting strictly after $start_after
sub make_prime_stream {
    my ($start_after) = @_;
    my $seg_size = 2_000_000;
    my $cursor   = $start_after // 1;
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

# Log-space upper bound on K_max ~ 2.2 * sqrt(10^n / (n * ln 10))
sub estimate_k_max {
    my ($n) = @_;
    return 64 if $n <= 3;
    my $n_ln10 = $n * log(10);
    my $log_k  = log(2.2) + 0.5 * ($n_ln10 - log($n_ln10));
    return int(exp($log_k)) + 128;
}

# Atomic checkpoint writer (header metadata + raw binary uint16 ring slice)
sub save_checkpoint {
    my ($file, $state, $ring_ref) = @_;
    my $tmp = "$file.tmp.$$";

    my $ring_bytes = $state->{phase} eq 'A'
        ? 2 * ($state->{max_gap_idx} + 1)
        : 2 * $state->{cap};
    $ring_bytes = length($$ring_ref) if $ring_bytes > length($$ring_ref);

    open my $fh, '>:raw', $tmp or die "Cannot open temp checkpoint '$tmp': $!\n";

    my $header = join("\n",
        "version=1",
        "n=$state->{n}",
        "phase=$state->{phase}",
        "elapsed_prev=$state->{elapsed_prev}",
        "cap=$state->{cap}",
        "max_gap_idx=$state->{max_gap_idx}",
        "last_p=$state->{last_p}",
        "best_k=$state->{best_k}",
        "first_prime=$state->{first_prime}",
        "best_prime=" . Rmpz_get_str($state->{best_prime}, 10),
        "t=$state->{t}",
        "prefix_sum=" . Rmpz_get_str($state->{prefix_sum}, 10),
        "k_max=$state->{k_max}",
        "left_idx=$state->{left_idx}",
        "left_prime=$state->{left_prime}",
        "right_idx=$state->{right_idx}",
        "right_prime=$state->{right_prime}",
        "win_sum=" . Rmpz_get_str($state->{win_sum}, 10),
        "ring_bytes=$ring_bytes",
        "---RING_BINARY---",
        ""
    );

    print {$fh} $header or die "Failed writing checkpoint header: $!\n";

    my $written = 0;
    while ($written < $ring_bytes) {
        my $chunk = syswrite($fh, $$ring_ref, $ring_bytes - $written, $written);
        die "Failed writing checkpoint ring payload: $!\n" unless defined $chunk && $chunk > 0;
        $written += $chunk;
    }

    close $fh or die "Failed closing temp checkpoint '$tmp': $!\n";
    rename $tmp, $file or die "Failed renaming '$tmp' -> '$file': $!\n";

    printf STDERR "[CKPT] Saved %s (n=%d, phase=%s, %.2f MB)\n",
        $file, $state->{n}, $state->{phase}, ($ring_bytes + length($header)) / (1024 * 1024);
}

# Load and validate existing checkpoint file
sub load_checkpoint {
    my ($file) = @_;
    open my $fh, '<:raw', $file or die "Cannot open checkpoint '$file': $!\n";

    my %meta;
    my $found_marker = 0;
    while (my $line = <$fh>) {
        $line =~ s/\r?\n\z//;
        if ($line eq '---RING_BINARY---') {
            $found_marker = 1;
            last;
        }
        my ($k, $v) = split /=/, $line, 2;
        $meta{$k} = $v if defined $k && defined $v;
    }
    die "Corrupt checkpoint '$file': missing binary marker.\n" unless $found_marker;

    my $cap        = int($meta{cap});
    my $ring_bytes = int($meta{ring_bytes});
    my $ring       = "\0" x (2 * $cap);

    my $read_total = 0;
    while ($read_total < $ring_bytes) {
        my $got = sysread($fh, $ring, $ring_bytes - $read_total, $read_total);
        die "Truncated checkpoint '$file' ($read_total / $ring_bytes bytes).\n"
            unless defined $got && $got > 0;
        $read_total += $got;
    }
    close $fh;

    my $state = {
        n            => int($meta{n}),
        phase        => $meta{phase},
        elapsed_prev => $meta{elapsed_prev} + 0,
        cap          => $cap,
        max_gap_idx  => int($meta{max_gap_idx}),
        last_p       => int($meta{last_p}),
        best_k       => int($meta{best_k}),
        first_prime  => int($meta{first_prime}),
        best_prime   => Rmpz_init_set_str($meta{best_prime}, 10),
        t            => int($meta{t}),
        prefix_sum   => Rmpz_init_set_str($meta{prefix_sum}, 10),
        k_max        => int($meta{k_max}),
        left_idx     => int($meta{left_idx}),
        left_prime   => int($meta{left_prime}),
        right_idx    => int($meta{right_idx}),
        right_prime  => int($meta{right_prime}),
        win_sum      => Rmpz_init_set_str($meta{win_sum}, 10),
    };

    return ($state, \$ring);
}

my $resumed_state;
my $resumed_ring_ref;
if (!$FRESH && -e $CKPT_FILE) {
    ($resumed_state, $resumed_ring_ref) = load_checkpoint($CKPT_FILE);
    $START_N = $resumed_state->{n} if $resumed_state->{n} > $START_N;
    printf STDERR "[RESUME] Loaded %s at n=%d, phase=%s (prior runtime %s)\n",
        $CKPT_FILE, $resumed_state->{n}, $resumed_state->{phase},
        fmt_dur($resumed_state->{elapsed_prev});
}

my $pct_tmp = Rmpz_init();
sub pct_of_limit {
    my ($val, $limit) = @_;
    Rmpz_mul_ui($pct_tmp, $val, 10000);
    Rmpz_tdiv_q($pct_tmp, $pct_tmp, $limit);
    return Rmpz_get_ui($pct_tmp) / 100.0;
}

foreach my $n ($START_N .. $END_N) {
    my $limit = Rmpz_init();
    Rmpz_ui_pow_ui($limit, 10, $n);

    my ($state, $ring_ref);
    if ($resumed_state && $resumed_state->{n} == $n) {
        $state            = $resumed_state;
        $ring_ref         = $resumed_ring_ref;
        $resumed_state    = undef;
        $resumed_ring_ref = undef;
    }
    else {
        my $cap  = estimate_k_max($n) + 4;
        my $ring = "\0" x (2 * $cap);
        $ring_ref = \$ring;

        my $init_stream = make_prime_stream(1);
        my $p1          = $init_stream->();    # 2

        $state = {
            n            => $n,
            phase        => 'A',
            elapsed_prev => 0,
            cap          => $cap,
            max_gap_idx  => 0,
            last_p       => $p1,
            best_k       => 0,
            first_prime  => 0,
            best_prime   => Rmpz_init(),
            t            => 1,
            prefix_sum   => Math::GMPz->new($p1),
            k_max        => 0,
            left_idx     => 2,
            left_prime   => 3,
            right_idx    => 0,
            right_prime  => 0,
            win_sum      => Rmpz_init(),
        };

        printf STDERR "[START] n=%d | est K_max=%s | ring=%.2f MB\n",
            $n, fmt_int($cap), (2 * $cap) / (1024 * 1024);
    }

    my $next_prime = make_prime_stream($state->{last_p});
    my $odd_cand   = Rmpz_init();
    my $cand       = Rmpz_init();

    my $run_start = time();
    my $last_log  = $run_start;
    my $last_ckpt = $run_start;
    my $t_at_start = $state->{t};

    my $ensure_gap = sub {
        my ($idx) = @_;
        while ($state->{max_gap_idx} < $idx) {
            my $p = $next_prime->();
            $state->{max_gap_idx}++;
            vec($$ring_ref, $state->{max_gap_idx} % $state->{cap}, 16) = $p - $state->{last_p};
            $state->{last_p} = $p;
        }
    };

    # =========================================================================
    # Phase A: Stream primes until P_t >= 10^n to fix K_max & check all even K
    # =========================================================================
    if ($state->{phase} eq 'A') {
        while ($state->{prefix_sum} < $limit) {
            my $p   = $next_prime->();
            my $gap = $p - $state->{last_p};
            my $t   = $state->{t};

            if ($t >= $state->{cap} - 2) {
                $$ring_ref .= "\0" x (2 * $state->{cap});
                $state->{cap} *= 2;
            }
            vec($$ring_ref, $t % $state->{cap}, 16) = $gap;

            $state->{max_gap_idx} = $t;
            $state->{last_p}      = $p;
            $state->{prefix_sum} += $p;
            $state->{t}           = ++$t;

            if ($state->{prefix_sum} < $limit && ($t % 2 == 0)) {
                # Even length t starting at p_1 = 2
                if (is_prime($state->{prefix_sum})) {
                    $state->{best_k}      = $t;
                    $state->{first_prime} = 2;
                    Rmpz_set($state->{best_prime}, $state->{prefix_sum});
                    printf STDERR "[NEW BEST] n=%d phase=A k=%s start=2 prime=%s\n",
                        $n, fmt_int($t), Rmpz_get_str($state->{best_prime}, 10);
                }
                # Odd length t - 1 starting at p_2 = 3
                if ($t >= 4 && ($t - 1) > $state->{best_k}) {
                    Rmpz_set($odd_cand, $state->{prefix_sum});
                    $odd_cand -= 2;
                    if (is_prime($odd_cand)) {
                        $state->{best_k}      = $t - 1;
                        $state->{first_prime} = 3;
                        Rmpz_set($state->{best_prime}, $odd_cand);
                        printf STDERR "[NEW BEST] n=%d phase=A k=%s start=3 prime=%s\n",
                            $n, fmt_int($t - 1), Rmpz_get_str($state->{best_prime}, 10);
                    }
                }
            }

            # Periodic logging & checkpointing every 4,096 primes
            if (($t & 4095) == 0 || $STOP_REQUESTED) {
                my $now = time();
                if ($now - $last_log >= $LOG_INTERVAL) {
                    my $session_sec = $now - $run_start;
                    my $total_sec   = $state->{elapsed_prev} + $session_sec;
                    my $pct         = pct_of_limit($state->{prefix_sum}, $limit);
                    my $rate        = $session_sec > 0 ? ($t - $t_at_start) / $session_sec : 0;
                    my $eta         = $pct > 0.01 ? $total_sec * (100.0 - $pct) / $pct : undef;

                    printf STDERR "[LOG] n=%d Phase A: %6.2f%% | t=%s | p=%s | rate=%.2fM/s | elapsed=%s | ETA=%s | best_k=%s\n",
                        $n, $pct, fmt_int($t), fmt_int($p), $rate / 1e6,
                        fmt_dur($total_sec), fmt_dur($eta), fmt_int($state->{best_k});
                    $last_log = $now;
                }

                if ($STOP_REQUESTED || ($now - $last_ckpt >= $CKPT_INTERVAL)) {
                    $state->{elapsed_prev} += ($now - $run_start);
                    $run_start = $now;
                    save_checkpoint($CKPT_FILE, $state, $ring_ref);
                    $last_ckpt = $now;
                    exit 130 if $STOP_REQUESTED;
                }
            }
        }

        # Transition from Phase A to Phase B
        $state->{k_max}       = $state->{t} - 1;
        $state->{phase}       = 'B';
        $state->{left_idx}    = 2;
        $state->{left_prime}  = 3;
        $state->{right_idx}   = $state->{k_max};
        $state->{right_prime} = $state->{last_p};    # p_{k_max + 1}

        # P_{k_max} = prefix_sum - p_{k_max + 1}; subtracting p_1 = 2 gives sum(p_2 .. p_{k_max + 1})
        # Wait: P_{k_max} = sum(p_1 .. p_{k_max}) = prefix_sum - last_p.
        # Adding last_p (p_{k_max + 1}) and subtracting 2 gives sum(p_2 .. p_{k_max + 1}) = prefix_sum - 2!
        Rmpz_set($state->{win_sum}, $state->{prefix_sum});
        $state->{win_sum} -= 2;
        $state->{right_idx} = $state->{k_max} + 1;

        # Adjust if sum(p_2 .. p_{k_max + 1}) >= limit (i.e., p_{k_max + 1} - 2 >= limit - P_{k_max})
        while ($state->{win_sum} >= $limit) {
            $state->{win_sum} -= $state->{right_prime};
            $state->{right_idx}--;
            $state->{right_prime} -= vec($$ring_ref, $state->{right_idx} % $state->{cap}, 16);
        }

        my $now = time();
        $state->{elapsed_prev} += ($now - $run_start);
        $run_start = $now;
        printf STDERR "[PHASE B] n=%d | K_max=%s | init best_k=%s | checkpointing transition...\n",
            $n, fmt_int($state->{k_max}), fmt_int($state->{best_k});
        save_checkpoint($CKPT_FILE, $state, $ring_ref);
        $last_ckpt = $now;
    }

    # =========================================================================
    # Phase B: Slide odd-prime windows; scan lengths downward from L_max
    # =========================================================================
    my $windows_checked = 0;
    while (1) {
        # Extend right_idx as far as possible while win_sum + next_p < limit
        while (1) {
            $ensure_gap->($state->{right_idx});
            my $next_p = $state->{right_prime} + vec($$ring_ref, $state->{right_idx} % $state->{cap}, 16);
            Rmpz_set($cand, $state->{win_sum});
            $cand += $next_p;
            last if $cand >= $limit;

            Rmpz_set($state->{win_sum}, $cand);
            $state->{right_prime} = $next_p;
            $state->{right_idx}++;
        }

        my $l_max      = $state->{right_idx} - $state->{left_idx} + 1;
        my $min_target = $state->{best_k} > 3 ? $state->{best_k} : 3;
        last if $l_max < $min_target;

        # Scan odd lengths downward from l_max to min_target; first prime is optimal for this left_idx
        Rmpz_set($cand, $state->{win_sum});
        my $tail_idx   = $state->{right_idx};
        my $tail_prime = $state->{right_prime};

        for (my $len = $l_max ; $len >= $min_target ; --$len) {
            if (($len % 2 == 1)
                && ($len > $state->{best_k} || ($len == $state->{best_k} && $cand > $state->{best_prime})))
            {
                if (is_prime($cand)) {
                    $state->{best_k}      = $len;
                    $state->{first_prime} = $state->{left_prime};
                    Rmpz_set($state->{best_prime}, $cand);
                    printf STDERR "[NEW BEST] n=%d phase=B k=%s start=%s prime=%s\n",
                        $n, fmt_int($len), fmt_int($state->{left_prime}),
                        Rmpz_get_str($state->{best_prime}, 10);
                    last;
                }
            }

            last if $len == $min_target;
            $cand -= $tail_prime;
            --$tail_idx;
            $tail_prime -= vec($$ring_ref, $tail_idx % $state->{cap}, 16);
        }

        # Slide left boundary right by 1 prime
        $state->{win_sum}    -= $state->{left_prime};
        $state->{left_prime} += vec($$ring_ref, $state->{left_idx} % $state->{cap}, 16);
        $state->{left_idx}++;
        ++$windows_checked;

        my $now = time();
        if ($now - $last_log >= $LOG_INTERVAL) {
            my $total_sec = $state->{elapsed_prev} + ($now - $run_start);
            printf STDERR "[LOG] n=%d Phase B: win=%s | start_p=%s | L_max=%s | best_k=%s | elapsed=%s\n",
                $n, fmt_int($windows_checked), fmt_int($state->{left_prime}),
                fmt_int($l_max), fmt_int($state->{best_k}), fmt_dur($total_sec);
            $last_log = $now;
        }

        if ($STOP_REQUESTED || ($now - $last_ckpt >= $CKPT_INTERVAL)) {
            $state->{elapsed_prev} += ($now - $run_start);
            $run_start = $now;
            save_checkpoint($CKPT_FILE, $state, $ring_ref);
            $last_ckpt = $now;
            exit 130 if $STOP_REQUESTED;
        }
    }

    my $total_sec = $state->{elapsed_prev} + (time() - $run_start);
    printf STDERR "[DONE] n=%d completed in %s\n", $n, fmt_dur($total_sec);
    say Rmpz_get_str($state->{best_prime}, 10),
        " is the sum of $state->{best_k} consecutive primes with first prime = $state->{first_prime}";

    # Remove completed checkpoint once the final target n finishes
    unlink $CKPT_FILE if $n == $END_N && -e $CKPT_FILE;
}