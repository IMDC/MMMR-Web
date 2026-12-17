#!/usr/bin/env bash
#
# Permanently delete one participant's account and all of their data from the
# VPS — Mongo records and video files both.
#
#   ./scripts/delete-participant.sh 507f1f77bcf86cd799439011
#   ./scripts/delete-participant.sh <id> --dry-run
#
# Run it from your laptop; it drives the server over SSH.
#
# THERE IS NO UNDO AND THIS SCRIPT KEEPS NO COPY. The account, the videos, the
# transcripts and the uploaded files are gone from the server when it finishes.
# Taking the copy is export-participant.sh's job, and the study's rule is that
# a participant is exported before they are deleted. This script checks the
# server's export ledger and tells you whether that actually happened — but the
# decision stays with you, because a right-to-erasure request is a legitimate
# reason for there to be no copy at all.
#
# Two confirmations, on purpose. If there is no export on record the second one
# requires typing the username, so an un-exported account cannot be destroyed
# by two reflexive keystrokes.
#
# See docs/deletion.md for the runbook and the manual equivalent.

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

# Where export-participant.sh records each successful export, on the server so
# that any team member's laptop sees the same history. In the SSH user's home
# rather than /var/lib, so neither script ever needs sudo. It holds usernames
# and participant ids, so it is study data: keep it on the server.
# Relative, so it resolves against the SSH user's home on the server — a
# quoted "$HOME" would not expand on the far side. An absolute MMMR_LEDGER
# works too.
LEDGER="${MMMR_LEDGER:-.mmmr/export-ledger.tsv}"

DRY_RUN=0
RECEIPT_DIR=""
ID=""

bold()  { printf '\033[1m%s\033[0m\n' "$1"; }
ok()    { printf '  \033[32m✓\033[0m %s\n' "$1"; }
warn()  { printf '  \033[33m!\033[0m %s\n' "$1"; }
bad()   { printf '  \033[31m✗\033[0m %s\n' "$1"; }
die()   { printf '\n\033[31m✗ %s\033[0m\n' "$1" >&2; exit 1; }

usage() {
  cat <<USAGE
Usage: $(basename "$0") <participant-object-id> [options]

  <participant-object-id>   24-character hex id, e.g. 507f1f77bcf86cd799439011
                            (hex only — not ObjectId('...'))

Shows everything the account holds, says whether it has been exported, then
asks twice before deleting — permanently, with no backup kept — on the server:

  Mongo   users, videodatas, videosets, contacts, sharedcontents, sessions
  Disk    /app/uploads/videos/<id>/

Options:
  --dry-run        Show the account and what would be deleted, then stop.
                   Changes nothing and never prompts.
  --receipt <dir>  Where to write the deletion receipt (default: ~/Desktop)
  -h, --help       Show this

Environment:
  MMMR_SSH_HOST    default: $SSH_HOST  (a ~/.ssh/config alias)
  MMMR_SSH_PORT    default: taken from ~/.ssh/config
  MMMR_LEDGER      default: .mmmr/export-ledger.tsv in the server's SSH home
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)   DRY_RUN=1; shift ;;
    --receipt)   RECEIPT_DIR="${2:-}"; shift 2 ;;
    -h|--help)   usage; exit 0 ;;
    -*)          die "Unknown option: $1" ;;
    *)           [ -z "$ID" ] && ID="$1" || die "Unexpected argument: $1"; shift ;;
  esac
done

[ -n "$ID" ] || { usage; exit 1; }

# Catch the two mistakes that otherwise fail in confusing ways: pasting
# ObjectId('...') wholesale, and an empty or truncated id. The id is also
# substituted into a generated mongosh script below, so this check is what
# keeps that substitution safe.
echo "$ID" | grep -Eq '^[0-9a-fA-F]{24}$' \
  || die "Not a 24-character hex id: '$ID'
   Paste the hex only, e.g. 507f1f77bcf86cd799439011 — not ObjectId('...')."

# Mongo renders ObjectIds in lowercase and the upload folders are named from
# that, so an uppercase paste would look up the user fine and then miss the
# files completely.
ID=$(echo "$ID" | tr 'A-F' 'a-f')

if [ -n "$SSH_PORT" ]; then SSH_OPTS="-p $SSH_PORT"; else SSH_OPTS=""; fi

# Every step is a separate SSH call, which with password auth would be a
# separate password prompt. One multiplexed connection means one prompt for the
# whole run, during preflight — same approach as export-participant.sh.
MUX_DIR="/tmp/mmmr-delete-$$"
mkdir -p "$MUX_DIR"
MUX="-o ControlMaster=auto -o ControlPath=$MUX_DIR/sock -o ControlPersist=300"
cleanup() {
  ssh $SSH_OPTS $MUX -O exit "$SSH_HOST" >/dev/null 2>&1 || true
  rm -rf "$MUX_DIR"
}
trap cleanup EXIT
SSH="ssh $SSH_OPTS $MUX $SSH_HOST"

# ── 1. Preflight: who is this, and what are we about to destroy? ────────────
# ${ID} braced, not $ID: bash 3.2 (what macOS ships) reads the high bytes of
# the following multibyte character as part of a bare $name. Same trap as the
# bar() helper in export-participant.sh.
bold "Looking up participant ${ID}…"

PREFLIGHT=$($SSH bash -s -- "$ID" "$LEDGER" <<'REMOTE'
set -e
ID="$1"; LEDGER="$2"
docker exec mmmr-web-mongodb-1 mongosh mhmr --quiet --eval "
  const o = ObjectId('$ID');
  const u = db.users.findOne({_id:o});
  print('USER='        + (u ? u.username : ''));
  print('DISPLAY='     + (u && u.displayName ? u.displayName : ''));
  print('CREATED='     + (u && u.createdAt ? u.createdAt.toISOString().slice(0,10) : '?'));
  print('CONSENT='     + (u && u.aiConsent ? u.aiConsent : 'not answered'));
  print('VIDEOS='      + db.videodatas.countDocuments({userId:o}));
  print('TRANSCRIBED=' + db.videodatas.countDocuments({userId:o, isTranscribed:true}));
  print('FLAGGED='     + db.videodatas.countDocuments({userId:o, flagged_for_harm:true}));
  print('SETS='        + db.videosets.countDocuments({userId:o}));
  print('CONTACTS='    + db.contacts.countDocuments({userId:o}));
  print('SHARES='      + db.sharedcontents.countDocuments({userId:o}));
  print('SESSIONS='    + db.sessions.countDocuments(
    {session: new RegExp('\"(userId|pendingUserId)\":\"$ID\"')}));
  // Named sets with their own counts: the number alone does not tell you
  // whether this account was actually used or just seeded.
  db.videosets.find({userId:o},{name:1,videoIDs:1}).sort({name:1}).forEach(s =>
    print('SET=' + (s.videoIDs ? s.videoIDs.length : 0) + '\t' + s.name));
"
echo "FILES=$(docker exec mmmr-web-backend-1 sh -c "ls -1 /app/uploads/videos/$ID 2>/dev/null | wc -l" | tr -d ' ')"
echo "SIZE=$(docker exec mmmr-web-backend-1 sh -c "du -sh /app/uploads/videos/$ID 2>/dev/null | cut -f1" || echo '-')"
# The ledger is the study's record that an export happened. Missing file and
# missing row are the same answer, so neither is an error.
echo "EXPORTED=$(grep -h "	$ID	" "$LEDGER" 2>/dev/null | tail -1 || true)"
REMOTE
) || die "Could not reach the server, or the lookup failed.
   Nothing was deleted."

get() { echo "$PREFLIGHT" | grep "^$1=" | head -1 | cut -d= -f2-; }
P_USER=$(get USER);         P_DISPLAY=$(get DISPLAY)
P_CREATED=$(get CREATED);   P_CONSENT=$(get CONSENT)
P_VIDEOS=$(get VIDEOS);     P_TRANS=$(get TRANSCRIBED)
P_FLAGGED=$(get FLAGGED);   P_SETS=$(get SETS)
P_CONTACTS=$(get CONTACTS); P_SHARES=$(get SHARES)
P_SESSIONS=$(get SESSIONS); P_FILES=$(get FILES)
P_SIZE=$(get SIZE);         P_EXPORT=$(get EXPORTED)

[ -n "$P_USER" ] || die "No user with id $ID. Check the id and try again.
   Nothing was deleted.

   To find a participant's id by username:
     ssh $SSH_HOST \"docker exec $MONGO mongosh mhmr --quiet \\
       --eval 'db.users.find({username:\\\"theirname\\\"},{username:1})'\""

[ -z "$P_DISPLAY" ] && P_DISPLAY="no display name set"

echo
bold "$P_USER  ($P_DISPLAY)"
echo
printf '  %-16s %s\n' "participant id"  "$ID"
printf '  %-16s %s\n' "account created" "$P_CREATED"
printf '  %-16s %s\n' "AI consent"      "$P_CONSENT"
echo
printf '  %-16s %s\n' "videos"     "$P_VIDEOS   ($P_TRANS transcribed)"
printf '  %-16s %s\n' "video sets" "$P_SETS"
# Set lines are "SET=<count>\t<name>"; name last so a name with spaces or an
# "=" in it cannot shift the count.
echo "$PREFLIGHT" | grep '^SET=' | while IFS=$'\t' read -r count name; do
  printf '  %-16s   %-28s %s\n' "" "${name}" "${count#SET=} videos"
done
printf '  %-16s %s\n' "contacts"      "$P_CONTACTS"
printf '  %-16s %s\n' "shares"        "$P_SHARES"
printf '  %-16s %s\n' "sessions"      "$P_SESSIONS"
printf '  %-16s %s\n' "files on disk" "$P_FILES   ($P_SIZE)"
if [ "$P_FLAGGED" != "0" ]; then
  printf '  %-16s %s\n' "support flags" "$P_FLAGGED video(s) flagged for harm"
fi
echo

# A record with no file, or a file with no record, usually means the id is not
# the account you think it is. Not fatal — a deletion should still clear both —
# but you should know before you answer the prompt, not after.
if [ "$P_VIDEOS" != "$P_FILES" ]; then
  warn "$P_VIDEOS video records but $P_FILES files on disk — they disagree"
fi

# ── 2. Has this participant been exported? ──────────────────────────────────
HAVE_EXPORT=0
if [ -n "$P_EXPORT" ]; then
  HAVE_EXPORT=1
  E_WHEN=$(echo "$P_EXPORT" | cut -f1)
  E_FILES=$(echo "$P_EXPORT" | cut -f4)
  E_WHO=$(echo "$P_EXPORT" | cut -f5)
  E_KIND=$(echo "$P_EXPORT" | cut -f6)
  ok "exported $E_WHEN by ${E_WHO:-unknown} ($E_FILES)"
  # A --videos-only export has the .webm files but no Mongo dump, so the
  # transcripts, annotations and AI summaries are not in it. Deleting against
  # one loses the analysis data even though an export is on record.
  if [ "$E_KIND" = "videos-only" ]; then
    warn "that was a --videos-only export: the videos were copied, but the"
    echo "       transcripts, annotations and summaries were NOT. Re-run the"
    echo "       export without --videos-only if you need those kept."
  fi
  # An export older than their newest recording is not a copy of what is here.
  E_COUNT=$(echo "${E_FILES:-0}" | grep -Eo '^[0-9]+' || echo 0)
  if [ -n "$E_COUNT" ] && [ "$E_COUNT" -lt "$P_VIDEOS" ] 2>/dev/null; then
    warn "that export holds $E_COUNT videos but the account now has $P_VIDEOS —"
    echo "       they recorded more after it was taken, and those are not in it"
  fi
else
  bad "NO EXPORT ON RECORD for this participant"
  echo "       The study's rule is that a participant is exported before they"
  echo "       are deleted. Either run the export first:"
  echo
  echo "         ./scripts/export-participant.sh $ID"
  echo
  echo "       …or, if this is a right-to-erasure request where no copy should"
  echo "       exist, carry on — you will be asked to type the username."
  echo
  echo "       The ledger only knows about exports run since it was added, so"
  echo "       an older export will not show up here."
fi

[ -n "$RECEIPT_DIR" ] || RECEIPT_DIR="$HOME/Desktop"

# ── 3. The plan ─────────────────────────────────────────────────────────────
echo
if [ "$DRY_RUN" = "1" ]; then bold "Would delete, permanently:"; else bold "Will delete, permanently:"; fi
echo "  Mongo  users            1"
echo "  Mongo  videodatas       $P_VIDEOS"
echo "  Mongo  videosets        $P_SETS"
echo "  Mongo  contacts         $P_CONTACTS"
echo "  Mongo  sharedcontents   $P_SHARES"
echo "  Mongo  sessions         $P_SESSIONS"
echo "  Disk   /app/uploads/videos/$ID/   ($P_FILES files, $P_SIZE)"

if [ "$DRY_RUN" = "1" ]; then
  echo
  ok "dry run — nothing was deleted, nothing was changed"
  exit 0
fi

# ── 4. Confirm, twice ───────────────────────────────────────────────────────
echo
printf 'Are you sure you want to delete %s? [y/N] ' "$P_USER"
read -r REPLY </dev/tty
case "$REPLY" in [yY]*) ;; *) echo "Cancelled. Nothing was deleted."; exit 0 ;; esac

echo
bold "Last chance — read this before answering."
echo
echo "  Deleting $P_USER ($P_DISPLAY) will:"
echo
echo "   • remove the account, so they can no longer log in at all"
echo "   • destroy all $P_VIDEOS of their video recordings on the server"
echo "   • destroy their transcripts, annotations, sentiment scores, word"
echo "     counts and AI summaries, in every one of their $P_SETS video sets"
echo "   • destroy their sharing contacts and share records"
if [ "$HAVE_EXPORT" = "1" ]; then
  echo
  echo "  This script keeps NO backup. The only copy will be the export taken"
  echo "  on $E_WHEN — if that has been deleted or was never moved off the"
  echo "  laptop, this data is gone for good."
else
  echo
  echo "  This script keeps NO backup, and NO EXPORT IS ON RECORD. As far as"
  echo "  this server knows, no copy of this participant's data exists"
  echo "  anywhere. After this runs, their data is gone for good."
fi
echo
echo "  There is no undelete, no snapshot and no rollback."
echo

if [ "$HAVE_EXPORT" = "1" ]; then
  printf 'Type y to delete %s permanently: ' "$P_USER"
  read -r REPLY2 </dev/tty
  case "$REPLY2" in [yY]*) ;; *) echo "Cancelled. Nothing was deleted."; exit 0 ;; esac
else
  # Deliberately harder than a keystroke, because nothing else is standing
  # between an un-exported participant and permanent loss.
  printf 'Type the username (%s) to confirm, or anything else to cancel: ' "$P_USER"
  read -r REPLY2 </dev/tty
  [ "$REPLY2" = "$P_USER" ] \
    || { echo "That is not '$P_USER'. Cancelled. Nothing was deleted."; exit 0; }
fi

# ── 5. Delete ───────────────────────────────────────────────────────────────
echo
bold "Deleting…"

# The id is substituted into a generated script via a placeholder rather than
# quoted through docker exec — the same approach the export script uses for its
# mongodump query, because nesting shell, docker and mongosh quoting is where
# this kind of script goes wrong. $ID is 24 hex characters (checked above).
DELETED=$($SSH bash -s -- "$ID" <<'REMOTE'
set -e
ID="$1"
cat > /tmp/mmmr-delete.js <<'JS'
const o = ObjectId('__ID__');
const n = {};
n.videos   = db.videodatas.deleteMany({ userId: o }).deletedCount;
n.sets     = db.videosets.deleteMany({ userId: o }).deletedCount;
n.contacts = db.contacts.deleteMany({ userId: o }).deletedCount;
n.shares   = db.sharedcontents.deleteMany({ userId: o }).deletedCount;
// connect-mongo stores the session as a JSON string, so the owner is matched
// on the serialised field rather than a typed one. pendingUserId as well as
// userId: an account interrupted mid forced-password-change has only the
// pending one, and that row would otherwise outlive the account.
n.sessions = db.sessions.deleteMany(
  { session: new RegExp('"(userId|pendingUserId)":"__ID__"') }).deletedCount;
n.user     = db.users.deleteOne({ _id: o }).deletedCount;
Object.keys(n).forEach(k => print('DEL_' + k.toUpperCase() + '=' + n[k]));
JS
sed -i "s/__ID__/$ID/g" /tmp/mmmr-delete.js
docker cp /tmp/mmmr-delete.js mmmr-web-mongodb-1:/tmp/mmmr-delete.js >&2
docker exec mmmr-web-mongodb-1 mongosh mhmr --quiet --file /tmp/mmmr-delete.js
docker exec mmmr-web-mongodb-1 rm -f /tmp/mmmr-delete.js >&2
rm -f /tmp/mmmr-delete.js

# Files last: if this fails the folder is still named after the id, so the
# verification below can name it and it stays easy to find and remove.
docker exec mmmr-web-backend-1 sh -c "rm -rf /app/uploads/videos/$ID" >&2
REMOTE
) || die "Deletion failed part-way through. Re-run the same command — every
   step is safe to repeat — then check the verification output."

d() { echo "$DELETED" | grep "^$1=" | head -1 | cut -d= -f2-; }
D_USER=$(d DEL_USER);     D_VIDEOS=$(d DEL_VIDEOS)
D_SETS=$(d DEL_SETS);     D_CONTACTS=$(d DEL_CONTACTS)
D_SHARES=$(d DEL_SHARES); D_SESSIONS=$(d DEL_SESSIONS)

ok "users            $D_USER"
ok "videodatas       $D_VIDEOS"
ok "videosets        $D_SETS"
ok "contacts         $D_CONTACTS"
ok "sharedcontents   $D_SHARES"
ok "sessions         $D_SESSIONS"
ok "upload folder    removed"

# ── 6. Verify nothing is left ───────────────────────────────────────────────
echo
bold "Verifying…"

LEFTOVER=$($SSH bash -s -- "$ID" <<'REMOTE'
set -e
ID="$1"
docker exec mmmr-web-mongodb-1 mongosh mhmr --quiet --eval "
  const o = ObjectId('$ID');
  print('LEFT_USERS='    + db.users.countDocuments({_id:o}));
  print('LEFT_VIDEOS='   + db.videodatas.countDocuments({userId:o}));
  print('LEFT_SETS='     + db.videosets.countDocuments({userId:o}));
  print('LEFT_CONTACTS=' + db.contacts.countDocuments({userId:o}));
  print('LEFT_SHARES='   + db.sharedcontents.countDocuments({userId:o}));
  print('LEFT_SESSIONS=' + db.sessions.countDocuments(
    {session: new RegExp('\"(userId|pendingUserId)\":\"$ID\"')}));
"
echo "LEFT_DIR=$(docker exec mmmr-web-backend-1 sh -c "[ -d /app/uploads/videos/$ID ] && echo present || echo gone")"
REMOTE
) || die "Deleted, but the verification check could not run. Re-run with
   --dry-run to see what is left."

l() { echo "$LEFTOVER" | grep "^$1=" | head -1 | cut -d= -f2-; }
REMAIN=$(( $(l LEFT_USERS) + $(l LEFT_VIDEOS) + $(l LEFT_SETS) \
         + $(l LEFT_CONTACTS) + $(l LEFT_SHARES) + $(l LEFT_SESSIONS) ))
LEFT_DIR=$(l LEFT_DIR)

if [ "$REMAIN" = "0" ] && [ "$LEFT_DIR" = "gone" ]; then
  ok "no records and no files remain for $ID"
  VERDICT="verified: no records and no files remain"
else
  warn "something is still there:"
  echo "$LEFTOVER" | sed 's/^/       /'
  VERDICT="INCOMPLETE — see the leftover counts above"
fi

# ── 7. Receipt ──────────────────────────────────────────────────────────────
mkdir -p "$RECEIPT_DIR"
RECEIPT="$RECEIPT_DIR/deletion-receipt-$P_USER-$ID-$(date +%F-%H%M).txt"
cat > "$RECEIPT" <<RECEIPT_BODY
MMMR participant data deletion
==============================

participant id    $ID
username          $P_USER
display name      $P_DISPLAY
account created   $P_CREATED
deleted at        $(date '+%Y-%m-%d %H:%M:%S %Z')
run by            $(whoami) on $(hostname)
backup kept       none — this script keeps no copy
prior export      ${P_EXPORT:-NONE ON RECORD}

Counted before deletion
  videos                  $P_VIDEOS ($P_TRANS transcribed)
  video sets              $P_SETS
  contacts                $P_CONTACTS
  shares                  $P_SHARES
  sessions                $P_SESSIONS
  files on disk           $P_FILES ($P_SIZE)

Deleted
  users                   $D_USER
  videodatas              $D_VIDEOS
  videosets               $D_SETS
  contacts                $D_CONTACTS
  sharedcontents          $D_SHARES
  sessions                $D_SESSIONS
  upload folder           /app/uploads/videos/$ID

Post-deletion check
  $VERDICT

This file names a study participant. Store it with the study's other
identifiable records, not in the repository.
RECEIPT_BODY

echo
ok "receipt written to $RECEIPT"

# ── 8. The thing that would undo all of this ────────────────────────────────
echo
bold "One more step, outside this script."
echo
echo "  seedUsers.ts recreates every account listed in participants.tsv, and"
echo "  would bring '$P_USER' straight back — new account, fresh video sets —"
echo "  the next time it runs."
echo
echo "  Remove their row from the participants.tsv you seed from, or this"
echo "  deletion will quietly undo itself."
