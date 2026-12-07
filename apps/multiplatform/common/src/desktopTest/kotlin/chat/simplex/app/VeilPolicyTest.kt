package chat.simplex.app

import chat.simplex.common.model.*
import chat.simplex.common.model.ChatController.appPrefs
import kotlinx.datetime.Instant
import kotlinx.serialization.Serializable
import kotlin.test.*

@Serializable
private data class BadgeHolder(@Serializable(with = VeilBadgeSerializer::class) val localBadge: LocalBadge? = null)

class VeilPolicyTest {
  @Test
  fun mandatoryPrivacySettingsCantBeTurnedOff() {
    appPrefs.privacySanitizeLinks.set(false)
    assertTrue(appPrefs.privacySanitizeLinks.get())
    appPrefs.webrtcPolicyRelay.set(false)
    assertTrue(appPrefs.webrtcPolicyRelay.get())
  }

  @Test
  fun privateRoutingIsAlwaysUsedAndFallsBackOnlyWithHiddenIP() {
    val mode = appPrefs.networkSMPProxyMode.get()
    val fallback = appPrefs.networkSMPProxyFallback.get()
    try {
      appPrefs.networkSMPProxyMode.set(SMPProxyMode.Never)
      assertEquals(SMPProxyMode.Always, appPrefs.networkSMPProxyMode.get())
      appPrefs.networkSMPProxyFallback.set(SMPProxyFallback.Allow)
      assertEquals(SMPProxyFallback.AllowProtected, appPrefs.networkSMPProxyFallback.get())
      appPrefs.networkSMPProxyFallback.set(SMPProxyFallback.Prohibit)
      assertEquals(SMPProxyFallback.Prohibit, appPrefs.networkSMPProxyFallback.get())
      val cfg = ChatController.getNetCfg()
      assertEquals(SMPProxyMode.Always, cfg.smpProxyMode)
    } finally {
      appPrefs.networkSMPProxyMode.set(mode)
      appPrefs.networkSMPProxyFallback.set(fallback)
    }
  }

  @Test
  fun defaultsUseChatProfileIsolationAndContactNameInNotifications() {
    assertEquals(TransportSessionMode.User, TransportSessionMode.default)
    assertEquals(NotificationPreviewMode.CONTACT, NotificationPreviewMode.default)
  }

  @Test
  fun messagesAreDeletedWithinSevenDays() {
    assertEquals(listOf(ChatItemTTL.Week, ChatItemTTL.Day), VeilPolicy.messageTTLOptions)
    assertTrue(VeilPolicy.allowedTTL(ChatItemTTL.Day))
    assertTrue(VeilPolicy.allowedTTL(ChatItemTTL.Seconds(3600)))
    assertFalse(VeilPolicy.allowedTTL(ChatItemTTL.Month))
    assertFalse(VeilPolicy.allowedTTL(ChatItemTTL.None))
    assertTrue(VeilPolicy.allowedChatTTL(null))
    assertFalse(VeilPolicy.allowedChatTTL(0))
    assertFalse(VeilPolicy.allowedChatTTL(30 * 86400L))
  }

  @Test
  fun deleteForEveryoneIsAlwaysOn() {
    assertEquals(FeatureAllowed.ALWAYS, VeilPolicy.userPrefs(ChatPreferences.sampleData).fullDelete?.allow)
    assertEquals(FeatureAllowed.ALWAYS, VeilPolicy.userPrefs(null).fullDelete?.allow)
    assertNull(VeilPolicy.contactPrefs(ChatPreferences.sampleData).fullDelete)
    val group = VeilPolicy.groupProfile(GroupProfile(displayName = "team", fullName = "", shortDescr = null, groupPreferences = GroupPreferences(fullDelete = GroupPreference(GroupFeatureEnabled.OFF))))
    assertEquals(GroupFeatureEnabled.ON, group.groupPreferences?.fullDelete?.enable)
    assertEquals(GroupFeatureEnabled.ON, VeilPolicy.groupProfile(GroupProfile(displayName = "team", fullName = "", shortDescr = null)).groupPreferences?.fullDelete?.enable)
  }

  @Test
  fun supporterBadgesFromTheCoreAreNotShown() {
    assertFalse(VeilPolicy.supporterBadges)
    val badge = LocalBadge(BadgeInfo(badgeType = BadgeType.Supporter, badgeExpiry = Instant.DISTANT_FUTURE), BadgeStatus.Active)
    val text = json.encodeToString(BadgeHolder.serializer(), BadgeHolder(badge))
    assertTrue(text.contains("localBadge"))
    assertNull(json.decodeFromString(BadgeHolder.serializer(), text).localBadge)
  }
}
