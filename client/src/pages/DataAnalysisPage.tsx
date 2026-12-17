import { useEffect, useState } from 'react';
import { useNavigate, useSearchParams } from 'react-router-dom';
import { BarChart2, TrendingUp, Cloud, FileText, Loader2 } from 'lucide-react';
import { useVideoSetStore } from '../store/videoSetStore';
import { useAnalysisStore } from '../store/analysisStore';
import { useVideoStore } from '../store/videoStore';
import { useAuthStore } from '../store/authStore';
import Header from '../components/layout/Header';

const analysisCards = [
  {
    id: 'bar',
    label: 'Bar Graph',
    description: 'Word & symptom frequency across all videos',
    icon: BarChart2,
    color: 'bg-blue-50 text-blue-600',
  },
  {
    id: 'line',
    label: 'Line Graph',
    description: 'Track how a word\'s frequency changes over time',
    icon: TrendingUp,
    color: 'bg-green-50 text-green-600',
  },
  {
    id: 'cloud',
    label: 'Word Cloud',
    description: 'Visual representation of word frequencies',
    icon: Cloud,
    color: 'bg-purple-50 text-purple-600',
  },
  {
    id: 'report',
    label: 'Text Report',
    description: 'AI-generated bullet points and summaries',
    icon: FileText,
    color: 'bg-orange-50 text-orange-600',
  },
];

export default function DataAnalysisPage() {
  const navigate = useNavigate();
  const [searchParams, setSearchParams] = useSearchParams();
  const { videoSets, fetchSets } = useVideoSetStore();
  const { videos, fetchVideos } = useVideoStore();
  const { analyzeVideoSet, clearCache } = useAnalysisStore();
  const user = useAuthStore(s => s.user);
  const [selectedSetId, setSelectedSetId] = useState(searchParams.get('setId') || '');

  const selectSet = (id: string) => {
    setSelectedSetId(id);
    setSearchParams({ setId: id }, { replace: true });
  };

  const aiGlobalEnabled = user?.aiConsent === 'agreed';

  // Modal states
  const [analyzing, setAnalyzing] = useState(false);
  const [analyzeError, setAnalyzeError] = useState<string | null>(null);

  useEffect(() => {
    Promise.all([fetchSets(), fetchVideos()]);
  }, []);

  useEffect(() => {
    if (!selectedSetId && videoSets.length > 0) {
      selectSet(videoSets[0]._id);
    }
  }, [videoSets]);

  const selectedSet = videoSets.find(s => s._id === selectedSetId);
  const setVideos = videos.filter(v => selectedSet?.videoIDs.includes(v._id));
  const transcribedCount = setVideos.filter(v => v.isTranscribed).length;

  // ── Analysis runner ───────────────────────────────────────────────
  const runAnalysisAndNavigate = async () => {
    if (!selectedSetId) return;
    setAnalyzing(true);
    setAnalyzeError(null);
    clearCache(selectedSetId);
    try {
      await analyzeVideoSet(selectedSetId);
      await Promise.all([fetchSets(), fetchVideos()]);
      navigate(`/analysis/${selectedSetId}/report`);
    } catch (err) {
      // The server explains a refusal properly — that AI is off, or that every
      // video in the set was recorded before it was turned on. Blaming the
      // connection for those sent people to check their wifi over a setting.
      const fromServer = (err as Error & { fromServer?: boolean })?.fromServer;
      setAnalyzeError(
        fromServer && (err as Error).message
          ? (err as Error).message
          : 'Analysis failed. Please check your connection and try again.',
      );
    } finally {
      setAnalyzing(false);
    }
  };

  // A report that already exists stays readable forever, whatever AI is set to
  // now — it was generated while AI was on, and reading it sends nothing to
  // OpenAI. Only making a new one is gated.
  const hasReport = !!selectedSet?.isSummaryGenerated;
  const reportBlocked = !aiGlobalEnabled && !hasReport;

  // ── Card click ────────────────────────────────────────────────────
  const handleCardClick = async (id: string) => {
    if (id !== 'report') {
      navigate(`/analysis/${selectedSetId}/${id}`);
      return;
    }
    if (hasReport) {
      // Only videos recorded with AI on can be added to a report, and only
      // while AI is still on — otherwise open what is already there rather
      // than quietly running a fresh analysis the participant did not allow.
      const hasNew =
        aiGlobalEnabled &&
        setVideos.some(v => v.isTranscribed && !v.bulletPointsLocked && v.aiConsentAtRecording);
      if (hasNew) {
        await runAnalysisAndNavigate();
      } else {
        navigate(`/analysis/${selectedSetId}/report`);
      }
      return;
    }
    // No report yet: generating one needs AI on. The card is disabled in this
    // state, so this is the backstop rather than the thing the user hits.
    if (!aiGlobalEnabled) return;
    await runAnalysisAndNavigate();
  };

  return (
    <div className="flex flex-col h-full">
      <Header title="Reports" subtitle="Analyze your health journal" />

      <div className="flex-1 overflow-y-auto p-4 space-y-5">
        {/* Video set selector */}
        <div className="card">
          <label htmlFor="set-select" className="section-title block">Select Video Set</label>
          {videoSets.length === 0 ? (
            <p className="text-sm text-gray-400">No video sets yet. Create one from Manage Videos.</p>
          ) : (
            <select
              id="set-select"
              value={selectedSetId}
              onChange={e => selectSet(e.target.value)}
              className="form-input"
            >
              {videoSets.map(s => (
                <option key={s._id} value={s._id}>{s.name} ({s.videoIDs.length} videos)</option>
              ))}
            </select>
          )}

          {selectedSet && (
            <div className="mt-3 text-sm text-gray-500">
              {transcribedCount}/{setVideos.length} videos transcribed
              {transcribedCount === 0 && (
                <span className="text-orange-500 ml-2">⚠ Transcribe videos first for best results</span>
              )}
            </div>
          )}
        </div>

        {/* Analysis error */}
        {analyzeError && (
          <div className="bg-red-50 border border-red-200 rounded-xl px-4 py-3 text-sm text-red-700">
            {analyzeError}
          </div>
        )}

        {/* Analysis cards */}
        {selectedSetId && (
          <div className="grid grid-cols-2 gap-3">
            {analysisCards.map(({ id, label, description, icon: Icon, color }) => {
              const disabled = id === 'report' && reportBlocked;
              return (
                <button
                  key={id}
                  onClick={() => handleCardClick(id)}
                  disabled={disabled}
                  aria-describedby={disabled ? 'report-disabled-reason' : undefined}
                  className={`card flex flex-col items-center text-center transition-shadow ${
                    disabled
                      ? 'opacity-60 cursor-not-allowed'
                      : 'hover:shadow-md active:scale-[0.98]'
                  }`}
                >
                  <div
                    className={`w-14 h-14 rounded-2xl flex items-center justify-center mb-3 ${
                      disabled ? 'bg-gray-100 text-gray-400' : color
                    }`}
                  >
                    <Icon size={26} aria-hidden="true" />
                  </div>
                  <h3 className={`font-semibold ${disabled ? 'text-gray-500' : 'text-gray-800'}`}>{label}</h3>
                  {/* The reason replaces the description rather than sitting next
                      to it: greying out alone would convey the state by colour. */}
                  {disabled ? (
                    <p id="report-disabled-reason" className="text-xs text-gray-500 mt-1 leading-relaxed">
                      Needs AI analysis. Turn it on in Settings to generate a report.
                    </p>
                  ) : (
                    <p className="text-xs text-gray-500 mt-1 leading-relaxed">{description}</p>
                  )}
                </button>
              );
            })}
          </div>
        )}

        {!selectedSetId && (
          <div className="text-center py-10">
            <BarChart2 size={48} className="text-gray-200 mx-auto mb-3" />
            <p className="text-gray-400">Select a video set to begin analysis</p>
          </div>
        )}
      </div>


      {/* ── Generating overlay ── */}
      {analyzing && (
        <div className="fixed inset-0 bg-black/60 z-50 flex items-center justify-center">
          <div className="bg-white rounded-2xl shadow-2xl px-8 py-6 flex flex-col items-center gap-3">
            <Loader2 size={32} className="animate-spin text-mhmr-olive" />
            <p className="font-semibold text-gray-800">Generating report...</p>
            <p className="text-xs text-gray-400">This may take a moment</p>
          </div>
        </div>
      )}
    </div>
  );
}
