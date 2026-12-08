//
//  SkinLayerBake.swift
//  SkinRenderKit
//
//  Turns per-sample lighting and shadow results into what the layers show: a lit color or
//  image per face and sample, plus shadow masks. Core Animation then interpolates those
//  values between samples on its own (colors blend, images cross-fade).
//

import AppKit
import simd

/// A set of faces whose lighting is sampled over one animation loop
struct SkinBakePlan {
  /// Loop length in seconds; 0 = a single static sample
  var duration: Double
  /// Media time at which sample 0 is shown
  var beginTime: CFTimeInterval
  var poses: [SkinPoseSample]
  var faces: [Int]
  /// Identifies the poses, for reusing shadow results
  var signature: String
}

/// What one face layer shows
struct SkinFaceAppearance {
  enum Base {
    case color(CGColor)
    /// Translucent faces animate their color directly (overlays would darken what is behind)
    case colors([CGColor])
    case image(CGImage)
    /// Textured faces under changing light: one exactly lit image per sample, cross-faded
    case images([CGImage])
  }
  var base: Base
  /// Shadow mask per sample (nil = never shadowed)
  var shadow: [CGImage]?
  var plan: Int
}

/// Occlusion of every face for every sample of a plan.
/// Values are shadow-kernel hit counts (0...5), stored as bytes to keep the cache small.
typealias SkinOcclusion = [[Int: [UInt8]]]

enum SkinLayerBake {

  private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
  /// Gamma used to turn a linear darkening factor into an overlay opacity
  private static let displayGamma: Float = 2.2

  /// Shadow occlusion for every sample of a plan (expensive: ray casting)
  static func occlusion(plan: SkinBakePlan, baker: SkinLightingBaker) -> SkinOcclusion {
    var result = SkinOcclusion(repeating: [:], count: plan.poses.count)
    let lock = NSLock()
    DispatchQueue.concurrentPerform(iterations: plan.poses.count) { k in
      let value = baker.occlusion(pose: plan.poses[k], faces: plan.faces)
      lock.lock()
      result[k] = value
      lock.unlock()
    }
    return result
  }

  /// Appearance of every face of a plan
  static func appearances(
    plan: SkinBakePlan,
    planIndex: Int,
    baker: SkinLightingBaker,
    occlusion: SkinOcclusion?,
    shadows: [Int: [CGImage]]? = nil,
    eye: SIMD3<Float>
  ) -> [Int: SkinFaceAppearance] {
    let strength = baker.shadowStrength
    let samples = plan.poses.count
    var result: [Int: SkinFaceAppearance] = [:]

    for index in plan.faces {
      let face = baker.model.faces[index]
      let lights = plan.poses.map { baker.light(face: face, pose: $0, eye: eye) }
      let occ: [[UInt8]?] = (0..<samples).map { occlusion?[$0][index] }

      if let texture = face.texture {
        // Per-texel light where it changes across the face (SceneKit lights per pixel)
        var texelLights: ((Int) -> [SkinFaceLight])?
        if baker.variesAcrossFace(face) {
          texelLights = { k in
            let w = texture.width, h = texture.height
            var lights: [SkinFaceLight] = []
            lights.reserveCapacity(w * h)
            for y in 0..<h {
              for x in 0..<w {
                let fu = (Float(x) + 0.5) / Float(w), fv = 1 - (Float(y) + 0.5) / Float(h)
                lights.append(baker.light(face: face, pose: plan.poses[k], eye: eye,
                                          at: face.origin + face.u * fu + face.v * fv))
              }
            }
            return lights
          }
        }
        // The shadow masks only depend on the poses, so callers can cache and pass them back.
        let shadow: [CGImage]? = if let shadows {
          shadows[index]
        } else {
          shadowImages(
            texture: texture, strength: strength,
            selfShadows: lights.map(\.selfShadow), occlusion: occ
          )
        }
        result[index] = textured(face: face, texture: texture, lights: lights, texelLights: texelLights,
                                 strength: strength, shadow: shadow, plan: planIndex)
        continue
      }

      // Solid faces: exact lit color per sample
      let albedo = SIMD3(face.color.x, face.color.y, face.color.z)
      let colors: [SIMD3<Float>] = (0..<samples).map { k in
        let l = lights[k]
        let hits = occ[k]?.first ?? 0
        let occlusion = Float(hits) / Float(SkinLightingBaker.shadowKernelSampleCount)
        let shadow = max(l.selfShadow, occlusion)
        return SkinColor.linearToSrgb((albedo * l.irradiance + l.specular) * (1 - strength * shadow))
      }

      // The color itself is animated: exact at every sample, specular included
      let alpha = CGFloat(face.isTranslucentSolid ? face.color.w : 1)
      let cg = colors.map { CGColor(colorSpace: colorSpace, components: [CGFloat($0.x), CGFloat($0.y), CGFloat($0.z), alpha])! }
      let varies = cg.contains { $0 != cg[0] }
      result[index] = SkinFaceAppearance(base: varies ? .colors(cg) : .color(cg[0]), shadow: nil, plan: planIndex)
    }
    return result
  }

  private static func textured(
    face: SkinFace,
    texture: SkinFaceTexture,
    lights: [SkinFaceLight],
    texelLights: ((Int) -> [SkinFaceLight])?,
    strength: Float,
    shadow: [CGImage]?,
    plan: Int
  ) -> SkinFaceAppearance {
    let w = texture.width, h = texture.height

    // One image per distinct lighting; neighbours with the same light share an image
    func lit(_ k: Int) -> CGImage {
      let l = lights[k]
      let texels = texelLights?(k)
      var pixels = [UInt8](repeating: 0, count: w * h * 4)
      let own = 1 - strength * l.selfShadow
      for i in 0..<(w * h) {
        let a = texture.alpha[i]
        guard a > 0 else { continue }
        let t = texels?[i] ?? l
        let c = SkinColor.linearToSrgb((texture.albedo[i] * t.irradiance + t.specular) * own)
        pixels[i * 4] = UInt8(min(255, c.x * a * 255 + 0.5))
        pixels[i * 4 + 1] = UInt8(min(255, c.y * a * 255 + 0.5))
        pixels[i * 4 + 2] = UInt8(min(255, c.z * a * 255 + 0.5))
        pixels[i * 4 + 3] = UInt8(a * 255 + 0.5)
      }
      return makeImage(&pixels, w, h)
    }
    var images: [CGImage] = []
    var previous: (light: SkinFaceLight, image: CGImage)?
    for (k, l) in lights.enumerated() {
      if let previous, previous.light.isClose(to: l) {
        images.append(previous.image)
      } else {
        let image = lit(k)
        images.append(image)
        previous = (l, image)
      }
    }
    let base: SkinFaceAppearance.Base = images.contains { $0 !== images[0] } ? .images(images) : .image(images[0])
    return SkinFaceAppearance(base: base, shadow: shadow, plan: plan)
  }

  /// Shadow masks for every textured face of a plan. Independent of the eye.
  static func shadowMasks(
    plan: SkinBakePlan,
    baker: SkinLightingBaker,
    occlusion: SkinOcclusion
  ) -> [Int: [CGImage]] {
    let strength = baker.shadowStrength
    guard strength > 0 else { return [:] }
    var result: [Int: [CGImage]] = [:]
    for index in plan.faces {
      let face = baker.model.faces[index]
      guard let texture = face.texture else { continue }
      let selfShadows = plan.poses.map { baker.selfShadow(face: face, pose: $0) }
      let occ: [[UInt8]?] = (0..<plan.poses.count).map { occlusion[$0][index] }
      if let images = shadowImages(
        texture: texture, strength: strength, selfShadows: selfShadows, occlusion: occ
      ) {
        result[index] = images
      }
    }
    return result
  }

  /// Extra darkening on top of the face's own self shadow, one mask per sample.
  private static func shadowImages(
    texture: SkinFaceTexture,
    strength: Float,
    selfShadows: [Float],
    occlusion: [[UInt8]?]
  ) -> [CGImage]? {
    guard occlusion.contains(where: { $0 != nil }) else { return nil }
    let s = SkinLightingBaker.maskScale
    let w = texture.width, h = texture.height
    let mw = w * s, mh = h * s
    let kernelSamples = SkinLightingBaker.shadowKernelSampleCount
    var images: [CGImage] = []
    var previous: (values: [UInt8]?, own: Float, image: CGImage)?
    for k in 0..<selfShadows.count {
      let selfShadow = selfShadows[k]
      if let previous, previous.values == occlusion[k], previous.own == selfShadow {
        images.append(previous.image)
        continue
      }
      // Only the alpha channel is used; store gray+alpha (2 bytes) instead of RGBA (4 bytes).
      var mask = [UInt8](repeating: 0, count: mw * mh * 2)
      if let values = occlusion[k] {
        let own = 1 - strength * selfShadow
        // Occlusion is a fixed-kernel hit count, so only a few values exist. Precompute their
        // darkening once instead of calling powf per texel.
        var darkness = [Float](repeating: 0, count: kernelSamples + 1)
        for hits in 0...kernelSamples {
          let occ = Float(hits) / Float(kernelSamples)
          guard occ > selfShadow else { continue }
          let factor = (1 - strength * occ) / own
          darkness[hits] = 1 - powf(factor, 1 / displayGamma)
        }
        for y in 0..<mh {
          for x in 0..<mw {
            let hits = Int(values[y * mw + x])
            guard hits > 0, hits <= kernelSamples else { continue }
            let occ = Float(hits) / Float(kernelSamples)
            guard occ > selfShadow else { continue }
            let dark = darkness[hits]
            guard dark > 0 else { continue }
            let coverage = texture.alpha[(y / s) * w + x / s]
            mask[(y * mw + x) * 2 + 1] = UInt8(max(0, min(1, dark * coverage)) * 255 + 0.5)
          }
        }
      }
      let image = makeMaskImage(&mask, mw, mh)
      images.append(image)
      previous = (occlusion[k], selfShadow, image)
    }
    return images
  }

  static func makeImage(_ pixels: inout [UInt8], _ w: Int, _ h: Int) -> CGImage {
    let data = Data(pixels) as CFData
    return CGImage(
      width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
      space: colorSpace,
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
      provider: CGDataProvider(data: data)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent
    )!
  }

  /// Black with an alpha channel. Gray+alpha is half the size of RGBA and looks the same.
  static func makeMaskImage(_ pixels: inout [UInt8], _ w: Int, _ h: Int) -> CGImage {
    let data = Data(pixels) as CFData
    return CGImage(
      width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 16, bytesPerRow: w * 2,
      space: CGColorSpaceCreateDeviceGray(),
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
      provider: CGDataProvider(data: data)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent
    )!
  }
}

private extension SkinFaceLight {
  /// Same light to within what 8-bit output can show
  func isClose(to other: SkinFaceLight) -> Bool {
    let tolerance: Float = 0.002
    return simd_reduce_max(simd_abs(irradiance - other.irradiance)) < tolerance
      && simd_reduce_max(simd_abs(specular - other.specular)) < tolerance
      && abs(selfShadow - other.selfShadow) < tolerance
  }
}
