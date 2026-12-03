//
//  AutoVideoEnhancer.swift
//  iina
//
//  Adaptive shadow lift implemented as a GPU-side mpv user shader.
//

import Foundation

/// Installs and removes Reel's adaptive shadow-lift shader.
///
/// The shader samples a sparse grid on the GPU into a one-pixel measurement and applies a gamma
/// lift only when the measured scene is dark. mpv’s stable user-shader API has no portable
/// cross-frame persistent state, so adaptation is intentionally stateless and deterministic per
/// frame; this avoids feedback flicker and remains compatible with macOS OpenGL. It deliberately
/// avoids a CPU decoder and FFmpeg software filter chain, so normal hardware decoding and mpv's
/// GPU rendering path remain in use.
final class AutoVideoEnhancer: NSObject {
  private unowned let player: PlayerCore
  private var isActive = false
  private var didLogShaderError = false

  private static let shaderVersion = 3

  private static let shader = #"""
//!HOOK MAIN
//!BIND HOOKED
//!SAVE REELLUMA
//!WIDTH 1
//!HEIGHT 1
//!COMPONENTS 1
//!DESC Reel adaptive shadow lift metering

vec4 hook() {
  const int samplesPerAxis = 12;
  float weightedLogSum = 0.0;
  float weightSum = 0.0;

  for (int y = 0; y < samplesPerAxis; y++) {
    for (int x = 0; x < samplesPerAxis; x++) {
      vec2 uv = (vec2(float(x), float(y)) + 0.5) / float(samplesPerAxis);
      vec2 centered = uv - vec2(0.5);
      // Weight the center more heavily without ignoring edges entirely.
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

  float averageLuma = weightSum > 0.0 ? exp(weightedLogSum / weightSum) : 0.0;
  return vec4(averageLuma, 0.0, 0.0, 1.0);
}

//!HOOK MAIN
//!BIND HOOKED
//!BIND REELLUMA
//!DESC Reel adaptive shadow lift apply

vec4 hook() {
  vec4 color = HOOKED_texOff(0);
  float measured = max(REELLUMA_tex(vec2(0.5)).r, 1e-6);

  // Measured geometric-mean luma below 0.48 starts the effect; very dark scenes reach the cap.
  const float effectStart = 0.48;
  const float effectFull = 0.16;
  const float maximumGain = 1.45;
  float darkness = clamp((effectStart - measured) / (effectStart - effectFull), 0.0, 1.0);
  darkness = darkness * darkness;
  float gain = mix(1.0, maximumGain, darkness);
  if (gain <= 1.0001) {
    return color;
  }

  // Apply most of the gamma lift to shadow tones. This keeps bright objects in mixed scenes
  // close to their original level instead of globally exposing for the darkest pixels.
  float luma = dot(color.rgb, vec3(0.2126, 0.7152, 0.0722));
  float shadowWeight = 1.0 - smoothstep(0.18, 0.62, luma);
  float localGain = mix(1.0, gain, shadowWeight);
  vec3 lifted = pow(max(color.rgb, vec3(0.0)), vec3(1.0 / localGain));

  // Preserve a small amount of shadow/midtone contrast that strong gamma lifting can flatten.
  float strength = clamp((gain - 1.0) / 0.45, 0.0, 1.0) * shadowWeight;
  float contrast = 1.0 + 0.08 * strength;
  lifted = (lifted - vec3(0.5)) * contrast + vec3(0.5);
  color.rgb = clamp(lifted, 0.0, 1.0);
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
