// ===== HARMONIC + NOISE UNIFIED CONTROLLER =====
// Single-block unified system with master pitch/stretch controls
// Configurable TET (tone equal temperament) for microtonal support
// All harmonics and noise bands move in parallel
(
// ========================================
// CONFIGURATION
// ========================================
var csvPath, file, line, rawData;
var harmonicData, noiseBandData;
var freqHarmonicArrays, ampHarmonicArrays;
var noiseFreqArrays, noiseMagArrays;
var allFreqValues, allAmpValues, allNoiseMagValues, allNoiseFreqValues;
var updateRescaledRanges;

// TET Configuration - User can change this value
// 12 = standard Western, 24 = quarter-tones, 31 = 31-TET, 53 = Turkish/Arabic, etc.
~tetSize = 12;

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

// ========================================
// BLOCK 1: Load and organize unified CSV data
// ========================================

csvPath = thisProcess.nowExecutingPath.dirname +/+ "../examples/chunk_02_sample_f50.csv";
if (File.exists(csvPath).not) {
    csvPath = thisProcess.nowExecutingPath.dirname +/+ "examples/chunk_02_sample_f50.csv";
};

if (File.exists(csvPath).not) {
    "❌ CSV file not found. Please ensure unified CSV exists.".postln;
    "Expected format: frame_index,f0_hz,component_type,component_index,frequency,value".postln;
} {
    "📂 Loading unified harmonic+noise data from: %".format(csvPath).postln;
    "🎵 TET Size: % (change ~tetSize variable to adjust)".format(~tetSize).postln;

    file = File(csvPath, "r");
    rawData = [];
    harmonicData = [];
    noiseBandData = [];
    ~frameRate = nil;
    ~sampleRate = nil;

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
            // Try multiple methods to clean the string
            componentType = parts[2];
            componentType = componentType.replace(" ", "");  // Remove spaces
            componentType = componentType.replace("\t", ""); // Remove tabs
            componentType = componentType.replace("\n", ""); // Remove newlines
            componentType = componentType.replace("\r", ""); // Remove carriage returns
            
            componentIndex = parts[3].asInteger;
            frequency = parts[4].asFloat;
            value = parts[5].asFloat;

            // Debug first few lines to verify parsing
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

    // Initialize arrays for harmonics
    freqHarmonicArrays = Array.fill(~numHarmonics, { Array.newClear(~displayFrames) });
    ampHarmonicArrays = Array.fill(~numHarmonics, { Array.newClear(~displayFrames) });

    // Initialize arrays for noise bands
    noiseFreqArrays = Array.fill(~numNoiseBands, { Array.newClear(~displayFrames) });
    noiseMagArrays = Array.fill(~numNoiseBands, { Array.newClear(~displayFrames) });

    // Organize harmonic data by component and time frame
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

    // Organize noise band data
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

    // Store in global variables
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

    // ========================================
    // UNIFIED CONTROL PARAMETERS
    // ========================================
    ~masterPitchSteps = 0;        // Pitch shift in TET steps (e.g., semitones for 12-TET)
    ~masterStretchFactor = 1.0;   // Spectral stretch factor
    ~stretchAnchorFreq = ~originalHarmonicBottom; // Anchor point for stretching

    // Fixed display range for visualization
    ~displayBottom = 20;
    ~displayTop = 16000;

    "✓ Harmonic freq range: % Hz to % Hz".format(
        ~harmonicBottom.round(0.1), ~harmonicTop.round(0.1)
    ).postln;
    "✓ Noise band freq range: % Hz to % Hz".format(
        ~noiseFreqBottom.round(0.1), ~noiseFreqTop.round(0.1)
    ).postln;

    // Helper: update displayed range vars from rescaled arrays (used by UI/visualization)
    updateRescaledRanges = {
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

    // ========================================
    // BLOCK 2: SynthDefs
    // ========================================

    SynthDef(\harmonicOsc, {
        arg gate = 1, numHarmonics = 60, freqBusStart = 0, ampBusStart = 100, out = 0;
        var phasor, phase, freqs, amps, sigs, env, pans;
        var maxHarmonics = 512;

        // Single phasor running at 1 Hz (0 to 2pi ramp per second)
        // This provides a common phase reference that all oscillators share
        phasor = Phasor.ar(0, 1.0 / SampleRate.ir, 0, 1) * 2pi;
        
        // Read frequency and amplitude arrays from control buses
        freqs = In.kr(freqBusStart, maxHarmonics);
        amps = In.kr(ampBusStart, maxHarmonics);
        
        // Create phase-locked sine oscillators
        // All oscillators share the same phase offset (phasor)
        // but each runs at its own frequency
        sigs = SinOsc.ar(freqs, phasor, amps);
        
        // Apply panning based on harmonic index
        pans = Array.fill(maxHarmonics, { |i| 
            (i / (numHarmonics - 1).max(1)) * 2 - 1 
        });
        
        // Apply envelope
        env = EnvGen.kr(Env.asr(0.1, 1, 0.1), gate, doneAction: 0);
        
        // Mix all harmonics with panning and envelope
        sigs = Mix.fill(maxHarmonics, { |i|
            var active = (i < numHarmonics);
            Pan2.ar(sigs[i] * active * env * 0.1, pans[i])
        });

        Out.ar(out, sigs);
    }).add;

    SynthDef(\filteredNoiseResonant, {
        arg gate = 1, noiseAmp = 0.3, numBands = 65, magBusStart = 100, freqBusStart = 200,
            bandwidthFactor = 10.0, out = 0;
        var noise, filtered, env, filterBank, freq, mag, bandwidth, sr;
        var maxBands = 512;

        noise = WhiteNoise.ar(noiseAmp);
        sr = SampleRate.ir;

        filterBank = Mix.fill(maxBands, { |i|
            var magBusNum, freqBusNum, active, sig;

            magBusNum = magBusStart + i;
            freqBusNum = freqBusStart + i;

            freq = In.kr(freqBusNum);
            mag = In.kr(magBusNum);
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
            rq = 0.5, out = 0;
        var noise, filtered, env, filterBank, sr;
        var maxBands = 512;

        noise = WhiteNoise.ar(noiseAmp);
        sr = SampleRate.ir;

        filterBank = Mix.fill(maxBands, { |i|
            var magBusNum, freqBusNum, freq, mag, active, sig;

            magBusNum = magBusStart + i;
            freqBusNum = freqBusStart + i;

            freq = In.kr(freqBusNum);
            mag = In.kr(magBusNum);

            sig = BPF.ar(noise, freq.clip(50, sr / 2.2), rq);
            active = (i < numBands) * (freq > 50) * (freq < (sr / 2.2));
            sig * mag * active * 4;
        });

        env = EnvGen.kr(Env.asr(0.01, 1, 0.1), gate, doneAction: 0);
        filtered = filterBank * env;

        Out.ar(out, filtered ! 2);
    }).add;

    "✅ SynthDefs loaded.".postln;

    // ========================================
    // BLOCK 3: Rescaling Functions (Individual)  (kept for compatibility)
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

    // ========================================
    // BLOCK 3.5: UNIFIED RESCALING FUNCTIONS
    // ========================================

    // Convert TET steps to frequency ratio
    // For 12-TET: 1 step = 1 semitone = 2^(1/12)
    // For 24-TET: 1 step = 1 quarter-tone = 2^(1/24)
    // For any TET: 1 step = 2^(1/tetSize)
    ~stepsToRatio = { |steps, tetSize|
        2 ** (steps / tetSize)
    };

    // Set which arrays should be transformed by pitch/stretch (mapping can override these)
    ~setSpectralSources = { |harmonicFreqArrays, noiseFreqArrays|
        ~harmonicSourceFreqArrays = harmonicFreqArrays ? ~freqHarmonicArrays;
        ~noiseSourceFreqArrays = noiseFreqArrays ? ~noiseFreqArrays;
        ~refreshUnifiedTransform.value;
    };

    // Apply pitch ratio + stretch factor directly to each frequency point (mapping-safe)
    ~applyUnifiedTransform = { |ratio, stretchFactor, anchorFreq|
        var stretchFromAnchor;
        var harmSrc, noiseSrc;

        stretchFromAnchor = { |freq|
            var pitched, dist;
            pitched = freq * ratio;
            dist = pitched - anchorFreq;
            (anchorFreq + (dist * stretchFactor)).clip(20, 20000)
        };

        harmSrc = ~harmonicSourceFreqArrays ? ~freqHarmonicArrays;
        noiseSrc = ~noiseSourceFreqArrays ? ~noiseFreqArrays;

        ~rescaledFreqArrays = harmSrc.collect { |harmonicArray|
            harmonicArray.collect { |freq|
                if (freq.notNil and: { freq.isNaN.not and: { freq > 0 } }) {
                    stretchFromAnchor.value(freq)
                } {
                    nil
                }
            }
        };

        ~rescaledNoiseFreqArrays = noiseSrc.collect { |bandArray|
            bandArray.collect { |freq|
                if (freq.notNil and: { freq.isNaN.not and: { freq > 0 } }) {
                    stretchFromAnchor.value(freq)
                } {
                    nil
                }
            }
        };

        updateRescaledRanges.value;
    };

    ~refreshUnifiedTransform = {
        var ratio;
        ratio = ~stepsToRatio.value(~masterPitchSteps, ~tetSize);
        ~applyUnifiedTransform.value(ratio, ~masterStretchFactor, ~stretchAnchorFreq);
        if (~updateUnifiedVisualization.notNil) {
            ~updateUnifiedVisualization.value;
        };
    };

    // UNIFIED PITCH SHIFT (in TET steps)
    // Shifts both harmonics and noise by the same musical interval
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
    // Expands/compresses both harmonics and noise around anchor frequency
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
        ~stretchAnchorFreq = ~originalHarmonicBottom;
        ~noiseScale = 1.0;
        ~scaleNoiseMagnitudes.value(1.0);
        ~refreshUnifiedTransform.value;

        "✓ Reset to original values".postln;
    };

    // Initialize rescaled arrays
    ~harmonicSourceFreqArrays = ~freqHarmonicArrays;
    ~noiseSourceFreqArrays = ~noiseFreqArrays;
    ~refreshUnifiedTransform.value;
    ~scaledNoiseMagArrays = ~noiseMagArrays.deepCopy;

    "✅ Unified rescaling functions loaded (%-TET mode).".format(~tetSize).postln;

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

        // Create control buses for frequencies and amplitudes
        ~createHarmonicBuses.value;

        // Create single synth with control buses
        ~harmonicSynth = Synth(\harmonicOsc, [
            \gate, 1,
            \numHarmonics, ~numHarmonics,
            \freqBusStart, ~harmonicFreqBusStart,
            \ampBusStart, ~harmonicAmpBusStart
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
                    \bandwidthFactor, ~noiseBandwidthFactor
                ]);
            }
            { ~noiseFilterType == \bpf } {
                Synth(\filteredNoiseBPF, [
                    \noiseAmp, ~noiseVolume,
                    \gate, 1,
                    \numBands, ~numNoiseBands,
                    \magBusStart, ~magBusStart,
                    \freqBusStart, ~freqBusStart,
                    \rq, ~noiseRQ
                ]);
            };

        "✓ Created noise synth (filter: %, bands: %)".format(~noiseFilterType, ~numNoiseBands).postln;
    };

    ~updateHarmonicSynths = { |frameIndex|
        if (~harmonicSynth.notNil and: {frameIndex < ~displayFrames}) {
            ~numHarmonics.do { |harmonicIndex|
                var freq, amp;

                freq = ~rescaledFreqArrays[harmonicIndex][frameIndex];
                amp = ~ampHarmonicArrays[harmonicIndex][frameIndex];

                if (freq.isNil) { freq = ~harmonicBottom };
                if (amp.isNil) { amp = 0 };

                amp = amp * ~harmonicVolume * (~conductorGate ? 1.0);

                // Write to control buses
                ~harmonicFreqBuses[harmonicIndex].set(freq);
                ~harmonicAmpBuses[harmonicIndex].set(amp);
            };
        };
    };

    ~updateNoiseSynth = { |frameIndex|
        if (~noiseSynth.notNil and: {frameIndex < ~displayFrames}) {
            ~numNoiseBands.do { |i|
                var freq, mag, scaledMag;

                freq = ~rescaledNoiseFreqArrays[i][frameIndex];
                mag = ~scaledNoiseMagArrays[i][frameIndex];

                if (freq.isNil or: { freq.isNaN or: { freq <= 0 } }) { 
                    freq = 100;
                };
                freq = freq.clip(20, 20000);
                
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
        if (~sonificationTask.notNil) {
            ~sonificationTask.stop;
        };

        ~currentFrame = 0;
        ~sonificationRunning = true;

        ~sonificationTask = Task({
            while { ~sonificationRunning } {
                ~updateHarmonicSynths.value(~currentFrame);
                ~updateNoiseSynth.value(~currentFrame);
                
                // Refresh visualization to show playhead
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
        if (s.serverRunning.not) {
            "⚠️  Server not running. Please boot server (s.boot) before conductor start.".postln;
        };
        if (~harmonicSynth.isNil) { ~createHarmonicSynths.value };
        if (~noiseSynth.isNil) { ~createNoiseSynth.value };
    };

    ~conductorSetSegment = { |typeInt, blockNum, dur, currentTime, cycleLen|
        var frame, now, startTime, norm, startFrame, frameCount, maxFrame;
        cycleLen = cycleLen ? (~cycleLength ? 1.0);
        ~cycleLength = cycleLen.max(0.0001);

        // Resync local cycle start time so the continuous playhead stays aligned
        now = SystemClock.seconds;
        startTime = now - currentTime;
        ~cycleStartTime = startTime;

        // Compute frame index within the selected play range (startFrame..startFrame+frameCount)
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
                
                // Refresh visualization to show playhead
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

    // OSC API (sent by rhythm_base_osc.scd)
    OSCdef(\unifiedStart, { |msg|
        var dummy;
        dummy = msg; // keep var section strict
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

    // ========================================
    // BLOCK 5: Unified Visualization
    // ========================================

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

        // Title - centered
        StaticText(w, Rect(0, margin, totalWidth, 30))
            .string_("Harmonics (vectors) + Noise Bands (spectral envelope) | %-TET Mode".format(~tetSize))
            .font_(Font.default.size_(16).bold_(true))
            .align_(\center);

        // Status text - centered, multi-line for clarity
        ~unifiedRangeText = StaticText(w, Rect(0, margin + 35, totalWidth, 40))
            .string_("Pitch: % steps | Stretch: %x | Anchor: % Hz\nHarmonics: %-% Hz | Noise: %-% Hz".format(
                ~masterPitchSteps.round(0.01), ~masterStretchFactor.round(0.01), ~stretchAnchorFreq.round(0.1),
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

            // Draw grid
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

            // Draw noise bands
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

            // Draw harmonic vectors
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

            // Frequency labels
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

            // Draw playhead (current frame)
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
            ~unifiedRangeText.string_("Pitch: % steps (%-TET) | Stretch: %x | Anchor: % Hz\nHarmonics: %-% Hz | Noise: %-% Hz".format(
                ~masterPitchSteps.round(0.01), ~tetSize,
                ~masterStretchFactor.round(0.01), ~stretchAnchorFreq.round(0.1),
                ~harmonicBottom.round(0.1), ~harmonicTop.round(0.1),
                ~noiseFreqBottom.round(0.1), ~noiseFreqTop.round(0.1)
            ));
            unifiedView.refresh;
        };

        ~updateUnifiedVisualization = updateVisualization;

        // Info text - centered
        StaticText(w, Rect(0, margin + 80 + plotHeight + 10, totalWidth, 50))
            .string_("🎵 Harmonics (colored vectors) | 🔊 Noise (red bars)\n%-TET: Each pitch step = 2^(1/%) = % ratio".format(
                ~tetSize, ~tetSize, (2 ** (1/~tetSize)).round(0.0001)
            ))
            .font_(Font.default.size_(11))
            .align_(\center);

        // Quick buttons (centered)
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

    // ========================================
    // BLOCK 6: Unified Control Panel
    // ========================================

    {
        var w, margin, rowH, spacing, slidersWidth, totalHeight, y;
        var masterPitchSlider, masterStretchSlider, anchorSlider;
        var harmonicVolumeSlider, noiseVolumeSlider, noiseScaleSlider, rateSlider;
        var tetSizeField;
        var startFrameBox, frameCountBox, updateHzBox;
        var updateDisplay;

        if (~controlWindow.notNil) {
            ~controlWindow.close;
            ~controlWindow = nil;
        };

        margin = 15;
        rowH = 35;
        spacing = 10;
        slidersWidth = 520;
        totalHeight = 780;

        w = Window("Unified Controller (%-TET)".format(~tetSize),
            Rect(1100, 50, slidersWidth + (margin*2), totalHeight)).front;
        w.alwaysOnTop_(true);

        y = margin;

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
                // Re-apply current pitch to use new TET
                ~rescaleUnifiedBySteps.value(~masterPitchSteps);
                if (~updateUnifiedVisualization.notNil) {
                    ~updateUnifiedVisualization.value;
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
            .string_("Pitch: % steps | Stretch: %x | Anchor: % Hz".format(
                ~masterPitchSteps.round(0.01), ~masterStretchFactor.round(0.01), ~stretchAnchorFreq.round(0.1)
            ))
            .font_(Font.default.size_(10))
            .align_(\center);
        y = y + 30;

        // Master Pitch slider (in TET steps)
        masterPitchSlider = EZSlider(w, Rect(margin, y, slidersWidth, rowH),
            "Master Pitch (steps)",
            ControlSpec(-48, 48, \lin, 0.01, 0), // ±4 octaves in 12-TET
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

        // Quick pitch buttons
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

        // Master Stretch slider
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

        // Quick stretch buttons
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

        // Anchor frequency slider
        anchorSlider = EZSlider(w, Rect(margin, y, slidersWidth, rowH),
            "Stretch Anchor (Hz)",
            ControlSpec(20, 2000, \exp, 1, ~stretchAnchorFreq),
            { |ez|
                ~stretchAnchorFreq = ez.value;
                ~rescaleUnifiedByStretch.value(~masterStretchFactor, ez.value);
                updateDisplay.value;
                if (~updateUnifiedVisualization.notNil) {
                    ~updateUnifiedVisualization.value;
                };
            },
            initVal: ~stretchAnchorFreq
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
            ControlSpec(0.01, 100, \exp, 0.01, ~noiseScale),
            { |ez|
                ~scaleNoiseMagnitudes.value(ez.value);
                if (~updateUnifiedVisualization.notNil) {
                    ~updateUnifiedVisualization.value;
                };
            },
            initVal: ~noiseScale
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

        Button(w, Rect(margin, y, (slidersWidth/2) - 5, rowH))
            .states_([["Init Harmonics", Color.black, Color.yellow(0.7)]])
            .action_({ ~createHarmonicSynths.value });

        Button(w, Rect(margin + (slidersWidth/2) + 5, y, (slidersWidth/2) - 5, rowH))
            .states_([["Init Noise", Color.black, Color.yellow(0.7)]])
            .action_({ ~createNoiseSynth.value });
        y = y + rowH + spacing;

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
                if (~harmonicSynth.isNil) {
                    "⚠️  Initialize harmonics first!".postln;
                } {
                    if (~noiseSynth.isNil) {
                        "⚠️  Initialize noise first!".postln;
                    } {
                        ~startSonification.value;
                    };
                };
            });

        Button(w, Rect(margin + (slidersWidth/2) + 5, y, (slidersWidth/2) - 5, rowH))
            .states_([["⏹️ Stop", Color.black, Color.red(0.7)]])
            .action_({ ~stopSonification.value });
        y = y + rowH + spacing + 10;

        // === RESET ===
        Button(w, Rect(margin, y, slidersWidth, 35))
            .states_([["🔄 RESET ALL TO ORIGINAL", Color.white, Color.blue(0.7)]])
            .action_({
                ~resetUnified.value;
                masterPitchSlider.value_(0);
                masterStretchSlider.value_(1.0);
                anchorSlider.value_(~originalHarmonicBottom);
                noiseScaleSlider.value_(1.0);
                updateDisplay.value;
                if (~updateUnifiedVisualization.notNil) {
                    ~updateUnifiedVisualization.value;
                };
            });
        y = y + 45;

        Button(w, Rect(margin, y, slidersWidth, 30))
            .states_([["Open Visualization", Color.black, Color.green(0.6)]])
            .action_({
                if (~unifiedWindow.notNil) {
                    ~unifiedWindow.front;
                } {
                    "Re-run this file to recreate visualization".postln;
                };
            });

        // Update display function
        updateDisplay = {
            ~masterDisplay.string_("Pitch: % steps (%-TET) | Stretch: %x | Anchor: % Hz".format(
                ~masterPitchSteps.round(0.01), ~tetSize, ~masterStretchFactor.round(0.01), ~stretchAnchorFreq.round(0.1)
            ));
        };

        w.onClose_({
            ~controlWindow = nil;
            ~stopSonification.value;
        });

        ~controlWindow = w;

        "✅ Unified control panel created.".postln;
    }.defer;

    "═══════════════════════════════════════════════════".postln;
    "✅ HARMONIC + NOISE UNIFIED CONTROLLER LOADED".postln;
    "═══════════════════════════════════════════════════".postln;
    "TET Size: % (1 step = % ratio)".format(~tetSize, (2 ** (1/~tetSize)).round(0.00001)).postln;
    "".postln;
    "USAGE:".postln;
    "  1. Click 'Init Harmonics' and 'Init Noise'".postln;
    "  2. Use Master Pitch slider to transpose (in %-TET steps)".format(~tetSize).postln;
    "  3. Use Spectral Stretch to expand/compress spectrum".postln;
    "  4. Click 'Start' to sonify".postln;
    "".postln;
    "QUICK REFERENCE:".postln;
    "  ~tetSize = 12;  // Change TET division".postln;
    "  ~rescaleUnifiedBySteps.value(7);  // +perfect 5th in 12-TET".postln;
    "  ~rescaleUnifiedByStretch.value(1.5, 200);  // 1.5x stretch around 200Hz".postln;
    "  ~resetUnified.value;  // Reset to original".postln;
    "═══════════════════════════════════════════════════".postln;
};
)

// ===== CLEANUP =====
// Run this when done
(
// Stop all tasks
if (~sonificationTask.notNil) { ~sonificationTask.stop; ~sonificationTask = nil };
if (~conductorTask.notNil) { ~conductorTask.stop; ~conductorTask = nil };

// Free synths
if (~harmonicSynth.notNil) { ~harmonicSynth.free; ~harmonicSynth = nil };
if (~noiseSynth.notNil) { ~noiseSynth.free; ~noiseSynth = nil };

// Free control buses
if (~harmonicFreqBuses.notNil) { ~harmonicFreqBuses.do(_.free); ~harmonicFreqBuses = nil };
if (~harmonicAmpBuses.notNil) { ~harmonicAmpBuses.do(_.free); ~harmonicAmpBuses = nil };
if (~noiseMagBuses.notNil) { ~noiseMagBuses.do(_.free); ~noiseMagBuses = nil };
if (~noiseFreqBuses.notNil) { ~noiseFreqBuses.do(_.free); ~noiseFreqBuses = nil };

// Close windows
if (~unifiedWindow.notNil) { ~unifiedWindow.close; ~unifiedWindow = nil };
if (~controlWindow.notNil) { ~controlWindow.close; ~controlWindow = nil };

// Clear GUI references
~updateUnifiedVisualization = nil;
~unifiedUserView = nil;
~unifiedRangeText = nil;
~masterDisplay = nil;
~playheadText = nil;

// Free OSC responders
OSCdef(\unifiedStart).free;
OSCdef(\unifiedStop).free;
OSCdef(\unifiedPitch).free;
OSCdef(\unifiedStretch).free;
OSCdef(\unifiedCycleLength).free;
OSCdef(\unifiedPlayRange).free;
OSCdef(\unifiedSegment).free;

"✅ Cleanup complete.".postln;
)
