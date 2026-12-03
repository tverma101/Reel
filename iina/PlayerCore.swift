//
//  PlayerCore.swift
//  iina
//
//  Created by lhc on 8/7/16.
//  Copyright © 2016 lhc. All rights reserved.
//

import Cocoa

final class PluginUnloadPermit {
  private let lock = NSLock()
  private var releaseHandler: ((Bool) -> Void)?

  init(releaseHandler: @escaping (Bool) -> Void) {
    self.releaseHandler = releaseHandler
  }

  func release(reloadDeferredContexts: Bool = true) {
    lock.lock()
    let handler = releaseHandler
    releaseHandler = nil
    lock.unlock()
    handler?(reloadDeferredContexts)
  }

  deinit {
    release()
  }
}

class PlayerCore: NSObject {

  /// A queued AirPlay serve can remain cancellable for 20 seconds. Keep its JS context alive
  /// asynchronously long enough for that finite helper stop window plus process teardown.
  private static let unexpectedMPVAirPlayStopTimeout: TimeInterval = 40

  /// Minimum value to set a mpv loop point to.
  ///
  /// Setting a loop point to zero disables looping, so when loop points are being adjusted IINA must insure the mpv property is not
  /// set to zero. However using `Double.leastNonzeroMagnitude` as the minimum value did not work because mpv truncates
  /// the value when storing the A-B loop points in the watch later file. As a result the state of the A-B loop feature is not properly
  /// restored when the movies is played again. Using the following value as the minimum for loop points avoids this issue.
  static private let minLoopPointTime = 0.000001

  // MARK: - Multiple instances

  static let first: PlayerCore = createPlayerCore()

  static private weak var _lastActive: PlayerCore?

  /// - Important: Code referencing this property **must** be run on the main thread as getting the value of this property _may_
  ///              result in a reference the `active` property and that requires use of the main thread.
  static var lastActive: PlayerCore {
    get {
      return _lastActive ?? active
    }
    set {
      _lastActive = newValue
    }
  }

  /// - Important: Code referencing this property **must** be run on the main thread because it references
  ///              [NSApplication.mainWindow`](https://developer.apple.com/documentation/appkit/nsapplication/1428723-mainwindow)
  static var active: PlayerCore {
    if let wc = NSApp.mainWindow?.windowController as? PlayerWindowController {
      return wc.player
    } else {
      return first
    }
  }

  static var newPlayerCore: PlayerCore {
    return findIdlePlayerCore() ?? createPlayerCore()
  }

  static var activeOrNew: PlayerCore {
    if playerCores.isEmpty {
      return first
    }
    if Preference.bool(for: .alwaysOpenInNewWindow) {
      return newPlayerCore
    } else {
      return active
    }
  }

  static var nonIdle: [PlayerCore] {
    return playerCores.filter { $0.info.state != .idle }
  }

  static var playerCores: [PlayerCore] = []
  static private var playerCoreCounter = 0
  private static let pluginLifecycleCores = NSHashTable<PlayerCore>.weakObjects()
  private static let pluginLifecycleCoresLock = NSLock()
  private static var pluginUnloadOperations = Set<String>()
  private static var deferredPluginLoads: [String: Set<ObjectIdentifier>] = [:]

  private var isPluginRuntimeUnavailable: Bool {
    info.state == .shuttingDown || info.state == .shutDown
  }

  private static var pluginLifecycleCoresSnapshot: [PlayerCore] {
    pluginLifecycleCoresLock.lock()
    defer { pluginLifecycleCoresLock.unlock() }
    return pluginLifecycleCores.allObjects
  }

  private static func finishPluginUnloadOperation(_ identifier: String,
                                                  reloadDeferredContexts: Bool = true) {
    _ = pluginUnloadOperations.remove(identifier)
    let deferred = deferredPluginLoads.removeValue(forKey: identifier) ?? []
    guard reloadDeferredContexts else { return }
    guard let plugin = JavascriptPlugin.plugins.first(where: { $0.identifier == identifier }),
          plugin.enabled else { return }
    for player in pluginLifecycleCoresSnapshot where deferred.contains(ObjectIdentifier(player)) &&
        player.info.state != .shuttingDown && player.info.state != .shutDown &&
        player.pluginMap[identifier] == nil {
      player.reloadPlugin(plugin)
    }
  }

  static func hasLivePluginContext(identifier: String) -> Bool {
    retireShutDownPluginContexts(identifier: identifier)
    return pluginLifecycleCoresSnapshot.contains {
      $0.info.state != .shutDown && $0.pluginMap[identifier] != nil
    }
  }

  private static func retireShutDownPluginContexts(identifier: String) {
    for player in pluginLifecycleCoresSnapshot
    where player.info.state == .shutDown && player.pluginMap[identifier] != nil {
      player.retirePluginInstancesAfterMPVShutdown()
    }
  }

  static func hasAnyPluginContext(identifier: String) -> Bool {
    pluginLifecycleCoresSnapshot.contains { $0.pluginMap[identifier] != nil }
  }

  private enum PluginUnloadError: LocalizedError {
    case operationInProgress
    case timedOut

    var errorDescription: String? {
      switch self {
      case .operationInProgress:
        return "Another AirPlay plugin change is already in progress"
      case .timedOut:
        return "Timed out waiting for AirPlay to stop. The plugin remains loaded so you can retry."
      }
    }
  }

  /// Reserves the target plugin for an unload-sensitive mutation, then waits for every loaded
  /// PlayerCore JavaScript context to confirm its asynchronous unload listeners. The returned
  /// permit must be released after the caller commits or abandons its mutation.
  static func acquirePluginUnloadPermit(identifier: String,
                                        timeout: TimeInterval = 45,
                                        completion: @escaping (Result<PluginUnloadPermit, Error>) -> Void) {
    let begin = {
      guard !AppDelegate.shared.isApplicationTerminating else {
        completion(.failure(PluginOperationCancellationError.applicationTerminating))
        return
      }
      guard !pluginUnloadOperations.contains(identifier) else {
        completion(.failure(PluginUnloadError.operationInProgress))
        return
      }
      pluginUnloadOperations.insert(identifier)

      let finishOnce = EventPromiseCompletionOnce { result in
        switch result {
        case .success:
          let permit = PluginUnloadPermit { reloadDeferredContexts in
            let release: (Bool) -> Void = { reloadDeferredContexts in
              finishPluginUnloadOperation(identifier,
                                          reloadDeferredContexts: reloadDeferredContexts)
            }
            if Thread.isMainThread {
              release(reloadDeferredContexts)
            } else {
              DispatchQueue.main.async { release(reloadDeferredContexts) }
            }
          }
          completion(.success(permit))
        case .failure(let error):
          finishPluginUnloadOperation(identifier,
                                      reloadDeferredContexts: !AppDelegate.shared.isApplicationTerminating)
          completion(.failure(error))
        }
      }

      var didFinish = false
      var timeoutWork: DispatchWorkItem!
      var runNextBatch: (() -> Void)?
      let finishOperation: (Result<Void, Error>) -> Void = { result in
        guard !didFinish else { return }
        didFinish = true
        timeoutWork.cancel()
        // The timeout block retains finishOperation, which captures this local.
        // Clear the item here so a successful unload does not leave that cycle alive.
        timeoutWork = nil
        runNextBatch = nil
        finishOnce.finish(result)
      }
      timeoutWork = DispatchWorkItem {
        finishOperation(.failure(PluginUnloadError.timedOut))
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: timeoutWork)

      var coveredContexts = Set<ObjectIdentifier>()
      runNextBatch = {
        guard !didFinish else { return }
        guard !AppDelegate.shared.isApplicationTerminating else {
          finishOperation(.failure(PluginOperationCancellationError.applicationTerminating))
          runNextBatch = nil
          return
        }
        // mpv-initiated shutdown can leave a PluginInstance retained in pluginMap. Retire it
        // without JS or mpv calls. A shutting-down core cannot acknowledge a stop safely, so do
        // not wait for it to become unreachable and accidentally treat that as proof.
        retireShutDownPluginContexts(identifier: identifier)
        let loadedCores = pluginLifecycleCoresSnapshot.filter {
          $0.pluginMap[identifier] != nil
        }
        if loadedCores.contains(where: { $0.info.state == .shuttingDown }) {
          finishOperation(.failure(EventController.AsyncEventError.playerUnavailable(identifier)))
          return
        }
        let loadedContexts = loadedCores.filter { $0.info.state != .shutDown }
        let contexts = loadedContexts.filter { !coveredContexts.contains(ObjectIdentifier($0)) }
        guard !contexts.isEmpty else {
          finishOperation(.success(()))
          runNextBatch = nil
          return
        }
        coveredContexts.formUnion(contexts.map(ObjectIdentifier.init))

        let barrier = EventPromiseBarrier(count: contexts.count) { result in
          DispatchQueue.main.async {
            guard !didFinish else { return }
            if case .failure = result {
              finishOperation(result)
              runNextBatch = nil
            } else {
              runNextBatch?()
            }
          }
        }
        for player in contexts {
          player.events.emitAndWaitForPluginPromises(.pluginWillUnload,
                                                     pluginIdentifier: identifier,
                                                     data: [identifier]) { result in
            barrier.receive(result)
          }
        }
      }
      runNextBatch?()
    }

    if Thread.isMainThread {
      begin()
    } else {
      DispatchQueue.main.async(execute: begin)
    }
  }

  static private func findIdlePlayerCore() -> PlayerCore? {
    playerCores.first { $0.info.state == .idle && !$0.backgroundTaskInUse }
  }

  static private func createPlayerCore() -> PlayerCore {
    let pc = PlayerCore()
    pc.label = "\(playerCoreCounter)"
    playerCores.append(pc)
    pc.startMPV()
    pc.loadPlugins()
    playerCoreCounter += 1
    return pc
  }

  /// Similar to `activeOrNew`, but supports inverting the action
  static func activeOrNewForMenuAction(isAlternative: Bool) -> PlayerCore {
    // since it's from a menu item, there is at least one player core
    let useNew = Preference.bool(for: .alwaysOpenInNewWindow) != isAlternative
    return useNew ? newPlayerCore : active
  }

  /**
   Opens the URLs in the right window or windows, depending on user settings.

   - Returns: `nil` if no further action is needed, like opened a BD Folder; otherwise the
   count of playable files.
   */
  @discardableResult
  static func openURLs(_ urls: [URL], invertOpenInNewWindow: Bool = false) -> Int? {
    var openInCurrentWindow = !Preference.bool(for: .alwaysOpenInNewWindow)
    if invertOpenInNewWindow {
      openInCurrentWindow = !openInCurrentWindow
    }
    if openInCurrentWindow {
      // open all urls in the active window if any (or, all in one new window)
      return active.openURLs(urls)
    } else if
      urls.count > 1,
      Preference.bool(for: .groupSimultaneousOpensInPlaylist)
    {
      // create new window, open all urls in that window
      // this purposefully ignores `allowDuplicatePlayers`
      return newPlayerCore.openURLs(urls)
    } else {
      // open each url in its own new window. accumulate the return values
      return urls.reduce(nil) { currentReturnValue, url in
        // skip if url is already open in some player
        if !Preference.bool(for: .allowDuplicatePlayers) {
          let activePlayerCores = playerCores.filter { $0.info.state != .idle }
          let relevantActivePlayerCore = activePlayerCores.first { $0.info.currentURL == url }

          if let relevantActivePlayerCore {
            relevantActivePlayerCore.currentController.window?.makeKeyAndOrderFront(nil)
            return currentReturnValue
          }
        }

        // open url, combine open result into return value
        let openResult = newPlayerCore.openURLs([url])

        return
          if let openResult {
            (currentReturnValue ?? 0) + openResult
          } else {
            currentReturnValue
          }
      }
    }
  }

  // MARK: - Fields

  private var observers: [NSObjectProtocol] = []

  lazy var subsystem = Logger.makeSubsystem("player\(label!)", ["play.circle"])

  func log(_ message: @autoclosure () -> String, level: Logger.Level = .debug) {
    Logger.log(message, level: level, subsystem: subsystem)
  }

  var label: String!
  var isManagedByPlugin = false
  var userLabel: String?
  var disableUI = false
  var disableWindowAnimation = false

  var touchBarSupport: TouchBarSupport {
    get {
      return self._touchBarSupport as! TouchBarSupport
    }
  }
  private var _touchBarSupport: Any?

  /// `true` if this Mac is _known to_ have a  [Touch Bar](https://support.apple.com/guide/mac-help/use-the-touch-bar-mchlbfd5b039/mac).
  ///
  /// In order to adhere to energy efficiency best practices IINA should stop the timer that synchronizes the UI when it is not needed.
  /// As one job of the timer is to update the Touch Bar on Macs that have one, IINA needs information such as:
  /// - Does this host have a Touch Bar?
  /// - Is the Touch Bar configured to show app controls?
  /// - Is the Touch Bar awake?
  /// - Is the host being operated in closed clamshell mode?
  ///
  /// This is the kind of information needed to avoid running the timer and updating controls that are not visible. Unfortunately in the
  /// documentation for [NSTouchBar](https://developer.apple.com/documentation/appkit/nstouchbar) Apple
  /// indicates "There’s no need, and no API, for your app to know whether or not there’s a Touch Bar available". So this property is
  /// set based off whether `AppKit` has requested that a `NSTouchBar` object be created by calling
  /// [MakeTouchBar](https://developer.apple.com/documentation/appkit/nsresponder/2544690-maketouchbar).
  /// This property is used to avoid running the timer on Macs that do not have a Touch Bar. It also may avoid running the timer when a
  /// MacBook with a Touch Bar is being operated in closed clamshell mode as `AppKit` will not call `MakeTouchBar` when the
  /// Touch Bar is asleep.
  var needsTouchBar = false

  /// A dispatch queue for auto load feature.
  let backgroundQueue: DispatchQueue
  let playlistQueue: DispatchQueue
  let thumbnailQueue: DispatchQueue

  /**
   This ticket will be increased each time before a new task being submitted to `backgroundQueue`.

   Each task holds a copy of ticket value at creation, so that a previous task will perceive and
   quit early if new tasks is awaiting.

   **See also**:

   `autoLoadFilesInCurrentFolder(ticket:)`
   */
  @Atomic var backgroundQueueTicket = 0

  /// Playlist structure changes invalidate the cached row order. FILE_LOADED usually only moves
  /// mpv's current/playing markers, so it can update those rows without querying every entry again.
  @Atomic private var playlistChangeGeneration: UInt64 = 0
  private let playlistSnapshotStateLock = Lock()
  private var playlistSnapshotReadRevision: UInt64 = 0
  private var playlistSnapshotGeneration: UInt64 = UInt64.max
  private var playlistMutationsInProgress = 0
  private var playlistLoadTransitionCounter: UInt64 = 0
  private var playlistLoadTransitionTokens = Set<UInt64>()
  private var playlistCurrentIndex = -1
  private var playlistPlayingIndex = -1
  private let playlistRefreshScheduleLock = Lock()
  private var playlistRefreshScheduleGeneration: UInt64 = 0

  enum TicketExpiredError: Error {
    case ticketExpired
  }

  private var backgroundTaskInUse = false
  private struct StopWatchLaterWriteState {
    var observedStartFileGeneration: UInt64 = 0
    var handledStartFileGeneration: UInt64 = 0
    var observedStartFilePlaylistEntryID: Int64?
    var handledStartFilePlaylistEntryID: Int64?
    var pendingWriteGeneration: UInt64?
    var pendingWritePlaylistEntryID: Int64?
  }
  @Atomic private var stopWatchLaterWriteState = StopWatchLaterWriteState()
  @Atomic private var deferredMPVStopFlags: [String]?
  @Atomic private var deferredMPVStopCompletions: [() -> Void] = []
  private var currentFileTransitionGeneration: UInt64?

  var initialWindow: InitialWindowController!

  var mainWindow: MainWindowController!
  var miniPlayer: MiniPlayerWindowController!

  var currentController: PlayerWindowController {
    return isInMiniPlayer ? miniPlayer : mainWindow
  }

  var currentWindow: NSWindow? {
    currentController.window
  }

  var mpv: MPVController!

  var receivedEndFileWhileLoading: Bool = false

  var plugins: [JavascriptPluginInstance] = []
  private var pluginMap: [String: JavascriptPluginInstance] = [:]
  var events = EventController()

  private var instantiatedFFmpegController: FFmpegController?
  var ffmpegController: FFmpegController {
    if let controller = instantiatedFFmpegController { return controller }
    let controller = FFmpegController()
    controller.delegate = self
    instantiatedFFmpegController = controller
    return controller
  }

  lazy var info: PlaybackInfo = PlaybackInfo(self)

  var syncUITimer: Timer?

  var displayOSD: Bool = true

  var isInMiniPlayer = false
  /// Set this to `true` if user changes "music mode" status manually. This disables `autoSwitchToMusicMode`
  /// functionality for the duration of this player even if the preference is `true`. But if they manually change the
  /// "music mode" status again, change this to `false` so that the preference is honored again.
  var overrideAutoSwitchToMusicMode = false

  var isSearchingOnlineSubtitle = false
  /// Identifies the search belonging to this media, so late provider replies cannot affect a new file.
  var onlineSubtitleSearchID: UUID?

  /**
   Cancels an online subtitle search that is waiting for the user to answer the chooser.

   Set by the chooser while it is on screen and cleared once it answers. `stop()` invokes it so that
   abandoning a search settles its promise through the normal error path, which is what resets
   `isSearchingOnlineSubtitle`; see `cancelOnlineSubtitleSearchIfNeeded()`.
   */
  var cancelOnlineSubtitleSearch: (() -> Void)?

  /// Abandon an online subtitle search that is waiting on the chooser, if there is one.
  ///
  /// Rejecting the pending promise lets `OnlineSubtitle._search` clear
  /// `isSearchingOnlineSubtitle` and dismiss the OSD, instead of the flag being left set — which
  /// would make every later search return early and silently disable the feature.
  func cancelOnlineSubtitleSearchIfNeeded() {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.cancelOnlineSubtitleSearchIfNeeded() }
      return
    }
    let hadSearch = onlineSubtitleSearchID != nil
    onlineSubtitleSearchID = nil
    isSearchingOnlineSubtitle = false
    guard let cancel = cancelOnlineSubtitleSearch else {
      if hadSearch { hideOSD() }
      return
    }
    // Clear first so the cancel action cannot run twice, and so a re-entrant call is a no-op.
    cancelOnlineSubtitleSearch = nil
    cancel()
    // A provider can still be awaiting an uncancellable request. Its completion is ignored once
    // the search ID is cleared, so dismiss the non-auto-hiding progress OSD here as well.
    if hadSearch { hideOSD() }
  }

  /// For supporting mpv `--shuffle` arg, to shuffle playlist when launching from command line
  @Atomic private var shufflePending = false

  // test seeking
  var triedUsingExactSeekForCurrentFile: Bool = false
  var useExactSeekForCurrentFile: Bool = true

  var isPlaylistVisible: Bool {
    isInMiniPlayer ? miniPlayer.isPlaylistVisible : mainWindow.sidebars.isShowing(.playlist)
  }

  /// The A loop point established by the [mpv](https://mpv.io/manual/stable/) A-B loop command.
  var abLoopA: Double {
    /// Returns the value of the A loop point, a timestamp in seconds if set, otherwise returns zero.
    /// - Note: The value of the A loop point is not required by mpv to be before the B loop point.
    /// - Returns:value of the mpv option `ab-loop-a`
    get { mpv.getDouble(MPVOption.PlaybackControl.abLoopA) }
    /// Sets the value of the A loop point as an absolute timestamp in seconds.
    ///
    /// The loop points of the mpv A-B loop command can be adjusted at runtime. This method updates the A loop point. Setting a
    /// loop point to zero disables looping, so this method will adjust the value so it is not equal to zero in order to require use of the
    /// A-B command to disable looping.
    /// - Precondition: The A loop point must have already been established using the A-B loop command otherwise the attempt
    ///     to change the loop point will be ignored.
    /// - Note: The value of the A loop point is not required by mpv to be before the B loop point.
    set {
      guard info.abLoopStatus == .aSet || info.abLoopStatus == .bSet else { return }
      mpv.setDouble(MPVOption.PlaybackControl.abLoopA, max(PlayerCore.minLoopPointTime, newValue))
    }
  }

  /// The B loop point established by the [mpv](https://mpv.io/manual/stable/) A-B loop command.
  var abLoopB: Double {
    /// Returns the value of the B loop point, a timestamp in seconds if set, otherwise returns zero.
    /// - Note: The value of the B loop point is not required by mpv to be after the A loop point.
    /// - Returns:value of the mpv option `ab-loop-b`
    get { mpv.getDouble(MPVOption.PlaybackControl.abLoopB) }
    /// Sets the value of the B loop point as an absolute timestamp in seconds.
    ///
    /// The loop points of the mpv A-B loop command can be adjusted at runtime. This method updates the B loop point. Setting a
    /// loop point to zero disables looping, so this method will adjust the value so it is not equal to zero in order to require use of the
    /// A-B command to disable looping.
    /// - Precondition: The B loop point must have already been established using the A-B loop command otherwise the attempt
    ///     to change the loop point will be ignored.
    /// - Note: The value of the B loop point is not required by mpv to be after the A loop point.
    set {
      guard info.abLoopStatus == .bSet else { return }
      mpv.setDouble(MPVOption.PlaybackControl.abLoopB, max(PlayerCore.minLoopPointTime, newValue))
    }
  }

  var isABLoopActive: Bool {
    abLoopA != 0 && abLoopB != 0 && mpv.getString(MPVOption.PlaybackControl.abLoopCount) != "0"
  }

  /// Whether to only use the URL's filename when calculating the mpv
  /// [Watch Later](https://mpv.io/manual/stable/#watch-later) MD5 sum.
  ///
  /// This supports the mpv
  /// [ignore-path-in-watch-later-config](https://mpv.io/manual/stable/#options-ignore-path-in-watch-later-config)
  /// option. As this option is only used by advanced users there is intentionally no support in IINA's UI for this option. This is also an
  /// option that you would set and not change as changing it means existing watch later files will no longer be found. For this reason
  /// IINA does not support dynamic changes to this option. The value of this option is obtained and cached. Setting this option
  /// requires IINA to be restarted.
  lazy var ignorePathInWatchLaterConfig: Bool = {
    let ignorePath = mpv.getFlag(MPVOption.WatchLater.ignorePathInWatchLaterConfig)
    if ignorePath {
      log("Will use filename instead of path when calculating watch later MD5 sum")
    }
    return ignorePath
  }()

  /// Whether to auto load files when opening the URL given in `pendingUrl`.
  private var pendingAutoLoad = false

  /// URL to open once an outstanding mpv stop command completes.
  private var pendingUrl: URL?

  let playerNumber: Int

  /// Sends this player's audio, and only this player's, to the AirPlay speaker chosen in its picker.
  lazy var airPlayAudio = AirPlayAudioBridge(player: self)
  lazy var autoVideoEnhancer = AutoVideoEnhancer(player: self)

  static var keyBindings: [String: KeyMapping] = [:]

  override init() {
    playerNumber = PlayerCore.playerCoreCounter
    backgroundQueue = DispatchQueue(label: "IINAPlayerCoreTask\(playerNumber)", qos: .background,
                                    autoreleaseFrequency: .workItem)
    playlistQueue = DispatchQueue(label: "IINAPlaylistTask\(playerNumber)", qos: .utility,
                                  autoreleaseFrequency: .workItem)
    thumbnailQueue = DispatchQueue(label: "IINAPlayerCoreThumbnailTask\(playerNumber)", qos: .utility,
                                   autoreleaseFrequency: .workItem)
    super.init()
    self.mpv = MPVController(playerCore: self)
    self.mainWindow = MainWindowController(playerCore: self)
    self.miniPlayer = MiniPlayerWindowController(playerCore: self)
    self.initialWindow = InitialWindowController(playerCore: self)
    self._touchBarSupport = TouchBarSupport(playerCore: self)
    TouchBarSettings.shared.addObserver(self, forKey: .PresentationModeFnModes)
    TouchBarSettings.shared.addObserver(self, forKey: .PresentationModeGlobal)
    TouchBarSettings.shared.addObserver(self, forKey: .PresentationModePerApp)
    Self.pluginLifecycleCoresLock.lock()
    Self.pluginLifecycleCores.add(self)
    Self.pluginLifecycleCoresLock.unlock()
  }

  func observe(_ name: Notification.Name, block: @escaping (Notification) -> Void) {
    observers.append(NotificationCenter.default.addObserver(
      forName: name, object: self, queue: .main, using: block))
  }

  deinit {
    observers.forEach {
      NotificationCenter.default.removeObserver($0)
    }
  }

  // MARK: - Plugins

  static func reloadPluginForAll(_ plugin: JavascriptPlugin, forced: Bool = false) {
    let targets = plugin.identifier == BundledAirPlayPluginManager.identifier ? pluginLifecycleCoresSnapshot : playerCores
    let liveTargets = targets.filter { $0.info.state != .shuttingDown && $0.info.state != .shutDown }
    liveTargets.forEach { $0.reloadPlugin(plugin, forced: forced) }
    AppDelegate.shared.menuController?.updatePluginMenu()
  }

  private func notifyLoadedPluginsWillUnload() {
    guard !isPluginRuntimeUnavailable else { return }
    // Emit while each JavaScript context and its registered event listeners are still alive.
    // Plugins can use this synchronous notification to restore player state and start bounded
    // cleanup for helpers they own before their context is released.
    for identifier in pluginMap.keys.sorted() {
      emitPluginWillUnload(identifier)
    }
  }

  private func emitPluginWillUnload(_ identifier: String) {
    // An unload permit already awaited this plugin's Promise listeners. Do not dispatch the same
    // stop callback again while the caller commits its disable, reload, replacement, or removal.
    guard !Self.pluginUnloadOperations.contains(identifier) else { return }
    events.emit(.pluginWillUnload, data: identifier)
  }

  func clearPlugins() {
    guard !isPluginRuntimeUnavailable else { return }
    notifyLoadedPluginsWillUnload()
    pluginMap.removeAll()
    plugins.removeAll()
  }

  func loadPlugins() {
    guard !isPluginRuntimeUnavailable else { return }
    notifyLoadedPluginsWillUnload()
    pluginMap.removeAll()
    plugins = JavascriptPlugin.plugins.compactMap { plugin in
      guard plugin.enabled else { return nil }
      guard !Self.pluginUnloadOperations.contains(plugin.identifier) else {
        Self.deferredPluginLoads[plugin.identifier, default: []].insert(ObjectIdentifier(self))
        return nil
      }
      let instance = JavascriptPluginInstance(player: self, plugin: plugin)
      pluginMap[plugin.identifier] = instance
      return instance
    }
  }

  func reloadPlugin(_ plugin: JavascriptPlugin, forced: Bool = false) {
    guard !isPluginRuntimeUnavailable else { return }
    let id = plugin.identifier
    if pluginMap[id] == nil, Self.pluginUnloadOperations.contains(id) {
      Self.deferredPluginLoads[id, default: []].insert(ObjectIdentifier(self))
      return
    }
    if let _ = pluginMap[id] {
      if plugin.enabled {
        // no need to reload, unless forced
        guard forced else { return }
        emitPluginWillUnload(id)
        pluginMap[id] = JavascriptPluginInstance(player: self, plugin: plugin)
      } else {
        emitPluginWillUnload(id)
        pluginMap.removeValue(forKey: id)
      }
    } else {
      guard plugin.enabled else { return }
      pluginMap[id] = JavascriptPluginInstance(player: self, plugin: plugin)
    }

    plugins = JavascriptPlugin.plugins.compactMap { pluginMap[$0.identifier] }
    mainWindow.sidebars.pluginView.updatePluginTabs()
  }

  // MARK: - Control

  private func open(_ url: URL?, shouldAutoLoad: Bool = false) {
    guard let url else {
      log("empty file path or url", level: .error)
      return
    }
    guard info.state != .stopping else {
      // The mpv core is currently processing an asynchronous stop command. To avoid the complexity
      // of coordinating two mpv commands executing at the same time, wait until the stop command
      // finishes and the core becomes idle before sending the loadfile command. The stop command
      // normally does not take long to complete, so this should not be noticeable to the user.
      log("Waiting for stop command to finish before opening: \(url.absoluteString)")
      pendingAutoLoad = shouldAutoLoad
      pendingUrl = url
      return
    }
    let isNetwork = !url.isFileURL || url.pathExtension.starts(with: "m3u")
    if isNetwork, info.state != .idle, let currentWindow {
      // Replace the player window with the loading window. Closing the player window will result in
      // an asynchronous stop command being sent to mpv. As described above, delay sending the
      // loadfile command until the stop command finishes.
      log("Closing window before opening: \(url.absoluteString)")
      pendingAutoLoad = shouldAutoLoad
      pendingUrl = url
      currentWindow.close()
      return
    }
    log("Open URL: \(url.absoluteString)")
    if shouldAutoLoad {
      info.shouldAutoLoadFiles = true
    }
    info.hdrEnabled = Preference.bool(for: .enableHdrSupport)
    let path = url.isFileURL ? url.path : url.absoluteString
    openMainWindow(path: path, url: url, isNetwork: isNetwork)
  }

  /**
   Open a list of urls. If there are more than one urls, add the remaining ones to
   playlist and disable auto loading.

   - Returns: `nil` if no further action is needed, like opened a BD Folder; otherwise the
   count of playable files.
   */
  @discardableResult
  func openURLs(_ urls: [URL], shouldAutoLoad autoLoad: Bool = true) -> Int? {
    guard !urls.isEmpty else { return 0 }
    let urls = Utility.resolveURLs(urls)

    // Handle folder URL (to support mpv shuffle, etc), BD folders and m3u / m3u8 files first.
    // For these cases, mpv will load/build the playlist and notify IINA when it can be retrieved.
    if urls.count == 1 {
      let url = urls[0]

      if isBDFolder(url)
          || Utility.playlistFileExt.contains(url.absoluteString.lowercasedPathExtension) {
        info.shouldAutoLoadFiles = false
        open(url)
        return nil
      }
    }

    let playableFiles = getPlayableFiles(in: urls)
    let count = playableFiles.count

    // check playable files count
    if count == 0 {
      return 0
    }

    if !autoLoad {
      info.shouldAutoLoadFiles = false
    } else {
      info.shouldAutoLoadFiles = (count == 1)
    }

    // open the first file
    open(playableFiles[0])
    // add the remaining to playlist
    playableFiles[1..<count].forEach { url in
      mpv.playlistAppend(url.isFileURL ? url.path : url.absoluteString)
    }

    // refresh playlist
    postNotification(.iinaPlaylistChanged)
    // send OSD
    if count > 1 {
      sendOSD(.addToPlaylist(count))
    }
    return count
  }

  func openURL(_ url: URL, shouldAutoLoad: Bool = true) {
    openURLs([url], shouldAutoLoad: shouldAutoLoad)
  }

  func openURLString(_ str: String) {
    if str == "-" {
      openMainWindow(path: str, url: URL(string: "stdin")!, isNetwork: false)
      return
    }
    if str.first == "/" {
      openURL(URL(fileURLWithPath: str))
    } else {
      // For apps built with Xcode 15 or later the behavior of the URL initializer has changed when
      // running under macOS Sonoma or later. The behavior now matches URLComponents and will
      // automatically percent encode characters. Must not apply percent encoding to the string
      // passed to the URL initializer if the new new behavior is active.
      var performPercentEncoding = true
#if compiler(>=5.9)
      if #available(macOS 14, *) {
        performPercentEncoding = false
      }
#endif
      var pstr = str
      if performPercentEncoding {
        guard let encoded = str.addingPercentEncoding(withAllowedCharacters: .urlAllowed) else {
          log("Cannot add percent encoding for \(str)", level: .error)
          return
        }
        pstr = encoded
      }
      guard let url = URL(string: pstr) else {
        log("Cannot parse url for \(pstr)", level: .error)
        return
      }
      openURL(url)
    }
  }

  /// Open the given media in the main window.
  /// - Important: This method will ensure playback is paused before running the load command. If playback is not paused, audio
  ///     can start playing before video is shown. This is most noticeable with high resolution videos encoded with newer high
  ///     compression codecs (such as AV1), when running on older Macs that lack support for hardware decoding of the codec
  ///     used. Playback will be started once the video has been loaded and the size of the video is known (unless the "Pause"
  ///     setting is enabled under "When media is opened"). Playback is only paused before loading when media is manually opened
  ///     by the user in order to not disrupt gapless audio.
  /// - Parameters:
  ///   - path: Path to the media to open.
  ///   - url: URL of the media to open.
  ///   - isNetwork: Whether the media must be streamed over the network.
  private func openMainWindow(path: String, url: URL, isNetwork: Bool) {
    log("Opening \(path) in main window")
    info.currentURL = url
    info.mpvMd5 = Utility.mpvWatchLaterMd5(url, ignorePathInWatchLaterConfig)
    info.isNetworkResource = isNetwork
    info.audioTracks = []
    info.chapters = []
    info.resetPlaylistSnapshot(activeFilePath: path)
    advancePlaylistChangeGeneration()
    info.isShuffled = false
    info.subTracks = []
    info.thumbnails = []
    info.thumbnailsReady = false
    info.videoDuration = nil
    info.videoHeight = nil
    info.videoPosition = nil
    info.videoTracks = []
    info.videoWidth = nil
    if isNetwork && !AppDelegate.shared.isHeadlessCommandLineMode {
      AppDelegate.shared.openURLWindow.showLoadingScreen(playerCore: self)
    }

    let _ = mainWindow.window
    mainWindow.pendingShow = true
    miniPlayer.pendingShow = true
    initialWindow.close()

    if !mpv.getFlag(MPVOption.PlaybackControl.pause) {
      log("Pausing playback before running load command")
      mpv.setFlag(MPVOption.PlaybackControl.pause, true, level: .verbose)
    }

#if USE_ICC_PROFILE_AUTO // See VideoView.setICCProfile.
    // If this mpv core is being reused icc-profile-auto may have been left set to true. This option
    // MUST be reset to false to avoid a crash that occurs if the mpv OSD is being used. Another way
    // to fix this would be to add this option to the mpv reset-on-next-file option. However the
    // user might override IINA and set that option themselves and not include icc-profile-auto.
    // Better to directly reset icc-profile-auto. See issue #5727 for details.
    mpv.setFlag(MPVOption.GPURendererOptions.iccProfileAuto, false)
#endif

    // Delay force-window until an actual file load to avoid Xcode-launched app startup hanging
    // while mpv tries to create a VO before IINA has entered its normal media-open path.
    mpv.setString(MPVOption.Window.forceWindow, "yes", level: .verbose)

    // Send load file command
    info.justOpenedFile = true
    info.state = .loading
    mpv.command(.loadfile, args: [path], level: .verbose)

    if Preference.bool(for: .autoRepeat) {
       let loopMode = Preference.DefaultRepeatMode(rawValue: Preference.integer(for: .defaultRepeatMode))
       setLoopMode(loopMode == .file ? .file : .playlist)
     }
  }

  static func loadKeyBindings() {
    Logger.log("Loading key bindings")
    let userConfigs = PrefKeyBindingViewController.userConfigs
    let iinaDefaultConfPath = PrefKeyBindingViewController.defaultConfigs["IINA Default"]!
    var inputConfPath = iinaDefaultConfPath
    if let confFromUd = Preference.string(for: .currentInputConfigName) {
      if let currentConfigFilePath = Utility.getFilePath(Configs: userConfigs, forConfig: confFromUd, showAlert: false) {
        inputConfPath = currentConfigFilePath
      }
    }
    setKeyBindings(KeyMapping.parseInputConf(at: inputConfPath) ?? KeyMapping.parseInputConf(at: iinaDefaultConfPath)!)
  }

  static func setKeyBindings(_ keyMappings: [KeyMapping]) {
    Logger.log("Set key bindings (\(keyMappings.count) mappings)")
    // If multiple bindings map to the same key, choose the last one
    var keyBindingsDict: [String: KeyMapping] = [:]
    var orderedKeyList: [String] = []
    keyMappings.forEach {
      if $0.rawKey == "default-bindings" && $0.action.count == 1 && $0.action[0] == "start" {
        Logger.log("Skipping line: \"default-bindings start\"", level: .verbose)
      } else if let kb = filterSectionBindings($0) {
        let key = kb.normalizedMpvKey
        if keyBindingsDict[key] == nil {
          orderedKeyList.append(key)
        }
        keyBindingsDict[key] = kb
      }
    }
    PlayerCore.keyBindings = keyBindingsDict

    // For menu item bindings, filter duplicate keys as above, but preserve order
    var kbUniqueOrderedList: [KeyMapping] = []
    for key in orderedKeyList {
      kbUniqueOrderedList.append(keyBindingsDict[key]!)
    }

    AppDelegate.shared.menuController.updateKeyEquivalentsFrom(kbUniqueOrderedList)

    NotificationCenter.default.post(Notification(name: .iinaGlobalKeyBindingsChanged, object: kbUniqueOrderedList))
  }

  static private func filterSectionBindings(_ kb: KeyMapping) -> KeyMapping? {
    guard let section = kb.section else {
      return kb
    }

    if section == "default" {
      // Drop "{default}" because it is unnecessary and will get in the way of libmpv command execution
      let newRawAction = Array(kb.action.dropFirst()).joined(separator: " ")
      return KeyMapping(rawKey: kb.rawKey, rawAction: newRawAction, isIINACommand: kb.isIINACommand, comment: kb.comment)
    } else {
      Logger.log("Skipping binding from section \"\(section)\": \(kb.rawKey)", level: .verbose)
      return nil
    }
  }

  func startMPV() {
    // set path for youtube-dl
    let oldPath = String(cString: getenv("PATH")!)
    var path = Utility.exeDirURL.path + ":" + oldPath
    if let customYtdlPath = Preference.string(for: .ytdlSearchPath), !customYtdlPath.isEmpty {
      path = customYtdlPath + ":" + path
    }
    setenv("PATH", path, 1)
    log("Set path to \(path)")

    // set http proxy
    if let proxy = Preference.string(for: .httpProxy), !proxy.isEmpty {
      setenv("http_proxy", "http://" + proxy, 1)
      log("Set http_proxy to \(proxy)")
    }

    mpv.mpvInit()
    autoVideoEnhancer.applyPreference()
    events.emit(.mpvInitialized)

    let audioDevice = Preference.string(for: .audioDevice)!
    if !getAudioDevices().contains(where: { $0.name == audioDevice }) {
      log("Audio device configured in settings not found, will default to auto:\n  \(audioDevice)")
      setAudioDevice("auto")
    }
  }

  func initVideo() {
    // init mpv render context.
    mpv.mpvInitRendering()
    // `force-window=immediate` makes audio-only subtitle rendering work with `vo=libmpv`,
    // but setting it before render initialization can race the VO thread against IINA's
    // render context setup. Switch to `immediate` only after the render context exists.
    mpv.setString(MPVOption.Window.forceWindow, "immediate", level: .verbose)
    mainWindow.videoView.startDisplayLink()
    log("Initialized rendering")
    MemoryUsage.shared.logUsage("after rendering initialized")
  }

  // unload main window video view
  func uninitVideo() {
    guard mainWindow.loaded else { return }
    mainWindow.videoView.uninit()
  }

  private func savePlayerState() {
    savePlaybackPosition()
    refreshSyncUITimer()
  }

  /// Initiate shutdown of this player.
  ///
  /// This method is intended to only be used during application termination. Once shutdown has been initiated player methods
  /// **must not** be called.
  /// - Important: As a part of shutting down the player this method sends a quit command to mpv. Even though the command is
  ///     sent to mpv using the synchronous API mpv executes the quit command asynchronously. The player is not fully shutdown
  ///     until mpv finishes executing the quit command and shuts down.
  /// - Note: If the user clicks on `Quit` right after starting to play a video then the background task may still be running and
  ///     loading files into the playlist and adding subtitles. If that is the case then the background task **must be** stopped before
  ///     sending a `quit` command to mpv. If the background task is allowed to access mpv after a `quit` command has been
  ///     sent mpv could crash. The `stop` method takes care of instructing the background task to stop and will wait for it to stop
  ///     before sending a `stop` command to mpv. _However_ mpv will stop on its own if the end of the video is reached. When
  ///     that happens while IINA is quitting then this method may be called with the background task still running. If the background
  ///     task is still running this method only changes the player state. When the background task ends it will notice that shutting
  ///     down was in progress and will call this method again to continue the process of shutting down..
  func shutdown() {
    clearPendingStopWatchLaterWrite()
    // Freeze the current item before AirPlay timing is released and drained; mpv writes
    // watch-later state as part of quit.
    if info.state.active {
      mpv.performIfNotShutdown {
        if !mpv.getFlag(MPVOption.PlaybackControl.pause) {
          mpv.setFlag(MPVOption.PlaybackControl.pause, true, level: .verbose)
        }
      }
    }
    airPlayAudio.stopPlayback()
    if !isPluginRuntimeUnavailable {
      // Quiesce plugin timers, event listeners, and hooks while the mpv APIs are still valid.
      // In particular, do not wait until the SHUTDOWN event to call JavascriptAPIMpv cleanup.
      pluginMap.values.forEach { $0.prepareForPlayerShutdown() }
    }
    info.state = .shuttingDown
    guard !backgroundTaskInUse else { return }
    log("Shutting down")
    airPlayAudio.whenMPVCommandsDrained { [weak self] in
      guard let self, self.info.state == .shuttingDown else { return }
      guard self.mpv.performIfNotShutdown({ self.savePlayerState() }) else { return }
      self.mpv.mpvQuit()
    }
  }

  /// Notify the task running in the background queue it should stop.
  ///
  /// The background queue will be instructed to stop by invalidating the ticket it owns. The background task polls the current ticket
  /// and eventually will notice it has changed and will abandon its work.
  private func stopBackgroundTask() {
    log("Stopping background task")
    $backgroundQueueTicket.withLock { $0 += 1 }
  }

  /// Respond to the mpv core shutting down.
  /// - Important: Normally shutdown of the mpv core occurs after IINA has sent a `quit` command to the mpv core and that
  ///     asynchronous command completes. _However_ this can also occur when the user uses mpv's IPC interface to send a quit
  ///     command directly to mpv. Accessing a mpv core after it has shutdown is not permitted by mpv and can trigger a crash.
  ///     When IINA is in control of the termination sequence it is able to prevent access to the mpv core. For example, observers are
  ///     removed before sending the `quit` command. But when shutdown is initiated by mpv the actions IINA takes before
  ///     shutting down mpv are bypassed. This means a mpv initiated shutdown can't be made fully deterministic as there are inherit
  ///     windows of vulnerability that can not be fully closed. IINA has no choice but to support a mpv initiated shutdown as best it
  ///     can.
  func mpvHasShutdown() {
    clearPendingStopWatchLaterWrite()
    $deferredMPVStopFlags.withLock { $0 = nil }
    $deferredMPVStopCompletions.withLock { $0.removeAll() }
    guard info.state != .shutDown else { return }
    let isMPVInitiated = info.state != .shuttingDown
    let suffix = isMPVInitiated ? " (initiated by mpv)" : ""
    log("Player has shutdown\(suffix)")
    info.state = .shutDown
    airPlayAudio.playerDidShutDown()
    if isMPVInitiated {
      // The user must have used mpv's IPC interface to send a quit command directly to mpv. Must
      // perform the actions that were skipped when IINA's normal shutdown process was bypassed.
      if backgroundTaskInUse {
        stopBackgroundTask()
      }
      // MPV_SHUTDOWN arrives after mpv has destroyed its core. Observer removal and watch-later
      // queries use that core, so they cannot be performed safely on this path.
    }
    if isMPVInitiated {
      // Stop only Reel's managed bundled AirPlay helper. The mpv core is already gone, so generic
      // plugin listeners and mpv APIs are unsafe here. Keep the matching JS context alive for its
      // helper-only Promise, but never block this main-thread shutdown callback.
      pluginMap.values.forEach { $0.quiesceAfterUnexpectedPlayerShutdown() }
      uninitVideo()
      postNotification(.iinaPlayerShutdown)
      stopBundledAirPlayAfterUnexpectedMPVShutdown { [self] result in
        if case .failure(let error) = result {
          Logger.log("Unable to confirm bundled AirPlay helper shutdown after mpv quit: \(error.localizedDescription)",
                     level: .error)
        }
        retirePluginInstancesAfterMPVShutdown()
        // AppKit requires termination from the main thread. Keep it in the run loop rather than
        // synchronously waiting for helper work while mpvHasShutdown is on the main thread.
        RunLoop.main.perform(inModes: [.common]) {
          NSApp.terminate(nil)
        }
      }
      return
    }

    retirePluginInstancesAfterMPVShutdown()
    uninitVideo()
    postNotification(.iinaPlayerShutdown)
  }

  private func stopBundledAirPlayAfterUnexpectedMPVShutdown(
    completion: @escaping (Result<Void, Error>) -> Void
  ) {
    let identifier = "dev.faruk.iina-airplay"
    guard let instance = pluginMap[identifier] else {
      completion(.success(()))
      return
    }
    guard instance.isManagedBundledAirPlayPlugin else {
      completion(.failure(EventController.AsyncEventError.listenerRejected(
        "A non-managed AirPlay plugin context was not called after mpv shutdown")))
      return
    }

    _ = events.emitAndWaitForBundledAirPlayShutdown(
      timeout: Self.unexpectedMPVAirPlayStopTimeout
    ) { result in
      if Thread.isMainThread {
        completion(result)
      } else {
        DispatchQueue.main.async { completion(result) }
      }
    }
  }

  /// Releases plugin state after mpv is gone without invoking JavaScript or the mpv API.
  private func retirePluginInstancesAfterMPVShutdown() {
    guard info.state == .shutDown else { return }
    pluginMap.values.forEach { $0.retireAfterPlayerShutdown() }
    pluginMap.removeAll()
    plugins.removeAll()
    events.removeAllListeners()
  }

  /// Switch the current player to mini player from the main window.
  ///
  /// - Parameters:
  ///     - showMiniPlayer: set to false when this function is called when tracklist is changed.
  ///     In this case, wait for `MPV_EVENT_VIDEO_RECONFIG` to show the mini player.
  ///
  /// This function is called:
  /// 1) On `trackListChanged`, it will check the current media and settings to determine whether
  /// or not to switch to mini player automatically
  /// 2) On user initiated button actions
  ///
  func switchToMiniPlayer(automatically: Bool = false, showMiniPlayer: Bool = true) {
    log("Switch to mini player, automatically=\(automatically)")
    if !automatically {
      // Toggle manual override
      overrideAutoSwitchToMusicMode = !overrideAutoSwitchToMusicMode
      Logger.log("Changed overrideAutoSwitchToMusicMode to \(overrideAutoSwitchToMusicMode)",
                 level: .verbose, subsystem: subsystem)
    }

    // The call to orderOut handles being in full screen mode if using the AppKit supplied full
    // screen mode, but if legacy full screen mode is being used then IINA needs to handle it.
    if mainWindow.fsState.isFullscreen, Preference.bool(for: .useLegacyFullScreen) {
      mainWindow.toggleWindowFullScreen()
    }
    // hide main window
    mainWindow.window?.orderOut(self)

    let needRestoreLayout = !miniPlayer.loaded
    let _ = miniPlayer.window

    miniPlayer.updateTitle()
    refreshSyncUITimer()
    let playlistView = mainWindow.sidebars.playlistView
    // force initialize the view
    let _ = playlistView.view
    let videoView = mainWindow.videoView
    // reset down shift for playlistView
    mainWindow.sidebars.playlistView.downShift = 0
    // hide sidebar
    if mainWindow.sidebars.isAnyVisible {
      mainWindow.sidebars.hideAllSideBars(animate: false)
    }

    // move playlist view
    playlistView.view.removeFromSuperview()
    miniPlayer.playlistWrapperView.addSubview(playlistView.view)
    playlistView.view.padding(.all)
    // move video view
    mainWindow.liveText.clearAnalysis()
    videoView.removeFromSuperview()
    miniPlayer.videoWrapperView.addSubview(videoView, positioned: .below, relativeTo: nil)
    Utility.quickConstraints(["H:|[v]|", "V:|[v]|"], ["v": videoView])

    miniPlayer.refreshArtworkVisibility()
    let (width, height) = miniPlayer.videoSizeForDisplayInMusicMode()
    let aspect = CGFloat(width) / CGFloat(height)
    miniPlayer.updateVideoViewAspectConstraint(withAspect: aspect)
    miniPlayer.window?.layoutIfNeeded()

    // in case of video size changed, reset mini player window size if playlist is folded
    if !miniPlayer.isPlaylistVisible {
      miniPlayer.setToInitialWindowSize(display: true, animate: false)
    }

    isInMiniPlayer = true

    // restore layout
    if needRestoreLayout {
      if !Preference.bool(for: .musicModeShowAlbumArt) {
        miniPlayer.toggleVideoView(self)
        if let origin = miniPlayer.window?.frame.origin {
          miniPlayer.window?.setFrameOrigin(.init(x: origin.x, y: origin.y + miniPlayer.videoView.frame.height))
        }
      }
      if Preference.bool(for: .musicModeShowPlaylist) {
        miniPlayer.togglePlaylist(self)
      }
    }

    currentController.setupUI()

    miniPlayer.pendingShow = true
    if showMiniPlayer {
      notifyWindowVideoSizeChanged()
    }
    mainWindow.forceDraw("entered music mode")
    postNotification(.iinaMusicModeChanged)
    events.emit(.musicModeChanged, data: true)
  }

  /// Switch the current player to main player from the mini player.
  ///
  /// - Parameters:
  ///     - showMainWindow: set to false when this function is called when tracklist is changed.
  ///     In this case, wait for `MPV_EVENT_VIDEO_RECONFIG` to show the main window. Also set to false
  ///     when the mini player is closed.
  ///
  /// This function is called:
  /// 1) On `trackListChanged`, it will check the current media and settings to determine whether
  /// or not to switch to main window automatically
  /// 2) On user initiated button actions
  /// 3) When closing the mini player
  ///
  func switchBackFromMiniPlayer(automatically: Bool = false, showMainWindow: Bool = true) {
    log("Switch to normal window from mini player, automatically=\(automatically)")
    if !automatically {
      overrideAutoSwitchToMusicMode = !overrideAutoSwitchToMusicMode
      Logger.log("Changed overrideAutoSwitchToMusicMode to \(overrideAutoSwitchToMusicMode)",
                 level: .verbose, subsystem: subsystem)
    }
    mainWindow.sidebars.playlistView.view.removeFromSuperview()
    mainWindow.sidebars.playlistView.isInMiniPlayer = false
    // add back video view
    miniPlayer.videoViewAspectConstraint?.isActive = false
    miniPlayer.videoViewAspectConstraint = nil
    mainWindow.addVideoViewToWindow()
    mainWindow.oscFloatingView.updatePosition()

    // hide mini player
    miniPlayer.window?.orderOut(nil)
    isInMiniPlayer = false

    mainWindow.pendingShow = true
    if showMainWindow {
      currentController.setupUI()
      mainWindow.updateTitle()
      notifyWindowVideoSizeChanged()
    }

    mainWindow.forceDraw("exited music mode")
    mainWindow.liveText.requestAnalysis()
    postNotification(.iinaMusicModeChanged)
    events.emit(.musicModeChanged, data: false)
  }

  // MARK: - MPV commands

  func togglePause(_ set: Bool? = nil) {
    info.state == .paused ? resume() : pause()
  }

  /// Pause playback.
  /// - Important: Setting the `pause` property will cause `mpv` to emit a `MPV_EVENT_PROPERTY_CHANGE` event. The
  ///     event will still be emitted even if the `mpv` core is idle. If the setting `Pause when machine goes to sleep` is
  ///     enabled then `PlayerWindowController` will call this method in response to a
  ///     `NSWorkspace.willSleepNotification`. That happens even if the window is closed and the player is idle. In
  ///     response the event handler in `MPVController` will call `VideoView.displayIdle`. The suspicion is that calling this
  ///     method results in a call to `CVDisplayLinkCreateWithActiveCGDisplays` which fails because the display is
  ///     asleep. Thus `setFlag` **must not** be called if the `mpv` core is idle or stopping. See issue
  ///     [#4520](https://github.com/iina/iina/issues/4520)
  func pause() {
    guard info.state.active else { return }
    log("Pausing playback")
    mpv.setFlag(MPVOption.PlaybackControl.pause, true, level: .verbose)
  }

  /// Resume playback.
  /// - Important: Although primary responsibility for ensuring the display link is running when playback is in progress belongs to
  ///     the `pauseChanged` method, this method calls `displayActive` to provide more time for the display link to start up.
  func resume() {
    log("Resuming playback")
    mainWindow.videoView.displayActive()
    // Restart playback when reached EOF
    if mpv.getFlag(MPVProperty.eofReached) {
      seek(absoluteSecond: 0)
    }
    mpv.setFlag(MPVOption.PlaybackControl.pause, false, level: .verbose)
  }

  /// Stop playback and unload the media.
  ///
  /// This method is called when a window closes. The player may be:
  /// - In one of the "active" states
  /// - In the `idle` state
  /// - In the `shutdown` state
  ///
  /// The player will be in one of the active states if the user closes the window or quits IINA while the video is playing or paused. If the
  /// end of the video is reached then the mpv core will go into the `idle` state. In this case the `stop` command must not be sent
  /// to mpv as the core is already stopped. The player will be in the `shutdown` state if quitting was initiated through mpv. When this
  /// happens the `mpvHasShutdown` method handles tasks required to stop the player. In this case this method has nothing to do.
  /// - Note: If playback is stopped right after starting to play the video then the background task may still be running and loading
  ///     files into the playlist and adding subtitles. If that is the case then the background task must be stopped before sending a
  ///     `stop` command to mpv. This happens asynchronously. This method will invalidate the ticket that the background task
  ///     periodically checks to get the task to end early. When the background task ends it will notice that stopping was in progress
  ///     and call this method again to continue the process of stopping. It is important to stop the background task as if it is still
  ///     running when the mpv core is shutdown it may call into mpv triggering a crash.
  func stop() {
    stop(mpvStopFlags: [])
  }

  func stop(mpvStopFlags: [String], afterMPVStopCommandSubmitted completion: (() -> Void)? = nil) {
    guard info.state != .shuttingDown, info.state != .shutDown,
          !mpv.hasObservedShutdownEvent else { return }
    instantiatedFFmpegController?.cancelThumbnailGeneration()
    info.$thumbnails.withLock { $0.removeAll(keepingCapacity: false) }
    info.thumbnailsReady = false
    var shouldSavePosition = false
    guard mpv.performIfNotShutdown({
      if info.state.active {
        shouldSavePosition = mpv.getFlag(MPVOption.WatchLater.savePositionOnQuit)
      }
      savePlaybackPosition(writeWatchLater: false)
    }) else { return }
    if info.state.active {
      $stopWatchLaterWriteState.withLock { state in
        guard shouldSavePosition,
              state.observedStartFileGeneration == state.handledStartFileGeneration,
              let playlistEntryID = state.handledStartFilePlaylistEntryID,
              playlistEntryID == state.observedStartFilePlaylistEntryID else {
          state.pendingWriteGeneration = nil
          state.pendingWritePlaylistEntryID = nil
          return
        }
        state.pendingWriteGeneration = state.observedStartFileGeneration
        state.pendingWritePlaylistEntryID = playlistEntryID
      }
    }
    // Freeze the entry before releasing AirPlay timing. Stop waits for the deferred timing queue,
    // so leaving playback running could advance the playlist during that drain.
    if info.state.active {
      mpv.performIfNotShutdown {
        if !mpv.getFlag(MPVOption.PlaybackControl.pause) {
          log("Pausing playback before releasing AirPlay timing")
          mpv.setFlag(MPVOption.PlaybackControl.pause, true, level: .verbose)
        }
      }
    }
    airPlayAudio.stopPlayback()
    if mainWindow.loaded { mainWindow.liveCaptions.stop() }

    // Any online subtitle search still waiting on the user is abandoned: the media it applies to is
    // going away, and the chooser is about to be torn down without ever answering. Rejecting settles
    // the promise, which is what clears `isSearchingOnlineSubtitle` through the normal error path.
    // Clearing that flag directly would be wrong, because `stop()` also runs while the player is
    // merely idle — the chooser would still be on screen, a second search would be admitted, and its
    // OSD would then be dropped, wedging the feature for good.
    cancelOnlineSubtitleSearchIfNeeded()

    // The player may already be stopped in which case the state must not be set to stopping.
    if info.state != .idle {
      // The watch-later file is written before Stop, after AirPlay commands drain below.
      info.state = .stopping
    }

    // Must first stop the background task if it is running.
    if backgroundTaskInUse {
      $deferredMPVStopFlags.withLock { flags in
        if flags == nil { flags = mpvStopFlags }
      }
      if let completion {
        $deferredMPVStopCompletions.withLock { $0.append(completion) }
      }
      stopBackgroundTask()
      return
    }

    let stopCompletions = $deferredMPVStopCompletions.withLock { completions -> [() -> Void] in
      let result = completions + (completion.map { [$0] } ?? [])
      completions.removeAll()
      return result
    }

    func runStopCompletions() {
      stopCompletions.forEach { $0() }
    }

    let stopFlags = $deferredMPVStopFlags.withLock { flags -> [String] in
      defer { flags = nil }
      return flags ?? mpvStopFlags
    }

    if info.state != .idle {
      log("Stopping playback")
    }
    mainWindow.videoView.stopDisplayLink()
    info.$matchedSubs.withLock { $0.removeAll() }

    // Refresh UI synchronization as it will detect the player is stopping and shutdown the timer.
    refreshSyncUITimer()

    // Do not send a stop command to mpv if it is already stopped.
    guard info.state != .idle else {
      runStopCompletions()
      return
    }
    airPlayAudio.whenMPVCommandsDrained { [weak self] in
      guard let self else { return }
      guard self.info.state == .stopping else {
        // MPV may finish the current item while the bridge queue drains. In that case the stop
        // already took effect, so release compound-binding continuations without sending another.
        if self.info.state == .idle { runStopCompletions() }
        return
      }
      guard self.mpv.performIfNotShutdown({
        self.writeStopWatchLaterIfPending()
      }) else {
        self.clearPendingStopWatchLaterWrite()
        return
      }
      guard self.mpv.commandIfNotShutdown(.stop, args: stopFlags.map { Optional($0) },
                                          level: .verbose) else {
        self.clearPendingStopWatchLaterWrite()
        return
      }
      runStopCompletions()
    }
  }

  func toggleMute(_ set: Bool? = nil) {
    let newState = set ?? !mpv.getFlag(MPVOption.Audio.mute)
    mpv.setFlag(MPVOption.Audio.mute, newState)
  }

  func seek(percent: Double, forceExact: Bool = false) {
    var percent = percent
    // mpv will play next file automatically when seek to EOF.
    // We clamp to a Range to ensure that we don't try to seek to 100%.
    // however, it still won't work for videos with large keyframe interval.
    if let duration = info.videoDuration?.second,
      duration > 0 {
      percent = percent.clamped(to: 0..<100)
    }
    let useExact = forceExact ? true : Preference.bool(for: .useExactSeek)
    let seekMode = useExact ? "absolute-percent+exact" : "absolute-percent"
    mpv.command(.seek, args: ["\(percent)", seekMode], checkError: false, level: .verbose)
  }

  func seek(relativeSecond: Double, option: Preference.SeekOption) {
    switch option {

    case .relative:
      mpv.command(.seek, args: ["\(relativeSecond)", "relative"], checkError: false, level: .verbose)

    case .exact:
      mpv.command(.seek, args: ["\(relativeSecond)", "relative+exact"], checkError: false)

    case .auto:
      // for each file , try use exact and record interval first
      if !triedUsingExactSeekForCurrentFile {
        mpv.recordedSeekTimeListener = { [unowned self] interval in
          // if seek time < 0.05, then can use exact
          self.useExactSeekForCurrentFile = interval < 0.05
        }
        mpv.needRecordSeekTime = true
        triedUsingExactSeekForCurrentFile = true
      }
      let seekMode = useExactSeekForCurrentFile ? "relative+exact" : "relative"
      mpv.command(.seek, args: ["\(relativeSecond)", seekMode], checkError: false)

    }
  }

  func seek(absoluteSecond: Double) {
    mpv.command(.seek, args: ["\(absoluteSecond)", "absolute+exact"])
  }

  func frameStep(backwards: Bool) {
    // When playback is paused the display link is stopped in order to avoid wasting energy on
    // It must be running when stepping to avoid slowdowns caused by mpv waiting for IINA to call
    // mpv_render_report_swap.
    mainWindow.videoView.displayActive()
    if backwards {
      mpv.command(.frameBackStep)
    } else {
      mpv.command(.frameStep)
    }
  }

  /// Takes a screenshot, attempting to augment mpv's `screenshot` command with additional functionality & control, for example
  /// the ability to save to clipboard instead of or in addition to file, and displaying the screenshot's thumbnail via the OSD.
  /// Returns `true` if a command was sent to mpv; `false` if no command was sent.
  ///
  /// If the prefs for `Preference.Key.screenshotSaveToFile` and `Preference.Key.screenshotCopyToClipboard` are both `false`,
  /// this function does nothing and returns `false`.
  ///
  /// ## Determining screenshot flags
  /// If `keyBinding` is present, it should contain an mpv `screenshot` command. If its action includes any flags, they will be
  /// used. If `keyBinding` is not present or its command has no flags, the value for `Preference.Key.screenshotIncludeSubtitle` will
  /// be used to determine the flags:
  /// - If `true`, the command `screenshot subtitles` will be sent to mpv.
  /// - If `false`, the command `screenshot video` will be sent to mpv.
  ///
  /// Note: IINA overrides mpv's behavior in some ways:
  /// 1. As noted above, if the stored values for `Preference.Key.screenshotSaveToFile` and `Preference.Key.screenshotCopyToClipboard` are
  /// set to false, all screenshot commands will be ignored.
  /// 2. When no flags are given with `screenshot`: instead of defaulting to `subtitles` as mpv does, IINA will use the value for
  /// `Preference.Key.screenshotIncludeSubtitle` to decide between `subtitles` or `video`.
  @discardableResult
  func screenshot(fromKeyBinding keyBinding: KeyMapping? = nil) -> Bool {
    let saveToFile = Preference.bool(for: .screenshotSaveToFile)
    let saveToClipboard = Preference.bool(for: .screenshotCopyToClipboard)
    guard saveToFile || saveToClipboard else {
      log("Ignoring screenshot request: all forms of screenshots are disabled in prefs", level: .warning)
      return false
    }

    guard let vid = info.vid, vid > 0 else {
      log("Ignoring screenshot request: no video stream is being played", level: .warning)
      return false
    }

    log("Screenshot requested by user\(keyBinding == nil ? "" : " (rawAction: \(keyBinding!.rawAction))")")

    var commandFlags: [String] = []

    if let keyBinding {
      var canUseIINAScreenshot = true

      guard let commandName = keyBinding.action.first, commandName == MPVCommand.screenshot.rawValue else {
        log("Cannot take screenshot: unexpected first token in key binding action: \(keyBinding.rawAction)", level: .error)
        return false
      }
      if keyBinding.action.count > 1 {
        commandFlags = keyBinding.action[1].split(separator: "+").map{String($0)}

        for flag in commandFlags {
          switch flag {
          case "window", "subtitles", "video":
            // These are supported
            break
          case "each-frame":
            // Option is not currently supported by IINA's screenshot command
            canUseIINAScreenshot = false
          default:
            // Unexpected flag. Let mpv decide how to handle
            log("Unrecognized flag for mpv 'screenshot' command: '\(flag)'", level: .warning)
            canUseIINAScreenshot = false
          }
        }
      }

      if !canUseIINAScreenshot {
        let returnValue = mpv.command(rawString: keyBinding.rawAction)
        return returnValue == 0
      }
    }

    if commandFlags.isEmpty {
      let includeSubtitles = Preference.bool(for: .screenshotIncludeSubtitle)
      commandFlags.append(includeSubtitles ? "subtitles" : "video")
    }

    mpv.asyncCommand(.screenshot, args: commandFlags, replyUserdata: MPVController.UserData.screenshot)
    return true
  }

  /// Initializes and returns an image object with the contents of the specified URL.
  ///
  /// At this time, the normal [NSImage](https://developer.apple.com/documentation/appkit/nsimage/1519907-init)
  /// initializer will fail to create an image object if the image file was encoded in [JPEG XL](https://jpeg.org/jpegxl/) format.
  /// In older versions of macOS this will also occur if the image file was encoded in [WebP](https://en.wikipedia.org/wiki/WebP/)
  /// format. As these are supported formats for screenshots this method will fall back to using FFmpeg to create the `NSImage` if
  /// the normal initializer fails to return an object.
  /// - Parameter url: The URL identifying the image.
  /// - Returns: An initialized `NSImage` object or `nil` if the method cannot create an image representation from the contents
  ///       of the specified URL.
  private func createImage(_ url: URL) -> NSImage? {
    if let image = NSImage(contentsOf: url) {
      return image
    }
    // The following internal property was added to provide a way to disable the FFmpeg image
    // decoder should a problem be discovered by users running old versions of macOS.
    guard Preference.bool(for: .enableFFmpegImageDecoder) else { return nil }
    Logger.log("Using FFmpeg to decode screenshot: \(url)")
    return FFmpegController.createNSImage(withContentsOf: url)
  }

  func screenshotCallback() {
    let saveToFile = Preference.bool(for: .screenshotSaveToFile)
    let saveToClipboard = Preference.bool(for: .screenshotCopyToClipboard)
    guard saveToFile || saveToClipboard else { return }
    log("Screenshot done: saveToFile=\(saveToFile), saveToClipboard=\(saveToClipboard)", level: .verbose)

    guard let imageFolder = mpv.getString(MPVOption.Screenshot.screenshotDir) else { return }
    guard let lastScreenshotURL = Utility.getLatestScreenshot(from: imageFolder) else { return }
    guard let image = createImage(lastScreenshotURL) else {
      self.sendOSD(.screenshot)
      if !saveToFile {
        try? FileManager.default.removeItem(at: lastScreenshotURL)
      }
      return
    }
    if saveToClipboard {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.writeObjects([image])
    }
    guard Preference.bool(for: .screenshotShowPreview) else {
      self.sendOSD(.screenshot)
      if !saveToFile {
        try? FileManager.default.removeItem(at: lastScreenshotURL)
      }
      return
    }

    DispatchQueue.main.async {
      let osdView = ScreenshootOSDView()
      osdView.setImage(image,
                       size: image.size.shrink(toSize: NSSize(width: 300, height: 200)),
                       fileURL: saveToFile ? lastScreenshotURL : nil)
      self.sendOSD(.screenshot, forcedTimeout: 5, accessoryView: osdView.view, context: osdView)
      if !saveToFile {
        try? FileManager.default.removeItem(at: lastScreenshotURL)
      }
    }
  }

  /// Invoke the [mpv](https://mpv.io/manual/stable/) A-B loop command.
  ///
  /// The A-B loop command cycles mpv through these states:
  /// - Cleared (looping disabled)
  /// - A loop point set
  /// - B loop point set (looping enabled)
  ///
  /// When the command is first invoked it sets the A loop point to the timestamp of the current frame. When the command is invoked
  /// a second time it sets the B loop point to the timestamp of the current frame, activating looping and causing mpv to seek back to
  /// the A loop point. When the command is invoked again both loop points are cleared (set to zero) and looping stops.
  func abLoop() {
    // may subject to change
    mpv.command(.abLoop)
    syncAbLoop()
    sendOSD(.abLoop(info.abLoopStatus))
  }

  /// Synchronize IINA with the state of the [mpv](https://mpv.io/manual/stable/) A-B loop command.
  func syncAbLoop() {
    // Obtain the values of the ab-loop-a and ab-loop-b options representing the A & B loop points.
    let a = abLoopA
    let b = abLoopB
    if a == 0 {
      if b == 0 {
        // Neither point is set, the feature is disabled.
        info.abLoopStatus = .cleared
      } else {
        // The B loop point is set without the A loop point having been set. This is allowed by mpv
        // but IINA is not supposed to allow mpv to get into this state, so something has gone
        // wrong. This is an internal error. Log it and pretend that just the A loop point is set.
        log("Unexpected A-B loop state, ab-loop-a is \(a) ab-loop-b is \(b)", level: .error)
        info.abLoopStatus = .aSet
      }
    } else {
      // A loop point has been set. B loop point must be set as well to activate looping.
      info.abLoopStatus = b == 0 ? .aSet : .bSet
    }
    log("Synchronized info.abLoopStatus \(info.abLoopStatus)")

    // If window is not loaded the play slider knobs can't be synchronized.
    guard mainWindow.loaded, info.state.active else { return }
    // The play slider has knobs representing the loop points, make insure the slider is in sync.
    mainWindow.syncSlider()
  }

  func togglePlaylistLoop() {
    let loopMode = getLoopMode()
    if loopMode == .playlist {
      setLoopMode(.off)
    } else {
      setLoopMode(.playlist)
    }
  }

  func toggleFileLoop() {
    let loopMode = getLoopMode()
    if loopMode == .file {
      setLoopMode(.off)
    } else {
      setLoopMode(.file)
    }
  }

  func getLoopMode() -> LoopMode {
    let loopFileStatus = mpv.getString(MPVOption.PlaybackControl.loopFile)
    guard loopFileStatus != "inf" else { return .file }
    if let loopFileStatus, let count = Int(loopFileStatus), count != 0 {
      return .file
    }
    let loopPlaylistStatus = mpv.getString(MPVOption.PlaybackControl.loopPlaylist)
    guard loopPlaylistStatus != "inf", loopPlaylistStatus != "force" else { return .playlist }
    guard let loopPlaylistStatus, let count = Int(loopPlaylistStatus) else {
      return .off
    }
    return count == 0 ? .off : .playlist
  }

  func setLoopMode(_ newMode: LoopMode) {
    switch newMode {
    case .playlist:
      mpv.setString(MPVOption.PlaybackControl.loopPlaylist, "inf")
      mpv.setString(MPVOption.PlaybackControl.loopFile, "no")
    case .file:
      mpv.setString(MPVOption.PlaybackControl.loopFile, "inf")
    case .off:
      mpv.setString(MPVOption.PlaybackControl.loopPlaylist, "no")
      mpv.setString(MPVOption.PlaybackControl.loopFile, "no")
    }
  }

  func nextLoopMode() {
    setLoopMode(getLoopMode().next())
  }

  func toggleShuffle() {
    if info.isShuffled {
      mpv.command(.playlistUnshuffle)
      info.isShuffled = false
    } else {
      mpv.command(.playlistShuffle)
      info.isShuffled = true
    }
    postNotification(.iinaPlaylistChanged)
  }

  func setVolume(_ volume: Double, constrain: Bool = true) {
    let maxVolume = Preference.integer(for: .maxVolume)
    let constrainedVolume = volume.clamped(to: 0...Double(maxVolume))
    let appliedVolume = constrain ? constrainedVolume : volume
    let shouldSendConstrainedVolumeOSD =
      constrain && volume != constrainedVolume && info.volume == appliedVolume
    info.volume = appliedVolume
    mpv.setDouble(MPVOption.Audio.volume, appliedVolume, level: .verbose)
    Preference.set(constrainedVolume, for: .softVolume)
    if shouldSendConstrainedVolumeOSD {
      // mpv won't send MPV_EVENT_PROPERTY_CHANGE if the volume is unchanged.
      sendOSD(.volume(constrainedVolume))
    }
  }

  func setTrack(_ index: Int, forType: MPVTrack.TrackType) {
    let name: String
    switch forType {
    case .audio:
      name = MPVOption.TrackSelection.aid
    case .video:
      name = MPVOption.TrackSelection.vid
    case .sub:
      name = MPVOption.TrackSelection.sid
    case .secondSub:
      name = MPVOption.Subtitles.secondarySid
    }
    mpv.setInt(name, index)
    getSelectedTracks()
  }

  func setSpeed(_ speed: Double, osdMode: AirPlayTimingOSDMode = .automatic) {
    let speed = max(AppData.mpvMinPlaybackSpeed, speed)
    if airPlayAudio.enqueueUserSpeed(speed, osdMode: osdMode) { return }
    airPlayAudio.noteUserSpeedRequest(speed, osdMode: osdMode)
    mpv.setDouble(MPVOption.PlaybackControl.speed, speed)
  }

  func setVideoAspect(_ aspect: String) {
    if Regex.aspect.matches(aspect) {
      mpv.setString(MPVOption.Video.videoAspectOverride, aspect)
      info.unsureAspect = aspect
    } else {
      mpv.setString(MPVOption.Video.videoAspectOverride, "-1")
      // if not a aspect string, set aspect to default, and also the info string.
      info.unsureAspect = "Default"
    }
  }

  func setVideoRotate(_ degree: Int) {
    if AppData.rotations.firstIndex(of: degree)! >= 0 {
      mpv.setInt(MPVOption.Video.videoRotate, degree)
    }
  }

  func setFlip(_ enable: Bool) {
    if enable {
      if info.flipFilter == nil {
        let vf = MPVFilter.flip()
        vf.label = Constants.FilterName.flip
        if addVideoFilter(vf) {
          info.flipFilter = vf
        }
      }
    } else {
      if let vf = info.flipFilter {
        let _ = removeVideoFilter(vf)
        info.flipFilter = nil
      }
    }
  }

  func setMirror(_ enable: Bool) {
    if enable {
      if info.mirrorFilter == nil {
        let vf = MPVFilter.mirror()
        vf.label = Constants.FilterName.mirror
        if addVideoFilter(vf) {
          info.mirrorFilter = vf
        }
      }
    } else {
      if let vf = info.mirrorFilter {
        let _ = removeVideoFilter(vf)
        info.mirrorFilter = nil
      }
    }
  }

  func toggleDeinterlace(_ enable: Bool) {
    mpv.setFlag(MPVOption.Video.deinterlace, enable)
  }

  func toggleHardwareDecoding(_ enable: Bool) {
    let value = String(describing: Preference.enum(for: .hardwareDecoder) as
                       Preference.HardwareDecoderOption)
    mpv.setString(MPVOption.Video.hwdec, enable ? value : "no")
  }

  enum VideoEqualizerType {
    case brightness, contrast, saturation, gamma, hue
  }

  func setVideoEqualizer(forOption option: VideoEqualizerType, value: Int) {
    let optionName: String
    switch option {
    case .brightness:
      optionName = MPVOption.Equalizer.brightness
    case .contrast:
      optionName = MPVOption.Equalizer.contrast
    case .saturation:
      optionName = MPVOption.Equalizer.saturation
    case .gamma:
      optionName = MPVOption.Equalizer.gamma
    case .hue:
      optionName = MPVOption.Equalizer.hue
    }
    mpv.command(.set, args: [optionName, value.description], level: .verbose)
  }

  func loadExternalVideoFile(_ url: URL) {
    mpv.command(.videoAdd, args: [url.mpvStr], checkError: false) { code in
      if code < 0 {
        self.log("Unsupported video: \(url.mpvStr)", level: .error)
        DispatchQueue.main.async {
          Utility.showAlert("unsupported_video")
        }
      }
    }
  }

  func loadExternalAudioFile(_ url: URL) {
    mpv.command(.audioAdd, args: [url.mpvStr], checkError: false) { code in
      if code < 0 {
        self.log("Unsupported audio: \(url.mpvStr)", level: .error)
        DispatchQueue.main.async {
          Utility.showAlert("unsupported_audio")
        }
      }
    }
  }

  /// Shows the Font Chooser window to select a new font for the player
  func chooseSubFont() {
    guard info.state.active else { return }
    let subFont = mpv.getString(MPVOption.Subtitles.subFont)
    Utility.quickFontPickerWindow(selecting: subFont) { [self] result in
      if let result {
        setSubFont(result)
      }
    }
  }

  func toggleSubVisibility(_ set: Bool? = nil) {
    let newState = set ?? !info.isSubVisible
    mpv.setFlag(MPVOption.Subtitles.subVisibility, newState)
  }

  func toggleSecondSubVisibility(_ set: Bool? = nil) {
    let newState = set ?? !info.isSecondSubVisible
    mpv.setFlag(MPVOption.Subtitles.secondarySubVisibility, newState)
  }

  func loadExternalSubFile(_ url: URL, delay: Bool = false, suppressError: Bool = false) {
    var track: MPVTrack?
    info.$subTracks.withLock { track = $0.first(where: { $0.externalFilename == url.mpvStr }) }
    if let track {
      mpv.command(.subReload, args: [String(track.id)], checkError: false)
      return
    }

    mpv.command(.subAdd, args: [url.mpvStr], checkError: false, level: .verbose) { code in
      if code < 0 {
        self.log("Unsupported sub: \(url.mpvStr)", level: .error)
        // only show alert when the subtitle is added manually
        guard !suppressError else { return }
        // if another modal panel is shown, popping up an alert now will cause some infinite loop.
        if delay {
          DispatchQueue.main.asyncAfter(deadline: DispatchTime.now() + 0.5) {
            Utility.showAlert("unsupported_sub")
          }
        } else {
          DispatchQueue.main.async {
            Utility.showAlert("unsupported_sub")
          }
        }
      }
    }
  }

  func reloadAllSubs() {
    let currentSubName = info.currentTrack(.sub)?.externalFilename
    info.$subTracks.withLock {
      for subTrack in $0 {
        mpv.command(.subReload, args: ["\(subTrack.id)"], checkError: false) { code in
          if code < 0 {
            self.log("Failed reloading subtitles: error code \(code)", level: .error)
          }
        }
      }
    }
    getTrackInfo()
    info.$subTracks.withLock {
      if let currentSub = $0.first(where: {$0.externalFilename == currentSubName}) {
        setTrack(currentSub.id, forType: .sub)
      }
    }
  }

  func setAudioDelay(_ delay: Double, osdMode: AirPlayTimingOSDMode = .automatic) {
    // While the AirPlay bridge carries the audio, mpv's delay also holds its sync correction.
    if airPlayAudio.enqueueUserAudioDelay(delay, osdMode: osdMode) { return }
    airPlayAudio.noteUserAudioDelayRequest(delay, osdMode: osdMode)
    mpv.setDouble(MPVOption.Audio.audioDelay, delay + airPlayAudio.audioDelayCorrection)
  }

  func setSubDelay(_ delay: Double, forPrimary: Bool = true) {
    let option = forPrimary ? MPVOption.Subtitles.subDelay : MPVOption.Subtitles.secondarySubDelay
    mpv.setDouble(option, delay)
  }

  func appendToPlaylist(_ path: String, silent: Bool = false) {
    mpv.playlistAppend(path)
    info.isShuffled = false
    if !silent {
      postNotification(.iinaPlaylistChanged)
    }
  }

  func playlistMove(_ from: Int, to: Int) {
    mpv.playlistMove(from, to: to)
    info.isShuffled = false
    postNotification(.iinaPlaylistChanged)
  }

  func playlistReorder(newPlaylist: [MPVPlaylistItem]) {
    guard Set(info.playlist) == Set(newPlaylist) else { return }
    if info.playlist == newPlaylist { return }
    info.isShuffled = false
    mpv.command(.playlistClear)
    guard let currentPlaying = newPlaylist.firstIndex(where: { $0.isPlaying } ) else {
      for item in newPlaylist {
        mpv.playlistAppend(item.filename)
      }
      return
    }

    for i in (0..<currentPlaying).reversed() {
      mpv.playlistInsert(newPlaylist[i].filename, index: 0)
    }
    for i in currentPlaying + 1..<newPlaylist.count {
      mpv.playlistAppend(newPlaylist[i].filename)
    }

    postNotification(.iinaPlaylistChanged)
  }

  func addToPlaylist(paths: [String], at index: Int = -1) {
    info.isShuffled = false
    let previousCount = max(0, mpv.getIntIfAvailable(MPVProperty.playlistCount)
      ?? info.$playlist.withLock { $0.count })
    for path in paths {
      mpv.playlistAppend(path)
    }
    if index <= previousCount && index >= 0 {
      for i in 0..<paths.count {
        playlistMove(previousCount + i, to: index + i)
      }
    }
    postNotification(.iinaPlaylistChanged)
  }

  func playlistRemove(_ index: Int) {
    mpv.playlistRemove(index)
    info.isShuffled = false
    postNotification(.iinaPlaylistChanged)
  }

  func playlistRemove(_ indexSet: IndexSet) {
    guard !indexSet.isEmpty else { return }
    var count = 0
    for i in indexSet {
      mpv.playlistRemove(i - count)
      count += 1
    }
    info.isShuffled = false
    postNotification(.iinaPlaylistChanged)
  }

  func clearPlaylist() {
    mpv.command(.playlistClear)
    info.isShuffled = false
    postNotification(.iinaPlaylistChanged)
  }

  /// Play the entry at the given position in the playlist.
  /// - Important: This method will ensure playback is paused before changing the position in the playlist. If playback is not
  ///     paused, audio can start playing before video is shown. This is most noticeable with high resolution videos encoded with
  ///     newer high compression codecs (such as AV1), when running on older Macs that lack support for hardware decoding of the
  ///     codec used. Playback will be started once the video has been loaded and the size of the video is known (unless the "Pause"
  ///     setting is enabled under "When media is opened"). Playback is only paused when the user manually changes the position in
  ///     the playlist in order to not disrupt gapless audio.
  /// - Important: Although primary responsibility for ensuring the display link is running when playback is in progress belongs to
  ///     the `pauseChanged` method, this method calls `displayActive` to provide more time for the display link to start up
  ///     expecting that normally playback will be resumed by `notifyWindowVideoSizeChanged` once the file is loaded. Note
  ///     that when this method pauses playback `pauseChanged` will call `displayIdle`. That is not a problem as that method
  ///     does not immediately stop the display link. The link will still be running when `notifyWindowVideoSizeChanged`
  ///     resumes playback.
  /// - Important: The mpv
  ///     [playlist-play-index](https://mpv.io/manual/stable/#command-interface-playlist-play-index)
  ///     playlist manipulation command is intentionally used instead of setting the mpv
  ///     [playlist-pos](https://mpv.io/manual/stable/#command-interface-playlist-pos) property so that double
  ///     clicking in the playlist on the entry that is currently playing reloads that entry.
  /// - Parameter pos: Position of the entry in the playlist to be played.
  func playFileInPlaylist(_ pos: Int) {
    mainWindow.videoView.displayActive()
    if !mpv.getFlag(MPVOption.PlaybackControl.pause) {
      log("Pausing playback before playing entry at index \(pos) in the playlist")
      mpv.setFlag(MPVOption.PlaybackControl.pause, true, level: .verbose)
    }
    mpv.command(.playlistPlayIndex, args: [String(pos)], level: .verbose)
    refreshPlaylistPlaybackStatus()
  }

  /// Play the next or the previous entry in the playlist.
  /// - Important: This method will ensure playback is paused before changing the position in the playlist. If playback is not
  ///     paused, audio can start playing before video is shown. This is most noticeable with high resolution videos encoded with
  ///     newer high compression codecs (such as AV1), when running on older Macs that lack support for hardware decoding of the
  ///     codec used. Playback will be started once the video has been loaded and the size of the video is known (unless the "Pause"
  ///     setting is enabled under "When media is opened"). Playback is only paused when the user manually changes the position in
  ///     the playlist in order to not disrupt gapless audio.
  /// - Important: Although primary responsibility for ensuring the display link is running when playback is in progress belongs to
  ///     the `pauseChanged` method, this method calls `displayActive` to provide more time for the display link to start up
  ///     expecting that normally playback will be resumed by `notifyWindowVideoSizeChanged` once the file is loaded. Note
  ///     that when this method pauses playback `pauseChanged` will call `displayIdle`. That is not a problem as that method
  ///     does not immediately stop the display link. The link will still be running when `notifyWindowVideoSizeChanged`
  ///     resumes playback.
  /// - Parameter nextMedia: When `true` play the next entry in the playlist; otherwise play the previous entry.
  func navigateInPlaylist(nextMedia: Bool) {
    guard !mainWindow.interactiveMode.isActive else { return }

    if nextMedia == false && (info.playlist.first?.isPlaying) ?? false {
      seek(absoluteSecond: 0)
    } else {
      mainWindow.videoView.displayActive()
      if !mpv.getFlag(MPVOption.PlaybackControl.pause) {
        log("Pausing playback before playing \(nextMedia ? "next" : "previous") entry in playlist")
        mpv.setFlag(MPVOption.PlaybackControl.pause, true, level: .verbose)
      }
      mpv.command(nextMedia ? .playlistNext : .playlistPrev, checkError: false)
    }
  }

  @discardableResult
  func playChapter(_ pos: Int) -> MPVChapter? {
    log("Seeking to chapter \(pos)", level: .verbose)
    let chapters = info.chapters
    guard pos < chapters.count else {
      return nil
    }
    let chapter = chapters[pos]
    mpv.command(.seek, args: ["\(chapter.time.second)", "absolute"])
    resume()
    // need to update time pos
    syncUITime()
    return chapter
  }

  func setCrop(fromString str: String) {
    if let aspect = Aspect(string: str) {
      guard let vwidth = info.videoWidth, vwidth > 0,
            let vheight = info.videoHeight, vheight > 0 else {
        log("Ignoring crop request before valid video dimensions are available", level: .warning)
        return
      }
      let cropped = NSMakeSize(CGFloat(vwidth), CGFloat(vheight)).crop(withAspect: aspect)
      let vf = MPVFilter.crop(w: Int(cropped.width), h: Int(cropped.height), x: nil, y: nil)
      vf.label = Constants.FilterName.crop
      setCrop(fromFilter: vf)
      // warning! may should not update it here
      info.unsureCrop = str
      info.cropFilter = vf
    } else {
      if let filter = info.cropFilter {
        let _ = removeVideoFilter(filter)
        info.unsureCrop = "None"
      }
    }
  }

  func setCrop(fromFilter filter: MPVFilter) {
    filter.label = Constants.FilterName.crop
    if addVideoFilter(filter) {
      info.cropFilter = filter
    }
  }

  /// Remove the crop filter managed by IINA.
  func removeCropFilter() {
    if let vf = info.cropFilter {
      let _ = removeVideoFilter(vf)
      info.unsureCrop = "None"
    }
  }

  func setAudioEq(fromGains gains: [Double]) {
    let freqList = [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    let paramString = freqList.enumerated().map { (index, freq) in
      "equalizer=f=\(freq):t=h:width=\(Double(freq) / 1.224744871):g=\(gains[index])"
    }.joined(separator: ",")
    let filter = MPVFilter(name: "lavfi", label: Constants.FilterName.audioEq, paramString: "[\(paramString)]")
    addAudioFilter(filter)
    info.audioEqFilter = filter
  }

  /// Add a video filter given as a `MPVFilter` object.
  ///
  /// This method will prompt the user to change IINA's video preferences if hardware decoding is set to `auto`.
  /// - Parameter filter: The filter to add.
  /// - Returns: `true` if the filter was successfully added, `false` otherwise.
  func addVideoFilter(_ filter: MPVFilter) -> Bool { addVideoFilter(filter.stringFormat) }

  /// Add a video filter given as a string.
  ///
  /// This method will prompt the user to change IINA's video preferences if hardware decoding is set to `auto`.
  /// - Parameter filter: The filter to add.
  /// - Returns: `true` if the filter was successfully added, `false` otherwise.
  func addVideoFilter(_ filter: String) -> Bool {
    log("Adding video filter \(filter)...")
    // check hwdec
    let askHwdec: (() -> Bool) = {
      let panel = NSAlert()
      panel.messageText = NSLocalizedString("alert.title_warning", comment: "Warning")
      panel.informativeText = NSLocalizedString("alert.filter_hwdec.message", comment: "")
      panel.addButton(withTitle: NSLocalizedString("alert.filter_hwdec.turn_off", comment: "Turn off hardware decoding"))
      panel.addButton(withTitle: NSLocalizedString("alert.filter_hwdec.use_copy", comment: "Switch to Auto(Copy)"))
      panel.addButton(withTitle: NSLocalizedString("alert.filter_hwdec.abort", comment: "Abort"))
      switch panel.runModal() {
      case .alertFirstButtonReturn:  // turn off
        self.mpv.setString(MPVProperty.hwdec, "no")
        Preference.set(Preference.HardwareDecoderOption.disabled.rawValue, for: .hardwareDecoder)
        return true
      case .alertSecondButtonReturn:
        self.mpv.setString(MPVProperty.hwdec, "auto-copy")
        Preference.set(Preference.HardwareDecoderOption.autoCopy.rawValue, for: .hardwareDecoder)
        return true
      default:
        return false
      }
    }
    let hwdec = mpv.getString(MPVProperty.hwdec)
    if hwdec == "auto" {
      // if not on main thread, post the alert in main thread
      if Thread.isMainThread {
        if !askHwdec() { return false }
      } else {
        var result = false
        DispatchQueue.main.sync {
          result = askHwdec()
        }
        if !result { return false }
      }
    }
    // try apply filter
    var result = true
    mpv.command(.vf, args: ["add", filter], checkError: false) { result = $0 >= 0 }
    if !result {
      log("Failed to add video filter \(filter)", level: .warning)
    } else {
      log("Successfully added video filter \(filter)")
    }
    return result
  }

  private func logRemoveFilter(type: String, result: Bool, name: String) {
    if !result {
      log("Failed to remove \(type) filter \(name)", level: .warning)
    } else {
      log("Successfully removed \(type) filter \(name)")
    }
  }

  /// Remove a video filter based on its position in the list of filters.
  ///
  /// Removing a filter based on its position within the filter list is the preferred way to do it as per discussion with the mpv project.
  /// - Parameter filter: The filter to be removed, required only for logging.
  /// - Parameter index: The index of the filter to be removed.
  /// - Returns: `true` if the filter was successfully removed, `false` otherwise.
  func removeVideoFilter(_ filter: MPVFilter, _ index: Int) -> Bool {
    removeVideoFilter(filter.stringFormat, index)
  }

  /// Remove a video filter based on its position in the list of filters.
  ///
  /// Removing a filter based on its position within the filter list is the preferred way to do it as per discussion with the mpv project.
  /// - Parameter filter: The filter to be removed, required only for logging.
  /// - Parameter index: The index of the filter to be removed.
  /// - Returns: `true` if the filter was successfully removed, `false` otherwise.
  func removeVideoFilter(_ filter: String, _ index: Int) -> Bool {
    log("Removing video filter \(filter)...")
    let result = mpv.removeFilter(MPVProperty.vf, index)
    logRemoveFilter(type: "video", result: result, name: filter)
    return result
  }

  /// Remove a video filter given as a `MPVFilter` object.
  ///
  /// If the filter is not labeled then removing using a `MPVFilter` object can be problematic if the filter has multiple parameters.
  /// Filters that support multiple parameters have more than one valid string representation due to there being no requirement on the
  /// order in which those parameters are given in a filter. If the order of parameters in the string representation of the filter IINA uses in
  /// the command sent to mpv does not match the order mpv expects the remove command will not find the filter to be removed. For
  /// this reason the remove methods that identify the filter to be removed based on its position in the filter list are the preferred way to
  /// remove a filter.
  /// - Parameter filter: The filter to remove.
  /// - Returns: `true` if the filter was successfully removed, `false` otherwise.
  func removeVideoFilter(_ filter: MPVFilter) -> Bool {
    if let label = filter.label {
      return removeVideoFilter("@" + label)
    }
    return removeVideoFilter(filter.stringFormat)
  }

  /// Remove a video filter given as a string.
  ///
  /// If the filter is not labeled then removing using a string can be problematic if the filter has multiple parameters. Filters that support
  /// multiple parameters have more than one valid string representation due to there being no requirement on the order in which those
  /// parameters are given in a filter. If the order of parameters in the string representation of the filter IINA uses in the command sent to
  /// mpv does not match the order mpv expects the remove command will not find the filter to be removed. For this reason the remove
  /// methods that identify the filter to be removed based on its position in the filter list are the preferred way to remove a filter.
  /// - Parameter filter: The filter to remove.
  /// - Returns: `true` if the filter was successfully removed, `false` otherwise.
  func removeVideoFilter(_ filter: String) -> Bool {
    log("Removing video filter \(filter)...")
    var result = true
    mpv.command(.vf, args: ["remove", filter], checkError: false) { result = $0 >= 0 }
    logRemoveFilter(type: "video", result: result, name: filter)
    return result
  }

  /// Add an audio filter given as a `MPVFilter` object.
  /// - Parameter filter: The filter to add.
  /// - Returns: `true` if the filter was successfully added, `false` otherwise.
  @discardableResult
  func addAudioFilter(_ filter: MPVFilter) -> Bool { addAudioFilter(filter.stringFormat) }

  /// Add an audio filter given as a string.
  /// - Parameter filter: The filter to add.
  /// - Returns: `true` if the filter was successfully added, `false` otherwise.
  @discardableResult
  func addAudioFilter(_ filter: String) -> Bool {
    log("Adding audio filter \(filter)...")
    var result = true
    mpv.command(.af, args: ["add", filter], checkError: false) { result = $0 >= 0 }
    if !result {
      log("Failed to add audio filter \(filter)", level: .warning)
    } else {
      log("Successfully added audio filter \(filter)")
    }
    return result
  }

  /// Remove an audio filter based on its position in the list of filters.
  ///
  /// Removing a filter based on its position within the filter list is the preferred way to do it as per discussion with the mpv project.
  /// - Parameter filter: The filter to be removed, required only for logging.
  /// - Parameter index: The index of the filter to be removed.
  /// - Returns: `true` if the filter was successfully removed, `false` otherwise.
  func removeAudioFilter(_ filter: MPVFilter, _ index: Int) -> Bool {
    removeAudioFilter(filter.stringFormat, index)
  }

  /// Remove an audio filter based on its position in the list of filters.
  ///
  /// Removing a filter based on its position within the filter list is the preferred way to do it as per discussion with the mpv project.
  /// - Parameter filter: The filter to be removed, required only for logging.
  /// - Parameter index: The index of the filter to be removed.
  /// - Returns: `true` if the filter was successfully removed, `false` otherwise.
  func removeAudioFilter(_ filter: String, _ index: Int) -> Bool {
    log("Removing audio filter \(filter)...")
    let result = mpv.removeFilter(MPVProperty.af, index)
    logRemoveFilter(type: "audio", result: result, name: filter)
    return result
  }

  /// Remove an audio filter given as a `MPVFilter` object.
  ///
  /// If the filter is not labeled then removing using a `MPVFilter` object can be problematic if the filter has multiple parameters.
  /// Filters that support multiple parameters have more than one valid string representation due to there being no requirement on the
  /// order in which those parameters are given in a filter. If the order of parameters in the string representation of the filter IINA uses in
  /// the command sent to mpv does not match the order mpv expects the remove command will not find the filter to be removed. For
  /// this reason the remove methods that identify the filter to be removed based on its position in the filter list are the preferred way to
  /// remove a filter.
  /// - Parameter filter: The filter to remove.
  /// - Returns: `true` if the filter was successfully removed, `false` otherwise.
  @discardableResult
  func removeAudioFilter(_ filter: MPVFilter) -> Bool { removeAudioFilter(filter.stringFormat) }

  /// Remove an audio filter given as a string.
  ///
  /// If the filter is not labeled then removing using a string can be problematic if the filter has multiple parameters. Filters that support
  /// multiple parameters have more than one valid string representation due to there being no requirement on the order in which those
  /// parameters are given in a filter. If the order of parameters in the string representation of the filter IINA uses in the command sent to
  /// mpv does not match the order mpv expects the remove command will not find the filter to be removed. For this reason the remove
  /// methods that identify the filter to be removed based on its position in the filter list are the preferred way to remove a filter.
  /// - Parameter filter: The filter to remove.
  /// - Returns: `true` if the filter was successfully removed, `false` otherwise.
  @discardableResult
  func removeAudioFilter(_ filter: String) -> Bool {
    log("Removing audio filter \(filter)...")
    var result = true
    mpv.command(.af, args: ["remove", filter], checkError: false)  { result = $0 >= 0 }
    logRemoveFilter(type: "audio", result: result, name: filter)
    return result
  }

  /// Return the list of audio devices.
  ///
  /// This function obtains the list of audio devices from mpv using the
  /// [audio-device-list](https://mpv.io/manual/stable/#command-interface-audio-device-list) property. It then
  /// filters out audio devices that are not applicable based on the current IINA audio output driver setting
  /// (`audioDriverEnableAVFoundation`) and returns the results as a list of `MPVAudioDevice` objects.
  ///
  /// A mpv audio device is tied to a specific audio output driver (with the exception of the `auto` pseudo device). Thus an individual
  /// audio device appears twice in the list, once for the `coreaudio` driver and once for the `avfoundation` driver. This allows
  /// you to select both an audio device and a driver at the same time when setting the
  /// [--audio-device](https://mpv.io/manual/stable/#options-audio-device) mpv option. The documentation for
  /// [--audio-device](https://mpv.io/manual/stable/#options-audio-device) contains this caution:
  /// ```
  /// However, the --ao option will strictly force a specific AO. To avoid confusion, don't use --ao
  /// and --audio-device together.
  /// ```
  /// What the manual means by confusion is that if [--ao](https://mpv.io/manual/stable/#audio-output-drivers-ao)
  /// has been set to a specific audio output driver and
  /// [--audio-device](https://mpv.io/manual/stable/#options-audio-device) is then set to an audio device for a
  /// driver that is not contained in the list of drivers specified by
  /// [--ao](https://mpv.io/manual/stable/#audio-output-drivers-ao) then mpv will not be able to use that audio
  /// device and will fall back to the default audio device.
  ///
  /// IINA sets [--ao](https://mpv.io/manual/stable/#audio-output-drivers-ao) to either `coreaudio` or
  /// `avfoundation` based on the IINA `audioDriverEnableAVFoundation` setting. This is intentional as the
  /// `avfoundation` driver is experimental and has some problems that still need to be resolved. We want the user to explicitly
  /// choose to use the `avfoundation` driver, not accidentally choose it when selecting an audio output device.
  ///
  /// The [audio-device-list](https://mpv.io/manual/stable/#command-interface-audio-device-list) property
  /// returns the full list of audio devices regardless of the
  /// [--ao](https://mpv.io/manual/stable/#audio-output-drivers-ao) setting. Thus IINA must filter the list and
  /// remove audio devices tied to an audio output device that is not configured in
  /// [--ao](https://mpv.io/manual/stable/#audio-output-drivers-ao).
  /// - Returns: An array of `MPVAudioDevice` objects  that identify the available audio devices.
  func getAudioDevices() -> [MPVAudioDevice] {
    let raw = mpv.getNode(MPVProperty.audioDeviceList)
    guard let list = raw as? [[String: String]] else { return [] }
    let ignore = Preference.bool(for: .audioDriverEnableAVFoundation) ? "coreaudio" : "avfoundation"
    var result: [MPVAudioDevice] = []
    for dict in list {
      let device = MPVAudioDevice(dict)
      guard device.driver != ignore else {
        log("Ignored audio device due to audio driver setting:\n \(device)", level: .verbose)
        continue
      }
      result.append(device)
    }
    return result
  }

  @discardableResult
  func setAudioDevice(_ name: String) -> Bool {
    return mpv.setString(MPVProperty.audioDevice, name) >= 0
  }

  func stepChapter(by delta: Int) {
    guard delta != 0 else { return }
    mpv.command(.add, args: ["chapter", String(delta)], checkError: false)
  }

  /** Scale is a double value in [-100, -1] + [1, 100] */
  func setSubScale(_ scale: Double) {
    if scale > 0 {
      mpv.setDouble(MPVOption.Subtitles.subScale, scale, level: .verbose)
    } else {
      mpv.setDouble(MPVOption.Subtitles.subScale, -scale, level: .verbose)
    }
  }

  func setSubPos(_ pos: Int, forPrimary: Bool = true) {
    let option = forPrimary ? MPVOption.Subtitles.subPos : MPVOption.Subtitles.secondarySubPos
    mpv.setInt(option, pos, level: .verbose)
  }

  func setSubTextColor(_ colorString: String) {
    mpv.setString("options/" + MPVOption.Subtitles.subColor, colorString)
    info.subtitleStyleOverrides.textColor = colorString
    postNotification(.iinaSubStyleChanged)
  }

  func setSubTextSize(_ size: Double) {
    mpv.setDouble("options/" + MPVOption.Subtitles.subFontSize, size)
    info.subtitleStyleOverrides.size = size
    postNotification(.iinaSubStyleChanged)
  }

  func setSubTextBold(_ bold: Bool) {
    mpv.setFlag("options/" + MPVOption.Subtitles.subBold, bold)
    info.subtitleStyleOverrides.bold = bold
    postNotification(.iinaSubStyleChanged)
  }

  func setSubTextBorderColor(_ colorString: String) {
    mpv.setString("options/" + MPVOption.Subtitles.subOutlineColor, colorString)
    info.subtitleStyleOverrides.borderColor = colorString
    postNotification(.iinaSubStyleChanged)
  }

  func setSubTextBorderSize(_ size: Double) {
    mpv.setDouble("options/" + MPVOption.Subtitles.subOutlineSize, size)
    info.subtitleStyleOverrides.borderSize = size
    postNotification(.iinaSubStyleChanged)
  }

  func setSubTextBgColor(_ colorString: String) {
    mpv.setString("options/" + MPVOption.Subtitles.subBackColor, colorString)
    info.subtitleStyleOverrides.backgroundColor = colorString
    postNotification(.iinaSubStyleChanged)
  }

  func setSubEncoding(_ encoding: String) {
    mpv.setString(MPVOption.Subtitles.subCodepage, encoding)
    info.subEncoding = encoding
  }

  func setSubFont(_ font: String) {
    mpv.setString(MPVOption.Subtitles.subFont, font)
    info.subtitleStyleOverrides.font = font
    postNotification(.iinaSubStyleChanged)
  }

  func savePlaybackPosition(writeWatchLater: Bool = true) {
    guard mpv.getFlag(MPVOption.WatchLater.savePositionOnQuit) else { return }

    // The player must be active to be able to save the watch later configuration.
    if writeWatchLater && info.state.active {
      log("Write watch later config")
      // The AirPlay bridge briefly owns mpv's speed and audio delay; save the user's values instead.
      airPlayAudio.withUserTiming {
        mpv.command(.writeWatchLaterConfig, level: .verbose)
      }
    }
    if let url = info.currentURL {
      Preference.set(url, for: .iinaLastPlayedFilePath)
      // Write to cache directly (rather than calling `refreshCachedVideoProgress`).
      // If user only closed the window but didn't quit the app, this can make sure playlist displays the correct progress.
      if let path = info.activeCachedFilePath {
        info.setCachedVideoDurationAndProgress(path,
                                              (duration: info.videoDuration?.second,
                                               progress: info.videoPosition?.second))
      }
    }
    if let position = info.videoPosition?.second {
      Preference.set(position, for: .iinaLastPlayedFilePosition)
    }
  }

  func getGeometry() -> GeometryDef? {
    let geometry = mpv.getString(MPVOption.Window.geometry) ?? ""
    return GeometryDef.parse(geometry)
  }

  /// Uses an mpv `on_before_start_file` hook to honor mpv's `shuffle` command via IINA CLI.
  ///
  /// There is currently no way to remove an mpv hook once it has been added, so to minimize potential impact and/or side effects
  /// when not in use:
  /// 1. Only add the mpv hook if `--mpv-shuffle` (or equivalent) is specified. Because this decision only happens at launch,
  /// there is no risk of adding the hook more than once per player.
  /// 2. Use `shufflePending` to decide if it needs to run again. Set to `false` after use, and check its value as early as possible.
  func addShufflePlaylistHook() {
    $shufflePending.withLock{ $0 = true }

    func callback(next: @escaping () -> Void) {
      var mustShuffle = false
      $shufflePending.withLock{ shufflePending in
        if shufflePending {
          mustShuffle = true
          shufflePending = false
        }
      }

      guard mustShuffle else {
        log("Triggered on_before_start_file hook, but no shuffle needed", level: .verbose)
        next()
        return
      }

      DispatchQueue.main.async { [self] in
        log("Running on_before_start_file hook: shuffling playlist")
        mpv.command(.playlistShuffle)
        // The order changes while mpv is inside its load hook. Invalidate the cached snapshot
        // now, then let fileLoaded rebuild it once hook-time property reads are safe.
        advancePlaylistChangeGeneration()
        info.isShuffled = true
        /// will cancel this file load sequence (so `fileLoaded` will not be called), then will start loading item at index 0
        mpv.command(.playlistPlayIndex, args: ["0"])
        next()
      }
    }

    mpv.addHook(MPVHook.onBeforeStartFile, hook: MPVHookValue(withBlock: callback))
  }

  // MARK: - MPV event queue coordination

  /// Records START_FILE on MPV's event queue before its main-thread state update is enqueued.
  func fileStartEventObserved(playlistEntryID: Int64) -> UInt64 {
    $stopWatchLaterWriteState.withLock { state in
      state.observedStartFileGeneration &+= 1
      state.observedStartFilePlaylistEntryID = playlistEntryID
      state.pendingWriteGeneration = nil
      state.pendingWritePlaylistEntryID = nil
      return state.observedStartFileGeneration
    }
  }

  // MARK: - Listeners

  // IMPORTANT!
  // The listener methods expect to be called from MPVController on the main thread. Much of the
  // data used by these methods is read by the UI using the main thread. Standardizing on using the
  // main thread avoids thread data races without the need for locks. Also a few of the methods call
  // AppKit methods that require use of the main thread.

  /// Records that the main-thread START_FILE state update has caught up with the event reader.
  func fileStartEventReachedMain(_ generation: UInt64, playlistEntryID: Int64) {
    $stopWatchLaterWriteState.withLock { state in
      guard generation >= state.handledStartFileGeneration else { return }
      state.handledStartFileGeneration = generation
      state.handledStartFilePlaylistEntryID = playlistEntryID
    }
  }

  private func clearPendingStopWatchLaterWrite() {
    $stopWatchLaterWriteState.withLock {
      $0.pendingWriteGeneration = nil
      $0.pendingWritePlaylistEntryID = nil
    }
  }

  /// Save Stop's watch-later state after bridge commands drain and while playback is paused.
  /// The unload hook repeats this idempotently for requests that bypass PlayerCore.stop().
  func writeStopWatchLaterIfPending() {
    let pending = $stopWatchLaterWriteState.withLock { state -> (UInt64, Int64)? in
      guard let generation = state.pendingWriteGeneration,
            generation == state.observedStartFileGeneration,
            generation == state.handledStartFileGeneration,
            let expectedPlaylistEntryID = state.pendingWritePlaylistEntryID,
            expectedPlaylistEntryID == state.handledStartFilePlaylistEntryID else {
        state.pendingWriteGeneration = nil
        state.pendingWritePlaylistEntryID = nil
        return nil
      }
      state.pendingWriteGeneration = nil
      state.pendingWritePlaylistEntryID = nil
      return (generation, expectedPlaylistEntryID)
    }
    guard let (_, expectedPlaylistEntryID) = pending,
          !mpv.hasObservedShutdownEvent,
          mpv.getFlag(MPVOption.WatchLater.savePositionOnQuit) else { return }
    guard let playingPosition = mpv.getIntIfAvailable(MPVProperty.playlistPlayingPos),
          playingPosition >= 0,
          let activePlaylistEntryID = mpv.getIntIfAvailable(
            MPVProperty.playlistNId(playingPosition)),
          Int64(activePlaylistEntryID) == expectedPlaylistEntryID else {
      log("Skipping watch-later write because MPV has advanced to a different playlist entry",
          level: .verbose)
      return
    }
    // The hook path runs while PlayerCore.stop holds the client-call gate waiting for on_unload;
    // the pre-Stop path acquires that gate around this same write before submitting Stop.
    mpv.command(.writeWatchLaterConfig, level: .verbose)
  }

  /// END_FILE follows `on_unload`; discard a Stop request the hook could not safely save.
  func stopWatchLaterUnloadCompleted() {
    clearPendingStopWatchLaterWrite()
  }

  /// A [MPV_EVENT_START_FILE](https://mpv.io/manual/stable/#command-interface-mpv-event-start-file)
  /// was received.
  /// - Important: The event may be received after IINA has started to stop and shutdown the core. The event must be ignored if
  ///         the player is no longer active.
  func fileStarted(path: String, fileTransitionGeneration: UInt64? = nil,
                   playlistEntryID: Int64? = nil) {
    clearPendingStopWatchLaterWrite()
    guard info.state.active else { return }
    if let fileTransitionGeneration {
      currentFileTransitionGeneration = fileTransitionGeneration
    }
    log("File started")
    airPlayAudio.fileStarted(fileTransitionGeneration: fileTransitionGeneration,
                             playlistEntryID: playlistEntryID)

    // Replacing media does not necessarily call stop(); cancel all previous preview work.
    instantiatedFFmpegController?.cancelThumbnailGeneration()

    // Opening another file in the same window does not necessarily go through `stop()`, so abandon
    // a search that was waiting on the chooser for the previous file — its chooser is stale now.
    cancelOnlineSubtitleSearchIfNeeded()
    if mainWindow.loaded { mainWindow.liveCaptions.stop() }

    Task { @MainActor in
      mainWindow.liveText.clearAnalysis()
    }

    MemoryUsage.shared.logUsage("after file started")
    info.justStartedFile = true
    info.disableOSDForFileLoading = true

    info.currentURL = path.contains("://") ?
      URL(string: path.addingPercentEncoding(withAllowedCharacters: .urlAllowed) ?? path) :
      URL(fileURLWithPath: path)
    info.setActiveCachedFile(path)
    if !info.playlist.contains(where: { $0.filename == path }) {
      // Direct loadfile commands can replace the playlist without passing through the UI
      // mutation methods. Force one structural refresh after this item finishes loading.
      advancePlaylistChangeGeneration()
    }
    if let url = info.currentURL {
      info.mpvMd5 = Utility.mpvWatchLaterMd5(url, ignorePathInWatchLaterConfig)
    }
    info.isNetworkResource = !info.currentURL!.isFileURL
    let startedURL = info.currentURL

    // set "date last opened" attribute
    if let url = info.currentURL, url.isFileURL {
      let time = Date().timeIntervalSince1970
      // Data mimics timespec struct
      let ts = [UInt64(time), UInt64(time.truncatingRemainder(dividingBy: 1) * 1_000_000_000)]
      let data = Data(bytesOf: ts)
      // set the attribute; the key is undocumented
      let name = "com.apple.lastuseddate#PS"
      url.withUnsafeFileSystemRepresentation { fileSystemPath in
        let _ = data.withUnsafeBytes {
          setxattr(fileSystemPath, name, $0.baseAddress, data.count, 0, 0)
        }
      }
    }

    // The start-file event precedes mpv's synchronous loading hooks. Updating Now Playing here
    // reads mpv properties on the main thread and can deadlock while a hook waits to continue.
    // fileLoaded() updates Now Playing once those hooks have completed.

    // Auto load
    $backgroundQueueTicket.withLock { $0 += 1 }
    let shouldAutoLoadFiles = info.shouldAutoLoadFiles
    let currentTicket = backgroundQueueTicket
    backgroundTaskInUse = true
    backgroundQueue.async { [self] in
      do {
        // add files in same folder
        if shouldAutoLoadFiles {
          log("Started auto load")
          try autoLoadFilesInCurrentFolder(ticket: currentTicket)
        }
        // auto load matched subtitles
        if let matchedSubs = self.info.getMatchedSubs(path) {
          log("Found \(matchedSubs.count) subs for current file")
          var loadedSubs = Set<URL>()
          for sub in matchedSubs {
            // filter duplicated matched subtitles, see https://github.com/iina/iina/issues/5399
            guard !loadedSubs.contains(sub) else { continue }
            loadedSubs.insert(sub)
            try checkTicket(currentTicket)
            loadExternalSubFile(sub, suppressError: true)
          }
          // set sub to the first one
          try checkTicket(currentTicket)
          setTrack(1, forType: .sub)
        }
        autoSearchOnlineSub(for: startedURL)
      } catch TicketExpiredError.ticketExpired {
        log("Background task stopping due to ticket expiration")
      } catch let err {
        log("Background task stopping due to error \(err.localizedDescription)", level: .error)
      }
      // This code must be queued to the main thread to avoid thread data races.
      DispatchQueue.main.async { [self] in
        backgroundTaskInUse = false
        log("Background task has stopped")
        // If the player is stopping then that process has been waiting for this background task to
        // finish. Call stop again to continue with the process of stopping this player. Stop must
        // also be called if mpv itself stopped the core (idle state). If IINA is quitting then the
        // shutdown process has been waiting for the task to end and shutdown must be called to
        // continue the process.
        if info.state == .stopping || info.state == .idle {
          stop()
        } else if info.state == .shuttingDown {
          shutdown()
        }
      }
    }
    events.emit(.fileStarted)
  }

  /// A [MPV_EVENT_FILE_LOADED](https://mpv.io/manual/stable/#command-interface-mpv-event-file-loaded)
  /// was received.
  ///
  /// This function is called right after the file is loaded. Should load all meta info here.
  /// - Important: The event may be received after IINA has started to stop and shutdown the core. The event must be ignored if
  ///         the player is no longer active.
  func fileLoaded(fileTransitionGeneration: UInt64? = nil) {
    guard info.state.active else { return }
    if let fileTransitionGeneration {
      currentFileTransitionGeneration = fileTransitionGeneration
    }
    log("File loaded")

    // mpv may apply file-local configuration after the initial CLI properties
    // were set. Reassert the requested silence before any load path resumes.
    AppDelegate.shared.applyCommandLineAudioPreference(to: self)

    info.state = .loaded

    // Showing the OSD refreshes playback timing, which synchronously reads mpv properties.
    // The loading hook can still be waiting on the main thread at START_FILE, so display the
    // filename only after FILE_LOADED confirms the loading hooks have completed.
    let startMessage = info.isNetworkResource ? info.currentURL?.absoluteString : info.currentURL?.lastPathComponent
    sendOSD(.fileStart(startMessage ?? "-"))

    // Must force drawing to cover the case where this player was previously used to play a video
    // and is now playing an audio file without an album cover and without using music mode.
    // See issue #5403.
    mainWindow.forceDraw("file loaded", always: true)

    // Get video size and set the initial window size
    let width = mpv.getInt(MPVProperty.width)
    let height = mpv.getInt(MPVProperty.height)
    let duration = mpv.getDouble(MPVProperty.duration)
    let pos = mpv.getDouble(MPVProperty.timePos)
    let remaining = Preference.bool(for: .scaleRemainingTime) ?
      mpv.getDouble(MPVProperty.playtimeRemainingFull) :
      mpv.getDouble(MPVProperty.timeRemainingFull)
    info.videoHeight = height
    info.videoWidth = width
    info.displayWidth = 0
    info.displayHeight = 0
    info.videoDuration = VideoTime(duration)
    if let filename = mpv.getString(MPVProperty.path) {
      info.setActiveCachedFile(filename)
      info.setCachedVideoDuration(filename, duration)
    }
    info.videoPosition = VideoTime(pos)
    info.videoRemaining = VideoTime(remaining)
    triedUsingExactSeekForCurrentFile = false
    checkUnsyncedWindowOptions()
    // generate thumbnails if window has loaded video
    if mainWindow.isVideoLoaded {
      generateThumbnails()
    }
    // call `trackListChanged` to load tracks and check whether need to switch to music mode
    trackListChanged()
    // Work around mpv selecting Apple's Positional Audio Codec when FFmpeg cannot decode it.
    // Newer iPhones can store a second, conventional audio track alongside the APAC spatial track.
    if info.aid == 0, info.audioTracks.count >= 2, info.audioTracks[0].codec == "apple_apac" {
      let fallbackTrack = info.audioTracks[1]
      log("Audio track 1 uses Apple Positional Audio Codec; switching to audio track \(fallbackTrack.id):\n" +
          info.audioTracks.map { String(describing: $0) }.joined(separator: "\n"), level: .warning)
      setTrack(fallbackTrack.id, forType: .audio)
    }
    refreshPlaylistPlaybackStatus(forceFullSnapshotIfNeeded: true)
    getChapters()
    // These property notifications can be delivered while an mpv loading hook is still running.
    // Their handlers intentionally avoid synchronous mpv reads during that phase, so resync their
    // current values now that FILE_LOADED makes those reads safe. This also catches a selected
    // CoreAudio/AirPlay device that disappeared during loading.
    chapterChanged()
    currentAoChanged()
    audioDeviceListChanged()
    syncAbLoop()
    refreshSyncUITimer()
    touchBarSupport.setupTouchBarUI()

    if info.aid == 0 {
      mainWindow.muteButton.isHidden = true
      mainWindow.volumeSlider.isHidden = true
    }

    if info.vid == 0 {
      notifyWindowVideoSizeChanged()
    }

    if self.isInMiniPlayer {
      miniPlayer.refreshArtworkVisibility()
      miniPlayer.handleVideoSizeChange()
    }

    // add to history
    if let url = info.currentURL {
      let duration = info.videoDuration ?? .zero
      let mediaTitle = mpv.getString(MPVProperty.mediaTitle)
      // Unfortunately the mpv media-title property returns the filename when there isn't a title.
      // Don't store a title unless the media actually has one.
      let titleToUse: String? = {
        guard let mediaTitle else { return nil }
        guard mediaTitle != url.lastPathComponent else { return nil }
        return mediaTitle
      }()
      HistoryController.shared.add(url, duration: duration.second, title: titleToUse,
                                   ignorePathInWatchLaterConfig)
      if Preference.bool(for: .recordRecentFiles) && Preference.bool(for: .trackAllFilesInRecentOpenMenu) {
        AppDelegate.shared.noteNewRecentDocumentURL(url)
      }
    }
    postNotification(.iinaFileLoaded)
    if mainWindow.loaded { mainWindow.liveCaptions.updateEligibility() }
    events.emit(.fileLoaded, data: info.currentURL?.absoluteString ?? "")

    Task { @MainActor in
      mainWindow.liveText.requestAnalysis()
    }
    airPlayAudio.fileLoaded(fileTransitionGeneration: currentFileTransitionGeneration)
  }

  func fileEnded(_ dueToStopCommand: Bool, fileTransitionGeneration: UInt64?,
                 playlistEntryID: Int64?) {
    airPlayAudio.fileEnded(fileTransitionGeneration: fileTransitionGeneration,
                           playlistEntryID: playlistEntryID)
    // if receive end-file when loading file, might be error
    // wait for idle
    if info.state == .loading || info.state == .starting {
      if !dueToStopCommand {
        receivedEndFileWhileLoading = true
      }
    } else {
      info.shouldAutoLoadFiles = false
    }
    MemoryUsage.shared.logUsage("after file ended")
  }

  func afChanged() {
    guard info.state.active else { return }
    postNotification(.iinaAFChanged)
  }

  func aidChanged(_ id: Int) {
    guard info.state.active else { return }
    info.aid = id
    airPlayAudio.audioTrackChanged()
    guard mainWindow.loaded else { return }
    mainWindow?.muteButton.isHidden = (info.aid == 0)
    mainWindow?.volumeSlider.isHidden = (info.aid == 0)
    postNotification(.iinaAIDChanged)
    sendOSD(.track(info.currentTrack(.audio) ?? .noneAudioTrack))
  }

  /// The mpv [audio-device-list](https://mpv.io/manual/stable/#command-interface-audio-device-list)
  /// property changed.
  /// - Important: The mpv [audio-device](https://mpv.io/manual/stable/#command-interface-audio-device)
  ///     property value is not guaranteed to reflect the audio device that is actually in use. When a selected device is removed the
  ///     value of this property continues to reflect the device that is no longer present even though `libmpv` has switched to
  ///     another audio device. This will cause the IINA `Audio Device` menu to malfunction. To handle the problematic behavior
  ///     of the `audio-device` property, whenever the device list changes this method checks if the device returned by
  ///     `audio-device` is present in the new list of audio devices. If the audio device cannot be found the `audio-device`
  ///     property is set to `auto` so that both IINA and mpv are in agreement on the selected audio device. For more information
  ///     see issue [#6034](https://github.com/iina/iina/issues/6034).
  func audioDeviceListChanged() {
    // The initial notification can arrive during an mpv loading hook. Do not synchronously query
    // mpv from the main thread until the file has finished loading.
    // mpv's own output is switched off while the AirPlay bridge carries the audio.
    guard info.state.loaded, !airPlayAudio.isEngaged else { return }
    let devices = getAudioDevices()
    let device = mpv.getString(MPVProperty.audioDevice)
    guard !devices.contains(where: {$0.name == device}) else { return }
    log("Selected audio device is no longer present, setting selected device to auto")
    setAudioDevice("auto")
  }

  func chapterChanged() {
    guard info.state.loaded else { return }
    info.chapter = Int(mpv.getInt(MPVProperty.chapter))
    syncUI(.time)
    postNotification(.iinaChapterListChanged)
    postNotification(.iinaMediaTitleChanged)
  }

  /// The mpv [current-ao](https://mpv.io/manual/stable/#command-interface-current-ao) property changed.
  ///
  /// When the audio output driver changes it may cause the currently selected audio device to be invalid because a mpv audio device
  /// is tied to a specific audio output driver. Attempt to find and configure the same audio device with the current audio output driver.
  func currentAoChanged() {
    guard info.state.loaded, !airPlayAudio.isEngaged else { return }
    guard let currentAo = mpv.getString(MPVProperty.currentAo),
          let audioDevice = mpv.getString(MPVProperty.audioDevice) else { return }
    let device = MPVAudioDevice(desc: "", name: audioDevice)
    let invalid = currentAo == "coreaudio" ? "avfoundation" : "coreaudio"
    guard device.driver == invalid else { return }
    let replacement = MPVAudioDevice(device, currentAo)
    let audioDevices = getAudioDevices()
    // Make certain the replacement device is in the list of audio devices.
    let found = audioDevices.contains { $0.name == replacement.name }
    guard found else {
      // Should not occur.
      log("Failed to find replacement audio device \(replacement.name) in:\n  \(audioDevices)",
          level: .error)
      return
    }
    log("""
        Audio output driver changed to \(currentAo), changing audio device
          from \(audioDevice)
          to \(replacement.name)
        """)
    mpv.setString(MPVProperty.audioDevice, replacement.name)
  }

  func fullscreenChanged() {
    guard !AppDelegate.shared.isHeadlessCommandLineMode,
          mainWindow.loaded, info.state.loaded else { return }
    let fs = mpv.getFlag(MPVOption.Window.fullscreen)
    if fs != mainWindow.fsState.isFullscreen {
      mainWindow.toggleWindowFullScreen()
    }
  }

  func idleActiveChanged() {
    // A property event may already be queued when application shutdown begins. Do not let its
    // delayed main-thread callback replace the terminal state and cancel the shutdown drain.
    guard info.state != .shuttingDown, info.state != .shutDown else { return }
    if receivedEndFileWhileLoading && info.state == .starting {
      DispatchQueue.main.async { [unowned self] in
        currentController.close()
        if AppDelegate.shared.openURLWindow.window?.isVisible == true {
          AppDelegate.shared.openURLWindow.failedToLoadURL()
        } else if AppDelegate.shared.isHeadlessCommandLineMode {
          Logger.log("Failed to open media in headless mode", level: .error)
        } else {
          Utility.showAlert("error_open")
        }
      }
      info.currentURL = nil
      info.setActiveCachedFile(nil)
      info.isNetworkResource = false
    }
    receivedEndFileWhileLoading = false
    // close the window if stopped
    if info.state.loaded ||  // stopped by mpv
        (info.state == .stopping && (currentWindow?.isVisible ?? false)) {  // user sent stop command
      DispatchQueue.main.async {
        self.currentController.close()
      }
    }
    if info.state != .loading {
      log("Playback has stopped")
      info.state = .idle
      airPlayAudio.stopPlayback()
      postNotification(.iinaPlayerStopped)
      schedulePlaylistSnapshotRefresh()
      if let pendingUrl {
        self.pendingUrl = nil
        log("Processing pending open")
        open(pendingUrl, shouldAutoLoad: pendingAutoLoad)
      }
    }
  }

  func mediaTitleChanged() {
    guard info.state.loaded else { return }
    postNotification(.iinaMediaTitleChanged)
  }

  func ontopChanged() {
    guard mainWindow.loaded, info.state.loaded else { return }
    let ontop = mpv.getFlag(MPVOption.Window.ontop)
    if ontop != mainWindow.isOntop {
      mainWindow.setWindowFloatingOnTop(ontop)
    }
  }

  func pauseChanged(_ paused: Bool) {
    guard mainWindow.loaded, info.state.loaded else { return }
    airPlayAudio.pauseChanged(paused)
    if (info.state == .paused) != paused {
      sendOSD(paused ? .pause : .resume)
      // The NowPlayingInfoManager is notified when playback is paused or resumed. The video
      // position must be updated before notifying the manager.
      syncUITime()
      info.state = paused ? .paused : .playing
      if mainWindow.loaded { mainWindow.liveCaptions.pauseChanged(paused) }
      refreshSyncUITimer()
      // Follow energy efficiency best practices and ensure IINA is absolutely idle when the video
      // is paused to avoid wasting energy with needless processing. If paused shutdown the timer
      // that synchronizes the UI and the high priority display link thread.
      if paused {
        mainWindow.videoView.displayIdle()
      } else {
        mainWindow.videoView.displayActive()
      }
    }
    if Preference.bool(for: .alwaysFloatOnTop) {
      mainWindow.setWindowFloatingOnTop(!paused)
    }
    syncUI(.playButton)

    Task { @MainActor in
      if paused {
        mainWindow.liveText.requestAnalysis()
      } else {
        mainWindow.liveText.clearAnalysis()
      }
    }
  }

  func playbackRestarted() {
    log("Playback restarted")

    // Important to synchronize the time as mpv may slightly alter the playback position during a
    // restart even while paused. See issue #5337.
    syncUI(.time)
    airPlayAudio.playbackRestarted()
    reloadSavedIINAfilters()

    // The new video's size is guaranteed to be available. Reset the flags used for window resizing.
    // We can't put this in MPV_EVENT_VIDEO_RECONFIG because it can be emitted with the old video's size
    // after switching to a new video.
    // We should keep these flags until a MPV_EVENT_VIDEO_RECONFIG with the new video's size.
    info.justOpenedFile = false
    info.justStartedFile = false

    NowPlayingInfoManager.shared.updateInfo()

    Task { @MainActor in
      mainWindow.liveText.clearAnalysis()
      mainWindow.liveText.requestAnalysis()
    }

    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.info.disableOSDForFileLoading = false }
  }

  func refreshEdrMode() {
    guard mainWindow.loaded else { return }
    // No need to refresh if playback is being stopped. Must not attempt to refresh if mpv is
    // terminating as accessing mpv once shutdown has been initiated can trigger a crash.
    guard info.state.active else { return }
    mainWindow.videoView.refreshEdrMode()
  }

  func secondarySubDelayChanged(_ delay: Double) {
    info.secondarySubDelay = delay
    sendOSD(.secondSubDelay(delay))
    postNotification(.iinaSubDelayChanged)
  }

  func secondarySubPosChanged(_ position: Double) {
    info.secondarySubPos = position
    sendOSD(.secondSubPos(position))
    postNotification(.iinaSubPositionChanged)
  }

  func secondarySidChanged(_ id: Int) {
    guard info.state.active else { return }
    info.secondSid = id
    postNotification(.iinaSIDChanged)
    sendOSD(.track(info.currentTrack(.secondSub) ?? .noneSubTrack))
    if isInMiniPlayer {
      miniPlayer.refreshArtworkVisibility()
    }
  }

  func secondSubVisibilityChanged(_ visible: Bool) {
    guard info.isSecondSubVisible != visible else { return }
    info.isSecondSubVisible = visible
    sendOSD(visible ? .secondSubVisible : .secondSubHidden)
    postNotification(.iinaSubVisibilityChanged)
    if isInMiniPlayer {
      miniPlayer.refreshArtworkVisibility()
    }
  }

  func sidChanged(_ id: Int) {
    guard info.state.active else { return }
    info.sid = id
    postNotification(.iinaSIDChanged)
    sendOSD(.track(info.currentTrack(.sub) ?? .noneSubTrack))
    if isInMiniPlayer {
      miniPlayer.refreshArtworkVisibility()
    }
    Task { @MainActor in
      mainWindow.liveText.clearAnalysis()
      mainWindow.liveText.requestAnalysis()
    }
  }

  func subScaleChanged(_ scale: Double) {
    guard scale != 0 else { return }
    info.subScale = scale
    let displayValue = scale >= 1 ? scale : -1 / scale
    let truncated = round(displayValue * 100) / 100
    sendOSD(.subScale(truncated))
    postNotification(.iinaSubScaleChanged)
  }

  func speedChanged(_ speed: Double, osdMode: AirPlayTimingOSDMode = .automatic) {
    guard info.state.active else { return }
    info.playSpeed = speed
    switch osdMode {
    case .none:
      break
    case .bar:
      sendOSD(.speedBarOnly(speed))
    case .messageAndBar:
      sendOSD(.speedBar(speed))
    case .automatic, .message:
      sendOSD(.speed(speed))
    }
    mainWindow.updateSpeedLabel(speed: speed)
    postNotification(.iinaSpeedChanged)
    NowPlayingInfoManager.shared.updateInfo()
  }

  func subDelayChanged(_ delay: Double) {
    info.subDelay = delay
    sendOSD(.subDelay(delay))
    postNotification(.iinaSubDelayChanged)
  }

  func subPosChanged(_ position: Double) {
    info.subPos = position
    sendOSD(.subPos(position))
    postNotification(.iinaSubPositionChanged)
  }

  func subVisibilityChanged(_ visible: Bool) {
    guard info.isSubVisible != visible else { return }
    info.isSubVisible = visible
    sendOSD(visible ? .subVisible : .subHidden)
    postNotification(.iinaSubVisibilityChanged)
    if isInMiniPlayer {
      miniPlayer.refreshArtworkVisibility()
    }
  }

  func trackListChanged(_ tracks: [[String: Any]]? = nil) {
    // No need to process track list changes if playback is being stopped. Must not process track
    // list changes if mpv is terminating as accessing mpv once shutdown has been initiated can
    // trigger a crash.
    guard info.state.active else { return }
    log("Track list changed")
    if let tracks {
      setTrackInfo(tracks)
    } else {
      // File-loaded has already passed mpv's loading hooks, so a final snapshot is safe here.
      getTrackInfo()
      getSelectedTracks()
    }
    airPlayAudio.audioTrackChanged()
    // Property changes are delivered before mpv's loading hooks have necessarily completed.
    // Keep the snapshot, then let fileLoaded() perform UI and metadata work when queries are safe.
    guard info.state.loaded else { return }
    let audioStatus = info.isAudio

    // Now Playing is first updated when the file starts, before the track list is known, so the
    // media is treated as video and the artist and album are omitted. Update it again now.
    if self == PlayerCore.lastActive {
      NowPlayingInfoManager.shared.updateInfo(withTitle: true)
    }

    // if need to switch to music mode
    if Preference.bool(for: .autoSwitchToMusicMode) {
      if overrideAutoSwitchToMusicMode {
        log("Skipping music mode auto-switch because overrideAutoSwitchToMusicMode is true", level: .verbose)
      } else if audioStatus == .isAudio && !isInMiniPlayer && !mainWindow.fsState.isFullscreen {
        log("Current media is audio: auto-switching to mini player")
        switchToMiniPlayer(automatically: true, showMiniPlayer: false)
      } else if audioStatus == .notAudio && isInMiniPlayer {
        log("Current media is not audio: auto-switching to normal window")
        switchBackFromMiniPlayer(automatically: true, showMainWindow: false)
      }
    }

    if isInMiniPlayer {
      miniPlayer.refreshArtworkVisibility()
      miniPlayer.handleVideoSizeChange()
    }

    postNotification(.iinaTracklistChanged)
    if mainWindow.loaded { mainWindow.liveCaptions.updateEligibility() }
  }

  func onVideoReconfig() {
    // If loading file, video reconfig can return 0 width and height
    guard info.state.loaded else { return }
    var dwidth = mpv.getInt(MPVProperty.dwidth)
    var dheight = mpv.getInt(MPVProperty.dheight)
    if info.rotation == 90 || info.rotation == 270 {
      swap(&dwidth, &dheight)
    }
    if dwidth != info.displayWidth! || dheight != info.displayHeight! {
      // filter the last video-reconfig event before quit
      if dwidth == 0 && dheight == 0 && mpv.getFlag(MPVProperty.coreIdle) { return }
      // video size changed
      info.displayWidth = dwidth
      info.displayHeight = dheight
      notifyWindowVideoSizeChanged()
    }
  }

  func vfChanged() {
    guard info.state.active else { return }
    postNotification(.iinaVFChanged)
  }

  func vidChanged(_ id: Int) {
    guard info.state.active else { return }
    info.vid = id
    postNotification(.iinaVIDChanged)
    sendOSD(.track(info.currentTrack(.video) ?? .noneVideoTrack))
    if mainWindow.loaded { mainWindow.liveCaptions.updateEligibility() }
    if isInMiniPlayer {
      miniPlayer.refreshArtworkVisibility()
      miniPlayer.handleVideoSizeChange()
    }

  }

  func windowScaleChanged() {
    guard mainWindow.loaded, info.state.loaded else { return }
    let windowScale = mpv.getDouble(MPVOption.Window.windowScale)
    if fabs(windowScale - info.cachedWindowScale) > 10e-10 {
      mainWindow.setWindowScale(windowScale)
    }
  }

  private func autoSearchOnlineSub(for expectedURL: URL?) {
    guard let expectedURL else { return }
    // Keep the small post-load settling delay without blocking the serial background queue. A
    // Thread.sleep here accumulated one half-second task per fast playlist transition, retaining
    // the player and delaying queued stop/shutdown work even when automatic search was disabled.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
      guard let self, self.info.state.active, self.info.currentURL == expectedURL,
            Preference.bool(for: .autoSearchOnlineSub), !self.info.isNetworkResource,
            (self.info.videoDuration?.second ?? 0.0) >= Preference.double(for: .autoSearchThreshold) * 60,
            self.info.subTracks.isEmpty, SubDL.apiKey != nil else { return }
      let item = NSMenuItem()
      item.representedObject = OnlineSubtitle.Providers.subDL.id
      self.mainWindow.menuActionHandler.menuFindOnlineSub(item)
    }
  }
  /**
   Add files in the same folder to playlist.
   It basically follows the following steps:
   - Get all files in current folder. Group and sort videos and audios, and add them to playlist.
   - Scan subtitles from search paths, combined with subs got in previous step.
   - Try match videos and subs by series and filename.
   - For unmatched videos and subs, perform fuzzy (but slow, O(n^2)) match for them.

   **Remark**:

   This method is expected to be executed in `backgroundQueue` (see `backgroundQueueTicket`).
   Therefore accesses to `self.info` and mpv playlist must be guarded.
   */
  private func autoLoadFilesInCurrentFolder(ticket: Int) throws {
    try AutoFileMatcher(player: self, ticket: ticket).startMatching()
  }

  /**
   Checks unsynchronized window options, such as those set via mpv before window loaded.

   These options currently include fullscreen and ontop.
   */
  private func checkUnsyncedWindowOptions() {
    guard mainWindow.loaded else { return }

    let fs = mpv.getFlag(MPVOption.Window.fullscreen)
    if !AppDelegate.shared.isHeadlessCommandLineMode,
       fs != mainWindow.fsState.isFullscreen {
      DispatchQueue.main.async {
        self.mainWindow.toggleWindowFullScreen()
      }
    }

    let ontop = mpv.getFlag(MPVOption.Window.ontop)
    if ontop != mainWindow.isOntop {
      DispatchQueue.main.async {
        self.mainWindow.setWindowFloatingOnTop(ontop, updateOnTopStatus: false)
      }
    }
  }

  // MARK: - Sync with UI in MainWindow

  /// Assess the need for the timer that synchronizes the UI and start or stop it as needed.
  ///
  /// Call this when `syncUITimer` may need to be started, stopped, or needs its interval changed. It will figure out the correct action.
  ///
  /// This method is required to adhere to the best practices in the [Energy Efficiency Guide for Mac Apps](https://developer.apple.com/library/archive/documentation/Performance/Conceptual/power_efficiency_guidelines_osx/UsingEfficientGraphics.html#//apple_ref/doc/uid/TP40013929-CH27-SW1)
  /// that call for an app to avoid needless energy use. [Minimizing Timer Usage](https://developer.apple.com/library/archive/documentation/Performance/Conceptual/power_efficiency_guidelines_osx/Timers.html#//apple_ref/doc/uid/TP40013929-CH5-SW1) is one of the recommended best practices.
  /// - Important: Make sure that any state variables (e.g., `info.isPaused`, `isInMiniPlayer`,  etc.) are set *before*
  ///     calling this method, not after, so that it makes the correct decisions.
  func refreshSyncUITimer() {
    // Check if timer should start/restart

    let useTimer: Bool
    if !info.state.active {
      useTimer = false
    } else if info.state == .paused {
      // Ensure IINA is absolutely idle when the video is paused.
      useTimer = false
    } else if needsTouchBar && TouchBarSettings.shared.showAppControls || isInMiniPlayer {
      // The timer can't be stopped if the mini player is being used as it always displays the OSC
      // or if the timer is updating the information being displayed in the Touch Bar.
      useTimer = true
    } else if info.isNetworkResource {
      // May need to show, hide, or update buffering indicator at any time.
      useTimer = true
    } else {
      // Need if fadeable views or OSD are visible.
      useTimer = mainWindow.isUITimerNeeded()
    }

    let timeInterval = TimeInterval(DurationDisplayTextField.precision >= 2 ? AppData.syncTimePreciseInterval : AppData.syncTimeInterval)

    /// Invalidate existing timer:
    /// - if no longer needed
    /// - if still needed but need to change the `timeInterval`
    var wasTimerRunning = false
    if let existingTimer = self.syncUITimer, existingTimer.isValid {
      if useTimer && timeInterval == existingTimer.timeInterval {
        /// Don't restart the existing timer if not needed, because restarting will ignore any time it has
        /// already spent waiting, and could in theory result in a small visual jump (more so for long intervals).

        // Uncomment for debugging (too many calls)
//        Logger.log("SyncUITimer already running, no change needed", level: .verbose, subsystem: subsystem)
        return
      } else {
        wasTimerRunning = true
        existingTimer.invalidate()
        self.syncUITimer = nil
      }
    }

    if Logger.isEmitting(.verbose) {
      var summary = wasTimerRunning ? (useTimer ? "restarting" : "didStop") : (useTimer ? "starting" : "notNeeded")
      if summary != "notNeeded" {  // too many calls; try not to flood the log
        if useTimer {
          summary += ", timeInterval \(timeInterval)"
        }
        Logger.log("SyncUITimer \(summary). Player={state:\(info.state) network:\(info.isNetworkResource) mini:\(isInMiniPlayer) touchBar:\(needsTouchBar)}",
                   level: .verbose, subsystem: subsystem)
      }
    }

    // When fadeable views are hidden the time can get out of sync. This method will be called when
    // the view becomes visible to sync the time. If the timer was not running the view must be
    // updated now. Playback may be paused. If that is the case then the timer will not be started.
    if !wasTimerRunning {
      syncUITime()
    }

    guard useTimer else { return }

    // Timer will start
    syncUITimer = Timer.scheduledTimerInCommonMode(
      timeInterval: timeInterval,
      target: self,
      selector: #selector(self.syncUITime),
    )
  }

  func notifyWindowVideoSizeChanged() {
    currentController.handleVideoSizeChange()
    if currentController.pendingShow {
      currentController.pendingShow = false
      if !AppDelegate.shared.isHeadlessCommandLineMode {
        currentController.showWindow(self)
        AppDelegate.shared.openURLWindow.close()
      }
    }
    if info.state == .loaded {
      // If the media was loaded manually then playback was paused to avoid audio starting to play
      // before video is ready to be displayed. Now that the video is ready playback can be resumed
      // unless the IINA "Pause" setting is enabled under "When media is opened".
      let paused = mpv.getFlag(MPVOption.PlaybackControl.pause)
      if paused, !Preference.bool(for: .pauseWhenOpen)  {
        log("Resuming playback now that file has been loaded")
        mainWindow.videoView.displayActive()
        mpv.setFlag(MPVOption.PlaybackControl.pause, false, level: .verbose)
      }
      info.state = Preference.bool(for: .pauseWhenOpen) ? .paused : .playing
      if mainWindow.loaded { mainWindow.liveCaptions.updateEligibility() }
      syncUI(.playButton)
      if !AppDelegate.shared.isHeadlessCommandLineMode,
         Preference.bool(for: .fullScreenWhenOpen) && !mainWindow.fsState.isFullscreen && !isInMiniPlayer {
        mainWindow.toggleWindowFullScreen()
      }
    }
  }

  /// Synchronize the video position cached in the `info.videoPosition` property.
  ///
  /// This method updates the `PlaybackInfo.videoPosition` property.  If the video is being streamed `videoDuration` will
  /// also be updated.
  /// - Important: When the end of a video file is reached mpv does not update the value of the property
  ///     [time-pos](https://mpv.io/manual/stable/#command-interface-time-pos), leaving it reflecting the position
  ///     of the last frame of the video. This is especially noticeable if the onscreen controller time labels are configured to show
  ///     milliseconds. Due to this behavior of the `time-pos` property, this method checks to see of the end of the video has been
  ///     reached and if so, sets `videoPosition` to match `videoDuration`.
  private func syncPosition() {
    if info.isNetworkResource {
      info.videoDuration?.second = mpv.getDouble(MPVProperty.duration)
    }
    let eofReached = mpv.getFlag(MPVProperty.eofReached)
    if eofReached, let duration = info.videoDuration?.second {
      info.videoPosition?.second = duration
    } else {
      info.videoPosition?.second = mpv.getDouble(MPVProperty.timePos)
    }
    info.constrainVideoPosition()
  }

  /// Synchronize the cached video position if the timer that updates the cache is not running.
  ///
  /// When portions of the UI that need the video position are visible (OSC, OSD), `syncUITimer` keeps the
  /// `info.videoPosition` property synchronized with mpv. Code outside of the UI needs to call this method before accessing
  /// the position to ensure the cache is up to date when the timer is not running..
  func syncPositionIfNeeded() {
    if let syncUITimer, syncUITimer.isValid { return }
    guard info.state.active else { return }
    syncPosition()
  }

  // difficult to use option set
  enum SyncUIOption {
    case time
    case playButton
    case volume
  }

  @objc func syncUITime() {
    syncUI(.time)
  }

  func syncUI(_ options: [SyncUIOption]) {
    for option in options {
      syncUI(option)
    }
  }

  func syncUI(_ option: SyncUIOption) {
    // If window is not loaded or stopping or shutting down, ignore.
    guard mainWindow.loaded, info.state.active else { return }
    // This is too noisy and making verbose logs unreadable. Please uncomment when debugging syncing related issues.
    // log("Syncing UI \(option)", level: .verbose)

    switch option {

    case .time:
      let isNetworkStream = info.isNetworkResource
      syncPosition()
      info.videoRemaining?.second = Preference.bool(for: .scaleRemainingTime) ?
      mpv.getDouble(MPVProperty.playtimeRemainingFull) :
      mpv.getDouble(MPVProperty.timeRemainingFull)
      if isNetworkStream {
        // Update cache info
        info.pausedForCache = mpv.getFlag(MPVProperty.pausedForCache)
        let cacheState = mpv.getNode(MPVProperty.demuxerCacheState) as? [String: Any] ?? [:]
        info.cacheUsed = Int(cacheState["fw-bytes"] as? Int64 ?? 0)
        info.cacheSpeed = Int(cacheState["raw-input-rate"] as? Int64 ?? 0)
        info.cacheTime = mpv.getInt(MPVProperty.demuxerCacheTime)
        info.bufferingState = mpv.getInt(MPVProperty.cacheBufferingState)
      }
      DispatchQueue.main.async { [self] in
        currentController.updatePlayTime(withDuration: isNetworkStream, andProgressBar: true)
        if !self.isInMiniPlayer && mainWindow.fsState.isFullscreen && mainWindow.displayTimeAndBatteryInFullScreen && !mainWindow.additionalInfoView.isHidden {
          self.mainWindow.additionalInfoView.update()
        }
        if isNetworkStream {
          self.mainWindow.bufferIndicatorView.updateNetworkState()
        }
      }

    case .playButton:
      DispatchQueue.main.async { [self] in
        currentController.updatePlayButtonState(paused: info.state == .paused)
        touchBarSupport.updateTouchBarPlayBtn()
      }

    case .volume:
      DispatchQueue.main.async {
        self.currentController.updateVolume()
      }
    }
  }

  func sendOSD(_ osd: OSDMessage, autoHide: Bool = true, forcedTimeout: Float? = nil, accessoryView: NSView? = nil, context: Any? = nil, external: Bool = false, presentationCheck: (() -> Bool)? = nil, onDisplayed: ((Bool) -> Void)? = nil) {
    // querying `mainWindow.isWindowLoaded` will initialize mainWindow unexpectedly
    guard !isInMiniPlayer, mainWindow.loaded, info.state.loaded,
          Preference.bool(for: .enableOSD) || osd.alwaysEnabled, !osd.isDisabled else {
      if let onDisplayed {
        DispatchQueue.main.async { onDisplayed(false) }
      }
      return
    }
    if info.disableOSDForFileLoading && !external {
      guard case .fileStart = osd else {
        if let onDisplayed {
          DispatchQueue.main.async { onDisplayed(false) }
        }
        return
      }
    }
    DispatchQueue.main.async {
      guard presentationCheck?() ?? true else {
        onDisplayed?(false)
        return
      }
      let displayed = self.mainWindow.displayOSD(osd,
                                                 autoHide: autoHide,
                                                 forcedTimeout: forcedTimeout,
                                                 accessoryView: accessoryView,
                                                 context: context)
      onDisplayed?(displayed)
    }
  }

  func hideOSD() {
    DispatchQueue.main.async {
      self.mainWindow.hideOSD()
    }
  }

  func generateThumbnails() {
    log("Getting thumbnails")
    info.thumbnailsReady = false
    info.$thumbnails.withLock { $0.removeAll(keepingCapacity: false) }
    info.thumbnailsProgress = 0
    DispatchQueue.main.async {
      self.touchBarSupport.touchBarPlaySlider?.resetCachedThumbnails()
    }
    guard let videoWidth = info.videoWidth, videoWidth > 0,
          let videoHeight = info.videoHeight, videoHeight > 0 else {
      log("...stopped because file has no video stream", level: .debug)
      return
    }
    guard !info.isNetworkResource, let url = info.currentURL else {
      log("...stopped because cannot get file path", level: .warning)
      return
    }
    if !Preference.bool(for: .enableThumbnailForRemoteFiles) {
      if let attrs = try? url.resourceValues(forKeys: Set([.volumeIsLocalKey])), !attrs.volumeIsLocal! {
        log("...stopped because file is on a mounted remote drive", level: .warning)
        return
      }
    }
    if Preference.bool(for: .enableThumbnailPreview) {
      if let cacheName = info.mpvMd5, ThumbnailCache.fileIsCached(forName: cacheName, forVideo: info.currentURL) {
        log("Found thumbnail cache")
        thumbnailQueue.async { [weak self] in
          guard let self else { return }
          if let thumbnails = ThumbnailCache.read(forName: cacheName) {
            DispatchQueue.main.async { [weak self] in
              guard let self, self.info.currentURL == url,
                    self.info.mpvMd5 == cacheName, self.info.state.active else { return }
              self.info.thumbnails = thumbnails
              self.info.thumbnailsReady = true
              self.info.thumbnailsProgress = 1
              self.refreshTouchBarSlider()
              NowPlayingInfoManager.shared.updateInfo()
            }
          } else {
            self.log("Cannot read thumbnail from cache", level: .error)
          }
        }
      } else {
        log("Request new thumbnails")
        ffmpegController.generateThumbnail(
          forFile: url.path,
          thumbWidth:Int32(Preference.integer(for: .thumbnailWidth)) * 2
        )
      }
    }
  }

  func makeTouchBar() -> NSTouchBar {
    log("Activating Touch Bar")
    needsTouchBar = true
    // The timer that synchronizes the UI is shutdown to conserve energy when the OSC is hidden.
    // However the timer can't be stopped if it is needed to update the information being displayed
    // in the touch bar. If currently playing make sure the timer is running.
    refreshSyncUITimer()
    return touchBarSupport.touchBar
  }

  func refreshTouchBarSlider() {
    DispatchQueue.main.async {
      self.touchBarSupport.touchBarPlaySlider?.needsDisplay = true
    }
  }

  // MARK: - Getting info

  func getTrackInfo() {
    let raw = mpv.getNode(MPVProperty.trackList)
    guard let tracks = raw as? [[String: Any]] else {
      log("Cast of mpv node failed while getting track list: \(String(describing: raw))", level: .error)
      return
    }
    setTrackInfo(tracks)
  }

  private func setTrackInfo(_ tracks: [[String: Any]]) {
    info.audioTracks.removeAll(keepingCapacity: true)
    info.videoTracks.removeAll(keepingCapacity: true)
    info.$subTracks.withLock {
      $0.removeAll(keepingCapacity: true)
      for dict in tracks {
        guard let track = MPVTrack(dict) else {
          // Internal error, should not occur.
          log("Unable to construct MPVTrack from mpv node map: \(dict)", level: .error)
          continue
        }
        // add to lists
        switch track.type {
        case .audio:
          info.audioTracks.append(track)
        case .video:
          info.videoTracks.append(track)
        case .sub:
          $0.append(track)
        default:
          break
        }
      }
    }
  }

  func getSelectedTracks() {
    info.aid = mpv.getInt(MPVOption.TrackSelection.aid)
    info.vid = mpv.getInt(MPVOption.TrackSelection.vid)
    info.sid = mpv.getInt(MPVOption.TrackSelection.sid)
    info.secondSid = mpv.getInt(MPVOption.Subtitles.secondarySid)
  }

  @discardableResult
  func getPlaylist() -> Bool {
    refreshPlaylistSnapshot(retryCount: 0)
  }

  private func refreshPlaylistSnapshot(retryCount: Int) -> Bool {
    // mpv property reads on the main thread can deadlock while a file-loading hook is waiting for
    // main-thread work. FILE_LOADED and idle-active both mark safe points for a full snapshot.
    let readState = playlistSnapshotStateLock.withLock {
      () -> (revision: UInt64, generation: UInt64, mutationInProgress: Bool,
             loadTransitionInProgress: Bool) in
      playlistSnapshotReadRevision &+= 1
      return (playlistSnapshotReadRevision, playlistChangeGeneration, playlistMutationsInProgress > 0,
              !playlistLoadTransitionTokens.isEmpty)
    }
    guard MPVPlaylistItem.canReadFullPlaylistSnapshot(isLoaded: info.state.loaded,
                                                      isIdle: info.state == .idle,
                                                      isLoadTransitioning: readState.loadTransitionInProgress),
          !readState.mutationInProgress, !readState.loadTransitionInProgress else {
      schedulePlaylistSnapshotRefresh(retryCount: retryCount + 1)
      return false
    }
    guard let playlistCount = mpv.getIntIfAvailable(MPVProperty.playlistCount), playlistCount >= 0 else {
      schedulePlaylistSnapshotRefresh(retryCount: retryCount + 1)
      return false
    }
    var currentIndex = -1
    var playingIndex = -1
    guard let refreshedPlaylist = MPVPlaylistItem.makeSnapshot(count: playlistCount, readRow: { index in
      let isCurrent = mpv.getFlag(MPVProperty.playlistNCurrent(index))
      let isPlaying = mpv.getFlag(MPVProperty.playlistNPlaying(index))
      if isCurrent { currentIndex = index }
      if isPlaying { playingIndex = index }
      guard let filename = mpv.getString(MPVProperty.playlistNFilename(index)) else { return nil }
      return MPVPlaylistItem(filename: filename,
                             isCurrent: isCurrent,
                             isPlaying: isPlaying,
                             title: mpv.getString(MPVProperty.playlistNTitle(index)))
    }) else {
      schedulePlaylistSnapshotRefresh(retryCount: retryCount + 1)
      return false
    }
    let committed = playlistSnapshotStateLock.withLock { () -> Bool in
      guard playlistMutationsInProgress == 0, playlistLoadTransitionTokens.isEmpty,
            MPVPlaylistItem.canCommitPlaylistSnapshot(readRevision: readState.revision,
                                                      currentReadRevision: playlistSnapshotReadRevision,
                                                      snapshotGeneration: readState.generation,
                                                      currentGeneration: playlistChangeGeneration) else { return false }
      info.replacePlaylistSnapshot(refreshedPlaylist, generation: readState.generation)
      playlistCurrentIndex = currentIndex
      playlistPlayingIndex = playingIndex
      playlistSnapshotGeneration = readState.generation
      if playlistChangeGeneration != readState.generation {
        info.invalidatePlaylistSnapshot()
        playlistSnapshotGeneration = UInt64.max
        return false
      }
      return true
    }
    guard committed else {
      schedulePlaylistSnapshotRefresh(retryCount: retryCount + 1)
      return false
    }
    return true
  }

  /// mpv has completed loading the selected entry. Reuse the playlist snapshot when its structure
  /// is unchanged and update only the current/playing rows; otherwise fall back to a full refresh.
  @discardableResult
  private func refreshPlaylistPlaybackStatus(forceFullSnapshotIfNeeded: Bool = false) -> Bool {
    let readState = playlistSnapshotStateLock.withLock {
      () -> (revision: UInt64, generation: UInt64, mutationInProgress: Bool,
             loadTransitionInProgress: Bool) in
      playlistSnapshotReadRevision &+= 1
      return (playlistSnapshotReadRevision, playlistChangeGeneration, playlistMutationsInProgress > 0,
              !playlistLoadTransitionTokens.isEmpty)
    }
    guard !readState.mutationInProgress, !readState.loadTransitionInProgress else {
      schedulePlaylistSnapshotRefresh()
      return false
    }
    guard let playlistCount = mpv.getIntIfAvailable(MPVProperty.playlistCount),
          let currentIndex = mpv.getIntIfAvailable(MPVProperty.playlistCurrentPos),
          let playingIndex = mpv.getIntIfAvailable(MPVProperty.playlistPlayingPos),
          playlistCount >= 0 else {
      if forceFullSnapshotIfNeeded { getPlaylist() } else { schedulePlaylistSnapshotRefresh() }
      return false
    }
    let titleUpdates = Set([currentIndex, playingIndex])
      .filter { (0..<playlistCount).contains($0) }
      .map { MPVPlaylistTitleUpdate(index: $0, title: mpv.getString(MPVProperty.playlistNTitle($0))) }
    let refreshed = playlistSnapshotStateLock.withLock {
      guard playlistMutationsInProgress == 0, playlistLoadTransitionTokens.isEmpty,
            MPVPlaylistItem.canCommitPlaylistSnapshot(readRevision: readState.revision,
                                                      currentReadRevision: playlistSnapshotReadRevision,
                                                      snapshotGeneration: readState.generation,
                                                      currentGeneration: playlistChangeGeneration) else { return false }
      return info.$playlist.withLock { playlist in
        guard MPVPlaylistItem.canReusePlaybackSnapshot(snapshotGeneration: playlistSnapshotGeneration,
                                                        currentGeneration: readState.generation,
                                                        cachedCount: playlist.count,
                                                        currentCount: playlistCount),
              MPVPlaylistItem.refreshPlaybackFlags(in: &playlist,
                                                  previousCurrentIndex: playlistCurrentIndex,
                                                  previousPlayingIndex: playlistPlayingIndex,
                                                  currentIndex: currentIndex,
                                                  playingIndex: playingIndex,
                                                  titleUpdates: titleUpdates) != nil else { return false }
        playlistCurrentIndex = currentIndex
        playlistPlayingIndex = playingIndex
        return true
      }
    }
    guard refreshed, playlistChangeGeneration == readState.generation else {
      if forceFullSnapshotIfNeeded { getPlaylist() } else { schedulePlaylistSnapshotRefresh() }
      return false
    }
    return true
  }

  func getChapters() {
    log("Reloading chapter list", level: .verbose)
    var chapters: [MPVChapter] = []
    let chapterCount = mpv.getInt(MPVProperty.chapterListCount)
    for index in 0..<chapterCount {
      let chapter = MPVChapter(title:     mpv.getString(MPVProperty.chapterListNTitle(index)),
                               startTime: mpv.getDouble(MPVProperty.chapterListNTime(index)),
                               index:     index)
      chapters.append(chapter)
    }
    // Instead of modifying existing list, overwrite reference to prev list.
    // This will avoid concurrent modification crashes
    info.chapters = chapters

    postNotification(.iinaChapterListChanged)
  }

  // MARK: - Notifications

  private func advancePlaylistChangeGeneration() {
    playlistSnapshotStateLock.withLock {
      $playlistChangeGeneration.withLock { $0 &+= 1 }
    }
  }

  /// Raw plugin commands can reorder or replace playlist entries without changing its count.
  /// Invalidate immediately, then refresh the sidebar only after mpv is out of a load transition.
  func playlistStructureWillChange() {
    playlistSnapshotStateLock.withLock {
      $playlistChangeGeneration.withLock { $0 &+= 1 }
      playlistMutationsInProgress += 1
      info.invalidatePlaylistSnapshot()
    }
    invalidatePlaylistRefreshSchedule()
  }

  func playlistStructureDidChange() {
    // Reject reads that began after WillChange but before mpv completed its mutation.
    playlistSnapshotStateLock.withLock {
      $playlistChangeGeneration.withLock { $0 &+= 1 }
      playlistMutationsInProgress = max(0, playlistMutationsInProgress - 1)
      info.invalidatePlaylistSnapshot()
    }
    schedulePlaylistSnapshotRefresh()
  }

  /// START_FILE arrives before mpv's loading hooks. Keep all playlist property reads deferred until
  /// FILE_LOADED or END_FILE has completed its main-thread state update.
  @discardableResult
  func playlistLoadDidStart() -> UInt64 {
    let token = playlistSnapshotStateLock.withLock { () -> UInt64 in
      $playlistChangeGeneration.withLock { $0 &+= 1 }
      playlistLoadTransitionCounter &+= 1
      playlistLoadTransitionTokens.insert(playlistLoadTransitionCounter)
      return playlistLoadTransitionCounter
    }
    invalidatePlaylistRefreshSchedule()
    DispatchQueue.main.async { [weak self] in self?.info.invalidatePlaylistSnapshot() }
    return token
  }

  func playlistLoadDidFinish(_ token: UInt64?) {
    guard let token else { return }
    let didFinish = playlistSnapshotStateLock.withLock { () -> Bool in
      guard playlistLoadTransitionTokens.remove(token) != nil else { return false }
      $playlistChangeGeneration.withLock { $0 &+= 1 }
      return true
    }
    if didFinish {
      info.invalidatePlaylistSnapshot()
      schedulePlaylistSnapshotRefresh()
    }
  }

  /// mpv's current/playing index changed without changing playlist structure. Refresh only the
  /// affected row flags and notify queue consumers without invalidating the playlist snapshot.
  func playlistPlaybackStatusMayHaveChanged() {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.playlistPlaybackStatusMayHaveChanged() }
      return
    }
    guard info.state.loaded else { return }
    guard refreshPlaylistPlaybackStatus() else { return }
    NotificationCenter.default.post(Notification(name: .iinaPlaylistPlaybackStatusChanged, object: self))
  }

  func postNotification(_ name: Notification.Name) {
    if name == .iinaPlaylistChanged {
      guard Thread.isMainThread else {
        DispatchQueue.main.async { [weak self] in self?.postNotification(name) }
        return
      }
      postPlaylistChanged(advanceGeneration: true)
      return
    }
    NotificationCenter.default.post(Notification(name: name, object: self))
  }

  private func postPlaylistChanged(advanceGeneration: Bool) {
    if advanceGeneration {
      playlistSnapshotStateLock.withLock {
        $playlistChangeGeneration.withLock { $0 &+= 1 }
        info.invalidatePlaylistSnapshot()
      }
    }
    schedulePlaylistSnapshotRefresh()
  }

  private func schedulePlaylistSnapshotRefresh(retryCount: Int = 0) {
    guard retryCount <= 5 else { return }
    let scheduleGeneration = playlistRefreshScheduleLock.withLock {
      playlistRefreshScheduleGeneration &+= 1
      return playlistRefreshScheduleGeneration
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
      guard let self,
            self.playlistRefreshScheduleLock.withLock({ self.playlistRefreshScheduleGeneration == scheduleGeneration }) else {
        return
      }
      let loadTransitionInProgress = self.playlistSnapshotStateLock.withLock {
        !self.playlistLoadTransitionTokens.isEmpty
      }
      guard MPVPlaylistItem.canReadFullPlaylistSnapshot(isLoaded: self.info.state.loaded,
                                                        isIdle: self.info.state == .idle,
                                                        isLoadTransitioning: loadTransitionInProgress),
            self.refreshPlaylistSnapshot(retryCount: retryCount) else { return }
      guard self.playlistRefreshScheduleLock.withLock({ self.playlistRefreshScheduleGeneration == scheduleGeneration }) else {
        return
      }
      NotificationCenter.default.post(Notification(name: .iinaPlaylistChanged, object: self))
    }
  }

  private func invalidatePlaylistRefreshSchedule() {
    playlistRefreshScheduleLock.withLock { playlistRefreshScheduleGeneration &+= 1 }
  }

  /// Observer for changes to the macOS Touch Bar settings.
  /// - Parameters:
  ///   - keyPath: The key path, relative to `object`, to the value that has changed.
  ///   - object: The source object of the key path `keyPath`.
  ///   - change: A dictionary that describes the changes that have been made to the value of the property at the key path
  ///             `keyPath` relative to object. Entries are described in `Change Dictionary Keys`.
  ///   - context: The value that was provided when the observer was registered to receive key-value observation notifications.
  override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                             change: [NSKeyValueChangeKey: Any]?,
                             context: UnsafeMutableRawPointer?) {
    // The following guards are sanity checks and should never report an error.
    guard let keyPath else {
      log("Observed key path is missing", level: .error)
      return
    }
    guard let key = TouchBarSettings.Key(rawValue: keyPath) else {
      log("Observed key path is not a touch bar setting: \(keyPath)", level: .error)
      return
    }
    guard key == .PresentationModeFnModes || key == .PresentationModeGlobal ||
          key == .PresentationModePerApp else {
      log("Observed key path is unrecognized: \(keyPath)", level: .error)
      return
    }
    log("Touch Bar \(key) setting has changed")
    // The macOS settings that control what the Touch Bar displays has changed. May need to start or
    // stop the timer that refreshes the UI.
    refreshSyncUITimer()
  }

  // MARK: - Utils

  func checkTicket(_ ticket: Int) throws {
    if backgroundQueueTicket != ticket {
      throw TicketExpiredError.ticketExpired
    }
  }

  /**
   Non-nil and non-zero width/height value calculated for video window, from current `dwidth`
   and `dheight` while taking pure audio files and video rotations into consideration.
   */
  var videoSizeForDisplay: (Int, Int) {
    get {
      var width: Int
      var height: Int

      if let w = info.displayWidth, let h = info.displayHeight {
        // when width and height == 0 there's no video track
        width = w == 0 ? AppData.widthWhenNoVideo : w
        height = h == 0 ? AppData.heightWhenNoVideo : h
      } else {
        // we cannot get dwidth and dheight, which is unexpected. This block should never be executed
        // but just in case, let's log the error.
        Logger.log("videoSizeForDisplay: Cannot get dwidth and dheight", level: .warning, subsystem: subsystem)
        width = AppData.widthWhenNoVideo
        height = AppData.heightWhenNoVideo
      }

      // if video has rotation
      let netRotate = mpv.getInt(MPVProperty.videoParamsRotate) - mpv.getInt(MPVOption.Video.videoRotate)
      let rotate = netRotate >= 0 ? netRotate : netRotate + 360
      if rotate == 90 || rotate == 270 {
        swap(&width, &height)
      }
      return (width, height)
    }
  }

  var originalVideoSize: (Int, Int) {
    get {
      if let w = info.videoWidth, let h = info.videoHeight {
        let netRotate = mpv.getInt(MPVProperty.videoParamsRotate) - mpv.getInt(MPVOption.Video.videoRotate)
        let rotate = netRotate >= 0 ? netRotate : netRotate + 360
        if rotate == 90 || rotate == 270 {
          return (h, w)
        } else {
          return (w, h)
        }
      } else {
        return (0, 0)
      }
    }
  }

  func getMediaTitle(withExtension: Bool = true) -> String {
    let mediaTitle = mpv.getString(MPVProperty.mediaTitle)
    let mediaPath = withExtension ? info.currentURL?.path : info.currentURL?.deletingPathExtension().path
    return mediaTitle ?? mediaPath ?? ""
  }

  func getMusicMetadata() -> (title: String, album: String, artist: String) {
    if mpv.getInt(MPVProperty.chapters) > 0 {
      let chapter = mpv.getInt(MPVProperty.chapter)
      let chapterTitle = mpv.getString(MPVProperty.chapterListNTitle(chapter))
      return (
        chapterTitle ?? mpv.getString(MPVProperty.mediaTitle) ?? "",
        mpv.getString("metadata/by-key/album") ?? "",
        mpv.getString("chapter-metadata/by-key/performer") ?? mpv.getString("metadata/by-key/artist") ?? ""
      )
    } else {
      return (
        mpv.getString(MPVProperty.mediaTitle) ?? "",
        mpv.getString("metadata/by-key/album") ?? "",
        mpv.getString("metadata/by-key/artist") ?? ""
      )
    }
  }

  /** Check if there are IINA filters saved in watch_later file. */
  func reloadSavedIINAfilters() {
    // vf
    let videoFilters = mpv.getFilters(MPVProperty.vf)
    for filter in videoFilters {
      guard let label = filter.label else { continue }
      switch label {
      case Constants.FilterName.crop:
        info.cropFilter = filter
        info.unsureCrop = ""
      case Constants.FilterName.flip:
        info.flipFilter = filter
      case Constants.FilterName.mirror:
        info.mirrorFilter = filter
      case Constants.FilterName.delogo:
        info.delogoFilter = filter
      default:
        break
      }
    }
    // af
    let audioFilters = mpv.getFilters(MPVProperty.af)
    for filter in audioFilters {
      guard let label = filter.label else { continue }
      if label.hasPrefix(Constants.FilterName.audioEq) {
        info.audioEqFilter = filter
      }
    }
  }

  /**
   Get video duration, playback progress, and metadata, then save it to info.
   It may take some time to run this method, so it should be used in background.
   */
  func refreshCachedVideoInfo(forVideoPath path: String) {
    guard let requestID = info.beginCachedInfoProbe(for: path) else { return }
    guard let dict = FFmpegController.probeVideoInfo(forFile: path) else {
      info.finishCachedInfoProbe(for: path, requestID: requestID,
                                 durationAndProgress: nil, metadata: nil)
      return
    }
    let progress: VideoTime? = {
      let url = URL(fileURLWithPath: path)
      let mpvMd5 = Utility.mpvWatchLaterMd5(url, ignorePathInWatchLaterConfig)
      return Utility.playbackProgressFromWatchLater(mpvMd5)
    }()
    let durationAndProgress: (duration: Double?, progress: Double?) = (
      duration: dict["@iina_duration"] as? Double,
      progress: progress?.second
    )
    var result: (title: String?, artist: String?)
    dict.forEach { (k, v) in
      guard let key = k as? String else { return }
      switch key.lowercased() {
      case "title":
        result.title = v as? String
      case "artist":
        result.artist = v as? String
      default:
        break
      }
    }
    self.info.finishCachedInfoProbe(for: path, requestID: requestID,
                                    durationAndProgress: durationAndProgress,
                                    metadata: result)
  }
}

extension PlayerCore: FFmpegControllerDelegate {

  func didUpdate(_ thumbnails: [FFThumbnail]?, forFile filename: String, withProgress progress: Int) {
    DispatchQueue.main.async { [weak self] in
      guard let self, self.info.currentURL?.path == filename, self.info.state.active else { return }
      self.log("Got new thumbnails, progress \(progress)")
      if let thumbnails {
        self.info.$thumbnails.withLock { $0.append(contentsOf: thumbnails) }
      }
      self.info.thumbnailsProgress = Double(progress) / Double(self.ffmpegController.thumbnailCount)
      self.refreshTouchBarSlider()
    }
  }

  func didGenerate(_ thumbnails: [FFThumbnail], forFile filename: String, succeeded: Bool) {
    DispatchQueue.main.async { [weak self] in
      guard let self, self.info.currentURL?.path == filename, self.info.state.active else { return }
      self.log("Got all thumbnails, succeeded=\(succeeded)")
      guard succeeded else { return }
      self.info.thumbnails = thumbnails
      self.info.thumbnailsReady = true
      self.info.thumbnailsProgress = 1
      self.refreshTouchBarSlider()
      NowPlayingInfoManager.shared.updateInfo()
      // Snapshot metadata and images now: the next video can start before the disk write.
      if let cacheName = self.info.mpvMd5 {
        let videoURL = self.info.currentURL
        self.backgroundQueue.async {
          ThumbnailCache.write(thumbnails, forName: cacheName, forVideo: videoURL)
        }
      }
      self.events.emit(.thumbnailsReady)
    }
  }
}
