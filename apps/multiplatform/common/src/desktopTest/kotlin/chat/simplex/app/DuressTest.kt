package chat.simplex.app

import chat.simplex.common.model.*
import chat.simplex.common.platform.chatSendCmdRetry
import chat.simplex.common.platform.ntfManager
import chat.simplex.common.views.chat.duressIdleExpired
import chat.simplex.common.views.chat.lockDuressChatsNow
import chat.simplex.common.views.chat.validDuressPhrase
import chat.simplex.common.views.chat.validDuressPhrases
import chat.simplex.common.views.chat.item.previewDate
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
    ChatModel.currentUser.value = null
    ChatModel.users.clear()
    ChatModel.duressAlertContactIds.value = emptySet()
    chatSendCmdRetry = sendCmd
  }

  @Test
  fun lockClearsTheChatAndUnlockReloadsIt() = recorded("duress/owner-events") { (locked, unlocked) ->
    commands("duress/owner")
    val contact = ((locked as API.Result).res as CR.DuressChatLocked).contact
    val item = ChatItem.getSampleData(1, CIDirection.DirectSnd(), previewDate, "the real plan")
    withContext(Dispatchers.Main) {
      ChatModel.chatsContext.addChat(Chat(remoteHostId = null, chatInfo = ChatInfo.Direct(contact), chatItems = listOf(item)))
    }
    ChatController.processReceivedMsg(locked)
    assertEventually(listOf<String>()) { previewTexts(contact) }
    ChatController.processReceivedMsg(unlocked)
    assertEventually(listOf("silver canoe")) { previewTexts(contact) }
  }

  @Test
  fun alertMarksTheContact() = recorded("duress/contact-events") { (alert) ->
    val contact = ((alert as API.Result).res as CR.ContactDuressAlert).contact
    ChatController.processReceivedMsg(alert)
    assertEventually(setOf(contact.contactId)) { ChatModel.duressAlertContactIds.value }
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
    assertTrue(validDuressPhrase("silver canoe"))
    assertTrue(validDuressPhrase("Blue whale, bay!"))
    assertFalse(validDuressPhrase("hi"))
    assertFalse(validDuressPhrase("one two three four five"))
    assertTrue(validDuressPhrases(listOf("orange kettle", "silver canoe"), "blue whale bay"))
    assertFalse(validDuressPhrases(listOf("blue whale bay"), "Blue whale, bay"))
    assertFalse(validDuressPhrases(listOf(), "blue whale bay"))
    assertFalse(validDuressPhrases(List(6) { "green tea pot $it" }, "blue whale bay"))
  }

  @Test
  fun terminalLogHidesThePhrases() {
    val cmd = CC.APISetDuressPhrases(2, DuressPhrases(listOf("orange kettle", "silver canoe"), "blue whale bay"))
    assertTrue(cmd.cmdString.contains("silver canoe"))
    val logged = cmd.obfuscated.cmdString
    listOf("orange", "kettle", "silver", "canoe", "blue", "whale", "bay").forEach { assertFalse(logged.contains(it), it) }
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

  private fun commands(fixture: String) {
    val responses = Json.parseToJsonElement(fixtureText(fixture)).jsonObject.getValue("commands").jsonObject
    chatSendCmdRetry = { _, cmd, _ -> responses.getValue(cmd).toString() }
  }

  private fun previewTexts(contact: Contact): List<String> =
    ChatModel.chatsContext.chats.value.firstOrNull { it.id == ChatInfo.Direct(contact).id }?.chatItems?.map { it.text } ?: listOf()
}
