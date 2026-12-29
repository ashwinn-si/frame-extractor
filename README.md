<img src="Assets/AppIcon.png" width="128" alt="Frame Extractor icon">

# Frame Extractor

A Mac app that saves video frames as images at full resolution.

- **iPhone videos (.mov)** export as HEIC by default. Every stored pixel value is identical to the decoded video.
- **MP4 videos** export as 16-bit PNG by default. PNG stores RGB and video stores YCbCr, so colours are converted once, at 16-bit precision, with no compression loss.
- Other formats: TIFF, Photoshop, 8-bit PNG, BMP, TGA, JPEG, AVIF, JPEG 2000, GIF, PDF. The app says which ones lose quality.

Needs an Apple silicon Mac with macOS 26 or later.

## Build

    ./scripts/build-dmg.sh

This writes the app and the DMG to `dist/`.

## Test

    swift test

The tests make short videos whose frames carry a barcode of their number, then check that the right frames are saved.

## How HEIC stays exact

Apple's own HEIC export is lossy, even at 100% quality. This app encodes each frame with x265 in lossless mode, compares the
result with the original samples before saving, and writes the HEIC container itself (`Sources/FrameEngine/HEIFWriter.swift`).
Rotation is stored as a tag, so pixels are never resampled.

## Known limits

- Tested with generated HEVC, HDR, H.264 and ProRes 422 videos. Dolby Vision clips have not been tested.
- ProRes 4444 and 12-bit video are refused, because they can't be saved without loss here.
- The app is not notarized. On another Mac, allow it in System Settings > Privacy & Security after the first launch attempt.

## Licence

GPL version 2 or later (see `LICENSE`), because the app links [x265](https://www.x265.org), which is under the GPL.
`Vendor/x265/libx265.a` is the arm64 library from Homebrew's x265 4.2 package. Its source code is at
https://bitbucket.org/multicoreware/x265_git/downloads/x265_4.2.tar.gz, and the build recipe is at
https://github.com/Homebrew/homebrew-core/blob/HEAD/Formula/x/x265.rb.
