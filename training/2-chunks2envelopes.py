from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path
from typing import Optional, Tuple

sys.path.insert(0, str(Path(__file__).resolve().parent))
from paths import (
    DEFAULT_ENVELOPES_DIR,
    DEFAULT_MODEL_DIR,
    DEFAULT_TFRECORD_PATTERN,
)

import ddsp
import ddsp.training
from ddsp.training import train_util
import gin
import numpy as np
import soundfile as sf
import tensorflow as tf
import json
import time


def _find_latest_gin_file(model_dir: Path) -> Optional[Path]:
    gin_files = list(model_dir.glob('operative_config-*.gin'))
    if not gin_files:
        generic = list(model_dir.glob('operative_config*.gin'))
        return generic[0] if generic else None

    def step_from_name(p: Path) -> int:
        m = re.search(r'operative_config-(\d+)\.gin$', p.name)
        return int(m.group(1)) if m else -1

    gin_files.sort(key=step_from_name, reverse=True)
    return gin_files[0]


def _get_sample_and_frame_rates(default_sr: int = 16000) -> Tuple[int, Optional[int]]:
    """Read sample_rate and (optionally) frame_rate from parsed gin.

    Returns (sample_rate, frame_rate_or_None).
    """
    # Sample rate
    sample_rate = default_sr
    for key in ['Harmonic.sample_rate', 'FilteredNoise.sample_rate']:
        try:
            sample_rate = int(gin.query_parameter(key))
            break
        except Exception:
            pass

    # Frame rate (if available via preprocessor)
    frame_rate: Optional[int] = None
    try:
        ref = gin.query_parameter('Autoencoder.preprocessor')
        preproc_type = ref.config_key[-1].split('.')[-1]
        frame_rate = int(gin.query_parameter(f'{preproc_type}.frame_rate'))
    except Exception:
        frame_rate = None

    return sample_rate, frame_rate


def _harmonic_sample_envelopes(f0_hz_frames: tf.Tensor,
                               amplitudes_frames: tf.Tensor,
                               harmonic_distribution_frames: tf.Tensor,
                               n_samples: int,
                               harmonic_shifts_frames: Optional[tf.Tensor] = None,
                               sample_rate: Optional[int] = None,
                               frame_rate: Optional[int] = None) -> Tuple[tf.Tensor, tf.Tensor]:
    """Compute per-harmonic sample-wise frequency and amplitude envelopes.
    
    Enhanced version with improved resampling strategies for different parameter types.

    Inputs are frame-wise: f0 [B, F], amplitudes [B, F, 1], harmonic_distribution [B, F, H].
    Returns sample-wise envelopes: frequencies [B, T, H], amplitudes [B, T, H].
    """
    # Ensure expected ranks
    f0_frames = f0_hz_frames[..., tf.newaxis]  # [B, F, 1]
    amps_frames = amplitudes_frames  # [B, F, 1]
    harm_dist_frames = harmonic_distribution_frames  # [B, F, H]

    # Ensure amplitudes are non-negative; only scale if needed.
    try:
        needs_amp_fix = tf.reduce_any(amps_frames < 0.0)
        amps_frames = tf.where(needs_amp_fix, tf.nn.softplus(amps_frames), amps_frames)
    except Exception:
        amps_frames = tf.nn.softplus(amps_frames)

    # Ensure harmonic distribution is within [0, 1]; only scale if out of range.
    try:
        needs_hd_fix = tf.logical_or(tf.reduce_any(harm_dist_frames < 0.0),
                                     tf.reduce_any(harm_dist_frames > 1.0))
        harm_dist_frames = tf.where(needs_hd_fix, ddsp.core.exp_sigmoid(harm_dist_frames), harm_dist_frames)
    except Exception:
        harm_dist_frames = tf.nn.softplus(harm_dist_frames)

    # Optional normalization and bandlimiting of harmonics to Nyquist
    if sample_rate is not None:
        harm_dist_frames = ddsp.core.normalize_harmonics(
            harm_dist_frames, f0_frames, sample_rate)

    # Frame-wise harmonic frequencies and amplitudes
    harm_freq_frames = ddsp.core.get_harmonic_frequencies(
        f0_frames, int(harm_dist_frames.shape[-1]))  # [B, F, H]
    if harmonic_shifts_frames is not None:
        harmonic_shifts_frames = tf.cast(harmonic_shifts_frames, tf.float32)
        harm_freq_frames *= (1.0 + harmonic_shifts_frames)

    harm_amp_frames = amps_frames * harm_dist_frames  # [B, F, H]

    # Voice mask at frame rate from f0>0
    voiced_frames = tf.cast(tf.greater(f0_hz_frames, 0.0), tf.float32)[..., tf.newaxis]
    harm_amp_frames = harm_amp_frames * voiced_frames

    # Resample to sample-rate envelopes
    # Use linear for frequency (avoids overshoot artifacts), window for amplitudes (smooth envelopes)
    frequency_envelopes = ddsp.core.resample(harm_freq_frames, n_samples, method='linear')
    try:
        amplitude_envelopes = ddsp.core.resample(harm_amp_frames, n_samples, method='window')
    except Exception:
        # Fallback if window upsampling divisibility constraints are not met
        amplitude_envelopes = ddsp.core.resample(harm_amp_frames, n_samples, method='linear')

    # Replace non-finite values to prevent corruption.
    frequency_envelopes = tf.where(tf.math.is_finite(frequency_envelopes), frequency_envelopes, tf.zeros_like(frequency_envelopes))
    amplitude_envelopes = tf.where(tf.math.is_finite(amplitude_envelopes), amplitude_envelopes, tf.zeros_like(amplitude_envelopes))

    return frequency_envelopes, amplitude_envelopes


def _calculate_upsampling_ratio(n_frames: int, n_samples: int, 
                               frame_rate: Optional[int] = None, 
                               sample_rate: Optional[int] = None) -> float:
    """Calculate the upsampling ratio for adaptive resampling strategy."""
    if frame_rate is not None and sample_rate is not None:
        # Use actual rates if available
        return sample_rate / frame_rate
    else:
        # Fallback to sample ratio
        return n_samples / n_frames


def _smooth_envelopes(envelopes: tf.Tensor, kernel_size: int = 3) -> tf.Tensor:
    """Apply light smoothing to envelopes using a moving average filter."""
    if kernel_size <= 1:
        return envelopes
    
    # Create a simple moving average kernel
    kernel = tf.ones([kernel_size]) / float(kernel_size)
    kernel = kernel[tf.newaxis, :, tf.newaxis, tf.newaxis]  # [1, kernel_size, 1, 1]
    
    # Apply 1D convolution along the time dimension
    batch_size, n_samples, n_harmonics = envelopes.shape
    
    # Reshape for conv1d: [batch * harmonics, n_samples, 1]
    envelopes_reshaped = tf.reshape(envelopes, [-1, n_samples, 1])
    envelopes_reshaped = envelopes_reshaped[:, :, tf.newaxis, :]  # Add spatial dim
    
    # Apply convolution with padding to maintain size
    smoothed = tf.nn.conv2d(
        envelopes_reshaped,
        kernel,
        strides=[1, 1, 1, 1],
        padding='SAME'
    )
    
    # Reshape back to original shape
    smoothed = tf.reshape(smoothed[:, :, 0, 0], [batch_size, n_samples, n_harmonics])
    
    return smoothed


def _harmonic_sample_envelopes_harmonic_match(
    f0_hz_frames: tf.Tensor,
    amplitudes_frames: tf.Tensor,
    harmonic_distribution_frames: Optional[tf.Tensor],
    n_samples: int,
    harmonic_shifts_frames: Optional[tf.Tensor] = None,
) -> Tuple[tf.Tensor, tf.Tensor]:
    """Match ddsp.core.harmonic_synthesis envelope construction.

    - No normalization or voice-masking.
    - Frequency resample: linear (default in ddsp.core.resample)
    - Amplitude resample: window
    """
    f0_frames = f0_hz_frames[..., tf.newaxis]  # [B, F, 1]

    if harmonic_distribution_frames is not None:
        n_harmonics = int(harmonic_distribution_frames.shape[-1])
    elif harmonic_shifts_frames is not None:
        n_harmonics = int(harmonic_shifts_frames.shape[-1])
    else:
        n_harmonics = 1

    harm_freq_frames = ddsp.core.get_harmonic_frequencies(f0_frames, n_harmonics)
    if harmonic_shifts_frames is not None:
        harmonic_shifts_frames = tf.cast(harmonic_shifts_frames, tf.float32)
        harm_freq_frames *= (1.0 + harmonic_shifts_frames)

    if harmonic_distribution_frames is not None:
        harm_amp_frames = amplitudes_frames * harmonic_distribution_frames
    else:
        harm_amp_frames = amplitudes_frames

    frequency_envelopes = ddsp.core.resample(harm_freq_frames, n_samples)
    amplitude_envelopes = ddsp.core.resample(harm_amp_frames, n_samples, method='window')
    return frequency_envelopes, amplitude_envelopes


def _stft_mag(x: np.ndarray, frame_length: int = 1024, hop_length: int = 256) -> np.ndarray:
    x_tf = tf.convert_to_tensor(x[None, :], dtype=tf.float32)
    stft = tf.signal.stft(
        x_tf,
        frame_length=frame_length,
        frame_step=hop_length,
        window_fn=tf.signal.hann_window,
        pad_end=True,
    )
    mag = tf.abs(stft)[0].numpy()
    return mag


def _compare_metrics(ref: np.ndarray, test: np.ndarray) -> Tuple[float, float, float, float, float]:
    eps = 1e-12
    ref = ref.astype(np.float64)
    test = test.astype(np.float64)
    diff = ref - test

    mse = float(np.mean(diff**2))
    rmse = float(np.sqrt(mse))
    snr = float(10.0 * np.log10((np.sum(ref**2) + eps) / (np.sum(diff**2) + eps)))

    ref_mag = _stft_mag(ref)
    test_mag = _stft_mag(test)
    min_t = min(ref_mag.shape[0], test_mag.shape[0])
    min_f = min(ref_mag.shape[1], test_mag.shape[1])
    ref_mag = ref_mag[:min_t, :min_f]
    test_mag = test_mag[:min_t, :min_f]
    sc = float(np.linalg.norm(test_mag - ref_mag) / (np.linalg.norm(ref_mag) + eps))
    lsd = float(np.mean(np.sqrt(np.mean((np.log10(test_mag + eps) - np.log10(ref_mag + eps))**2, axis=1))))
    return rmse, snr, sc, lsd, mse


def _harmonic_sample_envelopes_original(f0_hz_frames: tf.Tensor,
                                       amplitudes_frames: tf.Tensor,
                                       harmonic_distribution_frames: tf.Tensor,
                                       n_samples: int,
                                       harmonic_shifts_frames: Optional[tf.Tensor] = None,
                                       sample_rate: Optional[int] = None) -> Tuple[tf.Tensor, tf.Tensor]:
    """Original implementation for fallback compatibility."""
    # Ensure expected ranks
    f0_frames = f0_hz_frames[..., tf.newaxis]  # [B, F, 1]
    amps_frames = amplitudes_frames  # [B, F, 1]
    harm_dist_frames = harmonic_distribution_frames  # [B, F, H]

    # Optional normalization and bandlimiting of harmonics to Nyquist
    if sample_rate is not None:
        harm_dist_frames = ddsp.core.normalize_harmonics(
            harm_dist_frames, f0_frames, sample_rate)

    # Frame-wise harmonic frequencies and amplitudes
    harm_freq_frames = ddsp.core.get_harmonic_frequencies(
        f0_frames, int(harm_dist_frames.shape[-1]))  # [B, F, H]
    if harmonic_shifts_frames is not None:
        harmonic_shifts_frames = tf.cast(harmonic_shifts_frames, tf.float32)
        harm_freq_frames *= (1.0 + harmonic_shifts_frames)

    harm_amp_frames = amps_frames * harm_dist_frames  # [B, F, H]

    # Voice mask at frame rate from f0>0
    voiced_frames = tf.cast(tf.greater(f0_hz_frames, 0.0), tf.float32)[..., tf.newaxis]
    harm_amp_frames = harm_amp_frames * voiced_frames

    # Original resampling approach
    frequency_envelopes = ddsp.core.resample(harm_freq_frames, n_samples)
    amplitude_envelopes = ddsp.core.resample(harm_amp_frames, n_samples, method='window')

    return frequency_envelopes, amplitude_envelopes


def sonify_with_oscillator_bank(
    tfrecord_pattern: str = DEFAULT_TFRECORD_PATTERN,
    model_dir: str = DEFAULT_MODEL_DIR,
    output_dir: str = DEFAULT_ENVELOPES_DIR,
    max_chunks: int = 30,
    use_angular_cumsum: bool = True,
    noise_gain: float = 1.0,
    adaptive_resampling: bool = True,
    envelope_mode: str = 'adaptive',  # 'adaptive' | 'original' | 'harmonic_match'
    validate_against_core: bool = False,
    checkpoint_step: Optional[int] = None,
) -> None:
    """Sonify training data using ddsp.core.oscillator_bank.

    Enhanced version with improved frame-to-sample rate conversion using adaptive
    resampling strategies based on upsampling ratios and parameter characteristics.

    Args:
        tfrecord_pattern: Pattern to match TFRecord files.
        model_dir: Directory containing trained DDSP model.
        output_dir: Directory to save outputs.
        max_chunks: Maximum number of chunks to process.
        use_angular_cumsum: Use angular cumulative sum for phase accumulation.
        noise_gain: Gain factor for noise component.
        adaptive_resampling: Use adaptive resampling strategy based on upsampling ratio.
        checkpoint_step: Optional specific checkpoint step number to load. If None, uses latest.

    Saves per-chunk sample-wise frequency and amplitude envelopes for later
    manipulation (NumPy .npz), alongside rendered WAVs.
    """
    out_dir = Path(output_dir)
    out_dir.mkdir(parents=True, exist_ok=True)

    # Parse gin (for rates); use latest available in model_dir if present.
    model_dir_path = Path(model_dir)
    if model_dir_path.exists():
        gin_file = _find_latest_gin_file(model_dir_path)
        if gin_file is not None:
            gin.parse_config_file(str(gin_file))

    sample_rate, frame_rate = _get_sample_and_frame_rates(default_sr=16000)

    # Prepare dataset.
    # Create TFRecordProvider with explicit parameters to match gin config
    data_provider = ddsp.training.data.TFRecordProvider(
        file_pattern=tfrecord_pattern,
        example_secs=4,
        sample_rate=sample_rate,
        frame_rate=frame_rate if frame_rate else 250,
        centered=False
    )
    dataset = data_provider.get_batch(batch_size=1, shuffle=False)
    dataset_iter = iter(dataset)

    # Load model to obtain amplitudes and harmonic_distribution per frame.
    try:
        model = ddsp.training.models.Autoencoder()
        
        # Determine which checkpoint to load
        if checkpoint_step is not None:
            # Load specific checkpoint by step number
            checkpoint_path = str(model_dir_path / f'ckpt-{checkpoint_step}')
            print(f"Loading specific checkpoint at step {checkpoint_step}: {checkpoint_path}")
        else:
            # Load latest checkpoint
            latest_ckpt = train_util.get_latest_checkpoint(str(model_dir_path))
            checkpoint_path = latest_ckpt if latest_ckpt else str(model_dir_path)
            print(f"Loading latest checkpoint: {checkpoint_path}")
        
        model.restore(checkpoint_path)
        print("Model loaded successfully (TensorFlow optimizer warnings are normal for inference)")
    except Exception as e:
        print(f"Error loading model: {e}")
        raise

    saved_chunks = 0

    while saved_chunks < max_chunks:
        try:
            batch = next(dataset_iter)
        except (StopIteration, tf.errors.OutOfRangeError):
            print('Reached end of dataset.')
            break

        audio = batch['audio']  # [1, n_samples]
        n_samples = int(audio.shape[1])
        # Run model to get frame-wise parameters
        outputs = model(batch, training=False)

        # f0 frames (prefer model outputs; fallback to batch)
        f0_hz_frames = outputs.get('f0_hz', batch['f0_hz'])  # [1, F] or [1, F, 1]
        if len(f0_hz_frames.shape) == 3 and f0_hz_frames.shape[-1] == 1:
            f0_hz_frames = tf.squeeze(f0_hz_frames, axis=-1)

        # amplitude (peak) frames
        amplitudes_frames = outputs.get('amplitudes', None)
        if amplitudes_frames is None:
            amplitudes_frames = outputs.get('amps', None)
        if amplitudes_frames is None:
            raise KeyError('Model outputs missing amplitudes/amps needed for harmonic synthesis.')

        # harmonic distribution frames
        harmonic_distribution_frames = outputs.get('harmonic_distribution', None)
        if harmonic_distribution_frames is None:
            raise KeyError('Model outputs missing harmonic_distribution needed for harmonic synthesis.')

        # optional harmonic shifts
        harmonic_shifts_frames = outputs.get('harmonic_shifts', None)

        # Compute per-harmonic sample-wise envelopes
        try:
            if envelope_mode == 'harmonic_match':
                freq_env, amp_env = _harmonic_sample_envelopes_harmonic_match(
                    f0_hz_frames,
                    amplitudes_frames,
                    harmonic_distribution_frames,
                    n_samples,
                    harmonic_shifts_frames=harmonic_shifts_frames,
                )
            elif envelope_mode == 'original' or not adaptive_resampling:
                freq_env, amp_env = _harmonic_sample_envelopes_original(
                    f0_hz_frames,
                    amplitudes_frames,
                    harmonic_distribution_frames,
                    n_samples,
                    harmonic_shifts_frames=harmonic_shifts_frames,
                    sample_rate=sample_rate,
                )
            else:
                freq_env, amp_env = _harmonic_sample_envelopes(
                    f0_hz_frames,
                    amplitudes_frames,
                    harmonic_distribution_frames,
                    n_samples,
                    harmonic_shifts_frames=harmonic_shifts_frames,
                    sample_rate=sample_rate,
                    frame_rate=frame_rate,
                )
        except Exception as e:
            print(f"Error in resampling (mode={envelope_mode}, adaptive={adaptive_resampling}): {e}")
            print("Falling back to original resampling method...")
            freq_env, amp_env = _harmonic_sample_envelopes_original(
                f0_hz_frames,
                amplitudes_frames,
                harmonic_distribution_frames,
                n_samples,
                harmonic_shifts_frames=harmonic_shifts_frames,
                sample_rate=sample_rate,
            )

        # Synthesize with oscillator bank over all harmonics
        audio_synth = ddsp.core.oscillator_bank(
            frequency_envelopes=freq_env,
            amplitude_envelopes=amp_env,
            sample_rate=sample_rate,
            sum_sinusoids=True,
            use_angular_cumsum=use_angular_cumsum,
        )  # [1, n_samples]
        
        print(f"Harmonic audio shape: {audio_synth.shape}")

        # Optional validation against ddsp.core.harmonic_synthesis (harmonic only)
        metrics = None
        if validate_against_core:
            t0 = time.perf_counter()
            audio_harm = ddsp.core.harmonic_synthesis(
                frequencies=f0_hz_frames[..., tf.newaxis],
                amplitudes=amplitudes_frames,
                harmonic_shifts=harmonic_shifts_frames,
                harmonic_distribution=harmonic_distribution_frames,
                n_samples=n_samples,
                sample_rate=sample_rate,
                amp_resample_method='window',
                use_angular_cumsum=use_angular_cumsum,
            )
            t1 = time.perf_counter()
            # Tensors -> numpy (handle [B,T] or [B,T,1])
            harm_tf = audio_harm
            if len(harm_tf.shape) == 3 and int(harm_tf.shape[-1]) == 1:
                harm_np = tf.squeeze(harm_tf, axis=-1)[0].numpy()
            elif len(harm_tf.shape) == 2:
                harm_np = harm_tf[0].numpy()
            else:
                harm_np = tf.reshape(harm_tf, [harm_tf.shape[0], -1])[0].numpy()
            osc_np = audio_synth[0].numpy()
            rmse, snr, sc, lsd, mse = _compare_metrics(harm_np, osc_np)
            metrics = {
                'rmse': rmse,
                'mse': mse,
                'snr_db': snr,
                'spectral_convergence': sc,
                'lsd': lsd,
                'time_core_harmonic_synthesis_s': float(t1 - t0),
                'envelope_mode': envelope_mode,
            }
            print(f"Validation vs core: RMSE={rmse:.6f}, SNR={snr:.2f} dB, SC={sc:.4f}, LSD={lsd:.4f}")

        # Synthesize filtered noise (if available) and mix with harmonic audio.
        noise_magnitudes_frames = outputs.get('noise_magnitudes', None)
        if noise_magnitudes_frames is None:
            # Some configs may name it 'magnitudes'.
            noise_magnitudes_frames = outputs.get('magnitudes', None)

        if noise_magnitudes_frames is not None and noise_gain != 0.0:
            # Ensure magnitudes are positive and well-behaved (like FilteredNoise.get_controls)
            try:
                noise_magnitudes_frames = ddsp.core.exp_sigmoid(noise_magnitudes_frames - 5.0)
            except Exception:
                noise_magnitudes_frames = tf.nn.softplus(noise_magnitudes_frames - 5.0)

            noise_synth = ddsp.synths.FilteredNoise(n_samples=n_samples)
            noise_audio = noise_synth.get_signal(noise_magnitudes_frames)
            
            # Handle different output shapes from FilteredNoise
            if len(noise_audio.shape) == 3 and noise_audio.shape[-1] == 1:
                # Expected shape [batch, n_samples, 1] -> [batch, n_samples]
                noise_audio = tf.squeeze(noise_audio, axis=-1)
                print(f"Squeezed noise audio to shape: {noise_audio.shape}")
            elif len(noise_audio.shape) == 2:
                # Already shape [batch, n_samples] - no squeezing needed
                print(f"Noise audio already correct shape: {noise_audio.shape}")
            else:
                # Unexpected shape - try to reshape to match audio_synth
                print(f"Warning: Unexpected noise audio shape {noise_audio.shape}, reshaping...")
                noise_audio = tf.reshape(noise_audio, tf.shape(audio_synth))
                print(f"Reshaped noise audio to: {noise_audio.shape}")
        else:
            noise_audio = tf.zeros_like(audio_synth)
            print(f"Using zero noise with shape: {noise_audio.shape}")

        # Remove any NaNs/Infs to prevent corruption
        audio_synth = tf.where(tf.math.is_finite(audio_synth), audio_synth, tf.zeros_like(audio_synth))
        noise_audio = tf.where(tf.math.is_finite(noise_audio), noise_audio, tf.zeros_like(noise_audio))

        combined_audio = audio_synth + noise_gain * noise_audio

        # Convert tensors to numpy.
        freq_env_np = freq_env[0].numpy()  # [n_samples, n_harmonics]
        amp_env_np = amp_env[0].numpy()    # [n_samples, n_harmonics]
        audio_np = audio_synth[0].numpy()  # [n_samples]
        noise_np = noise_audio[0].numpy()  # [n_samples]
        combined_np = combined_audio[0].numpy()

        # Normalize combined audio to avoid clipping
        max_abs = np.max(np.abs(combined_np)) + 1e-12
        if max_abs > 0.99:
            combined_np = 0.99 * (combined_np / max_abs)

        # Save envelopes for later manipulation and the audio.
        stem = f'chunk_{saved_chunks:02d}'
        np.savez_compressed(
            str(out_dir / f'{stem}_envelopes.npz'),
            frequency_envelopes=freq_env_np,
            amplitude_envelopes=amp_env_np,
            sample_rate=np.array(sample_rate, dtype=np.int32),
            frame_rate=np.array(frame_rate if frame_rate else 250, dtype=np.int32),
            f0_hz_frames=f0_hz_frames[0].numpy(),  # F0 at frame rate [n_frames]
            noise_magnitudes_frames=(noise_magnitudes_frames.numpy() if noise_magnitudes_frames is not None else None),
        )
        sf.write(str(out_dir / f'{stem}_1oscbank.wav'), audio_np, sample_rate)
        # Always save the mixed file, even if noise is zero.
        sf.write(str(out_dir / f'{stem}_1oscbank_noise.wav'), combined_np, sample_rate)
        # Also save noise-only stem for inspection.
        sf.write(str(out_dir / f'{stem}_1noise.wav'), noise_np, sample_rate)
        if metrics is not None:
            with open(out_dir / f'{stem}_metrics.json', 'w') as f:
                json.dump(metrics, f, indent=2)

        print(f'Saved {stem} envelopes and WAVs (harmonic, noise, mixed) to {out_dir}')
        saved_chunks += 1

    if saved_chunks == 0:
        raise ValueError('No chunks processed. TFRecord may be empty.')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(
        description='Convert training chunks to envelopes using a DDSP model checkpoint.',
        formatter_class=argparse.ArgumentDefaultsHelpFormatter
    )
    parser.add_argument(
        '--checkpoint-step',
        type=int,
        default=None,
        help='Specific checkpoint step number to load (e.g., 10000). If not specified, uses the latest checkpoint.'
    )
    parser.add_argument(
        '--tfrecord-pattern',
        type=str,
        default=DEFAULT_TFRECORD_PATTERN,
        help='Pattern to match TFRecord files.'
    )
    parser.add_argument(
        '--model-dir',
        type=str,
        default=DEFAULT_MODEL_DIR,
        help='Directory containing trained DDSP model.'
    )
    parser.add_argument(
        '--output-dir',
        type=str,
        default=DEFAULT_ENVELOPES_DIR,
        help='Directory to save outputs.'
    )
    parser.add_argument(
        '--max-chunks',
        type=int,
        default=30,
        help='Maximum number of chunks to process.'
    )
    parser.add_argument(
        '--noise-gain',
        type=float,
        default=1.0,
        help='Gain factor for noise component.'
    )
    parser.add_argument(
        '--no-adaptive-resampling',
        action='store_true',
        help='Disable adaptive resampling (use original method).'
    )
    parser.add_argument(
        '--envelope-mode',
        type=str,
        default='adaptive',
        choices=['adaptive', 'original', 'harmonic_match'],
        help='Envelope computation mode.'
    )
    parser.add_argument(
        '--validate',
        action='store_true',
        help='Validate against ddsp.core.harmonic_synthesis.'
    )
    
    args = parser.parse_args()
    
    # Defaults assume container path mapping for the workspace.
    # Set adaptive_resampling=False if you encounter issues with the new resampling method
    sonify_with_oscillator_bank(
        tfrecord_pattern=args.tfrecord_pattern,
        model_dir=args.model_dir,
        output_dir=args.output_dir,
        max_chunks=args.max_chunks,
        noise_gain=args.noise_gain,
        adaptive_resampling=not args.no_adaptive_resampling,
        envelope_mode=args.envelope_mode,
        validate_against_core=args.validate,
        checkpoint_step=args.checkpoint_step,
    )


