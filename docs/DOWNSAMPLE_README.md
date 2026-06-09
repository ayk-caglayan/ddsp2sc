# CSV Downsampler

A Python script to dramatically reduce CSV file sizes for experimentation purposes.

## Installation

Make sure you have pandas installed:
```bash
pip install pandas
```

## Usage

### Basic Examples

**1. Temporal Downsampling (Keep every 10th frame):**
```bash
python3 downsample_csv.py input.csv --frame-step 10
```
This reduces file size by ~90% by keeping only 10% of frames.

**2. Component Downsampling (Reduce harmonics and noise bands):**
```bash
python3 downsample_csv.py input.csv --max-harmonics 20 --max-noise-bands 30
```

**3. Aggressive Downsampling (Combine both methods):**
```bash
python3 downsample_csv.py input.csv --frame-step 20 --max-harmonics 10 --max-noise-bands 15
```
This can reduce file size by 95-99%!

**4. Specify output file:**
```bash
python3 downsample_csv.py input.csv -o output_small.csv --frame-step 5
```

**5. Quick mode (auto-generates output filename):**
```bash
python3 downsample_csv.py input.csv --frame-step 10
# Creates: input_f10.csv
```

## Parameters

| Parameter | Description | Example |
|-----------|-------------|---------|
| `--frame-step N` | Keep every Nth frame | `--frame-step 10` = 10x reduction |
| `--max-harmonics N` | Keep only first N harmonics | `--max-harmonics 20` |
| `--max-noise-bands N` | Keep only first N noise bands | `--max-noise-bands 30` |
| `-o, --output FILE` | Output filename | `-o small.csv` |
| `-q, --quiet` | Suppress detailed output | `-q` |

## File Format Support

The script automatically detects two CSV formats:

### Unified Format
```
frame_index, component_type, component_index, frequency, value
0, harmonic, 0, 440.0, 0.5
0, harmonic, 1, 880.0, 0.3
0, noise_band, 0, 100.0, 0.1
```

### Simple Format
```
partial_index, frequency, amplitude
0, 440.0, 0.5
0, 880.0, 0.3
```

## Size Reduction Examples

### Conservative (Good for testing):
```bash
python3 downsample_csv.py large_file.csv --frame-step 5
```
- Original: 500 frames → 100 frames
- Size reduction: ~80%
- Use case: Quick experimentation

### Moderate (Good for prototyping):
```bash
python3 downsample_csv.py large_file.csv --frame-step 10 --max-harmonics 30 --max-noise-bands 35
```
- Original: 1000 frames, 60 harmonics, 65 noise bands
- Result: 100 frames, 30 harmonics, 35 noise bands
- Size reduction: ~95%
- Use case: Algorithm development

### Aggressive (Good for quick sketches):
```bash
python3 downsample_csv.py large_file.csv --frame-step 20 --max-harmonics 10 --max-noise-bands 15
```
- Original: 1000 frames, 60 harmonics, 65 noise bands
- Result: 50 frames, 10 harmonics, 15 noise bands
- Size reduction: ~98%
- Use case: Initial concept testing

## Frame Index Renumbering

**Important**: After downsampling, the script automatically renumbers the `frame_index` (or `partial_index`) to be sequential starting from 0.

- **Before**: If you keep every 10th frame, frame indices would be: 0, 10, 20, 30, 40...
- **After**: Frame indices are renumbered to: 0, 1, 2, 3, 4...

This ensures the downsampled CSV is properly formatted for visualization and sonification tools that expect sequential frame indices.

## Output

The script provides detailed information about:
- Original and output file sizes (in MB)
- Number of frames before/after
- Number of components before/after
- Percentage size reduction
- Frame index renumbering (old range → new range)

Example output:
```
🔍 Detected format: Unified (harmonics + noise bands)
📖 Reading input file: input.csv
   Original shape: (125000, 5)
   Original size: 45.32 MB

📊 Input file statistics:
   Total frames: 1000
   Harmonics per frame: 60
   Noise bands per frame: 65

🔽 Temporal downsampling (frame_step=10):
   1000 frames → 100 frames

🔽 Harmonic downsampling:
   60 harmonics → 20 harmonics

🔽 Noise band downsampling:
   65 noise bands → 30 noise bands

🔢 Renumbered frame_index: 0...990 → 0...99

💾 Writing output file: input_f10_h20_n30.csv
   Output shape: (5000, 5)
   Output size: 1.81 MB

✅ Size reduction: 96.0%
   (45.32 MB → 1.81 MB)
```

## Tips

1. **Start aggressive**: For initial experimentation, use `--frame-step 20` or higher
2. **Preserve quality for final tests**: Use `--frame-step 2` or `--frame-step 5` for validation
3. **Low harmonics matter most**: Keep at least 5-10 harmonics for recognizable timbre
4. **Noise is optional**: Can reduce noise bands significantly or remove entirely for quick tests
5. **Auto-naming**: Omit `-o` to get descriptive auto-generated filenames

## Script Location

`/home/ayk/training/davul300925_3/downsample_csv.py`

