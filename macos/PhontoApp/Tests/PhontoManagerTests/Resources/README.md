# Non-private playback fixtures

These tiny synthetic fixtures contain no user video and are copied only into the
Swift test bundle. Tests read committed bytes; they do not require ffmpeg or an
encoder, and never access the system wallpaper catalog.

- `solid-4s.mp4`: original four-second, 32×32, 24 fps solid-color H.264 fixture,
  extracted unchanged from the original test's Base64 literal. 96 frames; 4081 bytes.
  SHA-256: `5768aae5d085b0245f980e306f703aec2ddd488d2a6cd7d8dd94884850957d4d`.
  An equivalent source can be created with `ffmpeg -f lavfi -i color=c=blue:s=32x32:r=24:d=4 -an -c:v libx264 -pix_fmt yuv420p -movflags +faststart solid-4s.mp4`.
  Encoder versions may change bytes; update hashes only after checking the fixture properties and tests.
- `fragmented-duration.mp4`: the same 96 compressed samples in a fragmented MP4.
  Its empty-table initial movie/track headers declare four seconds, and its
  fragments contain four seconds. The encountered AVFoundation release reports
  about 8.083 seconds, while actual presentation naturally ends around 4.083 seconds
  (the unchanged B-frame composition offset adds 1/12 second). The samples span
  four seconds. This reproduces
  the formerly private-video end/loop regression without including that video.
  If a later OS fixes metadata interpretation, the two-loop behavioral test
  should continue passing; the test does not require an incorrect doubled duration.
  3808 bytes; SHA-256: `1d3e7a2b30606e59e0dbf2d1847f5416198aa941951b97d0e1b6a8c1a8ae2c89`.

`xcrun swift regenerate.swift` recreates only the fragmented fixture from `solid-4s.mp4`
using an already installed ffmpeg for stream copying and Foundation data operations
for the three duration fields. Run it from this resource directory with the same Xcode toolchain used for development. It is a manual fixture maintenance command, never
part of the app build or test run. The script prints the resulting hashes.

- `audio-tail.mp4`: approximately 1.08 seconds (26 frames) copied from the repository's synthetic `motion-4s.mp4`,
  with a two-second 440 Hz AAC tone. It checks that shortening a preview timeline
  preserves overlapping audio and paused speed; the final wallpaper stays silent.
  SHA-256: `4b4c18f74e170eb0d703bb8a14781ce0c0987a5258538f3683e2d9c4fb4d2d53`.
  Regenerate from the repository root with an already installed ffmpeg:

  ```sh
  ffmpeg -t 1 -i tests/fixtures/media/motion-4s.mp4 -f lavfi -i sine=frequency=440:duration=2 -map 0:v:0 -map 1:a:0 -c:v copy -c:a aac macos/PhontoApp/Tests/PhontoManagerTests/Resources/audio-tail.mp4
  ```
