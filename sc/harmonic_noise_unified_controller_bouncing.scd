// ===== HARMONIC + NOISE UNIFIED CONTROLLER =====
// Single-block unified system with master pitch/stretch controls
// Configurable TET (tone equal temperament) for microtonal support
// All harmonics and noise bands move in parallel
(
// ========================================
// CONFIGURATION
// ========================================

// TET Configuration - User can change this value
// 12 = standard Western, 24 = quarter-tones, 31 = 31-TET, 53 = Turkish/Arabic, etc.
~tetSize = ~tetSize ? 12;

// ========================================
// CONDUCTOR / OSC CONTROL STATE
// ========================================
~useConductorClock = true;  // when true, external /unified/segment drives frame updates
~cycleLength = 1.0;
~conductorGate = 1.0;       // 1 during sound segments, 0 during rests (applied to amplitudes)
~playStartFrame = 0;        // starting point to read
~playFrameCount = 200;      // number of frames to be read within the cycle duration
~conductorUpdateHz = 30;    // GUI + synth update rate while following conductor
~cycleStartTime = 0.0;
~conductorTask = nil;
~conductorRunning = false;

// Source arrays for pitch/stretch transform (may be replaced by spectral_mapping.scd)
~harmonicSourceFreqArrays = nil;
~noiseSourceFreqArrays = nil;

// Rescaled output arrays used by playback/visualization
~rescaledFreqArrays = nil;
~rescaledNoiseFreqArrays = nil;

// Smoothing applied to per-frame control updates (lag in seconds)
~controlLagTime = 0.08;

// Debug toggles for stretch / bounce partial-frequency pipeline
~debugStretch = false;           // log stretch transform details
~debugBounce = false;            // log bounce scaler applied to synth buses
~debugStretchFrame = 0;          // frame index to inspect
~debugStretchMaxPartials = 10;    // how many harmonics/noise bands to print
~debugBounceInterval = 0.5;       // seconds between bounce debug posts (avoid spam)
~debugStretchLastPost = 0.0;
~debugBounceLastPost = 0.0;

// Anchor mode for stretch/squeeze/bounce
// \centerPartial : anchor = middle harmonic of each frame (odd -> exact mid, even -> geom-mean of two mids)
// \fixedF0       : anchor = partial 0 of each frame (f0 stays put, overtones spread in ratio space)
// \manualHz      : anchor = ~stretchAnchorFreq slider (legacy behaviour)
~stretchAnchorMode = ~stretchAnchorMode ? \centerPartial;

// ========================================
// BLOCK 1: CSV Loader Function
// ========================================

~loadUnifiedCsv = { |path|
    var file, line;
    var harmonicData, noiseBandData;
    var freqHarmonicArrays, ampHarmonicArrays;
    var noiseFreqArrays, noiseMagArrays;
    var allFreqValues, allAmpValues, allNoiseMagValues, allNoiseFreqValues;
    var success = false;
    var resolvedPath = path;

    if (resolvedPath.notNil and: { File.exists(resolvedPath).not }) {
        "⚠️  CSV path does not exist: %".format(resolvedPath).postln;
        resolvedPath = nil;
    };

    if (resolvedPath.isNil) {
        "❌ No CSV file provided. Use Import CSV in the control panel.".postln;
        "Expected format: frame_index,f0_hz,component_type,component_index,frequency,value".postln;
    } {
        "📂 Loading unified harmonic+noise data from: %".format(resolvedPath).postln;
        "🎵 TET Size: % (change ~tetSize variable to adjust)".format(~tetSize).postln;

        file = File(resolvedPath, "r");
        harmonicData = [];
        noiseBandData = [];
        ~frameRate = nil;
        ~sampleRate = nil;

        // Metadata comment (optional) then column header
        line = file.getLine;
        if (line.notNil and: { line.beginsWith("#") }) {
            var metaStr = line.replace("#", "").replace(" ", "");
            metaStr.split($,).do { |pair|
                var parts = pair.split($=);
                if (parts.size == 2) {
                    case
                    { parts[0] == "frame_rate" } {
                        ~frameRate = parts[1].asFloat;
                        "  ✓ Parsed frame_rate: %".format(~frameRate).postln;
                    }
                    { parts[0] == "sample_rate" } {
                        ~sampleRate = parts[1].asFloat;
                        "  ✓ Parsed sample_rate: %".format(~sampleRate).postln;
                    };
                };
            };
            line = file.getLine;
        };

        // Read all data lines and separate by component type
        while { (line = file.getLine).notNil } {
            var parts, frameIndex, f0Hz, componentType, componentIndex, frequency, value;

            parts = line.split($,);
            if (parts.size == 6) {
                frameIndex = parts[0].asInteger;
                f0Hz = parts[1].asFloat;
                componentType = parts[2];
                componentType = componentType.replace(" ", "");
                componentType = componentType.replace("\t", "");
                componentType = componentType.replace("\n", "");
                componentType = componentType.replace("\r", "");

                componentIndex = parts[3].asInteger;
                frequency = parts[4].asFloat;
                value = parts[5].asFloat;

                if ((harmonicData.size + noiseBandData.size) < 5) {
                    "DEBUG Line %: raw='%' cleaned='%' match_harmonic=% match_noise=%".format(
                        harmonicData.size + noiseBandData.size + 1,
                        parts[2], componentType,
                        componentType == "harmonic",
                        componentType == "noise_band"
                    ).postln;
                };

                if (componentType == "harmonic") {
                    harmonicData = harmonicData.add([
                        frameIndex, componentIndex, frequency, value
                    ]);
                } {
                    if (componentType == "noise_band") {
                        noiseBandData = noiseBandData.add([
                            frameIndex, componentIndex, frequency, value
                        ]);
                    };
                };
            };
        };
        file.close;

        "✓ Read % harmonic rows, % noise band rows".format(
            harmonicData.size, noiseBandData.size
        ).postln;

        // Determine dimensions - handle empty arrays safely
        if (harmonicData.size > 0) {
            var maxFrame, maxHarmonic;
            maxFrame = harmonicData.collect(_[0]).maxItem;
            maxHarmonic = harmonicData.collect(_[1]).maxItem;
            ~numFrames = if (maxFrame.notNil) { maxFrame + 1 } { 0 };
            ~numHarmonics = if (maxHarmonic.notNil) { maxHarmonic + 1 } { 0 };
        } {
            ~numFrames = 0;
            ~numHarmonics = 0;
        };

        if (noiseBandData.size > 0) {
            var maxFrame, maxBand;
            maxFrame = noiseBandData.collect(_[0]).maxItem;
            maxBand = noiseBandData.collect(_[1]).maxItem;
            if (maxFrame.notNil) {
                ~numFrames = ~numFrames.max(maxFrame + 1);
            };
            ~numNoiseBands = if (maxBand.notNil) { maxBand + 1 } { 0 };
        } {
            ~numNoiseBands = 0;
        };

        "📊 Detected % frames, % harmonics, % noise bands".format(
            ~numFrames, ~numHarmonics, ~numNoiseBands
        ).postln;

        // Downsample if too many frames
        if (~numFrames > 200) {
            ~maxDisplayFrames = 200;
            ~displayFrames = ~maxDisplayFrames;
            ~downsampleFactor = (~numFrames / ~displayFrames).ceil.asInteger;
        } {
            ~displayFrames = ~numFrames;
            ~downsampleFactor = 1;
        };

        "📉 Using % frames for visualization (downsample: %)".format(
            ~displayFrames, ~downsampleFactor
        ).postln;

        freqHarmonicArrays = Array.fill(~numHarmonics, { Array.newClear(~displayFrames) });
        ampHarmonicArrays = Array.fill(~numHarmonics, { Array.newClear(~displayFrames) });

        noiseFreqArrays = Array.fill(~numNoiseBands, { Array.newClear(~displayFrames) });
        noiseMagArrays = Array.fill(~numNoiseBands, { Array.newClear(~displayFrames) });

        harmonicData.do { |row|
            var timeFrame, componentIndex, frequency, amplitude, displayFrame;

            timeFrame = row[0];
            componentIndex = row[1];
            frequency = row[2];
            amplitude = row[3];

            if ((timeFrame % ~downsampleFactor) == 0) {
                displayFrame = (timeFrame / ~downsampleFactor).floor.asInteger;
                if (displayFrame < ~displayFrames) {
                    freqHarmonicArrays[componentIndex][displayFrame] = frequency;
                    ampHarmonicArrays[componentIndex][displayFrame] = amplitude;
                };
            };
        };

        noiseBandData.do { |row|
            var timeFrame, componentIndex, frequency, magnitude, displayFrame;

            timeFrame = row[0];
            componentIndex = row[1];
            frequency = row[2];
            magnitude = row[3];

            if ((timeFrame % ~downsampleFactor) == 0) {
                displayFrame = (timeFrame / ~downsampleFactor).floor.asInteger;
                if (displayFrame < ~displayFrames) {
                    noiseFreqArrays[componentIndex][displayFrame] = frequency;
                    noiseMagArrays[componentIndex][displayFrame] = magnitude;
                };
            };
        };

        ~freqHarmonicArrays = freqHarmonicArrays;
        ~ampHarmonicArrays = ampHarmonicArrays;
        ~noiseFreqArrays = noiseFreqArrays;
        ~noiseMagArrays = noiseMagArrays;

        // Find harmonic frequency range
        allFreqValues = ~freqHarmonicArrays.flatten.select(_.notNil);
        if (allFreqValues.size > 0) {
            ~harmonicBottom = allFreqValues.minItem;
            ~harmonicTop = allFreqValues.maxItem;
        } {
            ~harmonicBottom = 100.0;
            ~harmonicTop = 1000.0;
            "⚠️  No valid harmonic frequencies found. Using default range.".postln;
        };
        ~originalHarmonicBottom = ~harmonicBottom;
        ~originalHarmonicTop = ~harmonicTop;

        // Find harmonic amplitude range
        allAmpValues = ~ampHarmonicArrays.flatten.select(_.notNil);
        if (allAmpValues.size > 0) {
            ~harmonicAmpMin = allAmpValues.minItem;
            ~harmonicAmpMax = allAmpValues.maxItem;
            "✓ Harmonic amp range: % to %".format(
                ~harmonicAmpMin.round(0.000001), ~harmonicAmpMax.round(0.000001)
            ).postln;
        } {
            ~harmonicAmpMin = 0.0;
            ~harmonicAmpMax = 1.0;
            "⚠️  No valid harmonic amplitudes found. Using default range.".postln;
        };

        // Find noise band frequency range
        allNoiseFreqValues = ~noiseFreqArrays.flatten.select(_.notNil);

        if (allNoiseFreqValues.size > 0) {
            ~noiseFreqBottom = allNoiseFreqValues.minItem;
            ~noiseFreqTop = allNoiseFreqValues.maxItem;

            if ((~noiseFreqTop - ~noiseFreqBottom) < 1.0) {
                "⚠️  Detected noise frequency range is too narrow. Using default range.".postln;
                ~noiseFreqBottom = 100.0;
                ~noiseFreqTop = 8000.0;
            };

            if (~noiseFreqBottom < 20.0) {
                ~noiseFreqBottom = 20.0;
            };

            if ((~noiseFreqTop / ~noiseFreqBottom) < 2.0) {
                ~noiseFreqTop = ~noiseFreqBottom * 10.0;
            };
        } {
            ~noiseFreqBottom = 100.0;
            ~noiseFreqTop = 8000.0;
        };

        ~originalNoiseFreqBottom = ~noiseFreqBottom;
        ~originalNoiseFreqTop = ~noiseFreqTop;

        // Find noise magnitude range
        allNoiseMagValues = ~noiseMagArrays.flatten.select(_.notNil);

        if (allNoiseMagValues.size > 0) {
            ~noiseMagMin = allNoiseMagValues.minItem;
            ~noiseMagMax = allNoiseMagValues.maxItem;
        } {
            ~noiseMagMin = 0;
            ~noiseMagMax = 0.001;
        };

        ~originalNoiseMagMin = ~noiseMagMin;
        ~originalNoiseMagMax = ~noiseMagMax;

        // Scaling factors
        ~noiseScale = 1.0;
        ~noiseBandwidthFactor = 10.0;
        ~noiseRQ = 0.5;

        // Unified control parameter defaults (reset on each load)
        ~masterPitchSteps = 0;
        ~masterStretchFactor = 1.0;
        ~stretchAnchorMode = \centerPartial;
        ~stretchAnchorFreq = ~originalHarmonicBottom;

        ~displayBottom = 20;
        ~displayTop = 16000;

        "✓ Harmonic freq range: % Hz to % Hz".format(
            ~harmonicBottom.round(0.1), ~harmonicTop.round(0.1)
        ).postln;
        "✓ Noise band freq range: % Hz to % Hz".format(
            ~noiseFreqBottom.round(0.1), ~noiseFreqTop.round(0.1)
        ).postln;

        ~csvPathOverride = resolvedPath;
        ~csvLoaded = true;
        success = true;

        // Refresh the transform pipeline and derived state
        ~harmonicSourceFreqArrays = ~freqHarmonicArrays;
        ~noiseSourceFreqArrays = ~noiseFreqArrays;
        ~scaledNoiseMagArrays = ~noiseMagArrays.deepCopy;
        if (~refreshUnifiedTransform.notNil) {
            ~refreshUnifiedTransform.value;
        };

        "✅ CSV loaded successfully.".postln;
    };

    success;
};

// Helper: update displayed range vars from rescaled arrays (used by UI/visualization)
~updateRescaledRanges = {
    var hf, nf;
    hf = if (~rescaledFreqArrays.notNil) { ~rescaledFreqArrays.flatten.select(_.notNil) } { [] };
    nf = if (~rescaledNoiseFreqArrays.notNil) { ~rescaledNoiseFreqArrays.flatten.select(_.notNil) } { [] };

    if (hf.size > 0) {
        ~harmonicBottom = hf.minItem;
        ~harmonicTop = hf.maxItem;
    };
    if (nf.size > 0) {
        ~noiseFreqBottom = nf.minItem;
        ~noiseFreqTop = nf.maxItem;
    };
};

// Log source -> pitch -> stretch for harmonics/noise at one frame (stretch verification)
~debugLogStretchTransform = { |label, ratio, stretchFactor, anchorFreq, frameIndex|
    var harmSrc, noiseSrc, fi, nHarm, nNoise, src, pitched, stretched, c;
    var prevPitched, prevStretched, pitchSpacing, stretchSpacing;

    if (~debugStretch != true) { ^nil };

    harmSrc = ~harmonicSourceFreqArrays ? ~freqHarmonicArrays;
    noiseSrc = ~noiseSourceFreqArrays ? ~noiseFreqArrays;
    fi = (frameIndex ? ~debugStretchFrame ? 0).asInteger;
    if (~displayFrames.notNil and: { fi >= ~displayFrames }) {
        fi = (~displayFrames - 1).max(0);
    };
    nHarm = (~debugStretchMaxPartials ? 10).min(~numHarmonics ? 0);
    nNoise = (~debugStretchMaxPartials ? 10).min(~numNoiseBands ? 0);

    // Anchor for debug purposes (after rescaling has run, ~frameAnchorFor is valid)
    c = if (~stretchAnchorMode == \manualHz) { anchorFreq } { ~frameAnchorFor.value(fi) };

    "".postln;
    "════ DEBUG STRETCH [%] frame=% mode=% anchor=% Hz ratio=% stretch=% pitchSteps=% ════".format(
        label, fi, ~stretchAnchorMode, c.round(0.01), ratio.round(0.0001),
        stretchFactor.round(0.0001), (~masterPitchSteps ? 0).round(0.01)
    ).postln;
    "  formula: f_out = c * (f_pitched / c) ^ stretchFactor  (log-frequency scaling)".postln;

    if (harmSrc.notNil and: { nHarm > 0 }) {
        "  --- Harmonics (idx | src | pitched | stretched | ratio-to-anchor | dir) ---".postln;
        prevPitched = nil;
        prevStretched = nil;
        nHarm.do { |hi|
            src = harmSrc[hi][fi];
            if (src.notNil and: { src.isNaN.not and: { src > 0 } }) {
                pitched   = src * ratio;
                stretched = c * ((pitched / c) ** stretchFactor);
                pitchSpacing   = if (prevPitched.notNil)   { (pitched   - prevPitched).round(0.01)   } { "-" };
                stretchSpacing = if (prevStretched.notNil) { (stretched - prevStretched).round(0.01) } { "-" };
                "    h% | src=% | pitch=% | out=% | p/c=% | dir=%".format(
                    hi,
                    src.round(0.01), pitched.round(0.01), stretched.round(0.01),
                    (pitched / c).round(0.0001),
                    if (pitched > c) { "↑up" } { if (pitched < c) { "↓down" } { "=fixed" } }
                ).postln;
                prevPitched   = pitched;
                prevStretched = stretched;
            } {
                "    h% | (no source freq at frame %)".format(hi, fi).postln;
            };
        };
    };

    if (noiseSrc.notNil and: { nNoise > 0 }) {
        "  --- Noise bands (idx | src | pitched | out | p/c) ---".postln;
        nNoise.do { |bi|
            src = noiseSrc[bi][fi];
            if (src.notNil and: { src.isNaN.not and: { src > 0 } }) {
                pitched   = src * ratio;
                stretched = c * ((pitched / c) ** stretchFactor);
                "    n% | src=% | pitch=% | out=% | p/c=%".format(
                    bi,
                    src.round(0.01), pitched.round(0.01), stretched.round(0.01),
                    (pitched / c).round(0.0001)
                ).postln;
            };
        };
    };

    if (~rescaledFreqArrays.notNil and: { fi < (~displayFrames ? 0) }) {
        "  --- Rescaled array spot-check ---".postln;
        nHarm.do { |hi|
            stretched = ~rescaledFreqArrays[hi][fi];
            if (stretched.notNil) {
                "    h% rescaled=% Hz".format(hi, stretched.round(0.01)).postln;
            };
        };
    };
};

// Log final bus frequencies during bounce (rescaled -> bounce log-stretch -> bus)
~debugLogBouncePartials = { |label, frameIndex, bounceScaler|
    var fi, anchor, nHarm, nNoise, rescaled, finalFreq, masterStretch;
    var now, interval;

    if (~debugBounce != true) { ^nil };

    now = Main.elapsedTime;
    interval = ~debugBounceInterval ? 0.5;
    if ((now - (~debugBounceLastPost ? 0.0)) < interval) { ^nil };
    ~debugBounceLastPost = now;

    fi = (frameIndex ? ~currentFrame ? 0).asInteger;
    if (~displayFrames.notNil and: { fi >= ~displayFrames }) {
        fi = (~displayFrames - 1).max(0);
    };

    bounceScaler  = bounceScaler ? ~bounceStretchScaler ? 1.0;
    masterStretch = ~masterStretchFactor ? 1.0;
    anchor        = ~frameAnchorFor.value(fi);
    nHarm  = (~debugStretchMaxPartials ? 10).min(~numHarmonics ? 0);
    nNoise = (~debugStretchMaxPartials ? 10).min(~numNoiseBands ? 0);

    "".postln;
    "════ DEBUG BOUNCE [%] frame=% mode=% anchor=% Hz bounceScaler=% masterStretch=% ════".format(
        label, fi, ~stretchAnchorMode, anchor.round(0.01),
        bounceScaler.round(0.0001), masterStretch.round(0.0001)
    ).postln;
    "  formula: bus = c * (rescaled/c) ^ bounceScaler  (log-freq, center partial fixed)".postln;

    if (~rescaledFreqArrays.notNil and: { nHarm > 0 }) {
        var midIdx = (~numHarmonics ? 0).div(2);
        "  --- Harmonics (idx | rescaled | bus | ratio-to-anchor | dir) ---".postln;
        nHarm.do { |hi|
            rescaled = ~rescaledFreqArrays[hi][fi];
            if (rescaled.notNil and: { rescaled.isNaN.not and: { rescaled > 0 } }) {
                finalFreq = anchor * ((rescaled / anchor) ** bounceScaler);
                "    h%% | rescaled=% | bus=% | r/c=% | dir=%".format(
                    hi,
                    rescaled.round(0.01), finalFreq.round(0.01),
                    (rescaled / anchor).round(0.0001),
                    if (hi == midIdx) { "=ANCHOR" }
                    { if (rescaled > anchor) { "↑up" } { "↓down" } }
                ).postln;
            };
        };
    };

    if (~rescaledNoiseFreqArrays.notNil and: { nNoise > 0 }) {
        "  --- Noise bands (idx | rescaled | bus | r/c) ---".postln;
        nNoise.do { |bi|
            rescaled = ~rescaledNoiseFreqArrays[bi][fi];
            if (rescaled.notNil and: { rescaled.isNaN.not and: { rescaled > 0 } }) {
                finalFreq = anchor * ((rescaled / anchor) ** bounceScaler);
                "    n% | rescaled=% | bus=% | r/c=%".format(
                    bi, rescaled.round(0.01), finalFreq.round(0.01),
                    (rescaled / anchor).round(0.0001)
                ).postln;
            };
        };
    };
};

// Compute the per-frame anchor frequency for stretch/squeeze/bounce.
// Reads from ~rescaledFreqArrays (the pitch-shifted output), so call AFTER the harmonic pass.
// For use by the bounce playback path and noise pass inside ~applyUnifiedTransform.
~frameAnchorFor = { |fi|
    var nHarm, midIdx, loFreq, hiFreq, c;
    fi = fi.asInteger;
    case
    { ~stretchAnchorMode == \fixedF0 } {
        c = if (~rescaledFreqArrays.notNil) { ~rescaledFreqArrays[0][fi] } { nil };
    }
    { ~stretchAnchorMode == \manualHz } {
        c = ~stretchAnchorFreq ? 100;
    }
    {   // default: \centerPartial
        nHarm = ~numHarmonics ? 0;
        if (nHarm > 0 and: { ~rescaledFreqArrays.notNil }) {
            if (nHarm.odd) {
                midIdx = nHarm.div(2);
                c = ~rescaledFreqArrays[midIdx][fi];
            } {
                loFreq = ~rescaledFreqArrays[nHarm.div(2) - 1][fi];
                hiFreq = ~rescaledFreqArrays[nHarm.div(2)][fi];
                c = if (loFreq.notNil and: { hiFreq.notNil and: { loFreq > 0 and: { hiFreq > 0 } } }) {
                    (loFreq * hiFreq).sqrt   // geometric mean = arithmetic mean in log space
                } { nil };
            };
        } { c = nil };
    };
    // fall back: geometric midpoint of spectrum, then manual Hz
    if (c.isNil or: { c.isNaN or: { c <= 0 } }) {
        c = if (~harmonicBottom.notNil and: { ~harmonicTop.notNil and: { ~harmonicTop > ~harmonicBottom } }) {
            (~harmonicBottom * ~harmonicTop).sqrt
        } { ~stretchAnchorFreq ? 100 };
    };
    c
};

// One-shot debug: print center-partial and f0 anchor verification for one frame.
// Usage: ~debugVerifyAnchorMode.value(0)
~debugVerifyAnchorMode = { |fi|
    var nHarm, midIdx, c, cF0, cCenter, testS, fOut;
    fi = (fi ? ~currentFrame ? 0).asInteger;
    nHarm = ~numHarmonics ? 0;

    if (~rescaledFreqArrays.isNil or: { nHarm == 0 }) {
        "⚠️  No rescaled data — load a CSV first.".postln;
    } {
        "".postln;
        "════ ANCHOR MODE VERIFY | frame=% | numHarmonics=% | mode=% ════".format(
            fi, nHarm, ~stretchAnchorMode
        ).postln;

        // Center partial anchor
        midIdx = nHarm.div(2);
        cCenter = if (nHarm.odd) {
            ~rescaledFreqArrays[midIdx][fi]
        } {
            var lo = ~rescaledFreqArrays[midIdx - 1][fi];
            var hi = ~rescaledFreqArrays[midIdx][fi];
            if (lo.notNil and: { hi.notNil and: { lo > 0 and: { hi > 0 } } }) { (lo * hi).sqrt } { nil }
        };
        cF0 = ~rescaledFreqArrays[0][fi];

        "  centerPartial anchor  = % Hz  (idx %)".format(cCenter.round(0.01), midIdx).postln;
        "  fixedF0 anchor        = % Hz  (idx 0)".format(cF0.round(0.01)).postln;
        "  current frameAnchorFor= % Hz  (mode: %)".format(~frameAnchorFor.value(fi).round(0.01), ~stretchAnchorMode).postln;

        testS = 1.5;  // test stretch factor
        "".postln;
        "  Simulated bounce s=% (stretch test) around current mode anchor:".format(testS).postln;
        "  idx | rescaled Hz | bounced Hz | dir".postln;
        c = ~frameAnchorFor.value(fi);
        nHarm.min(~debugStretchMaxPartials ? 10).do { |hi|
            var f = ~rescaledFreqArrays[hi][fi];
            if (f.notNil and: { f > 0 }) {
                fOut = c * ((f / c) ** testS);
                "  h%  | %  -> %  | %".format(
                    hi,
                    f.round(0.01), fOut.round(0.01),
                    if ((f - c).abs < 0.5) { "=ANCHOR (expect ~0 move)" }
                    { if (f > c) { "↑up" } { "↓down" } }
                ).postln;
            };
        };
    };
};

// ========================================
// BLOCK 2: SynthDefs (with Lag smoothing)
// ========================================

SynthDef(\harmonicOsc, {
    arg gate = 1, numHarmonics = 60, freqBusStart = 0, ampBusStart = 100, out = 0,
        lagTime = 0.08;
    var phasor, freqs, amps, sigs, env, pans;
    var maxHarmonics = 512;

    // Single phasor running at 1 Hz (0 to 2pi ramp per second)
    // This provides a common phase reference that all oscillators share
    phasor = Phasor.ar(0, 1.0 / SampleRate.ir, 0, 1) * 2pi;

    // Read frequency and amplitude arrays from control buses, smooth with Lag
    freqs = Lag.kr(In.kr(freqBusStart, maxHarmonics), lagTime);
    amps = Lag.kr(In.kr(ampBusStart, maxHarmonics), lagTime);

    // Create phase-locked sine oscillators
    sigs = SinOsc.ar(freqs, phasor, amps);

    // Apply panning based on harmonic index
    pans = Array.fill(maxHarmonics, { |i|
        (i / (numHarmonics - 1).max(1)) * 2 - 1
    });

    env = EnvGen.kr(Env.asr(0.1, 1, 0.1), gate, doneAction: 0);

    sigs = Mix.fill(maxHarmonics, { |i|
        var active = (i < numHarmonics);
        Pan2.ar(sigs[i] * active * env * 0.1, pans[i])
    });

    Out.ar(out, sigs);
}).add;

SynthDef(\filteredNoiseResonant, {
    arg gate = 1, noiseAmp = 0.3, numBands = 65, magBusStart = 100, freqBusStart = 200,
        bandwidthFactor = 10.0, out = 0, lagTime = 0.08;
    var noise, filtered, env, filterBank, freq, mag, bandwidth, sr;
    var maxBands = 512;

    noise = WhiteNoise.ar(noiseAmp);
    sr = SampleRate.ir;

    filterBank = Mix.fill(maxBands, { |i|
        var magBusNum, freqBusNum, active, sig;

        magBusNum = magBusStart + i;
        freqBusNum = freqBusStart + i;

        freq = Lag.kr(In.kr(freqBusNum), lagTime);
        mag = Lag.kr(In.kr(magBusNum), lagTime);
        bandwidth = freq / bandwidthFactor;

        sig = Resonz.ar(noise, freq.clip(50, sr / 2.2), bandwidth / freq.max(1));
        active = (i < numBands) * (freq > 50) * (freq < (sr / 2.2));
        sig * mag * active * 5;
    });

    env = EnvGen.kr(Env.asr(0.01, 1, 0.1), gate, doneAction: 0);
    filtered = filterBank * env;

    Out.ar(out, filtered ! 2);
}).add;

SynthDef(\filteredNoiseBPF, {
    arg gate = 1, noiseAmp = 0.3, numBands = 65, magBusStart = 100, freqBusStart = 200,
        rq = 0.5, out = 0, lagTime = 0.08;
    var noise, filtered, env, filterBank, sr;
    var maxBands = 512;

    noise = WhiteNoise.ar(noiseAmp);
    sr = SampleRate.ir;

    filterBank = Mix.fill(maxBands, { |i|
        var magBusNum, freqBusNum, freq, mag, active, sig;

        magBusNum = magBusStart + i;
        freqBusNum = freqBusStart + i;

        freq = Lag.kr(In.kr(freqBusNum), lagTime);
        mag = Lag.kr(In.kr(magBusNum), lagTime);

        sig = BPF.ar(noise, freq.clip(50, sr / 2.2), rq);
        active = (i < numBands) * (freq > 50) * (freq < (sr / 2.2));
        sig * mag * active * 4;
    });

    env = EnvGen.kr(Env.asr(0.01, 1, 0.1), gate, doneAction: 0);
    filtered = filterBank * env;

    Out.ar(out, filtered ! 2);
}).add;

"✅ SynthDefs loaded (with control smoothing).".postln;

// ========================================
// BLOCK 3: Rescaling Functions (Individual) (kept for compatibility)
// ========================================

~rescaleHarmonicFrequencies = { |newBottom, newTop|
    var originalRange, newRange, scaleFactor, offset, rescaledArrays;

    originalRange = ~originalHarmonicTop - ~originalHarmonicBottom;
    newRange = newTop - newBottom;

    if (originalRange > 0) {
        scaleFactor = newRange / originalRange;
        offset = newBottom - (~originalHarmonicBottom * scaleFactor);

        rescaledArrays = ~freqHarmonicArrays.collect { |harmonicArray|
            harmonicArray.collect { |freq|
                if (freq.notNil) {
                    (freq * scaleFactor) + offset
                } {
                    nil
                }
            }
        };

        ~rescaledFreqArrays = rescaledArrays;
        ~harmonicBottom = newBottom;
        ~harmonicTop = newTop;
    };
};

~rescaleNoiseFrequencies = { |newBottom, newTop|
    var originalRange, newRange, scaleFactor, offset, rescaledArrays;

    if (newBottom.isNil or: { newTop.isNil or: { newBottom.isNaN or: { newTop.isNaN } } }) {
        ^nil
    };

    originalRange = ~originalNoiseFreqTop - ~originalNoiseFreqBottom;
    newRange = newTop - newBottom;

    if (originalRange > 0 and: { originalRange.isNaN.not }) {
        scaleFactor = newRange / originalRange;
        offset = newBottom - (~originalNoiseFreqBottom * scaleFactor);

        rescaledArrays = ~noiseFreqArrays.collect { |bandArray|
            bandArray.collect { |freq|
                if (freq.notNil and: { freq.isNaN.not }) {
                    ((freq * scaleFactor) + offset).clip(20, 20000)
                } {
                    nil
                }
            }
        };

        ~rescaledNoiseFreqArrays = rescaledArrays;
        ~noiseFreqBottom = newBottom;
        ~noiseFreqTop = newTop;
    } {
        ~rescaledNoiseFreqArrays = ~noiseFreqArrays.deepCopy;
    };
};

~scaleNoiseMagnitudes = { |scaleFactor|
    var scaledArrays;

    ~noiseScale = scaleFactor;

    if (~noiseMagArrays.notNil) {
        scaledArrays = ~noiseMagArrays.collect { |bandArray|
            bandArray.collect { |mag|
                if (mag.notNil) {
                    mag * ~noiseScale
                } {
                    nil
                }
            }
        };

        ~scaledNoiseMagArrays = scaledArrays;
        ~noiseMagMin = ~originalNoiseMagMin * ~noiseScale;
        ~noiseMagMax = ~originalNoiseMagMax * ~noiseScale;
    };
};

// ========================================
// BLOCK 3.5: UNIFIED RESCALING FUNCTIONS
// ========================================

// Convert TET steps to frequency ratio
~stepsToRatio = { |steps, tetSize|
    2 ** (steps / tetSize)
};

// Set which arrays should be transformed by pitch/stretch (mapping can override these)
~setSpectralSources = { |harmonicFreqArrays, noiseFreqArrays|
    ~harmonicSourceFreqArrays = harmonicFreqArrays ? ~freqHarmonicArrays;
    ~noiseSourceFreqArrays = noiseFreqArrays ? ~noiseFreqArrays;
    ~refreshUnifiedTransform.value;
};

// Apply pitch ratio + stretch factor directly to each frequency point (mapping-safe).
// Uses log-frequency scaling: f_out = c * (f_pitched / c) ** stretchFactor
// Anchor c is chosen per-frame according to ~stretchAnchorMode.
~applyUnifiedTransform = { |ratio, stretchFactor, anchorFreq|
    var harmSrc, noiseSrc, useManual, nH, nFrames;

    harmSrc = ~harmonicSourceFreqArrays ? ~freqHarmonicArrays;
    noiseSrc = ~noiseSourceFreqArrays ? ~noiseFreqArrays;
    useManual = (~stretchAnchorMode == \manualHz);

    if (harmSrc.notNil) {
        nH     = harmSrc.size;
        nFrames = harmSrc[0].size;

        if (useManual) {
            // Fixed anchor: log-formula around anchorFreq for every frame
            ~rescaledFreqArrays = harmSrc.collect { |harmonicArray|
                harmonicArray.collect { |freq|
                    if (freq.notNil and: { freq.isNaN.not and: { freq > 0 } }) {
                        var pitched = freq * ratio;
                        var c = anchorFreq.max(20);
                        (c * ((pitched / c) ** stretchFactor)).clip(20, 20000)
                    } { nil }
                }
            };
        } {
            // Per-frame anchor: first pitch-shift all sources, then compute c, then stretch
            var pitched2d = harmSrc.collect { |harmonicArray|
                harmonicArray.collect { |freq|
                    if (freq.notNil and: { freq.isNaN.not and: { freq > 0 } }) {
                        freq * ratio
                    } { nil }
                }
            };

            ~rescaledFreqArrays = Array.fill(nH, { |hi|
                Array.fill(nFrames, { |fi|
                    var pFreq = pitched2d[hi][fi];
                    if (pFreq.notNil and: { pFreq.isNaN.not and: { pFreq > 0 } }) {
                        var c;
                        // Compute per-frame anchor from the pitched (pre-stretch) frequencies
                        c = if (~stretchAnchorMode == \fixedF0) {
                            pitched2d[0][fi]
                        } {
                            // \centerPartial
                            if (nH.odd) {
                                pitched2d[nH.div(2)][fi]
                            } {
                                var loF = pitched2d[nH.div(2) - 1][fi];
                                var hiF = pitched2d[nH.div(2)][fi];
                                if (loF.notNil and: { hiF.notNil and: { loF > 0 and: { hiF > 0 } } }) {
                                    (loF * hiF).sqrt   // geometric mean
                                } { nil }
                            }
                        };
                        // Fallback: geometric spectrum midpoint, then anchorFreq
                        if (c.isNil or: { c.isNaN or: { c <= 0 } }) {
                            c = anchorFreq.max(20)
                        };
                        (c * ((pFreq / c) ** stretchFactor)).clip(20, 20000)
                    } { nil }
                })
            });
        };
    };

    if (noiseSrc.notNil) {
        // Noise uses the same per-frame anchor as harmonics.
        // ~rescaledFreqArrays is already built at this point so ~frameAnchorFor is valid.
        nFrames = noiseSrc[0].size;

        if (useManual) {
            ~rescaledNoiseFreqArrays = noiseSrc.collect { |bandArray|
                bandArray.collect { |freq|
                    if (freq.notNil and: { freq.isNaN.not and: { freq > 0 } }) {
                        var pitched = freq * ratio;
                        var c = anchorFreq.max(20);
                        (c * ((pitched / c) ** stretchFactor)).clip(20, 20000)
                    } { nil }
                }
            };
        } {
            var nN = noiseSrc.size;
            ~rescaledNoiseFreqArrays = Array.fill(nN, { |bi|
                Array.fill(nFrames, { |fi|
                    var freq = noiseSrc[bi][fi];
                    if (freq.notNil and: { freq.isNaN.not and: { freq > 0 } }) {
                        var pitched = freq * ratio;
                        var c = ~frameAnchorFor.value(fi);   // reads from already-built ~rescaledFreqArrays
                        (c * ((pitched / c) ** stretchFactor)).clip(20, 20000)
                    } { nil }
                })
            });
        };
    };

    ~updateRescaledRanges.value;

    if (~debugStretch == true) {
        ~debugLogStretchTransform.value(
            "applyUnifiedTransform", ratio, stretchFactor, anchorFreq, ~currentFrame
        );
    };
};

~refreshUnifiedTransform = {
    var ratio;
    ratio = ~stepsToRatio.value(~masterPitchSteps ? 0, ~tetSize);
    ~applyUnifiedTransform.value(ratio, ~masterStretchFactor ? 1.0, ~stretchAnchorFreq ? 100);
    if (~updateUnifiedVisualization.notNil) {
        ~updateUnifiedVisualization.value;
    };
};

// UNIFIED PITCH SHIFT (in TET steps)
~rescaleUnifiedBySteps = { |steps|
    var ratio;

    ~masterPitchSteps = steps;
    ratio = ~stepsToRatio.value(steps, ~tetSize);
    ~applyUnifiedTransform.value(ratio, ~masterStretchFactor, ~stretchAnchorFreq);

    "✓ Unified pitch: % steps (%-TET) = ratio % | Then stretch: %".format(
        steps.round(0.01), ~tetSize, ratio.round(0.0001), ~masterStretchFactor.round(0.01)
    ).postln;
};

// UNIFIED SPECTRAL STRETCH (around anchor point)
~rescaleUnifiedByStretch = { |stretchFactor, anchorFreq|
    var ratio;

    ~masterStretchFactor = stretchFactor;
    if (anchorFreq.notNil) {
        ~stretchAnchorFreq = anchorFreq;
    };

    ratio = ~stepsToRatio.value(~masterPitchSteps, ~tetSize);
    ~applyUnifiedTransform.value(ratio, ~masterStretchFactor, ~stretchAnchorFreq);

    "✓ Unified stretch: % around anchor % Hz | Pitch: % steps".format(
        stretchFactor.round(0.01), ~stretchAnchorFreq.round(0.1), ~masterPitchSteps.round(0.01)
    ).postln;

    if (~debugStretch == true) {
        ~debugLogStretchTransform.value(
            "rescaleUnifiedByStretch", ratio, ~masterStretchFactor, ~stretchAnchorFreq, ~currentFrame
        );
    };
};

// COMBINED UNIFIED RESCALE (convenience function)
~rescaleUnified = { |pitchSteps, stretchFactor, anchorFreq|
    ~masterPitchSteps = pitchSteps ? ~masterPitchSteps;
    ~masterStretchFactor = stretchFactor ? ~masterStretchFactor;
    if (anchorFreq.notNil) {
        ~stretchAnchorFreq = anchorFreq;
    };

    ~rescaleUnifiedBySteps.value(~masterPitchSteps);
};

// Reset to original
~resetUnified = {
    ~masterPitchSteps = 0;
    ~masterStretchFactor = 1.0;
    ~stretchAnchorMode = \centerPartial;
    ~stretchAnchorFreq = ~originalHarmonicBottom ? 100;
    ~harmonicGain = 30.0;
    ~noiseScale = 1.0;
    ~scaleNoiseMagnitudes.value(1.0);
    ~refreshUnifiedTransform.value;

    "✓ Reset to original values".postln;
};

"✅ Unified rescaling functions loaded.".postln;

// ========================================
// BLOCK 4: Sonification System
// ========================================

~harmonicSynth = nil;
~harmonicFreqBuses = nil;
~harmonicAmpBuses = nil;
~noiseSynth = nil;
~noiseMagBuses = nil;
~noiseFreqBuses = nil;
~sonificationTask = nil;
~sonificationRunning = false;
~sonificationRate = 10;
~currentFrame = 0;
~harmonicVolume = 0.3;
~harmonicGain = 30.0;
~noiseVolume = 0.3;
~noiseFilterType = \resonant;

~createHarmonicBuses = {
    if (~harmonicFreqBuses.notNil) {
        ~harmonicFreqBuses.do(_.free);
    };
    if (~harmonicAmpBuses.notNil) {
        ~harmonicAmpBuses.do(_.free);
    };

    ~harmonicFreqBuses = Array.fill(~numHarmonics, { Bus.control(s, 1) });
    ~harmonicAmpBuses = Array.fill(~numHarmonics, { Bus.control(s, 1) });

    ~harmonicFreqBusStart = ~harmonicFreqBuses[0].index;
    ~harmonicAmpBusStart = ~harmonicAmpBuses[0].index;

    ~numHarmonics.do { |i|
        var initFreq;
        ~harmonicAmpBuses[i].set(0);

        initFreq = ~freqHarmonicArrays[i][0];
        if (initFreq.isNil or: { initFreq.isNaN or: { initFreq <= 0 } }) {
            initFreq = 440;
        };
        initFreq = initFreq.clip(20, 20000);

        ~harmonicFreqBuses[i].set(initFreq);
    };

    "✓ Created % harmonic control buses".format(~numHarmonics).postln;
};

~createNoiseBuses = {
    if (~noiseMagBuses.notNil) {
        ~noiseMagBuses.do(_.free);
    };
    if (~noiseFreqBuses.notNil) {
        ~noiseFreqBuses.do(_.free);
    };

    ~noiseMagBuses = Array.fill(~numNoiseBands, { Bus.control(s, 1) });
    ~noiseFreqBuses = Array.fill(~numNoiseBands, { Bus.control(s, 1) });

    ~magBusStart = ~noiseMagBuses[0].index;
    ~freqBusStart = ~noiseFreqBuses[0].index;

    ~numNoiseBands.do { |i|
        var initFreq;
        ~noiseMagBuses[i].set(0);

        initFreq = ~noiseFreqArrays[i][0];
        if (initFreq.isNil or: { initFreq.isNaN or: { initFreq <= 0 } }) {
            initFreq = 100;
        };
        initFreq = initFreq.clip(20, 20000);

        ~noiseFreqBuses[i].set(initFreq);
    };

    "✓ Created % control buses".format(~numNoiseBands).postln;
};

~createHarmonicSynths = {
    if (~harmonicSynth.notNil) {
        ~harmonicSynth.free;
    };

    ~createHarmonicBuses.value;

    ~harmonicSynth = Synth(\harmonicOsc, [
        \gate, 1,
        \numHarmonics, ~numHarmonics,
        \freqBusStart, ~harmonicFreqBusStart,
        \ampBusStart, ~harmonicAmpBusStart,
        \lagTime, ~controlLagTime
    ]);

    "✓ Created phase-locked harmonic synth with % harmonics".format(
        ~numHarmonics
    ).postln;
};

~createNoiseSynth = {
    if (~noiseSynth.notNil) {
        ~noiseSynth.free;
    };

    ~createNoiseBuses.value;

    ~noiseSynth = case
        { ~noiseFilterType == \resonant } {
            Synth(\filteredNoiseResonant, [
                \noiseAmp, ~noiseVolume,
                \gate, 1,
                \numBands, ~numNoiseBands,
                \magBusStart, ~magBusStart,
                \freqBusStart, ~freqBusStart,
                \bandwidthFactor, ~noiseBandwidthFactor,
                \lagTime, ~controlLagTime
            ]);
        }
        { ~noiseFilterType == \bpf } {
            Synth(\filteredNoiseBPF, [
                \noiseAmp, ~noiseVolume,
                \gate, 1,
                \numBands, ~numNoiseBands,
                \magBusStart, ~magBusStart,
                \freqBusStart, ~freqBusStart,
                \rq, ~noiseRQ,
                \lagTime, ~controlLagTime
            ]);
        };

    "✓ Created noise synth (filter: %, bands: %)".format(~noiseFilterType, ~numNoiseBands).postln;
};

// Make sure both synths exist and match the current dataset, creating/recreating as needed
~ensureSynthsReady = {
    if (~csvLoaded != true or: { ~freqHarmonicArrays.isNil }) {
        "⚠️  No CSV loaded. Use Import CSV first.".postln;
        false;
    } {
        if (s.serverRunning.not) {
            "⚠️  Server not running. Boot the server (s.boot) first.".postln;
            false;
        } {
            if (~harmonicSynth.isNil
                or: { ~harmonicFreqBuses.isNil }
                or: { ~harmonicFreqBuses.size != ~numHarmonics })
            {
                ~createHarmonicSynths.value;
            };
            if (~noiseSynth.isNil
                or: { ~noiseFreqBuses.isNil }
                or: { ~noiseFreqBuses.size != ~numNoiseBands })
            {
                ~createNoiseSynth.value;
            };
            true;
        };
    };
};

// Update smoothing time on live synths
~setControlLagTime = { |seconds|
    ~controlLagTime = seconds.max(0.0);
    if (~harmonicSynth.notNil) { ~harmonicSynth.set(\lagTime, ~controlLagTime) };
    if (~noiseSynth.notNil)    { ~noiseSynth.set(\lagTime, ~controlLagTime) };
};

~updateHarmonicSynths = { |frameIndex|
    if (~harmonicSynth.notNil and: {frameIndex < ~displayFrames}) {
        // Compute per-frame bounce anchor once, outside the partial loop
        var bounceAnchor = if (~bounceRunning == true) { ~frameAnchorFor.value(frameIndex) } { nil };

        ~numHarmonics.do { |harmonicIndex|
            var freq, amp;

            freq = ~rescaledFreqArrays[harmonicIndex][frameIndex];
            amp = ~ampHarmonicArrays[harmonicIndex][frameIndex];

            if (freq.isNil or: { freq.isNaN or: { freq <= 0 } }) { freq = ~harmonicBottom.max(20) };
            freq = freq.clip(20, 20000);
            if (~bounceRunning == true) {
                // Log-frequency stretch around per-frame anchor
                // f_out = c * (f/c)^s  — upper partials rise, lower fall, anchor unchanged
                var c = bounceAnchor;
                freq = (c * ((freq / c) ** (~bounceStretchScaler ? 1.0))).clip(20, 20000);
            };
            if (amp.isNil or: { amp.isNaN or: { amp < 0 } }) { amp = 0 };

            amp = amp * ~harmonicVolume * (~harmonicGain ? 1.0) * (~conductorGate ? 1.0);

            ~harmonicFreqBuses[harmonicIndex].set(freq);
            ~harmonicAmpBuses[harmonicIndex].set(amp);
        };
    };
};

~updateNoiseSynth = { |frameIndex|
    if (~noiseSynth.notNil and: {frameIndex < ~displayFrames}) {
        // Same per-frame anchor as harmonics so noise tracks the partial spread
        var bounceAnchor = if (~bounceRunning == true) { ~frameAnchorFor.value(frameIndex) } { nil };

        ~numNoiseBands.do { |i|
            var freq, mag, scaledMag;

            freq = ~rescaledNoiseFreqArrays[i][frameIndex];
            mag = ~scaledNoiseMagArrays[i][frameIndex];

            if (freq.isNil or: { freq.isNaN or: { freq <= 0 } }) {
                freq = 100;
            };
            freq = freq.clip(20, 20000);
            if (~bounceRunning == true) {
                var c = bounceAnchor;
                freq = (c * ((freq / c) ** (~bounceStretchScaler ? 1.0))).clip(20, 20000);
            };

            if (mag.isNil or: { mag.isNaN or: { mag < 0 } }) {
                mag = 0;
            };

            scaledMag = mag * ~noiseVolume * 10 * (~conductorGate ? 1.0);

            ~noiseMagBuses[i].set(scaledMag);
            ~noiseFreqBuses[i].set(freq);
        };
    };
};

~startSonification = {
    if (~ensureSynthsReady.value) {
        if (~sonificationTask.notNil) {
            ~sonificationTask.stop;
        };

        // Re-open envelopes in case the synths were previously silenced
        if (~harmonicSynth.notNil) { ~harmonicSynth.set(\gate, 1) };
        if (~noiseSynth.notNil)    { ~noiseSynth.set(\gate, 1) };

        ~currentFrame = 0;
        ~sonificationRunning = true;

        ~sonificationTask = Task({
            while { ~sonificationRunning } {
                ~updateHarmonicSynths.value(~currentFrame);
                ~updateNoiseSynth.value(~currentFrame);

                if (~unifiedUserView.notNil) {
                    { ~unifiedUserView.refresh }.defer;
                };

                ~currentFrame = (~currentFrame + 1) % ~displayFrames;

                (1.0 / ~sonificationRate).wait;
            };
        });

        ~sonificationTask.start;
        "▶️  Sonification started at % Hz".format(~sonificationRate).postln;
    };
};

~stopSonification = {
    ~sonificationRunning = false;
    if (~sonificationTask.notNil) {
        ~sonificationTask.stop;
        ~sonificationTask = nil;
    };

    if (~harmonicSynth.notNil) {
        ~harmonicSynth.set(\gate, 0);
    };

    if (~noiseSynth.notNil) {
        ~noiseSynth.set(\gate, 0);
    };

    "⏹️  Sonification stopped.".postln;
};

"✅ Sonification system loaded.".postln;

// ========================================
// BLOCK 4.5: Conductor-driven stepping (OSC)
// ========================================

~ensureSynthsForConductor = {
    ~ensureSynthsReady.value;
};

~conductorSetSegment = { |typeInt, blockNum, dur, currentTime, cycleLen|
    var frame, now, startTime, norm, startFrame, frameCount, maxFrame;
    cycleLen = cycleLen ? (~cycleLength ? 1.0);
    ~cycleLength = cycleLen.max(0.0001);

    now = SystemClock.seconds;
    startTime = now - currentTime;
    ~cycleStartTime = startTime;

    norm = (currentTime / ~cycleLength).clip(0.0, 1.0);
    startFrame = (~playStartFrame ? 0).asInteger.max(0);
    frameCount = (~playFrameCount ? ~displayFrames).asInteger.max(1);
    maxFrame = (~displayFrames - 1).max(0);

    frame = (startFrame + (norm * frameCount).floor.asInteger).clip(0, maxFrame);

    ~conductorGate = if (typeInt.asInteger == 1) { 1.0 } { 0.0 };

    ~updateHarmonicSynths.value(frame);
    ~updateNoiseSynth.value(frame);
};

~conductorFrameAtTime = { |t|
    var norm, startFrame, frameCount, maxFrame;
    norm = (t / (~cycleLength ? 1.0)).wrap(0.0, 1.0);
    startFrame = (~playStartFrame ? 0).asInteger.max(0);
    frameCount = (~playFrameCount ? ~displayFrames).asInteger.max(1);
    maxFrame = (~displayFrames - 1).max(0);
    (startFrame + (norm * frameCount).floor.asInteger).clip(0, maxFrame)
};

~updateConductorPlayheadGUI = { |frame, t|
    var frameTxt;
    frameTxt = "Playhead: frame % / % | t: % / % s | range: [%..%]".format(
        frame, (~displayFrames - 1).max(0),
        t.round(0.001), (~cycleLength ? 1.0).round(0.001),
        (~playStartFrame ? 0).asInteger,
        ((~playStartFrame ? 0).asInteger + ((~playFrameCount ? ~displayFrames).asInteger.max(1) - 1)).max(0)
    );
    {
        if (~playheadText.notNil) { ~playheadText.string = frameTxt };
    }.defer;
};

~startConductorPlayback = {
    if (~conductorTask.notNil) { ~conductorTask.stop };
    ~conductorRunning = true;
    ~cycleStartTime = SystemClock.seconds;
    ~ensureSynthsForConductor.value;

    ~conductorTask = Task({
        var dt, now, t, frame;
        dt = (1.0 / (~conductorUpdateHz ? 30).max(1)).clip(0.005, 0.2);
        while { ~conductorRunning } {
            now = SystemClock.seconds;
            t = (now - (~cycleStartTime ? now)).wrap(0.0, (~cycleLength ? 1.0).max(0.0001));
            frame = ~conductorFrameAtTime.value(t);

            ~currentFrame = frame;
            ~updateHarmonicSynths.value(frame);
            ~updateNoiseSynth.value(frame);
            ~updateConductorPlayheadGUI.value(frame, t);

            if (~unifiedUserView.notNil) {
                { ~unifiedUserView.refresh }.defer;
            };

            dt.wait;
        };
    });
    ~conductorTask.start;
};

~stopConductorPlayback = {
    ~conductorRunning = false;
    if (~conductorTask.notNil) {
        ~conductorTask.stop;
        ~conductorTask = nil;
    };
    ~conductorGate = 0.0;
};

// ========================================
// BLOCK 4.6: Bouncing as a timed Spectral Stretch scaler
// ========================================
// Animates a multiplicative stretch scaler around the current Spectral Stretch
// factor. Effective stretch = ~masterStretchFactor * ~bounceStretchScaler.
// Scaler oscillates between [~bounceScaleMin, ~bounceScaleMax] (e.g. 0.5x..2.0x)
// at ~bounceSpeed Hz, optionally re-randomized at ~bounceJitterRate Hz, and
// auto-stops after ~bounceDuration seconds.

~bounceTask = nil;
~bounceRunning = false;
~bounceBaseStretch = 1.0;
~bounceStretchScaler = 1.0;
~bounceSpeed = 1.5;            // Hz of LFO sweep
~bounceJitterRate = 0.0;       // Hz of param jitter (0 = steady LFO)
~bounceScaleMin = 0.5;         // Lower bound of stretch scaler (x)
~bounceScaleMax = 2.0;         // Upper bound of stretch scaler (x)
~bounceDuration = 4.0;         // Seconds of bouncing before auto-stop
~bounceSpeedMin = 0.1;
~bounceSpeedMax = 30.0;
~bounceScaleHardMin = 0.25;
~bounceScaleHardMax = 4.0;
~bounceUpdateHz = 60;
~bounceGuiHz = 4;

~setBounceParams = { |speed, jitterRate, scaleMin, scaleMax, duration|
    if (speed.notNil)      { ~bounceSpeed = speed.asFloat.clip(~bounceSpeedMin, ~bounceSpeedMax) };
    if (jitterRate.notNil) { ~bounceJitterRate = jitterRate.asFloat.max(0.0) };
    if (scaleMin.notNil)   { ~bounceScaleMin = scaleMin.asFloat.clip(~bounceScaleHardMin, ~bounceScaleHardMax) };
    if (scaleMax.notNil)   { ~bounceScaleMax = scaleMax.asFloat.clip(~bounceScaleHardMin, ~bounceScaleHardMax) };
    if (~bounceScaleMin > ~bounceScaleMax) {
        // Swap to keep ordering sensible
        var tmp = ~bounceScaleMin;
        ~bounceScaleMin = ~bounceScaleMax;
        ~bounceScaleMax = tmp;
    };
    if (duration.notNil)   { ~bounceDuration = duration.asFloat.max(0.05) };
};

~startBouncing = { |speed, jitterRate, scaleMin, scaleMax, duration|
    ~setBounceParams.value(speed, jitterRate, scaleMin, scaleMax, duration);

    if (~bounceTask.notNil) { ~bounceTask.stop; ~bounceTask = nil };
    ~bounceBaseStretch = ~masterStretchFactor ? 1.0;
    ~bounceStretchScaler = 1.0;
    ~bounceRunning = true;

    ~bounceTask = Task({
        var t = 0.0;
        var dt = 1.0 / ~bounceUpdateHz.max(1);
        var phase = 0.0;
        var curSpeed = ~bounceSpeed;
        var curMin = ~bounceScaleMin;
        var curMax = ~bounceScaleMax;
        var jitterAccum = 0.0;
        var guiAccum = 0.0;
        var guiInterval = 1.0 / ~bounceGuiHz.max(1);
        var logMid, logAmp, lfo;

        while { ~bounceRunning and: { t < (~bounceDuration ? 0) } } {
            // Re-roll varying speed/range at "jitterRate" Hz for an evolving feel
            if (~bounceJitterRate > 0.0) {
                jitterAccum = jitterAccum + dt;
                if (jitterAccum >= (1.0 / ~bounceJitterRate.max(0.0001))) {
                    jitterAccum = 0.0;
                    curSpeed = rrand(
                        ~bounceSpeedMin,
                        ~bounceSpeed.max(~bounceSpeedMin + 0.01)
                    );
                    curMin = rrand(~bounceScaleMin, 1.0.min(~bounceScaleMax));
                    curMax = rrand(1.0.max(~bounceScaleMin), ~bounceScaleMax);
                };
            } {
                curSpeed = ~bounceSpeed;
                curMin = ~bounceScaleMin;
                curMax = ~bounceScaleMax;
            };

            // Log-interpolate so 0.5x..2.0x feels symmetric around 1.0x
            logMid = (log(curMin.max(0.001)) + log(curMax.max(0.001))) * 0.5;
            logAmp = (log(curMax.max(0.001)) - log(curMin.max(0.001))) * 0.5;

            phase = (phase + (2pi * curSpeed * dt)) % (2pi);
            lfo = sin(phase);
            ~bounceStretchScaler = (logMid + (logAmp * lfo)).exp.clip(~bounceScaleHardMin, ~bounceScaleHardMax);

            ~updateHarmonicSynths.value(~currentFrame ? 0);
            ~updateNoiseSynth.value(~currentFrame ? 0);

            if (~debugBounce == true) {
                ~debugLogBouncePartials.value("bounceTask", ~currentFrame, ~bounceStretchScaler);
            };

            guiAccum = guiAccum + dt;
            if (guiAccum >= guiInterval) {
                guiAccum = 0.0;
                if (~masterDisplay.notNil) {
                    {
                        ~masterDisplay.string_("Pitch: % steps (%-TET) | Stretch: %x | Bounce: %x | Mode: % | t %/%s".format(
                            ~masterPitchSteps.round(0.01), ~tetSize,
                            ~masterStretchFactor.round(0.01),
                            ~bounceStretchScaler.round(0.01),
                            (~stretchAnchorMode ? \centerPartial),
                            t.round(0.1), ~bounceDuration.round(0.1)
                        ));
                    }.defer;
                };
            };

            t = t + dt;
            dt.wait;
        };

        // Auto-stop when duration elapses
        if (~bounceRunning) {
            { ~stopBouncing.value }.defer(0);
        };
    });
    ~bounceTask.start;

    "🏀 Bouncing started: speed=% Hz, jitter=% Hz, scale=%x..%x, duration=%s (base stretch=%)".format(
        ~bounceSpeed.round(0.01), ~bounceJitterRate.round(0.01),
        ~bounceScaleMin.round(0.01), ~bounceScaleMax.round(0.01),
        ~bounceDuration.round(0.1),
        ~bounceBaseStretch.round(0.01)
    ).postln;

    if (~debugBounce == true) {
        ~debugBounceLastPost = 0.0;
        ~debugLogBouncePartials.value("bounceStart", ~currentFrame, 1.0);
    };
};

~stopBouncing = {
    ~bounceRunning = false;
    if (~bounceTask.notNil) {
        ~bounceTask.stop;
        ~bounceTask = nil;
    };
    ~bounceStretchScaler = 1.0;
    ~updateHarmonicSynths.value(~currentFrame ? 0);
    ~updateNoiseSynth.value(~currentFrame ? 0);
    if (~updateUnifiedVisualization.notNil) {
        { ~updateUnifiedVisualization.value }.defer;
    };
    "⏹️  Bouncing stopped (scaler restored to 1.0x; base stretch=%x)".format(
        ~bounceBaseStretch.round(0.01)
    ).postln;
};

"✅ Bouncing effect loaded (timed Spectral Stretch scaler).".postln;

// ========================================
// BLOCK 4.7: OSC API (sent by rhythm_base_osc.scd)
// ========================================

OSCdef(\unifiedStart, { |msg|
    var dummy;
    dummy = msg;
    ~useConductorClock = true;
    if (~sonificationTask.notNil) { ~stopSonification.value };
    ~startConductorPlayback.value;
    "✓ Unified: START (conductor clock)".postln;
}, "/unified/start");

OSCdef(\unifiedStop, { |msg|
    var dummy;
    dummy = msg;
    ~stopConductorPlayback.value;
    ~stopSonification.value;
    "✓ Unified: STOP".postln;
}, "/unified/stop");

OSCdef(\unifiedPitch, { |msg|
    var steps, tet;
    steps = msg[1] ? 0.0;
    tet = msg[2];
    if (tet.notNil) { ~tetSize = tet.asInteger.max(1) };
    ~rescaleUnifiedBySteps.value(steps.asFloat);
}, "/unified/pitch");

OSCdef(\unifiedStretch, { |msg|
    var stretch, anchor;
    stretch = msg[1] ? 1.0;
    anchor = msg[2];
    if (anchor.notNil) { anchor = anchor.asFloat };
    ~rescaleUnifiedByStretch.value(stretch.asFloat.max(0.0001), anchor);
}, "/unified/stretch");

OSCdef(\unifiedCycleLength, { |msg|
    var cycleLen;
    cycleLen = msg[1] ? 1.0;
    ~cycleLength = cycleLen.asFloat.max(0.0001);
}, "/unified/cycle_length");

OSCdef(\unifiedPlayRange, { |msg|
    var startFrame, frameCount;
    startFrame = msg[1] ? 0;
    frameCount = msg[2] ? (~displayFrames ? 1);
    ~playStartFrame = startFrame.asInteger.max(0);
    ~playFrameCount = frameCount.asInteger.max(1);
}, "/unified/play_range");

OSCdef(\unifiedSegment, { |msg|
    var typeInt, blockNum, dur, currentTime, cycleLen;
    typeInt = msg[1] ? 0;
    blockNum = msg[2] ? 0;
    dur = msg[3] ? 0.0;
    currentTime = msg[4] ? 0.0;
    cycleLen = msg[5] ? (~cycleLength ? 1.0);
    if (~useConductorClock) {
        ~conductorSetSegment.value(typeInt, blockNum, dur, currentTime, cycleLen);
    };
}, "/unified/segment");

OSCdef(\unifiedBounceStart, { |msg|
    // /unified/bounce/start speed jitterRate scaleMin scaleMax duration
    var speed, jitterRate, scaleMin, scaleMax, duration;
    speed      = msg[1];
    jitterRate = msg[2];
    scaleMin   = msg[3];
    scaleMax   = msg[4];
    duration   = msg[5];
    ~startBouncing.value(speed, jitterRate, scaleMin, scaleMax, duration);
}, "/unified/bounce/start");

OSCdef(\unifiedBounceStop, { |msg|
    var dummy;
    dummy = msg;
    ~stopBouncing.value;
}, "/unified/bounce/stop");

OSCdef(\unifiedBounceParams, { |msg|
    var speed, jitterRate, scaleMin, scaleMax, duration;
    speed      = msg[1];
    jitterRate = msg[2];
    scaleMin   = msg[3];
    scaleMax   = msg[4];
    duration   = msg[5];
    ~setBounceParams.value(speed, jitterRate, scaleMin, scaleMax, duration);
}, "/unified/bounce/params");

// ========================================
// BLOCK 5: Unified Visualization
// ========================================

~createUnifiedVisualization = {
    if (~csvLoaded != true) {
        "⚠️  Visualization needs a loaded CSV. Use Import CSV first.".postln;
    } {
        {
            var w, unifiedView, updateVisualization, harmonicColors, noiseColor;
            var plotWidth, plotHeight, margin, totalWidth, totalHeight;

            if (~unifiedWindow.notNil) {
                ~unifiedWindow.close;
                ~unifiedWindow = nil;
            };

            plotWidth = 1000;
            plotHeight = 700;
            margin = 20;
            totalWidth = plotWidth + (margin * 2);
            totalHeight = plotHeight + 220;

            harmonicColors = Array.fill(~numHarmonics, { |i|
                Color.hsv((i / ~numHarmonics) * 0.6, 0.9, 0.9)
            });
            noiseColor = Color.red(0.8, 0.5);

            w = Window("Unified Harmonic + Noise Visualization",
                Rect(50, 50, totalWidth, totalHeight)).front;

            StaticText(w, Rect(0, margin, totalWidth, 30))
                .string_("Harmonics (vectors) + Noise Bands (spectral envelope) | %-TET Mode".format(~tetSize))
                .font_(Font.default.size_(16).bold_(true))
                .align_(\center);

            ~unifiedRangeText = StaticText(w, Rect(0, margin + 35, totalWidth, 40))
                .string_("Pitch: % steps | Stretch: %x | Mode: %\nHarmonics: %-% Hz | Noise: %-% Hz".format(
                    ~masterPitchSteps.round(0.01), ~masterStretchFactor.round(0.01),
                    (~stretchAnchorMode ? \centerPartial),
                    ~harmonicBottom.round(0.1), ~harmonicTop.round(0.1),
                    ~noiseFreqBottom.round(0.1), ~noiseFreqTop.round(0.1)
                ))
                .font_(Font.default.size_(11))
                .align_(\center);

            unifiedView = UserView(w, Rect(margin, margin + 80, plotWidth, plotHeight));
            unifiedView.background_(Color.black);
            ~unifiedUserView = unifiedView;

            unifiedView.drawFunc_({
                var originX, originY, timeStep, freq, amp, mag, x, y;
                var normalizedAmp, vectorLength, vectorAngle, vectorX, vectorY;
                var clampedFreq;

                timeStep = plotWidth / ~displayFrames;

                Pen.strokeColor_(Color.gray(0.3));
                Pen.width_(1);

                (~displayFrames + 1).do { |t|
                    x = t * timeStep;
                    Pen.moveTo(Point(x, 0));
                    Pen.lineTo(Point(x, plotHeight));
                    Pen.stroke;
                };

                [20, 50, 100, 200, 500, 1000, 2000, 4000, 8000, 16000].do { |freqValue|
                    y = plotHeight - ((freqValue - ~displayBottom) / (~displayTop - ~displayBottom) * plotHeight);
                    if (y >= 0 and: { y <= plotHeight }) {
                        Pen.moveTo(Point(0, y));
                        Pen.lineTo(Point(plotWidth, y));
                        Pen.stroke;
                    };
                };

                ~displayFrames.do { |t|
                    originX = t * timeStep;

                    ~numNoiseBands.do { |b|
                        freq = ~rescaledNoiseFreqArrays[b][t];
                        mag = ~scaledNoiseMagArrays[b][t];

                        if (freq.notNil and: { mag.notNil and: { freq.isNaN.not and: { mag.isNaN.not } } }) {
                            clampedFreq = freq.clip(~displayBottom, ~displayTop);
                            originY = plotHeight - ((clampedFreq - ~displayBottom) /
                                (~displayTop - ~displayBottom) * plotHeight);

                            normalizedAmp = (mag / (~noiseMagMax.max(0.0001))).clip(0, 1);
                            normalizedAmp = normalizedAmp.sqrt;

                            Pen.fillColor_(Color.red(0.9, normalizedAmp.clip(0.1, 1)));
                            vectorLength = (normalizedAmp * 40 + 2).min(50);

                            if (originY.isNaN.not and: { vectorLength.isNaN.not }) {
                                Pen.width_(3);
                                Pen.moveTo(Point(originX, originY));
                                Pen.lineTo(Point(originX, originY - vectorLength));
                                Pen.stroke;
                                Pen.fillOval(Rect(originX - 2, originY - 2, 4, 4));
                            };
                        };
                    };
                };

                ~numHarmonics.do { |h|
                    Pen.strokeColor_(harmonicColors[h]);
                    Pen.width_(2);

                    ~displayFrames.do { |t|
                        freq = ~rescaledFreqArrays[h][t];
                        amp = ~ampHarmonicArrays[h][t];

                        if (freq.notNil and: { amp.notNil }) {
                            originX = t * timeStep;
                            clampedFreq = freq.clip(~displayBottom, ~displayTop);
                            originY = plotHeight - ((clampedFreq - ~displayBottom) /
                                (~displayTop - ~displayBottom) * plotHeight);

                            normalizedAmp = (amp - ~harmonicAmpMin) /
                                (~harmonicAmpMax - ~harmonicAmpMin).max(0.0001);
                            vectorLength = normalizedAmp * 30 * 0.3;
                            vectorAngle = (h / ~numHarmonics) * 2pi;

                            vectorX = originX + (vectorLength * cos(vectorAngle));
                            vectorY = originY + (vectorLength * sin(vectorAngle));

                            Pen.moveTo(Point(originX, originY));
                            Pen.lineTo(Point(vectorX, vectorY));
                            Pen.stroke;

                            Pen.moveTo(Point(vectorX, vectorY));
                            Pen.lineTo(Point(
                                vectorX + (3 * cos(vectorAngle + (3pi/4))),
                                vectorY + (3 * sin(vectorAngle + (3pi/4)))
                            ));
                            Pen.moveTo(Point(vectorX, vectorY));
                            Pen.lineTo(Point(
                                vectorX + (3 * cos(vectorAngle - (3pi/4))),
                                vectorY + (3 * sin(vectorAngle - (3pi/4)))
                            ));
                            Pen.stroke;
                        };
                    };
                };

                Pen.strokeColor_(Color.white);
                [20, 50, 100, 200, 500, 1000, 2000, 4000, 8000, 16000].do { |freqValue|
                    y = plotHeight - ((freqValue - ~displayBottom) / (~displayTop - ~displayBottom) * plotHeight);
                    if (y >= 0 and: { y <= plotHeight }) {
                        Pen.stringAtPoint(
                            if (freqValue >= 1000) {
                                (freqValue / 1000).asString ++ "k"
                            } {
                                freqValue.asString
                            },
                            Point(5, y - 5),
                            Font.default.size_(9),
                            Color.white
                        );
                    };
                };

                if (~displayFrames.notNil and: { ~currentFrame.notNil }) {
                    var currFrame, playheadX;
                    currFrame = (~currentFrame % ~displayFrames);
                    playheadX = currFrame * timeStep;
                    Pen.strokeColor_(Color.red);
                    Pen.width_(2);
                    Pen.moveTo(Point(playheadX, 0));
                    Pen.lineTo(Point(playheadX, plotHeight));
                    Pen.stroke;
                };
            });

            updateVisualization = {
                ~unifiedRangeText.string_("Pitch: % steps (%-TET) | Stretch: %x | Mode: %\nHarmonics: %-% Hz | Noise: %-% Hz".format(
                    ~masterPitchSteps.round(0.01), ~tetSize,
                    ~masterStretchFactor.round(0.01),
                    (~stretchAnchorMode ? \centerPartial),
                    ~harmonicBottom.round(0.1), ~harmonicTop.round(0.1),
                    ~noiseFreqBottom.round(0.1), ~noiseFreqTop.round(0.1)
                ));
                unifiedView.refresh;
            };

            ~updateUnifiedVisualization = updateVisualization;

            StaticText(w, Rect(0, margin + 80 + plotHeight + 10, totalWidth, 50))
                .string_("🎵 Harmonics (colored vectors) | 🔊 Noise (red bars)\n%-TET: Each pitch step = 2^(1/%) = % ratio".format(
                    ~tetSize, ~tetSize, (2 ** (1/~tetSize)).round(0.0001)
                ))
                .font_(Font.default.size_(11))
                .align_(\center);

            Button(w, Rect((totalWidth - 320) / 2, totalHeight - 60, 150, 30))
                .states_([["Refresh View", Color.black, Color.green(0.7)]])
                .action_({ updateVisualization.value });

            Button(w, Rect((totalWidth - 320) / 2 + 170, totalHeight - 60, 150, 30))
                .states_([["Reset All", Color.black, Color.gray(0.8)]])
                .action_({
                    ~resetUnified.value;
                    updateVisualization.value;
                });

            w.onClose_({
                ~unifiedWindow = nil;
                ~updateUnifiedVisualization = nil;
                ~unifiedUserView = nil;
            });

            ~unifiedWindow = w;

            "✅ Unified visualization created.".postln;
        }.defer;
    };
};

// ========================================
// BLOCK 6: Unified Control Panel
// ========================================

~createUnifiedControlPanel = {
    {
        var w, margin, rowH, spacing, slidersWidth, totalHeight, y;
        var masterPitchSlider, masterStretchSlider, anchorSlider;
        var harmonicVolumeSlider, harmonicGainSlider, noiseVolumeSlider, noiseScaleSlider, rateSlider;
        var lagSlider;
        var tetSizeField;
        var startFrameBox, frameCountBox, updateHzBox;
        var bounceSpeedSlider, bounceJitterSlider, bounceScaleMinSlider, bounceScaleMaxSlider, bounceDurationSlider;
        var updateDisplay;
        var csvPathLabel;
        var refreshAfterLoad;

        if (~controlWindow.notNil) {
            ~controlWindow.close;
            ~controlWindow = nil;
        };

        margin = 15;
        rowH = 35;
        spacing = 10;
        slidersWidth = 520;
        totalHeight = 1240;

        w = Window("Unified Controller (%-TET)".format(~tetSize),
            Rect(1100, 50, slidersWidth + (margin*2), totalHeight)).front;
        w.alwaysOnTop_(false);

        y = margin;

        refreshAfterLoad = {
            if (csvPathLabel.notNil) {
                csvPathLabel.string_(
                    if (~csvPathOverride.notNil) {
                        "CSV: " ++ ~csvPathOverride.basename
                    } { "CSV: (none loaded)" }
                );
            };
            if (~updateUnifiedVisualization.notNil) {
                ~updateUnifiedVisualization.value;
            };
            // Recreate synths if server is up so playback uses the new dataset
            if (s.serverRunning and: { ~csvLoaded == true }) {
                if (~harmonicSynth.notNil
                    or: { ~harmonicFreqBuses.notNil and: { ~harmonicFreqBuses.size != ~numHarmonics } })
                {
                    ~createHarmonicSynths.value;
                };
                if (~noiseSynth.notNil
                    or: { ~noiseFreqBuses.notNil and: { ~noiseFreqBuses.size != ~numNoiseBands } })
                {
                    ~createNoiseSynth.value;
                };
            };
        };

        // === FILE IMPORT ===
        StaticText(w, Rect(margin, y, slidersWidth, 25))
            .string_("═══ DATA FILE ═══")
            .font_(Font.default.size_(12).bold_(true))
            .align_(\center);
        y = y + 30;

        Button(w, Rect(margin, y, 160, rowH))
            .states_([["📂 Import CSV...", Color.black, Color.new255(180, 220, 255)]])
            .action_({
                Dialog.openPanel({ |path|
                    var ok;
                    if (~sonificationRunning == true) { ~stopSonification.value };
                    if (~conductorRunning == true) { ~stopConductorPlayback.value };
                    if (~bounceRunning == true) { ~stopBouncing.value };
                    ok = ~loadUnifiedCsv.value(path);
                    if (ok) {
                        if (~unifiedWindow.notNil) {
                            { ~unifiedWindow.close }.defer;
                        };
                        ~createUnifiedVisualization.value;
                        refreshAfterLoad.value;
                    };
                }, {
                    "Import CSV: cancelled".postln;
                });
            });

        csvPathLabel = StaticText(w, Rect(margin + 170, y + 8, slidersWidth - 170, 22))
            .string_(
                if (~csvPathOverride.notNil) {
                    "CSV: " ++ ~csvPathOverride.basename
                } { "CSV: (none loaded)" }
            )
            .font_(Font.default.size_(9));

        y = y + rowH + spacing + 5;

        // === TET CONFIGURATION ===
        StaticText(w, Rect(margin, y, slidersWidth, 25))
            .string_("═══ TEMPERAMENT CONFIGURATION ═══")
            .font_(Font.default.size_(12).bold_(true))
            .align_(\center);
        y = y + 30;

        StaticText(w, Rect(margin, y, 180, 20))
            .string_("TET Size (divisions/octave):")
            .font_(Font.default.size_(10));

        tetSizeField = NumberBox(w, Rect(margin + 185, y, 60, 22))
            .value_(~tetSize)
            .decimals_(0)
            .clipLo_(1)
            .clipHi_(1200)
            .action_({ |nb|
                ~tetSize = nb.value.asInteger;
                "🎵 TET size changed to: % (1 step = 2^(1/%) = % ratio)".format(
                    ~tetSize, ~tetSize, (2 ** (1/~tetSize)).round(0.00001)
                ).postln;
                w.name_("Unified Controller (%-TET)".format(~tetSize));
                if (~csvLoaded == true) {
                    ~rescaleUnifiedBySteps.value(~masterPitchSteps);
                    if (~updateUnifiedVisualization.notNil) {
                        ~updateUnifiedVisualization.value;
                    };
                };
            });

        StaticText(w, Rect(margin + 255, y, 200, 20))
            .string_("(12=semitones, 24=quarter, 53=Turkish)")
            .font_(Font.default.size_(9))
            .stringColor_(Color.gray(0.5));
        y = y + 35;

        // === UNIFIED MASTER CONTROLS ===
        StaticText(w, Rect(margin, y, slidersWidth, 25))
            .string_("═══ UNIFIED MASTER CONTROLS ═══")
            .font_(Font.default.size_(12).bold_(true))
            .align_(\center);
        y = y + 30;

        ~masterDisplay = StaticText(w, Rect(margin, y, slidersWidth, 25))
            .string_("Pitch: % steps | Stretch: %x | Mode: % | Manual: % Hz".format(
                (~masterPitchSteps ? 0).round(0.01),
                (~masterStretchFactor ? 1.0).round(0.01),
                (~stretchAnchorMode ? \centerPartial),
                (~stretchAnchorFreq ? 100).round(0.1)
            ))
            .font_(Font.default.size_(10))
            .align_(\center);
        y = y + 30;

        masterPitchSlider = EZSlider(w, Rect(margin, y, slidersWidth, rowH),
            "Master Pitch (steps)",
            ControlSpec(-48, 48, \lin, 0.01, 0),
            { |ez|
                ~rescaleUnifiedBySteps.value(ez.value);
                updateDisplay.value;
                if (~updateUnifiedVisualization.notNil) {
                    ~updateUnifiedVisualization.value;
                };
            },
            initVal: 0
        );
        y = y + rowH + spacing;

        StaticText(w, Rect(margin, y, 80, 20))
            .string_("Quick pitch:")
            .font_(Font.default.size_(9));

        [-12, -7, -5, 0, 5, 7, 12].do { |steps, i|
            var label = case
                { steps == 0 } { "0" }
                { steps == -12 } { "-8va" }
                { steps == 12 } { "+8va" }
                { steps == -7 } { "-P5" }
                { steps == 7 } { "+P5" }
                { steps == -5 } { "-P4" }
                { steps == 5 } { "+P4" };

            Button(w, Rect(margin + 85 + (i * 60), y, 55, 22))
                .states_([[label, Color.black, Color.gray(0.75)]])
                .action_({
                    masterPitchSlider.value_(steps);
                    ~rescaleUnifiedBySteps.value(steps);
                    updateDisplay.value;
                    if (~updateUnifiedVisualization.notNil) {
                        ~updateUnifiedVisualization.value;
                    };
                });
        };
        y = y + 30;

        masterStretchSlider = EZSlider(w, Rect(margin, y, slidersWidth, rowH),
            "Spectral Stretch",
            ControlSpec(0.25, 4.0, \exp, 0.01, 1.0),
            { |ez|
                ~rescaleUnifiedByStretch.value(ez.value, nil);
                updateDisplay.value;
                if (~updateUnifiedVisualization.notNil) {
                    ~updateUnifiedVisualization.value;
                };
            },
            initVal: 1.0
        );
        y = y + rowH + spacing;

        StaticText(w, Rect(margin, y, 80, 20))
            .string_("Quick stretch:")
            .font_(Font.default.size_(9));

        [0.5, 0.75, 1.0, 1.25, 1.5, 2.0].do { |factor, i|
            Button(w, Rect(margin + 85 + (i * 70), y, 65, 22))
                .states_([["%x".format(factor), Color.black, Color.gray(0.75)]])
                .action_({
                    masterStretchSlider.value_(factor);
                    ~rescaleUnifiedByStretch.value(factor, nil);
                    updateDisplay.value;
                    if (~updateUnifiedVisualization.notNil) {
                        ~updateUnifiedVisualization.value;
                    };
                });
        };
        y = y + 30;

        // === ANCHOR MODE ===
        StaticText(w, Rect(margin, y, 130, 20))
            .string_("Anchor mode:")
            .font_(Font.default.size_(10));

        [[\centerPartial, "Center Partial"], [\fixedF0, "Fixed f0"], [\manualHz, "Manual Hz"]].do { |pair, i|
            var sym = pair[0], lbl = pair[1];
            Button(w, Rect(margin + 135 + (i * 130), y, 125, 22))
                .states_([[lbl, Color.black, Color.gray(0.72)]])
                .action_({
                    ~stretchAnchorMode = sym;
                    ~refreshUnifiedTransform.value;
                    updateDisplay.value;
                    if (~updateUnifiedVisualization.notNil) { ~updateUnifiedVisualization.value };
                    "Anchor mode: %".format(sym).postln;
                });
        };
        y = y + 28;

        anchorSlider = EZSlider(w, Rect(margin, y, slidersWidth, rowH),
            "Manual Anchor Hz  (switches mode to Manual Hz)",
            ControlSpec(20, 2000, \exp, 1, (~stretchAnchorFreq ? 100).clip(20, 2000)),
            { |ez|
                ~stretchAnchorMode = \manualHz;
                ~stretchAnchorFreq = ez.value;
                ~rescaleUnifiedByStretch.value(~masterStretchFactor, ez.value);
                updateDisplay.value;
                if (~updateUnifiedVisualization.notNil) {
                    ~updateUnifiedVisualization.value;
                };
            },
            initVal: (~stretchAnchorFreq ? 100).clip(20, 2000)
        );
        y = y + rowH + spacing + 10;

        // === VOLUME & MIX ===
        StaticText(w, Rect(margin, y, slidersWidth, 25))
            .string_("═══ VOLUME & MIX ═══")
            .font_(Font.default.size_(12).bold_(true))
            .align_(\center);
        y = y + 30;

        harmonicVolumeSlider = EZSlider(w, Rect(margin, y, slidersWidth, rowH),
            "Harmonic Volume",
            ControlSpec(0.0, 1.0, \lin, 0.01, ~harmonicVolume),
            { |ez| ~harmonicVolume = ez.value },
            initVal: ~harmonicVolume
        );
        y = y + rowH + spacing;

        harmonicGainSlider = EZSlider(w, Rect(margin, y, slidersWidth, rowH),
            "Harmonic Gain (partial boost)",
            ControlSpec(0.1, 200.0, \exp, 0.1, ~harmonicGain),
            { |ez| ~harmonicGain = ez.value },
            initVal: ~harmonicGain
        );
        y = y + rowH + spacing;

        noiseVolumeSlider = EZSlider(w, Rect(margin, y, slidersWidth, rowH),
            "Noise Volume",
            ControlSpec(0.0, 1.0, \lin, 0.01, ~noiseVolume),
            { |ez|
                ~noiseVolume = ez.value;
                if (~noiseSynth.notNil) {
                    ~noiseSynth.set(\noiseAmp, ~noiseVolume);
                };
            },
            initVal: ~noiseVolume
        );
        y = y + rowH + spacing;

        noiseScaleSlider = EZSlider(w, Rect(margin, y, slidersWidth, rowH),
            "Noise Magnitude Scale",
            ControlSpec(0.01, 100, \exp, 0.01, ~noiseScale ? 1.0),
            { |ez|
                ~scaleNoiseMagnitudes.value(ez.value);
                if (~updateUnifiedVisualization.notNil) {
                    ~updateUnifiedVisualization.value;
                };
            },
            initVal: ~noiseScale ? 1.0
        );
        y = y + rowH + spacing;

        lagSlider = EZSlider(w, Rect(margin, y, slidersWidth, rowH),
            "Control Smoothing (s)",
            ControlSpec(0.0, 0.5, \lin, 0.001, ~controlLagTime),
            { |ez| ~setControlLagTime.value(ez.value) },
            initVal: ~controlLagTime
        );
        y = y + rowH + spacing + 10;

        // === CONDUCTOR FRAME READING ===
        StaticText(w, Rect(margin, y, slidersWidth, 25))
            .string_("═══ CONDUCTOR FRAME READING ═══")
            .font_(Font.default.size_(12).bold_(true))
            .align_(\center);
        y = y + 30;

        StaticText(w, Rect(margin, y, 140, 20))
            .string_("Start Frame:")
            .font_(Font.default.size_(10));
        startFrameBox = NumberBox(w, Rect(margin + 145, y, 80, 22))
            .value_(~playStartFrame)
            .decimals_(0)
            .clipLo_(0)
            .action_({ |nb| ~playStartFrame = nb.value.asInteger.max(0) });

        StaticText(w, Rect(margin + 240, y, 140, 20))
            .string_("Frame Count:")
            .font_(Font.default.size_(10));
        frameCountBox = NumberBox(w, Rect(margin + 385, y, 80, 22))
            .value_(~playFrameCount)
            .decimals_(0)
            .clipLo_(1)
            .action_({ |nb| ~playFrameCount = nb.value.asInteger.max(1) });

        StaticText(w, Rect(margin + 480, y, 70, 20))
            .string_("UpdateHz:")
            .font_(Font.default.size_(10));
        updateHzBox = NumberBox(w, Rect(margin + 555, y, 60, 22))
            .value_(~conductorUpdateHz)
            .decimals_(0)
            .clipLo_(1)
            .clipHi_(240)
            .action_({ |nb| ~conductorUpdateHz = nb.value.asInteger.clip(1, 240) });

        y = y + 30;

        ~playheadText = StaticText(w, Rect(margin, y, slidersWidth, 18))
            .string_("Playhead: (stopped)")
            .font_(Font.default.size_(9))
            .align_(\center);
        y = y + 22 + 10;

        // === SONIFICATION ===
        StaticText(w, Rect(margin, y, slidersWidth, 25))
            .string_("═══ SONIFICATION ═══")
            .font_(Font.default.size_(12).bold_(true))
            .align_(\center);
        y = y + 30;

        rateSlider = EZSlider(w, Rect(margin, y, slidersWidth, rowH),
            "Playback Rate (Hz)",
            ControlSpec(0.1, 50, \exp, 0.1, ~sonificationRate),
            { |ez| ~sonificationRate = ez.value },
            initVal: ~sonificationRate
        );
        y = y + rowH + spacing;

        Button(w, Rect(margin, y, (slidersWidth/2) - 5, rowH))
            .states_([["▶️ Start", Color.black, Color.green(0.7)]])
            .action_({
                if (~csvLoaded != true) {
                    "⚠️  Import a CSV before starting playback.".postln;
                } {
                    ~startSonification.value;
                };
            });

        Button(w, Rect(margin + (slidersWidth/2) + 5, y, (slidersWidth/2) - 5, rowH))
            .states_([["⏹️ Stop", Color.black, Color.red(0.7)]])
            .action_({ ~stopSonification.value });
        y = y + rowH + spacing + 10;

        // === BOUNCING (timed Spectral Stretch scaler) ===
        StaticText(w, Rect(margin, y, slidersWidth, 25))
            .string_("═══ BOUNCING (Spectral Stretch scaler) ═══")
            .font_(Font.default.size_(12).bold_(true))
            .align_(\center);
        y = y + 30;

        bounceScaleMinSlider = EZSlider(w, Rect(margin, y, slidersWidth, rowH),
            "Bounce Scale Min (x)",
            ControlSpec(~bounceScaleHardMin, 1.0, \exp, 0.01, ~bounceScaleMin),
            { |ez|
                ~setBounceParams.value(nil, nil, ez.value, nil, nil);
            },
            initVal: ~bounceScaleMin
        );
        y = y + rowH + spacing;

        bounceScaleMaxSlider = EZSlider(w, Rect(margin, y, slidersWidth, rowH),
            "Bounce Scale Max (x)",
            ControlSpec(1.0, ~bounceScaleHardMax, \exp, 0.01, ~bounceScaleMax),
            { |ez|
                ~setBounceParams.value(nil, nil, nil, ez.value, nil);
            },
            initVal: ~bounceScaleMax
        );
        y = y + rowH + spacing;

        bounceSpeedSlider = EZSlider(w, Rect(margin, y, slidersWidth, rowH),
            "Bounce Speed (Hz)",
            ControlSpec(~bounceSpeedMin, ~bounceSpeedMax, \exp, 0.01, ~bounceSpeed),
            { |ez|
                ~setBounceParams.value(ez.value, nil, nil, nil, nil);
            },
            initVal: ~bounceSpeed
        );
        y = y + rowH + spacing;

        bounceJitterSlider = EZSlider(w, Rect(margin, y, slidersWidth, rowH),
            "Bounce Jitter Rate (Hz, 0=steady)",
            ControlSpec(0, 20, \lin, 0.01, ~bounceJitterRate),
            { |ez|
                ~setBounceParams.value(nil, ez.value, nil, nil, nil);
            },
            initVal: ~bounceJitterRate
        );
        y = y + rowH + spacing;

        bounceDurationSlider = EZSlider(w, Rect(margin, y, slidersWidth, rowH),
            "Bounce Duration (s)",
            ControlSpec(0.1, 30.0, \exp, 0.1, ~bounceDuration),
            { |ez|
                ~setBounceParams.value(nil, nil, nil, nil, ez.value);
            },
            initVal: ~bounceDuration
        );
        y = y + rowH + spacing;

        Button(w, Rect(margin, y, (slidersWidth/2) - 5, rowH))
            .states_([["🏀 Start Timed Stretch Bounce", Color.black, Color.new255(255, 140, 0)]])
            .action_({
                if (~csvLoaded != true) {
                    "⚠️  Import a CSV before bouncing.".postln;
                } {
                    if (~ensureSynthsReady.value) {
                        ~startBouncing.value(
                            ~bounceSpeed,
                            ~bounceJitterRate,
                            ~bounceScaleMin,
                            ~bounceScaleMax,
                            ~bounceDuration
                        );
                    };
                };
            });

        Button(w, Rect(margin + (slidersWidth/2) + 5, y, (slidersWidth/2) - 5, rowH))
            .states_([["⏹️ Cancel Bounce", Color.black, Color.red(0.6)]])
            .action_({
                ~stopBouncing.value;
                updateDisplay.value;
            });
        y = y + rowH + spacing + 10;

        // === RESET ===
        Button(w, Rect(margin, y, slidersWidth, 35))
            .states_([["🔄 RESET ALL TO ORIGINAL", Color.white, Color.blue(0.7)]])
            .action_({
                if (~bounceRunning == true) { ~stopBouncing.value };
                if (~csvLoaded == true) {
                    ~resetUnified.value;
                    masterPitchSlider.value_(0);
                    masterStretchSlider.value_(1.0);
                    anchorSlider.value_((~originalHarmonicBottom ? 100).clip(20, 2000));
                    harmonicGainSlider.value_(~harmonicGain);
                    noiseScaleSlider.value_(1.0);
                    updateDisplay.value;
                    if (~updateUnifiedVisualization.notNil) {
                        ~updateUnifiedVisualization.value;
                    };
                };
            });
        y = y + 45;

        Button(w, Rect(margin, y, slidersWidth, 30))
            .states_([["Open Visualization", Color.black, Color.green(0.6)]])
            .action_({
                if (~unifiedWindow.notNil) {
                    ~unifiedWindow.front;
                } {
                    if (~csvLoaded == true) {
                        ~createUnifiedVisualization.value;
                    } {
                        "Import a CSV first.".postln;
                    };
                };
            });

        updateDisplay = {
            ~masterDisplay.string_("Pitch: % steps (%-TET) | Stretch: %x | Mode: % | Manual: % Hz".format(
                (~masterPitchSteps ? 0).round(0.01), ~tetSize,
                (~masterStretchFactor ? 1.0).round(0.01),
                (~stretchAnchorMode ? \centerPartial),
                (~stretchAnchorFreq ? 100).round(0.1)
            ));
        };

        w.onClose_({
            ~controlWindow = nil;
            if (~bounceRunning == true) { ~stopBouncing.value };
            ~stopSonification.value;
        });

        ~controlWindow = w;

        "✅ Unified control panel created.".postln;
    }.defer;
};

// ========================================
// BLOCK 7: Bring it all online
// ========================================

// Pick initial CSV: ~csvPathOverride if set, otherwise look for known defaults.
{
    var initialPath = ~csvPathOverride;
    if (initialPath.notNil and: { File.exists(initialPath).not }) {
        "⚠️  ~csvPathOverride does not exist: %".format(initialPath).postln;
        initialPath = nil;
    };
    if (initialPath.isNil) {
        initialPath = thisProcess.nowExecutingPath.dirname +/+ "../examples/chunk_02_sample_f50.csv";
    };
    if (File.exists(initialPath).not) {
        initialPath = thisProcess.nowExecutingPath.dirname +/+ "examples/chunk_02_sample_f50.csv";
    };
    if (File.exists(initialPath)) {
        ~loadUnifiedCsv.value(initialPath);
    } {
        "ℹ️  No default CSV found. Use Import CSV in the control panel.".postln;
    };
}.value;

~createUnifiedControlPanel.value;
if (~csvLoaded == true) {
    ~createUnifiedVisualization.value;
};

"═══════════════════════════════════════════════════".postln;
"✅ HARMONIC + NOISE UNIFIED CONTROLLER LOADED".postln;
"═══════════════════════════════════════════════════".postln;
"TET Size: % (1 step = % ratio)".format(~tetSize, (2 ** (1/~tetSize)).round(0.00001)).postln;
"".postln;
"USAGE:".postln;
"  1. Click 'Import CSV...' if no default CSV was found.".postln;
"  2. Use Master Pitch slider to transpose (in %-TET steps)".format(~tetSize).postln;
"  3. Use Spectral Stretch to expand/compress spectrum".postln;
"  4. Click 'Start' to sonify (synths auto-initialize).".postln;
"  5. Adjust Control Smoothing if partials/noise sound abrupt.".postln;
"".postln;
"QUICK REFERENCE:".postln;
"  ~csvPathOverride = \"/path/to/unified.csv\";  // Set before running file".postln;
"  ~tetSize = 12;".postln;
"  ~rescaleUnifiedBySteps.value(7);".postln;
"  ~rescaleUnifiedByStretch.value(1.5);          // stretch around current anchor mode".postln;
"  ~startBouncing.value(speed, jitterRate, scaleMin, scaleMax, duration);".postln;
"  ~resetUnified.value;".postln;
"".postln;
"ANCHOR MODES (log-frequency scaling):".postln;
"  ~stretchAnchorMode = \\centerPartial; ~refreshUnifiedTransform.value;".postln;
"    => middle partial fixed; lower fall, upper rise symmetrically in pitch".postln;
"  ~stretchAnchorMode = \\fixedF0; ~refreshUnifiedTransform.value;".postln;
"    => partial 0 (fundamental) fixed; overtones spread in ratio space".postln;
"  ~stretchAnchorMode = \\manualHz; ~stretchAnchorFreq = 200; ~refreshUnifiedTransform.value;".postln;
"    => fixed Hz point (legacy behaviour)".postln;
"".postln;
"DEBUG (Post window):".postln;
"  ~debugStretch = true;              // log src -> pitch -> stretch per partial".postln;
"  ~debugBounce = true;               // log rescaled -> bus during bounce (throttled)".postln;
"  ~debugStretchFrame = 0; ~debugStretchMaxPartials = 10;".postln;
"  ~debugVerifyAnchorMode.value(0);   // one-shot anchor + bounce check for frame 0".postln;
"═══════════════════════════════════════════════════".postln;
)

// ===== CLEANUP =====
// Run this when done
(
if (~sonificationTask.notNil) { ~sonificationTask.stop; ~sonificationTask = nil };
if (~conductorTask.notNil)    { ~conductorTask.stop;    ~conductorTask = nil };
~bounceRunning = false;
~bounceStretchScaler = 1.0;
if (~bounceTask.notNil) { ~bounceTask.stop; ~bounceTask = nil };

if (~harmonicSynth.notNil) { ~harmonicSynth.free; ~harmonicSynth = nil };
if (~noiseSynth.notNil)    { ~noiseSynth.free;    ~noiseSynth = nil };

if (~harmonicFreqBuses.notNil) { ~harmonicFreqBuses.do(_.free); ~harmonicFreqBuses = nil };
if (~harmonicAmpBuses.notNil)  { ~harmonicAmpBuses.do(_.free);  ~harmonicAmpBuses = nil };
if (~noiseMagBuses.notNil)     { ~noiseMagBuses.do(_.free);     ~noiseMagBuses = nil };
if (~noiseFreqBuses.notNil)    { ~noiseFreqBuses.do(_.free);    ~noiseFreqBuses = nil };

if (~unifiedWindow.notNil) { ~unifiedWindow.close; ~unifiedWindow = nil };
if (~controlWindow.notNil) { ~controlWindow.close; ~controlWindow = nil };

~updateUnifiedVisualization = nil;
~unifiedUserView = nil;
~unifiedRangeText = nil;
~masterDisplay = nil;
~playheadText = nil;

[
    \unifiedStart, \unifiedStop, \unifiedPitch, \unifiedStretch,
    \unifiedCycleLength, \unifiedPlayRange, \unifiedSegment,
    \unifiedBounceStart, \unifiedBounceStop, \unifiedBounceParams
].do { |key|
    if (OSCdef(key).notNil) { OSCdef(key).free };
};

"✅ Cleanup complete.".postln;
)
