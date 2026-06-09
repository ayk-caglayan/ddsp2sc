"""
Canonical unified CSV format for DDSP envelope export and SuperCollider import.

Reference layout (chunk_02_enriched_unified_*.csv):

    # frame_rate=250.5681818181818,sample_rate=44100
    frame_index,f0_hz,component_type,component_index,frequency,value
    0,203.77,harmonic,0,203.77,0.000577
    0,203.77,noise_band,0,123.45,0.001200
"""

from __future__ import annotations

import re
from pathlib import Path
from typing import Dict, Optional, Tuple

import pandas as pd

UNIFIED_CSV_HEADER = (
    "frame_index,f0_hz,component_type,component_index,frequency,value"
)
UNIFIED_CSV_COLUMNS = UNIFIED_CSV_HEADER.split(",")
COMPONENT_HARMONIC = "harmonic"
COMPONENT_NOISE_BAND = "noise_band"


def parse_metadata_line(line: str) -> Dict[str, float]:
    """Parse ``# frame_rate=250.5,sample_rate=44100`` into a dict."""
    meta: Dict[str, float] = {}
    if not line or not line.lstrip().startswith("#"):
        return meta
    body = line.lstrip()[1:]
    for pair in body.split(","):
        pair = pair.strip()
        if "=" not in pair:
            continue
        key, value = pair.split("=", 1)
        key = key.strip()
        try:
            meta[key] = float(value.strip())
        except ValueError:
            continue
    return meta


def format_metadata_line(frame_rate: float, sample_rate: float) -> str:
    sr = int(sample_rate) if float(sample_rate).is_integer() else sample_rate
    return f"# frame_rate={frame_rate},sample_rate={sr}"


def read_csv_metadata(path: str) -> Tuple[Dict[str, float], bool]:
    """
    Read metadata from the first line of a unified CSV.

    Returns:
        (metadata_dict, has_metadata_line)
    """
    with open(path, "r", encoding="utf-8") as handle:
        first = handle.readline()
    if first.lstrip().startswith("#"):
        return parse_metadata_line(first), True
    return {}, False


def format_unified_dataframe(df: pd.DataFrame) -> pd.DataFrame:
    """Apply canonical numeric formatting before writing."""
    formatted = df.copy()
    if "f0_hz" in formatted.columns:
        formatted["f0_hz"] = formatted["f0_hz"].apply(lambda x: f"{float(x):.2f}")
    if "frequency" in formatted.columns:
        formatted["frequency"] = formatted["frequency"].apply(
            lambda x: f"{float(x):.2f}"
        )
    if "value" in formatted.columns:
        formatted["value"] = formatted["value"].apply(lambda x: f"{float(x):.6f}")
    return formatted


def write_unified_csv(
    csv_file: str,
    df: pd.DataFrame,
    frame_rate: float,
    sample_rate: float,
) -> None:
    """Write a unified CSV with metadata comment and canonical column order."""
    missing = [c for c in UNIFIED_CSV_COLUMNS if c not in df.columns]
    if missing:
        raise ValueError(f"Missing unified CSV columns: {missing}")

    ordered = format_unified_dataframe(df[UNIFIED_CSV_COLUMNS])
    with open(csv_file, "w", encoding="utf-8") as handle:
        handle.write(format_metadata_line(frame_rate, sample_rate) + "\n")
        ordered.to_csv(handle, index=False)


def resolve_f0_for_frame(
    frame_idx: int,
    freq_env,
    f0_hz_frames: Optional = None,
) -> float:
    """Pick f0_hz for a frame: prefer f0_hz_frames, else harmonic 0."""
    if f0_hz_frames is not None and frame_idx < len(f0_hz_frames):
        f0 = float(f0_hz_frames[frame_idx])
        if f0 > 0:
            return f0
    return float(freq_env[frame_idx, 0])
