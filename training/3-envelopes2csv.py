#!/usr/bin/env python3
"""
Convert chunk analysis data to CSV format with automatic downsampling to frame rate.

This script exports harmonic data (frequency and amplitude envelopes) to CSV files
with synchronized noise band information. Export formats:
- Simple format: partial_index, frequency, amplitude (harmonics only)
- Unified format (DEFAULT): frame_index, f0_hz, component_type, component_index, frequency, value
  - Optional first line: # frame_rate=...,sample_rate=...
  - Harmonics and noise bands in same CSV, synchronized by frame_index
  - component_type: 'harmonic' or 'noise_band'
  - frequency: actual Hz for harmonics, band center Hz for noise
  - value: amplitude for harmonics, magnitude for noise bands

Downsampling (DEFAULT BEHAVIOR):
    By default, data is automatically downsampled from sample rate to frame rate.
    For example: sample_rate=16000, frame_rate=250 → frame_step=64 (auto-calculated)
    
    Options:
    - --frame-step N: Override with specific step (1=all, 2=half, etc.)
    - --full-resolution: Export at full sample rate (no downsampling)
    - max_harmonics: Limit number of harmonics to keep (None=all)
    - max_noise_bands: Limit number of noise bands to keep (None=all)
    
    Example:
        export_unified_csv(chunks, chunk_key, frame_step=10, 
                          max_harmonics=20, max_noise_bands=30)
        # Keeps every 10th frame, 20 harmonics, and 30 noise bands

Model Configuration (from ginn/models/solo_instrument.gin):
    - Harmonics: 60 (from 'harmonic_distribution' output)
    - Noise bands: 65 (from 'noise_magnitudes' output)
    
    Note: If you change the model .gin file, the number of harmonics and noise bands
    will change accordingly. Check RnnFcDecoder.output_splits in your .gin file.

Requirements:
    pip install pandas numpy soundfile scipy
"""

import sys
import argparse
import pandas as pd
import numpy as np
import soundfile as sf
from scipy import signal
import os
from datetime import datetime
from pathlib import Path

_TRAINING_ROOT = Path(__file__).resolve().parent
_REPO_ROOT = _TRAINING_ROOT.parent
sys.path.insert(0, str(_REPO_ROOT / "python"))
sys.path.insert(0, str(_TRAINING_ROOT))
sys.path.append('/app')

from paths import DEFAULT_CSV_EXPORTS_DIR, TRAINING_ROOT

from unified_csv_format import (
    write_unified_csv,
    resolve_f0_for_frame,
)
from simple_chunk_analysis import *


def apply_downsampling(data, frame_step=1, max_harmonics=None, max_noise_bands=None, is_unified=False):
    """
    Apply downsampling to data arrays before CSV export.
    
    Args:
        data: Tuple of (freq_env, amp_env, noise_magnitudes, sample_rate) for unified format
              or (freq_env, amp_env, sample_rate) for simple format
        frame_step: Keep every Nth frame (1 = keep all, 2 = keep every other frame)
        max_harmonics: Maximum number of harmonics to keep (None = keep all)
        max_noise_bands: Maximum number of noise bands to keep (None = keep all)
        is_unified: Whether data includes noise_magnitudes
    
    Returns:
        Downsampled data tuple in same format as input
    """
    if is_unified:
        freq_env, amp_env, noise_magnitudes, sample_rate = data
    else:
        freq_env, amp_env, sample_rate = data
        noise_magnitudes = None
    
    # Temporal downsampling: keep every Nth frame
    if frame_step > 1:
        freq_env = freq_env[::frame_step, :]
        amp_env = amp_env[::frame_step, :]
        if noise_magnitudes is not None:
            noise_magnitudes = noise_magnitudes[::frame_step, :]
    
    # Component downsampling: reduce harmonics
    if max_harmonics is not None and freq_env.shape[1] > max_harmonics:
        freq_env = freq_env[:, :max_harmonics]
        amp_env = amp_env[:, :max_harmonics]
    
    # Component downsampling: reduce noise bands
    if max_noise_bands is not None and noise_magnitudes is not None and noise_magnitudes.shape[1] > max_noise_bands:
        noise_magnitudes = noise_magnitudes[:, :max_noise_bands]
    
    if is_unified:
        return freq_env, amp_env, noise_magnitudes, sample_rate
    else:
        return freq_env, amp_env, sample_rate


def _write_legacy_csv_with_metadata(df, csv_file, frame_rate, sample_rate=None):
    """Write non-unified legacy CSV formats with metadata comment line."""
    with open(csv_file, 'w', encoding='utf-8') as handle:
        metadata_line = f"# frame_rate={frame_rate}"
        if sample_rate is not None:
            metadata_line += f",sample_rate={sample_rate}"
        handle.write(metadata_line + "\n")
        df.to_csv(handle, index=False)


def export_simple_csv(chunks, chunk_key, output_dir=DEFAULT_CSV_EXPORTS_DIR, 
                      frame_step=1, max_harmonics=None, input_file=None):
    """
    Export data in simplified format: partial_index, frequency, amplitude
    Each row represents one harmonic at one frame (no noise info).
    
    Args:
        chunks: Dictionary of chunk information (can be None if input_file is provided)
        chunk_key: Key identifying the chunk to export (can be None if input_file is provided)
        output_dir: Directory to save the CSV file
        frame_step: Keep every Nth frame (1 = keep all, 2 = keep every other)
        max_harmonics: Maximum number of harmonics to keep (None = keep all)
        input_file: Path to input envelope .npz file (overrides chunk_key if provided)
        
    Returns:
        Path to the exported CSV file, or None if export failed
    """
    
    # Create output directory
    os.makedirs(output_dir, exist_ok=True)
    
    # Determine envelope file path
    if input_file is not None:
        envelope_file = input_file
        # Use filename as chunk_key for output naming
        if chunk_key is None:
            chunk_key = os.path.splitext(os.path.basename(input_file))[0]
        print(f"📂 Using input file: {envelope_file}")
    else:
        if chunk_key not in chunks:
            print(f"❌ Chunk {chunk_key} not found")
            return None
        chunk_info = chunks[chunk_key]
        envelope_file = chunk_info['envelope_file']
    
    # Load envelope data
    try:
        with np.load(envelope_file) as npz_data:
            freq_env = npz_data.get('frequency_envelopes')
            amp_env = npz_data.get('amplitude_envelopes')
            sample_rate = int(npz_data.get('sample_rate', 16000))
            frame_rate = int(npz_data.get('frame_rate', 250))  # Default to 250 Hz if not found
    except Exception as e:
        print(f"❌ Error loading envelope data: {e}")
        return None
    
    if freq_env is None or amp_env is None:
        print(f"❌ No envelope data for chunk: {chunk_key}")
        return None
    
    # Apply downsampling
    original_shape = freq_env.shape
    freq_env, amp_env, _ = apply_downsampling(
        (freq_env, amp_env, sample_rate),
        frame_step=frame_step,
        max_harmonics=max_harmonics,
        is_unified=False
    )
    
    # Calculate effective frame rate after downsampling
    # Data in npz is at sample_rate, so: effective_rate = sample_rate / frame_step
    effective_frame_rate = sample_rate / frame_step if frame_step > 1 else sample_rate
    
    if frame_step > 1 or max_harmonics is not None:
        print(f"🔽 Downsampling applied: {original_shape} → {freq_env.shape}")
        print(f"   Rate: {sample_rate} Hz → {effective_frame_rate} Hz")
    
    # Create simplified data - one row per harmonic per frame
    simplified_data = []
    n_frames, n_harmonics = freq_env.shape
    
    for frame_idx in range(n_frames):
        for harmonic_idx in range(n_harmonics):
            row = {
                'partial_index': frame_idx,
                'frequency': freq_env[frame_idx, harmonic_idx],
                'amplitude': amp_env[frame_idx, harmonic_idx]
            }
            simplified_data.append(row)
    
    # Create DataFrame
    df = pd.DataFrame(simplified_data)
    
    # Clean filename and create output path
    safe_name = chunk_key.replace("/", "_").replace(" ", "_")
    timestamp = datetime.now().strftime("%Y%m%d_%H%M%S")
    csv_file = os.path.join(output_dir, f"{safe_name}_simple_{timestamp}.csv")
    
    # Export to CSV with metadata
    _write_legacy_csv_with_metadata(df, csv_file, effective_frame_rate, sample_rate)
    
    print(f"✅ Simple CSV exported: {csv_file}")
    print(f"📊 Data shape: {df.shape[0]} rows × {df.shape[1]} columns")
    print(f"   ({n_frames} frames × {n_harmonics} harmonics)")
    print(f"📋 Format: partial_index, frequency, amplitude")
    
    return csv_file


def compute_noise_band_frequencies(n_bands, sample_rate, min_freq=0.0, max_freq=None):
    """
    Compute center frequencies for noise bands (typically log-spaced).
    DDSP uses FilteredNoise which creates bands from 0 to Nyquist.
    
    Args:
        n_bands: Number of frequency bands
        sample_rate: Sample rate in Hz
        min_freq: Minimum frequency (default 0 Hz)
        max_freq: Maximum frequency (default Nyquist)
    
    Returns:
        Array of center frequencies for each band
    """
    if max_freq is None:
        max_freq = sample_rate / 2.0
    
    # Linear spacing from min to max (DDSP FilteredNoise uses linear STFT bins)
    band_frequencies = np.linspace(min_freq, max_freq, n_bands)
    
    return band_frequencies


def export_unified_csv(chunks, chunk_key, output_dir=DEFAULT_CSV_EXPORTS_DIR,
                       frame_step=1, max_harmonics=None, max_noise_bands=None, input_file=None):
    """
    Export unified CSV with harmonics and noise bands synchronized by frame.
    
    CSV Format:
        frame_index, f0_hz, component_type, component_index, frequency, value
    
    Where:
        - frame_index: Time frame index (0 to n_frames-1)
        - f0_hz: Fundamental frequency in Hz for this frame
        - component_type: 'harmonic' or 'noise_band'
        - component_index: Harmonic number (0-59) or noise band number (0-64)
        - frequency: Actual frequency in Hz (harmonic freq or band center freq)
        - value: Amplitude (for harmonics) or Magnitude (for noise bands)
    
    Args:
        chunks: Dictionary of chunk information (can be None if input_file is provided)
        chunk_key: Key identifying the chunk to export (can be None if input_file is provided)
        output_dir: Directory to save the CSV file
        frame_step: Keep every Nth frame (1 = keep all, 2 = keep every other)
        max_harmonics: Maximum number of harmonics to keep (None = keep all)
        max_noise_bands: Maximum number of noise bands to keep (None = keep all)
        input_file: Path to input envelope .npz file (overrides chunk_key if provided)
        
    Returns:
        Path to the exported CSV file, or None if export failed
    """
    
    # Create output directory
    os.makedirs(output_dir, exist_ok=True)
    
    # Determine envelope file path
    if input_file is not None:
        envelope_file = input_file
        # Use filename as chunk_key for output naming
        if chunk_key is None:
            chunk_key = os.path.splitext(os.path.basename(input_file))[0]
        print(f"📂 Using input file: {envelope_file}")
    else:
        if chunk_key not in chunks:
            print(f"❌ Chunk {chunk_key} not found")
            return None
        chunk_info = chunks[chunk_key]
        envelope_file = chunk_info['envelope_file']
    
    # Load envelope data
    try:
        with np.load(envelope_file) as npz_data:
            freq_env = npz_data.get('frequency_envelopes')
            amp_env = npz_data.get('amplitude_envelopes')
            sample_rate = int(npz_data.get('sample_rate', 16000))
            frame_rate = float(npz_data.get('frame_rate', 250.0))
            f0_hz_frames = npz_data.get('f0_hz_frames')  # F0 at frame rate
            noise_magnitudes = npz_data.get('noise_magnitudes_frames')
            
            # Print available keys for debugging
            print(f"📋 Available keys in envelope file: {list(npz_data.keys())}")
            
    except Exception as e:
        print(f"❌ Error loading envelope data: {e}")
        return None
    
    if freq_env is None or amp_env is None:
        print(f"❌ No envelope data for chunk: {chunk_key}")
        return None
    
    # Store original sample_rate for frame rate calculation
    original_sample_rate = sample_rate
    
    # Process F0 data (at frame rate, needs to be resampled to match harmonic data)
    has_f0 = False
    if f0_hz_frames is not None and f0_hz_frames.size > 0:
        print(f"✅ Found F0 data: {f0_hz_frames.shape[0]} frames at frame rate")
        has_f0 = True
        # Resample F0 from frame rate to sample rate to match harmonic data
        n_samples_total = freq_env.shape[0]
        n_f0_frames = len(f0_hz_frames)
        if n_f0_frames != n_samples_total:
            # Interpolate F0 to match sample rate
            f0_hz_samples = np.interp(
                np.linspace(0, n_f0_frames - 1, n_samples_total),
                np.arange(n_f0_frames),
                f0_hz_frames
            )
        else:
            f0_hz_samples = f0_hz_frames
    else:
        print("⚠️  No F0 data in envelope file, using harmonic[0] frequency")
        f0_hz_samples = None
    
    # Get dimensions (auto-detected from .npz file)
    # Default model config: n_harmonics=60 from .gin file
    # But we read actual shape to support different configurations
    original_harmonic_shape = freq_env.shape
    print(f"📊 Detected {original_harmonic_shape[1]} harmonics from envelope data")
    
    # Process noise magnitudes from .npz
    # Default model config: n_noise_bands=65 from .gin file
    # But we read actual shape to support different configurations
    has_noise = False
    original_noise_shape = None
    if noise_magnitudes is not None and noise_magnitudes.size > 0:
        print(f"✅ Found noise magnitudes in .npz file")
        print(f"   Original shape: {noise_magnitudes.shape}")
        
        # Handle different possible shapes: (1, n_frames, n_bands) or (n_frames, n_bands)
        if noise_magnitudes.ndim == 3:
            # Shape: (batch=1, n_frames, n_bands)
            noise_magnitudes = noise_magnitudes[0]  # Remove batch dimension
        
        original_noise_shape = noise_magnitudes.shape
        n_noise_frames, n_noise_bands = noise_magnitudes.shape
        print(f"   Noise shape after processing: {noise_magnitudes.shape}")
        print(f"   Noise frames: {n_noise_frames}, Bands: {n_noise_bands}")
        
        # Compute band center frequencies
        band_frequencies = compute_noise_band_frequencies(n_noise_bands, sample_rate)
        print(f"   Noise band frequency range: {band_frequencies[0]:.1f} - {band_frequencies[-1]:.1f} Hz")
        
        # Resample noise to match harmonic frame rate if needed
        n_samples_total = freq_env.shape[0]
        if n_noise_frames != n_samples_total:
            print(f"   ⚠️  Resampling noise from {n_noise_frames} to {n_samples_total} frames")
            # Use linear interpolation to match sample rate
            noise_resampled = np.zeros((n_samples_total, n_noise_bands))
            for band_idx in range(n_noise_bands):
                noise_resampled[:, band_idx] = np.interp(
                    np.linspace(0, n_noise_frames - 1, n_samples_total),
                    np.arange(n_noise_frames),
                    noise_magnitudes[:, band_idx]
                )
            noise_magnitudes = noise_resampled
            n_noise_frames = n_samples_total
        
        has_noise = True
    else:
        print("⚠️  No noise magnitudes in envelope file")
        n_noise_bands = 0
    
    # Apply downsampling
    freq_env, amp_env, noise_magnitudes, sample_rate = apply_downsampling(
        (freq_env, amp_env, noise_magnitudes, sample_rate),
        frame_step=frame_step,
        max_harmonics=max_harmonics,
        max_noise_bands=max_noise_bands,
        is_unified=True
    )
    
    # Downsample F0 data to match
    if f0_hz_samples is not None and frame_step > 1:
        f0_hz_samples = f0_hz_samples[::frame_step]
    
    # Effective frame rate after temporal downsampling
    effective_frame_rate = frame_rate / frame_step if frame_step > 1 else frame_rate
    
    # Print downsampling info
    if frame_step > 1 or max_harmonics is not None or max_noise_bands is not None:
        print(f"\n🔽 Downsampling applied:")
        if original_harmonic_shape != freq_env.shape:
            print(f"   Harmonics: {original_harmonic_shape} → {freq_env.shape}")
        if has_noise and original_noise_shape is not None and noise_magnitudes is not None:
            if original_noise_shape != noise_magnitudes.shape:
                print(f"   Noise: {original_noise_shape} → {noise_magnitudes.shape}")
        if frame_step > 1:
            print(f"   Frame rate: {frame_rate} Hz → {effective_frame_rate} Hz")
    
    # Update dimensions after downsampling
    n_samples_total, n_harmonics = freq_env.shape
    if has_noise and noise_magnitudes is not None:
        n_noise_frames, n_noise_bands = noise_magnitudes.shape
        # Recompute band frequencies for downsampled noise bands
        band_frequencies = compute_noise_band_frequencies(n_noise_bands, sample_rate)
    
    # Create unified data structure
    unified_data = []
    
    # Add harmonic data
    print(f"\n📊 Processing {n_samples_total} frames × {n_harmonics} harmonics...")
    for frame_idx in range(n_samples_total):
        f0_hz = resolve_f0_for_frame(frame_idx, freq_env, f0_hz_samples)
        
        for harmonic_idx in range(n_harmonics):
            row = {
                'frame_index': frame_idx,
                'f0_hz': f0_hz,
                'component_type': 'harmonic',
                'component_index': harmonic_idx,
                'frequency': freq_env[frame_idx, harmonic_idx],
                'value': amp_env[frame_idx, harmonic_idx]
            }
            unified_data.append(row)
    
    # Add noise band data (synchronized by frame)
    if has_noise:
        print(f"📊 Processing {n_noise_frames} frames × {n_noise_bands} noise bands...")
        for frame_idx in range(n_noise_frames):
            f0_hz = resolve_f0_for_frame(frame_idx, freq_env, f0_hz_samples)
            
            for band_idx in range(n_noise_bands):
                row = {
                    'frame_index': frame_idx,
                    'f0_hz': f0_hz,
                    'component_type': 'noise_band',
                    'component_index': band_idx,
                    'frequency': band_frequencies[band_idx],
                    'value': noise_magnitudes[frame_idx, band_idx]
                }
                unified_data.append(row)
    
    # Create DataFrame
    df = pd.DataFrame(unified_data)
    
    # Clean filename and create output path
    safe_name = chunk_key.replace("/", "_").replace(" ", "_")
    timestamp = datetime.now().strftime("%Y%m%d_%H%M%S")
    csv_file = os.path.join(output_dir, f"{safe_name}_unified_{timestamp}.csv")
    
    # Export to canonical unified CSV
    write_unified_csv(csv_file, df, effective_frame_rate, float(sample_rate))
    
    # Statistics
    n_harmonic_rows = n_samples_total * n_harmonics
    n_noise_rows = n_noise_frames * n_noise_bands if has_noise else 0
    total_rows = n_harmonic_rows + n_noise_rows
    
    print(f"\n✅ Unified CSV exported: {csv_file}")
    print(f"📊 Data shape: {df.shape[0]} rows × {df.shape[1]} columns")
    print(f"   Harmonics: {n_harmonic_rows} rows ({n_samples_total} frames × {n_harmonics} harmonics)")
    if has_noise:
        print(f"   Noise bands: {n_noise_rows} rows ({n_noise_frames} frames × {n_noise_bands} bands)")
    print(f"📋 Format: frame_index, f0_hz, component_type, component_index, frequency, value")
    print(f"📋 Frame rate: {effective_frame_rate} Hz")
    if has_f0:
        print(f"✅ F0 data included")
    
    return csv_file


def export_csv(chunks, chunk_key, output_dir=DEFAULT_CSV_EXPORTS_DIR,
                frame_step=1, max_harmonics=None, input_file=None):
    """
    Export data with noise information: partial_index, frequency, amplitude, noise_info
    Each row represents one harmonic at one frame, with noise data included.
    
    Args:
        chunks: Dictionary of chunk information (can be None if input_file is provided)
        chunk_key: Key identifying the chunk to export (can be None if input_file is provided)
        output_dir: Directory to save the CSV file
        frame_step: Keep every Nth frame (1 = keep all, 2 = keep every other)
        max_harmonics: Maximum number of harmonics to keep (None = keep all)
        input_file: Path to input envelope .npz file (overrides chunk_key if provided)
        
    Returns:
        Path to the exported CSV file, or None if export failed
    """
    
    # Create output directory
    os.makedirs(output_dir, exist_ok=True)
    
    # Determine envelope file path
    if input_file is not None:
        envelope_file = input_file
        # Use filename as chunk_key for output naming
        if chunk_key is None:
            chunk_key = os.path.splitext(os.path.basename(input_file))[0]
        print(f"📂 Using input file: {envelope_file}")
    else:
        if chunk_key not in chunks:
            print(f"❌ Chunk {chunk_key} not found")
            return None
        chunk_info = chunks[chunk_key]
        envelope_file = chunk_info['envelope_file']
    
    # Load envelope data
    try:
        with np.load(envelope_file) as npz_data:
            freq_env = npz_data.get('frequency_envelopes')
            amp_env = npz_data.get('amplitude_envelopes')
            sample_rate = int(npz_data.get('sample_rate', 16000))
            frame_rate = int(npz_data.get('frame_rate', 250))  # Default to 250 Hz if not found
            noise_magnitudes = npz_data.get('noise_magnitudes_frames')
            
            # Print available keys for debugging
            print(f"📋 Available keys in envelope file: {list(npz_data.keys())}")
            
    except Exception as e:
        print(f"❌ Error loading envelope data: {e}")
        return None
    
    if freq_env is None or amp_env is None:
        print(f"❌ No envelope data for chunk: {chunk_key}")
        return None
    
    # Store original sample_rate for frame rate calculation
    original_sample_rate = sample_rate
    
    # Use noise magnitudes from envelope file if available
    if noise_magnitudes is not None and len(noise_magnitudes) > 0:
        print(f"✅ Using noise magnitudes from envelope file")
        print(f"   Noise data shape: {noise_magnitudes.shape}")
        
        # Apply downsampling (but keep noise_magnitudes for flattening)
        original_shape = freq_env.shape
        freq_env_ds, amp_env_ds, _ = apply_downsampling(
            (freq_env, amp_env, sample_rate),
            frame_step=frame_step,
            max_harmonics=max_harmonics,
            is_unified=False
        )
        
        # Calculate effective frame rate after downsampling
        # Data in npz is at sample_rate, so: effective_rate = sample_rate / frame_step
        effective_frame_rate = original_sample_rate / frame_step if frame_step > 1 else original_sample_rate
        
        if frame_step > 1 or max_harmonics is not None:
            print(f"🔽 Downsampling applied: {original_shape} → {freq_env_ds.shape}")
            if frame_step > 1:
                print(f"   Rate: {original_sample_rate} Hz → {effective_frame_rate} Hz")
        
        # For noise_info format, we downsample the noise in the temporal dimension only
        if frame_step > 1:
            noise_magnitudes = noise_magnitudes[::frame_step, :]
        
        freq_env = freq_env_ds
        amp_env = amp_env_ds
        noise_info_per_frame = noise_magnitudes.flatten().tolist()
    else:
        print("⚠️ No noise magnitudes in envelope file, filling with zeros")
        
        # Apply downsampling for harmonic data
        original_shape = freq_env.shape
        freq_env, amp_env, _ = apply_downsampling(
            (freq_env, amp_env, sample_rate),
            frame_step=frame_step,
            max_harmonics=max_harmonics,
            is_unified=False
        )
        
        # Calculate effective frame rate after downsampling
        # Data in npz is at sample_rate, so: effective_rate = sample_rate / frame_step
        effective_frame_rate = original_sample_rate / frame_step if frame_step > 1 else original_sample_rate
        
        if frame_step > 1 or max_harmonics is not None:
            print(f"🔽 Downsampling applied: {original_shape} → {freq_env.shape}")
            if frame_step > 1:
                print(f"   Rate: {original_sample_rate} Hz → {effective_frame_rate} Hz")
        
        noise_info_per_frame = [0.0] * freq_env.shape[0]
    
    # Create data with noise info - one row per harmonic per frame
    data_with_noise = []
    n_frames, n_harmonics = freq_env.shape
    
    for frame_idx in range(n_frames):
        for harmonic_idx in range(n_harmonics):
            row = {
                'partial_index': frame_idx,
                'frequency': freq_env[frame_idx, harmonic_idx],
                'amplitude': amp_env[frame_idx, harmonic_idx],
                'noise_info': noise_info_per_frame[frame_idx]
            }
            data_with_noise.append(row)
    
    # Create DataFrame
    df = pd.DataFrame(data_with_noise)
    
    # Clean filename and create output path
    safe_name = chunk_key.replace("/", "_").replace(" ", "_")
    timestamp = datetime.now().strftime("%Y%m%d_%H%M%S")
    csv_file = os.path.join(output_dir, f"{safe_name}_with_noise_{timestamp}.csv")
    
    # Export to CSV with metadata
    _write_legacy_csv_with_metadata(df, csv_file, effective_frame_rate, sample_rate)
    
    print(f"✅ CSV with noise info exported: {csv_file}")
    print(f"📊 Data shape: {df.shape[0]} rows × {df.shape[1]} columns")
    print(f"   ({n_frames} frames × {n_harmonics} harmonics)")
    print(f"📋 Format: partial_index, frequency, amplitude, noise_info")
    print(f"📋 Frame rate: {effective_frame_rate} Hz")
    
    return csv_file


def inspect_envelope_file(chunks, chunk_key, input_file=None):
    """
    Inspect the contents of an envelope file.
    
    Args:
        chunks: Dictionary of chunk information (can be None if input_file is provided)
        chunk_key: Key identifying the chunk to inspect (can be None if input_file is provided)
        input_file: Path to input envelope .npz file (overrides chunk_key if provided)
    """
    # Determine envelope file path
    if input_file is not None:
        envelope_file = input_file
        print(f"📂 Using input file: {envelope_file}")
    else:
        if chunk_key not in chunks:
            print(f"❌ Chunk {chunk_key} not found")
            return
        chunk_info = chunks[chunk_key]
        envelope_file = chunk_info['envelope_file']
    
    print(f"🔍 Inspecting envelope file: {envelope_file}")
    print("=" * 60)
    
    try:
        with np.load(envelope_file) as npz_data:
            print(f"📋 Available keys: {list(npz_data.keys())}")
            print()
            
            for key in npz_data.keys():
                data = npz_data[key]
                if hasattr(data, 'shape'):
                    print(f"📊 {key}:")
                    print(f"   Shape: {data.shape}")
                    print(f"   Dtype: {data.dtype}")
                    if data.size > 0:
                        if data.ndim == 0:  # scalar
                            print(f"   Value: {data}")
                        else:
                            print(f"   Range: {np.min(data):.6f} to {np.max(data):.6f}")
                            if data.ndim == 1 and len(data) <= 10:
                                print(f"   Values: {data}")
                            elif data.ndim == 2:
                                print(f"   Sample (first 3 rows, first 5 cols):")
                                sample = data[:min(3, data.shape[0]), :min(5, data.shape[1])]
                                print(f"   {sample}")
                    print()
                else:
                    print(f"📊 {key}: {data}")
                    print()
                    
    except Exception as e:
        print(f"❌ Error reading envelope file: {e}")


def main():
    """Main execution function with command-line argument support."""
    
    # Parse command-line arguments
    parser = argparse.ArgumentParser(
        description='Export envelope data to CSV with automatic downsampling to frame rate',
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""
Examples:
  # Default: auto-downsample to frame rate (e.g., 16000Hz/250Hz = 64x)
  %(prog)s
  
  # Use a specific input file instead of chunk_key
  %(prog)s --input-file /path/to/envelope.npz
  
  # Full resolution: no downsampling (WARNING: large files!)
  %(prog)s --full-resolution
  
  # Custom frame step (override auto)
  %(prog)s --frame-step 10
  
  # Component downsampling: limit harmonics and noise bands
  %(prog)s --max-harmonics 20 --max-noise-bands 30
  
  # Export different chunk
  %(prog)s --chunk-key envelopes/chunk_01
  
  # Export all chunks
  %(prog)s --all-chunks
  
  # Enable plotting and inspection
  %(prog)s --plot --inspect
  
  # Use input file with custom output directory
  %(prog)s --input-file /path/to/envelope.npz --output-dir /path/to/output
        """
    )
    
    parser.add_argument('--chunk-key', type=str, default='envelopes/chunk_00',
                       help='Chunk key to export (default: envelopes/chunk_00)')
    parser.add_argument('--input-file', type=str, default=None,
                       help='Path to input envelope .npz file (overrides chunk-key if provided)')
    parser.add_argument('--all-chunks', action='store_true',
                       help='Export all available chunks instead of just one')
    parser.add_argument('--frame-step', type=int, default=None,
                       help='Keep every Nth frame. Default: auto (sample_rate/frame_rate). Use 1 for no downsampling.')
    parser.add_argument('--full-resolution', action='store_true',
                       help='Export at full sample rate (no downsampling). Equivalent to --frame-step 1')
    parser.add_argument('--max-harmonics', type=int, default=None,
                       help='Maximum number of harmonics to keep (default: None=all)')
    parser.add_argument('--max-noise-bands', type=int, default=None,
                       help='Maximum number of noise bands to keep (default: None=all)')
    parser.add_argument('--output-dir', type=str, default=DEFAULT_CSV_EXPORTS_DIR,
                       help=f'Output directory for CSV files (default: {DEFAULT_CSV_EXPORTS_DIR})')
    parser.add_argument('--plot', action='store_true',
                       help='Enable plotting envelopes (disabled by default)')
    parser.add_argument('--inspect', action='store_true',
                       help='Enable inspecting envelope file structure (disabled by default)')
    parser.add_argument('--format', type=str, choices=['unified', 'simple', 'with_noise'], default='unified',
                       help='Export format (default: unified)')
    
    args = parser.parse_args()
    
    # Setup analysis and load chunks (skip if using input_file)
    if args.input_file is not None:
        print(f"🚀 Using direct input file: {args.input_file}")
        chunks = None
        chunk_keys = [None]  # Will use input_file instead
        first_chunk = None
    else:
        print("🚀 Setting up chunk analysis...")
        chunks = setup_analysis()
        
        # Determine which chunks to export
        if args.all_chunks:
            chunk_keys = list(chunks.keys())
            print(f"📦 Exporting {len(chunk_keys)} chunks...")
        else:
            chunk_keys = [args.chunk_key]
        
        # Process first chunk for plotting/inspection
        first_chunk = chunk_keys[0]
    
    # Determine frame_step: full-resolution flag, explicit value, or auto-compute
    if args.full_resolution:
        frame_step = 1
        frame_step_mode = "full-resolution"
    elif args.frame_step is not None:
        frame_step = args.frame_step
        frame_step_mode = "manual"
    else:
        # Auto-compute frame_step from sample_rate / frame_rate
        try:
            if args.input_file is not None:
                envelope_file = args.input_file
            else:
                chunk_info = chunks[first_chunk]
                envelope_file = chunk_info['envelope_file']
            
            with np.load(envelope_file) as npz_data:
                sample_rate = int(npz_data.get('sample_rate', 16000))
                frame_rate = int(npz_data.get('frame_rate', 250))
            frame_step = max(1, sample_rate // frame_rate)
            frame_step_mode = f"auto ({sample_rate}Hz / {frame_rate}Hz)"
        except Exception as e:
            print(f"⚠️  Could not auto-compute frame_step: {e}")
            frame_step = 64  # Fallback default
            frame_step_mode = "fallback"
    
    # Plot envelopes for first chunk (optional, disabled by default)
    if args.plot and args.input_file is None:
        print(f"\n📊 Plotting envelopes for {first_chunk}...")
        try:
            plot_envelopes(chunks, first_chunk, max_harmonics=12)
        except Exception as e:
            print(f"⚠️  Plotting skipped: {e}")
    elif args.plot and args.input_file is not None:
        print("⚠️  Plotting not supported when using --input-file")
    
    # Inspect envelope file (optional, disabled by default)
    if args.inspect:
        print("\n" + "=" * 70)
        print("🔍 Inspecting envelope file structure:")
        print("=" * 70)
        inspect_envelope_file(chunks, first_chunk, input_file=args.input_file)
    
    # Display downsampling parameters
    print("\n" + "=" * 70)
    print("🎯 EXPORT SETTINGS:")
    print("=" * 70)
    print(f"   Format: {args.format}")
    print(f"   Frame step: {frame_step} ({frame_step_mode})")
    print(f"   Max harmonics: {args.max_harmonics if args.max_harmonics else 'all'}")
    print(f"   Max noise bands: {args.max_noise_bands if args.max_noise_bands else 'all'}")
    print(f"   Output directory: {args.output_dir}")
    print(f"   Chunks to export: {len(chunk_keys)}")
    
    # Export chunks
    exported_files = []
    for idx, chunk_key in enumerate(chunk_keys, 1):
        print("\n" + "=" * 70)
        if args.input_file is not None:
            print(f"📤 EXPORTING FILE: {args.input_file}")
        else:
            print(f"📤 EXPORTING CHUNK {idx}/{len(chunk_keys)}: {chunk_key}")
        print("=" * 70)
        
        # Choose export function based on format
        if args.format == 'unified':
            csv_file = export_unified_csv(
                chunks, 
                chunk_key,
                output_dir=args.output_dir,
                frame_step=frame_step,
                max_harmonics=args.max_harmonics,
                max_noise_bands=args.max_noise_bands,
                input_file=args.input_file
            )
        elif args.format == 'simple':
            csv_file = export_simple_csv(
                chunks, 
                chunk_key,
                output_dir=args.output_dir,
                frame_step=frame_step,
                max_harmonics=args.max_harmonics,
                input_file=args.input_file
            )
        elif args.format == 'with_noise':
            csv_file = export_csv(
                chunks, 
                chunk_key,
                output_dir=args.output_dir,
                frame_step=frame_step,
                max_harmonics=args.max_harmonics,
                input_file=args.input_file
            )
        else:
            print(f"❌ Unknown format: {args.format}")
            continue
        
        if csv_file:
            exported_files.append(csv_file)
    
    # Show preview for first exported file
    if exported_files and args.format == 'unified':
        print("\n" + "=" * 70)
        print("📊 PREVIEW (first exported file):")
        print("=" * 70)
        
        unified_csv = exported_files[0]
        df_unified = pd.read_csv(unified_csv, comment='#')
        
        # Show preview of harmonics
        print(f"\n📊 Preview of harmonics (first 6 rows):")
        harmonics_df = df_unified[df_unified['component_type'] == 'harmonic']
        print(harmonics_df.head(6).to_string(index=False))
        
        # Show preview of noise bands if available
        noise_df = df_unified[df_unified['component_type'] == 'noise_band']
        if len(noise_df) > 0:
            print(f"\n📊 Preview of noise bands (first 6 rows):")
            print(noise_df.head(6).to_string(index=False))
            
            # Noise statistics
            print(f"\n📊 Noise band statistics:")
            noise_stats = noise_df['value'].describe()
            print(f"  Count: {noise_stats['count']:.0f}")
            print(f"  Mean:  {noise_stats['mean']:.6f}")
            print(f"  Std:   {noise_stats['std']:.6f}")
            print(f"  Min:   {noise_stats['min']:.6f}")
            print(f"  Max:   {noise_stats['max']:.6f}")
            
            # Check for non-zero noise values
            non_zero_noise = noise_df[noise_df['value'] > 1e-9]
            print(f"\n📈 Non-zero noise band entries: {len(non_zero_noise)} out of {len(noise_df)}")
            
            if len(non_zero_noise) > 0:
                print(f"✅ Noise band data successfully extracted from .npz file!")
                # Show frequency distribution of non-zero bands
                active_bands = non_zero_noise.groupby('component_index')['value'].mean().sort_values(ascending=False).head(5)
                print(f"\n📊 Top 5 most active noise bands (by mean magnitude):")
                for band_idx, mean_val in active_bands.items():
                    band_freq = noise_df[noise_df['component_index'] == band_idx]['frequency'].iloc[0]
                    print(f"   Band {int(band_idx):2d} @ {band_freq:7.1f} Hz: {mean_val:.6f}")
            else:
                print(f"⚠️  All noise band values are near zero")
        else:
            print("\n⚠️  No noise band data found in .npz file")
        
        print(f"\n📈 Final CSV shape: {df_unified.shape}")
        print(f"✅ Unified CSV ready for sonifier!")
    
    # Summary
    print("\n" + "=" * 70)
    print("✅ EXPORT COMPLETE!")
    print("=" * 70)
    print(f"   Total files exported: {len(exported_files)}")
    if exported_files:
        print(f"   Output directory: {args.output_dir}")
        print(f"\n   Exported files:")
        for f in exported_files:
            print(f"   - {os.path.basename(f)}")
    else:
        print("   ❌ No files were exported")


if __name__ == "__main__":
    main()
