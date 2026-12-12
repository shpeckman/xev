#!/usr/bin/env bash
# Compares the benchmarks of two checkouts of xev on this machine and fails
# when one got slower than the threshold allows.
#
#     bench/compare.sh BASE_DIR HEAD_DIR [RUNS]
#
# Builds each benchmark in both checkouts, runs it RUNS times (default 5) per
# checkout and backend (passed as the first argument and as XEV_BACKEND), alternating between them so both see the same load,
# and compares the medians. XEV_BENCH_THRESHOLD is the allowed slowdown in
# percent (default 20); XEV_BENCH_BACKENDS the backends (default
# "io_uring epoll"). Prints a Markdown table, also appended to
# $GITHUB_STEP_SUMMARY when set, and exits with 1 on a regression.
#
# million_timers and udp_pummel are left out: the first is bound by its
# schedule, the second by what the kernel drops.
set -euo pipefail

if [ $# -lt 2 ]; then
  echo "usage: $0 BASE_DIR HEAD_DIR [RUNS]" >&2
  exit 2
fi

base=$(cd "$1" && pwd)
head=$(cd "$2" && pwd)
runs=${3:-5}
threshold=${XEV_BENCH_THRESHOLD:-20}
backends=${XEV_BENCH_BACKENDS:-io_uring epoll}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# label|benchmark|arguments after the backend|sed script printing the metric|
# "up" when higher is better, "down" when lower is
metrics=(
  "ping_pongs round trips/s|ping_pongs|100000|s/.*: \([0-9.]*\) roundtrips\/s.*/\1/p|up"
  "async_pummel callbacks/s|async_pummel|1 1000000|s/.*(\([0-9.]*\) callbacks\/sec).*/\1/p|up"
  "async (2 threads) round trips/s|async|2 200000|s/.*(\([0-9.]*\)\/sec).*/\1/p|up"
  "ping_udp round trips/s|ping_udp|200000|s/.*: \([0-9.]*\) roundtrips\/s.*/\1/p|up"
  "runner awaited alone ns/op|runner|100000 8|s/^runner x1 *\([0-9.]*\) ns\/op.*/\1/p|down"
  "runner from 8 fibers ns/op|runner|100000 8|s/^runner x8 *\([0-9.]*\) ns\/op.*/\1/p|down"
  "-Devloop=xev pipe round trips/s|evloop|100000|s/^xev [a-z_]* pipe: \([0-9.]*\) roundtrips\/s.*/\1/p|up"
  "-Devloop=xev TCP round trips/s|evloop|100000|s/^xev [a-z_]* tcp: \([0-9.]*\) roundtrips\/s.*/\1/p|up"
)

# Compiler flags of benchmarks that need them.
declare -A build_flags=(
  [evloop]="-Devloop=xev"
)

# The distinct benchmark runs behind the metrics: "benchmark|arguments".
runs_list=()
for m in "${metrics[@]}"; do
  IFS='|' read -r _ bench args _ _ <<<"$m"
  key="$bench|$args"
  case " ${runs_list[*]-} " in
    *" $key "*) ;;
    *) runs_list+=("$key") ;;
  esac
done

build() {
  local tree=$1 name=$2 bench=$3
  mkdir -p "$work/bin/$name"
  if [ -f "$tree/bench/$bench.cr" ]; then
    # shellcheck disable=SC2086
    (cd "$tree" && crystal build --release ${build_flags[$bench]-} "bench/$bench.cr" -o "$work/bin/$name/$bench")
  fi
}

for key in "${runs_list[@]}"; do
  bench=${key%%|*}
  [ -x "$work/bin/head/$bench" ] || { build "$head" head "$bench"; build "$base" base "$bench"; }
done

# Output of one run: $work/out/<tree>/<backend>/<benchmark>_<arguments>/<run>.
out_dir() {
  echo "$work/out/$1/$2/$(echo "$3" | tr ' |' '__')"
}

for backend in $backends; do
  for key in "${runs_list[@]}"; do
    bench=${key%%|*}
    args=${key#*|}
    for i in $(seq 1 "$runs"); do
      for tree in base head; do
        bin="$work/bin/$tree/$bench"
        [ -x "$bin" ] || continue
        dir=$(out_dir "$tree" "$backend" "$key")
        mkdir -p "$dir"
        # shellcheck disable=SC2086
        XEV_BACKEND=$backend "$bin" "$backend" $args >"$dir/$i" 2>&1 || echo "failed" >>"$dir/$i"
      done
    done
  done
done

# Prints the median of the metric that *script* extracts from the runs in *dir*.
median() {
  local dir=$1 script=$2
  [ -d "$dir" ] || return 0
  cat "$dir"/* | sed -n "$script" | sort -g | awk '{ v[NR] = $1 } END { if (NR) print v[int((NR + 1) / 2)] }'
}

regressed=0
table="| Benchmark | Backend | Base | Head | Change |
|---|---|---:|---:|---:|
"
for backend in $backends; do
  for m in "${metrics[@]}"; do
    IFS='|' read -r label bench args script direction <<<"$m"
    key="$bench|$args"
    old=$(median "$(out_dir base "$backend" "$key")" "$script")
    new=$(median "$(out_dir head "$backend" "$key")" "$script")
    if [ -z "$new" ]; then
      change="no result"
      regressed=1
    elif [ -z "$old" ]; then
      change="new"
    else
      change=$(awk -v o="$old" -v n="$new" -v d="$direction" -v t="$threshold" 'BEGIN {
        c = (n - o) / o * 100
        bad = (d == "up" && c < -t) || (d == "down" && c > t)
        printf "%+.1f%%%s", c, bad ? " (regression)" : ""
      }')
      case "$change" in *regression*) regressed=1 ;; esac
    fi
    table+="| $label | $backend | ${old:--} | ${new:--} | $change |
"
  done
done

summary="### Benchmarks against $(git -C "$base" rev-parse --short HEAD 2>/dev/null || echo base)

Median of $runs runs; a slowdown over $threshold% fails.

$table"
printf '%b' "$summary"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  printf '%b' "$summary" >>"$GITHUB_STEP_SUMMARY"
fi
exit "$regressed"
