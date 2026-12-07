package chat.simplex.common.model

import chat.simplex.common.platform.Log
import chat.simplex.common.platform.TAG
import chat.simplex.common.platform.chatModel
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.KSerializer
import kotlinx.serialization.builtins.nullable
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder

// Reads a profile's badge from the core and drops it unless VeilX shows badges.
object VeilBadgeSerializer : KSerializer<LocalBadge?> {
  private val inner = LocalBadge.serializer().nullable
  override val descriptor = inner.descriptor
  override fun deserialize(decoder: Decoder): LocalBadge? =
    decoder.decodeSerializableValue(inner).takeIf { VeilPolicy.supporterBadges }
  override fun serialize(encoder: Encoder, value: LocalBadge?) = encoder.encodeSerializableValue(inner, value)
}

// The settings that VeilX makes mandatory. Each is applied where the setting is read or sent to the core,
// so neither the settings screens nor imported settings can turn it off.
object VeilPolicy {
  // VeilX shows no SimpleX supporter badges, badge offers or crowdfunding
  const val supporterBadges: Boolean = false

  // messages are deleted after at most 7 days, in every chat
  val maxMessageTTL: ChatItemTTL = ChatItemTTL.Week
  val messageTTLOptions: List<ChatItemTTL> = listOf(ChatItemTTL.Week, ChatItemTTL.Day)

  fun allowedTTL(ttl: ChatItemTTL): Boolean = ttl.seconds in 1..maxMessageTTL.seconds

  fun allowedChatTTL(seconds: Long?): Boolean = seconds == null || seconds in 1..maxMessageTTL.seconds

  // private routing is always used; it may fall back to direct delivery only when the IP address is hidden
  fun smpProxyMode(@Suppress("UNUSED_PARAMETER") mode: SMPProxyMode): SMPProxyMode = SMPProxyMode.Always

  fun smpProxyFallback(fallback: SMPProxyFallback): SMPProxyFallback =
    if (fallback == SMPProxyFallback.Allow) SMPProxyFallback.AllowProtected else fallback

  val smpProxyFallbackOptions: List<SMPProxyFallback> = listOf(SMPProxyFallback.AllowProtected, SMPProxyFallback.Prohibit)

  // messages can always be deleted for everyone
  fun userPrefs(prefs: ChatPreferences?): ChatPreferences =
    (prefs ?: FullChatPreferences.sampleData.toPreferences()).copy(fullDelete = SimpleChatPreference(allow = FeatureAllowed.ALWAYS))

  // contacts use the user's preference, which is always on
  fun contactPrefs(prefs: ChatPreferences): ChatPreferences = prefs.copy(fullDelete = null)

  fun groupProfile(profile: GroupProfile): GroupProfile =
    profile.copy(groupPreferences = (profile.groupPreferences ?: GroupPreferences()).copy(fullDelete = GroupPreference(GroupFeatureEnabled.ON)))

  // Brings the current user's settings in the core in line with the policy: run each time the user's chats load.
  suspend fun enforce(rh: Long?) {
    val ctrl = chatModel.controller
    try {
      if (!allowedTTL(chatModel.chatItemTTL.value)) {
        ctrl.setChatItemTTL(rh, maxMessageTTL)
        chatModel.chatItemTTL.value = maxMessageTTL
      }
      val user = chatModel.currentUser.value ?: return
      if (user.fullPreferences.fullDelete.allow != FeatureAllowed.ALWAYS) {
        val updated = ctrl.apiUpdateProfile(rh, user.profile.toProfile())
        if (updated != null) {
          val (profile, contacts) = updated
          chatModel.updateCurrentUser(rh, profile, user.fullPreferences.copy(fullDelete = SimpleChatPreference(allow = FeatureAllowed.ALWAYS)))
          withContext(Dispatchers.Main) { contacts.forEach { chatModel.chatsContext.updateContact(rh, it) } }
        }
      }
      for (chat in chatModel.chatsContext.chats.value.toList()) {
        when (val info = chat.chatInfo) {
          is ChatInfo.Direct -> {
            val ct = info.contact
            if (!allowedChatTTL(ct.chatItemTTL)) ctrl.setChatTTL(rh, ChatType.Direct, ct.contactId, null)
            if (ct.userPreferences.fullDelete != null) {
              val updated = ctrl.apiSetContactPrefs(rh, ct.contactId, ct.userPreferences)
              if (updated != null) withContext(Dispatchers.Main) { chatModel.chatsContext.updateContact(rh, updated) }
            }
          }
          is ChatInfo.Group ->
            if (!allowedChatTTL(info.groupInfo.chatItemTTL)) ctrl.setChatTTL(rh, ChatType.Group, info.groupInfo.groupId, null)
          else -> {}
        }
      }
    } catch (e: Exception) {
      Log.e(TAG, "VeilPolicy.enforce: ${e.stackTraceToString()}")
    }
  }
}
