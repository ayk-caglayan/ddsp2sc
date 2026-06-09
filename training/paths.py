"""Paths for the self-contained training workspace under ddsp2sc/training/."""

from pathlib import Path

TRAINING_ROOT = Path(__file__).resolve().parent
REPO_ROOT = TRAINING_ROOT.parent
GINN_ROOT = REPO_ROOT / "ginn"
PYTHON_ROOT = REPO_ROOT / "python"

SOURCE_AUDIO = TRAINING_ROOT / "source_audio"
PREPARED = TRAINING_ROOT / "prepared"
TRAINING_OUT = TRAINING_ROOT / "training_out"
ENVELOPES = TRAINING_ROOT / "envelopes"
CSV_EXPORTS = TRAINING_ROOT / "csv_exports"
BATCH_EXPORTS = TRAINING_ROOT / "batch_exports"

DEFAULT_TFRECORD_PATTERN = str(PREPARED / "temp.tfrecord*")
DEFAULT_MODEL_DIR = str(TRAINING_OUT)
DEFAULT_ENVELOPES_DIR = str(ENVELOPES)
DEFAULT_CSV_EXPORTS_DIR = str(CSV_EXPORTS)
DEFAULT_BATCH_EXPORTS_DIR = str(BATCH_EXPORTS)
