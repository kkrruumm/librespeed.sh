#!/bin/sh
set -e

SERVER_LIST_URL="https://librespeed.org/backend-servers/servers.php"

DURATION=10 # seconds per throughput test
CONCURRENT=8 # parallel curl workers per throughput test
TIMEOUT=10 # curl --connect-timeout
PING_COUNT=10 # latency samples (1 extra is taken and dropped as warmup)
CHUNK_MB=100 # per-request download size, librespeed caps at 100
NO_DL=0
NO_UL=0
LIST_ONLY=0
SECURE=0
DEBUG=0
IPV="" # "-4" or "-6", empty = auto
IFACE=""
S_ID=""

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

printf '\033[?25l' # hide cursor
trap 'printf "\033[?25h"' EXIT INT TERM HUP # restore cursor when the script exits

for i in curl awk jq ; do
    type "$i" > /dev/null ||
        die "Script dependency not met: $i"
done

while [ $# -gt 0 ]; do
    case "$1" in
        --duration) DURATION="$2"; shift ;;
        --list) LIST_ONLY=1 ;;
        --server) S_ID="$2"; shift ;;
        --timeout) TIMEOUT="$2"; shift ;;
        --interface) IFACE="--interface $2"; shift ;;
        --secure) SECURE=1 ;;
        --ping-count) PING_COUNT="$2"; shift ;;
        --concurrent) CONCURRENT="$2"; shift ;;
        --chunk-mb) CHUNK_MB="$2"; shift ;;
        --no-download) NO_DL=1 ;;
        --no-upload) NO_UL=1 ;;
        --debug) DEBUG=1 ;;
        -4|-6) IPV="$1" ;;
        *) die "Unknown option: $1" ;;
    esac
    shift
done

# librespeeds garbage.php caps the chunk, clamp so workers dont fail
[ "$CHUNK_MB" -gt 100 ] && CHUNK_MB=100

CURL_OPTS="-s --connect-timeout $TIMEOUT $IPV $IFACE"
[ "$SECURE" = "1" ] && CURL_OPTS="$CURL_OPTS --ssl-reqd"

spin() {
    pid=$1
    spinstr='|/-\'
    while kill -0 "$pid" 2>/dev/null; do
        printf ' [%c]  \b\b\b\b\b\b' "$spinstr"
        spinstr=${spinstr#?}${spinstr%???}
        sleep 0.2
    done
    printf '    \b\b\b\b'
}

# bits/sec to human units
humanize() {
    awk -v b="$1" 'BEGIN {
        if (b >= 1e9) printf "%.2f Gbit/s", b/1e9
        else if (b >= 1e6) printf "%.2f Mbit/s", b/1e6
        else if (b >= 1e3) printf "%.2f Kbit/s", b/1e3
        else printf "%.0f bit/s", b
    }'
}

# some paths to garbage.php vary depending on the server apparently
url_for() { printf '%s/%s' "${1%/}" "${2#/}"; }

RAW=$(curl $CURL_OPTS "$SERVER_LIST_URL") || die "Failed to fetch server list"

if [ "$LIST_ONLY" = "1" ]; then
    printf "%-5s %-30s %s\n" "ID" "NAME" "SERVER"
    echo "$RAW" | jq -r '.[] | "\(.id)\t\(.name)\t\(.server)"' \
        | awk -F'\t' '{printf "%-5s %-30s %s\n", $1, $2, $3}'
    exit 0
fi

if [ -n "$S_ID" ]; then
    FILTER="select((.id|tostring) == \"$S_ID\")"
else
    FILTER="."
fi

SELECTED=$(echo "$RAW" | jq -r ".[] | $FILTER | [.id,.name,.server,.dlURL,.ulURL,.pingURL] | join(\"|\")")
[ -z "$SELECTED" ] && die "No matching server found"

IFS='|' read -r S_ID S_NAME S_HOST S_DL S_UL S_PNG <<EOF
$SELECTED
EOF

echo "Server: $S_NAME ($S_HOST)"

# latency = (time_starttransfer - time_pretransfer) * 1000 (ms)
# jitter  = mean of latency_i - latency_{i-1}
# this is a lot less complicated than it looks, tldr-
# time_pretransfer is the amount of time curl took to finish setup and start receiving
# time_starttransfer is when the first byte arrived
# the difference betwewen these is serverside latency, which is theoretically cleaner than RTT due to TCP overhead
# tail -n +2 drops the first sample
# awk then computes each ping in MS, sums them for the mean latency, computes current - previous between pings and averages them,
# which gives us our jitter measurement
printf "Testing Latency... "
_tmp=$(mktemp)
(
    i=0
    while [ $i -le "$PING_COUNT" ]; do
        curl $CURL_OPTS -o /dev/null \
            -w '%{time_starttransfer} %{time_pretransfer}\n' \
            "$(url_for "$S_HOST" "$S_PNG")"
        i=$((i+1))
    done | tail -n +2 | awk '
        {
            ms = ($1 - $2) * 1000
            sum += ms
            if (NR > 1) { d = ms - prev; if (d < 0) d = -d; jit += d }
            prev = ms; n++
        }
        END { printf "%.2f ms (Jitter: %.2f ms)", sum/n, jit/(n-1) }' > "$_tmp"
) & spin $!

cat "$_tmp"; echo
rm -f "$_tmp"

run_throughput() {
    _label=$1
    _curl_cmd=$2

    printf 'Testing %s... ' "$_label"
    _tmp=$(mktemp)
    ( # subshell the whole throughput run so spin can track it
        i=0
        while [ $i -lt "$CONCURRENT" ]; do
            ( # per-worker subshell
                _ws=$(printf '%s000000000' "$(date +%s)") # starting timestamp
                _bytes=0
                _end=$(( $(date +%s) + DURATION ))
                while : ; do
                    _remaining=$(( _end - $(date +%s) ))
                    [ "$_remaining" -le 0 ] && break
                    _b=$($_curl_cmd "$i" "$_remaining")
                    _bytes=$(( _bytes + ${_b:-0} ))
                done
                _we=$(printf '%s000000000' "$(date +%s)") # ending timestamp

                # one summary line per worker
                awk -v b="$_bytes" -v s="$_ws" -v e="$_we" \
                    'BEGIN { printf "%d %.6f\n", b, (e-s)/1e9 }'
            ) >> "$_tmp" &
            i=$((i+1))
        done
        wait
    ) & spin $!

    # sum each workers rate * 8, this gives us bits per second as opposed to bytes per second as produced by above
    _bps=$(awk '
        { if ($2 > 0) bps += $1 / $2 }
        END { printf "%.0f", bps * 8 }' "$_tmp")
    humanize "$_bps"; echo

    if [ "$DEBUG" = "1" ]; then
        printf '  [debug] per-worker (bytes wall_secs rate_mbps):\n'
        awk '{ printf "    %12d  %7.3fs  %7.1f Mbit/s\n", $1, $2, ($1*8/$2)/1e6 }' "$_tmp"
    fi
    rm -f "$_tmp"
}

dl_curl() {
    _url="$(url_for "$S_HOST" "$S_DL")?ckSize=$CHUNK_MB&r=${1}_$(printf '%s000000000' "$(date +%s)")"

    # || true so a curl --max-time exit doesnt trip set -e and
    # kill the worker subshell mid-loop
    curl $CURL_OPTS --max-time "$2" -o /dev/null \
        -w '%{size_download}\n' "$_url" || true
}

ul_curl() {
    _url="$(url_for "$S_HOST" "$S_UL")?r=$1"
    dd if=/dev/zero bs=1M count=1000 2>/dev/null | \
        curl $CURL_OPTS --max-time "$2" --data-binary @- -o /dev/null \
            -w '%{size_upload}\n' "$_url" || true
}

[ "$NO_DL" = "0" ] && run_throughput "Download" dl_curl
[ "$NO_UL" = "0" ] && run_throughput "Upload"   ul_curl
