import XCTest
@testable import SimpleX
@testable import SimpleXChat

final class DuressTests: RecordedAPITestCase {
    @MainActor
    override func tearDown() async throws {
        ChatModel.shared.duressAlertContactIds = []
        ChatModel.shared.im.reversedChatItems = []
        try await super.tearDown()
    }

    @MainActor
    func testLockClearsTheChatAndAnUnlockWhileItIsNotOpenLocksItAgain() async throws {
        try recorded("duress/owner")
        let events = try recordedEvents("duress/owner-events")
        let contact = try duressContact(events[0])
        ChatModel.shared.addChat(Chat(chatInfo: .direct(contact: contact), chatItems: [ChatItem.getSample(1, .directSnd, previewDate, "the real plan")]))
        await processReceivedMsg(events[0])
        XCTAssertEqual(ChatModel.shared.getChat(contact.id)?.chatItems.map(\.text), [])
        await processReceivedMsg(events[1])
        XCTAssertEqual(ChatModel.shared.getChat(contact.id)?.chatItems.map(\.text), [])
    }

    @MainActor
    func testLockClearsTheOpenChatAndUnlockLoadsIt() async throws {
        try recorded("duress/owner")
        let events = try recordedEvents("duress/owner-events")
        let contact = try duressContact(events[0])
        ChatModel.shared.addChat(Chat(chatInfo: .direct(contact: contact), chatItems: []))
        ChatModel.shared.chatId = contact.id
        ChatModel.shared.im.reversedChatItems = [ChatItem.getSample(1, .directSnd, previewDate, "the real plan")]
        await processReceivedMsg(events[0])
        XCTAssertEqual(ChatModel.shared.im.reversedChatItems.count, 0)
        await processReceivedMsg(events[1])
        try await assertRequested { $0.hasPrefix("/_get chat @2 initial=") }
        XCTAssertEqual(ChatModel.shared.getChat(contact.id)?.chatItems.map(\.text), ["canoe"])
    }

    @MainActor
    func testAlertMarksTheContactAndLoadsTheMadeUpHistory() async throws {
        try recorded("duress/contact")
        let events = try recordedEvents("duress/contact-events")
        guard case let .contactDuressAlert(_, contact, _) = events[0] else { return XCTFail("\(events[0].responseType)") }
        ChatModel.shared.addChat(Chat(chatInfo: .direct(contact: contact), chatItems: []))
        await processReceivedMsg(events[0])
        XCTAssertEqual(ChatModel.shared.duressAlertContactIds, [contact.contactId])
        // the chat is loaded again: it shows the made-up history
        try await waitFor { ChatModel.shared.getChat(contact.id)?.chatItems.map(\.text) == ["whale"] }
    }

    @MainActor
    func testUnlockWithoutWordIsAnsweredAndTheRealHistoryReturns() async throws {
        try recorded("duress/decision")
        let events = try recordedEvents("duress/decision-events")
        guard case .contactDuressNoWord = events[0] else { return XCTFail("\(events[0].responseType)") }
        await processReceivedMsg(events[0])
        let info = try await apiGetDuressInfo(2)
        XCTAssertTrue(info.contactUnlockPending)
        try await apiAnswerDuressUnlock(2, realHistory: true)
        guard case .contactDuressRestored = events[1] else { return XCTFail("\(events[1].responseType)") }
        guard case let .contactDuressNoWord(_, contact) = events[0] else { return }
        ChatModel.shared.addChat(Chat(chatInfo: .direct(contact: contact), chatItems: []))
        await processReceivedMsg(events[1])
        // the chat is loaded again: it shows the real history
        try await waitFor { ChatModel.shared.getChat(contact.id)?.chatItems.map(\.text) == ["\u{2022}\u{2022}\u{2022}"] }
    }

    @MainActor
    func testContactStateUnderDuress() async throws {
        try recorded("duress/contact")
        let info = try await apiGetDuressInfo(2)
        XCTAssertEqual(info, DuressInfo(ownPhrasesSet: true, contactPhrasesSet: true, contactPhrasesChanged: false, contactAlert: true, chatProtected: true, chatLocked: false))
        let alerts = try await apiGetDuressAlerts(1)
        XCTAssertEqual(alerts, [2])
        let lines = try await apiGetDuressDecoy(2)
        XCTAssertEqual(lines, [])
    }

    @MainActor
    func testOwnerStateAfterUnlock() async throws {
        try recorded("duress/owner")
        let info = try await apiGetDuressInfo(2)
        XCTAssertTrue(info.chatProtected)
        XCTAssertFalse(info.chatLocked)
        XCTAssertFalse(info.contactAlert)
    }

    // The recordings have no decoy lines, as their text is random in each run: the line is as the core encodes DecoyLine.
    func testDecoyLineDecodes() throws {
        let json = #"{"decoySent":true,"decoyText":"lunch on friday?","decoyTs":"2026-12-01T10:00:00Z"}"#
        let line = try jsonDecoder.decode(DuressDecoyLine.self, from: Data(json.utf8))
        XCTAssertEqual(line, DuressDecoyLine(decoySent: true, decoyText: "lunch on friday?", decoyTs: Date(timeIntervalSince1970: 1_796_119_200)))
    }

    func testTerminalLogHidesThePhrases() {
        let cmd = ChatCommand.apiSetDuressPhrases(contactId: 2, phrases: DuressPhrases(clearWords: ["kettle", "canoe"], duressWords: "whale"))
        XCTAssertTrue(cmd.cmdString.contains("canoe"))
        let logged = cmd.obfuscated.cmdString
        for word in ["kettle", "canoe", "whale"] {
            XCTAssertFalse(logged.contains(word), word)
        }
    }

    func testPhraseRules() {
        XCTAssertTrue(validDuressPhrase("Canoe!"))
        XCTAssertFalse(validDuressPhrase("pot"))
        XCTAssertFalse(validDuressPhrase("silver canoe"))
        XCTAssertTrue(validDuressPhrases(["kettle", "canoe"], "whale"))
        XCTAssertFalse(validDuressPhrases(["canoe"], "Canoe,"))
        XCTAssertFalse(validDuressPhrases([], "whale"))
    }

    func testIdleLockWaitsForTheWholeTimeoutAndNeverIsOff() {
        XCTAssertFalse(DuressLock.idleExpired(now: 899.9, lastActivity: 0, timeout: 900))
        XCTAssertTrue(DuressLock.idleExpired(now: 900, lastActivity: 0, timeout: 900))
        XCTAssertFalse(DuressLock.idleExpired(now: 10_000, lastActivity: 0, timeout: 0))
    }

    func testOnlyDirectChatsLockOnLeaving() {
        XCTAssertEqual(DuressLock.contactId("@2"), 2)
        XCTAssertNil(DuressLock.contactId("#2"))
        XCTAssertNil(DuressLock.contactId(nil))
    }

    @MainActor
    func testPanicLockClosesTheOpenChat() {
        ChatModel.shared.chatId = "@2"
        DuressLock.shared.lockAllNow()
        XCTAssertNil(ChatModel.shared.chatId)
    }

    private func duressContact(_ event: ChatEvent) throws -> Contact {
        let contact: Contact? = if case let .duressChatLocked(_, contact) = event { contact } else { nil }
        return try XCTUnwrap(contact, "not a lock event: \(event.responseType)")
    }
}
