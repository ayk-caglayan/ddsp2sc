# CSV Export Format Guide

## Overview

The `envelopes2csv.py` script now exports a **unified CSV format** that synchronizes harmonics and noise bands by frame index, making it easy for sonifiers to control all synthesis parameters correctly.

## Unified CSV Format

### Structure

```csv
# frame_rate=250.5681818181818,sample_rate=44100
frame_index,f0_hz,component_type,component_index,frequency,value
0,203.77,harmonic,0,203.77,0.000577
0,203.77,harmonic,1,407.53,0.006631
...
0,203.77,noise_band,0,123.08,0.001200
...
```

### Columns

| Column | Type | Description |
|--------|------|-------------|
| `frame_index` | int | Time frame index (0 to n_frames-1). All components at the same frame are synchronized. |
| `f0_hz` | float | Fundamental frequency (Hz) for this frame, repeated on every row at that frame |
| `component_type` | string | Either `'harmonic'` or `'noise_band'` |
| `component_index` | int | Component number within its type (0-59 for harmonics, 0-64 for noise bands) |
| `frequency` | float | Frequency in Hz. For harmonics: actual instantaneous frequency. For noise bands: center frequency of the band. |
| `value` | float | For harmonics: amplitude. For noise bands: magnitude (filter energy). |

### Metadata line

The first line is a comment (starts with `#`) carrying timing metadata:

- `frame_rate` — control frames per second (float)
- `sample_rate` — audio sample rate used for noise band layout (Hz)

### Formatting

- `f0_hz` and `frequency`: 2 decimal places
- `value`: 6 decimal places

Canonical implementation: `python/unified_csv_format.py`

## Key Differences: Harmonics vs Noise Bands

### Harmonics
- **Type**: Deterministic sinusoids
- **Frequency**: Precise, time-varying frequency trajectory
- **Value**: Amplitude of the sine wave
- **Synthesis**: Each row → one sine oscillator at one time frame
- **Example row**: `frame_index=0, component_type='harmonic', component_index=5, frequency=1222.60, value=0.001098`

### Noise Bands
- **Type**: Stochastic filtered noise
- **Frequency**: Fixed center frequency for each band (linearly spaced 0 Hz to Nyquist)
- **Value**: Magnitude controlling the filter energy for this band
- **Synthesis**: All bands at one frame → shape the noise filter spectrum
- **Example row**: `frame_index=0, component_type='noise_band', component_index=32, frequency=3938.46, value=0.000256`

## Data from .npz Files

### Source Data
- **Harmonics**: `frequency_envelopes[samples, harmonics]`, `amplitude_envelopes[samples, harmonics]`
- **Noise**: `noise_magnitudes_frames[batch, frames, bands]` - extracted directly from DDSP model output

### Model Configuration

From `ginn/models/solo_instrument.gin`:
```gin
RnnFcDecoder.output_splits = (('amps', 1),
                              ('harmonic_distribution', 60),
                              ('noise_magnitudes', 65))
```

**Current Model:**
- **60 harmonics** (harmonic_distribution parameter)
- **65 noise bands** (noise_magnitudes parameter)

**Important**: If you modify the .gin file (e.g., change to 40 harmonics or 128 noise bands), the script will automatically detect and adapt to the new dimensions from the .npz files.

### Noise Band Details
- Default shape: `(1, 1000, 65)` means:
  - 1000 time frames (at model frame rate, typically ~62.5 Hz)
  - 65 frequency bands (STFT-based, linear spacing from 0 to Nyquist)
- Automatically resampled to match harmonic sample rate if needed
- Band frequencies computed as: `np.linspace(0, sample_rate/2, n_bands)`
- Number of bands is automatically detected from actual data shape

## Usage Examples

### Reading the CSV

```python
import pandas as pd

# Load unified CSV
df = pd.read_csv('chunk_00_unified.csv')

# Separate harmonics and noise
harmonics = df[df['component_type'] == 'harmonic']
noise_bands = df[df['component_type'] == 'noise_band']

# Get all data for a specific frame
frame_0 = df[df['frame_index'] == 0]
frame_0_harmonics = frame_0[frame_0['component_type'] == 'harmonic']
frame_0_noise = frame_0[frame_0['component_type'] == 'noise_band']
```

### Sonifier Implementation Pattern

```python
def synthesize_from_csv(csv_path, sample_rate=16000):
    df = pd.read_csv(csv_path)
    
    # Get unique frames
    frames = df['frame_index'].unique()
    
    for frame_idx in frames:
        frame_data = df[df['frame_index'] == frame_idx]
        
        # Process harmonics
        harmonics = frame_data[frame_data['component_type'] == 'harmonic']
        for _, row in harmonics.iterrows():
            harmonic_idx = row['component_index']
            freq = row['frequency']
            amp = row['value']
            # Add to oscillator bank: osc[harmonic_idx].set(freq, amp)
        
        # Process noise bands
        noise_bands = frame_data[frame_data['component_type'] == 'noise_band']
        if len(noise_bands) > 0:
            band_magnitudes = noise_bands.sort_values('component_index')['value'].values
            # Apply to filtered noise: noise_filter.set_magnitudes(band_magnitudes)
```

### Computing Aggregate Noise Features

```python
def compute_noise_features(noise_bands_df):
    """Compute spectral features from noise band data."""
    
    results = []
    for frame_idx in noise_bands_df['frame_index'].unique():
        frame_noise = noise_bands_df[noise_bands_df['frame_index'] == frame_idx].sort_values('component_index')
        
        freqs = frame_noise['frequency'].values
        mags = frame_noise['value'].values
        
        # RMS amplitude (overall energy)
        rms = np.sqrt(np.mean(mags**2))
        
        # Spectral centroid (brightness)
        centroid = np.sum(freqs * mags) / (np.sum(mags) + 1e-10)
        
        # Spectral bandwidth (spread)
        bandwidth = np.sqrt(np.sum(((freqs - centroid)**2) * mags) / (np.sum(mags) + 1e-10))
        
        results.append({
            'frame_index': frame_idx,
            'rms_amplitude': rms,
            'spectral_centroid': centroid,
            'spectral_bandwidth': bandwidth
        })
    
    return pd.DataFrame(results)
```

## Benefits of Unified Format

1. **Synchronized by frame**: Both harmonics and noise bands share the same `frame_index`, ensuring perfect temporal alignment
2. **Single file**: No need to manage separate files and worry about synchronization
3. **Easy filtering**: Use `component_type` to separate harmonics from noise
4. **Complete information**: All synthesis parameters in one place
5. **Sonifier-friendly**: Sequential frame processing with all needed data

## Export Functions

### `export_unified_csv(chunks, chunk_key)`
Main function - exports complete synchronized data with both harmonics and noise bands.

### `export_simple_csv(chunks, chunk_key)`
Legacy function - exports only harmonics without noise (simpler format).

### `export_csv(chunks, chunk_key)`
Deprecated - old format that duplicated single noise value across harmonics (not recommended).

## File Naming

Format: `{chunk_name}_unified_{timestamp}.csv`

Example: `oscbank_out2_chunk_00_unified_20250930_143022.csv`
