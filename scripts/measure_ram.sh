#!/usr/bin/env bash
# scripts/measure_ram.sh — Mide VmRSS, PSS, RssAnon, RssFile e hijos de criperto-notes
set -euo pipefail
export LC_ALL=C

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="${BIN:-$ROOT_DIR/target/release/criperto-notes}"
WAIT_SECS="${WAIT_SECS:-6}"
EXTRA_ARGS=("$@")

if [[ ! -x "$BIN" ]]; then
    echo "Error: binario no encontrado en $BIN" >&2
    exit 1
fi

if pgrep -x criperto-notes >/dev/null 2>&1; then
    echo "Error: ya hay procesos criperto-notes corriendo. Cerralos antes de medir." >&2
    exit 1
fi

LOG_FILE="$(mktemp /tmp/criperto-notes-ram.XXXXXX.log)"
cleanup() {
    pkill -x criperto-notes 2>/dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        pgrep -x criperto-notes >/dev/null 2>&1 || break
        sleep 0.1
    done
    pkill -9 -x criperto-notes 2>/dev/null || true
    rm -f "$LOG_FILE"
}
trap cleanup EXIT

setsid "$BIN" --no-sync "${EXTRA_ARGS[@]}" >"$LOG_FILE" 2>&1 &
sleep "$WAIT_SECS"

PIDS=($(pgrep -x criperto-notes || true))
if [[ ${#PIDS[@]} -eq 0 ]]; then
    echo "Error: criperto-notes no permaneció ejecutándose." >&2
    cat "$LOG_FILE" >&2
    exit 1
fi

TOTAL_RSS=0
TOTAL_PSS=0
TOTAL_ANON=0
TOTAL_FILE=0

printf "%-8s %-8s %-8s %-8s %-8s %s\n" "PID" "RSS(MB)" "PSS(MB)" "Anon(MB)" "File(MB)" "CMD"
for P in "${PIDS[@]}"; do
    [[ -r "/proc/$P/status" ]] || continue
    RSS=$(awk '/^VmRSS:/{print $2}' "/proc/$P/status")
    ANON=$(awk '/^RssAnon:/{print $2}' "/proc/$P/status")
    FILE=$(awk '/^RssFile:/{print $2}' "/proc/$P/status")
    PSS=$(awk '/^Pss:/{s+=$2} END{print int(s)}' "/proc/$P/smaps")
    CMD=$(tr '\0' ' ' < "/proc/$P/cmdline" | cut -c1-70)

    TOTAL_RSS=$((TOTAL_RSS + RSS))
    TOTAL_PSS=$((TOTAL_PSS + PSS))
    TOTAL_ANON=$((TOTAL_ANON + ANON))
    TOTAL_FILE=$((TOTAL_FILE + FILE))

    printf "%-8s %-8.1f %-8.1f %-8.1f %-8.1f %s\n" \
        "$P" "$(awk "BEGIN{print $RSS/1024}")" "$(awk "BEGIN{print $PSS/1024}")" \
        "$(awk "BEGIN{print $ANON/1024}")" "$(awk "BEGIN{print $FILE/1024}")" "$CMD"
done

echo "--------------------------------------------------------------------------------"
printf "%-8s %-8.1f %-8.1f %-8.1f %-8.1f (%d proceso(s))\n" \
    "TOTAL" \
    "$(awk "BEGIN{print $TOTAL_RSS/1024}")" \
    "$(awk "BEGIN{print $TOTAL_PSS/1024}")" \
    "$(awk "BEGIN{print $TOTAL_ANON/1024}")" \
    "$(awk "BEGIN{print $TOTAL_FILE/1024}")" \
    "${#PIDS[@]}"

MAIN_PID="${PIDS[0]}"
echo ""
echo "Top 12 mapeos PSS del proceso principal ($MAIN_PID):"
awk '/^[0-9a-f]+-/{name=$6; if(name=="") name="[anon]"} /^Pss:/{pss[name]+=$2} /^Rss:/{rss[name]+=$2} /^Anonymous:/{anon[name]+=$2} END{for(n in pss) printf "%8.1f PSS  %8.1f RSS  %8.1f Anon  %s\n", pss[n]/1024, rss[n]/1024, anon[n]/1024, n}' "/proc/$MAIN_PID/smaps" | sort -rn | head -12

echo ""
echo "Threads proceso principal: $(ls "/proc/$MAIN_PID/task" | wc -l)"
if grep -iE "warning|error|loop|cannot open|failed" "$LOG_FILE" >/dev/null 2>&1; then
    echo "Logs relevantes:"
    grep -iE "warning|error|loop|cannot open|failed" "$LOG_FILE" | head -15
else
    echo "Logs limpios (0 warnings/errors)."
fi
