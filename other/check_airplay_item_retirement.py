#!/usr/bin/env python3
"""Exercise the production AirPlay item-retirement path and pump wakeups without a receiver."""

from pathlib import Path
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / "iina/AirPlayAudioBridge.swift").read_text()


def method(source, marker):
    start = source.index(marker)
    brace = source.index("{", start)
    depth, end = 1, brace + 1
    while depth:
        depth += (source[end] == "{") - (source[end] == "}")
        end += 1
    return source[start:end]


def section(source, start_marker, end_marker):
    start = source.index(start_marker)
    return source[start:source.index(end_marker, start)]


RETIRE = method(SOURCE, "  private func retireItemKeepingRoute()")
SET_PLAYHEAD = method(SOURCE, "  func setPlayhead(seconds: Double)")
SHARED = method(SOURCE, "  private final class SharedState")
PUMP = method(SOURCE, "  private func pump()")
SCHEDULE = method(SOURCE, "  private func schedulePump()")

# The callers must actually retire through the new path.
release = section(SOURCE, "  private func releaseFile(", "  private func retireItemKeepingRoute()")
assert "retireItemKeepingRoute()" in release, "releaseFile must retire the item it keeps"
assert "waitingForSeekSnapshot = false" in release and "seekSnapshotStartedAt = nil" in release, \
    "releaseFile must cancel a pending seek snapshot like cancelHold does"
assert "replaceItem(with: nil)" in release, "releaseFile must keep the no-route teardown"
disengage = section(SOURCE, "  private func disengage()", "  private func audioSelection()")
assert "let wasCarrying = isCarrying" in disengage and \
    "releaseFile(allowsNoActivePlaylistEntry: true)" in disengage, \
    "the route-retaining disengage branch must run the real release path"
assert "playbackBackendChanged()" in disengage, \
    "retiring the carried item must still notify live captions"
no_audio = section(SOURCE, "case .noAudio:", "case .unsupported:")
assert "releaseFile()" in no_audio and "itemSelection = nil" not in no_audio, \
    "the no-audio selection must retire through releaseFile"
supported = section(SOURCE, "case .supported(let selection):", "case .noAudio:")
assert "if !isEngaged, !engage() { return }" in supported, \
    "engagement must wait for a supported selection"
assert "engage()" not in section(SOURCE, "    switch selection {", "case .supported"), \
    "a no-audio selection must not flip mpv's output to null"

# The pump must stop rescheduling itself at an exhausted window.
assert "schedulePump(after:" not in SCHEDULE and "asyncAfter" not in SCHEDULE, \
    "pumps must be driven by events, not a polling delay"
assert "schedulePump(after:" not in PUMP, \
    "an ineligible request window must wait for a request, cancel or playhead wakeup"
assert "shared.updatePlayhead(" in SET_PLAYHEAD and "seconds.isFinite" in SET_PLAYHEAD, \
    "setPlayhead must clamp through the guarded shared update before waking the pump"
assert "schedulePump(after:" not in SOURCE, "no caller may reintroduce the polling pump"

HARNESS = r'''
import Foundation

final class ItemStub {}
final class AVPlayerStub {
  var currentItem: ItemStub? = ItemStub()
  var pauses = 0
  var replaces = 0
  func pause() { pauses += 1 }
  func replaceCurrentItem(with item: ItemStub?) { currentItem = item; replaces += 1 }
}
final class LoaderStub {
  var invalidated = false
  func invalidate() { invalidated = true }
}
final class FeederStub {
  var attachCount = 0
  func attach(_ loader: LoaderStub?) { attachCount += 1 }
}

__SHARED__

final class Bridge {
  var itemSelection: Int? = 1
  var loader: LoaderStub? = LoaderStub()
  var itemGeneration = 7
  var itemStatusObservation: Any? = "observation"
  var rebuildItemAfterSeek = true
  var avPlayer: AVPlayerStub? = AVPlayerStub()
  let playheadFeeder = FeederStub()
  var timerStops = 0
  func stopSynchronizationTimers() { timerStops += 1 }

  __RETIRE__
}

func check(_ condition: @autoclosure () -> Bool, _ message: String) {
  if !condition() { print("FAIL: \(message)"); exit(1) }
}

for cycle in 0..<1000 {
  let bridge = Bridge()
  let retainedItem = bridge.avPlayer!.currentItem
  let loader = bridge.loader
  bridge.retireItemKeepingRoute()
  check(bridge.itemSelection == nil, "\(cycle): retired selection stayed live")
  check(bridge.loader == nil && loader?.invalidated == true,
        "\(cycle): retired loader stayed live")
  check(bridge.itemStatusObservation == nil, "\(cycle): item observer stayed live")
  check(!bridge.rebuildItemAfterSeek, "\(cycle): a retired item must not be rebuilt after a seek")
  check(bridge.itemGeneration == 8, "\(cycle): generation must advance exactly once")
  check(bridge.avPlayer!.currentItem === retainedItem && bridge.avPlayer!.replaces == 0,
        "\(cycle): the paused route item must be kept, not replaced")
  check(bridge.playheadFeeder.attachCount == 1, "\(cycle): feeder must detach the retired loader")
  check(bridge.timerStops == 1, "\(cycle): sync timers must stop with no carried item")
  bridge.retireItemKeepingRoute()
  check(bridge.itemGeneration == 8 && bridge.timerStops == 1 && bridge.avPlayer!.pauses == 1,
        "\(cycle): a second retire must do no work")
}

// The shared playhead gate wakes the pump only on a real position change, never after teardown.
final class LoaderHarness {
  let queue = DispatchQueue(label: "retire-check-loader")
  let shared = SharedState()
  let frameCount: Int64 = 4_800_000
  static let sampleRate = 48_000.0
  private let countLock = NSLock()
  private var scheduledPumps = 0
  var pumpCount: Int { countLock.lock(); defer { countLock.unlock() }; return scheduledPumps }
  func schedulePump() { countLock.lock(); scheduledPumps += 1; countLock.unlock() }

  __SET_PLAYHEAD__
}

let harness = LoaderHarness()
check(harness.shared.updatePlayhead(100), "the first playhead update must move")
check(!harness.shared.updatePlayhead(100), "a repeated playhead update must be ignored")
harness.setPlayhead(seconds: 0.75)
harness.queue.sync {}
check(harness.pumpCount == 1, "a moved playhead must wake the pump")
check(!harness.shared.updatePlayhead(Int64(0.75 * LoaderHarness.sampleRate)),
      "the playhead the speaker reported must already be current")
harness.setPlayhead(seconds: 0.75)
harness.queue.sync {}
check(harness.pumpCount == 1, "a repeated playhead must not wake the pump")
harness.setPlayhead(seconds: .greatestFiniteMagnitude)
harness.queue.sync {}
check(harness.pumpCount == 2, "an out-of-range playhead must clamp to the stream end and wake")
check(!harness.shared.updatePlayhead(harness.frameCount),
      "the clamped playhead must already be current")
harness.setPlayhead(seconds: .greatestFiniteMagnitude)
harness.queue.sync {}
check(harness.pumpCount == 2, "a repeated clamped playhead must not wake the pump")
harness.setPlayhead(seconds: .nan)
harness.queue.sync {}
check(harness.pumpCount == 2, "a non-finite playhead must not wake the pump")
harness.shared.invalidate()
harness.setPlayhead(seconds: 1.5)
harness.queue.sync {}
check(harness.pumpCount == 2, "an invalidated loader must not wake the pump")

print("AirPlay item retirement checks passed")
'''


def run(retire, shared, set_playhead):
    with tempfile.TemporaryDirectory(prefix="reel-airplay-retire-") as directory:
        directory = Path(directory)
        swift = directory / "main.swift"
        # Top-level checks cannot call private members; the body under test is unchanged.
        swift.write_text(HARNESS.replace("__RETIRE__", retire.replace("private func", "func"))
                         .replace("__SHARED__", shared.replace("private final class", "final class"))
                         .replace("__SET_PLAYHEAD__", set_playhead))
        binary = directory / "check"
        compiled = subprocess.run(["swiftc", str(swift), "-o", str(binary)],
                                  capture_output=True, text=True)
        assert compiled.returncode == 0, compiled.stdout + compiled.stderr
        return subprocess.run([str(binary)], capture_output=True, text=True, timeout=30)


result = run(RETIRE, SHARED, SET_PLAYHEAD)
assert result.returncode == 0, result.stdout + result.stderr
print(result.stdout.strip())

for retire, set_playhead, expected in [
    (RETIRE.replace("    itemSelection = nil\n", "", 1), SET_PLAYHEAD,
     "retired selection stayed live"),
    (RETIRE.replace("    loader?.invalidate()\n", "", 1), SET_PLAYHEAD,
     "retired loader stayed live"),
    (RETIRE, SET_PLAYHEAD.replace("    guard shared.updatePlayhead(frames) else { return }\n",
                                  "", 1), "must already be current"),
]:
    assert retire != RETIRE or set_playhead != SET_PLAYHEAD, \
        "negative control did not mutate production code"
    negative = run(retire, SHARED, set_playhead)
    assert negative.returncode != 0 and expected in negative.stdout, \
        expected + ":\n" + negative.stdout + negative.stderr
print("All three pre-fix negative controls failed as expected")
