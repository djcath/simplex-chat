# Contact Info

> **Related spec:** [spec/client/chat-view.md](../../spec/client/chat-view.md)

## Purpose

View contact details, manage per-contact preferences, verify security codes for E2E encryption, manage connection settings (switch address, sync ratchet), and perform destructive actions like clearing or deleting a contact.

## Route / Navigation

- **Entry point**: Tap the info button in `ChatView` navigation bar (when viewing a direct contact chat)
- **Presented by**: `ChatInfoView` composable shown via `ModalManager.end` from `ChatView`
- **Sub-navigation**:
  - Contact preferences -> `ContactPreferencesView` (via `ModalManager.end`)
  - Security code verification -> `VerifyCodeView` (via `ModalManager.end`)
  - Code words -> `DuressView` (via `ModalManager.end`), for a verified contact
  - Chat wallpaper -> wallpaper editor
  - Group profile view (for group-direct contacts)

## Page Sections

### Contact Info Header

| Element | Description |
|---|---|
| Profile image | Large circular avatar (tappable) |
| Display name | Contact's display name |
| Full name | Optional full name below display name |
| Connection status | Shows if contact is ready, connecting, or has issues |

### Local Alias

Editable text field for setting a local-only name visible only on this device. Not shared with the contact. Changes saved via `setContactAlias()`.

### Action Buttons

Horizontal row of quick-action buttons:

| Button | Description |
|---|---|
| Search | Triggers `onSearchClicked` to search messages in chat |
| Audio call | Initiate audio call |
| Video call | Initiate video call |
| Mute/Unmute | Toggle notification mode |

### Incognito Section

Shown only when `customUserProfile` is set (connected via incognito profile):

| Element | Description |
|---|---|
| Incognito icon | Indicates incognito connection |
| Profile name | The random profile name used for this connection |

### Chat Preferences

| Setting | Description |
|---|---|
| Send receipts | Per-contact delivery receipt setting (`SendReceipts` tristate: default/on/off) |
| Chat item TTL | Per-contact message retention setting (`ChatItemTTL` with alert confirmation) |
| Contact preferences | Opens `ContactPreferencesView` for feature toggles (timed messages, full delete, reactions, voice, calls) |

### Connection Details

Shown when `connectionStats` is available:

| Element | Description |
|---|---|
| Connection stats | Server information, agent connection ID |
| Switch address | Initiates SMP server address switch (`apiSwitchContact`) with confirmation alert |
| Abort switch | Cancels an in-progress address switch (`apiAbortSwitchContact`) |
| Sync connection | Fixes encryption ratchet synchronization (`apiSyncContactRatchet`) |
| Force sync | Force ratchet re-synchronization with confirmation alert |

### Security Code Verification

| Element | Description |
|---|---|
| Verify button | Opens `VerifyCodeView` showing the connection security code |
| Verified badge | Shows checkmark when contact is verified |
| Code comparison | Side-by-side code display for out-of-band verification via `apiVerifyContact` |

### Code Words

Shown as a "Code words" row under the security code when the contact is verified. It opens `DuressView`:

| Element | Description |
|---|---|
| Set / Change code words | Opens `DuressPhrasesView`: 1 to 5 clear phrases and one duress phrase, 2 to 4 words each, masked; Save is enabled when they follow the core's rules |
| This chat | Locked or Unlocked, once both sides have set code words |
| Lock chat now | Locks the chat: its history leaves the database until the contact's device returns a key |
| Lock after inactivity | 1, 5, 15 (default) or 30 minutes, or Never; one setting for the app |
| Show what their screen shows | While the contact is under duress: their made-up history, as the user's side sees it (`DuressDecoyView`) |
| Clear warning | Ends the alert and removes the ring from the contact's picture |
| Accept new code words | When the contact set new phrases; confirmation asks to check in person first |
| Ask them to unlock again | Locks the contact's chat on their device |
| Destroy their history key | Confirmation, then the contact's vaults can never open again |

A chat locks when the user leaves it, after the chosen time without a touch, click or key, when the Android app is hidden and when the desktop window is minimized. Pressing and holding "Your chats" in the chat list (or right-clicking it on desktop) closes the open chat and locks every code-word chat. In the chat list, a contact under duress has a faint ring around their picture.

### Developer Tools Section

Shown when `developerTools` preference is enabled:

| Element | Description |
|---|---|
| Database ID | Contact's internal database identifier |
| Agent connection ID | Underlying SMP agent connection ID |

### Destructive Actions

| Action | Description |
|---|---|
| Clear chat | Deletes all messages in chat (with confirmation via `clearChatDialog`) |
| Delete contact | Removes the contact (with confirmation via `deleteContactDialog`); see Contact Deletion below |
| Delete and block | Shown when `Contact.canDeleteAndBan`; see Delete and Block below |

### Contact Deletion

A contact that is ready and active, archived or not, is deleted in two dialogs:
1. "Delete contact?" (`confirmActiveContactDeletion`): "Contact with **<name>** will be deleted - this cannot be undone!" With the privacy setting "Contact deletion" Notify it has "Delete"; with Ask it has "Delete and notify" and "Delete silently".
2. "Delete contact?" (`deleteActiveContactDialog`): "**<name>** will be notified." or "**<name>** won't be notified.", with ", and can reconnect via your address." when the user has an address; "Keep conversation" and "Delete" (`showKeepConversationDialog`). Keep conversation on deletes the contact and keeps the conversation (`ChatDeleteMode.Entity`); an archived contact then stays in Archived contacts. After the core confirms the deletion, "Contact deleted!" follows with "You can still view conversation with <name> in the list of chats.", or "...in Archived contacts." for an archived contact (`showDeleteContactNotice`); "Delete and block" with Keep conversation shows the same notice. Off deletes the contact with the conversation (`ChatDeleteMode.Full`).

Any other contact gets "Confirm contact deletion?" with Confirm (`deleteNotReadyContact`).

"Archive" in the chat list menu (`archiveContact`) moves the contact to Archived contacts without clearing the conversation (`ChatDeleteMode.Archive`), with no confirmation; after the core confirms it, "Contact archived!" is shown with "You can send messages to <name> from Archived contacts.", or "You can view the conversation with <name> in Archived contacts." for a deleted contact; "Don't show again" sets `showDeleteConversationNotice`.

### Delete and Block

Offered in contact info, in the chat list menu and in the Archived contacts menu when `Contact.canDeleteAndBan`: the contact is ready and active, connected via the user's address (`Connection.viaUserContactLink`), and supports `LINK_NOTICE_VERSION`. The contact is deleted without notification, and the contact's app does not connect via the user's address for the chosen duration (`deleteAndBanContactDialog`):
1. "Delete and block?" (`deleteAndBanDialog`): "Contact with **<name>** will be deleted - this cannot be undone!"; "Block for" 1 day (default), 1 week or Forever; "Delete and block".
2. For 1 day or 1 week, "Delete and block?": "**<name>** won't be notified, and can't connect to you for <duration>."; "Keep conversation" and "Delete and block".
3. For Forever, "Delete and block forever?": "**<name>** won't be notified, and can't connect via your address again, except from another app."; "Keep conversation", the field with the placeholder "Type yes" and "Delete and block", enabled when the field is "yes".

The deletion is `apiDeleteContact` with `ChatDeleteMode.Entity` (Keep conversation) or `ChatDeleteMode.Full`, `notify` off, and the `LinkNotice` of the duration. A one-time link is not affected by the block.

## Source Files

| File | Path |
|---|---|
| `ChatInfoView.kt` | `views/chat/ChatInfoView.kt` |
| `ContactPreferences.kt` | `views/chat/ContactPreferences.kt` |
| `VerifyCodeView.kt` | `views/chat/VerifyCodeView.kt` |
| `DuressView.kt` | `views/chat/DuressView.kt` |
