# Third-party dependency lock

- The three architecture locks correspond to the 44 dylib filenames published
  by IINA at `https://iina.io/dylibs/1.5.2/<architecture>/filelist.txt`; the
  source reference set is [IINA's 1.5.2 Xcode project](https://github.com/iina/iina/blob/v1.5.2/iina.xcodeproj/project.pbxproj).
- IINA's [1.5.2 release](https://github.com/iina/iina/releases/tag/v1.5.2) includes
  a JPEG XL/Brotli security update. The project links JPEG XL 0.13, not the
  previous 0.11 ABI.
- These dylib digests were calculated from the nonempty artifacts served by
  those exact versioned HTTPS URLs on 2026-12-24. The source host does not
  publish a separate checksum manifest at the standard checksum file names
  checked. These locks detect later byte changes; they do **not** independently
  authenticate the original publisher.
- The yt-dlp and three plugin digests in `tools.sha256` are from the respective
  official GitHub release asset metadata; the URLs pin their release tags.
  Review the release notes and update the exact version and digest together.

Do not replace a mismatched checksum or substitute an older library to make a
build pass. Review upstream provenance, the dependency ABI and security updates,
then rerun the helper tests and native CI.
