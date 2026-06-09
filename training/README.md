# DDSP training workspace

Self-contained training layout (mirrors `TRAINING_TEMPLATE`). Run all steps from this directory.

## Layout

```
training/
├── 0-start_docker.sh          # start GPU container (mounts repo → /app)
├── 1-start_training.sh        # prepare tfrecord + train (inside container)
├── 2-chunks2envelopes.py      # checkpoint → envelopes/*.npz
├── 3-envelopes2csv.py           # envelopes → csv_exports/*.csv
├── simple_chunk_analysis.py
├── timbre_transfer.py
├── downsample_csv.py            → ../python/
├── single_batch_export.py       → ../python/
├── enrich_spectrum.py           → ../python/
├── modify_envelopes.py          → ../python/
├── paths.py                     # shared path constants
├── ginn/                        → ../ginn/
├── ddsp_main_docker2/           # Docker image definition
├── source_audio/                # put .wav training files here
├── prepared/                    # tfrecord shards
├── training_out/                # checkpoints
├── envelopes/                   # extracted .npz envelopes
├── csv_exports/                 # unified CSV per chunk
└── batch_exports/               # combined batch export output
```

## Workflow

### 1. Docker (GPU training)

```bash
cd /path/to/ddsp2sc/training
./0-start_docker.sh
# inside container:
./1-start_training.sh
```

Place source audio in `source_audio/` before step 1.

### 2. Envelopes (after training)

```bash
conda activate finetune
cd training
python 2-chunks2envelopes.py
```

### 3. CSV export

```bash
python 3-envelopes2csv.py --all-chunks
# or one chunk:
python 3-envelopes2csv.py --chunk-key envelopes/chunk_00
```

### 4. Optional: enrich + batch export

```bash
python enrich_spectrum.py --input envelopes/chunk_00_envelopes.npz --output envelopes/chunk_00_enriched.npz
python single_batch_export.py --name chunk_02_enriched_unified
```

### 5. Playback (SuperCollider)

Copy or symlink a unified CSV to `../examples/`, then run `../sc/harmonic_noise_unified_controller_bouncing.scd`.

## Paths

- **Local:** defaults resolve to this `training/` folder via `paths.py`
- **Docker:** repo mounted at `/app`, workdir `/app/training`, gin configs at `/app/ginn`

See `../docs/` for CSV format, CLI options, and downsampling guides.
