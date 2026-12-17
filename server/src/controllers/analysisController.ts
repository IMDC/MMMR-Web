import { Request, Response } from 'express';
import { VideoData } from '../models/VideoData';
import { VideoSet } from '../models/VideoSet';
import { User } from '../models/User';
import { analyzeVideoTranscript, analyzeVideoSet } from '../services/chatgptService';
import {
  FrequencyData,
  formatForBarGraph,
  formatForWordCloud,
  getWordListForDropdown,
  calculateLineGraphData,
  processTranscriptToFrequency,
} from '../services/frequencyService';
import { getPainSentiment, getPainBias, SentimentType } from '../services/sentimentService';

interface SentimentConflictPayload {
  videoId: string;
  videoTitle: string;
  userSentiment: SentimentType;
  aiSentiment: SentimentType;
}

export async function analyzeVideo(req: Request, res: Response) {
  const { videoId, skipTextReports } = req.body;
  if (!videoId) return res.status(400).json({ error: 'videoId is required' });

  const video = await VideoData.findOne({ _id: videoId, userId: req.userId });
  if (!video) return res.status(404).json({ error: 'Video not found' });

  if (!video.transcript || !video.transcript.trim()) {
    return res.status(400).json({ error: 'Video has no transcript yet. Transcribe it first.' });
  }

  // Consent is read off the video, not the account: a recording made while AI
  // was switched off stays off limits even after it is switched back on.
  if (!video.aiConsentAtRecording) {
    return res.status(403).json({
      error:
        'This video was recorded while AI analysis was turned off, so it cannot be analyzed. ' +
        'That applies even if AI analysis is turned on later.',
    });
  }

  if (skipTextReports) {
    // Sentiment only — no bullet/sentence generation
    const { analyzeVideoTranscript: analyze } = await import('../services/chatgptService');
    const result = await analyze(
      video.transcript,
      Array.from(video.emotionStickers || []),
      video.numericPainScale,
      Array.from(video.textComments || []),
    );

    await VideoData.findByIdAndUpdate(videoId, {
      sentiment: result.weightedSentiment.overallSentiment,
      biasAdjustedSentiment: result.weightedSentiment.overallSentiment,
      bulletSentiments: JSON.stringify(result.weightedSentiment.bulletSentiments),
    });

    return res.json({ sentiment: result.weightedSentiment.overallSentiment });
  }

  const result = await analyzeVideoTranscript(
    video.transcript,
    Array.from(video.emotionStickers || []),
    video.numericPainScale,
    Array.from(video.textComments || []),
  );

  // Single consolidated update — fixes the duplicate-write bug from mobile
  await VideoData.findByIdAndUpdate(videoId, {
    tsOutputBullet: result.tsOutputBullet,
    tsOutputSentence: result.tsOutputSentence,
    sentiment: result.weightedSentiment.overallSentiment,
    biasAdjustedSentiment: result.weightedSentiment.overallSentiment,
    bulletSentiments: JSON.stringify(result.weightedSentiment.bulletSentiments),
    bulletPointsLocked: true,
    markupsChangedSinceAnalysis: false,
    isTranscribed: true,
  });

  res.json({
    tsOutputBullet: result.tsOutputBullet,
    tsOutputSentence: result.tsOutputSentence,
    sentiment: result.weightedSentiment.overallSentiment,
    bulletSentiments: result.weightedSentiment.bulletSentiments,
    conflictDetected: result.weightedSentiment.conflictDetected,
    userSentiment: result.weightedSentiment.userSentiment,
    aiSentiment: result.weightedSentiment.aiSentiment,
    videoTitle: video.title,
  });
}

export async function analyzeVideoSetSummary(req: Request, res: Response) {
  const { videoSetId, forceAll } = req.body;
  if (!videoSetId) return res.status(400).json({ error: 'videoSetId is required' });

  const set = await VideoSet.findOne({ _id: videoSetId, userId: req.userId });
  if (!set) return res.status(404).json({ error: 'Video set not found' });

  // A text report is never generated while AI is off. This is the server-side
  // half of the greyed-out button in Reports: an existing report stays readable
  // because reading it does not come through here, but nothing new is made.
  const owner = await User.findById(req.userId).select('aiConsent');
  if (owner?.aiConsent !== 'agreed') {
    return res.status(403).json({
      error:
        'Text reports need AI analysis, which is turned off. You can turn it on in Settings — ' +
        'it will apply to videos you record from then on.',
    });
  }

  const videos = await VideoData.find({ _id: { $in: set.videoIDs }, userId: req.userId });

  // Analyze each video individually so tsOutputBullet / tsOutputSentence / sentiment
  // are written to VideoData — mirrors the Android per-video analysis flow.
  let didAnalyzeNew = false;
  // Each video's own AI-vs-markup difference is detected here and nowhere else —
  // the set-level aggregate mixes every video's stickers together, so only these
  // per-video results can name a video in the alert.
  const conflicts: SentimentConflictPayload[] = [];
  for (const video of videos) {
    if (!video.transcript?.trim()) continue;
    // Videos recorded while AI was off are skipped even on a forceAll run, and
    // so never contribute a transcript to the set-level aggregate below.
    if (!video.aiConsentAtRecording) continue;
    if (!forceAll && video.bulletPointsLocked) continue;
    try {
      const perVideo = await analyzeVideoTranscript(
        video.transcript,
        Array.from(video.emotionStickers || []),
        video.numericPainScale,
        Array.from(video.textComments || []),
      );
      await VideoData.findByIdAndUpdate(video._id, {
        tsOutputBullet: perVideo.tsOutputBullet,
        tsOutputSentence: perVideo.tsOutputSentence,
        sentiment: perVideo.weightedSentiment.overallSentiment,
        biasAdjustedSentiment: perVideo.weightedSentiment.overallSentiment,
        bulletSentiments: JSON.stringify(perVideo.weightedSentiment.bulletSentiments),
        bulletPointsLocked: true,
        markupsChangedSinceAnalysis: false,
      });
      if (perVideo.weightedSentiment.conflictDetected) {
        conflicts.push({
          videoId: String(video._id),
          videoTitle: video.title,
          userSentiment: perVideo.weightedSentiment.userSentiment,
          aiSentiment: perVideo.weightedSentiment.aiSentiment,
        });
      }
      // Update local reference so set-level aggregation uses fresh data
      video.sentiment = perVideo.weightedSentiment.overallSentiment;
      didAnalyzeNew = true;
    } catch (err) {
      console.error(`[analyzeVideoSetSummary] Failed to analyze video ${video._id}:`, err);
      // Continue to the next video — one failure shouldn't block the rest
    }
  }

  // If nothing new was analyzed (all videos already locked) and this isn't a
  // force-all, skip the expensive set-level GPT call and return the existing
  // summary — but only if there IS one. A new set built from already-analyzed
  // videos has no summary of its own, and returning the empty one left the
  // report page saying the summary had not been generated, with no way to ask
  // for it short of Regenerate.
  if (!didAnalyzeNew && !forceAll && set.isSummaryGenerated) {
    return res.json({
      summaryAnalysisBullet: set.summaryAnalysisBullet,
      summaryAnalysisSentence: set.summaryAnalysisSentence,
      sentiment: set.sentiment,
      bulletSentiments: set.bulletSentiments ? JSON.parse(set.bulletSentiments as unknown as string) : [],
      conflictDetected: false,
      conflicts: [],
    });
  }

  // The aggregate is built from consented videos only. Skipping them in the
  // per-video loop above is not enough on its own — this call sends the
  // transcripts to OpenAI a second time, as one batch, so an unfiltered list
  // here would leak exactly what the loop refused to send.
  const consented = videos.filter(v => v.aiConsentAtRecording);
  const transcripts = consented.map(v => v.transcript || '');
  const allStickers = consented.flatMap(v => Array.from(v.emotionStickers || []));
  const painBiases = consented.map(v => getPainBias(getPainSentiment(v.numericPainScale)));

  if (!transcripts.some(t => t.trim())) {
    return res.status(400).json({
      error:
        'None of the videos in this set can be included in a text report, because they were ' +
        'recorded while AI analysis was turned off. Videos you record from now on, with AI ' +
        'analysis on, can be included.',
    });
  }

  const result = await analyzeVideoSet(transcripts, allStickers, painBiases);

  await VideoSet.findByIdAndUpdate(videoSetId, {
    summaryAnalysisBullet: result.summaryAnalysisBullet,
    summaryAnalysisSentence: result.summaryAnalysisSentence,
    isSummaryGenerated: true,
    sentiment: result.weightedSentiment.overallSentiment,
    bulletSentiments: JSON.stringify(result.weightedSentiment.bulletSentiments),
  });

  res.json({
    summaryAnalysisBullet: result.summaryAnalysisBullet,
    summaryAnalysisSentence: result.summaryAnalysisSentence,
    sentiment: result.weightedSentiment.overallSentiment,
    bulletSentiments: result.weightedSentiment.bulletSentiments,
    conflictDetected: result.weightedSentiment.conflictDetected,
    conflicts,
  });
}

export async function getFrequencyData(req: Request, res: Response) {
  const { videoSetId } = req.params;
  const minCount = parseInt(req.query.minCount as string || '2', 10);

  const set = await VideoSet.findOne({ _id: videoSetId, userId: req.userId });
  if (!set) return res.status(404).json({ error: 'Video set not found' });

  const videos = await VideoData.find({
    _id: { $in: set.videoIDs },
    userId: req.userId,
    isTranscribed: true,
  });

  // Maps are passed through unfiltered; minCount is applied to the combined
  // set-wide totals inside the format helpers. Filtering each video first both
  // hid words that were frequent across the set and understated the totals of
  // the words that survived.
  const freqMaps: FrequencyData[] = videos
    .filter(v => v.frequencyData)
    .map(v => {
      try {
        return {
          map: JSON.parse(v.frequencyData) as Record<string, number>,
          datetime: v.datetimeRecorded.toISOString(),
          videoID: v._id.toString(),
        };
      } catch {
        return null;
      }
    })
    .filter((x): x is FrequencyData => x !== null);

  const barData = formatForBarGraph(freqMaps, minCount);
  const wordCloudData = formatForWordCloud(freqMaps, minCount);
  const wordList = getWordListForDropdown(freqMaps, minCount);

  res.json({ barData, wordCloudData, wordList, freqMaps });
}

export async function getLineGraphData(req: Request, res: Response) {
  const { videoSetId } = req.params;
  const word = req.query.word as string;
  if (!word) return res.status(400).json({ error: 'word query param is required' });

  const set = await VideoSet.findOne({ _id: videoSetId, userId: req.userId });
  if (!set) return res.status(404).json({ error: 'Video set not found' });

  const videos = await VideoData.find({
    _id: { $in: set.videoIDs },
    userId: req.userId,
    isTranscribed: true,
  }).sort({ datetimeRecorded: 1 });

  const freqMaps: FrequencyData[] = videos
    .filter(v => v.frequencyData)
    .map(v => {
      try {
        return {
          map: JSON.parse(v.frequencyData),
          datetime: v.datetimeRecorded.toISOString(),
          videoID: v._id.toString(),
        };
      } catch {
        return null;
      }
    })
    .filter((x): x is FrequencyData => x !== null);

  const data = calculateLineGraphData(freqMaps, word);
  res.json(data);
}

export async function reprocessFrequency(req: Request, res: Response) {
  const { videoId } = req.body;
  if (!videoId) return res.status(400).json({ error: 'videoId is required' });

  const video = await VideoData.findOne({ _id: videoId, userId: req.userId });
  if (!video) return res.status(404).json({ error: 'Video not found' });

  const freqMap = processTranscriptToFrequency(video.transcript, 1);
  await VideoData.findByIdAndUpdate(videoId, { frequencyData: JSON.stringify(freqMap) });

  res.json({ frequencyData: freqMap });
}
