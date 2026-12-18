import CryptoKit
import Foundation
import XCTest

@testable import AgendaMeetingCore

/// The shared-meeting pieces without a network: the QR invite, consent,
/// and what a shared transcript carries. The group protocol (roster, relay,
/// removal, resume) is in `SharedMeetingGroupTests`.
final class SharedMeetingSessionTests: XCTestCase {
    private let hostID = MeetingIdentity()
    private let guestID = MeetingIdentity()
    private let meetingID = "session-1"

    private func shared(by identity: MeetingIdentity, owner: Int, name: String) -> SharedTranscript {
        let (transcript, levels) = SharedMeetingFixtures.recording(owner: owner, ownerName: name)
        return SharedTranscript(transcript: transcript, meetingID: meetingID, senderID: identity.id,
                                senderName: name, levels: levels)
    }

    // MARK: Invite (QR)

    func testInviteRoundTripsAndFitsAQRCode() throws {
        let invite = try SharedMeetingInvite.make(meetingID: meetingID, host: hostID, hostName: "Avery",
                                                  sensitivity: .sensitive, arrival: .airdrop)
        let text = invite.encoded
        XCTAssertTrue(text.hasPrefix("AGJN2."))
        XCTAssertLessThan(text.count, 650)
        let back = try SharedMeetingInvite(encoded: text)
        XCTAssertEqual(back, try SharedMeetingInvite(
            meetingID: invite.meetingID, host: invite.host, hostName: invite.hostName, nonce: invite.nonce,
            linkSecret: invite.linkSecret, serviceName: invite.serviceName,
            expiresAt: Date(timeIntervalSince1970: TimeInterval(Int64(invite.expiresAt.timeIntervalSince1970))),
            capacity: 6, sensitivity: .sensitive, arrival: .airdrop))
        XCTAssertEqual(back.linkKey.withUnsafeBytes { Data($0) }, invite.linkKey.withUnsafeBytes { Data($0) })
        XCTAssertEqual(back.host.fingerprint, hostID.fingerprint)
        XCTAssertThrowsError(try SharedMeetingInvite.make(meetingID: meetingID, host: hostID, hostName: "Avery", capacity: 7))
    }

    func testInviteRejectsJunkAndTamperedHostCard() throws {
        XCTAssertThrowsError(try SharedMeetingInvite(encoded: "hello"))
        XCTAssertThrowsError(try SharedMeetingInvite(encoded: "AGJN3.abc")) {
            XCTAssertEqual($0 as? MeetingTrustError, .unsupportedVersion("AGJN3"))
        }
        let invite = try SharedMeetingInvite.make(meetingID: meetingID, host: hostID, hostName: "Avery")
        // Swap in another identity's agreement key: the card no longer verifies.
        let other = try MeetingIdentity().card()
        let json = MeetingTrust.base64URLDecode(String(invite.encoded.dropFirst(6)))!
        var object = try JSONSerialization.jsonObject(with: json) as! [String: Any]
        let card = try MeetingParticipantCard(encoded: object["h"] as! String)
        let forged = "AGID1." + MeetingTrust.base64URLEncode(card.signingKey + other.agreementKey + card.signature)
        object["h"] = forged
        let tampered = "AGJN2." + MeetingTrust.base64URLEncode(try JSONSerialization.data(withJSONObject: object))
        XCTAssertThrowsError(try SharedMeetingInvite(encoded: tampered))
    }

    // MARK: Consent

    func testConsentIsSignedOverItsSensitivity() throws {
        let consent = try SharedMeetingConsent(meetingID: meetingID, identity: guestID, name: "Blake", role: "guest",
                                               sensitivity: .sensitive)
        XCTAssertTrue(consent.isValid(meetingID: meetingID, role: "guest"))
        XCTAssertFalse(consent.isValid(meetingID: meetingID, role: "host"))
        XCTAssertFalse(consent.isValid(meetingID: "other", role: "guest"))
        let lowered = SharedMeetingConsent(meetingID: consent.meetingID, participant: consent.participant,
                                           name: consent.name, role: consent.role, sensitivity: .normal,
                                           terms: consent.terms, consentedAt: consent.consentedAt,
                                           signature: consent.signature)
        XCTAssertFalse(lowered.isValid(meetingID: meetingID, role: "guest"), "sensitivity can't be edited")
        let old = SharedMeetingConsent(meetingID: consent.meetingID, participant: consent.participant,
                                       name: consent.name, role: consent.role, sensitivity: consent.sensitivity,
                                       terms: "transcripts-only-v1", consentedAt: consent.consentedAt,
                                       signature: consent.signature)
        XCTAssertFalse(old.isValid(meetingID: meetingID, role: "guest"), "the stage 1 terms don't cover stage 3")
    }

    // MARK: What is shared

    func testATranscriptCarriesNoBoardData() throws {
        let fromGuest = shared(by: guestID, owner: 1, name: "Blake")
        let text = String(decoding: try JSONEncoder().encode(fromGuest), as: UTF8.self)
        for secret in ["private", "Private", "Someone typed", "bookmark", "audio"] {
            XCTAssertFalse(text.contains(secret), secret)
        }
        // The other person keeps only a neutral label.
        XCTAssertEqual(fromGuest.speakers.map(\.label).sorted(), ["Blake", "Speaker 2"])
    }

    func testWithoutAVoiceProfileMatchNobodyIsNamedTheSender() {
        // D1: no loudness guess, even when one voice is clearly loudest:
        // a closer or louder other person would get the sender's name.
        var (transcript, levels) = SharedMeetingFixtures.recording(owner: 1, ownerName: "Blake")
        for index in transcript.speakers.indices {
            transcript.speakers[index].isOwner = false
            transcript.speakers[index].label = "Speaker \(index + 1)"
        }
        let shared = SharedTranscript(transcript: transcript, meetingID: meetingID, senderID: guestID.id,
                                      senderName: "Blake", levels: levels)
        XCTAssertFalse(shared.speakers.contains { $0.isSender })
        XCTAssertFalse(shared.namesSender)
        XCTAssertFalse(shared.speakers.map(\.label).contains("Blake"), "the sender's name never lands on a guess")
        let matched = SharedTranscript(transcript: SharedMeetingFixtures.recording(owner: 1, ownerName: "Blake").0,
                                       meetingID: meetingID, senderID: guestID.id, senderName: "Blake", levels: levels)
        XCTAssertTrue(matched.namesSender)
    }

    func testFiledSharedTranscriptNamesThePersonNotADevice() {
        let (transcript, levels) = SharedMeetingFixtures.recording(owner: 1, ownerName: "Blake")
        let shared = SharedTranscript(transcript: transcript, meetingID: meetingID, senderID: guestID.id,
                                      senderName: "Blake", levels: levels)
        let filed = shared.meetingTranscript(sessionID: "session-1", title: "Weekly", locale: "en_US")
        XCTAssertEqual(filed.recordedOn, "shared")
        XCTAssertEqual(filed.sharedBy, "Blake")
        XCTAssertEqual(filed.sessionID, "session-1")
        // Older transcripts without the field still decode.
        var json = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(filed)) as! [String: Any]
        json["sharedBy"] = nil
        let old = try! JSONDecoder().decode(MeetingTranscript.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.sharedBy)
    }

    func testFiledTranscriptKeepsWordSpacingForBareTokens() {
        // Some recognizers emit "Thanks", "for" with no leading spaces.
        var (transcript, _) = SharedMeetingFixtures.recording(owner: 1, ownerName: "Blake")
        transcript.words = transcript.words?.map {
            MeetingWord(text: $0.text.trimmingCharacters(in: .whitespaces), start: $0.start, end: $0.end)
        }
        let filed = SharedTranscript(transcript: transcript, meetingID: meetingID, senderID: guestID.id, senderName: "Blake")
            .meetingTranscript(sessionID: "s", title: "t", locale: "en_US")
        XCTAssertEqual(filed.turns.first?.text, SharedMeetingFixtures.script[0].text)
        XCTAssertEqual(filed.recordedOn, "shared")
        XCTAssertEqual(filed.turns.count, 4)
    }
}
