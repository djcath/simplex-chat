# Duress code words with peer-held history keys

A direct chat relocks at every session end. To reopen it, the user's first
message carries a phrase. The contact's device, not the user's, decides what it
means: a clear phrase returns the key to the real history; the duress phrase, a
wrong phrase or none returns the key to a randomly generated decoy history and
shows the contact a private alert cue.

## Threat model

- Adversary with the user's phone, unlocked, or coercing the user: must not learn
  which phrase is real, test guesses, or read the real history. The device holds
  no data derived from the user's phrases, and both history keys are wrapped to
  the contact's duress key, so the device alone opens neither vault.
- Adversary who logged an earlier clear phrase (spyware): out of scope since the
  review of 2026-12-06. Clear phrases can be used again, by choice: single-use
  phrases ran out after a few sessions, and every unlock after that alerted the
  contact falsely. The user can set new phrases, accepted in person.
- Adversary with the contact's database: gets salted Argon2id hashes and can
  brute-force weak phrases. Phrases need 2 to 4 words and 8 or more letters.
- Relays: see only ratchet-encrypted messages, as for any other event.
- Out of scope: both parties coerced at once; a contact who is malicious.

## Done in this branch

- `Simplex.Chat.Duress`: pure core, tested in `/Duress code words/`.
  - `newPhraseRecord`: hashes 1 to 5 clear phrases and one duress phrase on the
    owner's device; the record is sent to the contact and not kept.
  - `wrapVaultKeys`: wraps the real and decoy vault keys once, when both setups
    are exchanged, to the contact's X25519 duress key (ephemeral DH,
    HKDF-SHA256, ChaCha20-Poly1305). The device then holds neither key at rest.
  - `sealVaults` / `resealVault` / `openVault`: two vaults in random order, each
    always 4 MiB, padded inside the ciphertext, so a key that opens one vault
    finds the whole blob in use and learns nothing of the other's size. A session
    re-seals only the vault its key opens, so a duress session never needs the
    real key.
  - `checkPhrase` / `answerUnlock`: the contact's device scans the first 24
    words, after NFKC normalisation; the duress phrase wins over a clear phrase;
    every outcome returns a 32-byte key. A setup that does not keep the apps'
    limits (1 to 5 clear phrases of 2 to 4 words, 16-byte salt) is refused, so a
    message costs a bounded number of hashes; a contact key that gives an
    all-zero shared secret is refused.
- Migration `20261205_contact_duress` (SQLite and Postgres, schema dumps updated).
- `Simplex.Chat.Store.Duress` and `Simplex.Chat.Library.Duress`: setup,
  lock, unlock and answer.
- Protocol events and their tests (`/SimpleX chat protocol/`):

| Event | Params | Sent by |
|---|---|---|
| `x.duress.setup` | `setup`: public key, salt, phrase hashes | each party, after verification |
| `x.duress.unlock` | `wrappedKeys` | owner, before the first message of a session |
| `x.duress.key` | `vaultKey` | contact, on the first message after the unlock |
| `x.duress.check` | none | either party, to force a relock |
| `x.duress.decoy` | `decoy`: the decoy sealed under the decoy key | owner, when the vaults are made |

- Commands (undocumented in the bot API):

| Command | Effect |
|---|---|
| `/_duress set @<contactId> {"clearWords":[...],"duressWords":"..."}` | sends this user's phrases; the contact must be verified |
| `/_duress lock @<contactId>` | ends the session: re-seals the open vault, drops its key |
| `/_duress check @<contactId>` | asks the contact's device to relock |
| `/_duress burn @<contactId>` | deletes this user's duress key: the contact's vaults can never open again |
| `/_duress clear @<contactId>` | clears the duress alert for a contact |
| `/_duress accept @<contactId>` | applies the contact's changed phrases, after checking in person |
| `/_duress decoy @<contactId>` | the contact's decoy as this side sees it, while they are under duress |
| `/_duress info @<contactId>` | the duress state of a chat, for the apps |
| `/_duress alerts <userId>` | the contacts under duress, for the apps' alert cue after a restart |
| `/_duress lock all <userId>` | locks every unlocked chat: apps call it on background, screen off or panic |

- History storage: on lock, in one transaction, the newest of the contact's chat
  items (all but the chat banner) that fit a vault are written to the vault the
  session opened, as their stored columns, timers, deletion marks and quotes
  included, and all of them are deleted with their message records and
  reactions: older items are lost. Complete files of up to 255 KiB (images and
  voice messages as the apps send them) go into the vault with their content,
  newest first while they fit; an item that does not fit with its file is kept
  without it. Once the lock is stored, every file of the chat is deleted from the
  files folder, so no file of a locked chat stays on the device. On unlock, the
  opened vault's items are inserted again with their original times, except
  disappearing messages whose time has passed, and kept files are written back
  encrypted with a new key under a random name. Edit history is not kept.
  Deleted files may remain recoverable from flash storage by forensic tools,
  which local file encryption (on by default) avoids.
- Unlock keys: a key that arrives more than an hour after the unlock opens
  nothing, and the next message sends the unlock again; the apps lock at once a
  chat unlocked while it is not open in front, and iOS locks every chat when it
  comes back from the background (the notification extension can apply a key).
  Chats of every profile lock on hiding the app, inactivity and the panic
  gesture, and when the apps set their file paths, before they read any chat, so
  a chat left unlocked by a crash or a forced stop is locked first.
- A clear phrase can be used again, so the contact's device masks the matched
  words in the message it stores (•••). The owner's own sent message keeps
  them, in the real history only.
- Decoy history (`Simplex.Chat.Duress.Decoy`): when the vaults are made, the only
  time the device holds the decoy key, the decoy vault is filled with small talk
  generated from a random seed that is used once and not kept. Each chat gets its
  own writing style per side; a line is never repeated within a chat; replies
  agree with their opener (time, dish, errand). There are about as many lines as
  the chat's messages so far (12 to 300), in exchanges placed on the days and at
  the times the chat is active, never before the contact was made (a decoy older
  than the contact would give itself away; a new contact gets little or none). Each item is
  stored as a delivered or read text message with a fresh shared message ID in
  the form of real ones (base64 of 12 random bytes), marked viewed as real read
  messages are.
  Limits: the grammar ships with the app, so someone who knows the app can learn
  to recognise its lines; short replies ("yeah", "ok") are common to many chats,
  as in real ones; the decoy is English, text-only and does not grow after setup,
  while the real history does (vault sizes stay equal, but a long friendship with
  a short decoy can look odd).
- Contact's side under duress: when the vaults are made, the contact gets the
  decoy (compressed, oldest lines dropped to fit one message) sealed under the
  decoy key, in `x.duress.decoy`. Their device cannot open it until it unwraps
  that key to answer a duress unlock; then it shows its owner the decoy as their
  side of the chat sees it, with the alert, and keeps it until the alert is
  cleared (`/_duress decoy @<contactId>`). The contact's own real history is not
  hidden: their device is not the one under duress.
- Events: `contactDuressSetup`, `contactDuressAlert` (contact's device only),
  `duressChatUnlocked` and `duressChatLocked` (owner's device, the same for every
  outcome). Chat scenario tests: `/SimpleX chat client/duress tests/`.

## Remaining work

1. Decoy from an on-device language model, where the platform has one (lines
   passed by the app at setup), and a decoy that keeps growing after setup, for
   example segments sealed to the contact's key during real sessions.
2. Apps: setup screen (in person, after verification, with local file encryption
   on), session lock on background, screen off, idle timeout and panic gesture,
   covert mode, alert cue.
3. Tamarin model of setup, lock and unlock; external audit before release.

## Security review, 2026-12-06

An independent review found the decoy could be told from the real history and the
real history could stay open unattended. Fixed: fixed-size vaults; decoy shared
message IDs and read flags; files kept in the vault or deleted; late unlock keys;
lock on start and for every profile; the chat console and notifications cleared on
lock; timers, deletions and quotes kept; setups and contact keys checked; NFKC.
Open:
- The decoy is English, text-only, and stops growing after setup.
- A contact who changes their key (only after destroying the previous one) resets
  this user's hidden history to empty.
- A file still being sent or received when the chat locks can be written after the
  lock, outside any vault.
- The contact's device can open the decoy copy at any time: code, not
  cryptography, keeps it closed until a duress unlock.
- Unlock answers are not rate-limited: a malicious contact can make the device
  compute up to about 70 Argon2id hashes per message.
- Messages deleted or edited by the contact while the chat is locked are not
  applied to the vault.
- The contact's device keeps the received message record (msg_body) with the
  clear phrase unmasked until the regular cleanup of message records.
- Restoring a vault uses new row IDs, so gaps in other chats' item IDs show how
  many items a restored history had.
- A contact offline for more than an hour after an unlock makes the next
  message send the unlock again: without a phrase in it, the contact is alerted
  and the decoy opens.
- The contact can force a lock at any time (x.duress.check); each lock drops
  files over 255 KiB and items beyond the vault's size.
