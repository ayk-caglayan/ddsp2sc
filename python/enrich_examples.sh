#!/bin/bash
# Example usage of spectral enrichment for DDSP envelopes

echo "=== Spectral Enrichment Examples ==="
echo ""

# Example 1: Single file with default settings (44.1 kHz)
echo "Example 1: Basic enrichment (44.1 kHz)"
python enrich_spectrum.py \
  --input envelopes/chunk_00_envelopes.npz \
  --output envelopes/chunk_00_enriched.npz

echo ""

# Example 2: Single file with custom sample rate (48 kHz)
echo "Example 2: Enrich to 48 kHz"
python enrich_spectrum.py \
  --input envelopes/chunk_00_envelopes.npz \
  --output envelopes/chunk_00_enriched_48k.npz \
  --sample_rate 48000

echo ""

# Example 3: Vocal/voice settings
echo "Example 3: Vocal optimized settings"
python enrich_spectrum.py \
  --input envelopes/chunk_00_envelopes.npz \
  --output envelopes/chunk_00_vocal.npz \
  --harmonic_gain 0.5 \
  --sbr_gain 0.4 \
  --noise_hf_gain 0.3 \
  --decay_per_octave 6

echo ""

# Example 4: Brass instrument settings
echo "Example 4: Brass optimized settings"
python enrich_spectrum.py \
  --input envelopes/chunk_00_envelopes.npz \
  --output envelopes/chunk_00_brass.npz \
  --harmonic_gain 0.7 \
  --sbr_gain 0.25 \
  --noise_hf_gain 0.2 \
  --decay_per_octave 4

echo ""

# Example 5: Batch process all files
echo "Example 5: Batch process all envelope files"
python enrich_spectrum.py \
  --batch envelopes/ \
  --suffix _enriched \
  --sample_rate 44100 \
  --harmonic_gain 0.5 \
  --sbr_gain 0.3 \
  --noise_hf_gain 0.25

echo ""

# Example 6: High-resolution batch (96 kHz)
echo "Example 6: High-resolution batch (96 kHz)"
python enrich_spectrum.py \
  --batch envelopes/ \
  --suffix _96k \
  --sample_rate 96000 \
  --quiet

echo ""
echo "=== Examples Complete ==="

