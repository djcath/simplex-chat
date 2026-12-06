package chat.simplex.common.views.chat

import InfoRow
import SectionBottomSpacer
import SectionDividerSpaced
import SectionItemView
import SectionTextFooter
import SectionView
import androidx.compose.desktop.ui.tooling.preview.Preview
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.MaterialTheme
import androidx.compose.material.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.unit.dp
import androidx.compose.ui.text.style.TextAlign
import chat.simplex.common.AppLock
import chat.simplex.common.model.*
import chat.simplex.common.model.ChatController.appPrefs
import chat.simplex.common.platform.ColumnWithScrollBar
import chat.simplex.common.platform.chatModel
import chat.simplex.common.ui.theme.*
import chat.simplex.common.views.chat.item.previewDate
import chat.simplex.common.views.helpers.*
import chat.simplex.common.views.usersettings.SettingsActionItem
import chat.simplex.res.*
import dev.icerock.moko.resources.compose.painterResource
import dev.icerock.moko.resources.compose.stringResource
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.withContext
import kotlinx.datetime.Clock

// Duress code words of a direct chat: the core keeps both sides' state; this screen reads it and
// sends the commands. Spec: spec/client/chat-view.md#11-duress-code-words
@Composable
fun DuressView(rhId: Long?, contact: Contact, close: () -> Unit) {
  val info = remember { mutableStateOf<DuressInfo?>(null) }
  fun reload() {
    withBGApi { info.value = chatModel.controller.apiGetDuressInfo(rhId, contact.contactId) }
  }
  LaunchedEffect(Unit) { reload() }
  val alert = remember { derivedStateOf { contact.contactId in chatModel.duressAlertContactIds.value } }
  ModalView(close) {
    DuressLayout(
      contact,
      info.value,
      alert.value,
      setPhrases = {
        ModalManager.end.showModalCloseable { closePhrases ->
          DuressPhrasesView(rhId, contact, change = info.value?.ownPhrasesSet == true) {
            closePhrases()
            reload()
          }
        }
      },
      lockChat = {
        withBGApi { if (chatModel.controller.apiLockDuressChat(rhId, contact.contactId)) reload() }
      },
      acceptPhrases = {
        AlertManager.shared.showAlertDialog(
          title = generalGetString(MR.strings.duress_accept_phrases_title),
          text = String.format(generalGetString(MR.strings.duress_accept_phrases_desc), contact.displayName),
          confirmText = generalGetString(MR.strings.duress_accept_phrases_confirm),
          onConfirm = { withBGApi { if (chatModel.controller.apiAcceptDuressSetup(rhId, contact.contactId)) reload() } },
          parseHtml = false
        )
      },
      requestCheck = {
        withBGApi { chatModel.controller.apiRequestDuressCheck(rhId, contact.contactId) }
      },
      answerUnlock = { showDuressDecisionAlert(rhId, contact) { reload() } },
      clearAlert = {
        withBGApi {
          if (chatModel.controller.apiClearDuressAlert(rhId, contact.contactId)) {
            withContext(Dispatchers.Main) { chatModel.duressAlertContactIds.value -= contact.contactId }
            reload()
          }
        }
      },
      burnKey = {
        AlertManager.shared.showAlertDialog(
          title = generalGetString(MR.strings.duress_burn_key_title),
          text = String.format(generalGetString(MR.strings.duress_burn_key_desc), contact.displayName),
          confirmText = generalGetString(MR.strings.duress_burn_key_confirm),
          onConfirm = { withBGApi { if (chatModel.controller.apiBurnDuressKey(rhId, contact.contactId)) reload() } },
          destructive = true,
          parseHtml = false
        )
      }
    )
  }
}

@Composable
private fun DuressLayout(
  contact: Contact,
  info: DuressInfo?,
  alert: Boolean,
  setPhrases: () -> Unit,
  lockChat: () -> Unit,
  acceptPhrases: () -> Unit,
  requestCheck: () -> Unit,
  answerUnlock: () -> Unit,
  clearAlert: () -> Unit,
  burnKey: () -> Unit,
  idleLock: State<Int> = remember { appPrefs.duressIdleLock.state },
  setIdleLock: (Int) -> Unit = { appPrefs.duressIdleLock.set(it) },
) {
  ColumnWithScrollBar {
    AppBarTitle(stringResource(MR.strings.duress_code_words))
    SectionView(stringResource(MR.strings.duress_your_code_words).uppercase()) {
      SettingsActionItem(
        painterResource(MR.images.ic_shield),
        stringResource(if (info?.ownPhrasesSet == true) MR.strings.duress_change_phrases else MR.strings.duress_set_phrases),
        click = setPhrases
      )
      if (info?.chatProtected == true) {
        InfoRow(
          stringResource(MR.strings.duress_this_chat),
          stringResource(if (info.chatLocked) MR.strings.duress_chat_locked else MR.strings.duress_chat_unlocked)
        )
        if (!info.chatLocked) {
          SettingsActionItem(painterResource(MR.images.ic_lock), stringResource(MR.strings.duress_lock_now), click = lockChat)
        }
      }
      if (info?.ownPhrasesSet == true) {
        val options = remember { duressIdleLockOptions.map { it to duressIdleLockText(it) } }
        ExposedDropDownSettingRow(stringResource(MR.strings.duress_idle_lock), options, idleLock, onSelected = setIdleLock)
      }
    }
    SectionTextFooter(String.format(stringResource(MR.strings.duress_your_code_words_footer), contact.displayName))
    if (info?.ownPhrasesSet == true) SectionTextFooter(stringResource(MR.strings.duress_panic_footer))
    SectionDividerSpaced()

    SectionView(String.format(stringResource(MR.strings.duress_their_code_words), contact.displayName).uppercase()) {
      if (info?.contactUnlockPending == true) {
        SettingsActionItem(painterResource(MR.images.ic_lock_open_right), stringResource(MR.strings.duress_answer_unlock), click = answerUnlock, iconColor = WarningOrange)
      }
      if (alert) {
        SettingsActionItem(painterResource(MR.images.ic_check), stringResource(MR.strings.duress_clear_warning), click = clearAlert)
      }
      if (info?.contactPhrasesChanged == true) {
        SettingsActionItem(painterResource(MR.images.ic_check_circle), stringResource(MR.strings.duress_accept_phrases), click = acceptPhrases, iconColor = WarningOrange)
      }
      if (info?.contactPhrasesSet == true) {
        SettingsActionItem(painterResource(MR.images.ic_refresh), stringResource(MR.strings.duress_request_check), click = requestCheck)
        SettingsActionItem(painterResource(MR.images.ic_delete_forever), stringResource(MR.strings.duress_burn_key), click = burnKey, textColor = Color.Red, iconColor = Color.Red)
      } else {
        SectionItemView {
          Text(String.format(stringResource(MR.strings.duress_contact_not_set), contact.displayName), color = MaterialTheme.colors.secondary)
        }
      }
    }
    SectionTextFooter(stringResource(MR.strings.duress_their_code_words_footer))
    SectionBottomSpacer()
  }
}

private fun duressIdleLockText(t: Int): String =
  if (t == 0) generalGetString(MR.strings.duress_idle_never) else generalGetString(MR.strings.la_minutes).format(t / 60)

// The core enforces the same rules; checking here only keeps Save disabled until they hold.
fun duressPhraseWords(phrase: String): List<String> =
  phrase.lowercase().map { if (it.isLetterOrDigit()) it else ' ' }.joinToString("").split(' ').filter { it.isNotEmpty() }

fun validDuressPhrase(phrase: String): Boolean {
  val words = duressPhraseWords(phrase)
  return words.size == 1 && words[0].length >= 4
}

fun validDuressPhrases(clear: List<String>, duress: String): Boolean {
  val all = (clear + duress).map { duressPhraseWords(it) }
  return clear.size in 1..5 && (clear + duress).all(::validDuressPhrase) && all.toSet().size == all.size
}

@Composable
fun DuressPhrasesView(rhId: Long?, contact: Contact, change: Boolean, done: () -> Unit) {
  val clear = remember { mutableStateListOf(mutableStateOf(TextFieldValue())) }
  val duress = remember { mutableStateOf(TextFieldValue()) }
  val valid = validDuressPhrases(clear.map { it.value.text }, duress.value.text)
  ColumnWithScrollBar {
    AppBarTitle(stringResource(if (change) MR.strings.duress_change_phrases else MR.strings.duress_set_phrases))
    SectionView(stringResource(MR.strings.duress_clear_phrases).uppercase()) {
      clear.forEach { phrase ->
        SectionItemView {
          DefaultConfigurableTextField(phrase, stringResource(MR.strings.duress_clear_phrase_placeholder), isValid = { it.isEmpty() || validDuressPhrase(it) }, keyboardType = KeyboardType.Password)
        }
      }
      if (clear.size < 5) {
        SettingsActionItem(painterResource(MR.images.ic_add), stringResource(MR.strings.duress_add_clear_phrase), click = { clear.add(mutableStateOf(TextFieldValue())) })
      }
    }
    SectionTextFooter(stringResource(MR.strings.duress_clear_phrases_footer))
    SectionDividerSpaced()
    SectionView(stringResource(MR.strings.duress_duress_phrase).uppercase()) {
      SectionItemView {
        DefaultConfigurableTextField(duress, stringResource(MR.strings.duress_duress_phrase_placeholder), isValid = { it.isEmpty() || validDuressPhrase(it) }, keyboardType = KeyboardType.Password)
      }
    }
    SectionTextFooter(String.format(stringResource(MR.strings.duress_duress_phrase_footer), contact.displayName))
    SectionDividerSpaced()
    SectionView {
      SettingsActionItem(
        painterResource(MR.images.ic_check),
        stringResource(MR.strings.duress_save_phrases),
        click = {
          withBGApi {
            val phrases = DuressPhrases(clear.map { it.value.text }, duress.value.text)
            if (chatModel.controller.apiSetDuressPhrases(rhId, contact.contactId, phrases)) withContext(Dispatchers.Main) { done() }
          }
        },
        disabled = !valid
      )
    }
    SectionTextFooter(stringResource(MR.strings.duress_save_phrases_footer))
    SectionBottomSpacer()
  }
}

// The contact used the duress word, or this user chose the made-up history for them: this chat now shows it.
fun showDuressAlert(contact: Contact) {
  AlertManager.shared.showAlertMsg(
    String.format(generalGetString(MR.strings.duress_alert_title), contact.displayName),
    generalGetString(MR.strings.duress_alert_desc)
  )
}

// The contact unlocked without a code word: this user chooses which history their chat opens.
// Without an answer the chat stays locked; it can be answered later in the code words screen.
fun showDuressDecisionAlert(rhId: Long?, contact: Contact, answered: () -> Unit = {}) {
  fun answer(real: Boolean) {
    AlertManager.shared.hideAlert()
    withBGApi { if (chatModel.controller.apiAnswerDuressUnlock(rhId, contact.contactId, real)) withContext(Dispatchers.Main) { answered() } }
  }
  AlertManager.shared.showAlertDialogButtonsColumn(
    title = String.format(generalGetString(MR.strings.duress_no_word_title), contact.displayName),
    text = generalGetString(MR.strings.duress_no_word_desc),
    parseHtml = false
  ) {
    Column {
      SectionItemView({ answer(true) }) {
        Text(generalGetString(MR.strings.duress_no_word_real), Modifier.fillMaxWidth(), textAlign = TextAlign.Center, color = MaterialTheme.colors.primary)
      }
      SectionItemView({ answer(false) }) {
        Text(generalGetString(MR.strings.duress_no_word_fake), Modifier.fillMaxWidth(), textAlign = TextAlign.Center, color = WarningOrange)
      }
      SectionItemView({ AlertManager.shared.hideAlert() }) {
        Text(generalGetString(MR.strings.duress_no_word_later), Modifier.fillMaxWidth(), textAlign = TextAlign.Center, color = MaterialTheme.colors.secondary)
      }
    }
  }
}

// Offered when a new contact connects: verify the security code, then set code words.
fun offerDuressSetup(rhId: Long?, contact: Contact) {
  AlertManager.shared.showAlertDialog(
    title = String.format(generalGetString(MR.strings.duress_setup_offer_title), contact.displayName),
    text = generalGetString(MR.strings.duress_setup_offer_desc),
    confirmText = generalGetString(MR.strings.duress_setup_offer_confirm),
    dismissText = generalGetString(MR.strings.duress_no_word_later),
    onConfirm = { ModalManager.end.showModalCloseable { close -> DuressSetupView(rhId, contact, close) } },
    parseHtml = false
  )
}

@Composable
fun DuressSetupView(rhId: Long?, contact: Contact, close: () -> Unit) {
  val ct = remember { derivedStateOf { (chatModel.getContactChat(contact.contactId)?.chatInfo as? ChatInfo.Direct)?.contact ?: contact } }
  val code = remember { mutableStateOf<String?>(null) }
  LaunchedEffect(Unit) { code.value = chatModel.controller.apiGetContactCode(rhId, contact.contactId)?.second }
  if (ct.value.verified) {
    DuressPhrasesView(rhId, ct.value, change = false, done = close)
  } else {
    Column {
      VerifyCodeView(
        ct.value.displayName,
        code.value,
        connectionVerified = false,
        verify = { newCode ->
          chatModel.controller.apiVerifyContact(rhId, contact.contactId, newCode)?.also { (verified, existingCode) ->
            withContext(Dispatchers.Main) {
              chatModel.chatsContext.updateContact(
                rhId,
                ct.value.copy(activeConn = ct.value.activeConn?.copy(connectionCode = if (verified) SecurityCode(existingCode, Clock.System.now()) else null))
              )
            }
          }
        },
        close = {},
        verifyDescription = MR.strings.to_verify_compare
      )
      SectionTextFooter(String.format(stringResource(MR.strings.duress_setup_verify_footer), ct.value.displayName))
    }
  }
}

fun lockAllDuressChats() {
  if (chatModel.chatRunning.value == true) withBGApi { chatModel.controller.apiLockAllDuressChats(chatModel.remoteHostId()) }
}

// Panic gesture (press and hold "Your chats"): closes the open chat and every screen, and locks every chat.
fun lockDuressChatsNow() {
  ModalManager.closeAllModalsEverywhere()
  chatModel.chatId.value = null
  lockAllDuressChats()
}

object DuressIdle {
  @Volatile var lastActivity: Long = AppLock.elapsedRealtime()
  // set once the inactivity lock ran, cleared by activity and by an unlock
  @Volatile var idleLocked = false
  fun touch() {
    lastActivity = AppLock.elapsedRealtime()
    idleLocked = false
  }
}

val duressIdleLockOptions = listOf(60, 300, 900, 1800, 0)

fun duressIdleExpired(now: Long, lastActivity: Long, timeoutSec: Int): Boolean =
  timeoutSec > 0 && now - lastActivity >= timeoutSec * 1000L

fun Modifier.recordDuressActivity(): Modifier =
  pointerInput(Unit) {
    awaitPointerEventScope {
      while (true) {
        awaitPointerEvent(PointerEventPass.Initial)
        DuressIdle.touch()
      }
    }
  }.onPreviewKeyEvent { DuressIdle.touch(); false }

// Called once from MainScreen: locks every chat once per period without touches, clicks or keys.
suspend fun lockDuressChatsWhenIdle() {
  while (true) {
    delay(5000)
    val idle = duressIdleExpired(AppLock.elapsedRealtime(), DuressIdle.lastActivity, appPrefs.duressIdleLock.get())
    if (idle && !DuressIdle.idleLocked && chatModel.chatRunning.value == true) {
      chatModel.controller.apiLockAllDuressChats(chatModel.remoteHostId())
      DuressIdle.idleLocked = true
    }
  }
}

// A chat's session ends when the user leaves it: its history goes back into its vault.
// Called once from MainScreen; locking a chat without duress code words does nothing.
suspend fun lockDuressChatsOnLeave() {
  var previous: String? = null
  snapshotFlow { chatModel.chatId.value }
    .distinctUntilChanged()
    .collect { chatId ->
      val left = previous
      previous = chatId
      val contactId = if (left != null && left.startsWith(ChatType.Direct.type)) left.removePrefix(ChatType.Direct.type).toLongOrNull() else null
      if (contactId != null) chatModel.controller.apiLockDuressChat(chatModel.remoteHostId(), contactId)
    }
}

@Preview
@Composable
fun PreviewDuressLayout() {
  SimpleXTheme {
    DuressLayout(
      Contact.sampleData,
      DuressInfo(ownPhrasesSet = true, contactPhrasesSet = true, contactPhrasesChanged = true, contactAlert = true, chatProtected = true, chatLocked = false, contactUnlockPending = true),
      alert = true,
      setPhrases = {}, lockChat = {}, acceptPhrases = {}, requestCheck = {}, answerUnlock = {}, clearAlert = {}, burnKey = {}
    )
  }
}
