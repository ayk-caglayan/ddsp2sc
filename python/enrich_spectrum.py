"""
Spectral Enrichment for DDSP Envelopes

This module extends DDSP envelope files from 8 kHz bandwidth to full bandwidth (up to 22.05 kHz)
by generating high-frequency content through harmonic synthesis, spectral band replication (SBR),
and shaped noise synthesis.

The output sample rate defaults to 44.1 kHz but can be configured to other rates (48k, 96k, etc.).
"""

import numpy as np
from scipy.interpolate import interp1d
from scipy.signal import butter, filtfilt
import os
import argparse
from pathlib import Path
from typing import Tuple, Dict, Optional


def detect_pitch_content(frequency_envelopes: np.ndarray, 
                        amplitude_envelopes: np.ndarray,
                        stability_threshold: float = 0.05,
                        harmonic_ratio_threshold: float = 0.3) -> np.ndarray:
    """
    Detect pitched vs unpitched content per frame.
    
    Args:
        frequency_envelopes: (T, H) - Frequencies in Hz for H harmonics at T time frames
        amplitude_envelopes: (T, H) - Amplitudes for H harmonics
        stability_threshold: Maximum relative f0 variation for pitched detection (0.05 = 5%)
        harmonic_ratio_threshold: Minimum ratio of harmonic energy for pitched detection
    
    Returns:
        pitched_mask: (T,) boolean array, True for pitched frames
    """
    n_frames = frequency_envelopes.shape[0]
    pitched_mask = np.zeros(n_frames, dtype=bool)
    
    if n_frames == 0 or frequency_envelopes.shape[1] == 0:
        return pitched_mask
    
    # Extract fundamental frequency (first harmonic)
    f0 = frequency_envelopes[:, 0]
    
    # Check f0 stability over small windows
    window_size = min(5, n_frames)
    for i in range(n_frames):
        start = max(0, i - window_size // 2)
        end = min(n_frames, i + window_size // 2 + 1)
        
        f0_window = f0[start:end]
        f0_window = f0_window[f0_window > 0]  # Ignore zero frequencies
        
        if len(f0_window) < 2:
            continue
        
        # Calculate stability (coefficient of variation)
        f0_mean = np.mean(f0_window)
        f0_std = np.std(f0_window)
        
        if f0_mean > 0:
            stability = f0_std / f0_mean
        else:
            stability = 1.0
        
        # Check harmonic distribution (should have energy in multiple harmonics)
        amps = amplitude_envelopes[i, :]
        total_energy = np.sum(amps)
        
        if total_energy > 0:
            # Energy in first 3 harmonics vs rest
            harmonic_energy = np.sum(amps[:min(3, len(amps))])
            harmonic_ratio = harmonic_energy / total_energy
        else:
            harmonic_ratio = 0.0
        
        # Frame is pitched if f0 is stable and has harmonic structure
        if stability < stability_threshold and harmonic_ratio > harmonic_ratio_threshold:
            pitched_mask[i] = True
    
    return pitched_mask


def generate_high_harmonics(freq_env: np.ndarray,
                            amp_env: np.ndarray,
                            pitched_mask: np.ndarray,
                            target_nyquist: float,
                            harmonic_gain: float = 0.5,
                            decay_per_octave_db: float = 6.0) -> Tuple[np.ndarray, np.ndarray]:
    """
    Generate harmonics above 8 kHz for pitched content.
    
    Args:
        freq_env: (T, H) - Original frequency envelopes
        amp_env: (T, H) - Original amplitude envelopes
        pitched_mask: (T,) - Boolean mask for pitched frames
        target_nyquist: Target Nyquist frequency (half of target sample rate)
        harmonic_gain: Overall gain for generated HF harmonics (0.3-0.8)
        decay_per_octave_db: Amplitude decay per octave for higher harmonics
    
    Returns:
        extended_freq_env: (T, H_extended) - Extended frequency envelopes
        extended_amp_env: (T, H_extended) - Extended amplitude envelopes
    """
    n_frames, n_harmonics = freq_env.shape
    hf_threshold = 8000.0  # Generate content above this frequency
    
    # Calculate how many additional harmonics we can fit
    max_freq = np.max(freq_env)
    f0_typical = np.median(freq_env[freq_env[:, 0] > 0, 0]) if np.any(freq_env[:, 0] > 0) else 200.0
    
    # Estimate additional harmonics needed to reach target_nyquist
    max_harmonic_number = int(target_nyquist / f0_typical) if f0_typical > 0 else n_harmonics * 2
    additional_harmonics = max(0, max_harmonic_number - n_harmonics)
    additional_harmonics = min(additional_harmonics, n_harmonics)  # Don't add too many
    
    if additional_harmonics == 0:
        return freq_env.copy(), amp_env.copy()
    
    # Create extended arrays
    extended_freq_env = np.zeros((n_frames, n_harmonics + additional_harmonics), dtype=np.float32)
    extended_amp_env = np.zeros((n_frames, n_harmonics + additional_harmonics), dtype=np.float32)
    
    # Copy original harmonics
    extended_freq_env[:, :n_harmonics] = freq_env
    extended_amp_env[:, :n_harmonics] = amp_env
    
    # Generate additional harmonics for pitched frames
    decay_per_octave = 10 ** (-decay_per_octave_db / 20.0)  # Convert dB to linear
    
    for t in range(n_frames):
        if not pitched_mask[t]:
            continue
        
        f0 = freq_env[t, 0]
        if f0 <= 0:
            continue
        
        # Get amplitude decay pattern from existing harmonics
        existing_amps = amp_env[t, :]
        existing_freqs = freq_env[t, :]
        
        # Estimate amplitude at 8 kHz by interpolation
        valid_idx = existing_amps > 0
        if np.sum(valid_idx) < 2:
            continue
        
        valid_freqs = existing_freqs[valid_idx]
        valid_amps = existing_amps[valid_idx]
        
        # Generate additional harmonics
        for h in range(additional_harmonics):
            harmonic_num = n_harmonics + h + 1
            new_freq = f0 * harmonic_num
            
            # Don't exceed Nyquist
            if new_freq >= target_nyquist * 0.95:  # Leave 5% margin
                break
            
            extended_freq_env[t, n_harmonics + h] = new_freq
            
            # Only generate if above HF threshold
            if new_freq > hf_threshold:
                # Interpolate/extrapolate amplitude based on existing pattern
                if new_freq <= np.max(valid_freqs):
                    # Interpolate
                    new_amp = np.interp(new_freq, valid_freqs, valid_amps)
                else:
                    # Extrapolate with decay
                    last_freq = valid_freqs[-1]
                    last_amp = valid_amps[-1]
                    
                    octaves_above = np.log2(new_freq / last_freq) if last_freq > 0 else 1
                    decay_factor = decay_per_octave ** octaves_above
                    new_amp = last_amp * decay_factor
                
                # Apply harmonic gain
                extended_amp_env[t, n_harmonics + h] = new_amp * harmonic_gain
    
    return extended_freq_env, extended_amp_env


def spectral_band_replication(freq_env: np.ndarray,
                              amp_env: np.ndarray,
                              pitched_mask: np.ndarray,
                              target_nyquist: float,
                              sbr_gain: float = 0.3,
                              source_band: Tuple[float, float] = (3000, 6000),
                              target_band: Tuple[float, float] = (10000, 18000)) -> Tuple[np.ndarray, np.ndarray]:
    """
    Apply spectral band replication for unpitched/transient content.
    
    Copies spectral envelope from source band to target band with attenuation.
    
    Args:
        freq_env: (T, H) - Frequency envelopes
        amp_env: (T, H) - Amplitude envelopes
        pitched_mask: (T,) - Boolean mask (SBR applied to unpitched frames)
        target_nyquist: Target Nyquist frequency
        sbr_gain: Gain for replicated content (-6 to -12 dB, 0.2-0.5 linear)
        source_band: (low, high) frequencies to copy from
        target_band: (low, high) frequencies to map to
    
    Returns:
        sbr_freq_env: (T, H_sbr) - SBR frequency envelopes
        sbr_amp_env: (T, H_sbr) - SBR amplitude envelopes
    """
    n_frames = freq_env.shape[0]
    src_low, src_high = source_band
    tgt_low, tgt_high = target_band
    
    # Ensure target doesn't exceed Nyquist
    tgt_high = min(tgt_high, target_nyquist * 0.95)
    
    if tgt_high <= tgt_low:
        return np.array([]).reshape(n_frames, 0), np.array([]).reshape(n_frames, 0)
    
    # Calculate number of SBR bands (roughly match source band resolution)
    source_bandwidth = src_high - src_low
    target_bandwidth = tgt_high - tgt_low
    
    # Determine how many harmonics fall in source band (for resolution estimate)
    avg_harmonics_in_source = 0
    for t in range(min(10, n_frames)):  # Sample first few frames
        in_source = np.sum((freq_env[t, :] >= src_low) & (freq_env[t, :] <= src_high))
        avg_harmonics_in_source = max(avg_harmonics_in_source, in_source)
    
    n_sbr_bands = max(10, int(avg_harmonics_in_source * target_bandwidth / source_bandwidth))
    n_sbr_bands = min(n_sbr_bands, 50)  # Reasonable limit
    
    sbr_freq_env = np.zeros((n_frames, n_sbr_bands), dtype=np.float32)
    sbr_amp_env = np.zeros((n_frames, n_sbr_bands), dtype=np.float32)
    
    # Create target frequencies (evenly distributed in target band)
    target_freqs = np.linspace(tgt_low, tgt_high, n_sbr_bands)
    
    for t in range(n_frames):
        # Apply SBR mainly to unpitched frames
        if pitched_mask[t]:
            continue
        
        freqs = freq_env[t, :]
        amps = amp_env[t, :]
        
        # Extract source band envelope
        in_source = (freqs >= src_low) & (freqs <= src_high)
        source_freqs = freqs[in_source]
        source_amps = amps[in_source]
        
        if len(source_freqs) < 2:
            continue
        
        # Create smoothed envelope by interpolation
        # Map source frequencies to target frequencies (with transposition)
        for i, tgt_freq in enumerate(target_freqs):
            # Map back to source band to find corresponding amplitude
            # Linear mapping: target_band -> source_band
            ratio = (tgt_freq - tgt_low) / (tgt_high - tgt_low)
            src_freq = src_low + ratio * (src_high - src_low)
            
            # Interpolate amplitude at this frequency
            if src_freq >= source_freqs[0] and src_freq <= source_freqs[-1]:
                interp_amp = np.interp(src_freq, source_freqs, source_amps)
            else:
                # Extrapolate with decay
                if src_freq < source_freqs[0]:
                    interp_amp = source_amps[0]
                else:
                    interp_amp = source_amps[-1] * 0.5  # Decay
            
            sbr_freq_env[t, i] = tgt_freq
            sbr_amp_env[t, i] = interp_amp * sbr_gain
    
    return sbr_freq_env, sbr_amp_env


def extend_noise_bands(noise_mags: np.ndarray,
                      sample_rate_old: int,
                      sample_rate_new: int,
                      noise_hf_gain: float = 0.25,
                      hf_tilt_db: float = -4.0) -> np.ndarray:
    """
    Extend noise magnitude bands from 8 kHz to target Nyquist.
    
    Args:
        noise_mags: (1, T, B) - Original noise magnitudes (B bands up to ~8 kHz)
        sample_rate_old: Original sample rate (typically 16000)
        sample_rate_new: Target sample rate (default 44100)
        noise_hf_gain: Gain for HF noise content (0.1-0.4)
        hf_tilt_db: Spectral tilt in dB per octave for HF content
    
    Returns:
        extended_noise_mags: (1, T, B_extended) - Extended noise magnitudes
    """
    if noise_mags is None or noise_mags.size == 0:
        return noise_mags
    
    _, n_frames, n_bands = noise_mags.shape
    
    nyquist_old = sample_rate_old / 2.0
    nyquist_new = sample_rate_new / 2.0
    
    hf_threshold = 8000.0  # Start extending above this
    
    # Calculate frequency spacing for old and new bands
    freq_per_band_old = nyquist_old / n_bands
    
    # Calculate how many new bands we need
    total_bands_new = int(nyquist_new / freq_per_band_old)
    total_bands_new = max(total_bands_new, n_bands * 2)  # At least double
    total_bands_new = min(total_bands_new, 512)  # Reasonable upper limit
    
    extended_noise_mags = np.zeros((1, n_frames, total_bands_new), dtype=np.float32)
    
    # Copy original bands
    extended_noise_mags[0, :, :n_bands] = noise_mags[0, :, :]
    
    # Generate HF extension
    hf_band_start = int(hf_threshold / freq_per_band_old)
    hf_band_start = min(hf_band_start, n_bands - 1)
    
    # Get reference envelope from upper bands of original (6-8 kHz region)
    ref_band_start = max(0, int(6000 / freq_per_band_old))
    ref_band_end = n_bands
    
    # Calculate tilt factor
    tilt_per_octave = 10 ** (hf_tilt_db / 20.0)
    
    for b in range(n_bands, total_bands_new):
        band_freq = b * freq_per_band_old
        
        if band_freq >= nyquist_new * 0.98:  # Don't go too close to Nyquist
            break
        
        # Calculate tilt based on frequency
        octaves_above = np.log2(band_freq / hf_threshold) if band_freq > hf_threshold else 0
        tilt_factor = (tilt_per_octave ** octaves_above)
        
        # Copy/extrapolate from reference bands with variation
        ref_band_idx = ref_band_start + ((b - n_bands) % (ref_band_end - ref_band_start))
        ref_band_idx = min(ref_band_idx, n_bands - 1)
        
        # Add small random variation for naturalness (temporal variation)
        variation = 0.8 + 0.4 * np.random.rand(n_frames)
        
        extended_noise_mags[0, :, b] = (noise_mags[0, :, ref_band_idx] * 
                                        noise_hf_gain * 
                                        tilt_factor * 
                                        variation)
    
    return extended_noise_mags


def upsample_envelopes(freq_env: np.ndarray,
                      amp_env: np.ndarray,
                      noise_mags: Optional[np.ndarray],
                      sample_rate_old: int,
                      sample_rate_new: int) -> Tuple[np.ndarray, np.ndarray, Optional[np.ndarray]]:
    """
    Upsample time axis of envelopes to new sample rate.
    
    Args:
        freq_env: (T_old, H) - Frequency envelopes
        amp_env: (T_old, H) - Amplitude envelopes
        noise_mags: (1, T_noise_old, B) - Noise magnitudes
        sample_rate_old: Original sample rate
        sample_rate_new: Target sample rate
    
    Returns:
        upsampled_freq_env: (T_new, H)
        upsampled_amp_env: (T_new, H)
        upsampled_noise_mags: (1, T_noise_new, B) or None
    """
    n_frames_old, n_harmonics = freq_env.shape
    
    # Calculate duration and new frame count
    duration = n_frames_old / sample_rate_old
    n_frames_new = int(duration * sample_rate_new)
    
    # Time arrays
    time_old = np.linspace(0, duration, n_frames_old)
    time_new = np.linspace(0, duration, n_frames_new)
    
    # Upsample frequency envelopes (linear interpolation to avoid overshoot)
    upsampled_freq_env = np.zeros((n_frames_new, n_harmonics), dtype=np.float32)
    for h in range(n_harmonics):
        interp_func = interp1d(time_old, freq_env[:, h], kind='linear',
                              bounds_error=False, fill_value='extrapolate')
        upsampled_freq_env[:, h] = interp_func(time_new)
    
    # Upsample amplitude envelopes (cubic for smoothness)
    upsampled_amp_env = np.zeros((n_frames_new, n_harmonics), dtype=np.float32)
    for h in range(n_harmonics):
        # Use cubic only if we have enough points
        kind = 'cubic' if n_frames_old >= 4 else 'linear'
        interp_func = interp1d(time_old, amp_env[:, h], kind=kind,
                              bounds_error=False, fill_value='extrapolate')
        upsampled_amp_env[:, h] = interp_func(time_new)
        # Ensure non-negative
        upsampled_amp_env[:, h] = np.maximum(0, upsampled_amp_env[:, h])
    
    # Upsample noise magnitudes
    upsampled_noise_mags = None
    if noise_mags is not None and noise_mags.size > 0:
        n_noise_frames_old = noise_mags.shape[1]
        n_bands = noise_mags.shape[2]
        
        noise_duration = n_noise_frames_old / sample_rate_old
        n_noise_frames_new = int(noise_duration * sample_rate_new)
        
        time_noise_old = np.linspace(0, noise_duration, n_noise_frames_old)
        time_noise_new = np.linspace(0, noise_duration, n_noise_frames_new)
        
        upsampled_noise_mags = np.zeros((1, n_noise_frames_new, n_bands), dtype=np.float32)
        
        for b in range(n_bands):
            kind = 'cubic' if n_noise_frames_old >= 4 else 'linear'
            interp_func = interp1d(time_noise_old, noise_mags[0, :, b], kind=kind,
                                  bounds_error=False, fill_value='extrapolate')
            upsampled_noise_mags[0, :, b] = interp_func(time_noise_new)
            upsampled_noise_mags[0, :, b] = np.maximum(0, upsampled_noise_mags[0, :, b])
    
    return upsampled_freq_env, upsampled_amp_env, upsampled_noise_mags


def apply_hf_rolloff(freq_env: np.ndarray,
                     amp_env: np.ndarray,
                     rolloff_start_freq: float,
                     nyquist_freq: float) -> np.ndarray:
    """
    Apply gentle high-frequency rolloff to avoid harshness.
    
    Args:
        freq_env: (T, H) - Frequency envelopes
        amp_env: (T, H) - Amplitude envelopes
        rolloff_start_freq: Frequency where rolloff begins (e.g., 18000 Hz)
        nyquist_freq: Nyquist frequency (half of sample rate)
    
    Returns:
        rolled_off_amp_env: (T, H) - Amplitude envelopes with rolloff applied
    """
    rolled_off_amp_env = amp_env.copy()
    
    n_frames, n_harmonics = freq_env.shape
    
    for t in range(n_frames):
        for h in range(n_harmonics):
            freq = freq_env[t, h]
            
            if freq > rolloff_start_freq:
                # Apply smooth rolloff (cosine taper)
                rolloff_range = nyquist_freq - rolloff_start_freq
                if rolloff_range > 0:
                    ratio = (freq - rolloff_start_freq) / rolloff_range
                    ratio = np.clip(ratio, 0, 1)
                    # Cosine taper from 1.0 to 0.0
                    rolloff_factor = 0.5 * (1 + np.cos(ratio * np.pi))
                    rolled_off_amp_env[t, h] *= rolloff_factor
    
    return rolled_off_amp_env


def enrich_envelope(input_path: str,
                   output_path: str,
                   target_sample_rate: int = 44100,
                   harmonic_gain: float = 0.5,
                   sbr_gain: float = 0.3,
                   noise_hf_gain: float = 0.25,
                   decay_per_octave_db: float = 6.0,
                   rolloff_freq: Optional[float] = None,
                   hf_tilt_db: float = -4.0,
                   stability_threshold: float = 0.05,
                   verbose: bool = True) -> Dict[str, np.ndarray]:
    """
    Main function to enrich spectral content of DDSP envelope files.
    
    Args:
        input_path: Path to input .npz envelope file
        output_path: Path to output .npz envelope file
        target_sample_rate: Target sample rate (default 44100 Hz)
        harmonic_gain: Gain for generated HF harmonics (0.3-0.8)
        sbr_gain: Gain for spectral band replication (0.2-0.5)
        noise_hf_gain: Gain for HF noise content (0.1-0.4)
        decay_per_octave_db: Harmonic decay rate in dB per octave
        rolloff_freq: Frequency where gentle rolloff begins (default: 90% of Nyquist)
        hf_tilt_db: Spectral tilt for HF noise in dB per octave
        stability_threshold: Threshold for pitch stability detection
        verbose: Print progress information
    
    Returns:
        Dictionary with enriched envelope data
    """
    if verbose:
        print(f"Loading envelope from: {input_path}")
    
    # Load original envelope data
    data = np.load(input_path)
    envelope_data = {key: data[key] for key in data.keys()}
    
    freq_env = envelope_data['frequency_envelopes']
    amp_env = envelope_data['amplitude_envelopes']
    sample_rate_old = int(envelope_data['sample_rate'])
    noise_mags = envelope_data.get('noise_magnitudes_frames', None)
    
    target_nyquist = target_sample_rate / 2.0
    
    if rolloff_freq is None:
        rolloff_freq = target_nyquist * 0.9  # 90% of Nyquist
    
    if verbose:
        print(f"Original: {freq_env.shape[0]} frames, {freq_env.shape[1]} harmonics, {sample_rate_old} Hz")
        print(f"Target sample rate: {target_sample_rate} Hz (Nyquist: {target_nyquist} Hz)")
    
    # Step 1: Detect pitched vs unpitched content
    if verbose:
        print("Detecting pitched content...")
    pitched_mask = detect_pitch_content(freq_env, amp_env, stability_threshold=stability_threshold)
    pitched_ratio = np.sum(pitched_mask) / len(pitched_mask) if len(pitched_mask) > 0 else 0
    if verbose:
        print(f"  Pitched frames: {np.sum(pitched_mask)}/{len(pitched_mask)} ({pitched_ratio*100:.1f}%)")
    
    # Step 2: Generate high harmonics for pitched content
    if verbose:
        print("Generating high-frequency harmonics...")
    extended_freq_env, extended_amp_env = generate_high_harmonics(
        freq_env, amp_env, pitched_mask, target_nyquist,
        harmonic_gain=harmonic_gain,
        decay_per_octave_db=decay_per_octave_db
    )
    if verbose:
        print(f"  Extended to {extended_freq_env.shape[1]} harmonics")
    
    # Step 3: Apply SBR for unpitched/transient content
    if verbose:
        print("Applying spectral band replication...")
    sbr_freq_env, sbr_amp_env = spectral_band_replication(
        freq_env, amp_env, pitched_mask, target_nyquist,
        sbr_gain=sbr_gain
    )
    if verbose:
        if sbr_freq_env.shape[1] > 0:
            print(f"  Generated {sbr_freq_env.shape[1]} SBR bands")
        else:
            print(f"  No SBR bands generated")
    
    # Combine extended harmonics and SBR content
    if sbr_freq_env.shape[1] > 0:
        combined_freq_env = np.concatenate([extended_freq_env, sbr_freq_env], axis=1)
        combined_amp_env = np.concatenate([extended_amp_env, sbr_amp_env], axis=1)
    else:
        combined_freq_env = extended_freq_env
        combined_amp_env = extended_amp_env
    
    # Step 4: Extend noise bands
    if verbose:
        print("Extending noise bands...")
    extended_noise_mags = extend_noise_bands(
        noise_mags, sample_rate_old, target_sample_rate,
        noise_hf_gain=noise_hf_gain,
        hf_tilt_db=hf_tilt_db
    )
    if verbose and extended_noise_mags is not None:
        print(f"  Extended to {extended_noise_mags.shape[2]} noise bands")
    
    # Step 5: Upsample all envelopes to target sample rate
    if verbose:
        print(f"Upsampling to {target_sample_rate} Hz...")
    upsampled_freq_env, upsampled_amp_env, upsampled_noise_mags = upsample_envelopes(
        combined_freq_env, combined_amp_env, extended_noise_mags,
        sample_rate_old, target_sample_rate
    )
    if verbose:
        print(f"  Upsampled to {upsampled_freq_env.shape[0]} frames")
    
    # Step 6: Apply gentle HF rolloff
    if verbose:
        print(f"Applying rolloff above {rolloff_freq} Hz...")
    upsampled_amp_env = apply_hf_rolloff(
        upsampled_freq_env, upsampled_amp_env,
        rolloff_freq, target_nyquist
    )
    
    # Create output data
    enriched_data = {
        'frequency_envelopes': upsampled_freq_env,
        'amplitude_envelopes': upsampled_amp_env,
        'sample_rate': np.array(target_sample_rate, dtype=np.int32),
        'noise_magnitudes_frames': upsampled_noise_mags,
    }
    
    # Save enriched envelope
    if output_path:
        output_dir = os.path.dirname(output_path)
        if output_dir and not os.path.exists(output_dir):
            os.makedirs(output_dir)
        
        np.savez_compressed(output_path, **enriched_data)
        if verbose:
            print(f"Saved enriched envelope to: {output_path}")
    
    return enriched_data


def batch_enrich(input_dir: str,
                output_dir: Optional[str] = None,
                suffix: str = '_enriched',
                pattern: str = '*_envelopes.npz',
                **kwargs) -> None:
    """
    Batch process multiple envelope files.
    
    Args:
        input_dir: Directory containing input envelope files
        output_dir: Output directory (if None, uses input_dir)
        suffix: Suffix to add to output filenames
        pattern: Glob pattern to match input files
        **kwargs: Additional arguments to pass to enrich_envelope()
    """
    input_path = Path(input_dir)
    output_path = Path(output_dir) if output_dir else input_path
    
    # Find all matching files
    envelope_files = sorted(input_path.glob(pattern))
    
    if not envelope_files:
        print(f"No files matching '{pattern}' found in {input_dir}")
        return
    
    print(f"Found {len(envelope_files)} envelope files to process")
    
    for i, envelope_file in enumerate(envelope_files):
        print(f"\n[{i+1}/{len(envelope_files)}] Processing: {envelope_file.name}")
        
        # Create output filename
        stem = envelope_file.stem
        if stem.endswith('_envelopes'):
            stem = stem[:-10]  # Remove '_envelopes'
        
        output_file = output_path / f"{stem}{suffix}.npz"
        
        try:
            enrich_envelope(str(envelope_file), str(output_file), **kwargs)
        except Exception as e:
            print(f"  Error processing {envelope_file.name}: {e}")
            continue
    
    print(f"\nBatch processing complete! Processed {len(envelope_files)} files.")


def main():
    """Command-line interface for spectral enrichment."""
    parser = argparse.ArgumentParser(
        description='Enrich spectral content of DDSP envelope files',
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""
Examples:
  # Enrich a single file with default settings (44.1 kHz)
  python enrich_spectrum.py --input envelopes/chunk_00_envelopes.npz --output envelopes/chunk_00_enriched.npz
  
  # Enrich with custom sample rate (48 kHz)
  python enrich_spectrum.py --input envelopes/chunk_00_envelopes.npz --output envelopes/chunk_00_enriched.npz --sample_rate 48000
  
  # Enrich with custom gains
  python enrich_spectrum.py --input envelopes/chunk_00_envelopes.npz --output envelopes/chunk_00_enriched.npz --harmonic_gain 0.6 --sbr_gain 0.4
  
  # Batch process all files in a directory
  python enrich_spectrum.py --batch envelopes/ --suffix _enriched
  
  # Batch process with custom sample rate (96 kHz)
  python enrich_spectrum.py --batch envelopes/ --sample_rate 96000
        """
    )
    
    # Input/output
    parser.add_argument('--input', '-i', type=str, help='Input envelope .npz file')
    parser.add_argument('--output', '-o', type=str, help='Output enriched .npz file')
    parser.add_argument('--batch', '-b', type=str, help='Batch process directory')
    parser.add_argument('--suffix', type=str, default='_enriched', help='Suffix for batch output files')
    
    # Sample rate
    parser.add_argument('--sample_rate', '-sr', type=int, default=44100,
                       help='Target sample rate (default: 44100 Hz)')
    
    # Gain parameters
    parser.add_argument('--harmonic_gain', type=float, default=0.5,
                       help='Gain for HF harmonics, 0.3-0.8 (default: 0.5)')
    parser.add_argument('--sbr_gain', type=float, default=0.3,
                       help='Gain for spectral band replication, 0.2-0.5 (default: 0.3)')
    parser.add_argument('--noise_hf_gain', type=float, default=0.25,
                       help='Gain for HF noise, 0.1-0.4 (default: 0.25)')
    
    # Advanced parameters
    parser.add_argument('--decay_per_octave', type=float, default=6.0,
                       help='Harmonic decay in dB per octave (default: 6.0)')
    parser.add_argument('--rolloff_freq', type=float, default=None,
                       help='Rolloff start frequency in Hz (default: 90%% of Nyquist)')
    parser.add_argument('--hf_tilt', type=float, default=-4.0,
                       help='HF noise tilt in dB per octave (default: -4.0)')
    
    # Other options
    parser.add_argument('--quiet', '-q', action='store_true', help='Suppress progress output')
    
    args = parser.parse_args()
    
    # Check arguments
    if args.batch:
        # Batch processing mode
        batch_enrich(
            input_dir=args.batch,
            output_dir=args.batch,
            suffix=args.suffix,
            target_sample_rate=args.sample_rate,
            harmonic_gain=args.harmonic_gain,
            sbr_gain=args.sbr_gain,
            noise_hf_gain=args.noise_hf_gain,
            decay_per_octave_db=args.decay_per_octave,
            rolloff_freq=args.rolloff_freq,
            hf_tilt_db=args.hf_tilt,
            verbose=not args.quiet
        )
    elif args.input and args.output:
        # Single file mode
        enrich_envelope(
            input_path=args.input,
            output_path=args.output,
            target_sample_rate=args.sample_rate,
            harmonic_gain=args.harmonic_gain,
            sbr_gain=args.sbr_gain,
            noise_hf_gain=args.noise_hf_gain,
            decay_per_octave_db=args.decay_per_octave,
            rolloff_freq=args.rolloff_freq,
            hf_tilt_db=args.hf_tilt,
            verbose=not args.quiet
        )
    else:
        parser.print_help()
        print("\nError: Either --input and --output, or --batch must be specified")
        return 1
    
    return 0


if __name__ == '__main__':
    exit(main())

