package chat.simplex.app

import chat.simplex.common.model.*
import chat.simplex.common.platform.chatSendCmdRetry
import chat.simplex.common.platform.ntfManager
import chat.simplex.common.views.chat.duressIdleExpired
import chat.simplex.common.views.chat.lockDuressChatsNow
import chat.simplex.common.views.chat.validDuressPhrase
import chat.simplex.common.views.chat.validDuressPhrases
import chat.simplex.common.views.chat.item.previewDate
import chat.simplex.common.views.helpers.AlertManager
import chat.simplex.common.views.helpers.withBGApi
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlin.test.*

// Replays the core's recordings in tests/fixtures/api/duress (testDuressAppFixtures in tests/ChatTests/Duress.hs).
class DuressTest {
  private val sendCmd = chatSendCmdRetry

  @BeforeTest
  fun setUp() {
    ntfManager = recordingNtfManager {}
    ChatModel.chatsContext.chats.value.clear()
    ChatModel.chatsContext.chatItems.value.clear()
    ChatModel.currentUser.value = User.sampleData
    ChatModel.users.add(UserInfo(User.sampleData, 0))
  }

  @AfterTest
  fun tearDown() {
    runBlocking {
      withBGApi {}.join()
      withContext(Dispatchers.Main) {}
    }
    ChatModel.chatsContext.chats.value.clear()
    ChatModel.chatsContext.chatItems.value.clear()
    ChatModel.chatId.value = null
    ChatModel.terminalItems.value = listOf()
    ChatModel.currentUser.value = null
    ChatModel.users.clear()
    ChatModel.duressAlertContactIds.value = emptySet()
    AlertManager.shared.hideAllAlerts()
    chatSendCmdRetry = sendCmd
  }

  @Test
  fun lockClearsTheChatAndUnlockReloadsTheOpenChat() = recorded("duress/owner-events") { (locked, unlocked) ->
    // the open chat loads its items as the recorded preview gives them
    val requested = commands("duress/owner", mapOf("/_get chat @2 initial=" to "/_get chat @2 count=1"))
    val contact = ((locked as API.Result).res as CR.DuressChatLocked).contact
    val item = ChatItem.getSampleData(1, CIDirection.DirectSnd(), previewDate, "the real plan")
    withContext(Dispatchers.Main) {
      ChatModel.chatsContext.addChat(Chat(remoteHostId = null, chatInfo = ChatInfo.Direct(contact), chatItems = listOf(item)))
      ChatModel.chatId.value = contact.id
      ChatModel.terminalItems.value = listOf(TerminalItem.cmd(null, CC.ApiGetChats(1)))
    }
    ChatController.processReceivedMsg(locked)
    assertEventually(listOf<String>()) { previewTexts(contact) }
    assertEquals(listOf(), ChatModel.terminalItems.value)
    ChatController.processReceivedMsg(unlocked)
    assertEventually(listOf("silver canoe")) { previewTexts(contact) }
    assertFalse(requested.contains("/_duress lock @2"))
  }

  @Test
  fun unlockOfAChatNotOpenLocksItAgain() = recorded("duress/owner-events") { (locked, unlocked) ->
    val requested = commands("duress/owner")
    val contact = ((locked as API.Result).res as CR.DuressChatLocked).contact
    withContext(Dispatchers.Main) {
      ChatModel.chatsContext.addChat(Chat(remoteHostId = null, chatInfo = ChatInfo.Direct(contact), chatItems = listOf()))
    }
    ChatController.processReceivedMsg(unlocked)
    assertEventually(true) { requested.contains("/_duress lock @2") }
    assertEquals(listOf<String>(), previewTexts(contact))
  }

  @Test
  fun alertWarnsAndShowsTheMadeUpHistory() = recorded("duress/contact-events") { (alert) ->
    val requested = commands("duress/contact")
    val contact = ((alert as API.Result).res as CR.ContactDuressAlert).contact
    withContext(Dispatchers.Main) { ChatModel.chatsContext.addChat(Chat(remoteHostId = null, chatInfo = ChatInfo.Direct(contact), chatItems = listOf())) }
    ChatController.processReceivedMsg(alert)
    assertEventually(setOf(contact.contactId)) { ChatModel.duressAlertContactIds.value }
    assertTrue(AlertManager.shared.hasAlertsShown())
    assertEventually(true) { requested.contains("/_get chat @2 count=1") }
  }

  @Test
  fun unlockWithoutWordAsksAndTheAnswerIsSent() = recorded("duress/decision-events") { (noWord, restored) ->
    val requested = commands("duress/decision")
    val contact = ((noWord as API.Result).res as CR.ContactDuressNoWord).contact
    withContext(Dispatchers.Main) { ChatModel.chatsContext.addChat(Chat(remoteHostId = null, chatInfo = ChatInfo.Direct(contact), chatItems = listOf())) }
    ChatController.processReceivedMsg(noWord)
    assertTrue(AlertManager.shared.hasAlertsShown())
    assertEquals(true, ChatController.apiGetDuressInfo(null, 2)?.contactUnlockPending)
    assertTrue(ChatController.apiAnswerDuressUnlock(null, 2, realHistory = true))
    assertTrue(requested.contains("/_duress answer @2 real"))
    // the real history returns: the chat is loaded again
    assertTrue((restored as API.Result).res is CR.ContactDuressRestored)
    ChatController.processReceivedMsg(restored)
    assertEventually(true) { requested.contains("/_get chat @2 count=1") }
  }

  @Test
  fun contactStateAlertsAndDecoyAreRead() = runBlocking {
    commands("duress/contact")
    val info = ChatController.apiGetDuressInfo(null, 2)
    assertEquals(DuressInfo(ownPhrasesSet = true, contactPhrasesSet = true, contactPhrasesChanged = false, contactAlert = true, chatProtected = true, chatLocked = false), info)
    assertEquals(setOf(2L), ChatController.apiGetDuressAlerts(null))
    assertEquals(listOf(), ChatController.apiGetDuressDecoy(null, 2))
  }

  @Test
  fun ownerStateIsRead() = runBlocking {
    commands("duress/owner")
    val info = ChatController.apiGetDuressInfo(null, 2)
    assertEquals(DuressInfo(ownPhrasesSet = true, contactPhrasesSet = true, contactPhrasesChanged = false, contactAlert = false, chatProtected = true, chatLocked = false), info)
  }

  @Test
  fun phrasesFollowTheCoreRules() {
    assertTrue(validDuressPhrase("canoe"))
    assertTrue(validDuressPhrase("Whale!"))
    assertFalse(validDuressPhrase("pot"))
    assertFalse(validDuressPhrase("silver canoe"))
    assertTrue(validDuressPhrases(listOf("kettle", "canoe"), "whale"))
    assertFalse(validDuressPhrases(listOf("whale"), "Whale,"))
    assertFalse(validDuressPhrases(listOf(), "whale"))
    assertFalse(validDuressPhrases(List(6) { "teapot$it" }, "whale"))
  }

  @Test
  fun terminalLogHidesThePhrases() {
    val cmd = CC.APISetDuressPhrases(2, DuressPhrases(listOf("kettle", "canoe"), "whale"))
    assertTrue(cmd.cmdString.contains("canoe"))
    val logged = cmd.obfuscated.cmdString
    listOf("kettle", "canoe", "whale").forEach { assertFalse(logged.contains(it), it) }
    assertEquals(3, Regex("\\*\\*\\*").findAll(logged).count())
  }

  @Test
  fun idleLockWaitsForTheWholeTimeoutAndNeverIsOff() {
    assertFalse(duressIdleExpired(now = 899_999, lastActivity = 0, timeoutSec = 900))
    assertTrue(duressIdleExpired(now = 900_000, lastActivity = 0, timeoutSec = 900))
    assertFalse(duressIdleExpired(now = 10_000_000, lastActivity = 0, timeoutSec = 0))
  }

  @Test
  fun panicLockClosesTheOpenChat() {
    ChatModel.chatId.value = "@2"
    lockDuressChatsNow()
    assertNull(ChatModel.chatId.value)
  }

  // aliases: a command starting with a key gets the recorded response of its value
  private fun commands(fixture: String, aliases: Map<String, String> = mapOf()): List<String> {
    val responses = Json.parseToJsonElement(fixtureText(fixture)).jsonObject.getValue("commands").jsonObject
    val requested = java.util.Collections.synchronizedList(mutableListOf<String>())
    chatSendCmdRetry = { _, cmd, _ ->
      requested.add(cmd)
      val key = aliases.entries.firstOrNull { cmd.startsWith(it.key) }?.value ?: cmd
      responses.getValue(key).toString()
    }
    return requested
  }

  private fun previewTexts(contact: Contact): List<String> =
    ChatModel.chatsContext.chats.value.firstOrNull { it.id == ChatInfo.Direct(contact).id }?.chatItems?.map { it.text } ?: listOf()
}
