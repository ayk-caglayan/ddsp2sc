#!/bin/bash
# Mount the ddsp2sc repo; run commands from training/ (same layout as TRAINING_TEMPLATE).
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
docker run -it --rm \
  --gpus all \
  -v "$REPO_ROOT":/app \
  -w /app/training \
  -p 8888:8888 \
  ddsp_main:02
