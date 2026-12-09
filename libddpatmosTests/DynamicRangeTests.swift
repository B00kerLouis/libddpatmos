// Copyright (c) 2026 B00kerLouis.
// SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
import Testing

@testable import libddpatmos

struct DynamicRangeTests {
  @Test func legacyConfigurationDefaultsBothModesToFilmLight() throws {
    let legacy = Data("""
      {"bitrate":768,"downmixMode":"LTRT","dialogueLevel":-31,"sampleRate":48000,"layout":"2.0"}
      """.utf8)
    var configuration = try JSONDecoder().decode(DDPConfiguration.self, from: legacy)
    #expect(configuration.lineDRCProfile == .filmLight)
    #expect(configuration.rfDRCProfile == .filmLight)
    configuration.lineDRCProfile = .musicLight
    configuration.rfDRCProfile = .speech
    let roundTrip = try JSONDecoder().decode(DDPConfiguration.self, from: JSONEncoder().encode(configuration))
    #expect(roundTrip.lineDRCProfile == .musicLight)
    #expect(roundTrip.rfDRCProfile == .speech)
  }

  @Test func gainWordsUseTwoDifferentFloatFormats() {
    let step = 20 * log10(2.0)
    #expect(DDPDRCWords.pack(gainDB: 0, fractionBits: 5) == 0)
    #expect(DDPDRCWords.pack(gainDB: -step, fractionBits: 5) == 0xe0)
    #expect(DDPDRCWords.pack(gainDB: -step, fractionBits: 4) == 0xf0)
    #expect(DDPDRCWords.pack(gainDB: step, fractionBits: 5) == 0x20)
    #expect(DDPDRCWords.pack(gainDB: step, fractionBits: 4) == 0x10)
  }

  @Test func profilesWriteIndependentGainWordsAndReset() throws {
    let muted = [Float](repeating: 0, count: 3072)
    var configuration = DDPConfiguration(layout: .stereo)
    let encoder = try DDPEncoder(configuration: configuration)
    let first = try encoder.encode(muted)
    let defaultWords = try words(Array(first), type: 0, mode: 2)
    let programme = try #require(EMDFContainer.find(Array(first)))
    #expect(programme.payloads.first?.1 == [0x02, 0x90])
    let profiles = try programme.drcProfiles()
    #expect(profiles.line == .filmLight && profiles.rf == .filmLight)
    #expect(defaultWords.line == 31)
    #expect(defaultWords.rf == 15)
    let loud = (0..<1536).flatMap { frame in
      let x = Float(0.95 * sin(Double(frame) * .pi / 24))
      return [x, x]
    }
    _ = try encoder.encode(loud)
    let later = try words(Array(encoder.encode(loud)), type: 0, mode: 2)
    #expect(try #require(later.line) >= 0x80)
    #expect(try #require(later.rf) >= 0x80)
    encoder.reset()
    #expect(try encoder.encode(muted) == first)

    configuration.lineDRCProfile = .none
    configuration.rfDRCProfile = .musicLight
    let rfOnly = try DDPEncoder(configuration: configuration)
    let rfFrame = Array(try rfOnly.encode(muted))
    let rfWords = try words(rfFrame, type: 0, mode: 2)
    let rfProgramme = try #require(EMDFContainer.find(rfFrame))
    let rfProfiles = try rfProgramme.drcProfiles()
    #expect(rfProfiles.line == DDPDRCProfile.none && rfProfiles.rf == .musicLight)
    #expect(rfWords.line == nil)
    #expect(rfWords.rf == 31)
    configuration.lineDRCProfile = .speech
    configuration.rfDRCProfile = .none
    let lineOnly = try DDPEncoder(configuration: configuration)
    let lineWords = try words(Array(lineOnly.encode(muted)), type: 0, mode: 2)
    #expect(lineWords.line == 76)
    #expect(lineWords.rf == 0)
  }

  @Test func dependentStreamUsesFullPresentation() throws {
    var configuration = DDPConfiguration(layout: .sevenOne)
    for profile in [DDPDRCProfile.filmLight, .none] {
      configuration.lineDRCProfile = profile
      configuration.rfDRCProfile = profile
      let encoder = try DDPEncoder(configuration: configuration)
      let pcm = (0..<encoder.inputFrameCount).flatMap { frame -> [Float] in
        let left = Float(0.9 * sin(Double(frame) * .pi / 24))
        return [0, 0, 0, 0, left, left, -left, -left]
      }
      _ = try encoder.encode(pcm)
      let data = Array(try encoder.encode(pcm))
      var header = BitReader(bytes: data, position: 21)
      let extent = (try header.read(11) + 1) * 2
      let core = try words(Array(data[..<extent]), type: 0, mode: 7)
      let dependent = try words(Array(data[extent...]), type: 1, mode: 6)
      if profile == .none {
        #expect(core.line == nil && core.rf == nil)
        #expect(dependent.line == nil && dependent.rf == 0)
      } else {
        #expect(core.line == 31 && core.rf == 15)
        #expect(try #require(dependent.line) >= 0x80)
        #expect(try #require(dependent.rf) >= 0x80)
      }
    }
  }

  // Read the first block of the encoder's fixed six-block syntax.
  private func words(_ frame: [UInt8], type: Int, mode: Int) throws -> (line: Int?, rf: Int?) {
    #expect(DDPCRC.crc16(frame.dropFirst(2)) == 0)
    var reader = BitReader(bytes: frame, position: 16)
    #expect(try reader.read(2) == type)
    _ = try reader.read(3 + 11 + 2)
    #expect(try reader.read(2) == 3)
    #expect(try reader.read(3) == mode)
    let lfe = try reader.read(1)
    _ = try reader.read(5 + 5)
    let rf = try reader.read(1) == 1 ? reader.read(8) : nil
    if type == 1, try reader.read(1) == 1 { _ = try reader.read(16) }
    if try reader.read(1) == 1 {
      let centerMix = mode & 1 == 1 ? 6 : 0
      let surroundMix = mode & 4 != 0 ? 6 : 0
      _ = try reader.read((mode > 2 ? 2 : 0) + centerMix + surroundMix + lfe + 5)
    }
    #expect(try reader.read(1) == 0)  // informational metadata
    if try reader.read(1) == 1 {  // additional BSI
      let bytes = try reader.read(6) + 1
      for _ in 0..<bytes { _ = try reader.read(8) }
    }
    let channels = [2, 1, 2, 3, 3, 4, 4, 5][mode]
    reader.position += 12 + 6 + 6 * (channels * 2 + lfe)
    if type == 0 { reader.position += channels * 5 }
    reader.position += 11 + channels
    let line = try reader.read(1) == 1 ? reader.read(8) : nil
    return (line, rf)
  }
}
