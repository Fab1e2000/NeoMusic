# AudioStreaming

Source: https://github.com/dimitris-c/AudioStreaming
Version: 1.2.8 (`4d9bb98aed4c4a3962fb31d4f7bb44c6696610de`)
License: MIT; see `LICENSE`.

MeloX changes:
- Seek using exact packet offsets and discard decoded frames up to the requested sample. When the parser cannot supply an exact offset, decode from the beginning of the audio data.
- Report buffering until decoded audio is ready and expose the pending seek state for the playback clock.
- Trim codec priming and remainder samples using the packet table, matching the native file timeline.
- Flush the final compressed packet at end of input.
- Preserve the source sample rate and channel count in the render graph.

Test fixtures in `Tests/AudioStreamingTests/Fixtures` are synthetic chirps generated for MeloX (FFmpeg lavfi), encoded as CBR/VBR MP3, AAC and FLAC.

NeoMusic trial baseline: MeloX commit 3b937b3682f6274ef6157aef156cd59d32ba3dc5, vendor/AudioStreaming.
Only the audio package and its decoder regression fixtures are included; MeloX application code is not included.

NeoMusic changes in `Sources/AudioStreaming` and tests in `Tests/AudioStreamingTests`:
- Linear PCM seeks reopen the container and discard decoded frames to the target; its stream parser rejects discontinuous packet input. Generated WAV waveform regressions cover this path.
- Encoded waveform regression tests also cover 10%, 50%, and 90% positions.
- Paused seeks stop at buffered target samples before render consumption; playback intent can change while seeking.
- End-of-input without a readable audio format reports an error instead of remaining in buffering.
- The source cancels its header probe with the current request, reports probe failures, and restarts incomplete non-range streams from byte zero without replaying the partial prefix.
- URLSession transfer pauses with source consumption and when the compressed data waiting for the decoder exceeds a high-water mark.
- A pending seek keeps reading until the stream parser can resolve the target position.
- Seek positions that cannot be represented by the decoded sample counter restart from the beginning.
- Completing an in-flight seek preserves and schedules any newer seek for the same entry.
- Expose the duration of decoded frames waiting for render so the host can prepare the next stream silently.
- Read duration metadata under the decoder entry lock and bound fallback estimates when packet counts or byte offsets are invalid.
- Make the player configuration, entry IDs and render frame limit safe to share across queues, and remove an unused global logging switch.
- Synchronize the weak URLSession delegate provider and scope synthetic networking callbacks to each test request URL.
- Pass network path changes through a Sendable callback and validate the current request before retrying on the source queue.
- Stop playback without reentering the control queue when removing an upcoming duplicate of the current URL.
- Synchronize file-size publication for duration estimates that run outside the local source queue.
- Pad the final render slice with silence while completing playback without reporting a buffer underrun.
- Publish parsed HTTP and ICY headers atomically for cross-queue source length and format reads.
