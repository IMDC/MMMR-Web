import fs from 'fs';
import path from 'path';
import FormData from 'form-data';
import axios from 'axios';
import { config } from '../config/env';
import { userUploadDir } from '../utils/userPaths';
import { extractAudio, cleanupAudio } from './ffmpegService';
import { detectCrisisContent, CrisisDetectionResult } from './crisisService';
import { processTranscriptToFrequency, FrequencyMap } from './frequencyService';
import { generateVideoSummary } from './chatgptService';
import { toCanadianEnglish } from './canadianSpellingService';

export type TranscriptionStage =
  | 'audio_extraction_start'
  | 'audio_extraction_done'
  | 'whisper_start'
  | 'whisper_done'
  | 'crisis_check'
  | 'frequency_analysis'
  | 'finalizing'
  | 'complete'
  | 'error';

export type ProgressCallback = (stage: TranscriptionStage, progress: number, message: string) => void;

export interface TranscriptionResult {
  transcript: string;
  crisisResult: CrisisDetectionResult;
  frequencyData: FrequencyMap;
  videoSummary?: string;
  videoTopics?: string[];
}

const MAX_FILE_SIZE_BYTES = 25 * 1024 * 1024; // 25 MB Whisper limit

export async function transcribeVideo(
  userId: string,
  videoFilename: string,
  onProgress?: ProgressCallback,
  // Whether this video may be sent to GPT for its summary. Comes from the
  // video's own `aiConsentAtRecording`, not the account's current setting, so a
  // recording made while AI was off is never summarized later. Defaults to
  // false: a caller that forgets to pass it declines rather than consents.
  allowAiSummary = false,
): Promise<TranscriptionResult> {
  const emit = (stage: TranscriptionStage, progress: number, message: string) => {
    onProgress?.(stage, progress, message);
  };

  let mp3Filename: string | null = null;

  try {
    // Step 1: Extract audio
    emit('audio_extraction_start', 5, 'Extracting audio from video...');
    mp3Filename = await extractAudio(userId, videoFilename);
    emit('audio_extraction_done', 30, 'Audio extracted successfully');

    const mp3Path = path.join(userUploadDir(userId), mp3Filename);
    const fileSize = fs.statSync(mp3Path).size;

    if (fileSize > MAX_FILE_SIZE_BYTES) {
      throw new Error(`Audio file too large for Whisper API (${(fileSize / 1024 / 1024).toFixed(1)} MB > 25 MB)`);
    }

    // Step 2: Send to Whisper
    emit('whisper_start', 35, 'Sending audio to Whisper for transcription...');

    if (!config.openAiKey) {
      throw new Error('OpenAI API key not configured');
    }

    const formData = new FormData();
    formData.append('file', fs.createReadStream(mp3Path), {
      filename: mp3Filename,
      contentType: 'audio/mpeg',
    });
    formData.append('model', 'whisper-1');
    // 'en' only — Whisper takes bare ISO-639-1 codes, so there is no 'en-CA'.
    formData.append('language', 'en');
    // Deliberately NO `prompt` parameter. Whisper treats it as preceding
    // speech rather than as an instruction, so on a silent or noisy clip it
    // can transcribe the prompt's own words into a participant's transcript.
    // A spelling prompt also bought nothing: every word such a prompt would
    // name is already guaranteed by toCanadianEnglish() below. Do not add one.

    const response = await axios.post(
      'https://api.openai.com/v1/audio/transcriptions',
      formData,
      {
        headers: {
          ...formData.getHeaders(),
          Authorization: `Bearer ${config.openAiKey}`,
        },
        maxContentLength: Infinity,
        maxBodyLength: Infinity,
      },
    );

    // Re-spell before anything reads the transcript. Crisis detection and
    // frequency counting both run on the text below, and frequency counts must
    // trace back to the stored transcript verbatim — so the Canadian form has
    // to be in place before either of them sees it, not applied afterwards.
    const transcript: string = toCanadianEnglish(response.data?.text || '');
    emit('whisper_done', 60, 'Transcription complete');

    // Step 3: Crisis detection
    emit('crisis_check', 70, 'Checking for crisis content...');
    const crisisResult = detectCrisisContent(transcript);

    // Step 4: Frequency analysis
    emit('frequency_analysis', 80, 'Analyzing word frequencies...');
    const frequencyData = processTranscriptToFrequency(transcript, 1);

    // Step 5: Quick AI summary (lightweight, non-blocking if it fails).
    // Skipped outright when the participant had AI off at recording time — the
    // transcript must not reach OpenAI at all in that case, so this is a guard
    // around the call rather than a filter on its result.
    const summaryResult = allowAiSummary
      ? await generateVideoSummary(transcript).catch(() => null)
      : null;

    // Not 'complete': the SSE controller sends that itself once the results are
    // persisted, and its event is the one carrying the crisis payload. Emitting
    // 'complete' here too made clients close the stream on this first event and
    // never receive the second.
    emit('finalizing', 95, 'Finishing up...');

    return {
      transcript,
      crisisResult,
      frequencyData,
      videoSummary: summaryResult?.sentence,
      videoTopics: summaryResult?.topics,
    };
  } finally {
    // Always clean up audio file
    if (mp3Filename) {
      await cleanupAudio(userId, mp3Filename).catch(() => {});
    }
  }
}
