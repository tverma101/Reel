//
//  AutoVideoEnhancer.swift
//  iina
//
//  Adaptive shadow lift implemented as a GPU-side mpv user shader.
//

import Foundation

/// Installs and removes Reel's adaptive shadow-lift shader.
///
/// The shader samples a sparse grid on the GPU into scene and low-resolution local-luma
/// measurements, then applies a spatially selective shadow lift only where needed. mpv’s stable
/// user-shader API has no portable cross-frame persistent state, so adaptation is intentionally
/// stateless and deterministic per frame; this avoids feedback flicker and remains compatible with
/// macOS OpenGL. It deliberately avoids a CPU decoder and FFmpeg software filter chain, so normal
/// hardware decoding and mpv's GPU rendering path remain in use.
final class AutoVideoEnhancer: NSObject {
  private unowned let player: PlayerCore
  private var isActive = false
  private var didLogShaderError = false

  private static let shaderVersion = 10

  private static let shader = #"""
//!HOOK MAIN
//!BIND HOOKED
//!SAVE REELSCENE
//!WIDTH 1
//!HEIGHT 1
//!COMPONENTS 1
//!DESC Reel adaptive shadow lift scene metering

vec4 hook() {
  const int samplesPerAxis = 12;
  float weightedLogSum = 0.0;
  float weightSum = 0.0;

  for (int y = 0; y < samplesPerAxis; y++) {
    for (int x = 0; x < samplesPerAxis; x++) {
      vec2 uv = (vec2(float(x), float(y)) + 0.5) / float(samplesPerAxis);
      vec2 centered = uv - vec2(0.5);
      float weight = exp(-dot(centered, centered) * 1.2);
      vec3 color = HOOKED_tex(uv).rgb;
      float luma = dot(color, vec3(0.2126, 0.7152, 0.0722));
      // True black in the outer rows is usually letterboxing rather than meaningful scene
      // content. Interior black remains part of the measurement so genuinely dark scenes still lift.
      bool interiorRow = y >= 2 && y < samplesPerAxis - 2;
      if (luma > 0.012 || interiorRow) {
        luma = clamp(luma, 0.008, 1.5);
        weightedLogSum += log(luma) * weight;
        weightSum += weight;
      }
    }
  }

  float averageLuma = max(weightSum > 0.0 ? exp(weightedLogSum / weightSum) : 0.0, 1e-6);

  // Resolve whole-scene gain in this one-pixel pass instead of repeating the same scalar work for
  // every output pixel in the full-resolution apply pass.
  const float maximumGain = 1.35;
  const float sceneStart = 0.48;
  const float sceneFull = 0.16;
  float sceneDarkness = clamp((sceneStart - averageLuma) / (sceneStart - sceneFull), 0.0, 1.0);
  sceneDarkness = sceneDarkness * sceneDarkness;
  float sceneGain = mix(1.0, maximumGain, sceneDarkness);
  return vec4(sceneGain, 0.0, 0.0, 1.0);
}

//!HOOK MAIN
//!BIND HOOKED
//!SAVE REELLOCALLUMA
//!WIDTH 64
//!HEIGHT 36
//!COMPONENTS 1
//!DESC Reel adaptive shadow lift local luma

vec4 hook() {
  vec3 color = HOOKED_tex(HOOKED_pos).rgb;
  float luma = dot(color, vec3(0.2126, 0.7152, 0.0722));
  return vec4(luma, 0.0, 0.0, 1.0);
}

//!HOOK MAIN
//!BIND REELLOCALLUMA
//!SAVE REELLOCALH
//!WIDTH 64
//!HEIGHT 36
//!COMPONENTS 1
//!DESC Reel adaptive shadow lift horizontal local blur

vec4 hook() {
  float sum = 0.0;
  for (int x = -3; x <= 3; x++) {
    sum += REELLOCALLUMA_texOff(vec2(float(x), 0.0)).r;
  }
  return vec4(sum / 7.0, 0.0, 0.0, 1.0);
}

//!HOOK MAIN
//!BIND REELLOCALH
//!SAVE REELLOCAL
//!WIDTH 64
//!HEIGHT 36
//!COMPONENTS 1
//!DESC Reel adaptive shadow lift vertical local blur

vec4 hook() {
  float sum = 0.0;
  for (int y = -3; y <= 3; y++) {
    sum += REELLOCALH_texOff(vec2(0.0, float(y))).r;
  }
  float localLuma = max(sum / 7.0, 1e-6);

  // Resolve region gain in this tiny 64x36 pass. The full-resolution pass then only reads one
  // gain value rather than repeating threshold, square, and interpolation work for every pixel.
  const float maximumGain = 1.35;
  const float regionStart = 0.40;
  const float regionFull = 0.11;
  float regionDarkness = clamp((regionStart - localLuma) / (regionStart - regionFull), 0.0, 1.0);
  regionDarkness = regionDarkness * regionDarkness;
  float regionGain = mix(1.0, maximumGain, regionDarkness);
  return vec4(regionGain, 0.0, 0.0, 1.0);
}

//!HOOK MAIN
//!BIND HOOKED
//!BIND REELSCENE
//!BIND REELLOCAL
//!DESC Reel adaptive shadow lift apply

vec4 hook() {
  vec4 color = HOOKED_texOff(0);
  float sceneGain = REELSCENE_tex(vec2(0.5)).r;
  float regionGain = REELLOCAL_tex(REELLOCAL_pos).r;

  // The blurred low-resolution gain map makes the enhancement spatially selective: large dark
  // regions can be lifted even when the rest of the frame is bright, while bright regions do not
  // receive the same exposure merely because a distant part of the frame is dark.
  float targetGain = max(sceneGain, regionGain);
  if (targetGain <= 1.0001) {
    return color;
  }

  // Even inside a lifted region, protect bright pixels. This preserves hard highlight edges and
  // prevents low-resolution local metering from visibly washing bright objects out.
  float luma = dot(color.rgb, vec3(0.2126, 0.7152, 0.0722));
  float shadowWeight = 1.0 - smoothstep(0.18, 0.62, luma);

  // Endpoint-anchored quadratic lifting avoids the transcendental pow chain that otherwise runs
  // for every pixel. Because local gain is linear in targetGain, fold that interpolation directly
  // into the curve amount and skip all tone-curve work for protected bright pixels. The constants
  // were fitted against the validated finite-toe gamma reference curve.
  float curveAmount = (targetGain - 1.0) * shadowWeight * 1.085714;
  if (curveAmount <= 0.0001) {
    return color;
  }
  float blackCutoff = curveAmount * 0.028947;
  float blackScale = 1.0 / (1.0 - blackCutoff);
  vec3 source = clamp(color.rgb, 0.0, 1.0);
  vec3 lifted = source + source * (vec3(1.0) - source) * curveAmount;
  color.rgb = clamp((lifted - vec3(blackCutoff)) * blackScale, 0.0, 1.0);
  return color;
}
"""#

  init(player: PlayerCore) {
    self.player = player
    super.init()
    UserDefaults.standard.addObserver(self, forKeyPath: Preference.Key.autoVideoEnhancement.rawValue,
                                      options: [.new], context: nil)
  }

  deinit {
    UserDefaults.standard.removeObserver(self, forKeyPath: Preference.Key.autoVideoEnhancement.rawValue)
  }

  override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                             change: [NSKeyValueChangeKey: Any]?,
                             context: UnsafeMutableRawPointer?) {
    guard keyPath == Preference.Key.autoVideoEnhancement.rawValue else { return }
    DispatchQueue.main.async { [weak self] in
      self?.applyPreference()
    }
  }

  func applyPreference() {
    guard player.mpv != nil else { return }
    if Preference.bool(for: .autoVideoEnhancement) {
      enable()
    } else {
      disable()
    }
  }

  func disable() {
    guard isActive else { return }
    player.mpv.command(.changeList,
                       args: [MPVOption.GPURendererOptions.glslShaders, "remove", shaderURL().path],
                       checkError: false, level: .verbose) { [weak self] code in
      guard let self else { return }
      if code < 0 {
        self.player.log("Failed to remove adaptive shadow-lift shader: \(code)", level: .warning)
      }
    }
    isActive = false
  }

  private func enable() {
    guard writeShader() else { return }
    guard !isActive else { return }
    player.mpv.command(.changeList,
                       args: [MPVOption.GPURendererOptions.glslShaders, "add", shaderURL().path],
                       checkError: false, level: .verbose) { [weak self] code in
      guard let self else { return }
      if code < 0 {
        self.isActive = false
        if !self.didLogShaderError {
          self.didLogShaderError = true
          self.player.log("Adaptive shadow lift is unavailable in this mpv renderer: \(code)", level: .warning)
        }
      } else {
        self.player.log("Adaptive shadow lift enabled", level: .verbose)
      }
    }
    isActive = true
  }

  private func shaderURL() -> URL {
    Utility.appSupportDirUrl
      .appendingPathComponent("shaders", isDirectory: true)
      .appendingPathComponent("reel-adaptive-shadow-lift.glsl", isDirectory: false)
  }

  private func writeShader() -> Bool {
    let url = shaderURL()
    do {
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                              withIntermediateDirectories: true)
      let marker = "// reel-adaptive-shadow-lift-v\(Self.shaderVersion)\n"
      let contents = marker + Self.shader
      if let existing = try? String(contentsOf: url, encoding: .utf8), existing == contents {
        return true
      }
      try contents.write(to: url, atomically: true, encoding: .utf8)
      return true
    } catch {
      player.log("Unable to write adaptive shadow-lift shader: \(error.localizedDescription)", level: .error)
      return false
    }
  }
}
