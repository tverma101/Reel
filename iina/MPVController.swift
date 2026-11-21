//
//  MPVController.swift
//  iina
//
//  Created by lhc on 8/7/16.
//  Copyright © 2016 lhc. All rights reserved.
//

import Cocoa
import JavaScriptCore
import VideoToolbox

fileprivate let yes_str = "yes"
fileprivate let no_str = "no"

/// Change this variable to adjust mpv log level.
///
/// Available levels:
/// |  Level  | Output  |
/// | --- | --- |
/// | no  | complete silence |
/// | fatal | fatal messages only |
/// | error | error messages |
/// | warn  | warning messages |
/// | info | informational message |
/// | status | status messages (default) |
/// | v | verbose messages |
/// | debug | debug messages |
/// | trace | very noisy debug messages |
/// - Important: The mpv event system uses an event queue of limited size. If events are not read quickly enough the queue can
///     overflow resulting in events being dropped. Loss of events can trigger severe malfunctions. IINA's ability to include mpv log
///     messages in the IINA log file relies up the mpv `MPV_EVENT_LOG_MESSAGE` event. There is a danger that mpv will emit log
///     messages at a rate that exceeds IINA's ability to empty the event queue before it overflows. For this reason IINA intentionally
///     limits the mpv log level to `warn`. If you change the level to debug a problem be aware that the event queue could overflow
///     and drop events resulting in odd behavior.
fileprivate let MPVLogLevel = "warn"
fileprivate let logLevelMap: [String: Logger.Level] = ["fatal": .error,
                                                       "error": .error,
                                                       "warn": .warning,
                                                       "info": .debug,
                                                       "v": .verbose,
                                                       "debug": .debug,
                                                       "trace": .verbose]

// FIXME: should be moved to a separated file
struct MPVHookValue {
  typealias Block = (@escaping () -> Void) -> Void

  var id: String?
  var isJavascript: Bool
  var block: Block?
  var jsBlock: JSManagedValue!
  var context: JSContext!

  init(withIdentifier id: String, jsContext context: JSContext, jsBlock block: JSValue, owner: JavascriptAPIMpv) {
    self.id = id
    self.isJavascript = true
    self.jsBlock = JSManagedValue(value: block)
    self.context = context
    context.virtualMachine.addManagedReference(self.jsBlock, withOwner: owner)
  }

  init(withBlock block: @escaping Block) {
    self.isJavascript = false
    self.block = block
  }

  func call(withNextBlock next: @escaping () -> Void) {
    if isJavascript {
      let block: @convention(block) () -> Void = { next() }
      guard let callback = jsBlock.value else {
        next()
        return
      }
      callback.call(withArguments: [JSValue(object: block, in: context)!])
      if callback.forProperty("constructor")?.forProperty("name")?.toString() != "AsyncFunction" {
        next()
      }
    } else {
      block!(next)
    }
  }
}

/// Makes an MPV hook continuation safe when callbacks race queue overflow or shutdown teardown.
private final class MPVHookContinuation {
  private let lock = NSLock()
  private var wasCalled = false
  private let body: () -> Void

  init(_ body: @escaping () -> Void) {
    self.body = body
  }

  func call() {
    lock.lock()
    let shouldCall = !wasCalled
    wasCalled = true
    lock.unlock()
    if shouldCall { body() }
  }
}

// Global functions

/// A lock-protected view of the mpv values used by Reel's AirPlay bridge. The bridge samples this
/// snapshot on the main thread instead of calling synchronous libmpv getters from its timers.
struct MPVAirPlaySnapshot {
  /// Advances as soon as the event reader observes START_FILE, fencing restores from the prior item.
  var fileTransitionGeneration: UInt64 = 0
  /// Playlist identity paired with the current START_FILE event.
  var currentPlaylistEntryID: Int64?
  var audioOutput: String?
  /// Advances for event-fed or recovery-read AO observations, independently of snapshot fencing.
  var audioOutputObservedGeneration: UInt64 = 0
  /// Literal raw async AO targets remain pending until mpv reports a matching value.
  var pendingRawAudioOutputIntents: [MPVAirPlayPendingAudioOutputIntent] = []
  /// Raw async selectors have no literal targets; retain them in command order until each AO
  /// observation can be distinguished from an in-flight bridge write.
  var pendingRawAudioOutputCommands: [MPVAirPlayPendingRawAudioOutputCommand] = []
  /// The newest confirmed direct AO intent, cleared if a newer raw async selector has no known
  /// target. Retained across older bridge restores while it remains valid.
  var directAudioOutput: String?
  /// Increments when the direct AO intent changes or is invalidated.
  var directAudioOutputGeneration: UInt64 = 0
  /// Increments for accepted direct AO requests, including raw async requests awaiting an event.
  var audioOutputIntentGeneration: UInt64 = 0
  /// Orders direct AO actions by invocation, independent of property event delivery order.
  var nextDirectAudioOutputIntentSequence: UInt64 = 0
  var nextRawAudioOutputCommandReplyId: UInt64 = 0
  var rawAudioOutputResolutionInFlight = false
  var directAudioOutputIntentSequence: UInt64 = 0
  /// Fences snapshot readbacks against observed updates and in-flight direct `ao` write attempts.
  /// Setter-reply confirmation uses the cached value and direct-intent generation instead.
  var audioOutputGeneration: UInt64 = 0
  /// Prevents route reconciliation while a synchronous `ao` write has not settled yet.
  var audioOutputChangesInFlight = 0
  var rebaseStartTime: Bool?
  var isPaused: Bool?
  var pausedForCache: Bool?
  var timePosition: Double?
  /// `ProcessInfo.systemUptime` when `timePosition` was received. Samples arrive four times a
  /// second, so a reader extrapolates the picture's current position from this age.
  var timePositionSampledAt: TimeInterval?
  var audioPTS: Double?
  var duration: Double?
  var demuxerStartTime: Double?
  var streamOpenFilename: String?
  var estimatedVideoFPS: Double?
  var containerFPS: Double?
  var speed: Double?
  var speedObservationGeneration: UInt64 = 0
  var audioDelay: Double?
  var audioDelayObservationGeneration: UInt64 = 0
  /// True from START_FILE or a seek until PLAYBACK_RESTART. mpv drops its audio output if `ao` is
  /// set or reloaded in this window, and the restart then never completes: the picture stays still
  /// and silent. mpv re-seeks after a reload only once audio is playing. Command replies carry this
  /// value as of the command, since mpv reports both in order.
  var playbackRestartPending = false

  mutating func resetMediaValues() {
    pausedForCache = nil
    timePosition = nil
    timePositionSampledAt = nil
    audioPTS = nil
    duration = nil
    demuxerStartTime = nil
    streamOpenFilename = nil
    estimatedVideoFPS = nil
    containerFPS = nil
  }
}

struct MPVAirPlayTimingOwnership {
  let fileTransitionGeneration: UInt64
  let playlistEntryID: Int64
  let property: String
  let expectedValue: Double?
  let allowsNoActivePlaylistEntry: Bool
}

struct MPVAirPlayPendingAudioOutputIntent {
  let output: String
  let intentSequence: UInt64
}

struct MPVAirPlayPendingRawAudioOutputCommand {
  let intentSequence: UInt64
  let replyUserdata: UInt64?
  let requestedOutput: String?
  let fallbackAudioOutput: String?
  var commandResult: Int32?
}

private enum RawAudioOutputCommandKind {
  case set
  case cycle(canConfirmUnchanged: Bool)
  case cycleValues(values: [String]?, reversed: Bool)
}

private struct RawAudioOutputCommand {
  /// Nil means a selector or expanded target whose result cannot be known from its text.
  let output: String?
  let isAsynchronous: Bool
  let kind: RawAudioOutputCommandKind
  var intentSequence: UInt64 = 0
}

private struct MPVAirPlayAudioOutputWriteToken {
  let outputBeforeWrite: String?
  let intentGenerationBeforeWrite: UInt64
  let intentSequences: [UInt64]
}

private struct MPVAirPlaySnapshotRequestState {
  var generation: UInt64 = 0
  var pendingTokens = Set<UInt64>()
  var isDisabled = false
  var isRecoveringFromQueueOverflow = false
}

class MPVController: NSObject {
  struct UserData {
    static let screenshot: UInt64 = 1000000
    static let preferenceOptionCommand: UInt64 = 1000002
    static let airPlaySnapshotBase: UInt64 = 0xA17A_0000_0000_0000
    static let airPlayAudioCommandBase: UInt64 = 0xA17B_0000_0000_0000
    static let rawAudioOutputCommandBase: UInt64 = 0xA17C_0000_0000_0000
    private static let airPlayAudioCommandMask: UInt64 = 0xFFFF_0000_0000_0000

    static func isAirPlayAudioCommand(_ token: UInt64) -> Bool {
      (token & airPlayAudioCommandMask) == airPlayAudioCommandBase
    }
  }

  // The mpv_handle
  var mpv: OpaquePointer!
  var mpvRenderContext: OpaquePointer?

  private var openGLContext: CGLContextObj! = nil

  /// [DispatchQueue](https://developer.apple.com/documentation/dispatch/dispatchqueue) for reading `mpv`
  /// events.
  /// - Important: The mpv event system uses an event queue of limited size. If events are not read quickly enough with
  ///     `mpv_wait_event` the queue can overflow resulting in events being dropped. IINA can recover from the loss of some
  ///     types of mpv events, but certain mpv events are critical. If a critical event is discarded IINA will experience severe
  ///     malfunctions. For this reason this queue _must only_ be used for reading events. This also means processing of events
  ///     _must not be performed_ using this queue unless the work required can _always_ be accomplished _quickly_. Otherwise
  ///     processing _must be_ queued to another dispatch queue.
  /// - Important: To avoid using locking to prevent data races the convention is that processing involving data used by the UI is
  ///     never performed while running on this queue's thread and instead is queued for processing by the main thread .
  private lazy var queue = DispatchQueue(label: "com.colliderli.iina.controller",
                                         qos: .userInitiated, autoreleaseFrequency: .workItem)
  /// Owns the two lifecycle hooks whose delivery must not share the busy UI event queue.
  private let lifecycleHookQueue = DispatchQueue(label: "com.colliderli.iina.lifecycle-hooks",
                                                  qos: .userInitiated, autoreleaseFrequency: .workItem)
  private struct LifecycleHookInvocation {
    let hookID: UInt64
    let name: String
    let generation: UInt64
  }
  /// Created after `mpv_initialize`; accessed only on `lifecycleHookQueue` after setup.
  private var lifecycleHookClient: OpaquePointer?
  /// The lifecycle client's state is independent from the primary handle's shutdown marker.
  private var lifecycleHookShutdown = false
  private var lifecycleHookGeneration: UInt64 = 0
  private var lifecycleHookUserdata = Set<UInt64>()
  @Atomic private var lifecycleHookSafetyAvailable = false
  @Atomic private var lifecycleHookSetupComplete = false
  @Atomic private var lifecycleHookHasEverBeenAvailable = false
  private struct LifecycleHookRecoveryBoundary {
    var epoch: UInt64 = 0
    var fileGeneration: UInt64?
  }
  @Atomic private var lifecycleHookRecoveryBoundary = LifecycleHookRecoveryBoundary()
  /// These fields are confined to `lifecycleHookQueue`.
  private var activeLifecycleHook: LifecycleHookInvocation?
  private var lifecycleHookRecoveryPending = false
  private var lifecycleHookRetryAttempt = 0
  private var lifecycleHookRetryScheduled = false
  /// Snapshot queries share libmpv's core lock and must not delay the AppKit event thread.
  private let airPlaySnapshotQueue = DispatchQueue(label: "com.colliderli.iina.airplay-snapshot",
                                                    qos: .userInitiated, autoreleaseFrequency: .workItem)
  /// Gates queued AirPlay/snapshot/quit calls against the terminal marker. The event reader never
  /// takes this lock while polling so it can always dispatch hooks that unblock libmpv calls.
  private let airPlaySnapshotCallLock = NSLock()
  /// Serializes synchronous `ao` setters so the retained local-output intent follows libmpv write order.
  private let airPlayAudioOutputWriteLock = NSLock()
  /// Fences queued output writes against route changes processed on the main thread.
  private let airPlayRouteOwnershipLock = NSLock()
  /// Read and written only while `airPlayRouteOwnershipLock` is held.
  private var airPlayRouteOwnershipGeneration: UInt64 = 0
  /// Accessed only by the serial mpv event queue; pairs START_FILE with FILE_LOADED or END_FILE.
  private var activePlaylistLoadTransition: UInt64?
  /// Exact AirPlay ownership epoch paired with the current START_FILE event.
  private var activeFileTransitionGeneration: UInt64?
  @Atomic private var pendingPlaylistLoadTransitions: [UInt64] = []

  // Once the shutdown event is received, the main-thread handler destroys the mpv handle. Wakeup
  // callbacks can already have queued additional event reads, so those reads must stop before they
  // can call mpv_wait_event with a destroyed handle.
  @Atomic private var hasReceivedShutdownEvent = false
  @Atomic private var airPlaySnapshot = MPVAirPlaySnapshot()
  /// mpv queues `audio-buffer` plus its output's own buffer ahead of its audio clock, about 0.4 s for
  /// the `null` output by default, and the picture follows a speed change only once that queue has
  /// played. The AirPlay bridge holds the picture with brief speed changes, so each hold left the
  /// picture about 0.25 s behind the speaker and each user speed change up to 0.2 s. While the bridge
  /// has switched mpv to `null`, both buffers stay this short (nothing is audible from that output),
  /// which halves that lag; the drift loop corrects what remains. Not shorter: at 0.03 s the app's
  /// core thread missed refills about twice a minute, and each underrun stops `null`'s clock, so the
  /// picture fell steadily behind the speaker.
  static let airPlayNullAudioBuffer = 0.1
  /// `audio-buffer` as configured at startup, for every output other than the bridge's `null`.
  private var localAudioBuffer = 0.2
  @Atomic private var airPlaySnapshotRequests = MPVAirPlaySnapshotRequestState()
  @Atomic private var airPlayPreStartBarrierGeneration: UInt64?
  /// The fingerprint sampled by the on-preloaded hook for the file mpv is about to open. Cleared
  /// at each START_FILE so a stored identity can never be attributed to a different file.
  @Atomic private var portableResumeIdentity: (generation: UInt64, path: String, fingerprint: String)?

  var airPlayPlaybackSnapshot: MPVAirPlaySnapshot { airPlaySnapshot }
  var hasObservedShutdownEvent: Bool { hasReceivedShutdownEvent }

  unowned let player: PlayerCore

  var needRecordSeekTime: Bool = false
  var recordedSeekStartTime: CFTimeInterval = 0
  var recordedSeekTimeListener: ((Double) -> Void)?

  @Atomic private var hooks: [UInt64: MPVHookValue] = [:]
  private var hookCounter: UInt64 = 1

  let observeProperties: [String: mpv_format] = [
    MPVProperty.trackList: MPV_FORMAT_NODE,
    MPVProperty.playlistCount: MPV_FORMAT_INT64,
    MPVProperty.playlistCurrentPos: MPV_FORMAT_INT64,
    MPVProperty.playlistPlayingPos: MPV_FORMAT_INT64,
    MPVProperty.vf: MPV_FORMAT_NONE,
    MPVProperty.af: MPV_FORMAT_NONE,
    MPVProperty.audioDeviceList: MPV_FORMAT_NONE,
    MPVProperty.streamOpenFilename: MPV_FORMAT_STRING,
    MPVProperty.duration: MPV_FORMAT_DOUBLE,
    MPVProperty.demuxerStartTime: MPV_FORMAT_DOUBLE,
    MPVOption.TrackSelection.vid: MPV_FORMAT_INT64,
    MPVOption.TrackSelection.aid: MPV_FORMAT_INT64,
    MPVOption.TrackSelection.sid: MPV_FORMAT_INT64,
    MPVOption.Subtitles.secondarySid: MPV_FORMAT_INT64,
    MPVOption.PlaybackControl.pause: MPV_FORMAT_FLAG,
    MPVOption.PlaybackControl.rebaseStartTime: MPV_FORMAT_FLAG,
    MPVOption.PlaybackControl.loopPlaylist: MPV_FORMAT_STRING,
    MPVOption.PlaybackControl.loopFile: MPV_FORMAT_STRING,
    MPVProperty.chapter: MPV_FORMAT_INT64,
    MPVOption.Video.deinterlace: MPV_FORMAT_FLAG,
    MPVOption.Video.hwdec: MPV_FORMAT_STRING,
    MPVOption.Video.videoRotate: MPV_FORMAT_INT64,
    MPVOption.Audio.mute: MPV_FORMAT_FLAG,
    MPVOption.Audio.volume: MPV_FORMAT_DOUBLE,
    MPVOption.Audio.audioDelay: MPV_FORMAT_DOUBLE,
    MPVOption.Audio.ao: MPV_FORMAT_STRING,
    MPVOption.PlaybackControl.speed: MPV_FORMAT_DOUBLE,
    MPVOption.Subtitles.secondarySubDelay: MPV_FORMAT_DOUBLE,
    MPVOption.Subtitles.secondarySubPos: MPV_FORMAT_DOUBLE,
    MPVOption.Subtitles.secondarySubVisibility: MPV_FORMAT_FLAG,
    MPVOption.Subtitles.subDelay: MPV_FORMAT_DOUBLE,
    MPVOption.Subtitles.subPos: MPV_FORMAT_DOUBLE,
    MPVOption.Subtitles.subScale: MPV_FORMAT_DOUBLE,
    MPVOption.Subtitles.subVisibility: MPV_FORMAT_FLAG,
    MPVOption.Equalizer.contrast: MPV_FORMAT_INT64,
    MPVOption.Equalizer.brightness: MPV_FORMAT_INT64,
    MPVOption.Equalizer.gamma: MPV_FORMAT_INT64,
    MPVOption.Equalizer.hue: MPV_FORMAT_INT64,
    MPVOption.Equalizer.saturation: MPV_FORMAT_INT64,
    MPVOption.Window.fullscreen: MPV_FORMAT_FLAG,
    MPVOption.Window.ontop: MPV_FORMAT_FLAG,
    MPVOption.Window.windowScale: MPV_FORMAT_DOUBLE,
    MPVProperty.mediaTitle: MPV_FORMAT_STRING,
    MPVProperty.videoParamsRotate: MPV_FORMAT_INT64,
    MPVProperty.videoParamsPrimaries: MPV_FORMAT_STRING,
    MPVProperty.videoParamsGamma: MPV_FORMAT_STRING,
    MPVProperty.idleActive: MPV_FORMAT_FLAG,
    MPVProperty.currentAo: MPV_FORMAT_STRING
  ]

  /// Map from mpv codec name to core media video codec types.
  ///
  /// This map only contains the mpv codecs `adjustCodecWhiteList` can remove from the mpv `hwdec-codecs` option.
  /// If any codec types are added then `HardwareDecodeCapabilities` will need to be updated to support them.
  private let mpvCodecToCodecTypes: [String: [CMVideoCodecType]] = [
    "av1": [kCMVideoCodecType_AV1],
    "prores": [kCMVideoCodecType_AppleProRes422, kCMVideoCodecType_AppleProRes422HQ,
               kCMVideoCodecType_AppleProRes422LT, kCMVideoCodecType_AppleProRes422Proxy,
               kCMVideoCodecType_AppleProRes4444, kCMVideoCodecType_AppleProRes4444XQ,
               kCMVideoCodecType_AppleProResRAW, kCMVideoCodecType_AppleProResRAWHQ],
    "vp9": [kCMVideoCodecType_VP9]
  ]

  private let subsystem: Logger.Subsystem

  /// Creates a `MPVController` object.
  /// - Parameters:
  ///   - playerCore: The player this `MPVController` will be associated with.
  init(playerCore: PlayerCore) {
    self.player = playerCore
    subsystem = Logger.makeSubsystem("mpv\(player.playerNumber)", ["building.columns"])
    super.init()
  }

  deinit {
    removeOptionObservers()
  }

  /// Remove codecs from the hardware decoding white list that this Mac does not support.
  ///
  /// As explained in [HWAccelIntro](https://trac.ffmpeg.org/wiki/HWAccelIntro),  [FFmpeg](https://ffmpeg.org/)
  /// will automatically fall back to software decoding. _However_ when it does so `FFmpeg` emits an error level log message
  /// referring to "Failed setup". This has confused users debugging problems. To eliminate the overhead of setting up for hardware
  /// decoding only to have it fail, this method removes codecs from the mpv
  /// [hwdec-codecs](https://mpv.io/manual/stable/#options-hwdec-codecs) option that are known to not have
  /// hardware decoding support on this Mac. This is not comprehensive. This method only covers the recent codecs whose support
  /// for hardware decoding varies among Macs. This merely reduces the dependence upon the FFmpeg fallback to software decoding
  /// feature in some cases.
  private func adjustCodecWhiteList() {
    // Allow the user to override this behavior.
    guard !userOptionsContains(MPVOption.Video.hwdecCodecs) else {
      log("""
        Option \(MPVOption.Video.hwdecCodecs) has been set in advanced settings, \
        will not adjust white list
        """)
      return
    }
    guard let whitelist = getString(MPVOption.Video.hwdecCodecs) else {
      // Internal error. Make certain this method is called after mpv_initialize which sets the
      // default value.
      log("Failed to obtain the value of option \(MPVOption.Video.hwdecCodecs)", level: .error)
      return
    }
    log("Hardware decoding whitelist (\(MPVOption.Video.hwdecCodecs)) is set to \(whitelist)")
    var adjusted: [String] = []
    var needsAdjustment = false
    codecLoop: for codec in whitelist.components(separatedBy: ",") {
      guard let codecTypes = mpvCodecToCodecTypes[codec] else {
        // Not a codec this method supports removing. Retain it in the option value.
        adjusted.append(codec)
        continue
      }
      // The mpv codec name can map to multiple codec types. If hardware decoding is supported for
      // any of them retain the codec in the option value.
      for codecType in codecTypes {
        if HardwareDecodeCapabilities.shared.isSupported(codecType) {
          adjusted.append(codec)
          continue codecLoop
        }
      }
      needsAdjustment = true
      log("This Mac does not support \(codec) hardware decoding")
    }
    // Only set the option if a change is needed to avoid logging when nothing has changed.
    if needsAdjustment {
      chkErr(setOptionString(MPVOption.Video.hwdecCodecs, adjusted.joined(separator: ",")))
    }
  }

  /// Determine if this Mac has an Apple Silicon chip.
  /// - Returns: `true` if running on a Mac with an Apple Silicon chip, `false` otherwise.
  private func runningOnAppleSilicon() -> Bool {
    var sysinfo = utsname()
    let result = uname(&sysinfo)
    guard result == EXIT_SUCCESS else {
      log("uname failed returning \(result)", level: .error)
      return false
    }
    let data = Data(bytes: &sysinfo.machine, count: Int(_SYS_NAMELEN))
    guard let machine = String(bytes: data, encoding: .ascii) else {
      log("Failed to construct string for sysinfo.machine", level: .error)
      return false
    }
    return machine.starts(with: "arm64")
  }

  /// Apply a workaround for issue [#4486](https://github.com/iina/iina/issues/4486), if needed.
  ///
  /// On Macs with an Intel chip VP9 hardware acceleration is causing a hang in
  ///[VTDecompressionSessionWaitForAsynchronousFrames](https://developer.apple.com/documentation/videotoolbox/1536066-vtdecompressionsessionwaitforasy).
  /// This has been reproduced with FFmpeg and has been reported in ticket [9599](https://trac.ffmpeg.org/ticket/9599).
  ///
  /// The workaround removes VP9 from the value of the mpv [hwdec-codecs](https://mpv.io/manual/master/#options-hwdec-codecs) option,
  /// the list of codecs eligible for hardware acceleration.
  private func applyHardwareAccelerationWorkaround() {
    // The problem is not reproducible under Apple Silicon.
    guard !runningOnAppleSilicon() else {
      log("Running on Apple Silicon, not applying FFmpeg 9599 workaround")
      return
    }
    // Allow the user to override this behavior.
    guard !userOptionsContains(MPVOption.Video.hwdecCodecs) else {
      log("""
        Option \(MPVOption.Video.hwdecCodecs) has been set in advanced settings, \
        not applying FFmpeg 9599 workaround
        """)
      return
    }
    guard let whitelist = getString(MPVOption.Video.hwdecCodecs) else {
      // Internal error. Make certain this method is called after mpv_initialize which sets the
      // default value.
      log("Failed to obtain the value of option \(MPVOption.Video.hwdecCodecs)", level: .error)
      return
    }
    var adjusted: [String] = []
    var needsWorkaround = false
    codecLoop: for codec in whitelist.components(separatedBy: ",") {
      guard codec == "vp9" else {
        adjusted.append(codec)
        continue
      }
      needsWorkaround = true
    }
    if needsWorkaround {
      log("Disabling hardware acceleration for VP9 encoded videos to workaround FFmpeg 9599")
      chkErr(setOptionString(MPVOption.Video.hwdecCodecs, adjusted.joined(separator: ",")))
    }
  }

  /**
   Init the mpv context, set options
   */
  func mpvInit() {
    // Create a new mpv instance and an associated client API handle to control the mpv instance.
    mpv = mpv_create()

    // User default settings

    if Preference.bool(for: .enableInitialVolume) {
      setUserOption(PK.initialVolume, type: .int, forName: MPVOption.Audio.volume, sync: false,
                    level: .verbose)
    } else {
      setUserOption(PK.softVolume, type: .int, forName: MPVOption.Audio.volume, sync: false,
                    level: .verbose)
    }

    // - Advanced

    // disable internal OSD
    let useMpvOsd = Preference.bool(for: .enableAdvancedSettings) && Preference.bool(for: .useMpvOsd)
    if !useMpvOsd {
      chkErr(setOptionString(MPVOption.OSD.osdLevel, "0", level: .verbose))
    } else {
      player.displayOSD = false
    }

    // log
    if Logger.enabled {
      let path = Logger.logDirectory.appendingPathComponent("mpv.log").path
      chkErr(setOptionString(MPVOption.ProgramBehavior.logFile, path, level: .verbose))
    }

    // - General

    let setScreenshotPath = { (key: Preference.Key) -> String in
      let screenshotPath = Preference.string(for: .screenshotFolder)!
      return Preference.bool(for: .screenshotSaveToFile) ?
        NSString(string: screenshotPath).expandingTildeInPath :
        Utility.screenshotCacheURL.path
    }

    setUserOption(PK.screenshotFolder, type: .other, forName: MPVOption.Screenshot.screenshotDir,
                  level: .verbose, transformer: setScreenshotPath)
    setUserOption(PK.screenshotSaveToFile, type: .other, forName: MPVOption.Screenshot.screenshotDir,
                  level: .verbose, transformer: setScreenshotPath)

    setUserOption(PK.screenshotFormat, type: .other, forName: MPVOption.Screenshot.screenshotFormat,
                  verboseIfDefault: true) { key in
      let format: Preference.ScreenshotFormat = Preference.enum(for: key)
      // Workaround for mpv issue  #15107, HDR screenshots are unimplemented (gpu/gpu-next).
      // If the screenshot format is set to JPEG XL then set the screenshot-sw option to yes. This
      // causes the screenshot to be rendered by software instead of the VO. If a HDR video is being
      // displayed in HDR then the resulting screenshot will be HDR.
      self.chkErr(self.setOptionFlag(MPVOption.Screenshot.screenshotSw, format == .jxl,
                                     verboseIfDefault: true))
      return String(describing: format)
    }

    setUserOption(PK.screenshotTemplate, type: .string,
                  forName: MPVOption.Screenshot.screenshotTemplate)

    // Disable mpv's media key system as it now uses the MediaPlayer Framework.
    // Dropped media key support in 10.11 and 10.12.
    chkErr(setOptionString(MPVOption.Input.inputMediaKeys, no_str, level: .verbose))

    setUserOption(PK.keepOpenOnFileEnd, type: .other, forName: MPVOption.Window.keepOpen,
                  level: .verbose) { key in
      let keepOpen = Preference.bool(for: PK.keepOpenOnFileEnd)
      let keepOpenPl = !Preference.bool(for: PK.playlistAutoPlayNext)
      return keepOpenPl ? "always" : (keepOpen ? "yes" : "no")
    }

    setUserOption(PK.playlistAutoPlayNext, type: .other, forName: MPVOption.Window.keepOpen,
                  level: .verbose) { key in
      let keepOpen = Preference.bool(for: PK.keepOpenOnFileEnd)
      let keepOpenPl = !Preference.bool(for: PK.playlistAutoPlayNext)
      return keepOpenPl ? "always" : (keepOpen ? "yes" : "no")
    }

    chkErr(setOptionString("watch-later-directory", Utility.watchLaterURL.path, level: .verbose))
    setUserOption(PK.resumeLastPosition, type: .bool, forName: MPVOption.WatchLater.savePositionOnQuit,
                  verboseIfDefault: true)
    setUserOption(PK.resumeLastPosition, type: .bool, forName: MPVOption.WatchLater.resumePlayback,
                  verboseIfDefault: true)

    setUserOption(.initialWindowSizePosition, type: .string, forName: MPVOption.Window.geometry,
                  level: .verbose)

    // - Codec

    setUserOption(PK.videoThreads, type: .int, forName: MPVOption.Video.vdLavcThreads,
                  verboseIfDefault: true)
    setUserOption(PK.audioThreads, type: .int, forName: MPVOption.Audio.adLavcThreads,
                  verboseIfDefault: true)

    setUserOption(PK.hardwareDecoder, type: .other, forName: MPVOption.Video.hwdec,
                  verboseIfDefault: true) { key in
      return String(describing: Preference.enum(for: key) as Preference.HardwareDecoderOption)
    }

    setUserOption(PK.audioLanguage, type: .asyncOther, forName: MPVOption.TrackSelection.alang,
                  level: .verbose) { [weak self] key in
      self?.preferredTrackLanguage(for: key)
    }
    setUserOption(.autoSelectPreferredTrackLanguages, type: .asyncOther,
                  forName: MPVOption.TrackSelection.alang, level: .verbose) { [weak self] _ in
      self?.preferredTrackLanguage(for: .audioLanguage)
    }
    setUserOption(PK.maxVolume, type: .int, forName: MPVOption.Audio.volumeMax, level: .verbose)

    let spdifValue = { (key: Preference.Key) -> String in
      var spdif: [String] = []
      if Preference.bool(for: PK.spdifAC3) { spdif.append("ac3") }
      if Preference.bool(for: PK.spdifDTS){ spdif.append("dts") }
      if Preference.bool(for: PK.spdifDTSHD) { spdif.append("dts-hd") }
      if Preference.bool(for: PK.spdifEAC3) { spdif.append("eac3") }
      if Preference.bool(for: PK.spdifTRUEHD) { spdif.append("truehd") }
      return spdif.joined(separator: ",")
    }
    setUserOption(PK.spdifAC3, type: .other, forName: MPVOption.Audio.audioSpdif,
                  verboseIfDefault: true, transformer: spdifValue)
    setUserOption(PK.spdifDTS, type: .other, forName: MPVOption.Audio.audioSpdif,
                  verboseIfDefault: true, transformer: spdifValue)
    setUserOption(PK.spdifDTSHD, type: .other, forName: MPVOption.Audio.audioSpdif,
                  verboseIfDefault: true, transformer: spdifValue)
    setUserOption(PK.spdifEAC3, type: .other, forName: MPVOption.Audio.audioSpdif,
                  verboseIfDefault: true, transformer: spdifValue)
    setUserOption(PK.spdifTRUEHD, type: .other, forName: MPVOption.Audio.audioSpdif,
                  verboseIfDefault: true, transformer: spdifValue)

    setUserOption(PK.audioDevice, type: .string, forName: MPVOption.Audio.audioDevice,
                  verboseIfDefault: true)

    setUserOption(PK.replayGain, type: .other, forName: MPVOption.Audio.replaygain,
                  verboseIfDefault: true) { key in
      return String(describing: Preference.enum(for: key) as Preference.ReplayGainOption)
    }
    setUserOption(PK.replayGainPreamp, type: .float, forName: MPVOption.Audio.replaygainPreamp,
                  verboseIfDefault: true)
    setUserOption(PK.replayGainClip, type: .bool, forName: MPVOption.Audio.replaygainClip,
                  verboseIfDefault: true)
    setUserOption(PK.replayGainFallback, type: .float, forName: MPVOption.Audio.replaygainFallback,
                  verboseIfDefault: true)

    setUserOption(PK.gaplessAudio, type: .other, forName: MPVOption.Audio.gaplessAudio,
                  verboseIfDefault: true) { key in
      return String(describing: Preference.enum(for: key) as Preference.GaplessAudioOption)
    }

    // IINA builds FFmpeg with support for the SVT-AV1 encoder. This encoder is preferred over
    // libaom for its better performance. Must set the mpv screenshot-avif-encoder option as it
    // defaults to "libaom-av1".
    chkErr(setOptionString(MPVOption.Screenshot.screenshotAvifEncoder, "libsvtav1",
                           level: .verbose))

    // The mpv screenshot-avif-opts option default value uses keys recognized by the libaom encoder.
    // As IINA is using the SVT-AV1 encoder the default value is inappropriate. Since the encoder is
    // only being used for screenshots, enable still-picture coding optimizations for improved
    // coding efficiency and reduced memory usage.
    chkErr(setOptionString(MPVOption.Screenshot.screenshotAvifOpts, "svtav1-params=avif=1",
                           level: .verbose))

    // - Sub

    chkErr(setOptionString(MPVOption.Subtitles.subAuto, "no", level: .verbose))
    setUserOption(.showSecondSubtitleTrack, type: .asyncOther,
                  forName: MPVOption.Subtitles.secondarySid, level: .verbose) { key in
      return Preference.bool(for: key) ? "auto" : "no"
    }
    chkErr(setOptionalOptionString(MPVOption.Subtitles.subCodepage,
                                   Preference.string(for: .defaultEncoding), verboseIfDefault: true))
    player.info.subEncoding = Preference.string(for: .defaultEncoding)

    let subOverrideHandler: OptionObserverInfo.Transformer = { key in
      String(describing: Preference.enum(for: key) as Preference.SubOverrideLevel)
    }
    setUserOption(PK.subOverrideLevel, type: .other, forName: MPVOption.Subtitles.subAssOverride,
                  verboseIfDefault: true, transformer: subOverrideHandler)
    setUserOption(PK.secondarySubOverrideLevel, type: .other,
                  forName: MPVOption.Subtitles.secondarySubAssOverride, verboseIfDefault: true,
                  transformer: subOverrideHandler)

    setUserOption(PK.subTextFont, type: .string, forName: MPVOption.Subtitles.subFont,
                  verboseIfDefault: true)
    setUserOption(PK.subTextSize, type: .float, forName: MPVOption.Subtitles.subFontSize,
                  verboseIfDefault: true)

    setUserOption(PK.subTextColorString, type: .color, forName: MPVOption.Subtitles.subColor,
                  verboseIfDefault: true)

    setUserOption(PK.subBold, type: .bool, forName: MPVOption.Subtitles.subBold,
                  verboseIfDefault: true)
    setUserOption(PK.subItalic, type: .bool, forName: MPVOption.Subtitles.subItalic,
                  verboseIfDefault: true)

    setUserOption(PK.subBlur, type: .float, forName: MPVOption.Subtitles.subBlur,
                  verboseIfDefault: true)
    setUserOption(PK.subSpacing, type: .float, forName: MPVOption.Subtitles.subSpacing,
                  verboseIfDefault: true)

    setUserOption(PK.subBorderSize, type: .float, forName: MPVOption.Subtitles.subOutlineSize,
                  verboseIfDefault: true)
    setUserOption(PK.subBorderColorString, type: .color, forName: MPVOption.Subtitles.subOutlineColor,
                  verboseIfDefault: true)

    setUserOption(PK.subShadowSize, type: .float, forName: MPVOption.Subtitles.subShadowOffset,
                  verboseIfDefault: true)
    setUserOption(PK.subShadowColorString, type: .color, forName: MPVOption.Subtitles.subBackColor,
                  verboseIfDefault: true)

    setUserOption(PK.subBorderStyle, type: .other, forName: MPVOption.Subtitles.subBorderStyle,
                  verboseIfDefault: true) { key in
      String(describing: Preference.enum(for: key) as Preference.SubBorderStyle)
    }

    setUserOption(PK.subAlignX, type: .other, forName: MPVOption.Subtitles.subAlignX,
                  verboseIfDefault: true) { key in
      return String(describing: Preference.enum(for: key) as Preference.SubAlignX)
    }

    setUserOption(PK.subAlignY, type: .other, forName: MPVOption.Subtitles.subAlignY,
                  verboseIfDefault: true) { key in
      return String(describing: Preference.enum(for: key) as Preference.SubAlignY)
    }

    setUserOption(PK.subMarginX, type: .int, forName: MPVOption.Subtitles.subMarginX,
                  verboseIfDefault: true)
    setUserOption(PK.subMarginY, type: .int, forName: MPVOption.Subtitles.subMarginY,
                  verboseIfDefault: true)

    setUserOption(PK.subPos, type: .float, forName: MPVOption.Subtitles.subPos, verboseIfDefault: true)

    setUserOption(PK.subLang, type: .asyncOther, forName: MPVOption.TrackSelection.slang,
                  level: .verbose) { [weak self] key in
      self?.preferredTrackLanguage(for: key)
    }
    setUserOption(.autoSelectPreferredTrackLanguages, type: .asyncOther,
                  forName: MPVOption.TrackSelection.slang, level: .verbose) { [weak self] _ in
      self?.preferredTrackLanguage(for: .subLang)
    }

    setUserOption(PK.displayInLetterBox, type: .bool, forName: MPVOption.Subtitles.subUseMargins,
                  verboseIfDefault: true)
    setUserOption(PK.displayInLetterBox, type: .bool, forName: MPVOption.Subtitles.subAssForceMargins,
                  verboseIfDefault: true)

    setUserOption(PK.subScaleWithWindow, type: .bool, forName: MPVOption.Subtitles.subScaleByWindow,
                  verboseIfDefault: true)

    // - Network / cache settings

    setUserOption(PK.enableCache, type: .other, forName: MPVOption.Cache.cache,
                  verboseIfDefault: true) { key in
      // This preference controls network buffering. Let mpv recognize network inputs instead of
      // filling a second read-ahead cache for local files already cached by the operating system.
      return Preference.bool(for: key) ? "auto" : "no"
    }

    setUserOption(PK.cachePauseInitial, type: .bool, forName: MPVOption.Cache.cachePauseInitial,
                  verboseIfDefault: true)
    setUserOption(PK.cachePauseWait, type: .float, forName: MPVOption.Cache.cachePauseWait,
                  verboseIfDefault: true)
    setUserOption(PK.defaultCacheSize, type: .other, forName: MPVOption.Demuxer.demuxerMaxBytes,
                  verboseIfDefault: true) { key in
      return "\(Preference.integer(for: key))KiB"
    }
    setUserOption(PK.secPrefech, type: .int, forName: MPVOption.Cache.cacheSecs, verboseIfDefault: true)

    setUserOption(PK.userAgent, type: .other, forName: MPVOption.Network.userAgent,
                  verboseIfDefault: true) { key in
      let ua = Preference.string(for: key)!
      return ua.isEmpty ? nil : ua
    }

    setUserOption(PK.transportRTSPThrough, type: .other, forName: MPVOption.Network.rtspTransport,
                  verboseIfDefault: true) { key in
      return String(describing: Preference.enum(for: .transportRTSPThrough) as
                    Preference.RTSPTransportation)
    }

    setUserOption(PK.ytdlEnabled, type: .other, forName: MPVOption.ProgramBehavior.ytdl,
                  verboseIfDefault: true) { key in
      let v = Preference.bool(for: .ytdlEnabled)
      if JavascriptPlugin.hasYTDL {
        return "no"
      }
      return v ? "yes" : "no"
    }
    setUserOption(PK.ytdlRawOptions, type: .string, forName: MPVOption.ProgramBehavior.ytdlRawOptions,
                  verboseIfDefault: true)
    // Only the `null` output reads this, and setting it later would reopen the output. Without it
    // AirPlay sync is only looser, so a libmpv that rejects it must not stop playback.
    if setOptionString("ao-null-buffer", String(Self.airPlayNullAudioBuffer), level: .verbose) < 0 {
      log("mpv rejected ao-null-buffer; AirPlay holds will settle more slowly", level: .warning)
    }
    chkErr(setOptionString(MPVOption.ProgramBehavior.resetOnNextFile,
            "\(MPVOption.PlaybackControl.abLoopA),\(MPVOption.PlaybackControl.abLoopB)", level: .verbose))

    setUserOption(PK.audioDriverEnableAVFoundation, type: .other, forName: MPVOption.Audio.ao,
                  verboseIfDefault: true) { key in
      Preference.bool(for: key) ? "avfoundation" : "coreaudio"
    }

    // Set user defined conf dir.
    if Preference.bool(for: .enableAdvancedSettings),
       Preference.bool(for: .useUserDefinedConfDir),
       var userConfDir = Preference.string(for: .userDefinedConfDir) {
      userConfDir = NSString(string: userConfDir).standardizingPath
      setOptionString("config", "yes")
      let status = setOptionString(MPVOption.ProgramBehavior.configDir, userConfDir)
      if status < 0 {
        Utility.showAlert("extra_option.config_folder", arguments: [userConfDir], disableMenus: true)
      }
    }

    // Set user defined options.
    if Preference.bool(for: .enableAdvancedSettings) {
      if let userOptions = Preference.value(for: .userOptions) as? [[String]] {
        if !userOptions.isEmpty {
          log("Setting \(userOptions.count) user configured mpv option values")
          userOptions.forEach { op in
            let status = setOptionString(op[0], op[1])
            if status < 0 {
              Utility.showAlert("extra_option.error", arguments:
                                  [op[0], op[1], status], disableMenus: true)
            }
          }
          log("Set \(userOptions.count) user configured mpv option values")
        }
      } else {
        Utility.showAlert("extra_option.cannot_read", disableMenus: true)
      }
    }

    // Load external scripts

    // Load keybindings. This is still required for mpv to handle media keys or apple remote.
    let userConfigs = PrefKeyBindingViewController.userConfigs
    var inputConfPath =  PrefKeyBindingViewController.defaultConfigs["IINA Default"]
    if let confFromUd = Preference.string(for: .currentInputConfigName) {
      if let currentConfigFilePath = Utility.getFilePath(Configs: userConfigs, forConfig: confFromUd, showAlert: false) {
        inputConfPath = currentConfigFilePath
      }
    }
    chkErr(setOptionalOptionString(MPVOption.Input.inputConf, inputConfPath, level: .verbose))

    // Receive log messages at warn level.
    chkErr(mpv_request_log_messages(mpv, MPVLogLevel))

    // Request tick event.
    // chkErr(mpv_request_event(mpv, MPV_EVENT_TICK, 1))

    // Set a custom function that should be called when there are new events.
    mpv_set_wakeup_callback(self.mpv, { (ctx) in
      let mpvController = unsafeBitCast(ctx, to: MPVController.self)
      mpvController.readEvents()
      }, mutableRawPointerOf(obj: self))

    // Observe properties.
    observeProperties.forEach { (k, v) in
      mpv_observe_property(mpv, 0, k, v)
    }

    // Initialize an uninitialized mpv instance. If the mpv instance is already running, an error is returned.
    chkErr(mpv_initialize(mpv))
    setupCriticalLifecycleHooks()
    // Best-effort portable resume pass on the primary handle; independent of the mandatory
    // lifecycle hooks, whose delivery uses the isolated client above.
    addHook(.onPreLoaded, priority: 50, hook: MPVHookValue(withBlock: { [weak self] next in
      guard let self else { next(); return }
      self.preparePortableResume(next: next)
    }))
    localAudioBuffer = getDoubleIfAvailable(MPVOption.Audio.audioBuffer) ?? localAudioBuffer

    applyPreferredTrackOptions()

    // The option watch-later-options is not available until after the mpv instance is initialized.
    // Useful to log the value of this option as users often ask about what the Watch Later feature
    // remembers.
    if let watchLaterOptions = getString(MPVOption.WatchLater.watchLaterOptions) {
      let sorted = watchLaterOptions.components(separatedBy: ",").sorted().joined(separator: ",")
      log("Options mpv is configured to save in watch later files: \(sorted)")
    }

    // Must be called after mpv_initialize which sets the default value for hwdec-codecs.
    adjustCodecWhiteList()
    applyHardwareAccelerationWorkaround()

    // Set options that can be override by user's config. mpv will log user config when initialize,
    // so we put them here.
    chkErr(setOptionString(MPVOption.Video.vo, "libmpv", level: .verbose))
    chkErr(setOptionString(MPVOption.Window.keepaspect, "yes", level: .verbose))
    chkErr(setOptionString(MPVOption.Video.gpuHwdecInterop, "auto", level: .verbose))
  }

  /// Initialize the `mpv` renderer.
  ///
  /// This method creates and initializes the `mpv` renderer and sets the callback that `mpv` calls when a new video frame is available.
  ///
  /// - Note: Advanced control must be enabled for the screenshot command to work when the window flag is used. See issue
  ///         [#4822](https://github.com/iina/iina/issues/4822) for details.
  func mpvInitRendering() {
    guard let mpv else {
      fatalError("mpvInitRendering() should be called after mpv handle being initialized!")
    }
    let apiType = UnsafeMutableRawPointer(mutating: (MPV_RENDER_API_TYPE_OPENGL as NSString).utf8String)
    var openGLInitParams = mpv_opengl_init_params(get_proc_address: mpvGetOpenGLFunc,
                                                  get_proc_address_ctx: nil)
    withUnsafeMutablePointer(to: &openGLInitParams) { openGLInitParams in
      var advanced: CInt = 1
      withUnsafeMutablePointer(to: &advanced) { advanced in
        var params = [
          mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: apiType),
          mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, data: openGLInitParams),
          mpv_render_param(type: MPV_RENDER_PARAM_ADVANCED_CONTROL, data: advanced),
          mpv_render_param()
        ]
        chkErr(mpv_render_context_create(&mpvRenderContext, mpv, &params))
      }
      openGLContext = CGLGetCurrentContext()
      mpv_render_context_set_update_callback(mpvRenderContext!, mpvUpdateCallback, mutableRawPointerOf(obj: player.mainWindow.videoView.videoLayer))
    }
  }

  /// Lock the OpenGL context associated with the mpv renderer and set it to be the current context for this thread.
  ///
  /// This method is needed to meet this requirement from `mpv/render.h`:
  ///
  /// If the OpenGL backend is used, for all functions the OpenGL context must be "current" in the calling thread, and it must be the
  /// same OpenGL context as the `mpv_render_context` was created with. Otherwise, undefined behavior will occur.
  ///
  /// - Reference: [mpv render.h](https://github.com/mpv-player/mpv/blob/master/libmpv/render.h)
  /// - Reference: [Concurrency and OpenGL](https://developer.apple.com/library/archive/documentation/GraphicsImaging/Conceptual/OpenGL-MacProgGuide/opengl_threading/opengl_threading.html)
  /// - Reference: [OpenGL Context](https://www.khronos.org/opengl/wiki/OpenGL_Context)
  /// - Attention: Do not forget to unlock the OpenGL context by calling `unlockOpenGLContext`
  func lockAndSetOpenGLContext() {
    CGLLockContext(openGLContext)
    CGLSetCurrentContext(openGLContext)
  }

  /// Unlock the OpenGL context associated with the mpv renderer.
  func unlockOpenGLContext() {
    CGLUnlockContext(openGLContext)
  }

  func mpvUninitRendering() {
    stopAirPlaySnapshotRequests()
    if let mpvRenderContext {
      mpv_render_context_set_update_callback(mpvRenderContext, nil, nil)
      mpv_render_context_free(mpvRenderContext)
      self.mpvRenderContext = nil
    }
    // A separate strong client owns the critical hooks. Destroy it after any queued event read
    // has finished, then release the primary handle. Destroying a handle with a pending hook also
    // continues that hook, so a late main-queue drain callback cannot strand MPV during shutdown.
    lifecycleHookQueue.sync {
      lifecycleHookGeneration &+= 1
      lifecycleHookShutdown = true
      activeLifecycleHook = nil
      lifecycleHookRecoveryPending = false
      lifecycleHookRetryAttempt = 0
      lifecycleHookRetryScheduled = false
      $airPlayPreStartBarrierGeneration.withLock { $0 = nil }
      if let lifecycleHookClient {
        mpv_set_wakeup_callback(lifecycleHookClient, nil, nil)
        mpv_destroy(lifecycleHookClient)
        self.lifecycleHookClient = nil
      }
      removeLifecycleHookValues()
    }
    if let mpv {
      mpv_destroy(mpv)
      self.mpv = nil
    }
  }

  func mpvReportSwap() {
    guard let mpvRenderContext else { return }
    mpv_render_context_report_swap(mpvRenderContext)
  }

  func shouldRenderUpdateFrame() -> Bool {
    guard let mpvRenderContext else { return false }
    let flags: UInt64 = mpv_render_context_update(mpvRenderContext)
    return flags & UInt64(MPV_RENDER_UPDATE_FRAME.rawValue) > 0
  }

  /// Remove observers for IINA preferences and mpv properties.
  /// - Important: Observers **must** be removed before sending a `quit` command to mpv. Accessing a mpv core after it
  ///     has shutdown is not permitted by mpv and can trigger a crash. During shutdown mpv will emit property change events,
  ///     thus it is critical that observers be removed, otherwise they may access the core and trigger a crash.
  func removeObservers() {
    // Remove observers for IINA preferences. Must not attempt to change a mpv setting in response
    // to an IINA preference change while mpv is shutting down.
    removeOptionObservers()
    // Remove observers for mpv properties. Because 0 was passed for reply_userdata when registering
    // mpv property observers all observers can be removed in one call.
    mpv_unobserve_property(mpv, 0)
  }

  /// Remove observers for IINA preferences.
  private func removeOptionObservers() {
    ObjcUtils.silenced {
      self.optionObservers.forEach { (k, _) in
        UserDefaults.standard.removeObserver(self, forKeyPath: k)
      }
    }
  }

  /// Shutdown this mpv controller.
  func mpvQuit() {
    // Stop new snapshots now, then remove observers and quit after any active snapshot call. Keep
    // this barrier off the AppKit thread: libmpv client calls serialize through the core lock.
    disableAirPlaySnapshotRequests()
    // Remove observers for IINA preference. Must not attempt to change a mpv setting
    // in response to an IINA preference change while mpv is shutting down.
    removeOptionObservers()
    airPlaySnapshotQueue.async { [self] in
      self.airPlaySnapshotCallLock.lock()
      defer { self.airPlaySnapshotCallLock.unlock() }
      guard !self.hasReceivedShutdownEvent, self.mpv != nil else {
        return
      }
      // Remove all mpv property observers before quit. Because 0 was passed for reply_userdata
      // when registering mpv property observers, they can all be removed in one call.
      mpv_unobserve_property(self.mpv, 0)
      // The quit command is special and mpv executes it asynchronously. Do not hold the gate while
      // polling events; the sole reader does not take the gate in its poll or hook path.
      self.command(.quit, level: .verbose)
    }
  }

  // MARK: - Command & property

  private func makeCArgs(_ command: MPVCommand, _ args: [String?]) -> [String?] {
    if args.count > 0 && args.last == nil {
      Logger.fatal("Command do not need a nil suffix")
    }
    var strArgs = args
    strArgs.insert(command.rawValue, at: 0)
    strArgs.append(nil)
    return strArgs
  }

  // Send arbitrary mpv command.
  func command(_ command: MPVCommand, args: [String?] = [], checkError: Bool = true,
               level: Logger.Level = .debug, returnValueCallback: ((Int32) -> Void)? = nil) {
    guard mpv != nil else { return }
    log("Run command: \(command.rawValue) \(args.compactMap{$0}.joined(separator: " "))", level: level)
    let directAudioOutput: String?
    if command.rawValue == "set", args.count >= 2, args[0] == MPVOption.Audio.ao {
      directAudioOutput = args[1]
    } else {
      directAudioOutput = nil
    }
    let audioOutputWrite = directAudioOutput.map { _ in
      beginSynchronousAudioOutputWrite()
    }
    var cargs = makeCArgs(command, args).map { $0.flatMap { UnsafePointer<CChar>(strdup($0)) } }
    defer {
      for ptr in cargs {
        if (ptr != nil) {
          free(UnsafeMutablePointer(mutating: ptr!))
        }
      }
    }
    let changesPlaylist = MPVPlaylistMutationPolicy.invalidatesSnapshot(for: command.rawValue)
    if changesPlaylist { player.playlistStructureWillChange() }
    let loadTransitionToken = MPVPlaylistMutationPolicy.beginsFileLoadTransition(
      for: command.rawValue, arguments: args) ? reservePlaylistLoadTransition() : nil
    let returnValue = mpv_command(self.mpv, &cargs)
    if changesPlaylist { player.playlistStructureDidChange() }
    if returnValue < 0, let loadTransitionToken {
      cancelPendingPlaylistLoadTransition(loadTransitionToken)
    }
    if let directAudioOutput, let audioOutputWrite {
      finishSynchronousAudioOutputWrite(directAudioOutput, result: returnValue,
                                        writeToken: audioOutputWrite,
                                        intentSequence: audioOutputWrite.intentSequences.first)
    }
    if checkError {
      chkErr(returnValue)
    } else if let cb = returnValueCallback {
      cb(returnValue)
    }
  }

  /// Runs a shutdown-sensitive state save under the client-call gate if shutdown is not observed.
  /// The event reader waits for this transaction before it proceeds to shutdown cleanup.
  @discardableResult
  func performIfNotShutdown(_ body: () -> Void) -> Bool {
    airPlaySnapshotCallLock.lock()
    defer { airPlaySnapshotCallLock.unlock() }
    guard !hasReceivedShutdownEvent, mpv != nil else { return false }
    body()
    return true
  }

  /// Submits a lifecycle command only if shutdown has not already been observed. The event reader
  /// does not hold the client-call gate while polling, so synchronous stop can service unload hooks.
  @discardableResult
  func commandIfNotShutdown(_ command: MPVCommand, args: [String?] = [],
                            level: Logger.Level = .debug) -> Bool {
    airPlaySnapshotCallLock.lock()
    defer { airPlaySnapshotCallLock.unlock() }
    guard !hasReceivedShutdownEvent, mpv != nil else { return false }
    self.command(command, args: args, level: level)
    return true
  }

  private func reservePlaylistLoadTransition() -> UInt64 {
    let token = player.playlistLoadDidStart()
    $pendingPlaylistLoadTransitions.withLock { $0.append(token) }
    return token
  }

  private func consumeOrStartPlaylistLoadTransition() -> UInt64 {
    if let token = $pendingPlaylistLoadTransitions.withLock({ pending -> UInt64? in
      guard !pending.isEmpty else { return nil }
      return pending.removeFirst()
    }) {
      return token
    }
    return player.playlistLoadDidStart()
  }

  private func cancelPendingPlaylistLoadTransition(_ token: UInt64) {
    let removed = $pendingPlaylistLoadTransitions.withLock { pending -> Bool in
      guard let index = pending.firstIndex(of: token) else { return false }
      pending.remove(at: index)
      return true
    }
    if removed { player.playlistLoadDidFinish(token) }
  }

  func command(rawString: String, level: Logger.Level = .debug) -> Int32 {
    log("Run command: \(rawString)", level: level)
    // Key-binding actions enter through mpv_command_string instead of command(_:args:). Track
    // direct AO changes in single or semicolon-separated raw actions, including `async` prefixes.
    let parsedAudioOutputCommands = Self.rawCommandAudioOutputs(rawString)
    let audioOutputWrite: MPVAirPlayAudioOutputWriteToken?
    if parsedAudioOutputCommands.isEmpty {
      audioOutputWrite = nil
    } else {
      audioOutputWrite = beginSynchronousAudioOutputWrite(intentCount: parsedAudioOutputCommands.count)
    }
    let audioOutputCommands: [RawAudioOutputCommand]
    if let audioOutputWrite {
      audioOutputCommands = zip(parsedAudioOutputCommands, audioOutputWrite.intentSequences).map {
        pair in
        var command = pair.0
        command.intentSequence = pair.1
        return command
      }
    } else {
      audioOutputCommands = []
    }
    let lastSynchronousAudioOutputCommand = audioOutputCommands.last { !$0.isAsynchronous }
    let changesPlaylist = MPVPlaylistMutationPolicy.invalidatesSnapshot(in: rawString)
    if changesPlaylist { player.playlistStructureWillChange() }
    let hasAsyncAudioOutputCommand = audioOutputCommands.contains(where: \.isAsynchronous)
    let commandSegments = Self.rawCommandSegments(rawString)
    let hasMultipleCommands = commandSegments.filter {
      !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }.count > 1
    let usesWholeListAudioOutputPath = hasMultipleCommands && !audioOutputCommands.isEmpty
    let nonemptyCommandSegments = commandSegments.filter {
      !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    let audioOutputBeforeWholeList = usesWholeListAudioOutputPath
      ? getString(MPVOption.Audio.ao) : nil
    let result: Int32
    let acceptedAsyncAudioOutputCommands: [RawAudioOutputCommand]
    let completionTrackedSequences: Set<UInt64>
    var synchronouslyResolvedAudioOutput: (intentSequence: UInt64, output: String?)?
    if usesWholeListAudioOutputPath {
      // mpv validates a complete semicolon list before running it. Keep its list execution
      // semantics, including for sync-only AO lists. `cmd_list` does not propagate child command
      // failures to this API result, so unchanged readback is accepted only for a literal target or
      // a selector chain whose result can be simulated without relying on child status.
      result = mpv_command_string(mpv, rawString)
      acceptedAsyncAudioOutputCommands = []
      completionTrackedSequences = []
      if result >= 0, let finalAudioOutputCommand = audioOutputCommands.last {
        let output = getString(MPVOption.Audio.ao)
        if let output {
          if Self.rawAudioOutputReadbackConfirmsCommands(
            audioOutputCommands,
            commandSegments: nonemptyCommandSegments,
            previousOutput: audioOutputBeforeWholeList, sampledOutput: output) {
            synchronouslyResolvedAudioOutput = (finalAudioOutputCommand.intentSequence, output)
          }
        } else {
          synchronouslyResolvedAudioOutput = (finalAudioOutputCommand.intentSequence, nil)
        }
      }
    } else if hasAsyncAudioOutputCommand {
      let execution = executeRawCommandSegments(
        commandSegments, audioOutputCommands: audioOutputCommands)
      result = execution.result
      acceptedAsyncAudioOutputCommands = execution.acceptedAsyncAudioOutputCommands
      completionTrackedSequences = execution.completionTrackedSequences
      synchronouslyResolvedAudioOutput = execution.synchronouslyCompletedAudioOutputCommands.last
    } else {
      result = mpv_command_string(mpv, rawString)
      acceptedAsyncAudioOutputCommands = result >= 0
        ? audioOutputCommands.filter(\.isAsynchronous) : []
      completionTrackedSequences = []
    }
    if usesWholeListAudioOutputPath, result >= 0,
       let synchronouslyResolvedAudioOutput,
       synchronouslyResolvedAudioOutput.output == nil {
      invalidateDirectAudioOutputIntent(
        intentSequence: synchronouslyResolvedAudioOutput.intentSequence)
    }
    if let newestAcceptedAsyncIntent = acceptedAsyncAudioOutputCommands
      .map(\.intentSequence).max() {
      // Fence a waiting synchronous restore before releasing the setter lock. Detailed targets
      // and completion-tracked selectors are registered below while this write lock is held.
      $airPlaySnapshot.withLock { snapshot in
        if newestAcceptedAsyncIntent > snapshot.directAudioOutputIntentSequence,
           !completionTrackedSequences.contains(newestAcceptedAsyncIntent) {
          snapshot.audioOutputIntentGeneration &+= 1
        }
      }
    }
    if audioOutputWrite != nil {
      for command in acceptedAsyncAudioOutputCommands {
        if completionTrackedSequences.contains(command.intentSequence) {
          continue
        } else if synchronouslyResolvedAudioOutput?.intentSequence == command.intentSequence {
          if synchronouslyResolvedAudioOutput?.output == nil {
            invalidateDirectAudioOutputIntent(intentSequence: command.intentSequence)
          }
          continue
        } else if let output = command.output {
          recordAcceptedRawAsyncAudioOutputIntent(output, intentSequence: command.intentSequence)
        } else if !completionTrackedSequences.contains(command.intentSequence) {
          // Keep compatibility for a syntactically valid but unsupported expanded raw target.
          // The completion-tracked path handles standard async selectors and expanded AO writes.
          invalidateDirectAudioOutputIntent(intentSequence: command.intentSequence)
        }
      }
    }
    if let audioOutputWrite {
      // Never publish raw command text as current AO state. Async selectors and expanded values
      // use the output observed after command completion.
      let output: String?
      let intentSequence: UInt64?
      let recordsDirectAudioOutputIntent: Bool
      if let synchronouslyResolvedAudioOutput {
        output = synchronouslyResolvedAudioOutput.output
        intentSequence = synchronouslyResolvedAudioOutput.intentSequence
        recordsDirectAudioOutputIntent = true
      } else if result >= 0, !usesWholeListAudioOutputPath,
                let command = lastSynchronousAudioOutputCommand {
        output = command.output ?? getString(MPVOption.Audio.ao)
        intentSequence = command.intentSequence
        recordsDirectAudioOutputIntent = true
      } else {
        output = nil
        intentSequence = nil
        recordsDirectAudioOutputIntent = false
      }
      finishSynchronousAudioOutputWrite(output, result: result,
                                        writeToken: audioOutputWrite,
                                        intentSequence: intentSequence,
                                        recordsDirectAudioOutputIntent:
                                          recordsDirectAudioOutputIntent)
    }
    if changesPlaylist { player.playlistStructureDidChange() }
    return result
  }

  /// Splits key-binding commands at unquoted semicolons. mpv treats an unquoted `;` as a command
  /// separator even when preceded by a backslash, and quoted arguments may contain semicolons.
  static func rawCommandSegments(_ rawString: String) -> [String] {
    let characters = Array(rawString)
    var segments: [String] = []
    var segment = ""
    var quote: Character?
    var customQuoteDelimiter: Character?
    var index = 0

    while index < characters.count {
      let character = characters[index]
      if let delimiter = customQuoteDelimiter {
        if character == delimiter, index + 1 < characters.count, characters[index + 1] == "`" {
          segment.append(character)
          segment.append("`")
          customQuoteDelimiter = nil
          index += 2
        } else {
          segment.append(character)
          index += 1
        }
        continue
      }

      if let currentQuote = quote {
        segment.append(character)
        if currentQuote == "\"", character == "\\", index + 1 < characters.count {
          segment.append(characters[index + 1])
          index += 2
        } else {
          if character == currentQuote { quote = nil }
          index += 1
        }
        continue
      }

      if character == "\\", index + 1 < characters.count,
         characters[index + 1] != ";" {
        segment.append(character)
        segment.append(characters[index + 1])
        index += 2
      } else if character == "\"" || character == "'" {
        quote = character
        segment.append(character)
        index += 1
      } else if character == "`", index + 1 < characters.count {
        segment.append(character)
        segment.append(characters[index + 1])
        customQuoteDelimiter = characters[index + 1]
        index += 2
      } else if character == ";" {
        segments.append(segment)
        segment = ""
        index += 1
      } else {
        segment.append(character)
        index += 1
      }
    }
    segments.append(segment)
    return segments
  }

  /// Preserves quoted whitespace while splitting one already-delimited mpv command into tokens.
  static func rawCommandTokens(_ command: String) -> [String] {
    let characters = Array(command)
    var tokens: [String] = []
    var token = ""
    var quote: Character?
    var customQuoteDelimiter: Character?
    var index = 0

    func finishToken() {
      if !token.isEmpty {
        tokens.append(token)
        token = ""
      }
    }

    while index < characters.count {
      let character = characters[index]
      if let delimiter = customQuoteDelimiter {
        token.append(character)
        if character == delimiter, index + 1 < characters.count, characters[index + 1] == "`" {
          token.append("`")
          customQuoteDelimiter = nil
          index += 2
        } else {
          index += 1
        }
        continue
      }

      if let currentQuote = quote {
        token.append(character)
        if currentQuote == "\"", character == "\\", index + 1 < characters.count {
          token.append(characters[index + 1])
          index += 2
        } else {
          if character == currentQuote { quote = nil }
          index += 1
        }
        continue
      }

      if character == "\\", index + 1 < characters.count {
        token.append(character)
        token.append(characters[index + 1])
        index += 2
      } else if character == "\"" || character == "'" {
        quote = character
        token.append(character)
        index += 1
      } else if character == "`", index + 1 < characters.count {
        customQuoteDelimiter = characters[index + 1]
        token.append(character)
        token.append(characters[index + 1])
        index += 2
      } else if character.isWhitespace {
        finishToken()
        index += 1
      } else {
        token.append(character)
        index += 1
      }
    }
    finishToken()
    return tokens
  }

  /// Decodes only literal tokens we can restore exactly. Expansion and escape syntax is deferred
  /// to mpv and therefore cannot safely be recorded as the requested AO string.
  static func literalRawCommandToken(_ token: String) -> String? {
    guard !token.contains("\\"), !token.contains("$") else { return nil }
    if token.count >= 2, let first = token.first, (first == "\"" || first == "'"), token.last == first {
      let value = String(token.dropFirst().dropLast())
      guard !value.contains(first) else { return nil }
      return value
    }
    if token.first == "`" {
      let characters = Array(token)
      guard characters.count >= 4 else { return nil }
      let delimiter = characters[1]
      guard characters[characters.count - 2] == delimiter,
            characters[characters.count - 1] == "`" else { return nil }
      let value = String(characters[2..<(characters.count - 2)])
      guard !value.contains(String([delimiter, "`"])) else { return nil }
      return value
    }
    guard !token.contains("\""), !token.contains("'"), !token.contains("`") else { return nil }
    return token
  }

  /// Decodes one input.conf token for the libmpv array API. The selector path is used only for
  /// accepted async AO writes, so preserve mpv's quoting and property-expansion behavior.
  static func rawCommandArgumentToken(_ token: String) -> String? {
    if token.count >= 2, token.first == "'", token.last == "'" {
      let value = String(token.dropFirst().dropLast())
      return value.contains("'") ? nil : value
    }
    if token.count >= 2, token.first == "\"", token.last == "\"" {
      return try? JSONDecoder().decode(String.self, from: Data(token.utf8))
    }
    if token.first == "`" {
      let characters = Array(token)
      guard characters.count >= 4 else { return nil }
      let delimiter = characters[1]
      guard characters[characters.count - 2] == delimiter,
            characters[characters.count - 1] == "`" else { return nil }
      let value = String(characters[2..<(characters.count - 2)])
      guard !value.contains(String([delimiter, "`"])) else { return nil }
      return value
    }
    guard !token.contains("\"") && !token.contains("'") && !token.contains("`") else {
      return nil
    }
    let characters = Array(token)
    var value = ""
    var index = 0
    while index < characters.count {
      if characters[index] == "\\" {
        guard index + 1 < characters.count else { return nil }
        value.append(characters[index + 1])
        index += 2
      } else {
        value.append(characters[index])
        index += 1
      }
    }
    return value
  }

  /// Converts an explicit async AO command to libmpv's reply-bearing async API. That gives Reel a
  /// completion point even when the selector leaves `ao` unchanged and emits no property event.
  private static func asyncRawAudioOutputCommandArguments(_ segment: String) -> [String]? {
    let encodedTokens = rawCommandTokens(segment)
    var commandIndex = 0
    var asyncPrefixIndex: Int?
    var prefixes: [String] = []
    while commandIndex < encodedTokens.count,
          let prefix = literalRawCommandToken(encodedTokens[commandIndex]),
          MPVPlaylistMutationPolicy.commandPrefixes.contains(prefix) {
      prefixes.append(prefix)
      if prefix == "async" { asyncPrefixIndex = commandIndex }
      commandIndex += 1
    }
    guard asyncPrefixIndex != nil, commandIndex < encodedTokens.count,
          let command = literalRawCommandToken(encodedTokens[commandIndex]),
          command == "set" || command == "cycle" || command == "cycle-values" else {
      return nil
    }
    var propertyIndex = commandIndex + 1
    if command == "cycle-values", propertyIndex < encodedTokens.count,
       literalRawCommandToken(encodedTokens[propertyIndex]) == "!reverse" {
      propertyIndex += 1
    }
    guard propertyIndex < encodedTokens.count,
          literalRawCommandToken(encodedTokens[propertyIndex]) == MPVOption.Audio.ao else {
      return nil
    }
    let decoded = encodedTokens.compactMap(rawCommandArgumentToken)
    guard decoded.count == encodedTokens.count else { return nil }
    var arguments = decoded.enumerated().compactMap { index, value in
      index == asyncPrefixIndex ? nil : value
    }
    let osdPrefixes: Set<String> = ["osd-auto", "no-osd", "osd-bar", "osd-msg", "osd-msg-bar"]
    if prefixes.allSatisfy({ !osdPrefixes.contains($0) }) {
      arguments.insert("osd-auto", at: 0)
    }
    if prefixes.contains("raw") {
      if !arguments.contains("raw") { arguments.insert("raw", at: 0) }
    } else if !prefixes.contains("expand-properties") {
      arguments.insert("expand-properties", at: 0)
    }
    return arguments
  }

  private func executeRawCommandSegments(
    _ segments: [String], audioOutputCommands: [RawAudioOutputCommand]
  ) -> (result: Int32, acceptedAsyncAudioOutputCommands: [RawAudioOutputCommand],
        completionTrackedSequences: Set<UInt64>,
        synchronouslyCompletedAudioOutputCommands: [(intentSequence: UInt64, output: String?)]) {
    var audioOutputCommandIndex = 0
    var acceptedAsyncAudioOutputCommands: [RawAudioOutputCommand] = []
    var completionTrackedSequences = Set<UInt64>()
    var synchronouslyCompletedAudioOutputCommands: [(intentSequence: UInt64, output: String?)] = []
    for segment in segments {
      guard !segment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
      let parsedAudioOutputCommand = Self.rawCommandAudioOutputs(segment).first
      let result: Int32
      if parsedAudioOutputCommand != nil,
         audioOutputCommandIndex < audioOutputCommands.count {
        let audioOutputCommand = audioOutputCommands[audioOutputCommandIndex]
        audioOutputCommandIndex += 1
        if audioOutputCommand.isAsynchronous,
           let arguments = Self.asyncRawAudioOutputCommandArguments(segment),
           let replyUserdata = registerRawAudioOutputCommand(
             intentSequence: audioOutputCommand.intentSequence,
             requestedOutput: audioOutputCommand.output, needsReply: true) {
          let submitResult = asyncRawCommand(arguments, replyUserdata: replyUserdata)
          if submitResult < 0 {
            rejectRawAudioOutputCommand(replyUserdata)
          } else {
            completionTrackedSequences.insert(audioOutputCommand.intentSequence)
            acceptedAsyncAudioOutputCommands.append(audioOutputCommand)
          }
          result = submitResult
        } else {
          result = mpv_command_string(mpv, segment)
          if audioOutputCommand.isAsynchronous, result >= 0 {
            acceptedAsyncAudioOutputCommands.append(audioOutputCommand)
            // The compatibility path retains mpv's input-string parser. Its AO property commands
            // execute inline even with `async`, so sample only after the command string returns.
            synchronouslyCompletedAudioOutputCommands.append((
              audioOutputCommand.intentSequence, getString(MPVOption.Audio.ao)))
          }
        }
      } else {
        result = mpv_command_string(mpv, segment)
      }
      if result < 0 {
        return (result, acceptedAsyncAudioOutputCommands, completionTrackedSequences,
                synchronouslyCompletedAudioOutputCommands)
      }
    }
    return (0, acceptedAsyncAudioOutputCommands, completionTrackedSequences,
            synchronouslyCompletedAudioOutputCommands)
  }

  private static func rawCommandAudioOutputs(_ rawString: String) -> [RawAudioOutputCommand] {
    var commands: [RawAudioOutputCommand] = []
    for segment in rawCommandSegments(rawString) {
      let tokens = rawCommandTokens(segment)
      var commandIndex = 0
      var isAsynchronous = false
      var cycleValuesReversed = false
      while commandIndex < tokens.count,
            let prefix = literalRawCommandToken(tokens[commandIndex]),
            MPVPlaylistMutationPolicy.commandPrefixes.contains(prefix) {
        if prefix == "async" { isAsynchronous = true }
        commandIndex += 1
      }
      guard commandIndex < tokens.count,
            let command = literalRawCommandToken(tokens[commandIndex]) else { continue }
      var propertyIndex = commandIndex + 1
      if command == "cycle-values",
         propertyIndex < tokens.count,
         literalRawCommandToken(tokens[propertyIndex]) == "!reverse" {
        cycleValuesReversed = true
        propertyIndex += 1
      }
      guard propertyIndex < tokens.count,
            literalRawCommandToken(tokens[propertyIndex]) == MPVOption.Audio.ao else { continue }
      let output: String?
      let kind: RawAudioOutputCommandKind
      switch command {
      case "set":
        guard propertyIndex + 1 < tokens.count else { continue }
        output = literalRawCommandToken(tokens[propertyIndex + 1])
        kind = .set
      case "cycle":
        output = nil
        let arguments = tokens.dropFirst(propertyIndex + 1)
        var unchangedReadbackCanConfirmIntent = false
        if arguments.isEmpty {
          unchangedReadbackCanConfirmIntent = true
        } else if arguments.count == 1, let direction = arguments.first,
                  ["up", "down"].contains(literalRawCommandToken(direction) ?? "") {
          unchangedReadbackCanConfirmIntent = true
        }
        kind = .cycle(canConfirmUnchanged: unchangedReadbackCanConfirmIntent)
      case "cycle-values":
        guard propertyIndex + 1 < tokens.count else { continue }
        output = nil
        let valueTokens = tokens.dropFirst(propertyIndex + 1)
        let literalValues = valueTokens.map(literalRawCommandToken)
        let values = literalValues.allSatisfy({ $0 != nil })
          ? literalValues.compactMap { $0 } : nil
        kind = .cycleValues(values: values, reversed: cycleValuesReversed)
      default:
        continue
      }
      commands.append(RawAudioOutputCommand(
        output: output, isAsynchronous: isAsynchronous, kind: kind))
    }
    return commands
  }

  private static func rawAudioOutputReadbackConfirmsCommands(
    _ commands: [RawAudioOutputCommand], commandSegments: [String],
    previousOutput: String?, sampledOutput: String
  ) -> Bool {
    guard let lastCommand = commands.last else { return false }
    if lastCommand.output == sampledOutput { return true }
    guard let previousOutput else { return false }
    if previousOutput != sampledOutput { return true }
    var matchedAudioOutputCommands = 0
    for segment in commandSegments {
      let parsedCommands = rawCommandAudioOutputs(segment)
      if parsedCommands.count == 1 {
        matchedAudioOutputCommands += 1
      } else if !parsedCommands.isEmpty || !rawCommandIsDisplayOnly(segment) {
        return false
      }
    }
    guard matchedAudioOutputCommands == commands.count else { return false }
    if commands.count == 1,
       case .cycle(canConfirmUnchanged: true) = commands[0].kind {
      return true
    }

    var simulatedOutput = previousOutput
    for command in commands {
      switch command.kind {
      case .set:
        guard let output = command.output else { return false }
        simulatedOutput = output
      case .cycle:
        // A multi-command list cannot predict the currently available AO choice list.
        return false
      case let .cycleValues(values, reversed):
        guard let values, !values.isEmpty, Set(values).count == values.count,
              let currentIndex = values.firstIndex(of: simulatedOutput) else { return false }
        let step = reversed ? values.count - 1 : 1
        simulatedOutput = values[(currentIndex + step) % values.count]
      }
    }
    return simulatedOutput == sampledOutput
  }

  /// Display-only commands may accompany a literal AO selector without obscuring its readback.
  private static func rawCommandIsDisplayOnly(_ segment: String) -> Bool {
    let tokens = rawCommandTokens(segment)
    var commandIndex = 0
    while commandIndex < tokens.count,
          let prefix = literalRawCommandToken(tokens[commandIndex]),
          MPVPlaylistMutationPolicy.commandPrefixes.contains(prefix) {
      commandIndex += 1
    }
    guard commandIndex < tokens.count,
          let command = literalRawCommandToken(tokens[commandIndex]) else { return false }
    return command == "show-text" || command == "print-text"
  }

  private func recordDirectAudioOutputIntent(_ output: String, intentSequence: UInt64,
                                            in snapshot: inout MPVAirPlaySnapshot) {
    guard intentSequence > snapshot.directAudioOutputIntentSequence else { return }
    snapshot.directAudioOutput = output
    snapshot.directAudioOutputIntentSequence = intentSequence
    snapshot.directAudioOutputGeneration &+= 1
    snapshot.audioOutputIntentGeneration &+= 1
    snapshot.pendingRawAudioOutputIntents.removeAll { $0.intentSequence <= intentSequence }
    snapshot.pendingRawAudioOutputCommands.removeAll { $0.intentSequence <= intentSequence }
    snapshot.rawAudioOutputResolutionInFlight = false
  }

  private func invalidateDirectAudioOutputIntent(intentSequence: UInt64) {
    _ = registerRawAudioOutputCommand(intentSequence: intentSequence, requestedOutput: nil,
                                       needsReply: false)
  }

  private func registerRawAudioOutputCommand(intentSequence: UInt64,
                                              requestedOutput: String?,
                                              needsReply: Bool) -> UInt64? {
    $airPlaySnapshot.withLock { snapshot in
      guard intentSequence > snapshot.directAudioOutputIntentSequence else { return nil }
      snapshot.nextRawAudioOutputCommandReplyId &+= 1
      let replyUserdata = needsReply
        ? UserData.rawAudioOutputCommandBase &+ snapshot.nextRawAudioOutputCommandReplyId
        : nil
      let fallback = snapshot.pendingRawAudioOutputCommands.first?.fallbackAudioOutput
        ?? [snapshot.directAudioOutput, snapshot.audioOutput]
          .compactMap({ $0 }).first(where: { $0 != "null" })
      snapshot.directAudioOutput = nil
      snapshot.directAudioOutputIntentSequence = intentSequence
      snapshot.directAudioOutputGeneration &+= 1
      snapshot.audioOutputIntentGeneration &+= 1
      snapshot.pendingRawAudioOutputIntents.removeAll { $0.intentSequence <= intentSequence }
      snapshot.pendingRawAudioOutputCommands.append(MPVAirPlayPendingRawAudioOutputCommand(
        intentSequence: intentSequence,
        replyUserdata: replyUserdata,
        requestedOutput: requestedOutput,
        fallbackAudioOutput: fallback,
        commandResult: needsReply ? nil : 0))
      snapshot.rawAudioOutputResolutionInFlight = false
      return replyUserdata
    }
  }

  private func rejectRawAudioOutputCommand(_ replyUserdata: UInt64) {
    $airPlaySnapshot.withLock { snapshot in
      guard let index = snapshot.pendingRawAudioOutputCommands.firstIndex(
        where: { $0.replyUserdata == replyUserdata }) else { return }
      let selector = snapshot.pendingRawAudioOutputCommands.remove(at: index)
      if snapshot.pendingRawAudioOutputCommands.isEmpty,
         snapshot.directAudioOutputIntentSequence == selector.intentSequence,
         !snapshot.pendingRawAudioOutputIntents.contains(where: {
           $0.intentSequence > selector.intentSequence
         }) {
        snapshot.directAudioOutput = selector.fallbackAudioOutput
        snapshot.directAudioOutputGeneration &+= 1
        snapshot.audioOutputIntentGeneration &+= 1
      }
      snapshot.rawAudioOutputResolutionInFlight = false
    }
    DispatchQueue.main.async { [weak self] in
      self?.player.airPlayAudio.playbackSnapshotChanged()
    }
  }

  /// Records command completion; a fresh AO readback after every queued selector has completed
  /// resolves no-op selectors and coalesced property changes without guessing from event order.
  @discardableResult
  private func rawAsyncAudioOutputCommandCompleted(_ replyUserdata: UInt64,
                                                       result: Int32) -> Bool {
    let matched = $airPlaySnapshot.withLock { snapshot -> Bool in
      guard let index = snapshot.pendingRawAudioOutputCommands.firstIndex(
        where: { $0.replyUserdata == replyUserdata }) else { return false }
      snapshot.pendingRawAudioOutputCommands[index].commandResult = result
      return true
    }
    if matched { scheduleRawAudioOutputCommandReconciliation() }
    return matched
  }

  private func scheduleRawAudioOutputCommandReconciliation() {
    airPlaySnapshotQueue.async { [weak self] in
      guard let self else { return }
      self.airPlaySnapshotCallLock.lock()
      let sampleState = self.$airPlaySnapshot.withLock { snapshot -> (
        selectorReplyIds: [UInt64?], latestIntentSequence: UInt64, fallbackAudioOutput: String?,
        hasSuccessfulCommand: Bool, audioOutputGeneration: UInt64, intentGeneration: UInt64
      )? in
        guard !self.hasReceivedShutdownEvent, self.mpv != nil,
              !snapshot.rawAudioOutputResolutionInFlight,
              !snapshot.pendingRawAudioOutputCommands.isEmpty,
              snapshot.pendingRawAudioOutputCommands.allSatisfy({ $0.commandResult != nil }),
              snapshot.audioOutputChangesInFlight == 0 else { return nil }
        let latestIntentSequence = snapshot.pendingRawAudioOutputCommands
          .map(\.intentSequence).max() ?? 0
        guard !snapshot.pendingRawAudioOutputIntents.contains(where: {
          $0.intentSequence > latestIntentSequence
        }) else { return nil }
        snapshot.rawAudioOutputResolutionInFlight = true
        return (
          snapshot.pendingRawAudioOutputCommands.map(\.replyUserdata),
          latestIntentSequence,
          snapshot.pendingRawAudioOutputCommands.first?.fallbackAudioOutput,
          snapshot.pendingRawAudioOutputCommands.contains(where: { ($0.commandResult ?? -1) >= 0 }),
          snapshot.audioOutputGeneration,
          snapshot.audioOutputIntentGeneration
        )
      }
      guard let sampleState else {
        self.airPlaySnapshotCallLock.unlock()
        return
      }
      let audioOutput = self.getString(MPVOption.Audio.ao)
      self.airPlaySnapshotCallLock.unlock()

      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        let observation = self.$airPlaySnapshot.withLock { snapshot -> (String, UInt64)? in
          guard snapshot.rawAudioOutputResolutionInFlight,
                snapshot.pendingRawAudioOutputCommands.map(\.replyUserdata)
                  == sampleState.selectorReplyIds,
                snapshot.audioOutputGeneration == sampleState.audioOutputGeneration,
                snapshot.audioOutputIntentGeneration == sampleState.intentGeneration,
                snapshot.audioOutputChangesInFlight == 0,
                !snapshot.pendingRawAudioOutputIntents.contains(where: {
                  $0.intentSequence > sampleState.latestIntentSequence
                }) else {
            snapshot.rawAudioOutputResolutionInFlight = false
            return nil
          }
          if let audioOutput {
            self.observeAudioOutput(audioOutput, in: &snapshot)
          }
          let latestSuccessfulCommand = snapshot.pendingRawAudioOutputCommands
            .last(where: { ($0.commandResult ?? -1) >= 0 })
          let resolvedOutput: String?
          if latestSuccessfulCommand?.requestedOutput == "null" {
            resolvedOutput = "null"
          } else if sampleState.hasSuccessfulCommand {
            resolvedOutput = audioOutput.flatMap({ $0 == "null" ? nil : $0 })
              ?? sampleState.fallbackAudioOutput
          } else {
            resolvedOutput = sampleState.fallbackAudioOutput
          }
          snapshot.directAudioOutput = resolvedOutput
          snapshot.directAudioOutputIntentSequence = max(
            snapshot.directAudioOutputIntentSequence, sampleState.latestIntentSequence)
          snapshot.directAudioOutputGeneration &+= 1
          snapshot.audioOutputIntentGeneration &+= 1
          snapshot.pendingRawAudioOutputCommands.removeAll {
            $0.intentSequence <= sampleState.latestIntentSequence
          }
          snapshot.rawAudioOutputResolutionInFlight = false
          guard let audioOutput else { return nil }
          return (audioOutput, snapshot.audioOutputObservedGeneration)
        }
        if let (audioOutput, generation) = observation {
          self.player.airPlayAudio.audioOutputObservationChanged(audioOutput,
                                                                generation: generation)
        } else {
          self.player.airPlayAudio.playbackSnapshotChanged()
          let shouldRetry = self.$airPlaySnapshot.withLock { snapshot in
            !snapshot.rawAudioOutputResolutionInFlight
              && !snapshot.pendingRawAudioOutputCommands.isEmpty
              && snapshot.pendingRawAudioOutputCommands.allSatisfy({ $0.commandResult != nil })
              && !snapshot.pendingRawAudioOutputIntents.contains(where: { intent in
                intent.intentSequence > (snapshot.pendingRawAudioOutputCommands
                  .map(\.intentSequence).max() ?? 0)
              })
          }
          if shouldRetry {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in
              self?.scheduleRawAudioOutputCommandReconciliation()
            }
          }
        }
      }
    }
  }

  /// Confirms a bridge-owned `ao` write if the cached value is still its pre-submit value (or has
  /// already reached the target) and no newer direct intent superseded it. Repeated delayed events
  /// for the old value do not veto a successful setter reply.
  func confirmAirPlayAudioOutput(_ output: String, ifStillOutput previousOutput: String?,
                                andNoNewerIntentThan intentGeneration: UInt64) {
    $airPlaySnapshot.withLock { snapshot in
      guard (snapshot.audioOutput == previousOutput || snapshot.audioOutput == output),
            snapshot.audioOutputIntentGeneration == intentGeneration else { return }
      snapshot.audioOutput = output
      snapshot.audioOutputGeneration &+= 1
    }
  }

  /// Applies an observed AO value and consumes only the newest matching raw async request.
  private func observeAudioOutput(_ output: String?, in snapshot: inout MPVAirPlaySnapshot) {
    snapshot.audioOutput = output
    snapshot.audioOutputGeneration &+= 1
    snapshot.audioOutputObservedGeneration &+= 1
    guard let output,
          let matchingIndex = snapshot.pendingRawAudioOutputIntents.indices
            .filter({ snapshot.pendingRawAudioOutputIntents[$0].output == output })
            .max(by: {
              snapshot.pendingRawAudioOutputIntents[$0].intentSequence
                < snapshot.pendingRawAudioOutputIntents[$1].intentSequence
            }) else { return }
    let intent = snapshot.pendingRawAudioOutputIntents[matchingIndex]
    if intent.intentSequence > snapshot.directAudioOutputIntentSequence {
      recordDirectAudioOutputIntent(output, intentSequence: intent.intentSequence, in: &snapshot)
    } else {
      snapshot.pendingRawAudioOutputIntents.removeAll { $0.intentSequence <= intent.intentSequence }
    }
  }

  /// Resolves the accepted selector batch against one readback after its command replies settle.
  /// One final value is authoritative for a batch, including when intermediate property events
  /// were coalesced or the selectors left AO unchanged.
  private func resolveRawAudioOutputCommandsFromSample(
    _ sampledOutput: String?, assumeCommandsCompleted: Bool,
    in snapshot: inout MPVAirPlaySnapshot
  ) {
    guard !snapshot.pendingRawAudioOutputCommands.isEmpty else { return }
    if assumeCommandsCompleted {
      for index in snapshot.pendingRawAudioOutputCommands.indices
        where snapshot.pendingRawAudioOutputCommands[index].commandResult == nil {
        snapshot.pendingRawAudioOutputCommands[index].commandResult = 0
      }
    }
    guard snapshot.pendingRawAudioOutputCommands.allSatisfy({ $0.commandResult != nil }),
          let latestIntentSequence = snapshot.pendingRawAudioOutputCommands
            .map(\.intentSequence).max(),
          !snapshot.pendingRawAudioOutputIntents.contains(where: {
            $0.intentSequence > latestIntentSequence
          }) else { return }
    let selectors = snapshot.pendingRawAudioOutputCommands.filter {
      $0.intentSequence <= latestIntentSequence
    }
    let fallbackOutput = selectors.first?.fallbackAudioOutput
    let lastSuccessfulCommand = selectors.last(where: { ($0.commandResult ?? -1) >= 0 })
    let selectedOutput: String?
    if lastSuccessfulCommand?.requestedOutput == "null" {
      selectedOutput = "null"
    } else if lastSuccessfulCommand != nil {
      selectedOutput = sampledOutput.flatMap({ $0 == "null" ? nil : $0 }) ?? fallbackOutput
    } else {
      selectedOutput = fallbackOutput
    }
    snapshot.directAudioOutput = selectedOutput
    snapshot.directAudioOutputIntentSequence = max(
      snapshot.directAudioOutputIntentSequence, latestIntentSequence)
    snapshot.directAudioOutputGeneration &+= 1
    snapshot.audioOutputIntentGeneration &+= 1
    snapshot.pendingRawAudioOutputCommands.removeAll {
      $0.intentSequence <= latestIntentSequence
    }
    snapshot.rawAudioOutputResolutionInFlight = false
  }

  private func recordAcceptedRawAsyncAudioOutputIntent(_ output: String, intentSequence: UInt64) {
    $airPlaySnapshot.withLock { snapshot in
      guard intentSequence > snapshot.directAudioOutputIntentSequence else { return }
      snapshot.pendingRawAudioOutputCommands.removeAll { $0.intentSequence <= intentSequence }
      if snapshot.audioOutput == output || output == "null" {
        // `null` is a valid output used by Reel itself, so a later bridge write cannot prove
        // whether a pending request to select it came from the user or from AirPlay.
        recordDirectAudioOutputIntent(output, intentSequence: intentSequence, in: &snapshot)
        return
      }
      // Keep the older output intent until this async request is observed, but do not let a
      // bridge setter reply publish over the newer accepted request in the meantime.
      snapshot.audioOutputIntentGeneration &+= 1
      snapshot.pendingRawAudioOutputIntents.append(MPVAirPlayPendingAudioOutputIntent(
        output: output, intentSequence: intentSequence))
      snapshot.pendingRawAudioOutputIntents.sort { $0.intentSequence < $1.intentSequence }
      if snapshot.pendingRawAudioOutputIntents.count > 16 {
        snapshot.pendingRawAudioOutputIntents.removeFirst(
          snapshot.pendingRawAudioOutputIntents.count - 16)
      }
    }
    DispatchQueue.main.async { [weak self] in
      self?.player.airPlayAudio.playbackSnapshotChanged()
    }
  }

  @discardableResult
  func asyncCommand(_ command: MPVCommand, args: [String?] = [], checkError: Bool = true,
                    replyUserdata: UInt64, level: Logger.Level = .debug) -> Int32 {
    guard mpv != nil else { return MPV_ERROR_UNINITIALIZED.rawValue }
    log("Asynchronously run command: \(command.rawValue) \(args.compactMap{$0}.joined(separator: " "))",
        level: level)
    var cargs = makeCArgs(command, args).map { $0.flatMap { UnsafePointer<CChar>(strdup($0)) } }
    defer {
      for ptr in cargs {
        if (ptr != nil) {
          free(UnsafeMutablePointer(mutating: ptr!))
        }
      }
    }
    let returnValue = mpv_command_async(self.mpv, replyUserdata, &cargs)
    if checkError {
      chkErr(returnValue)
    }
    return returnValue
  }

  @discardableResult
  private func asyncRawCommand(_ arguments: [String], replyUserdata: UInt64) -> Int32 {
    guard mpv != nil else { return MPV_ERROR_UNINITIALIZED.rawValue }
    var cargs = arguments.map { UnsafePointer<CChar>(strdup($0)) }
    cargs.append(nil)
    defer {
      for pointer in cargs where pointer != nil {
        free(UnsafeMutablePointer(mutating: pointer!))
      }
    }
    return mpv_command_async(mpv, replyUserdata, &cargs)
  }

  /// Records a main-thread route transition so queued audio-output writes can detect stale
  /// preflight decisions before they enter libmpv.
  func advanceAirPlayRouteOwnershipGeneration() {
    airPlayRouteOwnershipLock.lock()
    airPlayRouteOwnershipGeneration &+= 1
    airPlayRouteOwnershipLock.unlock()
  }

  /// Returns the route epoch used by a bridge command's main-thread preflight.
  func airPlayRouteOwnershipGenerationSnapshot() -> UInt64 {
    airPlayRouteOwnershipLock.lock()
    let generation = airPlayRouteOwnershipGeneration
    airPlayRouteOwnershipLock.unlock()
    return generation
  }

  /// Submit an AirPlay request away from AppKit and report immediate errors on the main queue.
  /// Snapshot batches, AirPlay requests, and quit share this serial queue and shutdown gate.
  func submitAirPlayCommand(
    ifAudioOutputIntentGeneration expectedIntentGeneration: UInt64? = nil,
    ifRouteOwnershipGeneration expectedRouteOwnershipGeneration: UInt64? = nil,
    ifTimingOwnership timingOwnership: MPVAirPlayTimingOwnership? = nil,
    submission: @escaping () -> Int32,
    completion: @escaping (Int32, Bool) -> Void
  ) {
    airPlaySnapshotQueue.async { [weak self] in
      guard let self else { return }
      self.airPlaySnapshotCallLock.lock()
      guard !self.hasReceivedShutdownEvent, self.mpv != nil else {
        self.airPlaySnapshotCallLock.unlock()
        return
      }
      if expectedIntentGeneration != nil {
        // Acquire the possibly contended lock before taking the route lock. Direct plugin AO
        // setters hold this across synchronous libmpv calls; route callbacks must not wait behind
        // them while a bridge submission is queued.
        self.airPlayAudioOutputWriteLock.lock()
      }
      if let expectedRouteOwnershipGeneration {
        // Serialize route changes only with libmpv's async enqueue call. Unlike the synchronous
        // overflow fallback, this call does not wait for command completion or core reconfigure.
        self.airPlayRouteOwnershipLock.lock()
        guard self.airPlayRouteOwnershipGeneration == expectedRouteOwnershipGeneration else {
          self.airPlayRouteOwnershipLock.unlock()
          if expectedIntentGeneration != nil {
            self.airPlayAudioOutputWriteLock.unlock()
          }
          self.airPlaySnapshotCallLock.unlock()
          DispatchQueue.main.async { [weak self] in
            guard let self, !self.hasReceivedShutdownEvent else { return }
            completion(0, true)
          }
          return
        }
      }
      if let expectedIntentGeneration {
        // Serialize the last generation check with direct AO intent registration and its libmpv
        // submission. A bridge-owned AO write that passed main-thread preflight can otherwise be
        // enqueued here after a newer direct user choice.
        let currentIntentGeneration = self.$airPlaySnapshot.withLock {
          $0.audioOutputIntentGeneration
        }
        guard currentIntentGeneration == expectedIntentGeneration else {
          if expectedRouteOwnershipGeneration != nil {
            self.airPlayRouteOwnershipLock.unlock()
          }
          self.airPlayAudioOutputWriteLock.unlock()
          self.airPlaySnapshotCallLock.unlock()
          DispatchQueue.main.async { [weak self] in
            guard let self, !self.hasReceivedShutdownEvent else { return }
            completion(0, true)
          }
          return
        }
      }
      let result: Int32
      if let timingOwnership {
        // Check both the event-fed state and libmpv's live state immediately before enqueue.
        // The playback core can advance while its detached event reader still has START_FILE or a
        // timing property event waiting to be consumed.
        let submittedResult = self.$airPlaySnapshot.withLock { snapshot -> Int32? in
          let currentValue: Double?
          switch timingOwnership.property {
          case MPVOption.PlaybackControl.speed:
            currentValue = snapshot.speed
          case MPVOption.Audio.audioDelay:
            currentValue = snapshot.audioDelay
          default:
            currentValue = nil
          }
          let livePlaylistEntryID = self.activePlaylistEntryIDIfAvailable()
          let ownsLiveEntry = self.isAirPlayPreStartBarrierActive(
            for: timingOwnership.fileTransitionGeneration) || (timingOwnership.allowsNoActivePlaylistEntry
              ? (livePlaylistEntryID == nil || livePlaylistEntryID == timingOwnership.playlistEntryID)
              : livePlaylistEntryID == timingOwnership.playlistEntryID)
          let liveTimingValue = timingOwnership.expectedValue == nil
            ? nil : self.getDoubleIfAvailable(timingOwnership.property)
          let ownsTimingValue: Bool
          if let expectedValue = timingOwnership.expectedValue {
            ownsTimingValue = currentValue.map {
              AirPlayTimingRestorePolicy.stillOwnsValue($0, expectedValue: expectedValue)
            } == true && liveTimingValue.map {
              AirPlayTimingRestorePolicy.stillOwnsValue($0, expectedValue: expectedValue)
            } == true
          } else {
            ownsTimingValue = true
          }
          guard snapshot.fileTransitionGeneration == timingOwnership.fileTransitionGeneration,
                snapshot.currentPlaylistEntryID == timingOwnership.playlistEntryID,
                ownsLiveEntry, ownsTimingValue else { return nil }
          return submission()
        }
        guard let submittedResult else {
          if expectedRouteOwnershipGeneration != nil {
            self.airPlayRouteOwnershipLock.unlock()
          }
          if expectedIntentGeneration != nil {
            self.airPlayAudioOutputWriteLock.unlock()
          }
          self.airPlaySnapshotCallLock.unlock()
          DispatchQueue.main.async { [weak self] in
            guard let self, !self.hasReceivedShutdownEvent else { return }
            completion(0, true)
          }
          return
        }
        result = submittedResult
      } else {
        result = submission()
      }
      if expectedRouteOwnershipGeneration != nil {
        self.airPlayRouteOwnershipLock.unlock()
      }
      if expectedIntentGeneration != nil {
        self.airPlayAudioOutputWriteLock.unlock()
      }
      self.airPlaySnapshotCallLock.unlock()
      guard !self.hasReceivedShutdownEvent else { return }
      let completionResult: Int32
      if result == MPV_ERROR_EVENT_QUEUE_FULL.rawValue {
        completionResult = self.beginAirPlayEventQueueOverflowRecovery()
          ? result : MPV_ERROR_UNINITIALIZED.rawValue
      } else {
        completionResult = result
      }
      DispatchQueue.main.async { [weak self] in
        guard let self, !self.hasReceivedShutdownEvent else { return }
        completion(completionResult, false)
      }
    }
  }

  /// Restore Reel's saved local output after async AirPlay restoration hits sustained queue
  /// pressure. This bypasses the bounded async retry queue, runs away from AppKit, and stays
  /// serialized with snapshot calls and shutdown. The event reader remains free to drain events.
  func restoreAirPlayAudioOutput(_ output: String, ifNoNewerIntentThan intentGeneration: UInt64,
                                ifRouteOwnershipUnchangedSince routeGeneration: UInt64,
                                completion: @escaping (Int32, Bool) -> Void) {
    airPlaySnapshotQueue.async { [weak self] in
      guard let self else { return }
      if !self.hasReceivedShutdownEvent, let mpv = self.mpv {
        // Make sure previous accepted async requests have finished before using the synchronous
        // client API. The event reader is a separate queue and continues to service their replies.
        mpv_wait_async_requests(mpv)
      }

      self.airPlaySnapshotCallLock.lock()
      let result: Int32
      let wasSuperseded: Bool
      if self.hasReceivedShutdownEvent || self.mpv == nil {
        result = MPV_ERROR_UNINITIALIZED.rawValue
        wasSuperseded = false
      } else if self.airPlayRouteOwnershipGenerationSnapshot() != routeGeneration {
        // The failed async restore must be resolved against current route ownership on main.
        result = 0
        wasSuperseded = true
      } else {
        let writeToken = self.beginSynchronousAudioOutputWrite(recordsDirectAudioOutputIntent: false)
        if writeToken.intentGenerationBeforeWrite != intentGeneration {
          self.finishSynchronousAudioOutputWrite(
            nil, result: MPV_ERROR_UNINITIALIZED.rawValue, writeToken: writeToken,
            intentSequence: nil, recordsDirectAudioOutputIntent: false)
          result = 0
          wasSuperseded = true
        } else {
          let setResult = mpv_set_property_string(self.mpv, MPVOption.Audio.ao, output)
          self.finishSynchronousAudioOutputWrite(
            output, result: setResult, writeToken: writeToken, intentSequence: nil,
            recordsDirectAudioOutputIntent: false)
          if setResult < 0 {
            let routeChanged = self.airPlayRouteOwnershipGenerationSnapshot() != routeGeneration
            result = routeChanged ? 0 : setResult
            wasSuperseded = routeChanged
          } else if self.airPlayRouteOwnershipGenerationSnapshot() != routeGeneration {
            // Do not reload the local output after a reconnect. Main-thread route reconciliation
            // will either reclaim it or enqueue the full restore when the route is unavailable.
            result = 0
            wasSuperseded = true
          } else {
            result = self.command(rawString: "ao-reload", level: .warning)
            if result >= 0, self.$airPlaySnapshot.withLock({ $0.playbackRestartPending }) {
              // See `MPVAirPlaySnapshot.playbackRestartPending`.
              _ = self.command(rawString: "seek 0 relative+exact", level: .warning)
            }
            wasSuperseded =
              self.airPlayRouteOwnershipGenerationSnapshot() != routeGeneration
          }
        }
      }
      self.airPlaySnapshotCallLock.unlock()

      DispatchQueue.main.async { [weak self] in
        guard let self, !self.hasReceivedShutdownEvent else { return }
        completion(result, wasSuperseded)
      }
    }
  }

  /// Restore the bridge's final speed or delay after its async write was rejected. Run off AppKit,
  /// after prior async requests settle, and under the client-call gate used by shutdown.
  func restoreAirPlayTimingValue(_ property: String, value: Double,
                                 ifStillOwned timingOwnership: MPVAirPlayTimingOwnership,
                                 completion: @escaping (Int32, Bool) -> Void) {
    guard property == MPVOption.PlaybackControl.speed ||
            property == MPVOption.Audio.audioDelay,
          property == timingOwnership.property else {
      DispatchQueue.main.async { completion(MPV_ERROR_OPTION_NOT_FOUND.rawValue, false) }
      return
    }
    airPlaySnapshotQueue.async { [self] in
      if !hasReceivedShutdownEvent, let mpv {
        // Let accepted async writes finish before synchronously restoring the terminal value.
        mpv_wait_async_requests(mpv)
      }

      airPlaySnapshotCallLock.lock()
      let result: Int32
      var wasSuperseded = false
      if hasReceivedShutdownEvent || mpv == nil {
        result = MPV_ERROR_UNINITIALIZED.rawValue
      } else if let mpv {
        let stillOwned = $airPlaySnapshot.withLock { snapshot -> Bool in
          guard snapshot.fileTransitionGeneration == timingOwnership.fileTransitionGeneration,
                snapshot.currentPlaylistEntryID == timingOwnership.playlistEntryID else { return false }
          let livePlaylistEntryID = activePlaylistEntryIDIfAvailable()
          let ownsLiveEntry = isAirPlayPreStartBarrierActive(
            for: timingOwnership.fileTransitionGeneration) || (timingOwnership.allowsNoActivePlaylistEntry
              ? (livePlaylistEntryID == nil || livePlaylistEntryID == timingOwnership.playlistEntryID)
              : livePlaylistEntryID == timingOwnership.playlistEntryID)
          guard ownsLiveEntry,
                let expectedValue = timingOwnership.expectedValue,
                let currentValue = getDoubleIfAvailable(timingOwnership.property),
                AirPlayTimingRestorePolicy.stillOwnsValue(
                  currentValue, expectedValue: expectedValue) else { return false }
          return true
        }
        if stillOwned {
          log("Restoring AirPlay timing property synchronously: \(property)=\(value)",
              level: .warning)
          var mutableValue = value
          result = mpv_set_property(mpv, property, MPV_FORMAT_DOUBLE, &mutableValue)
        } else {
          log("Skipping stale synchronous AirPlay timing restore for \(property)",
              level: .verbose)
          result = 0
          wasSuperseded = true
        }
      } else {
        result = MPV_ERROR_UNINITIALIZED.rawValue
      }
      airPlaySnapshotCallLock.unlock()

      DispatchQueue.main.async { completion(result, wasSuperseded) }
    }
  }

  /// Starts one recovery for either an overflow event or a rejected async submission.
  /// Returns false only if shutdown already disabled AirPlay polling.
  @discardableResult
  private func beginAirPlayEventQueueOverflowRecovery() -> Bool {
    guard !hasReceivedShutdownEvent else { return false }
    let recovery = $airPlaySnapshotRequests.withLock { state -> (available: Bool, start: Bool) in
      state.generation &+= 1
      state.pendingTokens.removeAll()
      guard !state.isDisabled else { return (false, false) }
      guard !state.isRecoveringFromQueueOverflow else { return (true, false) }
      state.isRecoveringFromQueueOverflow = true
      return (true, true)
    }
    if recovery.start { recoverAirPlayAsyncRequestsAfterQueueOverflow() }
    return recovery.available
  }

  func observe(property: String, format: mpv_format = MPV_FORMAT_DOUBLE) {
    mpv_observe_property(mpv, 0, property, format)
  }

  /// Request a compact playback clock sample without blocking the caller. The replies are handled
  /// on mpv's event queue and never forwarded to the main queue as plugin events.
  func requestAirPlayPlaybackSnapshot() {
    let properties: [(String, mpv_format)] = [
      (MPVProperty.timePos, MPV_FORMAT_DOUBLE),
      (MPVProperty.audioPts, MPV_FORMAT_DOUBLE),
      (MPVProperty.pausedForCache, MPV_FORMAT_FLAG),
      (MPVProperty.estimatedVfFps, MPV_FORMAT_DOUBLE),
      (MPVProperty.containerFps, MPV_FORMAT_DOUBLE)
    ]
    $airPlaySnapshotRequests.withLock { state in
      guard !state.isDisabled, !state.isRecoveringFromQueueOverflow,
            !hasReceivedShutdownEvent, state.pendingTokens.isEmpty else { return }
      state.generation &+= 1
      for index in properties.indices {
        state.pendingTokens.insert(Self.airPlaySnapshotToken(state.generation, propertyIndex: index))
      }
      let generation = state.generation
      airPlaySnapshotQueue.async { [weak self] in
        guard let self else { return }
        self.airPlaySnapshotCallLock.lock()
        defer { self.airPlaySnapshotCallLock.unlock() }
        let mpv = self.$airPlaySnapshotRequests.withLock { state -> OpaquePointer? in
          guard state.generation == generation, !state.isDisabled,
                !state.isRecoveringFromQueueOverflow,
                !self.hasReceivedShutdownEvent, let mpv = self.mpv else {
            if state.generation == generation { state.pendingTokens.removeAll() }
            return nil
          }
          return mpv
        }
        guard let mpv else { return }
        for (index, property) in properties.enumerated() {
          let token = Self.airPlaySnapshotToken(generation, propertyIndex: index)
          if mpv_get_property_async(mpv, token, property.0, property.1) < 0 {
            self.$airPlaySnapshotRequests.withLock { state in
              if state.generation == generation { state.pendingTokens.remove(token) }
            }
          }
        }
      }
    }
  }

  /// Stop new snapshots and let an in-flight client call finish before destroying its mpv handle.
  private func stopAirPlaySnapshotRequests() {
    disableAirPlaySnapshotRequests()
    airPlaySnapshotQueue.sync {}
  }

  /// Prevent any additional snapshot batches from being submitted.
  private func disableAirPlaySnapshotRequests() {
    $airPlaySnapshotRequests.withLock { state in
      state.isDisabled = true
      state.pendingTokens.removeAll()
    }
  }

  // Set property
  func setFlag(_ name: String, _ flag: Bool, level: Logger.Level = .debug) {
    log("Set property: \(name)=\(flag)", level: level)
    var data: Int32 = flag ? 1 : 0
    mpv_set_property(mpv, name, MPV_FORMAT_FLAG, &data)
  }

  func setInt(_ name: String, _ value: Int, level: Logger.Level = .debug) {
    log("Set property: \(name)=\(value)", level: level)
    var data = Int64(value)
    mpv_set_property(mpv, name, MPV_FORMAT_INT64, &data)
  }

  func setDouble(_ name: String, _ value: Double, level: Logger.Level = .debug) {
    log("Set property: \(name)=\(value)", level: level)
    var data = value
    mpv_set_property(mpv, name, MPV_FORMAT_DOUBLE, &data)
  }

  @discardableResult
  func setDoubleAsync(_ name: String, _ value: Double, replyUserdata: UInt64,
                      level: Logger.Level = .debug) -> Int32 {
    log("Set property asynchronously: \(name)=\(value)", level: level)
    var data = value
    return withUnsafeMutablePointer(to: &data) { pointer in
      mpv_set_property_async(mpv, replyUserdata, name, MPV_FORMAT_DOUBLE, pointer)
    }
  }

  @discardableResult
  func setStringAsync(_ name: String, _ value: String, replyUserdata: UInt64,
                      level: Logger.Level = .debug) -> Int32 {
    log("Set property asynchronously: \(name)=\(value)", level: level)
    return name.withCString { namePointer in
      value.withCString { valuePointer in
        mpv_set_property_async(mpv, replyUserdata, namePointer, MPV_FORMAT_STRING,
                               UnsafeMutableRawPointer(mutating: valuePointer))
      }
    }
  }

  /// Sets the `audio-buffer` that the output named `audioOutput` should open with, for the AirPlay
  /// bridge's queued AO writes. Changing it reopens mpv's output, so the bridge lowers it after a
  /// switch to `null` and restores it before a switch away (see `airPlayNullAudioBuffer`).
  @discardableResult
  func setAirPlayAudioBufferAsync(forAudioOutput audioOutput: String) -> Int32 {
    setDoubleAsync(MPVOption.Audio.audioBuffer,
                   audioOutput == "null" ? Self.airPlayNullAudioBuffer : localAudioBuffer,
                   replyUserdata: 0, level: .verbose)
  }

  @discardableResult
  func setString(_ name: String, _ value: String, level: Logger.Level = .debug) -> Int32 {
    setString(name, value, level: level, recordsDirectAudioOutputIntent: true)
  }

  @discardableResult
  private func setString(_ name: String, _ value: String, level: Logger.Level,
                         recordsDirectAudioOutputIntent: Bool) -> Int32 {
    log("Set property: \(name)=\(value)", level: level)
    let isAudioOutput = name == MPVOption.Audio.ao
    let audioOutputWrite = isAudioOutput
      ? beginSynchronousAudioOutputWrite(recordsDirectAudioOutputIntent: recordsDirectAudioOutputIntent)
      : nil
    let result = mpv_set_property_string(mpv, name, value)
    if let audioOutputWrite {
      finishSynchronousAudioOutputWrite(value, result: result,
                                        writeToken: audioOutputWrite,
                                        intentSequence: audioOutputWrite.intentSequences.first,
                                        recordsDirectAudioOutputIntent: recordsDirectAudioOutputIntent)
    }
    return result
  }

  /// Marks a synchronous AO change before libmpv runs and serializes direct setters with one another.
  private func beginSynchronousAudioOutputWrite(
    intentCount: Int = 1,
    recordsDirectAudioOutputIntent: Bool = true
  ) -> MPVAirPlayAudioOutputWriteToken {
    airPlayAudioOutputWriteLock.lock()
    // Only the bridge's own queue switches to `null` with the short buffer. Any other write opens a
    // local output, which must not start with it. An unchanged value does not reopen the output.
    var audioBuffer = localAudioBuffer
    mpv_set_property(mpv, MPVOption.Audio.audioBuffer, MPV_FORMAT_DOUBLE, &audioBuffer)
    return $airPlaySnapshot.withLock { snapshot in
      snapshot.audioOutputChangesInFlight += 1
      snapshot.audioOutputGeneration &+= 1
      var intentSequences: [UInt64] = []
      if recordsDirectAudioOutputIntent {
        for _ in 0..<max(0, intentCount) {
          snapshot.nextDirectAudioOutputIntentSequence &+= 1
          intentSequences.append(snapshot.nextDirectAudioOutputIntentSequence)
        }
      }
      return MPVAirPlayAudioOutputWriteToken(
        outputBeforeWrite: snapshot.audioOutput,
        intentGenerationBeforeWrite: snapshot.audioOutputIntentGeneration,
        intentSequences: intentSequences)
    }
  }

  /// Publishes the newest successful direct AO intent and then releases the setter lock.
  private func finishSynchronousAudioOutputWrite(_ value: String?, result: Int32,
                                                 writeToken: MPVAirPlayAudioOutputWriteToken,
                                                 intentSequence: UInt64?,
                                                 recordsDirectAudioOutputIntent: Bool = true) {
    $airPlaySnapshot.withLock { snapshot in
      if result >= 0 {
        if let value {
          // Repeated events for the prior value may be delayed until after this write begins.
          // Accept the readback only while neither the cached value nor direct intent moved on.
          if (snapshot.audioOutput == writeToken.outputBeforeWrite || snapshot.audioOutput == value),
             snapshot.audioOutputIntentGeneration == writeToken.intentGenerationBeforeWrite {
            snapshot.audioOutput = value
          }
          if recordsDirectAudioOutputIntent, let intentSequence {
            recordDirectAudioOutputIntent(value, intentSequence: intentSequence, in: &snapshot)
          }
        }
      }
      snapshot.audioOutputChangesInFlight = max(0, snapshot.audioOutputChangesInFlight - 1)
      snapshot.audioOutputGeneration &+= 1
    }
    airPlayAudioOutputWriteLock.unlock()
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.scheduleRawAudioOutputCommandReconciliation()
      self.player.airPlayAudio.playbackSnapshotChanged()
    }
  }

  @discardableResult
  func setStringToDefault(_ name: String, level: Logger.Level = .debug) -> Int32 {
    guard let value = MPVOptionDefaults.shared.getString(name) else {
      log("Failed to obtain default for option: \(name)", level: .error)
      return MPV_ERROR_OPTION_NOT_FOUND.rawValue
    }
    log("Set property to default: \(name)=\(value)", level: level)
    return mpv_set_property_string(mpv, name, value)
  }

  func getEnum<T: MPVOptionValue>(_ name: String) -> T {
    guard let value = getString(name) else {
      return T.defaultValue
    }
    return T.init(rawValue: value) ?? T.defaultValue
  }

  func getInt(_ name: String) -> Int {
    var data = Int64()
    mpv_get_property(mpv, name, MPV_FORMAT_INT64, &data)
    return Int(data)
  }

  /// Like `getInt`, but `nil` when mpv cannot provide the property right now.
  func getIntIfAvailable(_ name: String) -> Int? {
    var data = Int64()
    guard mpv_get_property(mpv, name, MPV_FORMAT_INT64, &data) >= 0 else { return nil }
    return Int(data)
  }

  private func activePlaylistEntryIDIfAvailable() -> Int64? {
    guard let playingPosition = getIntIfAvailable(MPVProperty.playlistPlayingPos),
          playingPosition >= 0,
          let entryID = getIntIfAvailable(MPVProperty.playlistNId(playingPosition)),
          entryID >= 0 else { return nil }
    return Int64(entryID)
  }

  private func isAirPlayPreStartBarrierActive(for fileTransitionGeneration: UInt64) -> Bool {
    $airPlayPreStartBarrierGeneration.withLock { $0 == fileTransitionGeneration }
  }

  /// Reject a deferred AirPlay key command if its file changed before the main-queue turn ran.
  func isAirPlayPlaybackFileCurrent(fileTransitionGeneration: UInt64,
                                    playlistEntryID: Int64) -> Bool {
    var isCurrent = false
    let completed = performIfNotShutdown {
      let snapshot = airPlayPlaybackSnapshot
      isCurrent = snapshot.fileTransitionGeneration == fileTransitionGeneration &&
        snapshot.currentPlaylistEntryID == playlistEntryID &&
        activePlaylistEntryIDIfAvailable() == playlistEntryID
    }
    return completed && isCurrent
  }

  func getDouble(_ name: String) -> Double {
    var data = Double()
    mpv_get_property(mpv, name, MPV_FORMAT_DOUBLE, &data)
    return data
  }

  /// Like `getDouble`, but `nil` when mpv cannot provide the property right now.
  func getDoubleIfAvailable(_ name: String) -> Double? {
    var data = Double()
    guard mpv_get_property(mpv, name, MPV_FORMAT_DOUBLE, &data) >= 0, data.isFinite else { return nil }
    return data
  }

  func getFlag(_ name: String) -> Bool {
    var data = Int32()
    mpv_get_property(mpv, name, MPV_FORMAT_FLAG, &data)
    return data > 0
  }

  func getString(_ name: String) -> String? {
    let cstr = mpv_get_property_string(mpv, name)
    let str: String? = cstr == nil ? nil : String(cString: cstr!)
    mpv_free(cstr)
    return str
  }

  /** Get filter. only "af" or "vf" is supported for name */
  func getFilters(_ name: String) -> [MPVFilter] {
    Logger.ensure(name == MPVProperty.vf || name == MPVProperty.af, "getFilters() do not support \(name)!")

    var result: [MPVFilter] = []
    var node = mpv_node()
    mpv_get_property(mpv, name, MPV_FORMAT_NODE, &node)
    guard let filters = (try? MPVNode.parse(node)!) as? [[String: Any?]] else { return result }
    filters.forEach { f in
      let filter = MPVFilter(name: f["name"] as! String,
                             label: f["label"] as? String,
                             params: f["params"] as? [String: String])
      result.append(filter)
    }
    mpv_free_node_contents(&node)
    return result
  }

  /// Remove the audio or video filter at the given index in the list of filters.
  ///
  /// Previously IINA removed filters using the mpv `af remove` and `vf remove` commands described in the
  /// [Input Commands that are Possibly Subject to Change](https://mpv.io/manual/stable/#input-commands-that-are-possibly-subject-to-change)
  /// section of the mpv manual. The behavior of the remove command is described in the [video-filters](https://mpv.io/manual/stable/#video-filters)
  /// section of the manual under the entry for `--vf-remove-filter`.
  ///
  /// When searching for the filter to be deleted the remove command takes into consideration the order of filter parameters. The
  /// expectation is that the application using the mpv client will provide the filter to the remove command in the same way it was
  /// added. However IINA doe not always know how a filter was added. Filters can be added to mpv outside of IINA therefore it is not
  /// possible for IINA to know how filters were added. IINA obtains the filter list from mpv using `mpv_get_property`. The
  /// `mpv_node` tree returned for a filter list stores the filter parameters in a `MPV_FORMAT_NODE_MAP`. The key value pairs in a
  /// `MPV_FORMAT_NODE_MAP` are in **random** order. As a result sometimes the order of filter parameters in the filter string
  /// representation given by IINA to the mpv remove command would not match the order of parameters given when the filter was
  /// added to mpv and the remove command would fail to remove the filter. This was reported in
  /// [IINA issue #3620 Audio filters with same name cannot be removed](https://github.com/iina/iina/issues/3620).
  ///
  /// The issue of `mpv_get_property` returning filter parameters in random order even though the remove command is sensitive to
  /// filter parameter order was raised with the mpv project in
  /// [mpv issue #9841 mpv_get_property returns filter params in unordered map breaking remove](https://github.com/mpv-player/mpv/issues/9841)
  /// The response from the mpv project confirmed that the parameters in a `MPV_FORMAT_NODE_MAP` **must** be considered to
  /// be in random order even if they appear to be ordered. The recommended methods for removing filters is to use labels, which
  /// IINA does for filters it creates or removing based on position in the filter list. This method supports removal based on the
  /// position within the list of filters.
  ///
  /// The recommended implementation is to get the entire list of filters using `mpv_get_property`, remove the filter from the
  /// `mpv_node` tree returned by that method and then set the list of filters using `mpv_set_property`. This is the approach
  /// used by this method.
  /// - Parameter name: The kind of filter identified by the mpv property name, `MPVProperty.af` or `MPVProperty.vf`.
  /// - Parameter index: Index of the filter to be removed.
  /// - Returns: `true` if the filter was successfully removed, `false` if the filter was not removed.
  func removeFilter(_ name: String, _ index: Int) -> Bool {
    Logger.ensure(name == MPVProperty.vf || name == MPVProperty.af, "removeFilter() does not support \(name)!")

    // Get the current list of filters from mpv as a mpv_node tree.
    var oldNode = mpv_node()
    defer { mpv_free_node_contents(&oldNode) }
    mpv_get_property(mpv, name, MPV_FORMAT_NODE, &oldNode)

    let oldList = oldNode.u.list!.pointee

    // If the user uses mpv's JSON-based IPC protocol to make changes to mpv's filters behind IINA's
    // back then there is a very small window of vulnerability where the list of filters displayed
    // by IINA may be stale and therefore the index to remove may be invalid. IINA listens for
    // changes to mpv's filter properties and updates the filters displayed when changes occur, so
    // it is unlikely in practice that this method will be called with an invalid index, but we will
    // validate the index nonetheless to insure this code does not trigger a crash.
    guard index < oldList.num else {
      log("Found \(oldList.num) \(name) filters, index of filter to remove (\(index)) is invalid",
          level: .error)
      return false
    }

    // The documentation for mpv_node states:
    // "If mpv writes this struct (e.g. via mpv_get_property()), you must not change the data."
    // So the approach taken is to create new top level node objects as those need to be modified in
    // order to remove the filter, and reuse the lower level node objects representing the filters.
    // First we create a new node list that is one entry smaller than the current list of filters.
    let newNum = oldList.num - 1
    let newValues = UnsafeMutablePointer<mpv_node>.allocate(capacity: Int(newNum))
    defer {
      newValues.deinitialize(count: Int(newNum))
      newValues.deallocate()
    }
    var newList = mpv_node_list()
    newList.num = newNum
    newList.values = newValues

    // Make the new list of values point to the same values in the old list, skipping the entry to
    // be removed.
    var newValuesPtr = newValues
    var oldValuesPtr = oldList.values!
    for i in 0 ..< oldList.num {
      if i != index {
        newValuesPtr.pointee = oldValuesPtr.pointee
        newValuesPtr = newValuesPtr.successor()
      }
      oldValuesPtr = oldValuesPtr.successor()
    }

    // Add the new list to a new node.
    let newListPtr = UnsafeMutablePointer<mpv_node_list>.allocate(capacity: 1)
    defer {
      newListPtr.deinitialize(count: 1)
      newListPtr.deallocate()
    }
    newListPtr.pointee = newList
    var newNode = mpv_node()
    newNode.format = MPV_FORMAT_NODE_ARRAY
    newNode.u.list = newListPtr

    // Set the list of filters using the new node that leaves out the filter to be removed.
    log("Set property: \(name)=<a mpv node>")
    mpv_set_property(mpv, name, MPV_FORMAT_NODE, &newNode)
    return true
  }

  /** Set filter. only "af" or "vf" is supported for name */
  func setFilters(_ name: String, filters: [MPVFilter]) {
    Logger.ensure(name == MPVProperty.vf || name == MPVProperty.af, "setFilters() do not support \(name)!")
    let cmd = name == MPVProperty.vf ? MPVCommand.vf : MPVCommand.af

    let str = filters.map { $0.stringFormat }.joined(separator: ",")
    command(cmd, args: ["set", str], checkError: false) { returnValue in
      if returnValue < 0 {
        Utility.showAlert("filter.incorrect")
        // reload data in filter setting window
        self.player.postNotification(.iinaVFChanged)
      }
    }
  }

  func getNode(_ name: String) -> Any? {
    var node = mpv_node()
    mpv_get_property(mpv, name, MPV_FORMAT_NODE, &node)
    let parsed = try? MPVNode.parse(node)
    mpv_free_node_contents(&node)
    return parsed
  }

  func setNode(_ name: String, _ value: Any) {
    guard var node = try? MPVNode.create(value) else {
      log("setNode: cannot encode value for \(name)", level: .error)
      return
    }
    log("Set property: \(name)=<a mpv node>")
    mpv_set_property(mpv, name, MPV_FORMAT_NODE, &node)
    MPVNode.free(node)
  }

  /// Returns the given node map value as an `Int`.
  ///
  /// This method is intended to be used when extracting values from a `MPV_FORMAT_NODE_MAP` `mpv_node` that contains
  /// mixed types.
  /// - Note: Zero is returned for `nil` values to match the behavior of `getInt`.
  /// - Parameter value:Value from a mpv node map.
  /// - Returns: The given value converted to an `Int`.
  static func nodeValueAsInt(_ value: Any?) -> Int {
    guard let asInt64 = value as? Int64 else { return 0 }
    return Int(asInt64)
  }

  // MARK: - Hooks

  /// The fingerprint the on-preloaded hook sampled for `url`, valid only while the file
  /// transition it was captured under is still the current one.
  func portableResumeFingerprint(for url: URL, fileTransitionGeneration: UInt64?) -> String? {
    guard let fileTransitionGeneration, let identity = portableResumeIdentity,
          identity.generation == fileTransitionGeneration, url.isFileURL,
          url.path == identity.path else { return nil }
    return identity.fingerprint
  }

  /// Runs on the primary event queue. The decoder hook waits briefly, never the UI or AirPlay queue.
  private func preparePortableResume(next: @escaping () -> Void) {
    guard Preference.bool(for: .recordPlaybackHistory), Preference.bool(for: .resumeLastPosition),
          getFlag(MPVOption.WatchLater.resumePlayback), getFlag(MPVProperty.seekable),
          !getFlag(MPVOption.WatchLater.ignorePathInWatchLaterConfig),
          !getFlag(MPVOption.WatchLater.resumePlaybackCheckMtime),
          let path = getString(MPVProperty.path), path.hasPrefix("/"),
          let entry = activePlaylistEntryIDIfAvailable(),
          let duration = getDoubleIfAvailable(MPVProperty.duration), duration > 0 else { next(); return }
    let url = URL(fileURLWithPath: path)
    let directory = Utility.watchLaterURL
    guard getString(MPVOption.WatchLater.watchLaterDir) == directory.path else { next(); return }
    let generation = airPlayPlaybackSnapshot.fileTransitionGeneration
    let start = MPVProperty.fileLocalOptions(MPVOption.PlaybackControl.start)
    let allowFallback = getString(start) == "none"
    let deadline = DispatchTime.now() + .milliseconds(150)
    var finished = false // Accessed only on the primary event queue.
    let finish: (String?, Double?) -> Void = { [weak self] fingerprint, position in
      guard !finished else { return }
      finished = true
      guard let self, !self.hasObservedShutdownEvent else { return }
      defer { next() }
      guard DispatchTime.now() <= deadline, let fingerprint,
            self.airPlayPlaybackSnapshot.fileTransitionGeneration == generation,
            self.activePlaylistEntryIDIfAvailable() == entry, self.getString(MPVProperty.path) == path,
            Preference.bool(for: .recordPlaybackHistory), Preference.bool(for: .resumeLastPosition) else { return }
      self.portableResumeIdentity = (generation, path, fingerprint)
      if let position, self.getFlag(MPVOption.WatchLater.resumePlayback), self.getString(start) == "none" {
        _ = self.setString(start, String(position), level: .verbose)
      }
    }
    guard PortablePlaybackResume.submit({ [queue] in
      let fingerprint = PortablePlaybackResume.fingerprint(of: url)
      let position = allowFallback ? fingerprint.flatMap { fingerprint -> Double? in
        guard let id = HistoryController.shared.portableResumeWatchLaterID(
          matching: fingerprint, excluding: Utility.mpvWatchLaterMd5(url, false)) else { return nil }
        return PortablePlaybackResume.position(in: directory, watchLaterID: id, duration: duration)
      } : nil
      queue.async { finish(fingerprint, position) }
    }) else { next(); return }
    queue.asyncAfter(deadline: deadline) { finish(nil, nil) }
  }

  @discardableResult
  func addHook(_ name: MPVHook, priority: Int32 = 0, client: OpaquePointer? = nil,
               hook: MPVHookValue) -> UInt64? {
    $hooks.withLock { hooks in
      let userData = hookCounter
      hookCounter &+= 1
      let status = mpv_hook_add(client ?? mpv, userData, name.rawValue, priority)
      guard status >= 0 else {
        log("Could not register mpv hook \(name.rawValue): \(status)", level: .error)
        return nil
      }
      hooks[userData] = hook
      return userData
    }
  }

  /// Register lifecycle hooks on a handle with an independent event queue. The primary handle
  /// receives frequent property and UI events; MPV removes a hook if its event cannot be queued.
  private func setupCriticalLifecycleHooks() {
    if createDedicatedLifecycleHookClient() {
      $lifecycleHookHasEverBeenAvailable.withLock { $0 = true }
      setLifecycleHookSafetyAvailable(true)
      $lifecycleHookSetupComplete.withLock { $0 = true }
      return
    }

    log("Could not create or configure the isolated MPV lifecycle client; AirPlay is disabled until recovery",
        level: .error)
    setLifecycleHookSafetyAvailable(false)
    $lifecycleHookSetupComplete.withLock { $0 = true }
    scheduleDedicatedLifecycleHookRetry()
  }

  /// Creates the low-traffic event client used to protect Stop persistence and AirPlay transitions.
  /// This helper is called during setup and later only on `lifecycleHookQueue`.
  @discardableResult
  private func createDedicatedLifecycleHookClient() -> Bool {
    guard !hasReceivedShutdownEvent, let primaryClient = mpv,
          let client = mpv_create_client(primaryClient, "iina_lifecycle") else {
      return false
    }
    guard configureLifecycleHookClient(client),
          registerCriticalLifecycleHooks(on: client) else {
      removeDedicatedLifecycleHookValues()
      mpv_destroy(client)
      return false
    }
    lifecycleHookClient = client
    lifecycleHookShutdown = false
    activeLifecycleHook = nil
    lifecycleHookGeneration &+= 1
    installLifecycleHookWakeupCallback(on: client)
    readLifecycleHookEvents()
    return true
  }

  private func setLifecycleHookSafetyAvailable(_ available: Bool) {
    let changed = $lifecycleHookSafetyAvailable.withLock { current -> Bool in
      guard current != available else { return false }
      current = available
      return true
    }
    guard changed else { return }
    let update: () -> Void = { [weak self] in
      guard let self else { return }
      self.player.airPlayAudio.lifecycleHookAvailabilityChanged(available)
    }
    if Thread.isMainThread {
      update()
    } else {
      DispatchQueue.main.async(execute: update)
    }
  }

  private func retryDedicatedLifecycleHookClient() {
    guard $lifecycleHookSetupComplete.withLock({ $0 }),
          !$lifecycleHookSafetyAvailable.withLock({ $0 }) else { return }
    lifecycleHookQueue.async { [weak self] in
      guard let self, !self.lifecycleHookRetryScheduled else { return }
      self.retryDedicatedLifecycleHookClientOnQueue()
    }
  }

  private func retryDedicatedLifecycleHookClientOnQueue() {
    guard $lifecycleHookSetupComplete.withLock({ $0 }),
          !$lifecycleHookSafetyAvailable.withLock({ $0 }),
          lifecycleHookClient == nil, !hasReceivedShutdownEvent, mpv != nil else { return }
    guard createDedicatedLifecycleHookClient() else {
      log("Isolated MPV lifecycle client recovery failed; AirPlay remains disabled", level: .error)
      scheduleDedicatedLifecycleHookRetryOnQueue()
      return
    }
    lifecycleHookRetryAttempt = 0
    let mustWaitForFileLoaded = $lifecycleHookHasEverBeenAvailable.withLock { $0 }
    $lifecycleHookHasEverBeenAvailable.withLock { $0 = true }
    if mustWaitForFileLoaded {
      armLifecycleHookRecoveryAtNextFileBoundary()
    } else {
      setLifecycleHookSafetyAvailable(true)
    }
  }

  private func scheduleDedicatedLifecycleHookRetry() {
    lifecycleHookQueue.async { [weak self] in
      self?.scheduleDedicatedLifecycleHookRetryOnQueue()
    }
  }

  private func scheduleDedicatedLifecycleHookRetryOnQueue() {
    guard $lifecycleHookSetupComplete.withLock({ $0 }),
          !$lifecycleHookSafetyAvailable.withLock({ $0 }),
          !hasReceivedShutdownEvent, mpv != nil,
          lifecycleHookClient == nil, !lifecycleHookRetryScheduled else { return }
    lifecycleHookRetryScheduled = true
    let attempt = lifecycleHookRetryAttempt
    lifecycleHookRetryAttempt = min(attempt + 1, 5)
    let delaySeconds = min(1 << min(attempt, 5), 30)
    lifecycleHookQueue.asyncAfter(deadline: .now() + .seconds(delaySeconds)) { [weak self] in
      guard let self else { return }
      self.lifecycleHookRetryScheduled = false
      self.retryDedicatedLifecycleHookClientOnQueue()
    }
  }

  /// Ignore FILE_LOADED events already queued when recovered hooks are installed. Drain the
  /// primary client first, then require a later file generation before AirPlay can resume.
  private func armLifecycleHookRecoveryAtNextFileBoundary() {
    let epoch = $lifecycleHookRecoveryBoundary.withLock { boundary -> UInt64 in
      boundary.epoch &+= 1
      boundary.fileGeneration = nil
      return boundary.epoch
    }
    queue.async { [weak self] in
      guard let self else { return }
      self.readEventsOnQueue(afterDraining: { [weak self] in
        guard let self else { return }
        let generation = self.$airPlaySnapshot.withLock { $0.fileTransitionGeneration }
        self.$lifecycleHookRecoveryBoundary.withLock { boundary in
          guard boundary.epoch == epoch else { return }
          boundary.fileGeneration = generation
        }
      })
    }
  }

  private func invalidateLifecycleHookRecoveryBoundary() {
    $lifecycleHookRecoveryBoundary.withLock { boundary in
      boundary.epoch &+= 1
      boundary.fileGeneration = nil
    }
  }

  private func consumeLifecycleHookRecoveryBoundary(for fileGeneration: UInt64?) -> Bool {
    guard let fileGeneration else { return false }
    return $lifecycleHookRecoveryBoundary.withLock { boundary in
      guard let recoveredAtGeneration = boundary.fileGeneration,
            fileGeneration > recoveredAtGeneration else { return false }
      boundary.fileGeneration = nil
      return true
    }
  }

  private func configureLifecycleHookClient(_ client: OpaquePointer) -> Bool {
    // Restrict this handle to shutdown/overflow notifications and critical hooks. The project
    // disables deprecated MPV events in its bridging header, so filter every remaining
    // non-lifecycle event exposed by this API here.
    for event in [MPV_EVENT_LOG_MESSAGE, MPV_EVENT_GET_PROPERTY_REPLY,
                  MPV_EVENT_SET_PROPERTY_REPLY, MPV_EVENT_COMMAND_REPLY,
                  MPV_EVENT_START_FILE, MPV_EVENT_END_FILE, MPV_EVENT_FILE_LOADED,
                  MPV_EVENT_CLIENT_MESSAGE,
                  MPV_EVENT_VIDEO_RECONFIG,
                  MPV_EVENT_AUDIO_RECONFIG, MPV_EVENT_SEEK,
                  MPV_EVENT_PLAYBACK_RESTART, MPV_EVENT_PROPERTY_CHANGE] {
      let status = mpv_request_event(client, event, 0)
      if status < 0 {
        log("Could not disable non-lifecycle mpv event \(event): \(status)", level: .error)
        return false
      }
    }
    let overflowStatus = mpv_request_event(client, MPV_EVENT_QUEUE_OVERFLOW, 1)
    if overflowStatus < 0 {
      log("Could not enable lifecycle queue overflow notifications: \(overflowStatus)", level: .error)
      return false
    }
    let hookStatus = mpv_request_event(client, MPV_EVENT_HOOK, 1)
    if hookStatus < 0 {
      log("Could not enable lifecycle hook events: \(hookStatus)", level: .error)
    }
    let logStatus = mpv_request_log_messages(client, "no")
    if logStatus < 0 {
      log("Could not disable log events on lifecycle client: \(logStatus)", level: .warning)
    }
    return hookStatus >= 0
  }

  private func registerCriticalLifecycleHooks(on client: OpaquePointer) -> Bool {
    var userData = Set<UInt64>()
    let playerCore = player
    // MPV sorts hooks by ascending priority, then registration order. A negative priority keeps
    // these guards ahead of the neutral priority-0 hooks commonly registered by user scripts,
    // even though the isolated client can only be created after mpv_initialize().
    if let unloadHook = addHook(MPVHook.onUnLoad, priority: -1, client: client,
                                hook: MPVHookValue(withBlock: { [weak playerCore] next in
      playerCore?.writeStopWatchLaterIfPending()
      next()
    })) {
      userData.insert(unloadHook)
    }
    if let beforeStartHook = addHook(MPVHook.onBeforeStartFile, priority: -1, client: client,
                                     hook: MPVHookValue(withBlock: { [weak self] next in
      guard let self else { next(); return }
      DispatchQueue.main.async { [weak self] in
        guard let self else { next(); return }
        // The lifecycle client has its own event queue, so this hook can arrive before the primary
        // client's END_FILE callback has queued the previous file's timing restore. Drain primary
        // events first; their main-thread callbacks are enqueued before this continuation.
        self.queue.async { [weak self] in
          guard let self else {
            DispatchQueue.main.async { next() }
            return
          }
          self.readEventsOnQueue {
            DispatchQueue.main.async { [weak self] in
              guard let self else { next(); return }
              self.player.airPlayAudio.whenMPVCommandsDrained { next() }
            }
          }
        }
      }
    })) {
      userData.insert(beforeStartHook)
    }
    lifecycleHookUserdata = userData
    return userData.count == 2
  }

  private func removeDedicatedLifecycleHookValues() {
    let userData = lifecycleHookUserdata
    $hooks.withLock { hooks in
      userData.forEach { hooks.removeValue(forKey: $0) }
    }
    lifecycleHookUserdata.removeAll()
  }

  private func removeLifecycleHookValues() {
    let userData = lifecycleHookUserdata
    $hooks.withLock { hooks in
      userData.forEach { hooks.removeValue(forKey: $0) }
    }
    lifecycleHookUserdata.removeAll()
  }

  private func installLifecycleHookWakeupCallback(on client: OpaquePointer) {
    mpv_set_wakeup_callback(client, { (context) in
      let mpvController = unsafeBitCast(context, to: MPVController.self)
      mpvController.readLifecycleHookEvents()
    }, mutableRawPointerOf(obj: self))
  }

  private func readLifecycleHookEvents() {
    lifecycleHookQueue.async { [self] in
      guard !lifecycleHookShutdown, let client = lifecycleHookClient else { return }
      while true {
        let event = mpv_wait_event(client, 0)!
        let eventID = event.pointee.event_id
        if eventID == MPV_EVENT_NONE { break }
        switch eventID {
        case MPV_EVENT_HOOK:
          handleCriticalLifecycleHook(event, generation: lifecycleHookGeneration)
        case MPV_EVENT_QUEUE_OVERFLOW:
          log("Isolated MPV lifecycle event queue overflowed; rebuilding hook delivery",
              level: .error)
          invalidateLifecycleHookRecoveryBoundary()
          setLifecycleHookSafetyAvailable(false)
          recoverLifecycleHookClientAfterOverflow(client)
          // MPV requires the client to drain its queue through NONE after overflow. Recovery
          // may be deferred while an active pre-start hook waits for the AirPlay command drain.
          if lifecycleHookClient == client { continue }
          return
        case MPV_EVENT_SHUTDOWN:
          lifecycleHookShutdown = true
          activeLifecycleHook = nil
          lifecycleHookRecoveryPending = false
          lifecycleHookRetryAttempt = 0
          lifecycleHookRetryScheduled = false
          return
        default:
          // No other events are requested by this handle.
          break
        }
      }
    }
  }

  private func handleCriticalLifecycleHook(_ event: UnsafePointer<mpv_event>, generation: UInt64) {
    let userData = event.pointee.reply_userdata
    let hookEvent = event.pointee.data.bindMemory(to: mpv_event_hook.self, capacity: 1).pointee
    let hookID = hookEvent.id
    let hookName = String(cString: hookEvent.name)
    let eventName = String(cString: mpv_event_name(event.pointee.event_id))
    if activeLifecycleHook != nil {
      log("Received a lifecycle hook while another lifecycle hook was active", level: .error)
    }
    activeLifecycleHook = LifecycleHookInvocation(hookID: hookID, name: hookName,
                                                   generation: generation)
    if hookName == MPVHook.onBeforeStartFile.rawValue {
      let fileGeneration = $airPlaySnapshot.withLock { $0.fileTransitionGeneration }
      $airPlayPreStartBarrierGeneration.withLock { $0 = fileGeneration }
    }

    // Preserve the public MPV event notification previously emitted by the primary reader.
    DispatchQueue.main.async { [self] in
      player.events.emit(.init("mpv.\(eventName)"))
    }

    let continuation = MPVHookContinuation { [self] in
      continueCriticalLifecycleHook(hookID, name: hookName, generation: generation)
    }
    guard let hook = $hooks.withLock({ $0[userData] }) else {
      log("Lifecycle hook \(hookID) not found", level: .warning)
      continuation.call()
      return
    }
    hook.call { continuation.call() }
  }

  private func continueCriticalLifecycleHook(_ hookID: UInt64, name: String, generation: UInt64) {
    lifecycleHookQueue.async { [self] in
      guard generation == lifecycleHookGeneration else { return }
      guard let activeHook = activeLifecycleHook,
            activeHook.hookID == hookID, activeHook.name == name,
            activeHook.generation == generation else {
        log("Ignoring continuation for a lifecycle hook that is no longer active", level: .warning)
        return
      }
      if name == MPVHook.onBeforeStartFile.rawValue {
        $airPlayPreStartBarrierGeneration.withLock { $0 = nil }
      }
      guard !lifecycleHookShutdown, let client = lifecycleHookClient else {
        activeLifecycleHook = nil
        lifecycleHookRecoveryPending = false
        return
      }
      let status = mpv_hook_continue(client, hookID)
      activeLifecycleHook = nil
      if status < 0 {
        log("Could not continue mpv lifecycle hook \(hookID): \(status)", level: .error)
      }
      if lifecycleHookRecoveryPending {
        lifecycleHookRecoveryPending = false
        recoverLifecycleHookClientAfterOverflow(client)
      }
    }
  }

  /// Recover registrations after an overflow. If a hook is waiting on the AirPlay drain, retain its
  /// client until the drain callback continues it; destroying an active MPV client auto-continues
  /// that hook and would let the next file start before its timing restore is submitted.
  private func recoverLifecycleHookClientAfterOverflow(_ oldClient: OpaquePointer) {
    guard lifecycleHookClient == oldClient else { return }
    if activeLifecycleHook?.generation == lifecycleHookGeneration {
      lifecycleHookRecoveryPending = true
      log("Deferring lifecycle hook recovery until the active hook has drained", level: .error)
      return
    }
    lifecycleHookRecoveryPending = false
    lifecycleHookGeneration &+= 1
    lifecycleHookShutdown = true
    activeLifecycleHook = nil
    lifecycleHookClient = nil
    mpv_set_wakeup_callback(oldClient, nil, nil)
    mpv_destroy(oldClient)
    removeDedicatedLifecycleHookValues()

    guard !hasReceivedShutdownEvent, mpv != nil else { return }
    if createDedicatedLifecycleHookClient() {
      $lifecycleHookHasEverBeenAvailable.withLock { $0 = true }
      armLifecycleHookRecoveryAtNextFileBoundary()
      return
    }
    log("Could not recreate isolated MPV lifecycle hooks; AirPlay remains disabled",
        level: .error)
    setLifecycleHookSafetyAvailable(false)
    scheduleDedicatedLifecycleHookRetryOnQueue()
  }

  func removeHooks(withIdentifier id: String) {
    $hooks.withLock { hooks in
      hooks.filter { (k, v) in v.isJavascript && v.id == id }.keys.forEach { hooks.removeValue(forKey: $0) }
    }
  }

  // MARK: - Events

  // Read event and handle it async
  private func readEvents() {
    guard !hasReceivedShutdownEvent else { return }
    queue.async { self.readEventsOnQueue() }
  }

  /// The sole event-queue reader. An optional completion runs after draining through MPV_EVENT_NONE.
  private func readEventsOnQueue(afterDraining completion: (() -> Void)? = nil) {
    guard !hasReceivedShutdownEvent, let mpv else {
      completion?()
      return
    }
    while !hasReceivedShutdownEvent {
      // Keep polling independent of client-call submission: libmpv may be waiting for an event
      // hook while a queued API call is in progress.
      let event = mpv_wait_event(mpv, 0)!
      let eventId = event.pointee.event_id
      if eventId == MPV_EVENT_SHUTDOWN {
        // Publish terminal state immediately so work queued behind the call gate cannot begin.
        hasReceivedShutdownEvent = true
        airPlaySnapshotCallLock.lock()
        $airPlaySnapshotRequests.withLock { state in
          state.isDisabled = true
          state.pendingTokens.removeAll()
        }
        airPlaySnapshotCallLock.unlock()
      }
      // Do not deal with mpv-event-none
      if eventId == MPV_EVENT_NONE {
        break
      }
      if eventId == MPV_EVENT_SHUTDOWN {
        // Snapshot calls use a separate queue. Close that path and drain it before notifying the
        // main thread, which may destroy the mpv handle as soon as it handles this event.
        airPlaySnapshotQueue.sync {}
      }
      handleEvent(event)
      // Must stop reading events once the mpv core is shutdown.
      if eventId == MPV_EVENT_SHUTDOWN {
        break
      }
    }
    completion?()
  }

  // Handle the event
  private func handleEvent(_ event: UnsafePointer<mpv_event>) {
    let eventId = event.pointee.event_id

    switch eventId {
    case MPV_EVENT_SHUTDOWN:
      DispatchQueue.main.async {
        self.player.mpvHasShutdown()
      }

    case MPV_EVENT_LOG_MESSAGE:
      let dataOpaquePtr = OpaquePointer(event.pointee.data)
      let msg = UnsafeMutablePointer<mpv_event_log_message>(dataOpaquePtr)
      let prefix = String(cString: (msg?.pointee.prefix)!)
      let level = String(cString: (msg?.pointee.level)!)
      let text = String(cString: (msg?.pointee.text)!).trimmingCharacters(in: .newlines)
      log("[\(prefix)] \(level): \(text)", level: logLevelMap[level] ?? .verbose)

    case MPV_EVENT_HOOK:
      let userData = event.pointee.reply_userdata
      let hookEvent = event.pointee.data.bindMemory(to: mpv_event_hook.self, capacity: 1).pointee
      let hookID = hookEvent.id
      let hookName = String(cString: hookEvent.name)
      if hookName == MPVHook.onBeforeStartFile.rawValue {
        let generation = $airPlaySnapshot.withLock { $0.fileTransitionGeneration }
        $airPlayPreStartBarrierGeneration.withLock { $0 = generation }
      }
      guard let hook = $hooks.withLock({ $0[userData] }) else {
        // Hook not found, probably because it's from an unloaded plugin.
        // Still need to call hook_continue otherwise it will stuck.
        log("Hook \(hookID) not found", level: .warning)
        if hookName == MPVHook.onBeforeStartFile.rawValue {
          $airPlayPreStartBarrierGeneration.withLock { $0 = nil }
        }
        mpv_hook_continue(self.mpv, hookID)
        break
      }
      hook.call {
        if hookName == MPVHook.onBeforeStartFile.rawValue {
          self.$airPlayPreStartBarrierGeneration.withLock { $0 = nil }
        }
        mpv_hook_continue(self.mpv, hookID)
      }

    case MPV_EVENT_PROPERTY_CHANGE:
      let dataOpaquePtr = OpaquePointer(event.pointee.data)
      if let property = UnsafePointer<mpv_event_property>(dataOpaquePtr)?.pointee {
        let propertyName = String(cString: property.name)
        handlePropertyChange(propertyName, property)
      }

    case MPV_EVENT_GET_PROPERTY_REPLY:
      if handleAirPlaySnapshotReply(event) { return }

    case MPV_EVENT_AUDIO_RECONFIG: break

    case MPV_EVENT_VIDEO_RECONFIG:
      DispatchQueue.main.async { self.player.onVideoReconfig() }

    case MPV_EVENT_START_FILE:
      let startFile = event.pointee.data.bindMemory(to: mpv_event_start_file.self,
                                                    capacity: 1).pointee
      let playlistEntryID = startFile.playlist_entry_id
      let fileTransitionGeneration = $airPlaySnapshot.withLock { snapshot -> UInt64 in
        snapshot.fileTransitionGeneration &+= 1
        snapshot.currentPlaylistEntryID = playlistEntryID
        snapshot.resetMediaValues()
        snapshot.playbackRestartPending = true
        return snapshot.fileTransitionGeneration
      }
      activeFileTransitionGeneration = fileTransitionGeneration
      portableResumeIdentity = nil
      let startFileGeneration = player.fileStartEventObserved(playlistEntryID: playlistEntryID)
      let abandonedTransition = activePlaylistLoadTransition
      activePlaylistLoadTransition = consumeOrStartPlaylistLoadTransition()
      if let abandonedTransition {
        DispatchQueue.main.async { self.player.playlistLoadDidFinish(abandonedTransition) }
      }
      $airPlaySnapshotRequests.withLock {
        $0.generation &+= 1
        $0.pendingTokens.removeAll()
      }
      guard let path = getString(MPVProperty.path) else { break }
      DispatchQueue.main.async { [self] in
        player.fileStartEventReachedMain(startFileGeneration,
                                         playlistEntryID: playlistEntryID)
        guard player.info.state != .shuttingDown, player.info.state != .shutDown else { return }
        if player.info.state == .stopping { return }
        player.info.state = .starting
        player.fileStarted(path: path,
                           fileTransitionGeneration: fileTransitionGeneration,
                           playlistEntryID: playlistEntryID)
      }

    case MPV_EVENT_FILE_LOADED:
      var fileTransitionGeneration = activeFileTransitionGeneration
      var recoveredStart: (path: String, playlistEntryID: Int64, generation: UInt64,
                           mainGeneration: UInt64)?
      if fileTransitionGeneration == nil,
         let playlistEntryID = activePlaylistEntryIDIfAvailable(),
         let path = getString(MPVProperty.path) {
        // START_FILE may have been the event lost during primary-queue overflow. Rebuild the
        // file identity before FILE_LOADED reaches PlayerCore so route selection cannot reuse the
        // previous item's URL or timing generation.
        let recoveredGeneration = $airPlaySnapshot.withLock { snapshot in
          snapshot.fileTransitionGeneration &+= 1
          snapshot.currentPlaylistEntryID = playlistEntryID
          snapshot.resetMediaValues()
          snapshot.playbackRestartPending = true
          return snapshot.fileTransitionGeneration
        }
        fileTransitionGeneration = recoveredGeneration
        let mainGeneration = player.fileStartEventObserved(playlistEntryID: playlistEntryID)
        recoveredStart = (path, playlistEntryID, recoveredGeneration, mainGeneration)
        log("Recovered missing START_FILE after MPV event-queue overflow", level: .warning)
      }
      activeFileTransitionGeneration = nil
      if consumeLifecycleHookRecoveryBoundary(for: fileTransitionGeneration) {
        $lifecycleHookHasEverBeenAvailable.withLock { $0 = true }
        setLifecycleHookSafetyAvailable(true)
      }
      let transition = activePlaylistLoadTransition
      activePlaylistLoadTransition = nil
      let loadedTransitionGeneration = fileTransitionGeneration
      let recoveredStartFile = recoveredStart
      DispatchQueue.main.async {
        if let recoveredStartFile {
          self.player.fileStartEventReachedMain(recoveredStartFile.mainGeneration,
                                                playlistEntryID: recoveredStartFile.playlistEntryID)
          if self.player.info.state.active, self.player.info.state != .stopping {
            self.player.info.state = .starting
            self.player.fileStarted(path: recoveredStartFile.path,
                                    fileTransitionGeneration: recoveredStartFile.generation,
                                    playlistEntryID: recoveredStartFile.playlistEntryID)
          }
        }
        self.player.fileLoaded(fileTransitionGeneration: loadedTransitionGeneration)
        self.player.playlistLoadDidFinish(transition)
      }

    case MPV_EVENT_SEEK:
      $airPlaySnapshot.withLock { $0.playbackRestartPending = true }
      DispatchQueue.main.async { [self] in
        player.info.isSeeking = true
        player.airPlayAudio.playbackSeekStarted()
        // When playback is paused the display link may be shutdown in order to not waste energy.
        // It must be running when seeking to avoid slowdowns caused by mpv waiting for IINA to call
        // mpv_render_report_swap.
        player.mainWindow.videoView.displayActive()
        if needRecordSeekTime {
          recordedSeekStartTime = CACurrentMediaTime()
        }
        player.syncUI(.time)
        let current = player.info.videoPosition?.stringRepresentation ?? Constants.String.videoTimePlaceholder
        let total = player.info.videoDuration?.stringRepresentation ?? Constants.String.videoTimePlaceholder
        let percentage = (player.info.videoPosition / player.info.videoDuration) ?? 1
        player.sendOSD(.seek(current, total, percentage))
      }

    case MPV_EVENT_PLAYBACK_RESTART:
      // Pending replies may describe the picture from before this seek. Fence that batch before
      // letting the bridge align the speaker with the restarted picture.
      $airPlaySnapshotRequests.withLock { state in
        state.generation &+= 1
        state.pendingTokens.removeAll()
      }
      $airPlaySnapshot.withLock { snapshot in
        snapshot.timePosition = nil
        snapshot.timePositionSampledAt = nil
        snapshot.audioPTS = nil
        snapshot.playbackRestartPending = false
      }
      requestAirPlayPlaybackSnapshot()
      DispatchQueue.main.async { [self] in
        player.info.isSeeking = false
        // When playback is paused the display link may be shutdown in order to not waste energy.
        // The display link will be restarted while seeking. If playback is paused shut it down
        // again.
        if player.info.state == .paused {
          player.mainWindow.videoView.displayIdle()
        }
        if needRecordSeekTime {
          recordedSeekTimeListener?(CACurrentMediaTime() - recordedSeekStartTime)
          recordedSeekTimeListener = nil
        }
        player.playbackRestarted()
        player.syncUI(.time)
      }

    case MPV_EVENT_END_FILE:
      let transition = activePlaylistLoadTransition
      activePlaylistLoadTransition = nil
      let endFile = event.pointee.data.bindMemory(to: mpv_event_end_file.self, capacity: 1).pointee
      let reason = endFile.reason
      let dueToStopCommand = reason == MPV_END_FILE_REASON_STOP
      player.stopWatchLaterUnloadCompleted()
      let endedPlaylistEntryID = endFile.playlist_entry_id >= 0
        ? Int64(endFile.playlist_entry_id) : nil
      let fileTransitionGeneration = $airPlaySnapshot.withLock { snapshot -> UInt64 in
        snapshot.playbackRestartPending = false
        return snapshot.fileTransitionGeneration
      }
      // When the IINA "Pause" setting is enabled under "When media is opened" IINA must tell mpv to
      // pause playback ASAP. Events are delivered asynchronously. If the IINA
      // "Play next item automatically" setting is enabled mpv will currently be loading the next
      // item in the playlist and will immediately start playing it as soon as loading completes.
      // Thus there is a race condition as to whether IINA can pause playback before mpv starts
      // playing the media. This is more likely to happen with audio files that can be quickly
      // loaded. As handling this does not require accessing IINA state not protected by locks and
      // only available to the main thread along with the requirement to pause playback ASAP we will
      // not leave this to the PlayerCore function and handle this now before calling fileEnded.
      if !dueToStopCommand, Preference.bool(for: .pauseWhenOpen) {
        setFlag(MPVOption.PlaybackControl.pause, true, level: .verbose)
        // Normally a log message is emitted before calling mpv, but in this case, due to the race
        // condition, playback must be paused as soon as possible, so logging is done afterward.
        log("Pausing playback because \"pause when media is opened\" is enabled")
      }
      DispatchQueue.main.async {
        self.player.fileEnded(dueToStopCommand,
                              fileTransitionGeneration: fileTransitionGeneration,
                              playlistEntryID: endedPlaylistEntryID)
        self.player.playlistLoadDidFinish(transition)
      }

    case MPV_EVENT_COMMAND_REPLY:
      let reply = event.pointee.reply_userdata
      if rawAsyncAudioOutputCommandCompleted(reply, result: event.pointee.error) {
        break
      } else if reply == MPVController.UserData.screenshot {
        let code = event.pointee.error
        guard code >= 0 else {
          let error = String(cString: mpv_error_string(code))
          log("Cannot take a screenshot, mpv API error: \(error), Return value: \(code)", level: .error)
          // Unfortunately the mpv API does not provide any details on the failure. The error
          // code returned maps to "error running command", so all the alert can report is
          // that we cannot take a screenshot.
          DispatchQueue.main.async {
            Utility.showAlert("screenshot.error_taking")
          }
          break
        }
        DispatchQueue.main.async { self.player.screenshotCallback() }
      } else if MPVController.UserData.isAirPlayAudioCommand(reply) {
        let code = event.pointee.error
        let restartPending = $airPlaySnapshot.withLock { $0.playbackRestartPending }
        DispatchQueue.main.async {
          self.player.airPlayAudio.mpvCommandCompleted(code, replyUserdata: reply,
                                                       playbackRestartPending: restartPending)
        }
      }

    case MPV_EVENT_SET_PROPERTY_REPLY:
      let reply = event.pointee.reply_userdata
      if MPVController.UserData.isAirPlayAudioCommand(reply) {
        let code = event.pointee.error
        let restartPending = $airPlaySnapshot.withLock { $0.playbackRestartPending }
        DispatchQueue.main.async {
          self.player.airPlayAudio.mpvCommandCompleted(code, replyUserdata: reply,
                                                       playbackRestartPending: restartPending)
        }
      } else if reply == MPVController.UserData.preferenceOptionCommand, event.pointee.error < 0 {
        let error = String(cString: mpv_error_string(event.pointee.error))
        log("Asynchronous preference update failed: \(error)", level: .warning)
      }

    case MPV_EVENT_QUEUE_OVERFLOW:
      // The mpv event system uses an event queue of limited size. If events are not read quickly
      // enough the queue can overflow resulting in events being dropped. This event indicates the
      // ringbuffer overflowed and at least one event was dropped. IINA can recover from the loss of
      // some types of mpv events, but certain mpv events are critical. If a critical event is
      // discarded IINA will experience severe malfunctions. For this reason most of the work of
      // processing an event is dispatched to other queues so that MPVController can move on to
      // reading the next event. Snapshot polling and serialized AirPlay command replies both need
      // explicit recovery because either kind of response may have been dropped. If the
      // lifecycle hooks are using this busy queue as a fallback, retry the isolated client here;
      // AirPlay remains disabled until independent hook delivery is restored.
      log("Critical failure, mpv events lost, queue overflowed; recovering AirPlay requests",
          level: .error)
      retryDedicatedLifecycleHookClient()
      beginAirPlayEventQueueOverflowRecovery()

    default: break
      // let eventName = String(cString: mpv_event_name(eventId))
      // Utility.log("mpv event (unhandled): \(eventName)")
    }

    // This code is running in the com.colliderli.iina.controller dispatch queue. We must not run
    // plugins from a task in this queue. Accessing EventController data from a thread in this queue
    // results in data races that can cause a crash. See issue 3986.
    DispatchQueue.main.async { [self] in
      let eventName = "mpv.\(String(cString: mpv_event_name(eventId)))"
      player.events.emit(.init(eventName))
    }
  }

  private func handleAirPlaySnapshotReply(_ event: UnsafePointer<mpv_event>) -> Bool {
    let token = event.pointee.reply_userdata
    guard let (generation, propertyIndex) = Self.airPlaySnapshotTokenParts(token) else { return false }
    let isCurrentSample = $airPlaySnapshotRequests.withLock { state -> Bool in
      guard state.pendingTokens.remove(token) != nil else { return false }
      return state.generation == generation
    }
    // Consume stale private replies too, so they never fall through to generic/plugin dispatch.
    guard isCurrentSample else { return true }

    let property: mpv_event_property? = {
      guard event.pointee.error >= 0 else { return nil }
      let dataOpaquePtr = OpaquePointer(event.pointee.data)
      return UnsafePointer<mpv_event_property>(dataOpaquePtr)?.pointee
    }()
    $airPlaySnapshot.withLock { snapshot in
      switch propertyIndex {
      case 0:
        snapshot.timePosition = property.flatMap(doubleValue(from:))
        snapshot.timePositionSampledAt = ProcessInfo.processInfo.systemUptime
      case 1:
        snapshot.audioPTS = property.flatMap(doubleValue(from:))
      case 2:
        snapshot.pausedForCache = property.flatMap(flagValue(from:))
      case 3:
        snapshot.estimatedVideoFPS = property.flatMap(doubleValue(from:))
      case 4:
        snapshot.containerFPS = property.flatMap(doubleValue(from:))
      default:
        break
      }
    }
    return true
  }

  /// Recovers accepted asynchronous AirPlay commands whose reply events may have been dropped.
  /// Keep this wait off AppKit and the event-reader queue; the latter must continue draining events.
  private func recoverAirPlayAsyncRequestsAfterQueueOverflow() {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      let activeReplyToken = self.player.airPlayAudio.beginMPVEventQueueOverflowRecovery()
      self.airPlaySnapshotQueue.async { [weak self] in
        guard let self else { return }
        if !self.hasReceivedShutdownEvent, let mpv = self.mpv {
          // This API waits off-main until every accepted asynchronous request has produced its
          // reply event. Do not hold the call gate: the event reader must keep draining the queue.
          mpv_wait_async_requests(mpv)
        }
        self.queue.async { [weak self] in
          guard let self else { return }
          // The async barrier guarantees replies were emitted, not that the event reader has
          // delivered them to the bridge yet. Drain the event queue before treating one as lost.
          self.readEventsOnQueue {
            // The overflow may have discarded the ao property-change event. Re-read the actual
            // value after the accepted async requests and their replies have drained, before the
            // bridge resumes and makes another route decision.
            self.airPlaySnapshotQueue.async { [weak self] in
              guard let self else { return }
              self.airPlaySnapshotCallLock.lock()
              let sampleState = self.$airPlaySnapshot.withLock { snapshot in
                (generation: snapshot.audioOutputGeneration,
                 canPublish: snapshot.audioOutputChangesInFlight == 0,
                 speedGeneration: snapshot.speedObservationGeneration,
                 audioDelayGeneration: snapshot.audioDelayObservationGeneration)
              }
              let audioOutput: String?
              let speed: Double?
              let audioDelay: Double?
              if !self.hasReceivedShutdownEvent, self.mpv != nil {
                audioOutput = self.getString(MPVOption.Audio.ao)
                speed = self.getDoubleIfAvailable(MPVOption.PlaybackControl.speed)
                audioDelay = self.getDoubleIfAvailable(MPVOption.Audio.audioDelay)
              } else {
                audioOutput = nil
                speed = nil
                audioDelay = nil
              }
              self.airPlaySnapshotCallLock.unlock()

              DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                var recoveredAudioOutputObservation: (value: String, generation: UInt64)?
                var recoveredSpeed: Double?
                var recoveredAudioDelay: Double?
                if !self.hasReceivedShutdownEvent {
                  self.$airPlaySnapshot.withLock { snapshot in
                    // An observed ao event after this sample is newer than the queried value.
                    if sampleState.canPublish,
                       snapshot.audioOutputGeneration == sampleState.generation,
                       snapshot.audioOutputChangesInFlight == 0 {
                      if let audioOutput {
                        // Reconcile raw async AO intent here too: MPV may have dropped the property
                        // event that would otherwise confirm the pending request.
                        self.observeAudioOutput(audioOutput, in: &snapshot)
                      }
                      // mpv_wait_async_requests() has settled every reply-bearing selector, even
                      // when overflow dropped one or more replies. One final sample resolves the
                      // entire pending selector batch.
                      self.resolveRawAudioOutputCommandsFromSample(
                        audioOutput, assumeCommandsCompleted: true, in: &snapshot)
                      if let audioOutput {
                        recoveredAudioOutputObservation =
                          (audioOutput, snapshot.audioOutputObservedGeneration)
                      }
                    }
                    // Property-change notifications can be dropped by the same overflow. These
                    // post-barrier readbacks restore timing values used to validate bridge
                    // releases, unless a newer observed event has already arrived.
                    if snapshot.speedObservationGeneration == sampleState.speedGeneration,
                       let speed {
                      snapshot.speed = speed
                      recoveredSpeed = speed
                    }
                    if snapshot.audioDelayObservationGeneration == sampleState.audioDelayGeneration,
                       let audioDelay {
                      snapshot.audioDelay = audioDelay
                      recoveredAudioDelay = audioDelay
                    }
                  }
                }
                self.$airPlaySnapshotRequests.withLock { $0.isRecoveringFromQueueOverflow = false }
                // The shutdown path clears the bridge command queue after draining this reader.
                guard !self.hasReceivedShutdownEvent else { return }
                if let recoveredSpeed { self.handleSpeedPropertyValue(recoveredSpeed) }
                if let recoveredAudioDelay {
                  self.handleAudioDelayPropertyValue(recoveredAudioDelay)
                }
                self.player.airPlayAudio.finishMPVEventQueueOverflowRecovery(
                  for: activeReplyToken
                )
                if let recoveredAudioOutputObservation {
                  self.player.airPlayAudio.audioOutputObservationChanged(
                    recoveredAudioOutputObservation.value,
                    generation: recoveredAudioOutputObservation.generation)
                } else {
                  self.player.airPlayAudio.playbackSnapshotChanged()
                }
                self.requestAirPlayPlaybackSnapshot()
              }
            }
          }
        }
      }
    }
  }

  private static func airPlaySnapshotToken(_ generation: UInt64, propertyIndex: Int) -> UInt64 {
    UserData.airPlaySnapshotBase &+ (generation << 3) &+ UInt64(propertyIndex)
  }

  private static func airPlaySnapshotTokenParts(_ token: UInt64) -> (UInt64, Int)? {
    guard token >= UserData.airPlaySnapshotBase else { return nil }
    let offset = token - UserData.airPlaySnapshotBase
    let propertyIndex = Int(offset & 0b111)
    guard propertyIndex < 5 else { return nil }
    return (offset >> 3, propertyIndex)
  }

  // MARK: - Property listeners

  /// Applies an event-fed or overflow-recovered speed value on the main thread.
  private func handleSpeedPropertyValue(_ speed: Double) {
    let isInternalWrite = player.airPlayAudio.consumeInternalSpeed(speed)
    if player.airPlayAudio.hasPendingUserSpeedTarget(speed) {
      let osdMode = player.airPlayAudio.userSpeedOSDMode(for: speed)
      player.speedChanged(speed, osdMode: osdMode)
      player.airPlayAudio.userSpeedChanged(speed)
      return
    }
    guard !isInternalWrite else { return }
    let osdMode = player.airPlayAudio.userSpeedOSDMode(for: speed)
    player.speedChanged(speed, osdMode: osdMode)
    player.airPlayAudio.userSpeedChanged(speed)
  }

  /// Applies an event-fed or overflow-recovered audio-delay value on the main thread.
  private func handleAudioDelayPropertyValue(_ value: Double) {
    guard let delay = player.airPlayAudio.userAudioDelay(fromMPV: value) else { return }
    let osdMode = player.airPlayAudio.userAudioDelayChanged(delay)
    player.info.audioDelay = delay
    switch osdMode {
    case .none:
      break
    case .bar:
      player.sendOSD(.audioDelayBarOnly(delay))
    case .message:
      player.sendOSD(.audioDelayMessage(delay))
    case .automatic:
      player.sendOSD(.audioDelay(delay))
    case .messageAndBar:
      player.sendOSD(.audioDelay(delay))
    }
    player.postNotification(.iinaAudioDelayChanged)
  }

  private func handlePropertyChange(_ name: String, _ property: mpv_event_property) {
    var observedAudioOutput: (value: String?, generation: UInt64)?
    $airPlaySnapshot.withLock { snapshot in
      switch name {
      case MPVOption.Audio.ao:
        self.observeAudioOutput(stringValue(from: property), in: &snapshot)
        observedAudioOutput = (snapshot.audioOutput, snapshot.audioOutputObservedGeneration)
      case MPVOption.PlaybackControl.rebaseStartTime:
        snapshot.rebaseStartTime = flagValue(from: property)
      case MPVOption.PlaybackControl.pause:
        snapshot.isPaused = flagValue(from: property)
      case MPVProperty.pausedForCache:
        snapshot.pausedForCache = flagValue(from: property)
      case MPVProperty.timePos:
        snapshot.timePosition = doubleValue(from: property)
        snapshot.timePositionSampledAt = ProcessInfo.processInfo.systemUptime
      case MPVProperty.audioPts:
        snapshot.audioPTS = doubleValue(from: property)
      case MPVProperty.duration:
        snapshot.duration = doubleValue(from: property)
      case MPVProperty.demuxerStartTime:
        snapshot.demuxerStartTime = doubleValue(from: property)
      case MPVProperty.streamOpenFilename:
        snapshot.streamOpenFilename = stringValue(from: property)
      case MPVProperty.estimatedVfFps:
        snapshot.estimatedVideoFPS = doubleValue(from: property)
      case MPVProperty.containerFps:
        snapshot.containerFPS = doubleValue(from: property)
      case MPVOption.PlaybackControl.speed:
        snapshot.speed = doubleValue(from: property)
        snapshot.speedObservationGeneration &+= 1
      case MPVOption.Audio.audioDelay:
        snapshot.audioDelay = doubleValue(from: property)
        snapshot.audioDelayObservationGeneration &+= 1
      default:
        break
      }
    }

    switch name {
    case MPVOption.Audio.ao:
      if let observedAudioOutput {
        DispatchQueue.main.async {
          self.player.airPlayAudio.audioOutputObservationChanged(
            observedAudioOutput.value, generation: observedAudioOutput.generation)
        }
      }
      scheduleRawAudioOutputCommandReconciliation()
    case MPVOption.PlaybackControl.rebaseStartTime,
         MPVProperty.duration, MPVProperty.demuxerStartTime, MPVProperty.streamOpenFilename:
      DispatchQueue.main.async { self.player.airPlayAudio.playbackSnapshotChanged() }
    default:
      break
    }

    switch name {

    case MPVProperty.audioDeviceList:
      DispatchQueue.main.async { self.player.audioDeviceListChanged() }

    case MPVProperty.videoParams:
      DispatchQueue.main.async { self.player.postNotification(.iinaVideoParamsChanged) }

    case MPVProperty.videoParamsRotate:
      guard let rotation = UnsafePointer<Int>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(MPVProperty.videoParamsRotate, property.format)
        break
      }
      DispatchQueue.main.async { self.player.mainWindow.rotation = rotation }

    case MPVProperty.videoParamsPrimaries:
      fallthrough;

    case MPVProperty.videoParamsGamma:
      DispatchQueue.main.async { self.player.refreshEdrMode() }

    case MPVOption.TrackSelection.vid:
      guard let id = UnsafePointer<Int64>(OpaquePointer(property.data))?.pointee else { break }
      DispatchQueue.main.async { self.player.vidChanged(Int(id)) }

    case MPVOption.TrackSelection.aid:
      guard let id = UnsafePointer<Int64>(OpaquePointer(property.data))?.pointee else { break }
      DispatchQueue.main.async { self.player.aidChanged(Int(id)) }

    case MPVOption.TrackSelection.sid:
      guard let id = UnsafePointer<Int64>(OpaquePointer(property.data))?.pointee else { break }
      DispatchQueue.main.async { self.player.sidChanged(Int(id)) }

    case MPVOption.Subtitles.secondarySid:
      guard let id = UnsafePointer<Int64>(OpaquePointer(property.data))?.pointee else { break }
      DispatchQueue.main.async { self.player.secondarySidChanged(Int(id)) }

    case MPVOption.PlaybackControl.pause:
      guard let paused = flagValue(from: property) else {
        logPropertyValueError(MPVOption.PlaybackControl.pause, property.format)
        break
      }
      DispatchQueue.main.async { self.player.pauseChanged(paused) }

    case MPVProperty.chapter:
      DispatchQueue.main.async { self.player.chapterChanged() }

    case MPVOption.PlaybackControl.speed:
      guard let speed = UnsafePointer<Double>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(MPVOption.PlaybackControl.speed, property.format)
        break
      }
      DispatchQueue.main.async { self.handleSpeedPropertyValue(speed) }

    case MPVOption.PlaybackControl.loopPlaylist, MPVOption.PlaybackControl.loopFile:
      DispatchQueue.main.async { [self] in
        guard player.info.state.loaded else { return }
        let loopMode = player.getLoopMode()
        switch loopMode {
        case .file:
          player.sendOSD(.fileLoop)
        case .playlist:
          player.sendOSD(.playlistLoop)
        default:
          player.sendOSD(.noLoop)
        }
        player.postNotification(.iinaLoopStatusChanged)
      }

    case MPVOption.Video.deinterlace:
      guard let data = flagValue(from: property) else {
        logPropertyValueError(MPVOption.Video.deinterlace, property.format)
        break
      }
      DispatchQueue.main.async { [self] in
        // this property will fire a change event at file start
        if player.info.deinterlace != data {
          player.info.deinterlace = data
          player.sendOSD(.deinterlace(data))
        }
        player.postNotification(.iinaDeinterlaceChanged)
      }

    case MPVOption.Video.hwdec:
      guard let data = stringValue(from: property) else {
        logPropertyValueError(MPVOption.Video.hwdec, property.format)
        break
      }
      DispatchQueue.main.async { [self] in
        if player.info.hwdec != data {
          player.info.hwdec = data
          player.sendOSD(.hwdec(player.info.hwdecEnabled))
        }
        player.postNotification(.iinaHwdecChanged)
      }

    case MPVOption.Video.videoRotate:
      guard let data = UnsafePointer<Int64>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(MPVOption.Video.videoRotate, property.format)
        break
      }
      let intData = Int(data)
      DispatchQueue.main.async { self.player.info.rotation = intData }

    case MPVOption.Audio.mute:
      guard let data = flagValue(from: property) else {
        logPropertyValueError(MPVOption.Audio.mute, property.format)
        break
      }
      DispatchQueue.main.async { [self] in
        player.info.isMuted = data
        player.airPlayAudio.volumeChanged()
        player.syncUI(.volume)
        player.sendOSD(data ? OSDMessage.mute : OSDMessage.unMute)
      }

    case MPVOption.Audio.volume:
      guard let data = UnsafePointer<Double>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(MPVOption.Audio.volume, property.format)
        break
      }
      DispatchQueue.main.async { [self] in
        player.info.volume = data
        player.airPlayAudio.volumeChanged()
        player.syncUI(.volume)
        player.sendOSD(.volume(data))
      }

    case MPVOption.Audio.audioDelay:
      guard let data = UnsafePointer<Double>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(MPVOption.Audio.audioDelay, property.format)
        break
      }
      DispatchQueue.main.async { self.handleAudioDelayPropertyValue(data) }

    case MPVOption.Subtitles.subVisibility:
      if let visible = flagValue(from: property) {
        DispatchQueue.main.async {
          self.player.subVisibilityChanged(visible)
        }
      }

    case MPVOption.Subtitles.secondarySubVisibility:
      if let visible = flagValue(from: property) {
        DispatchQueue.main.async {
          self.player.secondSubVisibilityChanged(visible)
        }
      }

    case MPVOption.Subtitles.secondarySubDelay:
      fallthrough
    case MPVOption.Subtitles.subDelay:
      guard let data = UnsafePointer<Double>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(name, property.format)
        break
      }
      guard name == MPVOption.Subtitles.subDelay else {
        DispatchQueue.main.async { self.player.secondarySubDelayChanged(data) }
        break
      }
      DispatchQueue.main.async { self.player.subDelayChanged(data) }

    case MPVOption.Subtitles.subScale:
      guard let data = UnsafePointer<Double>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(MPVOption.Subtitles.subScale, property.format)
        break
      }
      DispatchQueue.main.async { self.player.subScaleChanged(data) }

    case MPVOption.Subtitles.secondarySubPos:
      fallthrough
    case MPVOption.Subtitles.subPos:
      guard let data = UnsafePointer<Double>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(name, property.format)
        break
      }
      if name == MPVOption.Subtitles.subPos {
        DispatchQueue.main.async { self.player.subPosChanged(data) }
      } else {
        DispatchQueue.main.async { self.player.secondarySubPosChanged(data) }
      }

    case MPVOption.Equalizer.contrast:
      guard let data = UnsafePointer<Int64>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(MPVOption.Equalizer.contrast, property.format)
        break
      }
      let intData = Int(data)
      DispatchQueue.main.async { [self] in
        player.info.contrast = intData
        player.sendOSD(.contrast(intData))
        player.postNotification(.iinaVideoEqualizerChanged)
      }

    case MPVOption.Equalizer.hue:
      guard let data = UnsafePointer<Int64>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(MPVOption.Equalizer.hue, property.format)
        break
      }
      let intData = Int(data)
      DispatchQueue.main.async { [self] in
        player.info.hue = intData
        player.sendOSD(.hue(intData))
        player.postNotification(.iinaVideoEqualizerChanged)
      }

    case MPVOption.Equalizer.brightness:
      guard let data = UnsafePointer<Int64>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(MPVOption.Equalizer.brightness, property.format)
        break
      }
      let intData = Int(data)
      DispatchQueue.main.async { [self] in
        player.info.brightness = intData
        player.sendOSD(.brightness(intData))
        player.postNotification(.iinaVideoEqualizerChanged)
      }

    case MPVOption.Equalizer.gamma:
      guard let data = UnsafePointer<Int64>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(MPVOption.Equalizer.gamma, property.format)
        break
      }
      let intData = Int(data)
      DispatchQueue.main.async { [self] in
        player.info.gamma = intData
        player.sendOSD(.gamma(intData))
        player.postNotification(.iinaVideoEqualizerChanged)
      }

    case MPVOption.Equalizer.saturation:
      guard let data = UnsafePointer<Int64>(OpaquePointer(property.data))?.pointee else {
        logPropertyValueError(MPVOption.Equalizer.saturation, property.format)
        break
      }
      let intData = Int(data)
      DispatchQueue.main.async { [self] in
        player.info.saturation = intData
        player.sendOSD(.saturation(intData))
        player.postNotification(.iinaVideoEqualizerChanged)
      }

    // following properties may change before file loaded

    case MPVProperty.playlistCount:
      DispatchQueue.main.async { self.player.postNotification(.iinaPlaylistChanged) }

    case MPVProperty.playlistCurrentPos, MPVProperty.playlistPlayingPos:
      DispatchQueue.main.async { self.player.playlistPlaybackStatusMayHaveChanged() }

    case MPVProperty.trackList:
      // Parse while mpv's event data is alive. Querying track-list again on the main thread can
      // deadlock with mpv's file-loading hooks and leave the player window unresponsive.
      guard property.format == MPV_FORMAT_NODE, let data = property.data,
            let tracks = (try? MPVNode.parse(data.assumingMemoryBound(to: mpv_node.self).pointee))
              as? [[String: Any]] else { break }
      DispatchQueue.main.async { self.player.trackListChanged(tracks) }

    case MPVProperty.vf:
      DispatchQueue.main.async { [self] in
        player.vfChanged()
      }

    case MPVProperty.af:
      DispatchQueue.main.async { self.player.afChanged() }

    case MPVOption.Window.fullscreen:
      DispatchQueue.main.async { self.player.fullscreenChanged() }

    case MPVOption.Window.ontop:
      DispatchQueue.main.async { self.player.ontopChanged() }

    case MPVOption.Window.windowScale:
      DispatchQueue.main.async { self.player.windowScaleChanged() }

    case MPVProperty.mediaTitle:
      DispatchQueue.main.async { self.player.mediaTitleChanged() }

    case MPVProperty.idleActive:
      guard let idleActive = flagValue(from: property) else {
        logPropertyValueError(MPVProperty.idleActive, property.format)
        break
      }
      guard idleActive else { break }
      DispatchQueue.main.async { self.player.idleActiveChanged() }

    case MPVProperty.currentAo:
      DispatchQueue.main.async { self.player.currentAoChanged() }

    default:
      // Utility.log("MPV property changed (unhandled): \(name)")
      break
    }

    // mpv owns property.data only until the next call to mpv_wait_event. Copy the primitive value
    // while still on the event queue; the main-queue plugin callback must not capture the C pointer.
    let eventData = copyPropertyValue(property)

    // This code is running in the com.colliderli.iina.controller dispatch queue. We must not run
    // plugins from a task in this queue. Accessing EventController data from a thread in this queue
    // results in data races that can cause a crash. See issue 3986.
    DispatchQueue.main.async { [self] in
      let eventName = EventController.Name("mpv.\(name).changed")
      if player.events.hasListener(for: eventName) {
        // FIXME: better convert to JSValue before passing to call()
        player.events.emit(eventName, data: eventData)
      }
    }
  }

  /// mpv represents `MPV_FORMAT_FLAG` as a C `int`, not a Swift `Bool`.
  private func flagValue(from property: mpv_event_property) -> Bool? {
    guard property.format == MPV_FORMAT_FLAG,
          let data = property.data else { return nil }
    return data.assumingMemoryBound(to: Int32.self).pointee != 0
  }

  private func doubleValue(from property: mpv_event_property) -> Double? {
    guard property.format == MPV_FORMAT_DOUBLE,
          let data = property.data else { return nil }
    let value = data.assumingMemoryBound(to: Double.self).pointee
    return value.isFinite ? value : nil
  }

  /// `MPV_FORMAT_STRING` stores a `char *` at `property.data` (so the event field is `char **`).
  private func stringValue(from property: mpv_event_property) -> String? {
    guard property.format == MPV_FORMAT_STRING,
          let data = property.data,
          let value = data.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee else { return nil }
    return String(cString: value)
  }

  /// Copy a supported property into Swift-owned storage before mpv advances its event queue.
  private func copyPropertyValue(_ property: mpv_event_property) -> Any {
    guard let data = property.data else { return 0 }
    switch property.format {
    case MPV_FORMAT_FLAG:
      return data.assumingMemoryBound(to: Int32.self).pointee != 0
    case MPV_FORMAT_INT64:
      return data.assumingMemoryBound(to: Int64.self).pointee
    case MPV_FORMAT_DOUBLE:
      return data.assumingMemoryBound(to: Double.self).pointee
    case MPV_FORMAT_STRING:
      guard let value = data.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee else { return 0 }
      return String(cString: value)
    default:
      return 0
    }
  }

  // MARK: - User Options

  private enum UserOptionType {
    case bool, int, float, string, color, other, asyncOther
  }

  private struct OptionObserverInfo {
    typealias Transformer = (Preference.Key) -> String?

    var prefKey: Preference.Key
    var optionName: String
    var valueType: UserOptionType
    /** input a pref key and return the option value (as string) */
    var transformer: Transformer?

    init(_ prefKey: Preference.Key, _ optionName: String, _ valueType: UserOptionType, _ transformer: Transformer?) {
      self.prefKey = prefKey
      self.optionName = optionName
      self.valueType = valueType
      self.transformer = transformer
    }
  }

  private var optionObservers: [String: [OptionObserverInfo]] = [:]

  private func setOptionFlag(_ name: String, _ flag: Bool, level: Logger.Level = .debug,
                             verboseIfDefault: Bool = false) -> Int32 {
    let value = flag ? yes_str : no_str
    return setOptionString(name, value, level: level, verboseIfDefault: verboseIfDefault)
  }

  private func setOptionFloat(_ name: String, _ value: Float, level: Logger.Level = .debug,
                              verboseIfDefault: Bool = false) -> Int32 {
    let levelToUse: Logger.Level = {
      guard verboseIfDefault, let defaultValue = MPVOptionDefaults.shared.getDouble(name),
            abs(Double(value).distance(to: defaultValue)) <= Double.leastNonzeroMagnitude else {
        return level
      }
      return .verbose
    }()
    log("Set option: \(name)=\(value)", level: levelToUse)
    var data = Double(value)
    return mpv_set_option(mpv, name, MPV_FORMAT_DOUBLE, &data)
  }

  private func setOptionInt(_ name: String, _ value: Int, level: Logger.Level = .debug,
                            verboseIfDefault: Bool = false) -> Int32 {
    let levelToUse: Logger.Level = verboseIfDefault &&
      MPVOptionDefaults.shared.getInt(name) == value ? .verbose  : level
    log("Set option: \(name)=\(value)", level: levelToUse)
    var data = Int64(value)
    return mpv_set_option(mpv, name, MPV_FORMAT_INT64, &data)
  }

  @discardableResult
  private func setOptionString(_ name: String, _ value: String, level: Logger.Level = .debug,
                               verboseIfDefault: Bool = false) -> Int32 {
    let levelToUse: Logger.Level = verboseIfDefault &&
      MPVOptionDefaults.shared.getString(name) == value ? .verbose  : level
    log("Set option: \(name)=\(value)", level: levelToUse)
    return mpv_set_option_string(mpv, name, value)
  }

  private func setOptionalOptionColor(_ name: String, _ value: String?,
                                       level: Logger.Level = .debug,
                                       verboseIfDefault: Bool = false) -> Int32 {
    guard let value else { return 0 }
    let levelToUse: Logger.Level = {
      // The default value for options of type color is currently returned by mpv in the alternative
      // string format that specifies component values in hex. Must convert to the form that uses
      // floating point to be able to compare the strings.
      guard verboseIfDefault, let defaultValue = MPVOptionDefaults.shared.getString(name),
            hexColorToFloat(defaultValue) == value else {
        return level
      }
      return .verbose
    }()
    return setOptionString(name, value, level: levelToUse)
  }

  private func setOptionalOptionString(_ name: String, _ value: String?, level: Logger.Level = .debug,
                                       verboseIfDefault: Bool = false) -> Int32 {
    guard let value else { return 0 }
    return setOptionString(name, value, level: level, verboseIfDefault: verboseIfDefault)
  }

  /// Apply language and subtitle-count preferences after mpv has loaded its config files.
  private func applyPreferredTrackOptions() {
    let options: [(String, String)] = [
      (MPVOption.TrackSelection.alang, preferredTrackLanguage(for: .audioLanguage)),
      (MPVOption.TrackSelection.slang, preferredTrackLanguage(for: .subLang)),
      (MPVOption.Subtitles.secondarySid,
       Preference.bool(for: .showSecondSubtitleTrack) ? "auto" : "no"),
    ]
    for (name, value) in options where !userOptionsContains(name) {
      chkErr(setString(name, value, level: .verbose))
    }
  }

  private func preferredTrackLanguage(for key: Preference.Key) -> String {
    guard Preference.bool(for: .autoSelectPreferredTrackLanguages) else { return "" }
    return SubtitleLanguagePreference.preferredTrackTags(from: Preference.string(for: key))
      .joined(separator: ",")
  }

  /// Set the given mpv option to the value of the given IINA setting.
  ///
  /// To reduce the amount of logging that occurs when `MPVController` initializes a mpv core this method provides a
  /// `verboseIfDefault` parameter. If this parameter is set to `true` then the value to set the mpv option to is compared to the
  /// default value for the mpv option and if the values match then the value of the `level` parameter will be ignored and the
  /// message will be logged using the `verbose` level.
  /// - Parameters:
  ///   - key: Key for the IINA setting.
  ///   - type: Type of the value of the mpv option.
  ///   - name: Name of the mpv option.
  ///   - sync: Whether to add an observer for the IINA setting that updates the mpv option when the IINA setting changes.
  ///   - level: Log level to use when logging the setting of the option.
  ///   - verboseIfDefault: Whether to use log level `verbose` if the value matches the default for the mpv option.
  ///   - transformer: Optional transformer that changes the IINA setting value to be usable as the mpv option value.
  private func setUserOption(_ key: Preference.Key, type: UserOptionType, forName name: String,
                             sync: Bool = true, level: Logger.Level = .debug,
                             verboseIfDefault: Bool = false,
                             transformer: OptionObserverInfo.Transformer? = nil) {
    var code: Int32 = 0

    let keyRawValue = key.rawValue

    switch type {
    case .int:
      code = setOptionInt(name, Preference.integer(for: key), level: level,
                          verboseIfDefault: verboseIfDefault)

    case .float:
      code = setOptionFloat(name, Preference.float(for: key), level: level,
                            verboseIfDefault: verboseIfDefault)

    case .bool:
      code = setOptionFlag(name, Preference.bool(for: key), level: level,
                           verboseIfDefault: verboseIfDefault)

    case .string:
      code = setOptionalOptionString(name, Preference.string(for: key), level: level,
                                     verboseIfDefault: verboseIfDefault)

    case .color:
      let value = Preference.string(for: key)
      code = setOptionalOptionColor(name, value, level: level, verboseIfDefault: verboseIfDefault)
      // Random error here (perhaps a Swift or mpv one), so set it twice
      // 「没有什么是 set 不了的；如果有，那就 set 两次」
      if code < 0 {
        code = setOptionalOptionColor(name, value, level: level, verboseIfDefault: verboseIfDefault)
      }

    case .other, .asyncOther:
      guard let tr = transformer else {
        log("setUserOption: no transformer!", level: .error)
        return
      }
      if let value = tr(key) {
        code = setOptionString(name, value, level: level, verboseIfDefault: verboseIfDefault)
      } else {
        code = 0
      }
    }

    if code < 0 {
      Utility.showAlert("mpv_error", arguments: [String(cString: mpv_error_string(code)), "\(code)", name],
                        disableMenus: true)
    }

    if sync {
      UserDefaults.standard.addObserver(self, forKeyPath: keyRawValue, options: [.new, .old], context: nil)
      if optionObservers[keyRawValue] == nil {
        optionObservers[keyRawValue] = []
      }
      optionObservers[keyRawValue]!.append(OptionObserverInfo(key, name, type, transformer))
    }
  }

  override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey : Any]?, context: UnsafeMutableRawPointer?) {
    guard !(change?[NSKeyValueChangeKey.oldKey] is NSNull) else { return }

    guard let keyPath else { return }
    guard let infos = optionObservers[keyPath] else { return }

    for info in infos {
      switch info.valueType {
      case .int:
        let value = Preference.integer(for: info.prefKey)
        setInt(info.optionName, value)

      case .float:
        let value = Preference.float(for: info.prefKey)
        setDouble(info.optionName, Double(value))

      case .bool:
        let value = Preference.bool(for: info.prefKey)
        setFlag(info.optionName, value)

      case .string:
        if let value = Preference.string(for: info.prefKey) {
          setString(info.optionName, value)
        }

      case .color:
        if let value = Preference.string(for: info.prefKey) {
          setString(info.optionName, value)
        }

      case .other:
        guard let tr = info.transformer else {
          log("setUserOption: no transformer!", level: .error)
          return
        }
        if let value = tr(info.prefKey) {
          setString(info.optionName, value)
        }

      case .asyncOther:
        guard let tr = info.transformer else {
          log("setUserOption: no transformer!", level: .error)
          return
        }
        if let value = tr(info.prefKey) {
          let result = setStringAsync(info.optionName, value,
                                      replyUserdata: UserData.preferenceOptionCommand,
                                      level: .verbose)
          if result < 0 {
            log("Could not queue asynchronous preference update for \(info.optionName): \(result)",
                level: .warning)
          }
        }
      }
    }
  }

  // MARK: - Utils

  /**
   Utility function for checking mpv api error
   */
  private func chkErr(_ status: Int32!) {
    guard status < 0 else { return }
    DispatchQueue.main.async {
      Logger.fatal("mpv API error: \"\(String(cString: mpv_error_string(status)))\", Return value: \(status!).")
    }
  }

  private func log(_ message: @autoclosure () -> String, level: Logger.Level = .debug) {
    Logger.log(message, level: level, subsystem: subsystem)
  }

  /// Log an error when a `mpv` property change event can't be processed because a property value could not be converted to the
  /// expected type.
  ///
  /// A [MPV_EVENT_PROPERTY_CHANGE](https://mpv.io/manual/stable/#command-interface-mpv-event-property-change)
  /// event contains the new value of the property. If that value could not be converted to the expected type then this method is called
  /// to log the problem.
  ///
  /// _However_ the situation is not that simple. The documentation for [mpv_observe_property](https://github.com/mpv-player/mpv/blob/023d02c9504e308ba5a295cd1846f2508b3dd9c2/libmpv/client.h#L1192-L1195)
  /// contains the following warning:
  ///
  /// "if a property is unavailable or retrieving it caused an error, `MPV_FORMAT_NONE` will be set in `mpv_event_property`, even
  /// if the format parameter was set to a different value. In this case, the `mpv_event_property.data` field is invalid"
  ///
  /// With mpv 0.35.0 we are receiving some property change events for the video-params/rotate property that do not contain the
  /// property value. This happens when the core starts before a file is loaded and when the core is stopping. At some point this needs
  /// to be investigated. For now we suppress logging an error for this known case.
  /// - Parameter property: Name of the property whose value changed.
  /// - Parameter format: Format of the value contained in the property change event.
  private func logPropertyValueError(_ property: String, _ format: mpv_format) {
    guard property != MPVProperty.videoParamsRotate || format != MPV_FORMAT_NONE else { return }
    log("""
      Value of property \(property) in the property change event could not be converted from
      \(format) to the expected type
      """, level: .error)
  }

  /// Convert the given mpv color string containing color components specified in hex to floating point.
  ///
  /// Normally color is specified in the form r/g/b, where each color component is specified as number in the range 0.0 to 1.0. It's also
  /// possible to specify the transparency by using r/g/b/a, where the alpha value 0 means fully transparent, and 1.0 means opaque.
  /// If the alpha component is not given, the color is 100% opaque. Alternatively, the color can be specified as a RGB hex triplet in the
  /// form #RRGGBB, where each 2-digit group expresses a color value in the range 0 (00) to 255 (FF). Alpha is given with #AARRGGBB.
  /// This method converts from the hex based alternative form to the floating point form.
  /// - Parameter color: Color with components specified in hex.
  /// - Returns: Color with components specified in floating point.
  private func hexColorToFloat(_ color: String) -> String {
    guard color.starts(with: "#"), color.count == 7 || color.count == 9 else {
      log("Invalid mpv hex color string: \(color)", level: .error)
      return color
    }
    var components: [String] = []
    for offset in stride(from: 1, to: color.count, by: 2) {
      let range = color.index(color.startIndex, offsetBy: offset)...color.index(color.startIndex, offsetBy: offset + 1)
      let value = Double(Int(color[range], radix: 16)!)
      components.append(String(value / 255))
    }
    guard components.count == 4 else {
      return components.joined(separator: "/")
    }
    // The alpha component comes first in the hex based form, last in the floating point form.
    let alpha = components[0]
    components.remove(at: 0)
    return "\(components.joined(separator: "/"))/\(alpha)"
  }

  /// Searches the list of user configured `mpv` options and returns `true` if the given option is present.
  /// - Parameter option: Option to look for.
  /// - Returns: `true` if the `mpv` option is found, `false` otherwise.
  private func userOptionsContains(_ option: String) -> Bool {
    guard Preference.bool(for: .enableAdvancedSettings),
          let userOptions = Preference.value(for: .userOptions) as? [[String]] else { return false }
    return userOptions.contains { $0[0] == option }
  }
}

fileprivate func mpvGetOpenGLFunc(_ ctx: UnsafeMutableRawPointer?, _ name: UnsafePointer<Int8>?) -> UnsafeMutableRawPointer? {
  let symbolName: CFString = CFStringCreateWithCString(kCFAllocatorDefault, name, kCFStringEncodingASCII);
  guard let addr = CFBundleGetFunctionPointerForName(CFBundleGetBundleWithIdentifier(CFStringCreateCopy(kCFAllocatorDefault, "com.apple.opengl" as CFString)), symbolName) else {
    Logger.fatal("Cannot get OpenGL function pointer!")
  }
  return addr
}

fileprivate func mpvUpdateCallback(_ ctx: UnsafeMutableRawPointer?) {
  let layer = bridge(ptr: ctx!) as ViewLayer
  layer.update()
}
