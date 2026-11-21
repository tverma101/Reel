//
//  PortablePlaybackResume.swift
//  iina
//
//  Identifies an identical media file after it was moved to another local volume so its saved
//  playback position can follow it. Fingerprinting runs on a single worker with a bounded I/O
//  budget; an unavailable or saturated worker falls back to mpv's native resume.
//

import CryptoKit
import Darwin
import Foundation

enum PortablePlaybackResume {
  private static let sampleSize = 64 * 1024
  private static let worker = DispatchQueue(label: "ReelPortableResume", qos: .userInitiated)
  private static let available = DispatchSemaphore(value: 1)

  /// Runs at most one fingerprint/borrow pass at a time. Returns `false` when a pass is already
  /// in flight so the caller can continue with mpv's native resume instead of queueing up.
  static func submit(_ work: @escaping () -> Void) -> Bool {
    guard available.wait(timeout: .now()) == .success else { return false }
    worker.async {
      defer { available.signal() }
      work()
    }
    return true
  }

  /// A stable identity for a local file's bytes: size plus a bounded sample of its contents.
  /// Returns `nil` for anything that cannot be read as a regular local file.
  static func fingerprint(of url: URL) -> String? {
    guard url.isFileURL, let values = try? url.resourceValues(forKeys: [.volumeIsLocalKey]),
          values.volumeIsLocal == true else { return nil }
    return withRegularFile(url) { file, size in
      guard size > 0 else { return nil }
      let span = UInt64(sampleSize)
      // Read small media once, otherwise bounded samples at the start, middle and end.
      let offsets: [UInt64] = size <= 3 * span ? [0] : [0, (size - span) / 2, size - span]
      let count = Int(size <= 3 * span ? size : span)
      var hash = SHA256()
      for offset in offsets {
        try file.seek(toOffset: offset)
        guard let data = try file.read(upToCount: count), data.count == count else { return nil }
        hash.update(data: data)
      }
      return "v1:\(size):\(hash.finalize().map { String(format: "%02x", $0) }.joined())"
    }
  }

  /// Picks the single newest history entry matching `fingerprint`. `nil` when there is no match
  /// or the newest match is the current file itself, which keeps mpv's native resume in charge.
  /// Reading is lazy and allocates nothing beyond the one matched ID.
  static func sourceWatchLaterID(in recentHistory: some Sequence<(fingerprint: String?, watchLaterID: String)>,
                                 matching fingerprint: String, excluding currentID: String) -> String? {
    guard let match = recentHistory.prefix(2048).first(where: { $0.fingerprint == fingerprint }),
          match.watchLaterID != currentID else { return nil }
    return match.watchLaterID
  }

  /// The saved start position in one existing watch-later file, or `nil` so mpv's native resume
  /// decides. Only the numeric `start` is borrowed; other mpv settings are never applied. mpv
  /// writes its MD5 filenames uppercase; the stored history ID keeps its own casing.
  static func position(in directory: URL, watchLaterID id: String, duration: Double) -> Double? {
    guard duration.isFinite, duration > 0, id.utf8.count == 32,
          id.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else { return nil }
    let position: Double? = withRegularFile(directory.appendingPathComponent(id.uppercased())) { file, size in
      guard size > 0, size <= 4096, let data = try file.read(upToCount: Int(size)),
            data.count == Int(size), let text = String(data: data, encoding: .utf8) else { return nil }
      // Only borrow a numeric start. Don't interpret other mpv settings.
      return text.split(whereSeparator: \.isNewline).lazy
        .filter { $0.hasPrefix("start=") }.compactMap { Double($0.dropFirst(6)) }.first
    }
    guard let position, position.isFinite, position > 0, position < duration else { return nil }
    return position
  }

  /// Opens `url` without following links, reads it only if it is a regular file, and verifies the
  /// file did not change while it was being sampled.
  private static func withRegularFile<T>(_ url: URL,
                                         _ read: (FileHandle, UInt64) throws -> T?) -> T? {
    let descriptor = url.withUnsafeFileSystemRepresentation { path in
      path.map { Darwin.open($0, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW) } ?? -1
    }
    guard descriptor >= 0 else { return nil }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    var before = stat()
    guard fstat(descriptor, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG,
          let size = UInt64(exactly: before.st_size) else { return nil }
    guard let result = try? read(file, size) else { return nil }
    var after = stat()
    guard fstat(descriptor, &after) == 0, before.st_size == after.st_size,
          before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
          before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else { return nil }
    return result
  }
}
