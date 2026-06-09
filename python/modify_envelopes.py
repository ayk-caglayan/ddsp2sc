"""
Envelope Modification Functions

This module provides functions to modify envelope .npz files containing harmonic and noise components.
Functions include frequency rescaling, duration resampling, pitch fixing with frequency-based remapping,
and optional audio synthesis from modified envelopes.
"""

import numpy as np
from scipy.interpolate import interp1d
import os


def rescale_frequencies(envelope_data, freq_min, freq_max):
    """
    Rescale all frequencies in frequency_envelopes to fit within [freq_min, freq_max].
    
    Args:
        envelope_data (dict): Dictionary containing envelope data with keys:
            - 'frequency_envelopes': (T, H) array of frequencies in Hz
            - 'amplitude_envelopes': (T, H) array of amplitudes
            - 'sample_rate': scalar sample rate
            - 'noise_magnitudes_frames': (1, T_noise, B) array of noise magnitudes
        freq_min (float): Minimum frequency in Hz for rescaling
        freq_max (float): Maximum frequency in Hz for rescaling
    
    Returns:
        dict: Modified envelope data with rescaled frequencies
    """
    # Create a copy to avoid modifying the original
    modified_data = {key: val.copy() if isinstance(val, np.ndarray) else val 
                     for key, val in envelope_data.items()}
    
    freq_envelopes = modified_data['frequency_envelopes']
    
    # Find current min and max frequencies
    old_min = np.min(freq_envelopes)
    old_max = np.max(freq_envelopes)
    
    # Avoid division by zero
    if old_max == old_min:
        print(f"Warning: All frequencies are the same ({old_min} Hz). Setting to freq_min.")
        modified_data['frequency_envelopes'] = np.full_like(freq_envelopes, freq_min)
        return modified_data
    
    # Linear mapping: new_freq = freq_min + (freq - old_min) / (old_max - old_min) * (freq_max - freq_min)
    modified_data['frequency_envelopes'] = (
        freq_min + (freq_envelopes - old_min) / (old_max - old_min) * (freq_max - freq_min)
    )
    
    # Amplitude envelopes remain unchanged (tied to harmonic indices)
    
    return modified_data


def resample_duration(envelope_data, target_duration_sec):
    """
    Resample time axis to match target_duration_sec.
    
    Args:
        envelope_data (dict): Dictionary containing envelope data
        target_duration_sec (float): Target duration in seconds
    
    Returns:
        dict: Modified envelope data with resampled time axis
    """
    # Create a copy to avoid modifying the original
    modified_data = {key: val.copy() if isinstance(val, np.ndarray) else val 
                     for key, val in envelope_data.items()}
    
    freq_envelopes = modified_data['frequency_envelopes']
    amp_envelopes = modified_data['amplitude_envelopes']
    noise_mags = modified_data['noise_magnitudes_frames']
    sample_rate = int(modified_data['sample_rate'])
    
    # Current duration and time frames
    current_frames = freq_envelopes.shape[0]
    current_duration = current_frames / sample_rate
    
    # Target number of frames
    target_frames = int(target_duration_sec * sample_rate)
    
    if target_frames == current_frames:
        return modified_data
    
    # Create time arrays
    old_time = np.linspace(0, current_duration, current_frames)
    new_time = np.linspace(0, current_duration, target_frames)
    
    # Resample frequency_envelopes
    num_harmonics = freq_envelopes.shape[1]
    new_freq_envelopes = np.zeros((target_frames, num_harmonics), dtype=np.float32)
    for h in range(num_harmonics):
        interp_func = interp1d(old_time, freq_envelopes[:, h], kind='linear', 
                               bounds_error=False, fill_value='extrapolate')
        new_freq_envelopes[:, h] = interp_func(new_time)
    
    # Resample amplitude_envelopes
    new_amp_envelopes = np.zeros((target_frames, num_harmonics), dtype=np.float32)
    for h in range(num_harmonics):
        interp_func = interp1d(old_time, amp_envelopes[:, h], kind='linear',
                               bounds_error=False, fill_value='extrapolate')
        new_amp_envelopes[:, h] = interp_func(new_time)
    
    # Resample noise_magnitudes_frames (shape: (1, T_noise, B))
    noise_frames = noise_mags.shape[1]
    noise_bands = noise_mags.shape[2]
    noise_duration = noise_frames / sample_rate
    target_noise_frames = int(target_duration_sec * sample_rate)
    
    old_noise_time = np.linspace(0, noise_duration, noise_frames)
    new_noise_time = np.linspace(0, noise_duration, target_noise_frames)
    
    new_noise_mags = np.zeros((1, target_noise_frames, noise_bands), dtype=np.float32)
    for b in range(noise_bands):
        interp_func = interp1d(old_noise_time, noise_mags[0, :, b], kind='linear',
                               bounds_error=False, fill_value='extrapolate')
        new_noise_mags[0, :, b] = interp_func(new_noise_time)
    
    # Update modified data
    modified_data['frequency_envelopes'] = new_freq_envelopes
    modified_data['amplitude_envelopes'] = new_amp_envelopes
    modified_data['noise_magnitudes_frames'] = new_noise_mags
    
    return modified_data


def fix_pitch_and_duration(envelope_data, target_f0_hz, target_duration_sec):
    """
    Fix the model to a given pitch and duration with frequency-based harmonic/noise remapping.
    
    Args:
        envelope_data (dict): Dictionary containing envelope data
        target_f0_hz (float): Target fundamental frequency in Hz
        target_duration_sec (float): Target duration in seconds
    
    Returns:
        dict: Modified envelope data with fixed pitch and duration
    """
    # Create a copy to avoid modifying the original
    modified_data = {key: val.copy() if isinstance(val, np.ndarray) else val 
                     for key, val in envelope_data.items()}
    
    freq_envelopes = modified_data['frequency_envelopes']
    amp_envelopes = modified_data['amplitude_envelopes']
    
    num_frames = freq_envelopes.shape[0]
    num_harmonics = freq_envelopes.shape[1]
    
    # Calculate current f0 from first harmonic (fundamental)
    current_f0 = freq_envelopes[:, 0]
    
    # Create new frequency and amplitude envelopes
    new_freq_envelopes = np.zeros_like(freq_envelopes)
    new_amp_envelopes = np.zeros_like(amp_envelopes)
    
    # For each time frame, remap harmonics by frequency
    for t in range(num_frames):
        # New harmonic frequencies: f0, 2*f0, 3*f0, ...
        new_freqs = target_f0_hz * np.arange(1, num_harmonics + 1)
        new_freq_envelopes[t, :] = new_freqs
        
        # Old frequencies and amplitudes at this frame
        old_freqs = freq_envelopes[t, :]
        old_amps = amp_envelopes[t, :]
        
        # Interpolate old amplitudes to new frequency positions
        # Only interpolate within the range of old frequencies
        old_freq_min = np.min(old_freqs)
        old_freq_max = np.max(old_freqs)
        
        # For frequencies outside the old range, use extrapolation or zero
        for h in range(num_harmonics):
            if new_freqs[h] < old_freq_min:
                # Below range: use first amplitude
                new_amp_envelopes[t, h] = old_amps[0]
            elif new_freqs[h] > old_freq_max:
                # Above range: use last amplitude
                new_amp_envelopes[t, h] = old_amps[-1]
            else:
                # Within range: interpolate
                new_amp_envelopes[t, h] = np.interp(new_freqs[h], old_freqs, old_amps)
    
    # Update modified data with new pitch
    modified_data['frequency_envelopes'] = new_freq_envelopes
    modified_data['amplitude_envelopes'] = new_amp_envelopes
    
    # Noise remapping: assume noise bands are frequency-dependent
    # For simplicity, we'll keep noise as-is since it's typically broadband
    # In a more sophisticated implementation, you could remap noise bands based on frequency
    
    # Apply duration resampling
    modified_data = resample_duration(modified_data, target_duration_sec)
    
    return modified_data


def synthesize_audio_from_envelopes(envelope_data, use_ddsp=True, noise_gain=1.0):
    """
    Synthesize audio from envelope data using DDSP or fallback numpy synthesis.
    
    Args:
        envelope_data (dict): Dictionary containing envelope data with keys:
            - 'frequency_envelopes': (T, H) array of frequencies in Hz
            - 'amplitude_envelopes': (T, H) array of amplitudes
            - 'sample_rate': scalar sample rate
            - 'noise_magnitudes_frames': (1, T_noise, B) array of noise magnitudes (optional)
        use_ddsp (bool): Whether to use DDSP oscillator bank (requires DDSP and TensorFlow)
        noise_gain (float): Gain factor for noise component (0.0 to disable noise)
    
    Returns:
        np.ndarray: Synthesized audio signal (1D array)
    """
    freq_env = envelope_data['frequency_envelopes']
    amp_env = envelope_data['amplitude_envelopes']
    sample_rate = int(envelope_data['sample_rate'])
    noise_mags = envelope_data.get('noise_magnitudes_frames', None)
    
    n_samples = freq_env.shape[0]
    
    if use_ddsp:
        try:
            import ddsp
            import tensorflow as tf
            
            print("Using DDSP oscillator bank for synthesis...")
            
            # Convert to TensorFlow tensors with batch dimension
            freq_env_tf = tf.convert_to_tensor(freq_env[None, :, :], dtype=tf.float32)
            amp_env_tf = tf.convert_to_tensor(amp_env[None, :, :], dtype=tf.float32)
            
            # Synthesize harmonics using DDSP oscillator bank
            audio_harmonic = ddsp.core.oscillator_bank(
                frequency_envelopes=freq_env_tf,
                amplitude_envelopes=amp_env_tf,
                sample_rate=sample_rate,
                sum_sinusoids=True,
                use_angular_cumsum=True,
            )
            
            audio_np = audio_harmonic[0].numpy()
            
            # Add noise component if available and requested
            if noise_mags is not None and noise_gain > 0.0:
                print(f"Adding noise component with gain={noise_gain}...")
                
                # # Convert noise magnitudes to tensor
                # noise_mags_tf = tf.convert_to_tensor(noise_mags, dtype=tf.float32)
                
                # # Apply transformation (same as in training pipeline)
                # try:
                #     # noise_mags_tf = ddsp.core.exp_sigmoid(noise_mags_tf - 5.0)
                #     # Line 252
                #     noise_mags_tf = ddsp.core.exp_sigmoid(noise_mags_tf)
                # except Exception:
                #     noise_mags_tf = tf.nn.softplus(noise_mags_tf - 5.0)
                noise_mags_tf = tf.convert_to_tensor(noise_mags, dtype=tf.float32)
                # Synthesize filtered noise
                noise_synth = ddsp.synths.FilteredNoise(n_samples=n_samples)
                noise_audio = noise_synth.get_signal(noise_mags_tf)
                
                # Handle different output shapes
                if len(noise_audio.shape) == 3 and noise_audio.shape[-1] == 1:
                    noise_audio = tf.squeeze(noise_audio, axis=-1)
                
                noise_np = noise_audio[0].numpy()
                
                # Mix harmonic and noise
                audio_np = audio_np + noise_gain * noise_np
            
            print("DDSP synthesis complete.")
            
        except ImportError as e:
            print(f"DDSP not available ({e}), falling back to numpy synthesis...")
            use_ddsp = False
    
    if not use_ddsp:
        # Simple additive synthesis fallback using numpy
        print("Using numpy additive synthesis (fallback)...")
        
        audio_np = np.zeros(n_samples, dtype=np.float32)
        
        # Synthesize each harmonic
        num_harmonics = freq_env.shape[1]
        for h in range(num_harmonics):
            # Phase accumulation for this harmonic
            phase = np.cumsum(2 * np.pi * freq_env[:, h] / sample_rate)
            harmonic_signal = amp_env[:, h] * np.sin(phase)
            audio_np += harmonic_signal
        
        print(f"Synthesized {num_harmonics} harmonics.")
        
        # Note: Noise synthesis without DDSP is complex (requires filter banks)
        # So we skip noise in fallback mode
        if noise_mags is not None and noise_gain > 0.0:
            print("Warning: Noise synthesis not supported in fallback mode (requires DDSP)")
    
    # Normalize to prevent clipping
    max_abs = np.max(np.abs(audio_np))
    if max_abs > 0.99:
        audio_np = 0.99 * (audio_np / max_abs)
        print(f"Normalized audio (peak was {max_abs:.3f})")
    
    return audio_np


def save_audio(audio_data, output_path, sample_rate):
    """
    Save audio data to a WAV file.
    
    Args:
        audio_data (np.ndarray): Audio signal (1D array)
        output_path (str): Path to output WAV file
        sample_rate (int): Sample rate in Hz
    """
    try:
        import soundfile as sf
        sf.write(output_path, audio_data, sample_rate)
        print(f"Saved audio to: {output_path}")
    except ImportError:
        # Fallback to scipy.io.wavfile
        try:
            from scipy.io import wavfile
            # scipy expects int16 format
            audio_int16 = np.int16(audio_data * 32767)
            wavfile.write(output_path, sample_rate, audio_int16)
            print(f"Saved audio to: {output_path} (using scipy.io.wavfile)")
        except Exception as e:
            print(f"Error: Could not save audio. Install soundfile or scipy: {e}")
            raise


def modify_envelope(envelope_path=None, output_path=None, freq_min=None, freq_max=None, 
                   target_duration=None, target_f0=None, chunk_idx=None,
                   export_audio=False, audio_output_path=None, use_ddsp=True, noise_gain=1.0):
    """
    Combined function that applies envelope modifications in sequence and optionally exports audio.
    
    Args:
        envelope_path (str, optional): Path to input envelope .npz file
        output_path (str, optional): Path to output envelope .npz file
        freq_min (float, optional): Minimum frequency for rescaling
        freq_max (float, optional): Maximum frequency for rescaling
        target_duration (float, optional): Target duration in seconds
        target_f0 (float, optional): Target fundamental frequency in Hz
        chunk_idx (int, optional): Chunk index to auto-construct input path
        export_audio (bool): Whether to export audio file (default: False)
        audio_output_path (str, optional): Path to output audio file (WAV)
        use_ddsp (bool): Whether to use DDSP for audio synthesis (default: True)
        noise_gain (float): Gain factor for noise component (default: 1.0)
    
    Returns:
        dict: Modified envelope data (also saves to output_path if provided)
    """
    # Construct input path from chunk_idx if provided
    if chunk_idx is not None and envelope_path is None:
        envelope_path = f"envelopes/chunk_{chunk_idx:02d}_envelopes.npz"
    
    if envelope_path is None:
        raise ValueError("Either envelope_path or chunk_idx must be provided")
    
    # Load envelope data
    if not os.path.exists(envelope_path):
        raise FileNotFoundError(f"Envelope file not found: {envelope_path}")
    
    data = np.load(envelope_path)
    envelope_data = {key: data[key] for key in data.keys()}
    
    print(f"Loaded envelope from: {envelope_path}")
    print(f"  Shape: frequency_envelopes={envelope_data['frequency_envelopes'].shape}, "
          f"amplitude_envelopes={envelope_data['amplitude_envelopes'].shape}")
    
    # Apply modifications in sequence
    modified_data = envelope_data
    
    # Step 1: Apply frequency rescaling if requested
    if freq_min is not None and freq_max is not None:
        print(f"Rescaling frequencies to [{freq_min}, {freq_max}] Hz...")
        modified_data = rescale_frequencies(modified_data, freq_min, freq_max)
    
    # Step 2: Apply pitch fixing if requested
    if target_f0 is not None:
        print(f"Fixing pitch to {target_f0} Hz...")
        # Extract pitch fixing logic (without duration resampling)
        freq_envelopes = modified_data['frequency_envelopes']
        amp_envelopes = modified_data['amplitude_envelopes']
        
        num_frames = freq_envelopes.shape[0]
        num_harmonics = freq_envelopes.shape[1]
        
        new_freq_envelopes = np.zeros_like(freq_envelopes)
        new_amp_envelopes = np.zeros_like(amp_envelopes)
        
        # For each time frame, remap harmonics by frequency
        for t in range(num_frames):
            # New harmonic frequencies: f0, 2*f0, 3*f0, ...
            new_freqs = target_f0 * np.arange(1, num_harmonics + 1)
            new_freq_envelopes[t, :] = new_freqs
            
            # Old frequencies and amplitudes at this frame
            old_freqs = freq_envelopes[t, :]
            old_amps = amp_envelopes[t, :]
            
            # Interpolate old amplitudes to new frequency positions
            old_freq_min = np.min(old_freqs)
            old_freq_max = np.max(old_freqs)
            
            for h in range(num_harmonics):
                if new_freqs[h] < old_freq_min:
                    new_amp_envelopes[t, h] = old_amps[0]
                elif new_freqs[h] > old_freq_max:
                    new_amp_envelopes[t, h] = old_amps[-1]
                else:
                    new_amp_envelopes[t, h] = np.interp(new_freqs[h], old_freqs, old_amps)
        
        modified_data['frequency_envelopes'] = new_freq_envelopes
        modified_data['amplitude_envelopes'] = new_amp_envelopes
    
    # Step 3: Apply duration resampling if requested
    if target_duration is not None:
        print(f"Resampling duration to {target_duration} sec...")
        modified_data = resample_duration(modified_data, target_duration)
    
    # Save to output file if path provided
    if output_path is not None:
        # Create output directory if it doesn't exist
        output_dir = os.path.dirname(output_path)
        if output_dir and not os.path.exists(output_dir):
            os.makedirs(output_dir)
        
        np.savez(output_path, **modified_data)
        print(f"Saved modified envelope to: {output_path}")
    
    # Export audio if requested
    if export_audio:
        # Determine audio output path
        if audio_output_path is None:
            # Auto-generate audio path based on output_path or envelope_path
            if output_path is not None:
                audio_output_path = output_path.replace('.npz', '.wav')
            else:
                audio_output_path = envelope_path.replace('.npz', '_modified.wav')
        
        print(f"\nExporting audio...")
        audio_data = synthesize_audio_from_envelopes(modified_data, use_ddsp=use_ddsp, noise_gain=noise_gain)
        
        # Create output directory if it doesn't exist
        audio_output_dir = os.path.dirname(audio_output_path)
        if audio_output_dir and not os.path.exists(audio_output_dir):
            os.makedirs(audio_output_dir)
        
        save_audio(audio_data, audio_output_path, int(modified_data['sample_rate']))
    
    return modified_data


if __name__ == "__main__":
    # Example usage
    import sys
    
    if len(sys.argv) < 2:
        print("Usage examples:")
        print("\n1. Modify pitch and duration, export both .npz and audio:")
        print("   python modify_envelopes.py --chunk_idx 0 --target_f0 440 --target_duration 2.0 --output modified.npz --export_audio")
        print("\n2. Rescale frequencies and export audio:")
        print("   python modify_envelopes.py --input envelopes/chunk_00_envelopes.npz --freq_min 100 --freq_max 1000 --output rescaled.npz --export_audio --audio_output rescaled.wav")
        print("\n3. Resample duration only:")
        print("   python modify_envelopes.py --chunk_idx 0 --target_duration 3.0 --output resampled.npz")
        print("\n4. Export audio without modification:")
        print("   python modify_envelopes.py --input envelopes/chunk_00_envelopes.npz --export_audio --audio_output original.wav")
        print("\n5. Modify with custom noise gain:")
        print("   python modify_envelopes.py --input envelopes/chunk_00_envelopes.npz --target_f0 220 --target_duration 1.5 --export_audio --noise_gain 0.5")
        print("\nOptional flags:")
        print("  --export_audio: Export audio file (default: False)")
        print("  --audio_output PATH: Specify audio output path (default: auto-generated)")
        print("  --use_ddsp: Use DDSP for synthesis (default: True, set to False for numpy fallback)")
        print("  --noise_gain FLOAT: Noise gain factor (default: 1.0, set to 0.0 to disable noise)")
        sys.exit(1)
    
    # Parse command line arguments
    args = {}
    i = 1
    while i < len(sys.argv):
        if sys.argv[i].startswith('--'):
            key = sys.argv[i][2:]
            if i + 1 < len(sys.argv) and not sys.argv[i + 1].startswith('--'):
                value = sys.argv[i + 1]
                # Try to convert to appropriate type
                if key in ['chunk_idx']:
                    args[key] = int(value)
                elif key in ['freq_min', 'freq_max', 'target_duration', 'target_f0', 'noise_gain']:
                    args[key] = float(value)
                elif key in ['use_ddsp']:
                    args[key] = value.lower() in ['true', '1', 'yes']
                else:
                    args[key] = value
                i += 2
            else:
                # Flag without value (e.g., --export_audio)
                if key == 'export_audio':
                    args[key] = True
                i += 1
        else:
            i += 1
    
    # Map 'input' to 'envelope_path' and 'output' to 'output_path'
    if 'input' in args:
        args['envelope_path'] = args.pop('input')
    if 'output' in args:
        args['output_path'] = args.pop('output')
    
    # Call modify_envelope with parsed arguments
    result = modify_envelope(**args)
    print("\nModification complete!")
