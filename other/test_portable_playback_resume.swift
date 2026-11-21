// Checks for iina/PortablePlaybackResume.swift, driven by check_portable_playback_resume.sh.
// Exercises fingerprint stability across moves, sampled-change detection, unreadable inputs, the
// watch-later start borrow rules and the single in-flight worker slot, all inside a temp folder.
import Foundation

func check(_ condition: @autoclosure () -> Bool, _ message: String) {
  if !condition() { print("FAIL: \(message)"); exit(1) }
}

func media(_ size: Int, seed: Int = 0) -> Data {
  Data((0..<size).map { UInt8(truncatingIfNeeded: ($0 &* 31) &+ ($0 / 4096) &+ seed) })
}

@main
struct PortablePlaybackResumeChecks {
  static let manager = FileManager.default

  static func write(_ data: Data, to url: URL) {
    do { try data.write(to: url) } catch { check(false, "write \(url.path): \(error)") }
  }

  static func main() {
    let root = manager.temporaryDirectory
      .appendingPathComponent("reel-portable-resume-\(UUID().uuidString)", isDirectory: true)
    defer { try? manager.removeItem(at: root) }
    let dirA = root.appendingPathComponent("a", isDirectory: true)
    let dirB = root.appendingPathComponent("b", isDirectory: true)
    let watchLater = root.appendingPathComponent("watch-later", isDirectory: true)
    for dir in [dirA, dirB, watchLater] {
      do { try manager.createDirectory(at: dir, withIntermediateDirectories: true) }
      catch { check(false, "mkdir \(dir.path): \(error)") }
    }

    // Identical bytes under a different name, directory and mtime keep their fingerprint.
    let small = media(40_000, seed: 3)
    let original = dirA.appendingPathComponent("movie.mkv")
    write(small, to: original)
    guard let id = PortablePlaybackResume.fingerprint(of: original) else {
      check(false, "a regular local file must fingerprint"); return
    }
    check(id.hasPrefix("v1:\(small.count):"), "fingerprint records the sampled format and size")
    check(id.count == "v1:".count + String(small.count).count + 1 + 64,
          "fingerprint must end in a SHA-256 hex digest")

    let copied = dirB.appendingPathComponent("renamed.mov")
    do {
      try manager.copyItem(at: original, to: copied)
      // A move across volumes changes the modification time; the identity must not.
      try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_234_567)],
                                ofItemAtPath: copied.path)
    } catch { check(false, "copy fixture: \(error)") }
    check(PortablePlaybackResume.fingerprint(of: copied) == id,
          "identical bytes at another path must keep the fingerprint")

    let renamed = dirA.appendingPathComponent("movie-renamed.mkv")
    do { try manager.moveItem(at: original, to: renamed) } catch { check(false, "rename: \(error)") }
    check(PortablePlaybackResume.fingerprint(of: renamed) == id,
          "a rename must keep the fingerprint")

    // Long media is sampled at the start, middle and end; a sampled change differs.
    let span = 64 * 1024
    let longSize = 5 * span + 12345
    var longBytes = media(longSize, seed: 11)
    let longFile = dirA.appendingPathComponent("long.mkv")
    write(longBytes, to: longFile)
    guard let longID = PortablePlaybackResume.fingerprint(of: longFile) else {
      check(false, "a long local file must fingerprint"); return
    }
    check(longID.hasPrefix("v1:\(longSize):"), "long fingerprint records the size")
    let middle = Int((UInt64(longSize) - UInt64(span)) / 2) + span / 2
    longBytes[middle] ^= 0xFF
    let altered = dirA.appendingPathComponent("long.mkv") // same name and size, different bytes
    try? manager.removeItem(at: altered)
    write(longBytes, to: altered)
    check(PortablePlaybackResume.fingerprint(of: altered) != longID,
          "a byte change inside the sampled middle must change the fingerprint")

    // Anything that is not a readable, non-empty regular local file declines to fingerprint.
    let link = dirA.appendingPathComponent("link.mkv")
    do { try manager.createSymbolicLink(at: link, withDestinationURL: renamed) }
    catch { check(false, "symlink fixture: \(error)") }
    check(PortablePlaybackResume.fingerprint(of: link) == nil, "a symlink must not be followed")
    check(PortablePlaybackResume.fingerprint(of: dirA) == nil, "a directory is not media")
    let empty = dirA.appendingPathComponent("empty.mkv")
    write(Data(), to: empty)
    check(PortablePlaybackResume.fingerprint(of: empty) == nil, "an empty file has no fingerprint")
    check(PortablePlaybackResume.fingerprint(of: dirA.appendingPathComponent("missing.mkv")) == nil,
          "a missing file has no fingerprint")
    check(PortablePlaybackResume.fingerprint(of: URL(string: "https://example.test/movie.mkv")!) == nil,
          "remote URLs are not portable")
    check(PortablePlaybackResume.fingerprint(of: renamed) != nil,
          "the source file still fingerprints after the checks above")

    // History selection keeps only the single newest entry with matching bytes.
    let lowerID = "fedcba9876543210fedcba9876543210"
    let olderID = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    check(PortablePlaybackResume.sourceWatchLaterID(
      in: [(fingerprint: Optional("v1:1:x"), watchLaterID: lowerID)],
           matching: "v1:1:x", excluding: "00000000000000000000000000000000") == lowerID,
          "a matching entry returns its watch-later ID")
    check(PortablePlaybackResume.sourceWatchLaterID(
      in: [(fingerprint: Optional("v1:1:x"), watchLaterID: "00000000000000000000000000000000"),
           (fingerprint: Optional("v1:1:x"), watchLaterID: lowerID)],
           matching: "v1:1:x", excluding: "00000000000000000000000000000000") == nil,
          "when the newest match is the current file, ordinary resume wins")
    check(PortablePlaybackResume.sourceWatchLaterID(
      in: [(fingerprint: Optional("v1:1:x"), watchLaterID: lowerID),
           (fingerprint: Optional("v1:1:x"), watchLaterID: olderID)],
           matching: "v1:1:x", excluding: "00000000000000000000000000000000") == lowerID,
          "the newest matching entry wins over an older alias")
    check(PortablePlaybackResume.sourceWatchLaterID(
      in: [(fingerprint: nil, watchLaterID: "11111111111111111111111111111111"),
           (fingerprint: Optional("v1:1:x"), watchLaterID: lowerID)],
           matching: "v1:1:x", excluding: "00000000000000000000000000000000") == lowerID,
          "entries without a fingerprint never match")
    check(PortablePlaybackResume.sourceWatchLaterID(
      in: [(fingerprint: Optional("v1:1:y"), watchLaterID: "11111111111111111111111111111111"),
           (fingerprint: Optional("v1:1:x"), watchLaterID: lowerID)],
           matching: "v1:1:x", excluding: "00000000000000000000000000000000") == lowerID,
          "unrelated newer entries are skipped")
    check(PortablePlaybackResume.sourceWatchLaterID(
      in: Array(repeating: (fingerprint: Optional("v1:1:z"), watchLaterID: "11111111111111111111111111111111"),
                count: 2048) + [(fingerprint: Optional("v1:1:x"), watchLaterID: lowerID)],
           matching: "v1:1:x", excluding: "00000000000000000000000000000000") == nil,
          "a match beyond the 2048-entry bound is not found")

    // Watch-later borrowing: mpv writes uppercase MD5 filenames while stored history IDs keep
    // their own (lowercase) casing; only start is read, comments and other settings ignored.
    write("# watch later\nstart=41.25\npause=yes\nvolume=30\n".data(using: .utf8)!,
          to: watchLater.appendingPathComponent(lowerID.uppercased()))
    check(PortablePlaybackResume.position(in: watchLater, watchLaterID: lowerID,
                                          duration: 120) == 41.25,
          "a stored ID finds its uppercase watch-later file")
    check(PortablePlaybackResume.position(in: watchLater, watchLaterID: lowerID,
                                          duration: 41.25) == nil,
          "a start at the duration boundary is not a resumable position")
    check(PortablePlaybackResume.position(in: watchLater, watchLaterID: lowerID,
                                          duration: .nan) == nil,
          "an unknown duration cannot bound a borrowed position")
    check(PortablePlaybackResume.position(in: watchLater, watchLaterID: olderID,
                                          duration: 120) == nil,
          "an ID with no watch-later file means native resume")

    // Each malformed start is rejected on its own; none is masked by a fallthrough.
    write("start=130\n".data(using: .utf8)!,
          to: watchLater.appendingPathComponent("BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"))
    write("start=-4\n".data(using: .utf8)!,
          to: watchLater.appendingPathComponent("CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC"))
    write("start=nan\nstart=+inf\n".data(using: .utf8)!,
          to: watchLater.appendingPathComponent("DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD"))
    write("start=soon\n".data(using: .utf8)!,
          to: watchLater.appendingPathComponent("EEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEE"))
    for (name, reason) in [
      ("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", "a start beyond the duration"),
      ("cccccccccccccccccccccccccccccccc", "a negative start"),
      ("dddddddddddddddddddddddddddddddd", "non-finite starts"),
      ("eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee", "a non-numeric start"),
    ] {
      check(PortablePlaybackResume.position(in: watchLater, watchLaterID: name,
                                            duration: 120) == nil, reason)
    }
    // IDs that are not exactly 32 hex digits — including traversal attempts — are never opened.
    write("start=1\n".data(using: .utf8)!, to: root.appendingPathComponent("escape"))
    check(PortablePlaybackResume.position(
      in: watchLater,
      watchLaterID: "../escape".padding(toLength: 32, withPad: ".", startingAt: 0),
      duration: 120) == nil, "a traversal-shaped ID must be rejected before opening")
    check(PortablePlaybackResume.position(
      in: watchLater, watchLaterID: "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz",
      duration: 120) == nil, "non-hex IDs must be rejected before uppercasing")

    // The borrow path never touches the media file: the media file may already be gone while its
    // watch-later entry remains.
    let movedSource = dirB.appendingPathComponent("gone.mkv")
    write(media(5_000, seed: 5), to: movedSource)
    try? manager.removeItem(at: movedSource)
    check(PortablePlaybackResume.position(in: watchLater, watchLaterID: lowerID,
                                          duration: 120) == 41.25,
          "a stale source file must not block borrowing from its watch-later entry")

    // Only one fingerprint pass may run at a time; saturation declines instead of queueing.
    let gate = DispatchSemaphore(value: 0)
    let done = DispatchSemaphore(value: 0)
    check(PortablePlaybackResume.submit {
      gate.wait()
      done.signal()
    }, "the first worker submission must be accepted")
    check(!PortablePlaybackResume.submit {}, "a second pass must not queue behind the first")
    gate.signal()
    check(done.wait(timeout: .now() + 10) == .success, "the blocked worker did not finish")
    let ran = DispatchSemaphore(value: 0)
    var accepted = false
    for _ in 0..<1_000_000 where !accepted {
      accepted = PortablePlaybackResume.submit { ran.signal() }
    }
    check(accepted, "the released worker slot must accept work again")
    check(ran.wait(timeout: .now() + 10) == .success, "the re-accepted worker did not run")

    print("Portable playback resume checks passed")
  }
}
