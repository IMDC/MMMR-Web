// Backfill `aiConsentAtRecording` on videos recorded before that field existed.
//
// The field stamps a participant's AI consent onto each video at upload time,
// so switching AI on later cannot reach back and send older recordings to
// OpenAI. Videos created before the field was added have no stamp, and the
// schema default of `false` would otherwise lock every existing participant
// out of their own reports.
//
// There is no record of what consent was at the time those videos were made —
// the flag is only enforced from now on. So this script resolves them to the
// owner's CURRENT setting: agreed -> true, anything else -> false. For agreed
// accounts that matches what already happened to their data, since consent was
// never enforced before. For declined accounts it closes the gap.
//
// Run once, after deploying the change. Idempotent: it only touches videos
// where the field is still missing.
//
//   npx tsx src/scripts/backfillAiConsent.ts [--dry-run] [--user <name>]
//
// No API calls, no cost.

import mongoose from 'mongoose';
import { config } from '../config/env';
import { VideoData } from '../models/VideoData';
import { User } from '../models/User';

const dryRun = process.argv.includes('--dry-run');
const userArg = process.argv.indexOf('--user');
const userName = userArg !== -1 ? process.argv[userArg + 1] : null;

async function main() {
  await mongoose.connect(config.mongoUri);
  console.log(`Connected to ${config.mongoUri}`);
  if (dryRun) console.log('DRY RUN — nothing will be written.\n');

  const userFilter = userName ? { username: userName } : {};
  const users = await User.find(userFilter).select('username aiConsent');
  if (userName && users.length === 0) {
    console.error(`No user named "${userName}".`);
    process.exit(1);
  }

  let totalStamped = 0;
  let totalAllowed = 0;

  for (const user of users) {
    const allowed = user.aiConsent === 'agreed';

    // Only videos with no stamp at all. A video already carrying the field was
    // recorded after the change and its value is the real thing.
    const filter = {
      userId: user._id,
      aiConsentAtRecording: { $exists: false },
    };

    const count = await VideoData.countDocuments(filter);
    if (count === 0) continue;

    console.log(
      `${user.username.padEnd(16)} aiConsent=${String(user.aiConsent).padEnd(10)} ` +
        `-> ${count} video${count === 1 ? '' : 's'} stamped ${allowed}`,
    );

    if (!dryRun) {
      await VideoData.updateMany(filter, { $set: { aiConsentAtRecording: allowed } });
    }
    totalStamped += count;
    if (allowed) totalAllowed += count;
  }

  console.log(
    `\n${dryRun ? 'Would stamp' : 'Stamped'} ${totalStamped} video(s): ` +
      `${totalAllowed} allowed, ${totalStamped - totalAllowed} blocked.`,
  );

  // Anything still unstamped belongs to no existing user — orphaned by a
  // deleted account. Report it rather than silently leaving it behind.
  const orphans = await VideoData.countDocuments({
    aiConsentAtRecording: { $exists: false },
  });
  if (orphans > 0) {
    console.log(`${orphans} video(s) still unstamped — owner account no longer exists.`);
  }

  await mongoose.disconnect();
}

main().catch(err => {
  console.error(err);
  process.exit(1);
});
