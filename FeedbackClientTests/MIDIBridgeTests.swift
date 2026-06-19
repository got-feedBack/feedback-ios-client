// MIDIBridgeTests.swift
// FeedbackClientTests
//
// Unit tests for the BLE MIDI packet parser and MIDI data-byte-count helper.
// These functions have no hardware dependency and are testable on the Simulator.

import XCTest
@testable import FeedbackClient

final class MIDIBridgeTests: XCTestCase {

    // MARK: - midiDataByteCount

    func testDataByteCount_noteOff() {
        XCTAssertEqual(midiDataByteCount(for: 0x80), 2) // Note Off ch0
        XCTAssertEqual(midiDataByteCount(for: 0x8F), 2) // Note Off ch15
    }

    func testDataByteCount_noteOn() {
        XCTAssertEqual(midiDataByteCount(for: 0x90), 2)
        XCTAssertEqual(midiDataByteCount(for: 0x9F), 2)
    }

    func testDataByteCount_controlChange() {
        XCTAssertEqual(midiDataByteCount(for: 0xB0), 2) // CC ch0 (sustain pedal)
        XCTAssertEqual(midiDataByteCount(for: 0xBF), 2)
    }

    func testDataByteCount_pitchBend() {
        XCTAssertEqual(midiDataByteCount(for: 0xE0), 2)
    }

    func testDataByteCount_programChange() {
        XCTAssertEqual(midiDataByteCount(for: 0xC0), 1)
    }

    func testDataByteCount_channelPressure() {
        XCTAssertEqual(midiDataByteCount(for: 0xD0), 1)
    }

    func testDataByteCount_sysEx_returnsZero() {
        XCTAssertEqual(midiDataByteCount(for: 0xF0), 0) // SysEx start
        XCTAssertEqual(midiDataByteCount(for: 0xFF), 0) // System Reset
    }

    // MARK: - parseBLEMIDIPacket: single message

    func testParse_singleNoteOn() {
        // [Header][Timestamp][NoteOn-ch0][60][64]
        let packet = Data([0x80, 0x80, 0x90, 60, 64])
        let messages = parseBLEMIDIPacket(packet)
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages[0], [0x90, 60, 64])
    }

    func testParse_singleNoteOff() {
        let packet = Data([0x80, 0x82, 0x80, 62, 0])
        let messages = parseBLEMIDIPacket(packet)
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages[0], [0x80, 62, 0])
    }

    func testParse_sustainCC() {
        // CC64 (sustain pedal on), ch0
        let packet = Data([0x80, 0x80, 0xB0, 64, 127])
        let messages = parseBLEMIDIPacket(packet)
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages[0], [0xB0, 64, 127])
    }

    // MARK: - parseBLEMIDIPacket: multi-message

    func testParse_twoNoteOns_withSeparateTimestamps() {
        // [Header][Ts1][NoteOn][60][64][Ts2][NoteOn][62][64]
        let packet = Data([0x80, 0x80, 0x90, 60, 64, 0x81, 0x90, 62, 64])
        let messages = parseBLEMIDIPacket(packet)
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0], [0x90, 60, 64])
        XCTAssertEqual(messages[1], [0x90, 62, 64])
    }

    func testParse_noteOnAndNoteOff_withSeparateTimestamps() {
        // NoteOn 60 then NoteOff 60
        let packet = Data([0x80, 0x80, 0x90, 60, 64, 0x90, 0x80, 60, 0])
        let messages = parseBLEMIDIPacket(packet)
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0], [0x90, 60, 64])
        XCTAssertEqual(messages[1], [0x80, 60, 0])
    }

    func testParse_runningStatus_twoNoteOns() {
        // [Header][Ts1][NoteOn-ch0][60][64][Ts2][62][64]  <- second uses running status
        let packet = Data([0x80, 0x80, 0x90, 60, 64, 0x81, 62, 64])
        let messages = parseBLEMIDIPacket(packet)
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0], [0x90, 60, 64])
        XCTAssertEqual(messages[1], [0x90, 62, 64])
    }

    func testParse_midiClockInterleaved_doesNotDropSubsequentNotes() {
        // [Header][Ts1][NoteOn][60][64][Ts2][0xF8][Ts3][NoteOn][62][64]
        // Pins the break→continue fix: NoteOn(62,64) must not be silently dropped.
        let packet = Data([0x80, 0x80, 0x90, 60, 64, 0x81, 0xF8, 0x82, 0x90, 62, 64])
        let messages = parseBLEMIDIPacket(packet)
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0], [0x90, 60, 64])
        XCTAssertEqual(messages[1], [0x90, 62, 64])
    }

    func testParse_sysExInPacket_skippedAndParsingContinues() {
        // [Header][Ts][0xF0][0x41][0x10][0xF7][Ts][NoteOn][62][64]
        // Pins the SysEx body-byte advance: parser must not loop forever on 0x41/0x10.
        let packet = Data([0x80, 0x81, 0xF0, 0x41, 0x10, 0xF7, 0x82, 0x90, 62, 64])
        let messages = parseBLEMIDIPacket(packet)
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages[0], [0x90, 62, 64])
    }

    // MARK: - parseBLEMIDIPacket: filtered messages

    func testParse_activeSensing_filtered() {
        // Active Sensing (0xFE) should be silently discarded
        let packet = Data([0x80, 0x80, 0xFE])
        let messages = parseBLEMIDIPacket(packet)
        XCTAssertEqual(messages.count, 0)
    }

    func testParse_midiClock_filtered() {
        let packet = Data([0x80, 0x80, 0xF8])
        let messages = parseBLEMIDIPacket(packet)
        XCTAssertEqual(messages.count, 0)
    }

    // MARK: - parseBLEMIDIPacket: malformed / edge cases

    func testParse_emptyPacket_returnsEmpty() {
        XCTAssertEqual(parseBLEMIDIPacket(Data()).count, 0)
    }

    func testParse_tooShort_returnsEmpty() {
        XCTAssertEqual(parseBLEMIDIPacket(Data([0x80])).count, 0)
    }

    func testParse_headerOnly_returnsEmpty() {
        // Only a header byte with no MIDI data
        XCTAssertEqual(parseBLEMIDIPacket(Data([0x80, 0x81])).count, 0)
    }

    func testParse_truncatedMessage_returnsEmpty() {
        // NoteOn with only one data byte instead of two
        let packet = Data([0x80, 0x80, 0x90, 60])
        let messages = parseBLEMIDIPacket(packet)
        // Incomplete message: not enough data bytes — should not crash or return partial
        XCTAssertEqual(messages.count, 0)
    }
}
