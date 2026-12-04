/**
 * 30 Hz RMS lip-sync timeline cache and clock-anchor interpolator for WebScene.
 *
 * Driven exclusively by the single PixiJS WebGL ticker in `scene.ts` without
 * introducing extra `requestAnimationFrame` loops or timers.
 */

export interface LipSyncStartCommand {
  type: 'lipSyncStart';
  utteranceId: string;
}

export interface LipSyncChunkCommand {
  type: 'lipSyncChunk';
  utteranceId: string;
  chunkIndex: number;
  startSample: number;
  sampleRate: number;
  sampleCount: number;
  envelopeHz: number;
  mouth: number[];
}

export interface LipSyncAnchorCommand {
  type: 'lipSyncAnchor';
  utteranceId: string;
  playedSamples: number;
  scheduledSamples: number;
  outputLatencySec: number;
  isPlaying: boolean;
  isStarved: boolean;
}

export interface LipSyncStopCommand {
  type: 'lipSyncStop';
  utteranceId?: string;
}

export interface LipSyncController {
  /** Reset timeline cache for a new active utterance ID. */
  start(command: LipSyncStartCommand): void;
  /** Append a 30 Hz RMS mouth openness chunk if its utterance ID matches the active utterance. */
  pushChunk(command: LipSyncChunkCommand): void;
  /** Synchronize playback cursor against a hardware-anchored audio clock snapshot. */
  updateAnchor(command: LipSyncAnchorCommand): void;
  /** Clear buffered envelope frames and trigger smooth ~80 ms mouth closure. */
  stop(utteranceId?: string): void;
  /** Immediately clear buffered frames and snap mouth openness to exact zero (used on pause/dispose). */
  resetImmediate(): void;
  /** Advance one ticker frame and return interpolated `ParamMouthOpenY` in [0, 1]. */
  step(dtMs: number): number;
  /** Return whether lip-sync currently owns `ParamMouthOpenY` (active speech or closing tail). */
  isActive(): boolean;
  /** Return current smoothed mouth openness value in [0, 1]. */
  currentOpenness(): number;
}

const DEFAULT_SAMPLE_RATE = 32_000;
const DEFAULT_ENVELOPE_HZ = 30.0;
const CLOSE_DURATION_MS = 80.0;
const MOUTH_EPSILON = 0.001;

/**
 * Clamp and sanitize a numeric openness sample into [0, 1].
 *
 * @param value Raw envelope value from Swift bridge.
 * @returns Finite value clamped to [0, 1].
 */
function sanitizeOpenness(value: number): number {
  if (!Number.isFinite(value)) return 0;
  if (value <= 0) return 0;
  if (value >= 1) return 1;
  return value;
}

/**
 * Create a stateful lip-sync timeline controller synchronized to hardware audio anchors.
 *
 * @returns LipSyncController instance owned by `scene.ts`.
 */
export function createLipSyncController(): LipSyncController {
  let activeUtteranceId: string | null = null;
  let frames: number[] = [];
  let sampleRate = DEFAULT_SAMPLE_RATE;
  let envelopeHz = DEFAULT_ENVELOPE_HZ;
  let bufferedSamples = 0;
  let scheduledSamples = 0;
  let cursorSamples = 0;
  let outputLatencySec = 0;
  let isPlaying = false;
  let isStarved = false;
  let hasActiveAnchor = false;
  let mouthOpenness = 0;
  let lastChunkIndex = -1;

  /** Clear active timeline buffers without snapping current mouth openness during normal stop. */
  function clearTimelineState(): void {
    activeUtteranceId = null;
    frames = [];
    bufferedSamples = 0;
    scheduledSamples = 0;
    cursorSamples = 0;
    outputLatencySec = 0;
    isPlaying = false;
    isStarved = false;
    hasActiveAnchor = false;
    lastChunkIndex = -1;
  }

  /** Smoothly decay mouth openness toward 0 over ~80 ms when paused, starved, or stopped. */
  function decayMouth(dtMs: number): number {
    if (mouthOpenness <= MOUTH_EPSILON) {
      mouthOpenness = 0;
      return 0;
    }
    const safeDt = Math.max(0, dtMs);
    const linearStep = safeDt / CLOSE_DURATION_MS;
    mouthOpenness = Math.max(0, mouthOpenness - Math.max(linearStep, mouthOpenness * 0.35));
    if (mouthOpenness <= MOUTH_EPSILON) {
      mouthOpenness = 0;
    }
    return mouthOpenness;
  }

  return {
    start(command) {
      if (!command.utteranceId) return;
      clearTimelineState();
      activeUtteranceId = command.utteranceId;
    },

    pushChunk(command) {
      if (!activeUtteranceId || command.utteranceId !== activeUtteranceId) return;
      if (command.chunkIndex <= lastChunkIndex) return;
      lastChunkIndex = command.chunkIndex;

      if (Number.isFinite(command.sampleRate) && command.sampleRate > 0) {
        sampleRate = command.sampleRate;
      }
      if (Number.isFinite(command.envelopeHz) && command.envelopeHz > 0) {
        envelopeHz = command.envelopeHz;
      }

      const chunkEnd = Math.max(0, command.startSample) + Math.max(0, command.sampleCount);
      if (chunkEnd > bufferedSamples) {
        bufferedSamples = chunkEnd;
      }

      if (Array.isArray(command.mouth)) {
        for (let i = 0; i < command.mouth.length; i++) {
          frames.push(sanitizeOpenness(command.mouth[i]));
        }
      }
    },

    updateAnchor(command) {
      if (!activeUtteranceId || command.utteranceId !== activeUtteranceId) return;

      if (Number.isFinite(command.scheduledSamples) && command.scheduledSamples >= 0) {
        scheduledSamples = Math.max(scheduledSamples, command.scheduledSamples);
      }
      outputLatencySec =
        Number.isFinite(command.outputLatencySec) && command.outputLatencySec > 0
          ? command.outputLatencySec
          : 0;
      const nextPlaying = Boolean(command.isPlaying);
      const nextStarved = Boolean(command.isStarved);

      // Compensate hardware speaker/Bluetooth output latency while allowing negative pre-roll
      // [-latencySamples, maxEnd] so the mouth stays closed until audio physically reaches the output.
      const latencySamples = outputLatencySec * sampleRate;
      const maxEnd = bufferedSamples > 0 ? Math.min(scheduledSamples, bufferedSamples) : scheduledSamples;
      const rawPlayed = Number.isFinite(command.playedSamples) ? command.playedSamples : 0;
      const compensated = Math.max(-latencySamples, Math.min(maxEnd, rawPlayed - latencySamples));

      if (!nextPlaying || nextStarved || !hasActiveAnchor || !isPlaying || isStarved) {
        cursorSamples = compensated;
      } else {
        // Suppress tiny CoreAudio IO quantum backward jitter (< 45 ms) while advancing monotonically,
        // yet resync cleanly if real drift exceeds 45 ms.
        const jitterToleranceSamples = 0.045 * sampleRate;
        const drift = compensated - cursorSamples;
        if (drift >= 0 || Math.abs(drift) >= jitterToleranceSamples) {
          cursorSamples = compensated;
        }
      }

      isPlaying = nextPlaying;
      isStarved = nextStarved;
      hasActiveAnchor = true;
    },

    stop(utteranceId) {
      // Ignore stale stop requests from a previously preempted utterance.
      if (utteranceId && activeUtteranceId && utteranceId !== activeUtteranceId) {
        return;
      }
      clearTimelineState();
    },

    resetImmediate() {
      clearTimelineState();
      mouthOpenness = 0;
    },

    step(dtMs) {
      if (activeUtteranceId !== null && isPlaying && !isStarved && scheduledSamples > 0) {
        // Advance local cursor between low-frequency Swift clock anchors, clamped to buffered audio.
        const safeDt = Math.max(0, dtMs);
        const maxEnd = bufferedSamples > 0 ? Math.min(scheduledSamples, bufferedSamples) : scheduledSamples;
        cursorSamples = Math.min(maxEnd, cursorSamples + (safeDt * sampleRate) / 1000);

        // Keep mouth closed during the initial outputLatencySec pre-roll or while waiting for envelope chunks.
        if (cursorSamples < 0 || frames.length === 0 || bufferedSamples <= 0) {
          return decayMouth(dtMs);
        }

        // Clamp lookup index within actually buffered PCM samples so envelope never extrapolates ahead.
        const clampedSample = Math.min(Math.max(0, cursorSamples), bufferedSamples - 1);
        const framePos = (clampedSample * envelopeHz) / sampleRate;
        const maxIdx = frames.length - 1;
        const idx0 = Math.min(maxIdx, Math.max(0, Math.floor(framePos)));
        const idx1 = Math.min(maxIdx, idx0 + 1);
        const frac = Math.min(1, Math.max(0, framePos - idx0));
        const interpolated = frames[idx0] + frac * (frames[idx1] - frames[idx0]);
        mouthOpenness = sanitizeOpenness(interpolated);
        return mouthOpenness;
      }

      return decayMouth(dtMs);
    },

    isActive() {
      return activeUtteranceId !== null || mouthOpenness > MOUTH_EPSILON;
    },

    currentOpenness() {
      return mouthOpenness;
    },
  };
}
