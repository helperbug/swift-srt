#!/bin/bash
#
# Live interop between swift-srt's tools and libsrt's srt-live-transmit.
# Each case pushes a known byte stream through one SRT link and compares what
# came out with what went in, byte for byte.
#
#   swift build
#   Scripts/interop.sh                 # every case
#   Scripts/interop.sh call loss10     # only these
#
# Prints one PASS or FAIL line per case. Exits 0 when every case passed, 1
# when any failed, and 77 with a SKIP line when srt-live-transmit or python3
# is missing (brew install srt).
#
#   BIN        where the tools are         default: .build/debug of this repo
#   BASE_PORT  first of the 49 ports used  default: 21770
#   WORK       where logs and captures go  default: a new temp directory
#
# The script does not build. It tests the tools it finds in BIN.
#
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
BIN=${BIN:-$ROOT/.build/debug}
BASE=${BASE_PORT:-21770}
PASSPHRASE="correct-horse-battery"
FEED_SECONDS=3          # 600 datagrams of 1316 bytes at 200 a second
LIMIT=20                # the longest one of our tools waits for the link to close
ALL="listen listen-aes call call-aes serve serve-aes rendezvous rendezvous-aes loss5 loss10 tail-out keyrefresh own own-aes reject-badsecret-in reject-unsecure-in reject-badsecret-out reject-unsecure-out latency500-in latency500-out aes256-in aes256-out"

command -v srt-live-transmit >/dev/null || { echo "SKIP  srt-live-transmit not found (brew install srt)"; exit 77; }
command -v python3 >/dev/null || { echo "SKIP  python3 not found"; exit 77; }

for tool in srt-send srt-receive srt-netem; do
    [ -x "$BIN/$tool" ] || { echo "FAIL  $BIN/$tool not found, run swift build first"; exit 1; }
done

WORK=${WORK:-$(mktemp -d)}
mkdir -p "$WORK"

# Seven 188-byte packets per datagram, each with the 0x47 sync byte and a
# counter, so a missing or repeated datagram changes the bytes. What was sent
# is written to the reference file as it goes out.
cat > "$WORK/feed.py" <<'PY'
import socket, struct, sys, time
port, seconds, ref = int(sys.argv[1]), float(sys.argv[2]), sys.argv[3]
rate = 200
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
start = time.monotonic()
with open(ref, "wb") as out:
    for i in range(int(seconds * rate)):
        body = b"".join(b"\x47" + struct.pack(">IH", i, k) + bytes((i + k + j) & 0xFF for j in range(181)) for k in range(7))
        s.sendto(body, ("127.0.0.1", port)); out.write(body)
        wait = start + (i + 1) / rate - time.monotonic()
        if wait > 0: time.sleep(wait)
PY

FAILED=0
RESULTS=()
PIDS=()
LAST=0

spawn() { "$@" & LAST=$!; PIDS+=("$LAST"); }

# SIGINT lets srt-live-transmit close its socket and flush its output.
# SIGKILL ends whatever is still running after that.
reap() {
    local p
    for p in "${PIDS[@]:-}"; do [ -n "$p" ] && kill -INT "$p" 2>/dev/null; done
    sleep 0.5
    for p in "${PIDS[@]:-}"; do [ -n "$p" ] && kill -9 "$p" 2>/dev/null; done
    wait 2>/dev/null
    PIDS=()
}
trap reap EXIT

feed() {   # udp port, case name
    python3 "$WORK/feed.py" "$1" "$FEED_SECONDS" "$WORK/$2.ref"
}

# Interrupts the libsrt peer, which shuts the link down, and waits for our
# tool to see that and leave by itself. It was started with --once, and its
# --seconds is the longest this takes.
hang_up() {   # pid of the libsrt peer, pid of our tool, its log
    kill -INT "$1" 2>/dev/null
    wait "$2" 2>/dev/null
    echo "exit status $?" >> "$3"
}

verdict() {   # case name
    local name=$1 want got
    # Our receiver reports the latency it settled on; it must be the 500 asked for.
    if [ "$name" = latency500-in ] && ! grep -q "latency 500ms" "$WORK/$name.ours.log"; then
        RESULTS+=("FAIL  $name  (latency not 500 ms)"); FAILED=$((FAILED + 1)); return
    fi
    want=$(wc -c < "$WORK/$name.ref" 2>/dev/null | tr -d ' ')
    got=$(wc -c < "$WORK/$name.ts" 2>/dev/null | tr -d ' ')
    if [ "${want:-0}" -gt 0 ] && cmp -s "$WORK/$name.ref" "$WORK/$name.ts"; then
        RESULTS+=("PASS  $name  ($got bytes, identical)")
    else
        RESULTS+=("FAIL  $name  (sent ${want:-0} bytes, received ${got:-0})"); FAILED=$((FAILED + 1))
    fi
}

# libsrt calls and sends, we listen and receive.    $1 name  $2 port  $3 srt query  $4... srt-receive flags
ours_listens() {
    local name=$1 p=$2 query=$3 ours peer; shift 3
    spawn "$BIN/srt-receive" --port "$p" --out "$WORK/$name.ts" --once --seconds $LIMIT "$@" > "$WORK/$name.ours.log" 2>&1
    ours=$LAST
    sleep 1
    spawn srt-live-transmit -q "udp://127.0.0.1:$((p + 1))" "srt://127.0.0.1:$p?mode=caller&latency=200$query" > "$WORK/$name.libsrt.log" 2>&1
    peer=$LAST
    sleep 1.5
    feed $((p + 1)) "$name"
    sleep 1.5
    hang_up "$peer" "$ours" "$WORK/$name.ours.log"; reap
    verdict "$name"
}

# libsrt listens and receives, we call and send.    $1 name  $2 port  $3 srt query  $4... srt-send flags
ours_calls() {
    local name=$1 p=$2 query=$3 ours peer; shift 3
    spawn srt-live-transmit -q "srt://:$p?mode=listener&latency=200$query" "file://con" > "$WORK/$name.ts" 2> "$WORK/$name.libsrt.log"
    peer=$LAST
    sleep 1
    spawn "$BIN/srt-send" --from $((p + 1)) --to "127.0.0.1:$p" --once --seconds $LIMIT "$@" > "$WORK/$name.ours.log" 2>&1
    ours=$LAST
    sleep 1.5
    feed $((p + 1)) "$name"
    sleep 1.5
    hang_up "$peer" "$ours" "$WORK/$name.ours.log"; reap
    verdict "$name"
}

# libsrt calls and receives, we listen and send.    $1 name  $2 port  $3 srt query  $4... srt-send flags
ours_serves() {
    local name=$1 p=$2 query=$3 ours peer; shift 3
    spawn "$BIN/srt-send" --from $((p + 1)) --listen "$p" --once --seconds $LIMIT "$@" > "$WORK/$name.ours.log" 2>&1
    ours=$LAST
    sleep 1
    spawn srt-live-transmit -q "srt://127.0.0.1:$p?mode=caller&latency=200$query" "file://con" > "$WORK/$name.ts" 2> "$WORK/$name.libsrt.log"
    peer=$LAST
    sleep 1.5
    feed $((p + 1)) "$name"
    sleep 1.5
    hang_up "$peer" "$ours" "$WORK/$name.ours.log"; reap
    verdict "$name"
}

# Both sides call each other; libsrt sends, we receive.
rendezvous_receive() {
    local name=$1 p=$2 query=$3 ours peer; shift 3
    spawn "$BIN/srt-receive" --port "$p" --rendezvous "127.0.0.1:$((p + 1))" --out "$WORK/$name.ts" --once --seconds $LIMIT "$@" > "$WORK/$name.ours.log" 2>&1
    ours=$LAST
    spawn srt-live-transmit -q "udp://127.0.0.1:$((p + 2))" "srt://127.0.0.1:$p?mode=rendezvous&port=$((p + 1))&latency=200$query" > "$WORK/$name.libsrt.log" 2>&1
    peer=$LAST
    sleep 3
    feed $((p + 2)) "$name"
    sleep 1.5
    hang_up "$peer" "$ours" "$WORK/$name.ours.log"; reap
    verdict "$name"
}

# libsrt calls and sends through srt-netem, which drops datagrams both ways;
# we listen and receive. The latency is 1000 ms here and 200 ms elsewhere: at
# 200 ms the 10% case has come out one datagram short on a busy machine. The
# pause after the feed is longer to match. The proxy runs out its own time so
# that its totals are in its log.
lossy_receive() {   # $1 name  $2 port  $3 loss
    local name=$1 p=$2 loss=$3 ours peer netem
    spawn "$BIN/srt-receive" --port "$p" --out "$WORK/$name.ts" --once --seconds $LIMIT > "$WORK/$name.ours.log" 2>&1
    ours=$LAST
    spawn "$BIN/srt-netem" --listen $((p + 1)) --to "127.0.0.1:$p" --loss "$loss" --seed 42 --seconds 10 > "$WORK/$name.netem.log" 2>&1
    netem=$LAST
    sleep 1
    spawn srt-live-transmit -q "udp://127.0.0.1:$((p + 2))" "srt://127.0.0.1:$((p + 1))?mode=caller&latency=1000" > "$WORK/$name.libsrt.log" 2>&1
    peer=$LAST
    sleep 1.5
    feed $((p + 2)) "$name"
    sleep 2.5
    hang_up "$peer" "$ours" "$WORK/$name.ours.log"
    wait "$netem" 2>/dev/null; reap
    verdict "$name"
}

# We call and send through srt-netem, which drops the data packets named,
# first copies only; libsrt listens and receives. The 600th of 600 is the
# last: no later packet shows libsrt the hole, so no NAK asks for it, and
# only our sender's own tail retransmission can make the stream whole.
tail_send() {   # $1 name  $2 port  $3 data packets to drop
    local name=$1 p=$2 drop=$3 ours peer netem
    spawn srt-live-transmit -q "srt://:$p?mode=listener&latency=200" "file://con" > "$WORK/$name.ts" 2> "$WORK/$name.libsrt.log"
    peer=$LAST
    spawn "$BIN/srt-netem" --listen $((p + 1)) --to "127.0.0.1:$p" --loss 0 --drop-data "$drop" --seed 42 --seconds 10 > "$WORK/$name.netem.log" 2>&1
    netem=$LAST
    sleep 1
    spawn "$BIN/srt-send" --from $((p + 2)) --to "127.0.0.1:$((p + 1))" --once --seconds $LIMIT > "$WORK/$name.ours.log" 2>&1
    ours=$LAST
    sleep 1.5
    feed $((p + 2)) "$name"
    sleep 2.5
    hang_up "$peer" "$ours" "$WORK/$name.ours.log"
    wait "$netem" 2>/dev/null; reap
    verdict "$name"
}

# Our caller sends to our listener. Neither tells the other when it leaves,
# so both run out their own time.
own_loopback() {    # $1 name  $2 port  $3... flags for both
    local name=$1 p=$2 listener; shift 2
    spawn "$BIN/srt-receive" --port "$p" --out "$WORK/$name.ts" --seconds 8 "$@" > "$WORK/$name.listener.log" 2>&1
    listener=$LAST
    sleep 1
    spawn "$BIN/srt-send" --from $((p + 1)) --to "127.0.0.1:$p" --seconds 6 "$@" > "$WORK/$name.caller.log" 2>&1
    sleep 1.5
    feed $((p + 1)) "$name"
    wait "$listener" 2>/dev/null; reap
    verdict "$name"
}

# A refusal passes when both sides say why and, for our caller, the tool
# exits non-zero. Nothing flows, so there is nothing to compare.
refusal_verdict() {   # name, what libsrt must log, what we must log, our exit status or empty
    local name=$1 theirs=$2 ours=$3 status=$4
    if ! grep -qi "$theirs" "$WORK/$name.libsrt.log"; then
        RESULTS+=("FAIL  $name  (libsrt did not log: $theirs)"); FAILED=$((FAILED + 1))
    elif ! grep -qi "$ours" "$WORK/$name.ours.log"; then
        RESULTS+=("FAIL  $name  (we did not log: $ours)"); FAILED=$((FAILED + 1))
    elif [ -n "$status" ] && [ "$status" -eq 0 ]; then
        RESULTS+=("FAIL  $name  (srt-send exited 0)"); FAILED=$((FAILED + 1))
    else
        RESULTS+=("PASS  $name  (refused: $ours)")
    fi
}

# libsrt calls with the wrong passphrase, or none; we listen with one.
refused_caller() {   # $1 name  $2 port  $3 srt query  $4 libsrt's words  $5 ours
    local name=$1 p=$2
    spawn "$BIN/srt-receive" --port "$p" --passphrase "$PASSPHRASE" --seconds 4 > "$WORK/$name.ours.log" 2>&1
    sleep 1
    spawn srt-live-transmit "udp://127.0.0.1:$((p + 1))" "srt://127.0.0.1:$p?mode=caller&latency=200$3" > "$WORK/$name.libsrt.log" 2>&1
    sleep 2
    reap
    refusal_verdict "$name" "$4" "$5" ""
}

# We call with the wrong passphrase, or none; libsrt listens with one.
refused_call() {   # $1 name  $2 port  $3 libsrt's words  $4 ours  $5... srt-send flags
    local name=$1 p=$2 theirs=$3 ours=$4 status; shift 4
    spawn srt-live-transmit "srt://:$p?mode=listener&latency=200&passphrase=$PASSPHRASE" "file://con" > /dev/null 2> "$WORK/$name.libsrt.log"
    sleep 1
    "$BIN/srt-send" --from $((p + 1)) --to "127.0.0.1:$p" --seconds 6 "$@" > "$WORK/$name.ours.log" 2>&1
    status=$?
    reap
    refusal_verdict "$name" "$theirs" "$ours" "$status"
}

for c in ${*:-$ALL}; do
    case $c in
        listen)         ours_listens   listen         $((BASE + 0)) "" ;;
        listen-aes)     ours_listens   listen-aes     $((BASE + 2)) "&passphrase=$PASSPHRASE" --passphrase "$PASSPHRASE" ;;
        call)           ours_calls     call           $((BASE + 4)) "" ;;
        call-aes)       ours_calls     call-aes       $((BASE + 6)) "&passphrase=$PASSPHRASE" --passphrase "$PASSPHRASE" ;;
        serve)          ours_serves    serve          $((BASE + 8)) "" ;;
        serve-aes)      ours_serves    serve-aes      $((BASE + 10)) "&passphrase=$PASSPHRASE" --passphrase "$PASSPHRASE" ;;
        rendezvous)     rendezvous_receive rendezvous     $((BASE + 12)) "" ;;
        rendezvous-aes) rendezvous_receive rendezvous-aes $((BASE + 15)) "&passphrase=$PASSPHRASE" --passphrase "$PASSPHRASE" ;;
        loss5)          lossy_receive  loss5          $((BASE + 18)) 0.05 ;;
        loss10)         lossy_receive  loss10         $((BASE + 21)) 0.10 ;;
        tail-out)       tail_send      tail-out       $((BASE + 46)) 1,600 ;;
        keyrefresh)     ours_calls     keyrefresh     $((BASE + 24)) "&passphrase=$PASSPHRASE" --passphrase "$PASSPHRASE" --km-refresh 256 --km-preannounce 64 ;;
        own)            own_loopback   own            $((BASE + 26)) ;;
        own-aes)        own_loopback   own-aes        $((BASE + 28)) --passphrase "$PASSPHRASE" ;;
        reject-badsecret-in)  refused_caller reject-badsecret-in  $((BASE + 30)) "&passphrase=wrong-horse-battery" "Incorrect passphrase" "failed: bad secret" ;;
        reject-unsecure-in)   refused_caller reject-unsecure-in   $((BASE + 32)) "" "Password required or unexpected" "failed: password required or unexpected" ;;
        reject-badsecret-out) refused_call   reject-badsecret-out $((BASE + 34)) "BADSECRET" "failed: bad secret" --passphrase wrong-horse-battery ;;
        reject-unsecure-out)  refused_call   reject-unsecure-out  $((BASE + 36)) "Peer does not" "failed: password required or unexpected" ;;
        latency500-in)  ours_listens   latency500-in  $((BASE + 38)) "" --latency 500 ;;
        latency500-out) ours_calls     latency500-out $((BASE + 40)) "" --latency 500 ;;
        aes256-in)      ours_listens   aes256-in      $((BASE + 42)) "&passphrase=$PASSPHRASE&pbkeylen=32" --passphrase "$PASSPHRASE" ;;
        aes256-out)     ours_calls     aes256-out     $((BASE + 44)) "&passphrase=$PASSPHRASE" --passphrase "$PASSPHRASE" --pbkeylen 32 ;;
        *)              RESULTS+=("FAIL  $c  (no such case)"); FAILED=$((FAILED + 1)) ;;
    esac
    echo "${RESULTS[${#RESULTS[@]}-1]}"
done

echo
echo "logs in $WORK"
echo "$((${#RESULTS[@]} - FAILED)) passed, $FAILED failed"
if [ "$FAILED" -gt 0 ]; then exit 1; fi
exit 0
