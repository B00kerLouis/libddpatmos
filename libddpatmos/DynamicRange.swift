// Copyright (c) 2026 B00kerLouis.
// SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation

struct DDPDRCWords {
  let line: [Int]
  let rf: Int?

  static func pack(gainDB: Double, fractionBits: Int) -> Int {
    let unit = 1 << fractionBits
    let exponentLimit = 128 / unit
    let logGain = gainDB / (20 * log10(2.0))
    let exponent = max(-exponentLimit, min(exponentLimit - 1, Int(floor(logGain))))
    let fraction = Int((exp2(logGain - Double(exponent)) * Double(unit)).rounded(.down))
    return ((exponent * unit) & 0xff) | max(0, min(unit - 1, fraction - unit))
  }
}

extension DDPDRCProfile {
  var bitstreamID: Int {
    switch self {
    case .none: 0
    case .filmStandard: 1
    case .filmLight: 2
    case .musicStandard: 3
    case .musicLight: 4
    case .speech: 5
    }
  }

  func gainDB(relativeLevel: Double) -> Double {
    let level = relativeLevel
    let boost: Double
    let cut: Double
    switch self {
    case .filmLight:
      boost = min(6, max(0, -10 - level) * 0.5)
      cut = min(24, max(0, min(level, 20) - 10) * 0.5 + max(0, level - 20) * 0.95)
    case .filmStandard, .musicStandard, .speech:
      boost = min(self == .speech ? 15 : self == .musicStandard ? 12 : 6,
                  max(0, -level) * (self == .speech ? 15.0 / 19 : 0.5))
      cut = min(24, max(0, min(level, 15) - 5) * 0.5 + max(0, level - 15) * 0.95)
    case .musicLight:
      boost = min(12, max(0, -10 - level) * 0.5)
      cut = min(15, max(0, level - 10) * 0.5)
    case .none:
      return 0
    }
    return boost - cut
  }
}

extension DDPConfiguration {
  // ETSI TS 102 366 Annex H programme information, version 0.
  var drcProgrammeInformation: [UInt8] {
    var bits = BitWriter()
    bits.write(0, 6)  // version, active channels, downmix, upmix, preprocessing
    bits.write(1, 1)
    bits.write(lineDRCProfile.bitstreamID, 3)
    bits.write(rfDRCProfile.bitstreamID, 3)
    bits.write(0, 3)  // spectral processing, channel coupling, dialogue enhancement
    return bits.bytes
  }
}

struct DDPDRCAnalyzer {
  private struct Filter {
    let b0: Double, b1: Double, a1: Double
    var previousInput = 0.0, previousOutput = 0.0

    init(frequency: Double, rate: Double, highpass: Bool) {
      let k = .pi * frequency / rate
      b0 = (highpass ? 1 : k) / (1 + k)
      b1 = highpass ? -b0 : b0
      a1 = (k - 1) / (1 + k)
    }

    mutating func process(_ x: Double) -> Double {
      let output = b0 * x + b1 * previousInput - a1 * previousOutput
      previousInput = x
      previousOutput = output
      return output
    }

    func powerResponse(at angularFrequency: Double) -> Double {
      let cosine = cos(angularFrequency)
      return (b0 * b0 + b1 * b1 + 2 * b0 * b1 * cosine) / (1 + a1 * a1 + 2 * a1 * cosine)
    }
  }

  private let channels: [Int]
  private let lfe: Int?
  private let center: Int?
  private let surround: [Int]
  private let folded: [Int: Int]
  private let sampleRate: Double
  private let powerScale: Double
  private var filters: [[Filter]]
  private var delayedLevel = -120.0
  private var delayedPeak = 0.0
  private var lineLevel: Double?
  private var rfLevel: Double?

  init(layout: DDPChannelLayout, sampleRate: Int, compatibility: Bool) {
    let channels = compatibility ? layout.codedOrder : Array(0..<layout.channels)
    let lfe = layout.lfeChannel
    let center: Int? = layout.acmod & 1 != 0 ? 2 : nil
    self.channels = channels
    folded = compatibility ? layout.compatibilityPairs : [:]
    self.lfe = lfe
    self.center = center
    surround = channels.filter { $0 > 1 && $0 != center && $0 != lfe }
    let rate = Double(sampleRate)
    self.sampleRate = rate
    // B-weighted, sine-referenced power. LFE only contributes to peak protection.
    let weighting = [
      Filter(frequency: 20.6, rate: rate, highpass: true),
      Filter(frequency: 20.6, rate: rate, highpass: true),
      Filter(frequency: 158.5, rate: rate, highpass: true),
      Filter(frequency: 12_194.2, rate: rate, highpass: false),
      Filter(frequency: 12_194.2, rate: rate, highpass: false),
    ]
    powerScale = 2 / weighting.reduce(1) { $0 * $1.powerResponse(at: 2 * .pi * 1000 / rate) }
    filters = Array(repeating: weighting, count: layout.channels)
  }

  mutating func measure(_ pcm: [Float], configuration: DDPConfiguration, lastDependent: Bool)
    -> DDPDRCWords
  {
    let line = configuration.lineDRCProfile
    let rf = configuration.rfDRCProfile
    guard line != .none || rf != .none else {
      return .init(line: [], rf: lastDependent ? 0 : nil)
    }

    let stride = configuration.layout.channels
    let dialnorm = Double(configuration.dialogueLevel)
    let downmix = sqrt(0.5)
    var lineWords = [Int]()
    var frameRFGain = Double.infinity

    for blockStart in Swift.stride(from: 0, to: pcm.count, by: 256 * stride) {
      // Synthesis has one block of delay. Carry the last measurement across AUs.
      let relative = delayedLevel - dialnorm
      let peakDB = 20 * log10(max(delayedPeak, 1e-6))
      let lineHeadroom = 31 + dialnorm - peakDB
      if line != .none {
        let level = smooth(lineLevel, target: relative, profile: line)
        lineLevel = level
        let gain = line.gainDB(relativeLevel: level)
        lineWords.append(DDPDRCWords.pack(gainDB: min(gain, lineHeadroom), fractionBits: 5))
      }
      // RF playback allows 11 dB less peak headroom than Line playback.
      let level = smooth(rfLevel, target: relative, profile: rf)
      rfLevel = level
      let gain = rf.gainDB(relativeLevel: level)
      frameRFGain = min(frameRFGain, gain, lineHeadroom - 11)

      var energy = 0.0
      var peak = 0.0
      for offset in Swift.stride(from: blockStart, to: blockStart + 256 * stride, by: stride) {
        let left = Double(pcm[offset])
        let right = Double(pcm[offset + 1])
        let middle = center.map { abs(Double(pcm[offset + $0])) } ?? 0
        var surroundMagnitude = 0.0
        for channel in channels {
          var sample = Double(pcm[offset + channel])
          if let back = folded[channel] { sample = (sample + Double(pcm[offset + back])) * 0.5 }
          peak = max(peak, abs(sample))
          if channel == lfe { continue }
          if surround.contains(channel) { surroundMagnitude += abs(sample) }
          for section in filters[channel].indices {
            sample = filters[channel][section].process(sample)
          }
          energy += sample * sample
        }
        let stereo = max(abs(left), abs(right)) + downmix * (middle + surroundMagnitude)
        let mono = downmix * abs(left + right) + middle + surroundMagnitude
        peak = max(peak, stereo, mono)
      }
      delayedLevel = 10 * log10(max(energy * powerScale / 256, 1e-12))
      delayedPeak = peak
    }

    return .init(line: lineWords, rf: DDPDRCWords.pack(gainDB: frameRFGain, fractionBits: 4))
  }

  private func smooth(_ previous: Double?, target: Double, profile: DDPDRCProfile) -> Double {
    guard let previous, profile != .none else { return target }
    let delta = target - previous
    let speech = profile == .speech
    let seconds: Double
    if delta >= 0 {
      seconds = delta >= (speech ? 10 : 15) ? 0.01 : 0.1
    } else if -delta >= (speech ? 10 : 20) {
      seconds = speech ? 0.2 : 1
    } else {
      seconds = speech ? 1 : (profile == .musicStandard ? 10 : 3)
    }
    let blend = exp(-256 / (sampleRate * seconds))
    return target + blend * (previous - target)
  }
}
