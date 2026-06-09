#!/bin/bash
# Run inside the Docker container (0-start_docker.sh). Paths match TRAINING_TEMPLATE layout.
set -euo pipefail

ddsp_prepare_tfrecord \
  --input_audio_filepatterns=/app/training/source_audio/*wav \
  --output_tfrecord_path=/app/training/prepared/temp.tfrecord \
  --num_shards=10 \
  --sample_rate=16000 \
  --example_secs=4 \
  --alsologtostderr

while true; do
  ddsp_run \
    --mode=train \
    --save_dir=/app/training/training_out \
    --gin_file=/app/ginn/models/solo_instrument.gin \
    --gin_file=/app/ginn/datasets/tfrecord.gin \
    --gin_file=/app/ginn/eval/basic_f0_ld.gin \
    --gin_param="TFRecordProvider.file_pattern='/app/training/prepared/temp.tfrecord*'" \
    --gin_param="TFRecordProvider.example_secs=4" \
    --gin_param="batch_size=8" \
    --alsologtostderr
  sleep 2
done
