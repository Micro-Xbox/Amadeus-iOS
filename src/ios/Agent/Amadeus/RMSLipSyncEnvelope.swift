import Foundation

/// Structured 30 Hz RMS lip-sync envelope chunk aligned to an utterance's PCM sample timeline.
///
/// Each chunk carries its exact ``startSample`` offset and ``sampleCount`` on the continuous audio timeline
/// (including ``0.3 s`` inter-segment silence and short tail chunks), enabling ``MouthTimelineSampler`` and
/// the Live2D WebView ticker to look up ``mouth`` values by actual hardware-played sample position.
struct MouthEnvelopeChunk: Codable, Sendable, Equatable {
    let utteranceID: UUID
    let chunkIndex: Int
    let startSample: Int64
    let sampleRate: Int
    let sampleCount: Int
    let envelopeHz: Double
    let mouth: [Float]

    init(
        utteranceID: UUID,
        chunkIndex: Int,
        startSample: Int64,
        sampleRate: Int = 32_000,
        sampleCount: Int,
        envelopeHz: Double = 30.0,
        mouth: [Float]
    ) {
        self.utteranceID = utteranceID
        self.chunkIndex = chunkIndex
        self.startSample = startSample
        self.sampleRate = sampleRate
        self.sampleCount = sampleCount
        self.envelopeHz = envelopeHz
        self.mouth = mouth
    }
}

/// Stateful per-utterance 30 Hz RMS lip-sync envelope generator across streaming PCM chunks.
///
/// Maintains exact fractional frame boundaries, residual partial-window sum-of-squares, and asymmetric
/// attack/release smoothing across chunk boundaries so cross-chunk transitions and inter-segment silence
/// remain completely continuous without jumps or glitches.
struct MouthEnvelopeGenerator: Sendable {
    let utteranceID: UUID
    let sampleRate: Int
    let envelopeHz: Double
    let noiseFloorRMS: Float
    let referencePeakRMS: Float
    let perceptualGamma: Float
    let attack: Float
    let release: Float

    private var utteranceTotalSamples: Int64 = 0
    private var emittedFramesTotal: Int64 = 0
    private var nextFrameEndSample: Int64
    private var pendingSumSquares: Double = 0.0
    private var pendingSampleCount: Int = 0
    private var smoothedMouth: Float = 0.0
    private var silentFrameStreak: Int = 0
    private var nextChunkIndex: Int = 0

    init(
        utteranceID: UUID,
        sampleRate: Int = 32_000,
        envelopeHz: Double = 30.0,
        noiseFloorRMS: Float = 0.006,
        referencePeakRMS: Float = 0.16,
        perceptualGamma: Float = 0.65,
        attack: Float = 0.65,
        release: Float = 0.30
    ) {
        self.utteranceID = utteranceID
        self.sampleRate = sampleRate
        self.envelopeHz = envelopeHz
        self.noiseFloorRMS = noiseFloorRMS
        self.referencePeakRMS = referencePeakRMS
        self.perceptualGamma = perceptualGamma
        self.attack = attack
        self.release = release
        self.nextFrameEndSample = Self.frameBoundarySample(
            frameIndex: 1,
            sampleRate: sampleRate,
            envelopeHz: envelopeHz
        )
    }

    /// Compute the exact cumulative integer sample index where frame ``frameIndex`` completes.
    private static func frameBoundarySample(
        frameIndex: Int64,
        sampleRate: Int,
        envelopeHz: Double
    ) -> Int64 {
        Int64((Double(frameIndex) * Double(sampleRate) / envelopeHz).rounded())
    }

    /// Convert one window RMS value into a smoothed, finite mouth openness value in ``[0.0, 1.0]``.
    private mutating func stepEnvelope(rms: Float) -> Float {
        let target: Float
        if !rms.isFinite || rms <= noiseFloorRMS {
            target = 0.0
        } else {
            let span = max(referencePeakRMS - noiseFloorRMS, 1e-4)
            let normalized = min(max((rms - noiseFloorRMS) / span, 0.0), 1.0)
            target = powf(normalized, perceptualGamma)
        }

        if target > smoothedMouth {
            silentFrameStreak = 0
            smoothedMouth += attack * (target - smoothedMouth)
        } else {
            if target == 0.0 {
                silentFrameStreak += 1
            } else {
                silentFrameStreak = 0
            }

            // Use gentle release for brief syllable dips, then accelerate closure during sustained >=0.17s pauses
            // so 0.3s (9 frames at 30 Hz, even with 1 boundary-straddling frame) always settles to exact 0.0.
            let effectiveRelease: Float
            if target == 0.0 && silentFrameStreak >= 5 {
                effectiveRelease = 0.55
            } else {
                effectiveRelease = release
            }
            smoothedMouth += effectiveRelease * (target - smoothedMouth)

            if target == 0.0 && (smoothedMouth < 0.005 || silentFrameStreak >= 8) {
                smoothedMouth = 0.0
            }
        }

        let clamped = min(max(smoothedMouth, 0.0), 1.0)
        smoothedMouth = clamped.isFinite ? clamped : 0.0
        return smoothedMouth
    }

    /// Process one sequential PCM chunk along the continuous utterance sample timeline.
    ///
    /// - Throws: ``AmadeusAudioError.nonFiniteAudio`` if any input sample is ``NaN`` or ``+/-Inf``.
    mutating func processChunk(chunkIndex: Int, samples: [Float]) throws -> MouthEnvelopeChunk {
        let chunkStartSample = utteranceTotalSamples
        var chunkMouth: [Float] = []
        let approxFrames = Int(ceil(Double(samples.count + pendingSampleCount) * envelopeHz / Double(sampleRate)))
        chunkMouth.reserveCapacity(max(0, approxFrames))

        // Accumulate sample squares continuously across chunk boundaries until each 30 Hz boundary is reached.
        for sample in samples {
            if !sample.isFinite {
                throw AmadeusAudioError.nonFiniteAudio
            }
            let dSample = Double(sample)
            pendingSumSquares += dSample * dSample
            pendingSampleCount += 1
            utteranceTotalSamples += 1

            if utteranceTotalSamples >= nextFrameEndSample {
                let rms = Float(sqrt(pendingSumSquares / Double(max(1, pendingSampleCount))))
                chunkMouth.append(stepEnvelope(rms: rms))
                pendingSumSquares = 0.0
                pendingSampleCount = 0
                emittedFramesTotal += 1
                nextFrameEndSample = Self.frameBoundarySample(
                    frameIndex: emittedFramesTotal + 1,
                    sampleRate: sampleRate,
                    envelopeHz: envelopeHz
                )
            }
        }

        nextChunkIndex = max(nextChunkIndex, chunkIndex + 1)
        return MouthEnvelopeChunk(
            utteranceID: utteranceID,
            chunkIndex: chunkIndex,
            startSample: chunkStartSample,
            sampleRate: sampleRate,
            sampleCount: samples.count,
            envelopeHz: envelopeHz,
            mouth: chunkMouth
        )
    }

    /// Flush any remaining partial sample window at the end of an utterance.
    mutating func flush(chunkIndex: Int? = nil) -> MouthEnvelopeChunk? {
        guard pendingSampleCount > 0 else {
            return nil
        }
        let rms = Float(sqrt(pendingSumSquares / Double(pendingSampleCount)))
        let finalValue = stepEnvelope(rms: rms)
        let tailStart = utteranceTotalSamples - Int64(pendingSampleCount)
        let idx = chunkIndex ?? nextChunkIndex
        nextChunkIndex = idx + 1
        pendingSumSquares = 0.0
        pendingSampleCount = 0
        emittedFramesTotal += 1
        nextFrameEndSample = Self.frameBoundarySample(
            frameIndex: emittedFramesTotal + 1,
            sampleRate: sampleRate,
            envelopeHz: envelopeHz
        )
        return MouthEnvelopeChunk(
            utteranceID: utteranceID,
            chunkIndex: idx,
            startSample: tailStart,
            sampleRate: sampleRate,
            sampleCount: 0,
            envelopeHz: envelopeHz,
            mouth: [finalValue]
        )
    }
}

/// Timeline cache and sample-indexed interpolator mirroring the Live2D WebView ticker lookup logic.
///
/// Buffers incoming ``MouthEnvelopeChunk`` payloads for one ``utteranceID``, rejects stale chunks belonging
/// to any other utterance, interpolates openness at ``playedSamples``, and freezes/closes smoothly to ``0.0``
/// whenever playback stops or experiences buffer starvation.
struct MouthTimelineSampler: Sendable {
    private(set) var activeUtteranceID: UUID?
    private(set) var sampleRate: Int = 32_000
    private(set) var envelopeHz: Double = 30.0
    private(set) var bufferedSamples: Int64 = 0
    private(set) var frames: [Float] = []
    private(set) var lastSampledValue: Float = 0.0

    init(utteranceID: UUID? = nil) {
        self.activeUtteranceID = utteranceID
    }

    mutating func startUtterance(_ utteranceID: UUID) {
        activeUtteranceID = utteranceID
        bufferedSamples = 0
        frames.removeAll(keepingCapacity: true)
        lastSampledValue = 0.0
    }

    @discardableResult
    mutating func append(_ chunk: MouthEnvelopeChunk) -> Bool {
        guard let active = activeUtteranceID, chunk.utteranceID == active else {
            return false
        }
        sampleRate = chunk.sampleRate
        envelopeHz = chunk.envelopeHz
        let chunkEnd = chunk.startSample + Int64(max(0, chunk.sampleCount))
        if chunkEnd > bufferedSamples {
            bufferedSamples = chunkEnd
        }
        for value in chunk.mouth {
            frames.append(value.isFinite ? min(max(value, 0.0), 1.0) : 0.0)
        }
        return true
    }

    mutating func sample(
        atPlayedSample playedSample: Int64,
        isPlaying: Bool,
        isStarved: Bool,
        decayStep: Float = 0.35
    ) -> Float {
        // Freeze timeline advancement and decay smoothly to 0.0 during starvation, pause, or stop.
        guard activeUtteranceID != nil, isPlaying, !isStarved, !frames.isEmpty, bufferedSamples > 0 else {
            lastSampledValue *= max(0.0, min(1.0, 1.0 - decayStep))
            if lastSampledValue < 0.004 {
                lastSampledValue = 0.0
            }
            return lastSampledValue
        }

        // Never extrapolate past actually buffered PCM samples.
        let clampedSample = min(max(Int64(0), playedSample), bufferedSamples - 1)
        let framePos = Double(clampedSample) * envelopeHz / Double(sampleRate)
        let maxIdx = frames.count - 1
        let idx0 = min(max(0, Int(floor(framePos))), maxIdx)
        let idx1 = min(idx0 + 1, maxIdx)
        let frac = Float(min(max(0.0, framePos - Double(idx0)), 1.0))
        let interpolated = frames[idx0] + frac * (frames[idx1] - frames[idx0])
        lastSampledValue = interpolated.isFinite ? min(max(interpolated, 0.0), 1.0) : 0.0
        return lastSampledValue
    }

    mutating func reset() {
        activeUtteranceID = nil
        bufferedSamples = 0
        frames.removeAll()
        lastSampledValue = 0.0
    }
}
