#!/usr/bin/env bash
#
# Export one participant's videos (and optionally their Mongo records) from the
# VPS to this machine.
#
#   ./scripts/export-participant.sh 507f1f77bcf86cd799439011
#   ./scripts/export-participant.sh <id> --videos-only
#   ./scripts/export-participant.sh <id> --out ~/Documents/study
#
# Run it from your laptop; it drives the server over SSH so there is no
# copy-pasting between two terminals and no date to keep in sync.
#
# Everything here is a copy. Nothing modifies or deletes the participant's live
# data. The one destructive step — removing the staging copy from the server —
# happens only after the local checksums pass, and only if you confirm.
#
# See docs/extraction.md for what this does step by step and why.

set -euo pipefail

# The VPS address is deliberately not in this file — the repo is public, and
# CLAUDE.md (which holds it) is gitignored for that reason. Either add a host
# alias to ~/.ssh/config:
#
#   Host mymissionmyrecord
#     HostName <ip>
#     Port     <port>
#     User     <user>
#
# or export MMMR_SSH_HOST / MMMR_SSH_PORT before running.
SSH_HOST="${MMMR_SSH_HOST:-mymissionmyrecord}"
SSH_PORT="${MMMR_SSH_PORT:-}"
BACKEND="mmmr-web-backend-1"
MONGO="mmmr-web-mongodb-1"

OUT_BASE="$HOME/Desktop"
WITH_MONGO=1
ID=""

bold()  { printf '\033[1m%s\033[0m\n' "$1"; }
ok()    { printf '  \033[32m✓\033[0m %s\n' "$1"; }
warn()  { printf '  \033[33m!\033[0m %s\n' "$1"; }
die()   { printf '\n\033[31m✗ %s\033[0m\n' "$1" >&2; exit 1; }

usage() {
  cat <<USAGE
Usage: $(basename "$0") <participant-object-id> [options]

  <participant-object-id>   24-character hex id, e.g. 507f1f77bcf86cd799439011
                            (hex only — not ObjectId('...'))

Options:
  --videos-only   Skip the Mongo export; take the .webm files only
  --out <dir>     Where to put the export (default: ~/Desktop)
  -h, --help      Show this

Environment:
  MMMR_SSH_HOST   default: $SSH_HOST  (a ~/.ssh/config alias)
  MMMR_SSH_PORT   default: taken from ~/.ssh/config
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --videos-only) WITH_MONGO=0; shift ;;
    --out)         OUT_BASE="${2:-}"; shift 2 ;;
    -h|--help)     usage; exit 0 ;;
    -*)            die "Unknown option: $1" ;;
    *)             [ -z "$ID" ] && ID="$1" || die "Unexpected argument: $1"; shift ;;
  esac
done

[ -n "$ID" ] || { usage; exit 1; }

# Catch the two mistakes that otherwise fail in confusing ways: pasting
# ObjectId('...') wholesale, and an empty or truncated id — which would make
# the server list every user folder and report a plausible-looking number.
echo "$ID" | grep -Eq '^[0-9a-fA-F]{24}$' \
  || die "Not a 24-character hex id: '$ID'
   Paste the hex only, e.g. 507f1f77bcf86cd799439011 — not ObjectId('...')."

# With a ~/.ssh/config alias the port comes from there, so only pass -p/-P when
# a port was given explicitly.
if [ -n "$SSH_PORT" ]; then SSH_OPTS="-p $SSH_PORT"; SCP_OPTS="-P $SSH_PORT"
else SSH_OPTS=""; SCP_OPTS=""; fi

# The videos come down one at a time so the status display can name the one in
# flight. With password auth that would be one prompt per video, so every call
# shares a single multiplexed connection: one prompt for the whole run, during
# preflight. $SSH_OPTS stays clean for the hint printed at the end.
MUX_DIR="/tmp/mmmr-export-$$"
mkdir -p "$MUX_DIR"
MUX="-o ControlMaster=auto -o ControlPath=$MUX_DIR/sock -o ControlPersist=300"
cleanup() {
  [ "${TTY:-0}" = "1" ] && printf '\033[?25h'   # the status display hides it
  ssh $SSH_OPTS $MUX -O exit "$SSH_HOST" >/dev/null 2>&1 || true
  rm -rf "$MUX_DIR"
}
trap cleanup EXIT
SSH="ssh $SSH_OPTS $MUX $SSH_HOST"
SCP_OPTS="$SCP_OPTS $MUX"

# ── Status display ──────────────────────────────────────────────────────────
# Everything here is cosmetic and must degrade to nothing when stdout is not a
# terminal (a pipe, a log file, CI), where redraw escapes would be noise.
SPIN=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)
TTY=0; [ -t 1 ] && TTY=1

# macOS stat and GNU stat disagree on the size flag, same split as sha_check.
if stat -f%z . >/dev/null 2>&1; then fsize() { stat -f%z "$1" 2>/dev/null || echo 0; }
else                                fsize() { stat -c%s "$1" 2>/dev/null || echo 0; } fi

human() {
  awk -v b="$1" 'BEGIN{ split("B K M G T",u," "); i=1
    while (b >= 1024 && i < 5) { b /= 1024; i++ }
    if (i == 1) printf "%dB", b; else printf "%.1f%s", b, u[i] }'
}
mmss() { printf '%d:%02d' $(( $1 / 60 )) $(( $1 % 60 )); }

bar() {  # $1 = percent
  # The braces are not optional: bash 3.2, which is what macOS ships, treats
  # the high bytes of a multibyte character as part of a bare $name, so
  # "$out█" reads as a variable called out<0xe2> and the bar comes out as two
  # stray bytes. Append through ${out} anywhere a non-ASCII literal follows.
  local w=14 i out=""
  local fill=$(( $1 * w / 100 ))
  for ((i = 0; i < w; i++)); do
    if [ $i -lt $fill ]; then out="${out}█"; else out="${out}░"; fi
  done
  printf '%s' "$out"
}

# Spin on a background pid. The server-side archive step is minutes of silence
# otherwise, which is what made the script look hung.
spin_wait() {
  local pid=$1 msg=$2 i=0 t0=$SECONDS
  if [ "$TTY" != "1" ]; then echo "  $msg…"; wait "$pid"; return $?; fi
  while kill -0 "$pid" 2>/dev/null; do
    printf '\r  %s %s  \033[2m%s\033[0m\033[K' \
      "${SPIN[i % 10]}" "$msg" "$(mmss $((SECONDS - t0)))"
    i=$((i + 1)); sleep 0.12
  done
  printf '\r\033[K'
  wait "$pid"
}

# macOS ships `shasum` but not `sha256sum`; Git Bash and WSL ship `sha256sum`
# but usually not `shasum`. Both read the same manifest format, so just use
# whichever this machine has.
if command -v sha256sum >/dev/null 2>&1; then
  sha_check() { sha256sum -c "$1"; }
elif command -v shasum >/dev/null 2>&1; then
  sha_check() { shasum -a 256 -c "$1"; }
else
  die "Need sha256sum or shasum to verify the download, and found neither."
fi

# ── 1. Preflight ────────────────────────────────────────────────────────────
bold "Checking participant $ID on the server…"

PREFLIGHT=$($SSH bash -s -- "$ID" <<'REMOTE'
set -e
ID="$1"
docker exec mmmr-web-mongodb-1 mongosh mhmr --quiet --eval "
  const o = ObjectId('$ID');
  const u = db.users.findOne({_id:o},{username:1,displayName:1});
  print('USER='        + (u ? u.username : ''));
  print('DISPLAY='     + (u && u.displayName ? u.displayName : ''));
  print('VIDEOS='      + db.videodatas.countDocuments({userId:o}));
  print('TRANSCRIBED=' + db.videodatas.countDocuments({userId:o, isTranscribed:true}));
  print('SETS='        + db.videosets.countDocuments({userId:o}));
"
echo "FILES=$(docker exec mmmr-web-backend-1 sh -c "ls -1 /app/uploads/videos/$ID 2>/dev/null | wc -l" | tr -d ' ')"
echo "SIZE=$(docker exec mmmr-web-backend-1 sh -c "du -sh /app/uploads/videos/$ID 2>/dev/null | cut -f1" || echo '?')"
REMOTE
) || die "Could not reach the server, or the lookup failed."

get() { echo "$PREFLIGHT" | grep "^$1=" | head -1 | cut -d= -f2-; }
P_USER=$(get USER); P_DISPLAY=$(get DISPLAY)
P_VIDEOS=$(get VIDEOS); P_TRANS=$(get TRANSCRIBED)
P_SETS=$(get SETS); P_FILES=$(get FILES); P_SIZE=$(get SIZE)

[ -n "$P_USER" ] || die "No user with id $ID. Check the id and try again."

echo
echo "  participant   $P_USER  ($P_DISPLAY)"
echo "  videos        $P_VIDEOS   ($P_TRANS transcribed)"
echo "  video sets    $P_SETS"
echo "  files on disk $P_FILES   ($P_SIZE)"
echo

# A mismatch means an orphaned file, or a record whose file is gone. Worth
# knowing before it is archived, not after.
[ "$P_VIDEOS" = "$P_FILES" ] \
  || die "Mismatch: $P_VIDEOS video records but $P_FILES files on disk.
   Investigate before exporting — see docs/extraction.md."
ok "record count matches files on disk"

printf '\nExport this participant? [y/N] '
read -r REPLY </dev/tty
case "$REPLY" in [yY]*) ;; *) echo "Cancelled."; exit 0 ;; esac

# ── 2. Archive and stage on the server ──────────────────────────────────────
echo
bold "Archiving on the server…"

( $SSH bash -s -- "$ID" "$WITH_MONGO" <<'REMOTE'
set -e
ID="$1"; WITH_MONGO="$2"
STAMP=$(date +%F-%H%M)
DIR=/var/tmp/export-$ID-$STAMP

docker exec mmmr-web-backend-1 sh -c "
  cd /app/uploads/videos &&
  sha256sum $ID/* > /tmp/manifest.txt" >&2

mkdir -p "$DIR"
# Staged as the individual files rather than one tar — and not gzipped, since
# .webm is already compressed. The download then transfers one video at a time
# and can say which one it is on, instead of going silent on a single archive.
docker cp "mmmr-web-backend-1:/app/uploads/videos/$ID" "$DIR/" >&2
docker cp mmmr-web-backend-1:/tmp/manifest.txt "$DIR/" >&2
docker exec mmmr-web-backend-1 sh -c 'rm -f /tmp/manifest.txt' >&2

if [ "$WITH_MONGO" = "1" ]; then
  # Written to a file rather than inlined: quoting $oid through docker exec is
  # otherwise painful to get right.
  cat > /tmp/mongo-export.sh <<'SH'
#!/bin/sh
set -e
ID="$1"; OUT=/tmp/export
rm -rf "$OUT"; mkdir -p "$OUT"
for C in videodatas videosets contacts sharedcontents; do
  mongodump --db mhmr --collection "$C" \
    --query "{\"userId\":{\"\$oid\":\"$ID\"}}" --out "$OUT" --quiet
done
mongodump --db mhmr --collection users \
  --query "{\"_id\":{\"\$oid\":\"$ID\"}}" --out "$OUT" --quiet
SH
  docker cp /tmp/mongo-export.sh mmmr-web-mongodb-1:/tmp/mongo-export.sh >&2
  docker exec mmmr-web-mongodb-1 sh /tmp/mongo-export.sh "$ID" >&2
  docker exec mmmr-web-mongodb-1 tar czf /tmp/mongo-export.tgz -C /tmp export >&2
  docker cp mmmr-web-mongodb-1:/tmp/mongo-export.tgz "$DIR/" >&2
  docker exec mmmr-web-mongodb-1 sh -c 'rm -rf /tmp/export /tmp/mongo-export.tgz /tmp/mongo-export.sh' >&2
  rm -f /tmp/mongo-export.sh
fi

cd "$DIR" && sha256sum ./*.tgz 2>/dev/null > transfer.sha256 || true
echo "STAGED=$DIR"
REMOTE
) > "$MUX_DIR/stage.log" 2>&1 &
# The log lives in $MUX_DIR, which the EXIT trap removes — so a failure has to
# print the server's output now, not point at a path that is about to vanish.
spin_wait $! "copying videos and Mongo records out of the containers" \
  || die "Archiving failed. Nothing was changed on the server.

$(sed 's/^/   /' "$MUX_DIR/stage.log")"

STAGED=$(grep '^STAGED=' "$MUX_DIR/stage.log" | tail -1 | cut -d= -f2-)
[ -n "$STAGED" ] || die "Archiving produced no staging path. Server output:

$(sed 's/^/   /' "$MUX_DIR/stage.log")"
ok "staged at $STAGED"

# ── 3. Pull it down ─────────────────────────────────────────────────────────
echo
bold "Downloading…"

DEST="$OUT_BASE/mmmr-export-$P_USER-$ID"
mkdir -p "$DEST/$ID"

# name<TAB>bytes for every staged video, in the order they will be fetched.
LISTING=$($SSH "cd '$STAGED/$ID' && for f in *; do printf '%s\t%s\n' \"\$f\" \"\$(wc -c < \"\$f\")\"; done") \
  || die "Could not list the staged videos at $STAGED/$ID"

NAMES=(); SIZES=(); TOTAL=0
while IFS=$'\t' read -r n b; do
  [ -n "$n" ] || continue
  NAMES+=("$n"); SIZES+=("$b"); TOTAL=$((TOTAL + b))
done <<< "$LISTING"
COUNT=${#NAMES[@]}
[ "$COUNT" -gt 0 ] || die "No videos staged at $STAGED/$ID"

# One line per video when the list fits on a screen; past that, a window around
# the one in flight.
#
# The block is a fixed BLOCK lines tall and the space for it is reserved up
# front, because the redraw returns to its top with a relative cursor-up and
# that clamps at row 1: let the block scroll the terminal even once and the
# cursor can no longer reach its start, which leaves a smeared copy behind.
# Every line clears itself with \033[K, so there is no full-screen erase and
# the ellipsis rows keep their slot whether or not they have anything to say.
ROWS=$(( $(tput lines 2>/dev/null || echo 24) - 8 ))
[ "$ROWS" -lt 5 ] && ROWS=5
[ "$ROWS" -gt "$COUNT" ] && ROWS=$COUNT
BLOCK=$((ROWS + 4))   # 2 ellipsis slots + separator + summary

block_done() {  # leave the cursor on the line after the block
  local i
  for ((i = 0; i < BLOCK; i++)); do printf '\n'; done
}

draw() {  # $1 = index in flight (1-based), $2 = bytes of it already local
  [ "$TTY" = "1" ] || return 0
  local cur=$1 got=$2 i start end pct line name size out=""

  start=1; end=$COUNT
  if [ "$COUNT" -gt "$ROWS" ]; then
    start=$((cur - 2)); [ "$start" -lt 1 ] && start=1
    end=$((start + ROWS - 1)); [ "$end" -gt "$COUNT" ] && end=$COUNT
    start=$((end - ROWS + 1)); [ "$start" -lt 1 ] && start=1
  fi

  if [ "$start" -gt 1 ]; then
    out="$out    \033[2m… $((start - 1)) earlier, done\033[0m\033[K\n"
  else
    out="$out\033[K\n"
  fi

  for ((i = start; i <= end; i++)); do
    # A uuid + ".webm" is 41 characters; 44 leaves the column a little slack
    # without pushing the row past 80 — 2+1+1+44+1+7+2+14+1+4 = 77.
    name=$(printf '%-44.44s' "${NAMES[i-1]}")
    size=$(printf '%7s' "$(human "${SIZES[i-1]}")")
    if   [ "$i" -lt "$cur" ]; then line="  \033[32m✓\033[0m $name $size"
    elif [ "$i" -gt "$cur" ]; then line="  \033[2m·\033[0m \033[2m$name $size\033[0m"
    else
      pct=0
      [ "${SIZES[i-1]}" -gt 0 ] && pct=$((got * 100 / ${SIZES[i-1]}))
      [ "$pct" -gt 100 ] && pct=100
      line="  \033[33m${SPIN[SPINI % 10]}\033[0m $name $size  $(bar $pct) $(printf '%3d%%' $pct)"
    fi
    out="$out$line\033[K\n"
  done

  if [ "$end" -lt "$COUNT" ]; then
    out="$out    \033[2m… $((COUNT - end)) more queued\033[0m\033[K\n"
  else
    out="$out\033[K\n"
  fi

  local elapsed=$((SECONDS - T0)) moved=$((DONE_BYTES + got)) rate=0 eta="--:--"
  [ "$elapsed" -gt 0 ] && rate=$((moved / elapsed))
  [ "$rate" -gt 0 ] && eta=$(mmss $(( (TOTAL - moved) / rate )))
  out="$out  \033[2m────────────────────────────────────────────────────────────────\033[0m\033[K\n"
  out="$out  $((cur - 1))/$COUNT videos · $(human $moved)/$(human $TOTAL) · $(human $rate)/s · $(mmss $elapsed) elapsed · ~$eta left\033[K\n"

  printf '%b' "$out"
  printf '\033[%dA' "$BLOCK"   # back to the top of the block
}

T0=$SECONDS; DONE_BYTES=0; SPINI=0
if [ "$TTY" = "1" ]; then
  printf '\033[?25l'
  # Reserve the block's lines so the terminal does its scrolling now, while the
  # cursor-up arithmetic is still meaningless, rather than mid-run.
  for ((i = 0; i < BLOCK; i++)); do printf '\n'; done
  printf '\033[%dA' "$BLOCK"
fi

for ((k = 1; k <= COUNT; k++)); do
  NAME="${NAMES[k-1]}"
  [ "$TTY" = "1" ] || echo "  [$k/$COUNT] $NAME"
  # No shell quoting on the remote path: scp speaks SFTP (OpenSSH 9+), which
  # takes the path literally, so quotes would end up part of the filename and
  # the transfer fails on the first file. Spaces need no escaping here either.
  scp $SCP_OPTS -q "$SSH_HOST:$STAGED/$ID/$NAME" "$DEST/$ID/$NAME" \
    2>"$MUX_DIR/scp.err" &
  SCP_PID=$!
  while kill -0 "$SCP_PID" 2>/dev/null; do
    draw "$k" "$(fsize "$DEST/$ID/$NAME")"
    SPINI=$((SPINI + 1)); sleep 0.15
  done
  if ! wait "$SCP_PID"; then
    [ "$TTY" = "1" ] && { block_done; printf '\033[?25h'; }
    die "Download failed on $NAME ($k of $COUNT).
$(sed 's/^/   scp: /' "$MUX_DIR/scp.err" 2>/dev/null)

   Videos already downloaded are kept in $DEST/$ID
   The staging copy is still on the server at:
   $STAGED"
  fi
  DONE_BYTES=$((DONE_BYTES + SIZES[k-1]))
done
draw $((COUNT + 1)) 0
# Step past the block so what follows prints under it, not over it. Newlines
# rather than \033[B: cursor-down clamps at the last row, so a block sitting at
# the bottom of the screen would get written over. A newline scrolls instead,
# and leaves the block's text where it is.
[ "$TTY" = "1" ] && { block_done; printf '\033[?25h'; }

# The manifest and the Mongo dump are small; no per-file display earns its keep.
scp $SCP_OPTS -q "$SSH_HOST:$STAGED/manifest.txt" "$DEST/" 2>"$MUX_DIR/scp.err" \
  || die "Download failed on manifest.txt.
$(sed 's/^/   scp: /' "$MUX_DIR/scp.err" 2>/dev/null)

   Staging copy kept at: $STAGED"
if [ "$WITH_MONGO" = "1" ]; then
  ( scp $SCP_OPTS -q "$SSH_HOST:$STAGED/mongo-export.tgz" \
        "$SSH_HOST:$STAGED/transfer.sha256" "$DEST/" 2>"$MUX_DIR/scp.err" ) &
  spin_wait $! "downloading the Mongo export" \
    || die "Download failed on the Mongo export.
$(sed 's/^/   scp: /' "$MUX_DIR/scp.err" 2>/dev/null)

   Staging copy kept at: $STAGED"
fi
ok "downloaded to $DEST"

# ── 4. Verify ───────────────────────────────────────────────────────────────
echo
bold "Verifying…"
cd "$DEST"

if [ -f transfer.sha256 ]; then
  sha_check transfer.sha256 >/dev/null 2>&1 \
    || die "Transfer checksum failed — the Mongo export did not survive the copy.
   Staging copy kept at: $STAGED"
  ok "Mongo archive intact"
fi

# The manifest was built with `cd /app/uploads/videos && sha256sum $ID/*`, so
# its paths are relative to the parent — the videos land in $DEST/$ID for that
# reason, and this runs from $DEST, not from inside $ID.
MATCHED=$(sha_check manifest.txt 2>/dev/null | grep -c ': OK$' || true)
[ "$MATCHED" = "$P_VIDEOS" ] \
  || die "Only $MATCHED of $P_VIDEOS files verified.
   Staging copy kept at: $STAGED"
ok "$MATCHED/$P_VIDEOS videos verified byte-for-byte"

if [ "$WITH_MONGO" = "1" ] && [ -f mongo-export.tgz ]; then
  mkdir -p mongo && tar xzf mongo-export.tgz -C mongo
  BSON=$(find mongo -name '*.bson' | wc -l | tr -d ' ')
  ok "$BSON Mongo collections exported"
fi

# ── 4b. Record the export on the server ─────────────────────────────────────
# delete-participant.sh reads this to tell a team member whether a participant
# has been through the export process before it destroys their data. It lives
# on the server rather than this laptop so that any team member sees the same
# history — the local folder gets moved to an encrypted drive and would stop
# answering the question.
#
# Appended only after the checksums above pass: a failed or half-finished
# export must not read back as "exported". Tab-separated, one line per run:
#   when  id  username  files  who  kind
# It names participants, so it stays on the server and out of git.
# Relative, so it resolves against the SSH user's home on the server — a
# quoted "$HOME" would not expand on the far side and would make a directory
# literally named $HOME. An absolute MMMR_LEDGER works too.
LEDGER="${MMMR_LEDGER:-.mmmr/export-ledger.tsv}"
LEDGER_KIND=$([ "$WITH_MONGO" = "1" ] && echo full || echo videos-only)
LEDGER_LINE="$(date -u '+%Y-%m-%dT%H:%MZ')	$ID	$P_USER	$MATCHED files	$(whoami)@$(hostname -s 2>/dev/null || hostname)	$LEDGER_KIND"
if $SSH bash -s -- "$LEDGER" "$LEDGER_LINE" <<'REMOTE' 2>/dev/null
set -e
LEDGER="$1"; LINE="$2"
mkdir -p "$(dirname "$LEDGER")"
chmod 700 "$(dirname "$LEDGER")" 2>/dev/null || true
printf '%s\n' "$LINE" >> "$LEDGER"
chmod 600 "$LEDGER" 2>/dev/null || true
REMOTE
then
  ok "recorded in the export ledger"
else
  # Not fatal — the export itself is complete and verified. But the deletion
  # script will say "no export on record", so say so now rather than let that
  # be a surprise later.
  warn "could not write the export ledger on the server"
  echo "       The export is fine. But delete-participant.sh will report no"
  echo "       export on record for $P_USER, and will ask you to type the"
  echo "       username to confirm."
fi

# ── 5. Offer to clean up the server ─────────────────────────────────────────
echo
bold "Done."
echo "  $DEST"
du -sh "$DEST" | sed 's/^/  /'
echo
echo "The staging copy on the server is plaintext health data on a"
echo "public-facing host. Remove it now that the local copy is verified?"
printf 'Delete %s ? [y/N] ' "$STAGED"
read -r REPLY </dev/tty
case "$REPLY" in
  [yY]*) $SSH "rm -rf '$STAGED'" && ok "removed from server" ;;
  *)     warn "left on the server — remember to remove it:"
         echo "       ssh $SSH_OPTS $SSH_HOST \"rm -rf '$STAGED'\"" ;;
esac

echo
echo "Move this folder to an encrypted drive — it is identifiable health data."
