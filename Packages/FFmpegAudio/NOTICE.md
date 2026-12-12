# FFmpegAudio

Source: https://github.com/codewithtamim/ffmpeg-kit-spm
Version: 1.0.1 (revision f931c15092b8dc740a1944083e5622a0f1a3ca77), packaging FFmpegKit (https://github.com/arthenica/ffmpeg-kit) and FFmpeg (https://ffmpeg.org) XCFrameworks for Apple platforms.

`Package.swift` and `Package.resolved` pin the prebuilt `libavformat`, `libavcodec`, `libswresample`, and `libavutil` XCFrameworks from the upstream 1.0.1 release. Upstream builds FFmpegKit with `--full --enable-gpl`:
- The FFmpegKit wrapper distribution carries the GNU Lesser General Public License v3.0; see `LICENSE`.
- Because `--enable-gpl` is enabled in the binary build configuration, the linked FFmpeg libraries are governed by the GNU General Public License v3.0, matching NeoMusic's root GPL-3.0 license.

The C demuxer/decoder bridge (`Sources/CFFmpegAudio/include/FFmpegAudioDecoder.h`, `Sources/CFFmpegAudio/FFmpegAudioDecoder.c`), single-channel HTTP Range media source and stream player (`Sources/FFmpegAudio/ChunkedHTTPMediaSource.swift`, `Sources/FFmpegAudio/FFmpegStreamPlayer.swift`), and regression tests (`Tests/FFmpegAudioTests/FFmpegAudioTests.swift`) are NeoMusic code distributed under GNU GPL v3.0. Synthetic chirp audio fixtures in `Tests/FFmpegAudioTests/Fixtures` are generated with FFmpeg `lavfi` (FLAC, M4A, CBR/VBR MP3) and contain no commercial audio.
