# Participant Data Deletion — Runbook

How to permanently remove one participant's account and all of their data from
the server, and how to prove afterwards that it happened.

**This is the irreversible one.** There is no undelete, no snapshot and no
rollback. The companion to this document is
[`extraction.md`](extraction.md), which copies the same data *without*
removing anything — read that one if you are not certain which you need.

---

## The short version

```bash
# 1. Take the copy first — this is the only thing that keeps the data
./scripts/export-participant.sh <24-char-hex-id>

# 2. See the account and what deletion would do, without doing it
./scripts/delete-participant.sh <id> --dry-run

# 3. Do it — two confirmations
./scripts/delete-participant.sh <id>

# 4. Remove their row from participants.tsv  ← or the account comes back
```

Step 4 is outside the script and is the one people forget. See
[The trap](#the-trap-that-undoes-everything).

---

## How the two scripts divide the work

`delete-participant.sh` **keeps no backup of any kind.** It does not take an
archive, it does not stage anything, and it does not copy anything to your
laptop. Its only job is to destroy.

Taking the copy is `export-participant.sh`'s job, and the study's rule is that
a participant is exported before they are deleted. So that the delete script
can tell you whether that rule was actually followed, each successful export
writes a line to a ledger on the server, and the delete script reads it — see
[The export ledger](#the-export-ledger).

That check is **advisory, not a gate.** A right-to-erasure request ("delete my
data entirely") is a legitimate reason for no copy to exist anywhere, and the
script must not stand in the way of honouring it. What it does instead is make
sure you know which situation you are in before you answer:

| Export ledger says | What the second confirmation asks for |
|---|---|
| This participant was exported | Type `y` |
| No export on record | **Type the participant's username** |

Typing the username is deliberately harder than a keystroke, because in that
case nothing else stands between the participant and permanent loss.

---

## When to use this

Use it when a participant withdraws and asks for their data to be removed, or
when the study has finished with an account and policy says to destroy it.

Do **not** use it to clean up test data — `resetData.ts` wipes videos and sets
while leaving accounts intact, which is almost always what you want locally.

---

## What gets deleted

On the server, for that one participant:

| Where | What |
|---|---|
| Mongo `users` | The account itself — username, password hash, display name, preferences |
| Mongo `videodatas` | Every recording's record: annotations, transcript, sentiment, word counts, crisis fields |
| Mongo `videosets` | Their sets and the AI summaries of them |
| Mongo `contacts` | Their sharing contacts |
| Mongo `sharedcontents` | Their share records |
| Mongo `sessions` | Any logged-in session belonging to them, matched on `userId` **or** `pendingUserId` — an account interrupted mid forced-password-change has only the pending one |
| Disk | `/app/uploads/videos/<id>/` — the `.webm` files themselves |

Not touched: `appsettings`, which is a global key/value collection with no
per-participant data.

Nothing else in the database references a participant, so this leaves no
orphans — `contacts` and `sharedcontents` are each owned by a single `userId`,
and share recipients are embedded documents rather than links to other
accounts.

---

## Before you start

- You need SSH access to the server. The address is not in the repo; add a
  `mymissionmyrecord` host alias to `~/.ssh/config`, or set `MMMR_SSH_HOST`
  and `MMMR_SSH_PORT`.
- **With password auth you are prompted once**, during the lookup. The script
  runs every step over one multiplexed SSH connection, so the password is not
  asked for again mid-run.
- You need the participant's 24-character hex `_id` — **the hex only**, not
  `ObjectId('…')`. Find it in Compass under `users`, or by username:
  ```bash
  ssh mymissionmyrecord "docker exec mmmr-web-mongodb-1 mongosh mhmr --quiet \
    --eval 'db.users.find({username:\"theirname\"},{username:1}).toArray()'"
  ```
- Delete **one participant at a time**, filtered by their `_id`. There is no
  batch mode on purpose.
- Confirm with whoever owns the study that this participant should be deleted.
  A wrong id here is not recoverable.

---

## Running it

```bash
./scripts/delete-participant.sh <id>
```

Options:

| Flag | Effect |
|---|---|
| `--dry-run` | Show the account and exactly what would go, change nothing, never prompt. |
| `--receipt <dir>` | Where to write the receipt. Defaults to `~/Desktop`. |

**Windows:** run it from Git Bash, or use `scripts\delete-participant.bat`.
PowerShell and `cmd` cannot run it directly.

### What it does, in order

1. **Looks the account up and shows you all of it** — username, display name,
   participant id, the date the account was created, their AI-consent answer,
   video count and how many are transcribed, how many are flagged for harm,
   **every video set by name with its own video count**, contacts, shares,
   live sessions, and the file count and size on disk. Stops if the id matches
   no user. Warns if the record count and the file count disagree, which
   usually means the id is not the account you think it is.
2. **Reports the export status** from the ledger: when it was taken, by whom,
   and how many files it holds. It warns if that export is smaller than the
   account is now (they recorded more afterwards, and those are not in it), or
   if it was a `--videos-only` export (no transcripts or annotations in it).
3. **Shows the deletion plan** — the per-collection counts it is about to
   destroy.
4. **Asks twice.** First `Are you sure you want to delete <user>? [y/N]`. Then
   a second prompt that spells out in full what is about to happen, which takes
   `y` if the participant was exported and **requires typing their username**
   if they were not.
5. **Deletes** the Mongo records, then the upload folder.
6. **Verifies.** Re-counts every collection and re-checks the folder, then
   reports either "no records and no files remain" or exactly what is left.
7. **Writes a receipt** (see below).
8. **Reminds you about `participants.tsv`.**

`--dry-run` stops after step 3 and never prompts.

---

## The export ledger

Each successful run of `export-participant.sh` appends one tab-separated line
to `.mmmr/export-ledger.tsv` in the SSH user's home directory **on the
server**:

```
when                 id                        username  files      who            kind
2026-12-07T14:22Z    507f1f77bcf86cd799439011  bob       14 files   anay@mbp       full
2026-12-05T09:10Z    65a1f0b2c3d4e5f607182940  carol     9 files    josh@thinkpad  videos-only
```

It lives on the server, not on a laptop, for two reasons: any team member's
machine then sees the same history, and the local export folder is supposed to
be moved to an encrypted drive right after the export — so it would stop
answering the question.

- **It is written only after the checksums pass.** A failed or half-finished
  export does not read back as "exported".
- **It only knows about exports run since it was added.** A participant
  exported before that will show as "no export on record", and the script says
  so when it reports that.
- **If the ledger write fails**, the export script says so at the end. The
  export itself is still complete and verified; you will just be asked to type
  the username when you delete.
- It is in the SSH user's home rather than `/var/lib` so that neither script
  ever needs `sudo`. Override with `MMMR_LEDGER` if you want it elsewhere.
- **It names participants** (username and id), so it stays on the server and
  out of git.

---

## The receipt

Each run writes `deletion-receipt-<user>-<id>-<date>.txt` to `~/Desktop` (or
`--receipt <dir>`): the participant id and username, when the account was
created, the counts before, the counts actually deleted, the prior export line
from the ledger or `NONE ON RECORD`, the post-deletion verification result, and
who ran it from which machine.

This is the study's evidence that a withdrawal request was carried out, and
when. Keep it with the study's other identifiable records — **it names a
participant, so it does not belong in the repository.**

---

## The trap that undoes everything

`seedUsers.ts` recreates every account listed in `participants.tsv`, including
one you just deleted. The next seed run would hand that username a brand new
account with a fresh set of six video sets — and it would look like the
deletion silently failed.

**Remove their row from the `participants.tsv` you seed from.** The script
prints this reminder at the end of every run, because the file lives outside
the repo and the script cannot do it for you.

---

## If it fails part-way

Every step is safe to repeat: deleting records that are already gone deletes
nothing. Re-run the identical command and read the verification block at the
end.

If the Mongo half succeeded and the file half did not, the folder is still
named after the participant id, so it stays easy to find and remove:

```bash
ssh mymissionmyrecord "docker exec mmmr-web-backend-1 rm -rf /app/uploads/videos/<id>"
```

To check for yourself what remains:

```bash
ssh mymissionmyrecord "docker exec mmmr-web-mongodb-1 mongosh mhmr --quiet --eval '
  const o = ObjectId(\"<id>\");
  print(db.users.countDocuments({_id:o}));
  print(db.videodatas.countDocuments({userId:o}));
  print(db.videosets.countDocuments({userId:o}));
'"
```

---

## Known traps

- **The id is the hex only.** Pasting `ObjectId('…')` is rejected, and an
  empty or truncated id would otherwise match nothing and look like a
  successful deletion. An uppercase paste is lower-cased, because Mongo renders
  ObjectIds lowercase and the upload folders are named from that.
- **The export ledger is a record, not a guarantee.** It says an export ran; it
  cannot tell you whether that folder still exists on someone's laptop, or
  whether it made it to the encrypted drive. Confirm the copy is somewhere safe
  before you delete the original.
- **A ledger entry can be stale.** If they recorded anything after the export
  was taken, the script warns that the export is smaller than the account. It
  does not refuse — re-export first if those recordings matter.
- **`--videos-only` exports hold no transcripts.** The script flags this, since
  deleting against one loses the analysis data permanently.
- **Backups still hold their data.** The `mongodump` archives in `~/` or
  wherever you keep server backups are *not* touched by this script. A deletion
  request that covers backups has to be handled separately, and is worth asking
  about explicitly.
- **Mongo-express is not involved.** It is off by default; deleting through a
  web admin UI skips every check above.

---

## Afterwards

- Move the export to an encrypted drive, or destroy it if the request was for
  erasure.
- File the receipt with the study records.
- Remove the row from `participants.tsv`.
