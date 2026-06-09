#!/usr/bin/env python3
"""
Downsample CSV files to reduce size for experimentation.

This script can reduce CSV file size by:
1. Temporal downsampling: Keep every Nth frame
2. Component downsampling: Reduce number of harmonics and/or noise bands
3. Combination: Apply both methods for maximum size reduction

Supports both unified format (with component_type) and simple formats.
"""

import pandas as pd
import argparse
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from unified_csv_format import (
    read_csv_metadata,
    write_unified_csv,
    UNIFIED_CSV_COLUMNS,
)


def get_file_size_mb(file_path):
    """Get file size in megabytes."""
    return os.path.getsize(file_path) / (1024 * 1024)


def downsample_unified_csv(input_file, output_file, 
                           frame_step=1, 
                           max_harmonics=None, 
                           max_noise_bands=None,
                           verbose=True):
    """
    Downsample a unified CSV file (frame_index, f0_hz, component_type, component_index, frequency, value).
    
    Args:
        input_file: Path to input CSV file
        output_file: Path to output CSV file
        frame_step: Keep every Nth frame (1 = keep all, 2 = keep every other frame, etc.)
        max_harmonics: Maximum number of harmonics to keep (None = keep all)
        max_noise_bands: Maximum number of noise bands to keep (None = keep all)
        verbose: Print detailed information
    
    Returns:
        Tuple of (input_size_mb, output_size_mb, reduction_percent)
    """
    if verbose:
        print(f"📖 Reading input file: {input_file}")
    
    metadata, _ = read_csv_metadata(input_file)
    frame_rate = metadata.get('frame_rate', 250.0)
    sample_rate = metadata.get('sample_rate', 44100.0)
    
    df = pd.read_csv(input_file, comment='#')
    input_size = get_file_size_mb(input_file)
    
    if verbose:
        print(f"   Original shape: {df.shape}")
        print(f"   Original size: {input_size:.2f} MB")
    
    missing = [c for c in UNIFIED_CSV_COLUMNS if c not in df.columns]
    if missing:
        raise ValueError(
            "This doesn't appear to be a unified format CSV file. "
            f"Missing columns: {missing}"
        )
    
    # Get statistics
    total_frames = df['frame_index'].max() + 1
    harmonics_df = df[df['component_type'] == 'harmonic']
    noise_df = df[df['component_type'] == 'noise_band']
    
    if len(harmonics_df) > 0:
        n_harmonics = harmonics_df['component_index'].max() + 1
    else:
        n_harmonics = 0
    
    if len(noise_df) > 0:
        n_noise_bands = noise_df['component_index'].max() + 1
    else:
        n_noise_bands = 0
    
    if verbose:
        print(f"\n📊 Input file statistics:")
        print(f"   Total frames: {total_frames}")
        print(f"   Harmonics per frame: {n_harmonics}")
        print(f"   Noise bands per frame: {n_noise_bands}")
    
    # Apply downsampling
    filters = []
    
    # Temporal downsampling: keep every Nth frame
    if frame_step > 1:
        keep_frames = df['frame_index'] % frame_step == 0
        filters.append(keep_frames)
        if verbose:
            new_frame_count = total_frames // frame_step + (1 if total_frames % frame_step else 0)
            print(f"\n🔽 Temporal downsampling (frame_step={frame_step}):")
            print(f"   {total_frames} frames → {new_frame_count} frames")
    
    # Component downsampling: reduce harmonics
    if max_harmonics is not None and n_harmonics > max_harmonics:
        harmonic_filter = (df['component_type'] != 'harmonic') | (df['component_index'] < max_harmonics)
        filters.append(harmonic_filter)
        if verbose:
            print(f"\n🔽 Harmonic downsampling:")
            print(f"   {n_harmonics} harmonics → {max_harmonics} harmonics")
    
    # Component downsampling: reduce noise bands
    if max_noise_bands is not None and n_noise_bands > max_noise_bands:
        noise_filter = (df['component_type'] != 'noise_band') | (df['component_index'] < max_noise_bands)
        filters.append(noise_filter)
        if verbose:
            print(f"\n🔽 Noise band downsampling:")
            print(f"   {n_noise_bands} noise bands → {max_noise_bands} noise bands")
    
    # Apply all filters
    if filters:
        combined_filter = filters[0]
        for f in filters[1:]:
            combined_filter = combined_filter & f
        df_downsampled = df[combined_filter].copy()
    else:
        df_downsampled = df.copy()
        if verbose:
            print("\n⚠️  No downsampling applied (using original data)")
    
    # Renumber frame_index sequentially (0, 1, 2, 3, ...)
    if frame_step > 1 or filters:
        # Get unique old frame indices
        unique_old_frames = sorted(df_downsampled['frame_index'].unique())
        # Create mapping: old_frame -> new_frame (0, 1, 2, ...)
        frame_mapping = {old: new for new, old in enumerate(unique_old_frames)}
        # Apply the mapping
        df_downsampled['frame_index'] = df_downsampled['frame_index'].map(frame_mapping)
        
        if verbose and frame_step > 1:
            print(f"\n🔢 Renumbered frame_index: {unique_old_frames[0]}...{unique_old_frames[-1]} → 0...{len(unique_old_frames)-1}")
    
    if frame_step > 1:
        frame_rate = frame_rate / frame_step
    
    if verbose:
        print(f"\n💾 Writing output file: {output_file}")
    
    write_unified_csv(output_file, df_downsampled, frame_rate, sample_rate)
    output_size = get_file_size_mb(output_file)
    
    reduction_percent = ((input_size - output_size) / input_size) * 100 if input_size > 0 else 0
    
    if verbose:
        print(f"   Output shape: {df_downsampled.shape}")
        print(f"   Output size: {output_size:.2f} MB")
        print(f"\n✅ Size reduction: {reduction_percent:.1f}%")
        print(f"   ({input_size:.2f} MB → {output_size:.2f} MB)")
    
    return input_size, output_size, reduction_percent


def downsample_simple_csv(input_file, output_file, 
                          frame_step=1,
                          max_harmonics=None,
                          verbose=True):
    """
    Downsample a simple CSV file (partial_index, frequency, amplitude).
    
    Args:
        input_file: Path to input CSV file
        output_file: Path to output CSV file
        frame_step: Keep every Nth frame
        max_harmonics: Not used for simple format (all harmonics are mixed)
        verbose: Print detailed information
    
    Returns:
        Tuple of (input_size_mb, output_size_mb, reduction_percent)
    """
    if verbose:
        print(f"📖 Reading input file: {input_file}")
    
    df = pd.read_csv(input_file, comment='#')
    input_size = get_file_size_mb(input_file)
    
    if verbose:
        print(f"   Original shape: {df.shape}")
        print(f"   Original size: {input_size:.2f} MB")
    
    # Check format
    if 'partial_index' not in df.columns:
        raise ValueError("This doesn't appear to be a simple format CSV file. "
                       "Expected column: partial_index")
    
    # Apply temporal downsampling
    if frame_step > 1:
        df_downsampled = df[df['partial_index'] % frame_step == 0].copy()
        if verbose:
            total_frames = df['partial_index'].max() + 1
            new_frame_count = total_frames // frame_step + (1 if total_frames % frame_step else 0)
            print(f"\n🔽 Temporal downsampling (frame_step={frame_step}):")
            print(f"   {total_frames} frames → {new_frame_count} frames")
    else:
        df_downsampled = df.copy()
        if verbose:
            print("\n⚠️  No downsampling applied (using original data)")
    
    # Renumber partial_index sequentially (0, 1, 2, 3, ...)
    if frame_step > 1:
        # Get unique old frame indices
        unique_old_frames = sorted(df_downsampled['partial_index'].unique())
        # Create mapping: old_frame -> new_frame (0, 1, 2, ...)
        frame_mapping = {old: new for new, old in enumerate(unique_old_frames)}
        # Apply the mapping
        df_downsampled['partial_index'] = df_downsampled['partial_index'].map(frame_mapping)
        
        if verbose:
            print(f"\n🔢 Renumbered partial_index: {unique_old_frames[0]}...{unique_old_frames[-1]} → 0...{len(unique_old_frames)-1}")
    
    # Save downsampled CSV
    if verbose:
        print(f"\n💾 Writing output file: {output_file}")
    
    df_downsampled.to_csv(output_file, index=False, float_format='%.6f')
    output_size = get_file_size_mb(output_file)
    
    # Calculate reduction
    reduction_percent = ((input_size - output_size) / input_size) * 100 if input_size > 0 else 0
    
    if verbose:
        print(f"   Output shape: {df_downsampled.shape}")
        print(f"   Output size: {output_size:.2f} MB")
        print(f"\n✅ Size reduction: {reduction_percent:.1f}%")
        print(f"   ({input_size:.2f} MB → {output_size:.2f} MB)")
    
    return input_size, output_size, reduction_percent


def auto_detect_and_downsample(input_file, output_file=None, **kwargs):
    """
    Auto-detect CSV format and apply appropriate downsampling.
    
    Args:
        input_file: Path to input CSV file
        output_file: Path to output CSV file (auto-generated if None)
        **kwargs: Downsampling parameters
    """
    # Auto-generate output filename if not provided
    if output_file is None:
        input_path = Path(input_file)
        frame_step = kwargs.get('frame_step', 1)
        max_harmonics = kwargs.get('max_harmonics', None)
        max_noise = kwargs.get('max_noise_bands', None)
        
        suffix_parts = []
        if frame_step > 1:
            suffix_parts.append(f"f{frame_step}")
        if max_harmonics is not None:
            suffix_parts.append(f"h{max_harmonics}")
        if max_noise is not None:
            suffix_parts.append(f"n{max_noise}")
        
        suffix = "_" + "_".join(suffix_parts) if suffix_parts else "_downsampled"
        output_file = input_path.parent / f"{input_path.stem}{suffix}{input_path.suffix}"
    
    # Read first row to detect format
    df_sample = pd.read_csv(input_file, nrows=1, comment='#')
    
    if 'component_type' in df_sample.columns and 'f0_hz' in df_sample.columns:
        print("🔍 Detected format: Unified (harmonics + noise bands)")
        return downsample_unified_csv(input_file, str(output_file), **kwargs)
    elif 'partial_index' in df_sample.columns:
        print("🔍 Detected format: Simple (harmonics only)")
        return downsample_simple_csv(input_file, str(output_file), **kwargs)
    else:
        raise ValueError("Unknown CSV format. Expected 'component_type' or 'partial_index' column.")


def main():
    parser = argparse.ArgumentParser(
        description="Downsample CSV files to reduce size for experimentation",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""
Examples:
  # Keep every 10th frame (10x temporal downsampling)
  %(prog)s input.csv --frame-step 10
  
  # Keep first 20 harmonics and 30 noise bands
  %(prog)s input.csv --max-harmonics 20 --max-noise-bands 30
  
  # Aggressive downsampling: every 20th frame, 10 harmonics, 15 noise bands
  %(prog)s input.csv --frame-step 20 --max-harmonics 10 --max-noise-bands 15
  
  # Specify output file
  %(prog)s input.csv -o output.csv --frame-step 5
        """
    )
    
    parser.add_argument('input_file', type=str,
                       help='Path to input CSV file')
    parser.add_argument('-o', '--output', type=str, default=None,
                       help='Path to output CSV file (auto-generated if not specified)')
    parser.add_argument('--frame-step', type=int, default=1,
                       help='Keep every Nth frame (1=all, 2=half, 10=10%%, etc.)')
    parser.add_argument('--max-harmonics', type=int, default=None,
                       help='Maximum number of harmonics to keep (None=all)')
    parser.add_argument('--max-noise-bands', type=int, default=None,
                       help='Maximum number of noise bands to keep (None=all)')
    parser.add_argument('-q', '--quiet', action='store_true',
                       help='Suppress detailed output')
    
    args = parser.parse_args()
    
    # Validate input file
    if not os.path.exists(args.input_file):
        print(f"❌ Error: Input file not found: {args.input_file}")
        return 1
    
    # Run downsampling
    try:
        print("=" * 70)
        print("🎯 CSV Downsampler")
        print("=" * 70)
        
        auto_detect_and_downsample(
            args.input_file,
            args.output,
            frame_step=args.frame_step,
            max_harmonics=args.max_harmonics,
            max_noise_bands=args.max_noise_bands,
            verbose=not args.quiet
        )
        
        print("\n" + "=" * 70)
        print("✅ Downsampling complete!")
        print("=" * 70)
        
    except Exception as e:
        print(f"\n❌ Error: {e}")
        return 1
    
    return 0


if __name__ == "__main__":
    exit(main())

