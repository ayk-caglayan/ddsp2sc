// ===== SPECTRAL MAPPING MODULE =====
// Maps loaded spectra to user-defined target spectra
// Uses deviation preservation to maintain natural variations
// Uses nearest frequency matching for partial assignment
//
// PREREQUISITE: Run harmonic_noise_unified_controller.scd first to load spectral data
//
(
// ========================================
// CONFIGURATION
// ========================================

// Check if data is loaded
if (~freqHarmonicArrays.isNil or: { ~ampHarmonicArrays.isNil }) {
    "❌ ERROR: No spectral data loaded!".postln;
    "   Please run harmonic_noise_unified_controller.scd first.".postln;
    "   This module requires ~freqHarmonicArrays and ~ampHarmonicArrays to be defined.".postln;
} {
    "✓ Spectral data found: % harmonics, % frames".format(
        ~numHarmonics, ~displayFrames
    ).postln;

    // ========================================
    // SPECTRAL MAPPING VARIABLES
    // ========================================

    ~targetFreqs = nil;              // Array of target frequencies
    ~targetAmps = nil;               // Array of target amplitudes (optional)
    ~partialMapping = nil;           // Maps loaded partial index → target index
    ~mappedFreqArrays = nil;         // Result: mapped frequencies
    ~mappedAmpArrays = nil;          // Result: mapped amplitudes
    ~partialMask = nil;              // Boolean array: which partials are active

    // Deviation preservation settings
    ~deviationScale = 1.0;           // Scale factor for preserved deviations (0=none, 1=original, >1=exaggerated)
    ~referenceMode = \mean;          // Reference calculation: \mean, \median, \first
    ~muteUnmappedPartials = true;    // Silence partials that don't match any target

    // Matching settings
    ~frequencyTolerance = 0.5;       // Tolerance for frequency matching (ratio, e.g., 0.5 = within 50%)

    // Pre-calculate reference values for each loaded partial
    ~loadedPartialStats = nil;

    // ========================================
    // NOISE HANDLING SETTINGS
    // ========================================
    ~noiseHandlingMode = \none;      // \none, \freqRatio, \spectralEnvelope, \hnrPreserve, \formantEmphasis, \bandwidthScale
    ~noiseDeviationScale = 1.0;      // Deviation scale for noise (separate from harmonics)
    ~formantWidth = 200;             // Hz - bandwidth around formant peaks for emphasis
    ~formantBoost = 2.0;             // Boost factor for noise at formant frequencies
    ~mappedNoiseFreqArrays = nil;    // Result: mapped noise frequencies
    ~mappedNoiseMagArrays = nil;     // Result: mapped noise magnitudes

    // ========================================
    // HELPER FUNCTIONS
    // ========================================

    // Keep unified controller's pitch/stretch transform working after mapping/noise strategies.
    ~syncUnifiedSources = {
        var harmSrc, noiseSrc;

        harmSrc = if (~mappedFreqArrays.notNil) { ~mappedFreqArrays } { ~freqHarmonicArrays };
        noiseSrc = if (~mappedNoiseFreqArrays.notNil) { ~mappedNoiseFreqArrays } { ~noiseFreqArrays };

        if (~setSpectralSources.notNil) {
            ~setSpectralSources.value(harmSrc, noiseSrc);
        } {
            // Fallback: at least keep rescaled arrays pointing somewhere valid
            ~rescaledFreqArrays = harmSrc.deepCopy;
            ~rescaledNoiseFreqArrays = noiseSrc.deepCopy;
        };

        if (~refreshUnifiedTransform.notNil) {
            ~refreshUnifiedTransform.value;
        };

        if (~updateUnifiedVisualization.notNil) {
            ~updateUnifiedVisualization.value;
        };
    };

    // Calculate statistics for all loaded partials
    ~calculatePartialStats = {
        ~loadedPartialStats = ~numHarmonics.collect { |h|
            var freqValues, ampValues, meanFreq, medianFreq, firstFreq;
            var meanAmp, medianAmp, firstAmp;

            // Collect valid frequency values
            freqValues = ~displayFrames.collect { |f|
                ~freqHarmonicArrays[h][f]
            }.select { |v| v.notNil and: { v > 0 and: { v.isNaN.not } } };

            // Collect valid amplitude values
            ampValues = ~displayFrames.collect { |f|
                ~ampHarmonicArrays[h][f]
            }.select { |v| v.notNil and: { v.isNaN.not } };

            // Calculate frequency stats
            if (freqValues.size > 0) {
                meanFreq = freqValues.mean;
                medianFreq = freqValues.sort[freqValues.size div: 2];
                firstFreq = freqValues[0];
            } {
                meanFreq = 0; medianFreq = 0; firstFreq = 0;
            };

            // Calculate amplitude stats
            if (ampValues.size > 0) {
                meanAmp = ampValues.mean;
                medianAmp = ampValues.sort[ampValues.size div: 2];
                firstAmp = ampValues[0];
            } {
                meanAmp = 0; medianAmp = 0; firstAmp = 0;
            };

            // Return dictionary-like array
            IdentityDictionary[
                \meanFreq -> meanFreq,
                \medianFreq -> medianFreq,
                \firstFreq -> firstFreq,
                \meanAmp -> meanAmp,
                \medianAmp -> medianAmp,
                \firstAmp -> firstAmp,
                \validFrames -> freqValues.size
            ]
        };

        "✓ Calculated statistics for % partials".format(~numHarmonics).postln;
    };

    // Get reference value based on mode
    ~getRefFreq = { |partialIndex|
        var stats = ~loadedPartialStats[partialIndex];
        case
            { ~referenceMode == \mean } { stats[\meanFreq] }
            { ~referenceMode == \median } { stats[\medianFreq] }
            { ~referenceMode == \first } { stats[\firstFreq] }
    };

    ~getRefAmp = { |partialIndex|
        var stats = ~loadedPartialStats[partialIndex];
        case
            { ~referenceMode == \mean } { stats[\meanAmp] }
            { ~referenceMode == \median } { stats[\medianAmp] }
            { ~referenceMode == \first } { stats[\firstAmp] }
    };

    // ========================================
    // TARGET SPECTRUM INPUT
    // ========================================

    // Set target spectrum from arrays
    // freqs: Array of frequencies, e.g., [110, 220, 330, 440]
    // amps: Array of amplitudes (optional), e.g., [1.0, 0.5, 0.3, 0.2]
    ~setTargetSpectrum = { |freqs, amps|
        if (freqs.isNil or: { freqs.size == 0 }) {
            "❌ Error: freqs must be a non-empty array".postln;
        } {
            ~targetFreqs = freqs.asArray;
            ~targetAmps = if (amps.notNil) { amps.asArray } { nil };

            "✓ Target spectrum set:".postln;
            "   Frequencies: % values".format(~targetFreqs.size).postln;
            ~targetFreqs.do { |f, i|
                var ampStr = if (~targetAmps.notNil and: { i < ~targetAmps.size }) {
                    " (amp: %)".format(~targetAmps[i].round(0.001))
                } { "" };
                "   [%] % Hz%".format(i, f.round(0.1), ampStr).postln;
            };

            // Trigger matching
            ~matchByNearestFrequency.value;
        };
    };

    // Convenience: Create harmonic series
    ~setHarmonicSeriesTarget = { |fundamental, numPartials, ampDecay|
        var freqs, amps;

        numPartials = numPartials ? 8;
        ampDecay = ampDecay ? 0.7;

        freqs = Array.fill(numPartials, { |i| fundamental * (i + 1) });
        amps = Array.fill(numPartials, { |i| ampDecay ** i });

        ~setTargetSpectrum.value(freqs, amps);
    };

    // Convenience: Create from frequency ratios
    ~setRatioTarget = { |baseFreq, ratios, amps|
        var freqs = ratios.collect { |r| baseFreq * r };
        ~setTargetSpectrum.value(freqs, amps);
    };

    // ========================================
    // NEAREST FREQUENCY MATCHING
    // ========================================

    ~matchByNearestFrequency = {
        var numTargets, usedTargets, mapping, matched, unmatched;

        if (~targetFreqs.isNil) {
            "❌ No target spectrum set".postln;
        } {
            // Ensure stats are calculated
            if (~loadedPartialStats.isNil) {
                ~calculatePartialStats.value;
            };

            numTargets = ~targetFreqs.size;
            usedTargets = Set.new;
            mapping = Array.newClear(~numHarmonics);
            matched = 0;
            unmatched = 0;

            // For each loaded partial, find the nearest available target
            ~numHarmonics.do { |h|
                var loadedFreq = ~getRefFreq.value(h);
                var bestTarget = nil;
                var bestDist = inf;
                var bestRatio = inf;

                if (loadedFreq > 0) {
                    ~targetFreqs.do { |targetFreq, ti|
                        if (usedTargets.includes(ti).not) {
                            var dist = (loadedFreq - targetFreq).abs;
                            var ratio = if (loadedFreq > 0) {
                                (dist / loadedFreq).abs
                            } { inf };

                            // Check if within tolerance and closer than current best
                            if (ratio < ~frequencyTolerance and: { dist < bestDist }) {
                                bestDist = dist;
                                bestRatio = ratio;
                                bestTarget = ti;
                            };
                        };
                    };
                };

                if (bestTarget.notNil) {
                    mapping[h] = bestTarget;
                    usedTargets.add(bestTarget);
                };
            };

            ~partialMapping = mapping;

            // Create partial mask
            ~partialMask = mapping.collect { |m| m.notNil };

            // Report results
            "".postln;
            "═══ NEAREST FREQUENCY MATCHING RESULTS ═══".postln;
            ~numHarmonics.do { |h|
                var targetIdx = mapping[h];
                var loadedFreq = ~getRefFreq.value(h);
                if (targetIdx.notNil) {
                    "  ✓ Partial %: % Hz → Target %: % Hz".format(
                        h, loadedFreq.round(0.1),
                        targetIdx, ~targetFreqs[targetIdx].round(0.1)
                    ).postln;
                    matched = matched + 1;
                } {
                    if (loadedFreq > 0) {
                        "  ✗ Partial %: % Hz → NO MATCH (will be muted)".format(
                            h, loadedFreq.round(0.1)
                        ).postln;
                    };
                    unmatched = unmatched + 1;
                };
            };
            "".postln;
            "Summary: % matched, % unmatched/muted".format(matched, unmatched).postln;
            "═══════════════════════════════════════════".postln;
        };
    };

    // ========================================
    // DEVIATION PRESERVATION MAPPING
    // ========================================

    ~applySpectralMapping = {
        if (~targetFreqs.isNil) {
            "❌ No target spectrum set. Use ~setTargetSpectrum.value([freqs], [amps])".postln;
        } {
            if (~partialMapping.isNil) {
                ~matchByNearestFrequency.value;
            };

            // Ensure stats are calculated
            if (~loadedPartialStats.isNil) {
                ~calculatePartialStats.value;
            };

            // Initialize result arrays
            ~mappedFreqArrays = Array.fill(~numHarmonics, { Array.newClear(~displayFrames) });
            ~mappedAmpArrays = Array.fill(~numHarmonics, { Array.newClear(~displayFrames) });

            ~numHarmonics.do { |h|
                var targetIdx = ~partialMapping[h];

                if (targetIdx.notNil) {
                    // This partial has a target match
                    var targetFreq = ~targetFreqs[targetIdx];
                    var targetAmp = if (~targetAmps.notNil and: { targetIdx < ~targetAmps.size }) {
                        ~targetAmps[targetIdx]
                    } { nil };

                    var refFreq = ~getRefFreq.value(h);
                    var refAmp = ~getRefAmp.value(h);

                    ~displayFrames.do { |frame|
                        var origFreq = ~freqHarmonicArrays[h][frame];
                        var origAmp = ~ampHarmonicArrays[h][frame];

                        if (origFreq.isNil or: { origFreq.isNaN }) { origFreq = refFreq };
                        if (origAmp.isNil or: { origAmp.isNaN }) { origAmp = refAmp };

                        // FREQUENCY: Additive deviation preservation
                        // deviation = original - reference
                        // mapped = target + (deviation * scale)
                        if (refFreq > 0) {
                            var freqDeviation = (origFreq - refFreq) * ~deviationScale;
                            ~mappedFreqArrays[h][frame] = (targetFreq + freqDeviation).clip(20, 20000);
                        } {
                            ~mappedFreqArrays[h][frame] = targetFreq;
                        };

                        // AMPLITUDE: Multiplicative deviation preservation
                        // ratio = original / reference
                        // mapped = target * ratio (scaled)
                        if (targetAmp.notNil) {
                            if (refAmp > 0.0001) {
                                var ampRatio = origAmp / refAmp;
                                var scaledRatio = 1 + ((ampRatio - 1) * ~deviationScale);
                                ~mappedAmpArrays[h][frame] = (targetAmp * scaledRatio).max(0);
                            } {
                                ~mappedAmpArrays[h][frame] = targetAmp;
                            };
                        } {
                            // No target amplitude - keep original with scaling
                            ~mappedAmpArrays[h][frame] = origAmp;
                        };
                    };
                } {
                    // No target match - mute or keep original
                    ~displayFrames.do { |frame|
                        if (~muteUnmappedPartials) {
                            ~mappedFreqArrays[h][frame] = 20;  // Subsonic
                            ~mappedAmpArrays[h][frame] = 0;
                        } {
                            ~mappedFreqArrays[h][frame] = ~freqHarmonicArrays[h][frame] ? 20;
                            ~mappedAmpArrays[h][frame] = ~ampHarmonicArrays[h][frame] ? 0;
                        };
                    };
                };
            };

            // Copy to rescaled arrays for playback compatibility
            ~rescaledFreqArrays = ~mappedFreqArrays.deepCopy;

            "✓ Spectral mapping applied with deviation preservation".postln;
            "   Reference mode: %".format(~referenceMode).postln;
            "   Deviation scale: %".format(~deviationScale).postln;

            // Update visualization if available
            if (~updateUnifiedVisualization.notNil) {
                ~updateUnifiedVisualization.value;
            };

            // Apply noise handling based on selected mode
            ~applyNoiseHandling.value;

            // Ensure unified controller transforms apply on top of mapped sources
            ~syncUnifiedSources.value;
        };
    };

    // ========================================
    // NOISE HANDLING STRATEGIES
    // ========================================

    // Main noise handling dispatcher
    ~applyNoiseHandling = {
        case
            { ~noiseHandlingMode == \none } {
                "Noise: unchanged".postln;
            }
            { ~noiseHandlingMode == \freqRatio } {
                ~applyNoiseFreqRatio.value;
            }
            { ~noiseHandlingMode == \spectralEnvelope } {
                ~applyNoiseSpectralEnvelope.value;
            }
            { ~noiseHandlingMode == \hnrPreserve } {
                ~applyNoiseHNRPreserve.value;
            }
            { ~noiseHandlingMode == \formantEmphasis } {
                ~applyNoiseFormantEmphasis.value;
            }
            { ~noiseHandlingMode == \bandwidthScale } {
                ~applyNoiseBandwidthScale.value;
            };
    };

    // ----------------------------------------
    // Strategy 1: FREQUENCY RATIO SCALING
    // Shifts noise bands by the same ratio as harmonics
    // ----------------------------------------
    ~applyNoiseFreqRatio = {
        var originalFundamental, targetFundamental, freqRatio, ampRatio;

        if (~noiseFreqArrays.isNil or: { ~numNoiseBands.isNil or: { ~numNoiseBands == 0 } }) {
            "⚠️  No noise data available".postln;
        } {
            // Calculate frequency shift ratio from harmonics
            originalFundamental = ~freqHarmonicArrays[0].select { |v|
                v.notNil and: { v > 0 and: { v.isNaN.not } }
            }.mean ? 100;

            targetFundamental = if (~targetFreqs.notNil and: { ~targetFreqs.size > 0 }) {
                ~targetFreqs[0]
            } { originalFundamental };

            freqRatio = targetFundamental / originalFundamental;

            // Calculate amplitude ratio if target amps provided
            ampRatio = if (~targetAmps.notNil and: { ~targetAmps.size > 0 }) {
                var origAmpSum, targetAmpSum;
                origAmpSum = ~ampHarmonicArrays.collect { |arr|
                    arr.select(_.notNil).mean ? 0
                }.sum.max(0.0001);
                targetAmpSum = ~targetAmps.sum;
                (targetAmpSum / origAmpSum).sqrt
            } { 1.0 };

            // Apply to noise bands
            ~mappedNoiseFreqArrays = ~noiseFreqArrays.collect { |bandArray|
                bandArray.collect { |freq|
                    if (freq.notNil and: { freq > 0 and: { freq.isNaN.not } }) {
                        (freq * freqRatio).clip(20, 20000)
                    } { freq }
                }
            };

            ~mappedNoiseMagArrays = ~noiseMagArrays.collect { |bandArray|
                bandArray.collect { |mag|
                    if (mag.notNil and: { mag.isNaN.not }) {
                        (mag * ampRatio).max(0)
                    } { mag }
                }
            };

            // Copy to playback arrays
            ~rescaledNoiseFreqArrays = ~mappedNoiseFreqArrays.deepCopy;
            ~scaledNoiseMagArrays = ~mappedNoiseMagArrays.deepCopy;

            "✓ Noise: Frequency ratio scaling (ratio: %, amp: %)".format(
                freqRatio.round(0.001), ampRatio.round(0.001)
            ).postln;

            ~syncUnifiedSources.value;
        };
    };

    // ----------------------------------------
    // Strategy 2: SPECTRAL ENVELOPE TRANSFER
    // Applies the harmonic amplitude envelope to noise
    // ----------------------------------------
    ~applyNoiseSpectralEnvelope = {
        var envPoints, getEnvelopeAt;

        if (~noiseFreqArrays.isNil or: { ~numNoiseBands.isNil or: { ~numNoiseBands == 0 } }) {
            "⚠️  No noise data available".postln;
        } {
            if (~targetFreqs.isNil or: { ~targetFreqs.size == 0 }) {
                "⚠️  No target spectrum for envelope transfer".postln;
            } {
                // Build envelope from target harmonics
                envPoints = ~targetFreqs.collect { |freq, i|
                    var amp;
                    amp = if (~targetAmps.notNil and: { i < ~targetAmps.size }) {
                        ~targetAmps[i]
                    } { 1.0 / (i + 1) };
                    [freq, amp]
                }.sort { |a, b| a[0] < b[0] };

                // Interpolation function
                getEnvelopeAt = { |freq|
                    var below, above, t, result;
                    below = envPoints.select { |p| p[0] <= freq }.last;
                    above = envPoints.detect { |p| p[0] > freq };

                    if (below.isNil) { below = envPoints[0] };
                    if (above.isNil) { above = envPoints.last };

                    if (below[0] == above[0]) {
                        result = below[1];
                    } {
                        t = (freq - below[0]) / (above[0] - below[0]);
                        result = below[1].blend(above[1], t);
                    };
                    result.clip(0, 2)
                };

                // Keep frequencies unchanged
                ~mappedNoiseFreqArrays = ~noiseFreqArrays.deepCopy;

                // Apply envelope to magnitudes
                ~mappedNoiseMagArrays = ~numNoiseBands.collect { |b|
                    ~displayFrames.collect { |frame|
                        var freq, origMag, envFactor;
                        freq = ~noiseFreqArrays[b][frame];
                        origMag = ~noiseMagArrays[b][frame] ? 0;

                        if (freq.notNil and: { freq > 0 and: { freq.isNaN.not } }) {
                            envFactor = getEnvelopeAt.value(freq);
                            (origMag * envFactor).max(0)
                        } { origMag }
                    }
                };

                ~rescaledNoiseFreqArrays = ~mappedNoiseFreqArrays.deepCopy;
                ~scaledNoiseMagArrays = ~mappedNoiseMagArrays.deepCopy;

                "✓ Noise: Spectral envelope transfer applied".postln;
                ~syncUnifiedSources.value;
            };
        };
    };

    // ----------------------------------------
    // Strategy 3: HNR (Harmonic-to-Noise Ratio) PRESERVATION
    // Maintains the original balance between harmonic and noise energy
    // ----------------------------------------
    ~applyNoiseHNRPreserve = {
        var originalHarmonicEnergy, targetHarmonicEnergy, energyRatio;

        if (~noiseFreqArrays.isNil or: { ~numNoiseBands.isNil or: { ~numNoiseBands == 0 } }) {
            "⚠️  No noise data available".postln;
        } {
            // Calculate original harmonic energy
            originalHarmonicEnergy = ~ampHarmonicArrays.collect { |arr|
                arr.select { |v| v.notNil and: { v.isNaN.not } }.collect { |a| a.squared }.sum
            }.sum.max(0.0001);

            // Calculate target harmonic energy
            targetHarmonicEnergy = if (~targetAmps.notNil and: { ~targetAmps.size > 0 }) {
                ~targetAmps.collect(_.squared).sum * ~displayFrames
            } {
                // Estimate from number of targets with 1/n rolloff
                ~targetFreqs.size.collect { |i| (1.0 / (i + 1)).squared }.sum * ~displayFrames
            };

            energyRatio = (targetHarmonicEnergy / originalHarmonicEnergy).sqrt;

            // Keep frequencies unchanged
            ~mappedNoiseFreqArrays = ~noiseFreqArrays.deepCopy;

            // Scale magnitudes by energy ratio
            ~mappedNoiseMagArrays = ~noiseMagArrays.collect { |bandArray|
                bandArray.collect { |mag|
                    if (mag.notNil and: { mag.isNaN.not }) {
                        (mag * energyRatio).max(0)
                    } { mag }
                }
            };

            ~rescaledNoiseFreqArrays = ~mappedNoiseFreqArrays.deepCopy;
            ~scaledNoiseMagArrays = ~mappedNoiseMagArrays.deepCopy;

            "✓ Noise: HNR preservation (energy ratio: %)".format(energyRatio.round(0.001)).postln;
            ~syncUnifiedSources.value;
        };
    };

    // ----------------------------------------
    // Strategy 4: FORMANT EMPHASIS
    // Boosts noise at frequencies near harmonic peaks (formants)
    // ----------------------------------------
    ~applyNoiseFormantEmphasis = {
        var formantFreqs, getFormantWeight;

        if (~noiseFreqArrays.isNil or: { ~numNoiseBands.isNil or: { ~numNoiseBands == 0 } }) {
            "⚠️  No noise data available".postln;
        } {
            if (~targetFreqs.isNil or: { ~targetFreqs.size == 0 }) {
                "⚠️  No target spectrum for formant emphasis".postln;
            } {
                // Find peaks in target spectrum (simple peak detection)
                formantFreqs = [];
                ~targetFreqs.do { |freq, i|
                    var amp, prevAmp, nextAmp, isPeak;
                    amp = if (~targetAmps.notNil and: { i < ~targetAmps.size }) {
                        ~targetAmps[i]
                    } { 1.0 / (i + 1) };

                    prevAmp = if (i > 0) {
                        if (~targetAmps.notNil and: { (i-1) < ~targetAmps.size }) {
                            ~targetAmps[i-1]
                        } { 1.0 / i }
                    } { 0 };

                    nextAmp = if (i < (~targetFreqs.size - 1)) {
                        if (~targetAmps.notNil and: { (i+1) < ~targetAmps.size }) {
                            ~targetAmps[i+1]
                        } { 1.0 / (i + 2) }
                    } { 0 };

                    // Peak: higher than both neighbors (or first/last with high amp)
                    isPeak = (amp > prevAmp) and: { amp > nextAmp } or: {
                        (i == 0) and: { amp > 0.5 }
                    };

                    if (isPeak) {
                        formantFreqs = formantFreqs.add([freq, amp]);
                    };
                };

                // If no peaks found, use all harmonics
                if (formantFreqs.size == 0) {
                    formantFreqs = ~targetFreqs.collect { |f, i|
                        var a = if (~targetAmps.notNil and: { i < ~targetAmps.size }) {
                            ~targetAmps[i]
                        } { 1.0 / (i + 1) };
                        [f, a]
                    };
                };

                // Weight function based on proximity to formants
                getFormantWeight = { |freq|
                    var weight;
                    weight = 0.3;  // Base weight (don't completely mute)
                    formantFreqs.do { |fp|
                        var formantFreq, formantAmp, dist, contribution;
                        formantFreq = fp[0];
                        formantAmp = fp[1];
                        dist = (freq - formantFreq).abs;
                        if (dist < ~formantWidth) {
                            contribution = formantAmp * ~formantBoost * (1 - (dist / ~formantWidth));
                            weight = weight + contribution;
                        };
                    };
                    weight.clip(0.1, 3)
                };

                // Keep frequencies unchanged
                ~mappedNoiseFreqArrays = ~noiseFreqArrays.deepCopy;

                // Apply formant weights to magnitudes
                ~mappedNoiseMagArrays = ~numNoiseBands.collect { |b|
                    ~displayFrames.collect { |frame|
                        var freq, origMag, weight;
                        freq = ~noiseFreqArrays[b][frame];
                        origMag = ~noiseMagArrays[b][frame] ? 0;

                        if (freq.notNil and: { freq > 0 and: { freq.isNaN.not } }) {
                            weight = getFormantWeight.value(freq);
                            (origMag * weight).max(0)
                        } { origMag }
                    }
                };

                ~rescaledNoiseFreqArrays = ~mappedNoiseFreqArrays.deepCopy;
                ~scaledNoiseMagArrays = ~mappedNoiseMagArrays.deepCopy;

                "✓ Noise: Formant emphasis (% formants, width: % Hz, boost: %)".format(
                    formantFreqs.size, ~formantWidth, ~formantBoost
                ).postln;
                ~syncUnifiedSources.value;
            };
        };
    };

    // ----------------------------------------
    // Strategy 5: BANDWIDTH SCALING
    // Scales noise based on spectral spread of harmonics
    // ----------------------------------------
    ~applyNoiseBandwidthScale = {
        var targetBandwidth, originalBandwidth, bandwidthRatio;
        var targetCenter, originalCenter, centerShift;

        if (~noiseFreqArrays.isNil or: { ~numNoiseBands.isNil or: { ~numNoiseBands == 0 } }) {
            "⚠️  No noise data available".postln;
        } {
            if (~targetFreqs.isNil or: { ~targetFreqs.size == 0 }) {
                "⚠️  No target spectrum for bandwidth scaling".postln;
            } {
                // Calculate spectral spread
                targetBandwidth = ~targetFreqs.maxItem - ~targetFreqs.minItem;
                originalBandwidth = (~originalHarmonicTop ? 4000) - (~originalHarmonicBottom ? 100);
                bandwidthRatio = if (originalBandwidth > 0) {
                    targetBandwidth / originalBandwidth
                } { 1 };

                // Calculate center frequencies
                targetCenter = ~targetFreqs.mean;
                originalCenter = ((~originalHarmonicTop ? 4000) + (~originalHarmonicBottom ? 100)) / 2;
                centerShift = targetCenter / originalCenter.max(1);

                // Apply to noise: shift center AND stretch/compress
                ~mappedNoiseFreqArrays = ~noiseFreqArrays.collect { |bandArray|
                    bandArray.collect { |freq|
                        if (freq.notNil and: { freq > 0 and: { freq.isNaN.not } }) {
                            var centered, stretched, shifted;
                            centered = freq - originalCenter;
                            stretched = centered * bandwidthRatio;
                            shifted = (originalCenter * centerShift) + stretched;
                            shifted.clip(20, 20000)
                        } { freq }
                    }
                };

                // Keep magnitudes unchanged
                ~mappedNoiseMagArrays = ~noiseMagArrays.deepCopy;

                ~rescaledNoiseFreqArrays = ~mappedNoiseFreqArrays.deepCopy;
                ~scaledNoiseMagArrays = ~mappedNoiseMagArrays.deepCopy;

                "✓ Noise: Bandwidth scaling (ratio: %, center shift: %)".format(
                    bandwidthRatio.round(0.01), centerShift.round(0.01)
                ).postln;
                ~syncUnifiedSources.value;
            };
        };
    };

    // ----------------------------------------
    // Clear noise mapping
    // ----------------------------------------
    ~clearNoiseMapping = {
        ~mappedNoiseFreqArrays = nil;
        ~mappedNoiseMagArrays = nil;

        if (~noiseFreqArrays.notNil) {
            ~rescaledNoiseFreqArrays = ~noiseFreqArrays.deepCopy;
        };
        if (~noiseMagArrays.notNil) {
            ~scaledNoiseMagArrays = ~noiseMagArrays.deepCopy;
        };

        "✓ Noise mapping cleared".postln;
        ~syncUnifiedSources.value;
    };

    // ========================================
    // CLEAR / RESET
    // ========================================

    ~clearSpectralMapping = {
        ~targetFreqs = nil;
        ~targetAmps = nil;
        ~partialMapping = nil;
        ~mappedFreqArrays = nil;
        ~mappedAmpArrays = nil;
        ~partialMask = Array.fill(~numHarmonics, { true });

        // Restore original harmonic data
        ~rescaledFreqArrays = ~freqHarmonicArrays.deepCopy;

        // Clear noise mapping
        ~clearNoiseMapping.value;

        "✓ Spectral mapping cleared, original data restored".postln;

        if (~updateUnifiedVisualization.notNil) {
            ~updateUnifiedVisualization.value;
        };

        ~syncUnifiedSources.value;
    };

    // ========================================
    // MODIFIED UPDATE FUNCTION FOR SONIFICATION
    // ========================================

    // Override the harmonic synth update to use mapped data
    ~updateHarmonicSynthsWithMapping = { |frameIndex|
        if (~harmonicSynths.notNil and: { frameIndex < ~displayFrames }) {
            ~harmonicSynths.do { |synth, h|
                var freq, amp;
                var isActive = ~partialMask.isNil or: { ~partialMask[h] == true };

                if (isActive) {
                    // Always use rescaled arrays so unified pitch/stretch remains active on top of mapping
                    freq = ~rescaledFreqArrays[h][frameIndex];

                    amp = if (~mappedAmpArrays.notNil) {
                        ~mappedAmpArrays[h][frameIndex]
                    } {
                        ~ampHarmonicArrays[h][frameIndex]
                    };

                    if (freq.isNil or: { freq.isNaN }) { freq = 20 };
                    if (amp.isNil or: { amp.isNaN }) { amp = 0 };

                    amp = amp * ~harmonicVolume * (~conductorGate ? 1.0);
                    synth.set(\freq, freq.clip(20, 20000), \amp, amp.max(0));
                } {
                    // Muted partial
                    synth.set(\freq, 20, \amp, 0);
                };
            };
        };
    };

    // Replace the original update function
    ~originalUpdateHarmonicSynths = ~updateHarmonicSynths;
    ~updateHarmonicSynths = ~updateHarmonicSynthsWithMapping;

    // Initialize stats
    ~calculatePartialStats.value;

    "✅ Spectral mapping functions loaded.".postln;

    // ========================================
    // GUI: TARGET SPECTRUM INPUT (List-based)
    // ========================================

    {
        var win, margin, rowH, spacing, width, height, y;
        var freqListField, ampListField;
        var statusText, matchResultsView;
        var deviationSlider, deviationValue;
        var toleranceSlider, toleranceValue;
        var refModeMenu, muteCheck;
        var fundamentalField, numPartialsField, decayField;
        var parseList, updateMatchResults;
        var noiseMenu, noiseStatusText;
        var formantWidthSlider, formantWidthValue;
        var formantBoostSlider, formantBoostValue;
        var noiseSettingsView;

        // Close existing window if any
        if (~spectralMappingWindow.notNil) {
            ~spectralMappingWindow.close;
        };

        margin = 15;
        rowH = 28;
        spacing = 8;
        width = 700;
        height = 820;  // Increased for noise section

        win = Window("Spectral Mapping - Target Input",
            Rect(100, 100, width, height)).front;
        win.alwaysOnTop_(true);

        y = margin;

        // Title
        StaticText(win, Rect(margin, y, width - (margin * 2), 30))
            .string_("SPECTRAL MAPPING - Define Target Spectrum")
            .font_(Font.default.size_(14).bold_(true))
            .align_(\center);
        y = y + 40;

        // ========== TARGET SPECTRUM INPUT ==========
        StaticText(win, Rect(margin, y, width - (margin * 2), 25))
            .string_("═══ TARGET SPECTRUM ═══")
            .font_(Font.default.size_(11).bold_(true))
            .align_(\center);
        y = y + 30;

        // Frequency list input
        StaticText(win, Rect(margin, y, 130, 20))
            .string_("Frequencies (Hz):")
            .font_(Font.default.size_(10).bold_(true));

        StaticText(win, Rect(margin + 135, y, 400, 20))
            .string_("Enter comma-separated values, e.g.: 110, 220, 330, 440, 550")
            .font_(Font.default.size_(9))
            .stringColor_(Color.gray(0.5));
        y = y + 22;

        freqListField = TextView(win, Rect(margin, y, width - (margin * 2), 50))
            .string_("")
            .font_(Font.default.size_(11))
            .enterInterpretsSelection_(false);
        y = y + 58;

        // Amplitude list input
        StaticText(win, Rect(margin, y, 130, 20))
            .string_("Amplitudes:")
            .font_(Font.default.size_(10).bold_(true));

        StaticText(win, Rect(margin + 135, y, 450, 20))
            .string_("Optional. Enter comma-separated values, e.g.: 1.0, 0.5, 0.3, 0.2 (leave empty to preserve original)")
            .font_(Font.default.size_(9))
            .stringColor_(Color.gray(0.5));
        y = y + 22;

        ampListField = TextView(win, Rect(margin, y, width - (margin * 2), 50))
            .string_("")
            .font_(Font.default.size_(11))
            .enterInterpretsSelection_(false);
        y = y + 60;

        // Helper function to parse comma-separated list
        parseList = { |str|
            var result;
            if (str.isNil or: { str.size == 0 }) {
                result = [];
            } {
                // Split by comma, space, or both
                result = str.split($,).collect { |s|
                    s.stripWhiteSpace.asFloat
                }.select { |v| v > 0 };
            };
            result
        };

        // ========== PRESETS SECTION ==========
        StaticText(win, Rect(margin, y, width - (margin * 2), 25))
            .string_("═══ PRESETS ═══")
            .font_(Font.default.size_(11).bold_(true))
            .align_(\center);
        y = y + 30;

        // Harmonic series generator
        StaticText(win, Rect(margin, y, 80, 22))
            .string_("Harmonic:")
            .font_(Font.default.size_(10));

        fundamentalField = TextField(win, Rect(margin + 85, y, 55, 22))
            .string_("110")
            .font_(Font.default.size_(10))
            .align_(\center);

        StaticText(win, Rect(margin + 145, y, 20, 22))
            .string_("Hz")
            .font_(Font.default.size_(9));

        numPartialsField = TextField(win, Rect(margin + 170, y, 35, 22))
            .string_("8")
            .font_(Font.default.size_(10))
            .align_(\center);

        StaticText(win, Rect(margin + 210, y, 45, 22))
            .string_("partials")
            .font_(Font.default.size_(9));

        StaticText(win, Rect(margin + 260, y, 40, 22))
            .string_("decay:")
            .font_(Font.default.size_(9));

        decayField = TextField(win, Rect(margin + 300, y, 40, 22))
            .string_("0.7")
            .font_(Font.default.size_(10))
            .align_(\center);

        Button(win, Rect(margin + 350, y, 70, 22))
            .states_([["Generate", Color.black, Color.cyan(0.7)]])
            .action_({
                var fund, num, decay, freqs, amps;
                fund = fundamentalField.string.asFloat;
                num = numPartialsField.string.asInteger.clip(1, 64);
                decay = decayField.string.asFloat.clip(0.1, 1.0);

                freqs = num.collect { |i| (fund * (i + 1)).round(0.1) };
                amps = num.collect { |i| (decay ** i).round(0.001) };

                freqListField.string_(freqs.join(", "));
                ampListField.string_(amps.join(", "));
            });

        // Quick fundamental buttons
        StaticText(win, Rect(margin + 430, y, 40, 22))
            .string_("Quick:")
            .font_(Font.default.size_(9));

        [110, 220, 440].do { |fund, i|
            Button(win, Rect(margin + 475 + (i * 55), y, 50, 22))
                .states_([[fund.asString, Color.black, Color.gray(0.75)]])
                .action_({
                    var num, decay, freqs, amps;
                    num = 8;
                    decay = 0.7;
                    freqs = num.collect { |j| (fund * (j + 1)).round(0.1) };
                    amps = num.collect { |j| (decay ** j).round(0.001) };
                    freqListField.string_(freqs.join(", "));
                    ampListField.string_(amps.join(", "));
                });
        };
        y = y + 35;

        // ========== SETTINGS SECTION ==========
        StaticText(win, Rect(margin, y, width - (margin * 2), 25))
            .string_("═══ MAPPING SETTINGS ═══")
            .font_(Font.default.size_(11).bold_(true))
            .align_(\center);
        y = y + 30;

        // Deviation scale slider
        StaticText(win, Rect(margin, y, 120, 20))
            .string_("Deviation Scale:")
            .font_(Font.default.size_(10));

        deviationValue = StaticText(win, Rect(margin + 330, y, 40, 20))
            .string_(~deviationScale.round(0.01).asString)
            .font_(Font.default.size_(10));

        deviationSlider = Slider(win, Rect(margin + 125, y, 200, 20))
            .value_(~deviationScale.linlin(0, 2, 0, 1))
            .action_({ |sl|
                ~deviationScale = sl.value.linlin(0, 1, 0, 2);
                deviationValue.string_(~deviationScale.round(0.01).asString);
            });

        StaticText(win, Rect(margin + 380, y, 200, 20))
            .string_("(0=static, 1=original, 2=exaggerated)")
            .font_(Font.default.size_(9))
            .stringColor_(Color.gray(0.5));
        y = y + 28;

        // Frequency tolerance slider
        StaticText(win, Rect(margin, y, 120, 20))
            .string_("Match Tolerance:")
            .font_(Font.default.size_(10));

        toleranceValue = StaticText(win, Rect(margin + 330, y, 40, 20))
            .string_((~frequencyTolerance * 100).round(1).asString ++ "%")
            .font_(Font.default.size_(10));

        toleranceSlider = Slider(win, Rect(margin + 125, y, 200, 20))
            .value_(~frequencyTolerance.linlin(0.1, 1.0, 0, 1))
            .action_({ |sl|
                ~frequencyTolerance = sl.value.linlin(0, 1, 0.1, 1.0);
                toleranceValue.string_((~frequencyTolerance * 100).round(1).asString ++ "%");
            });

        StaticText(win, Rect(margin + 380, y, 200, 20))
            .string_("(how close freq must be to match)")
            .font_(Font.default.size_(9))
            .stringColor_(Color.gray(0.5));
        y = y + 28;

        // Reference mode and mute checkbox on same row
        StaticText(win, Rect(margin, y, 100, 22))
            .string_("Reference Mode:")
            .font_(Font.default.size_(10));

        refModeMenu = PopUpMenu(win, Rect(margin + 105, y, 100, 22))
            .items_(["Mean", "Median", "First Frame"])
            .value_(0)
            .action_({ |menu|
                ~referenceMode = [\mean, \median, \first][menu.value];
            });

        muteCheck = CheckBox(win, Rect(margin + 220, y, 180, 22))
            .string_("Mute unmapped partials")
            .value_(~muteUnmappedPartials)
            .action_({ |cb|
                ~muteUnmappedPartials = cb.value;
            });
        y = y + 35;

        // ========== NOISE HANDLING SECTION ==========
        StaticText(win, Rect(margin, y, width - (margin * 2), 25))
            .string_("═══ NOISE HANDLING ═══")
            .font_(Font.default.size_(11).bold_(true))
            .align_(\center);
        y = y + 30;

        // Noise mode selector
        StaticText(win, Rect(margin, y, 100, 22))
            .string_("Noise Mode:")
            .font_(Font.default.size_(10).bold_(true));

        noiseMenu = PopUpMenu(win, Rect(margin + 105, y, 180, 22))
            .items_([
                "None (unchanged)",
                "Freq Ratio Scaling",
                "Spectral Envelope",
                "HNR Preservation",
                "Formant Emphasis",
                "Bandwidth Scaling"
            ])
            .value_(0)
            .action_({ |menu|
                var modes, selectedMode;
                modes = [\none, \freqRatio, \spectralEnvelope, \hnrPreserve, \formantEmphasis, \bandwidthScale];
                selectedMode = modes[menu.value];
                ~noiseHandlingMode = selectedMode;

                // Show/hide formant settings
                if (selectedMode == \formantEmphasis) {
                    noiseSettingsView.visible_(true);
                } {
                    noiseSettingsView.visible_(false);
                };

                noiseStatusText.string_("Mode: " ++ menu.items[menu.value]);
            });

        // Noise status
        noiseStatusText = StaticText(win, Rect(margin + 300, y, 300, 22))
            .string_("Mode: None (unchanged)")
            .font_(Font.default.size_(9))
            .stringColor_(Color.gray(0.5));
        y = y + 28;

        // Description text
        StaticText(win, Rect(margin, y, width - (margin * 2), 40))
            .string_(
                "• Freq Ratio: Shift noise by same ratio as harmonics\n" ++
                "• Spectral Envelope: Apply harmonic amplitude curve to noise\n" ++
                "• HNR: Maintain harmonic-to-noise energy ratio"
            )
            .font_(Font.default.size_(8))
            .stringColor_(Color.gray(0.5));
        y = y + 42;

        StaticText(win, Rect(margin, y, width - (margin * 2), 28))
            .string_(
                "• Formant Emphasis: Boost noise near harmonic peaks\n" ++
                "• Bandwidth: Scale noise based on spectral spread"
            )
            .font_(Font.default.size_(8))
            .stringColor_(Color.gray(0.5));
        y = y + 32;

        // Formant settings (shown only when Formant Emphasis is selected)
        noiseSettingsView = CompositeView(win, Rect(margin, y, width - (margin * 2), 60))
            .background_(Color.gray(0.9))
            .visible_(false);

        StaticText(noiseSettingsView, Rect(10, 5, 200, 20))
            .string_("Formant Settings:")
            .font_(Font.default.size_(9).bold_(true));

        // Formant width
        StaticText(noiseSettingsView, Rect(10, 28, 90, 18))
            .string_("Width (Hz):")
            .font_(Font.default.size_(9));

        formantWidthValue = StaticText(noiseSettingsView, Rect(270, 28, 40, 18))
            .string_(~formantWidth.asString)
            .font_(Font.default.size_(9));

        formantWidthSlider = Slider(noiseSettingsView, Rect(100, 28, 165, 18))
            .value_(~formantWidth.linlin(50, 500, 0, 1))
            .action_({ |sl|
                ~formantWidth = sl.value.linlin(0, 1, 50, 500).round(10);
                formantWidthValue.string_(~formantWidth.asString);
            });

        // Formant boost
        StaticText(noiseSettingsView, Rect(330, 28, 50, 18))
            .string_("Boost:")
            .font_(Font.default.size_(9));

        formantBoostValue = StaticText(noiseSettingsView, Rect(570, 28, 40, 18))
            .string_(~formantBoost.round(0.1).asString)
            .font_(Font.default.size_(9));

        formantBoostSlider = Slider(noiseSettingsView, Rect(380, 28, 185, 18))
            .value_(~formantBoost.linlin(0.5, 4, 0, 1))
            .action_({ |sl|
                ~formantBoost = sl.value.linlin(0, 1, 0.5, 4);
                formantBoostValue.string_(~formantBoost.round(0.1).asString);
            });

        y = y + 68;

        // ========== ACTION BUTTONS ==========
        StaticText(win, Rect(margin, y, width - (margin * 2), 25))
            .string_("═══ ACTIONS ═══")
            .font_(Font.default.size_(11).bold_(true))
            .align_(\center);
        y = y + 30;

        // Apply button
        Button(win, Rect(margin, y, 160, 40))
            .states_([["▶ APPLY MAPPING", Color.white, Color.green(0.6)]])
            .font_(Font.default.size_(12).bold_(true))
            .action_({
                var freqs, amps, ampsArray;
                freqs = parseList.value(freqListField.string);
                amps = parseList.value(ampListField.string);

                if (freqs.size > 0) {
                    ampsArray = if (amps.size > 0) { amps } { nil };
                    ~setTargetSpectrum.value(freqs, ampsArray);
                    ~applySpectralMapping.value;
                    statusText.string_("✓ Mapping applied: % frequencies".format(freqs.size));
                    statusText.stringColor_(Color.green(0.6));
                    updateMatchResults.value;
                } {
                    statusText.string_("❌ No valid frequencies entered");
                    statusText.stringColor_(Color.red(0.7));
                };
            });

        // Preview match button
        Button(win, Rect(margin + 170, y, 160, 40))
            .states_([["Preview Match", Color.black, Color.yellow(0.7)]])
            .font_(Font.default.size_(11))
            .action_({
                var freqs;
                freqs = parseList.value(freqListField.string);

                if (freqs.size > 0) {
                    ~targetFreqs = freqs;
                    ~matchByNearestFrequency.value;
                    statusText.string_("Preview: % targets defined".format(freqs.size));
                    statusText.stringColor_(Color.yellow(0.8));
                    updateMatchResults.value;
                } {
                    statusText.string_("❌ No valid frequencies entered");
                    statusText.stringColor_(Color.red(0.7));
                };
            });

        // Clear button
        Button(win, Rect(margin + 340, y, 100, 40))
            .states_([["Clear", Color.black, Color.gray(0.75)]])
            .action_({
                freqListField.string_("");
                ampListField.string_("");
                matchResultsView.string_("");
                statusText.string_("Cleared");
                statusText.stringColor_(Color.gray(0.5));
            });

        // Reset button
        Button(win, Rect(margin + 450, y, 100, 40))
            .states_([["Reset Original", Color.white, Color.blue(0.6)]])
            .action_({
                ~clearSpectralMapping.value;
                matchResultsView.string_("Original spectrum restored");
                statusText.string_("✓ Reset to original");
                statusText.stringColor_(Color.blue(0.6));
            });
        y = y + 50;

        // Status text
        statusText = StaticText(win, Rect(margin, y, width - (margin * 2), 20))
            .string_("Ready")
            .font_(Font.default.size_(10))
            .stringColor_(Color.gray(0.5))
            .align_(\center);
        y = y + 25;

        // Match results display
        StaticText(win, Rect(margin, y, 150, 20))
            .string_("Match Results:")
            .font_(Font.default.size_(10).bold_(true));
        y = y + 22;

        matchResultsView = TextView(win, Rect(margin, y, width - (margin * 2), 80))
            .string_("")
            .font_(Font("Monaco", 9))
            .editable_(false);

        // Function to update match results display
        updateMatchResults = {
            var resultStr, matched, unmatched;
            matched = 0;
            unmatched = 0;

            if (~partialMapping.notNil and: { ~targetFreqs.notNil }) {
                resultStr = "";
                ~targetFreqs.do { |targetFreq, ti|
                    var foundMatch;
                    foundMatch = false;
                    ~numHarmonics.do { |h|
                        if (~partialMapping[h] == ti) {
                            var loadedFreq;
                            loadedFreq = ~getRefFreq.value(h);
                            resultStr = resultStr ++ "Target[%]: % Hz → Loaded[%]: % Hz ✓\n".format(
                                ti, targetFreq.round(0.1), h, loadedFreq.round(0.1)
                            );
                            foundMatch = true;
                            matched = matched + 1;
                        };
                    };
                    if (foundMatch.not) {
                        resultStr = resultStr ++ "Target[%]: % Hz → NO MATCH ✗\n".format(
                            ti, targetFreq.round(0.1)
                        );
                        unmatched = unmatched + 1;
                    };
                };
                resultStr = resultStr ++ "\nSummary: % matched, % unmatched".format(matched, unmatched);
                matchResultsView.string_(resultStr);
            };
        };

        win.onClose_({
            ~spectralMappingWindow = nil;
        });

        ~spectralMappingWindow = win;

        "✅ Spectral Mapping UI created.".postln;

    }.defer;

    // ========================================
    // USAGE INSTRUCTIONS
    // ========================================

    "".postln;
    "═══════════════════════════════════════════════════".postln;
    "✅ SPECTRAL MAPPING MODULE LOADED".postln;
    "═══════════════════════════════════════════════════".postln;
    "".postln;
    "GUI USAGE:".postln;
    "  1. Enter frequencies as comma-separated list: 110, 220, 330, 440".postln;
    "  2. Optionally enter amplitudes: 1.0, 0.5, 0.3, 0.2".postln;
    "  3. Or use presets to generate harmonic series".postln;
    "  4. Select a noise handling mode from the dropdown".postln;
    "  5. Click 'Preview Match' to see matching results".postln;
    "  6. Click 'APPLY MAPPING' to apply the transformation".postln;
    "".postln;
    "NOISE HANDLING MODES:".postln;
    "  • None: Leave noise unchanged".postln;
    "  • Freq Ratio: Shift noise by same ratio as harmonics".postln;
    "  • Spectral Envelope: Apply harmonic amplitude curve to noise".postln;
    "  • HNR Preservation: Maintain harmonic-to-noise energy ratio".postln;
    "  • Formant Emphasis: Boost noise near harmonic peaks".postln;
    "  • Bandwidth Scaling: Scale noise based on spectral spread".postln;
    "".postln;
    "CODE INTERFACE:".postln;
    "  ~setTargetSpectrum.value([110, 220, 330], [1.0, 0.5, 0.3]);".postln;
    "  ~noiseHandlingMode = \\freqRatio;  // Set noise mode".postln;
    "  ~applySpectralMapping.value;".postln;
    "  ~clearSpectralMapping.value;".postln;
    "".postln;
    "SETTINGS:".postln;
    "  ~deviationScale = 1.0;      // 0=static, 1=original, 2=exaggerated".postln;
    "  ~frequencyTolerance = 0.5;  // Match tolerance (within 50%)".postln;
    "  ~noiseHandlingMode = \\none; // \\freqRatio, \\spectralEnvelope, etc.".postln;
    "  ~formantWidth = 200;        // Hz - for formant emphasis".postln;
    "  ~formantBoost = 2.0;        // Boost factor for formants".postln;
    "═══════════════════════════════════════════════════".postln;
};
)

// ===== EXAMPLES =====
// Run these after loading the module

// Example 1: Simple harmonic series with frequency ratio noise scaling
// ~setHarmonicSeriesTarget.value(220, 8, 0.7);
// ~noiseHandlingMode = \freqRatio;
// ~applySpectralMapping.value;

// Example 2: Custom spectrum with spectral envelope transfer to noise
// ~setTargetSpectrum.value([100, 250, 400, 550], [1.0, 0.6, 0.4, 0.2]);
// ~noiseHandlingMode = \spectralEnvelope;
// ~applySpectralMapping.value;

// Example 3: Formant emphasis for vocal-like sounds
// ~setHarmonicSeriesTarget.value(150, 10, 0.8);
// ~noiseHandlingMode = \formantEmphasis;
// ~formantWidth = 300;
// ~formantBoost = 2.5;
// ~applySpectralMapping.value;

// Example 4: HNR preservation (maintains harmonic/noise balance)
// ~setTargetSpectrum.value([220, 440, 660], [1.0, 0.5, 0.25]);
// ~noiseHandlingMode = \hnrPreserve;
// ~applySpectralMapping.value;

// Example 5: Bandwidth scaling (for spectral compression/expansion)
// ~setTargetSpectrum.value([100, 150, 200, 250], [1, 0.8, 0.6, 0.4]);
// ~noiseHandlingMode = \bandwidthScale;
// ~applySpectralMapping.value;

// Example 6: Clear and restore original
// ~clearSpectralMapping.value;
