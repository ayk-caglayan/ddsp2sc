#!/usr/bin/env python3
"""
Single Batch Export Script (Memory-Efficient)

Combines ALL chunks sequentially into single unified files:
  - One .npz file with all envelope data concatenated
  - Three .wav files: harmonic, noise, and combined (all chunks in sequence)
  - One .csv file with noise and harmonic components from all chunks

This version streams data to disk to avoid memory issues with large datasets.

Usage:
    python single_batch_export.py [--input_dir /path/to/envelopes] [--output_dir /path/to/output]

Requirements:
    pip install numpy pandas soundfile scipy ddsp tensorflow
"""

import os
import sys
import argparse
import numpy as np
import pandas as pd
import soundfile as sf
from pathlib import Path
from datetime import datetime
from typing import Optional, Dict, Any, Tuple, List
import gc

sys.path.insert(0, str(Path(__file__).resolve().parent))
_TRAINING_DIR = Path(__file__).resolve().parent.parent / "training"
sys.path.insert(0, str(_TRAINING_DIR))
from unified_csv_format import resolve_f0_for_frame, format_metadata_line, UNIFIED_CSV_HEADER

try:
    from paths import DEFAULT_ENVELOPES_DIR, DEFAULT_BATCH_EXPORTS_DIR
except ImportError:
    DEFAULT_ENVELOPES_DIR = "/app/training/envelopes"
    DEFAULT_BATCH_EXPORTS_DIR = "/app/training/batch_exports"

# DDSP imports for audio synthesis
import tensorflow as tf
import ddsp
import ddsp.core


def compute_noise_band_frequencies(n_bands: int, sample_rate: int, 
                                   min_freq: float = 0.0, 
                                   max_freq: Optional[float] = None) -> np.ndarray:
    """
    Compute center frequencies for noise bands (linearly spaced from 0 to Nyquist).
    """
    if max_freq is None:
        max_freq = sample_rate / 2.0
    return np.linspace(min_freq, max_freq, n_bands)


def load_envelope_data(npz_path: Path) -> Optional[Dict[str, Any]]:
    """Load envelope data from .npz file."""
    try:
        with np.load(npz_path, allow_pickle=True) as npz_data:
            data = {
                'frequency_envelopes': npz_data.get('frequency_envelopes'),
                'amplitude_envelopes': npz_data.get('amplitude_envelopes'),
                'sample_rate': int(npz_data.get('sample_rate', 16000)),
                'frame_rate': float(npz_data.get('frame_rate', 250.0)),
                'f0_hz_frames': npz_data.get('f0_hz_frames'),
                'noise_magnitudes_frames': npz_data.get('noise_magnitudes_frames'),
            }
            return data
    except Exception as e:
        print(f"❌ Error loading {npz_path}: {e}")
        return None


def synthesize_audio_from_envelopes(
    frequency_envelopes: np.ndarray,
    amplitude_envelopes: np.ndarray,
    noise_magnitudes_frames: Optional[np.ndarray],
    sample_rate: int,
    noise_gain: float = 1.0,
    use_angular_cumsum: bool = True
) -> Tuple[np.ndarray, np.ndarray, np.ndarray]:
    """
    Synthesize audio from envelope data using DDSP oscillator bank.
    
    Returns:
        Tuple of (harmonic_audio, noise_audio, combined_audio)
    """
    n_samples = frequency_envelopes.shape[0]
    
    # Add batch dimension
    freq_env = tf.convert_to_tensor(frequency_envelopes[np.newaxis, :, :], dtype=tf.float32)
    amp_env = tf.convert_to_tensor(amplitude_envelopes[np.newaxis, :, :], dtype=tf.float32)
    
    # Synthesize harmonic component
    harmonic_audio = ddsp.core.oscillator_bank(
        frequency_envelopes=freq_env,
        amplitude_envelopes=amp_env,
        sample_rate=sample_rate,
        sum_sinusoids=True,
        use_angular_cumsum=use_angular_cumsum,
    )
    harmonic_np = harmonic_audio[0].numpy()
    
    # Clear TF tensors
    del freq_env, amp_env, harmonic_audio
    
    # Synthesize noise component
    if noise_magnitudes_frames is not None and noise_gain != 0.0 and noise_magnitudes_frames.size > 0:
        # Ensure correct shape: [batch, n_frames, n_bands]
        noise_mags = noise_magnitudes_frames
        if noise_mags.ndim == 2:
            noise_mags = noise_mags[np.newaxis, :, :]
        
        noise_mags_tf = tf.convert_to_tensor(noise_mags, dtype=tf.float32)
        
        # Apply exp_sigmoid like DDSP FilteredNoise
        noise_mags_tf = ddsp.core.exp_sigmoid(noise_mags_tf - 5.0)
        
        noise_synth = ddsp.synths.FilteredNoise(n_samples=n_samples)
        noise_audio = noise_synth.get_signal(noise_mags_tf)
        
        # Handle shape
        if len(noise_audio.shape) == 3 and noise_audio.shape[-1] == 1:
            noise_audio = tf.squeeze(noise_audio, axis=-1)
        
        noise_np = noise_audio[0].numpy() * noise_gain
        
        # Clear TF tensors
        del noise_mags_tf, noise_audio, noise_synth
    else:
        noise_np = np.zeros(n_samples, dtype=np.float32)
    
    # Combine
    combined_np = harmonic_np + noise_np
    
    # Force garbage collection
    tf.keras.backend.clear_session()
    gc.collect()
    
    return harmonic_np, noise_np, combined_np


def write_csv_chunk(
    csv_file,
    frequency_envelopes: np.ndarray,
    amplitude_envelopes: np.ndarray,
    noise_magnitudes_frames: Optional[np.ndarray],
    sample_rate: int,
    chunk_index: int,
    frame_offset: int,
    downsample_factor: int = 1,
    write_header: bool = False,
    write_metadata: bool = False,
    frame_rate: Optional[float] = None,
    f0_hz_frames: Optional[np.ndarray] = None,
) -> int:
    """
    Write CSV data for a single chunk directly to file.
    
    Returns:
        Number of frames processed
    """
    # Get dimensions
    n_samples_total, n_harmonics = frequency_envelopes.shape
    
    # Optionally downsample
    if downsample_factor > 1:
        freq_env = frequency_envelopes[::downsample_factor, :]
        amp_env = amplitude_envelopes[::downsample_factor, :]
        if f0_hz_frames is not None and len(f0_hz_frames) > 0:
            f0_hz_frames = f0_hz_frames[::downsample_factor]
        n_samples_total = freq_env.shape[0]
    else:
        freq_env = frequency_envelopes
        amp_env = amplitude_envelopes
    
    if frame_rate is not None and downsample_factor > 1:
        frame_rate = frame_rate / downsample_factor
    
    # Process noise magnitudes
    has_noise = False
    n_noise_bands = 0
    noise_magnitudes = None
    band_frequencies = None
    
    if noise_magnitudes_frames is not None and noise_magnitudes_frames.size > 0:
        noise_magnitudes = noise_magnitudes_frames
        
        if noise_magnitudes.ndim == 3:
            noise_magnitudes = noise_magnitudes[0]
        
        n_noise_frames, n_noise_bands = noise_magnitudes.shape
        band_frequencies = compute_noise_band_frequencies(n_noise_bands, sample_rate)
        
        # Resample noise to match harmonic frame rate
        if n_noise_frames != n_samples_total:
            noise_resampled = np.zeros((n_samples_total, n_noise_bands))
            for band_idx in range(n_noise_bands):
                noise_resampled[:, band_idx] = np.interp(
                    np.linspace(0, n_noise_frames - 1, n_samples_total),
                    np.arange(n_noise_frames),
                    noise_magnitudes[:, band_idx]
                )
            noise_magnitudes = noise_resampled
        
        has_noise = True
    
    # Write metadata row if needed (first chunk only)
    if write_metadata:
        if frame_rate is None:
            frame_rate = float(sample_rate)
        csv_file.write(format_metadata_line(frame_rate, sample_rate) + "\n")
    
    if write_header:
        csv_file.write(UNIFIED_CSV_HEADER + "\n")
    
    # Write harmonic data
    for local_frame_idx in range(n_samples_total):
        global_frame_idx = frame_offset + local_frame_idx
        f0_hz = resolve_f0_for_frame(local_frame_idx, freq_env, f0_hz_frames)
        for harmonic_idx in range(n_harmonics):
            csv_file.write(f"{global_frame_idx},{f0_hz:.2f},harmonic,{harmonic_idx},"
                          f"{freq_env[local_frame_idx, harmonic_idx]:.2f},"
                          f"{amp_env[local_frame_idx, harmonic_idx]:.6f}\n")
    
    # Write noise band data
    if has_noise:
        for local_frame_idx in range(n_samples_total):
            global_frame_idx = frame_offset + local_frame_idx
            f0_hz = resolve_f0_for_frame(local_frame_idx, freq_env, f0_hz_frames)
            for band_idx in range(n_noise_bands):
                csv_file.write(f"{global_frame_idx},{f0_hz:.2f},noise_band,{band_idx},"
                              f"{band_frequencies[band_idx]:.2f},"
                              f"{noise_magnitudes[local_frame_idx, band_idx]:.6f}\n")
    
    return n_samples_total


def single_batch_export(
    input_dir: str = DEFAULT_ENVELOPES_DIR,
    output_dir: str = DEFAULT_BATCH_EXPORTS_DIR,
    output_name: str = 'all_chunks',
    noise_gain: float = 1.0,
    csv_downsample_factor: int = 1,
    max_chunks: Optional[int] = None
) -> Dict[str, Any]:
    """
    Export all chunks combined into single files (memory-efficient streaming version).
    
    Args:
        input_dir: Directory containing envelope files
        output_dir: Directory to save exported files
        output_name: Base name for output files
        noise_gain: Gain factor for noise component
        csv_downsample_factor: Factor to downsample CSV frames
        max_chunks: Maximum number of chunks to process (None = all)
        
    Returns:
        Dictionary with export results
    """
    input_path = Path(input_dir)
    output_path = Path(output_dir)
    
    result = {
        'success': False,
        'npz_file': None,
        'wav_files': {},
        'csv_file': None,
        'n_chunks': 0,
        'total_samples': 0,
        'total_duration_sec': 0.0,
        'errors': []
    }
    
    if not input_path.exists():
        result['errors'].append(f"Input directory not found: {input_dir}")
        print(f"❌ Input directory not found: {input_dir}")
        return result
    
    # Find all envelope files
    envelope_files = sorted(input_path.glob('*_envelopes.npz'))
    
    if not envelope_files:
        result['errors'].append(f"No envelope files found in {input_dir}")
        print(f"❌ No envelope files found in {input_dir}")
        return result
    
    if max_chunks is not None:
        envelope_files = envelope_files[:max_chunks]
    
    print(f"🚀 Single Batch Export - Combining All Chunks (Memory-Efficient)")
    print(f"=" * 60)
    print(f"📁 Input:  {input_dir}")
    print(f"📁 Output: {output_dir}")
    print(f"📋 Chunks to combine: {len(envelope_files)}")
    print(f"🔊 Noise gain: {noise_gain}")
    print(f"📊 CSV downsample factor: {csv_downsample_factor}")
    print(f"=" * 60)
    
    # Create output directory
    output_path.mkdir(parents=True, exist_ok=True)
    
    # Get sample rate from first chunk
    first_data = load_envelope_data(envelope_files[0])
    if first_data is None:
        result['errors'].append("Failed to load first chunk")
        return result
    sample_rate = first_data['sample_rate']
    n_harmonics = first_data['frequency_envelopes'].shape[1]
    del first_data
    gc.collect()
    
    # Open output files for streaming
    wav_harmonic_path = output_path / f'{output_name}_harmonic.wav'
    wav_noise_path = output_path / f'{output_name}_noise.wav'
    wav_combined_path = output_path / f'{output_name}_combined.wav'
    csv_path = output_path / f'{output_name}.csv'
    
    # Track envelope data for NPZ (we need to accumulate this, but it's smaller than audio)
    all_freq_envelopes = []
    all_amp_envelopes = []
    all_noise_mags = []
    
    csv_frame_offset = 0
    total_samples = 0
    
    # Open WAV files for streaming write
    with sf.SoundFile(str(wav_harmonic_path), 'w', samplerate=sample_rate, channels=1, format='WAV') as wav_harmonic, \
         sf.SoundFile(str(wav_noise_path), 'w', samplerate=sample_rate, channels=1, format='WAV') as wav_noise, \
         sf.SoundFile(str(wav_combined_path), 'w', samplerate=sample_rate, channels=1, format='WAV') as wav_combined, \
         open(csv_path, 'w') as csv_file:
        
        # Process each chunk
        for i, envelope_file in enumerate(envelope_files):
            chunk_id = envelope_file.stem.replace('_envelopes', '')
            print(f"\n[{i+1}/{len(envelope_files)}] Processing {chunk_id}...")
            
            # Load envelope data
            data = load_envelope_data(envelope_file)
            if data is None:
                result['errors'].append(f"Failed to load {chunk_id}")
                continue
            
            freq_env = data['frequency_envelopes']
            amp_env = data['amplitude_envelopes']
            chunk_sample_rate = data['sample_rate']
            chunk_frame_rate = data.get('frame_rate', 250.0)
            f0_hz_frames = data.get('f0_hz_frames')
            noise_mags = data['noise_magnitudes_frames']
            
            if freq_env is None or amp_env is None:
                result['errors'].append(f"Missing envelopes in {chunk_id}")
                continue
            
            # Verify consistent sample rate
            if chunk_sample_rate != sample_rate:
                print(f"  ⚠️  Sample rate mismatch: {chunk_sample_rate} vs {sample_rate}")
            
            # Store envelope data for NPZ (smaller than audio)
            all_freq_envelopes.append(freq_env.copy())
            all_amp_envelopes.append(amp_env.copy())
            if noise_mags is not None and noise_mags.size > 0:
                if noise_mags.ndim == 3:
                    noise_mags = noise_mags[0]
                all_noise_mags.append(noise_mags.copy())
            
            # Synthesize audio
            try:
                harmonic_audio, noise_audio, combined_audio = synthesize_audio_from_envelopes(
                    freq_env, amp_env, noise_mags, chunk_sample_rate, noise_gain
                )
                
                # Write audio immediately to disk (streaming)
                wav_harmonic.write(harmonic_audio)
                wav_noise.write(noise_audio)
                wav_combined.write(combined_audio)
                
                total_samples += len(harmonic_audio)
                
                print(f"  ✅ Synthesized {len(harmonic_audio)/chunk_sample_rate:.2f}s of audio")
                
                # Free memory
                del harmonic_audio, noise_audio, combined_audio
                
            except Exception as e:
                result['errors'].append(f"Synthesis failed for {chunk_id}: {e}")
                print(f"  ❌ Synthesis failed: {e}")
                continue
            
            # Write CSV data immediately to disk
            n_frames = write_csv_chunk(
                csv_file,
                freq_env, amp_env, noise_mags, chunk_sample_rate,
                chunk_index=i,
                frame_offset=csv_frame_offset,
                downsample_factor=csv_downsample_factor,
                write_header=(i == 0),
                write_metadata=(i == 0),
                frame_rate=chunk_frame_rate,
                f0_hz_frames=f0_hz_frames,
            )
            csv_frame_offset += n_frames
            
            result['n_chunks'] += 1
            
            # Free memory
            del data, freq_env, amp_env, noise_mags
            gc.collect()
    
    if result['n_chunks'] == 0:
        result['errors'].append("No chunks were successfully processed")
        print(f"\n❌ No chunks were successfully processed")
        return result
    
    result['total_samples'] = total_samples
    result['total_duration_sec'] = total_samples / sample_rate
    
    print(f"\n{'=' * 60}")
    print(f"📦 Finalizing {result['n_chunks']} chunks...")
    print(f"  Total samples: {result['total_samples']:,}")
    print(f"  Total duration: {result['total_duration_sec']:.2f}s")
    
    # Save NPZ file
    npz_output = output_path / f'{output_name}.npz'
    try:
        combined_freq_env = np.concatenate(all_freq_envelopes, axis=0)
        combined_amp_env = np.concatenate(all_amp_envelopes, axis=0)
        
        if all_noise_mags:
            combined_noise_mags = np.concatenate(all_noise_mags, axis=0)
        else:
            combined_noise_mags = np.array([])
        
        np.savez_compressed(
            str(npz_output),
            frequency_envelopes=combined_freq_env,
            amplitude_envelopes=combined_amp_env,
            sample_rate=np.array(sample_rate, dtype=np.int32),
            noise_magnitudes_frames=combined_noise_mags,
            n_chunks=np.array(result['n_chunks'], dtype=np.int32),
        )
        result['npz_file'] = str(npz_output)
        print(f"\n✅ NPZ: {npz_output.name}")
        print(f"   Envelope shape: {combined_freq_env.shape}")
        
        # Free memory
        del combined_freq_env, combined_amp_env, combined_noise_mags
        del all_freq_envelopes, all_amp_envelopes, all_noise_mags
        gc.collect()
        
    except Exception as e:
        result['errors'].append(f"NPZ export failed: {e}")
        print(f"❌ NPZ export failed: {e}")
    
    # Record WAV file paths
    result['wav_files']['harmonic'] = str(wav_harmonic_path)
    result['wav_files']['noise'] = str(wav_noise_path)
    result['wav_files']['combined'] = str(wav_combined_path)
    result['csv_file'] = str(csv_path)
    
    print(f"✅ WAV (harmonic): {wav_harmonic_path.name}")
    print(f"✅ WAV (noise): {wav_noise_path.name}")
    print(f"✅ WAV (combined): {wav_combined_path.name}")
    print(f"✅ CSV: {csv_path.name}")
    
    # Determine success
    result['success'] = (result['npz_file'] is not None and 
                        len(result['wav_files']) == 3 and 
                        result['csv_file'] is not None)
    
    # Final summary
    print(f"\n{'=' * 60}")
    print(f"📊 Export Summary")
    print(f"{'=' * 60}")
    
    if result['success']:
        print(f"✅ SUCCESS - All files exported!")
    else:
        print(f"⚠️  Partial success - Some errors occurred")
        for error in result['errors']:
            print(f"   • {error}")
    
    print(f"\n📁 Output files in: {output_dir}")
    print(f"   • {output_name}.npz")
    print(f"   • {output_name}_harmonic.wav")
    print(f"   • {output_name}_noise.wav")
    print(f"   • {output_name}_combined.wav")
    print(f"   • {output_name}.csv")
    print(f"\n🎵 Total duration: {result['total_duration_sec']:.2f} seconds")
    print(f"📋 Chunks combined: {result['n_chunks']}")
    
    return result


def main():
    """Main entry point with argument parsing."""
    parser = argparse.ArgumentParser(
        description='Single Batch Export - Combine all chunks into single files',
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""
Examples:
  # Basic export (all chunks combined)
  python single_batch_export.py
  
  # Custom directories and output name
  python single_batch_export.py -i ./envelopes -o ./exports --name my_export
  
  # Export only first 5 chunks with downsampled CSV
  python single_batch_export.py --max_chunks 5 --csv_downsample 10
  
  # Adjust noise level
  python single_batch_export.py --noise_gain 0.5
"""
    )
    
    parser.add_argument(
        '--input_dir', '-i',
        type=str,
        default=DEFAULT_ENVELOPES_DIR,
        help=f'Input directory containing envelope files (default: {DEFAULT_ENVELOPES_DIR})'
    )
    
    parser.add_argument(
        '--output_dir', '-o',
        type=str,
        default=DEFAULT_BATCH_EXPORTS_DIR,
        help=f'Output directory for exported files (default: {DEFAULT_BATCH_EXPORTS_DIR})'
    )
    
    parser.add_argument(
        '--name', '-n',
        type=str,
        default='all_chunks',
        help='Base name for output files (default: all_chunks)'
    )
    
    parser.add_argument(
        '--noise_gain',
        type=float,
        default=1.0,
        help='Noise gain factor (default: 1.0)'
    )
    
    parser.add_argument(
        '--csv_downsample',
        type=int,
        default=1,
        help='Downsample factor for CSV export (default: 1, no downsampling)'
    )
    
    parser.add_argument(
        '--max_chunks',
        type=int,
        default=None,
        help='Maximum number of chunks to process (default: all)'
    )
    
    args = parser.parse_args()
    
    # Run export
    result = single_batch_export(
        input_dir=args.input_dir,
        output_dir=args.output_dir,
        output_name=args.name,
        noise_gain=args.noise_gain,
        csv_downsample_factor=args.csv_downsample,
        max_chunks=args.max_chunks
    )
    
    # Exit with error code if export failed
    if not result['success']:
        sys.exit(1)


if __name__ == '__main__':
    main()
