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
- Adversary who logged an earlier clear phrase (spyware): clear phrases are
  single-use; the duress phrase is not consumed.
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
  - `sealVaults` / `resealVault` / `openVault`: two vaults of one length, in
    random order. A session re-seals only the vault its key opens, then both are
    extended with random filler to one length, so a duress session never needs
    the real key and sizes never show which vault is in use.
  - `checkPhrase` / `answerUnlock`: the contact's device scans the first 24
    words; the duress phrase wins over a clear phrase; a matched clear phrase is
    consumed; every outcome returns a 32-byte key.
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

- History storage: on lock, in one transaction, the contact's chat items (all but
  the chat banner) are written to the vault the session opened, as their stored
  columns with any file record, and deleted with their message records and
  reactions. On unlock, the opened vault's items are inserted again with their
  original times, so they sort before items received while the chat was locked.
  Edit history is not kept. Where the apps keep files in a files folder, each
  complete file of the chat is sealed before the transaction: a file saved
  without local encryption is encrypted with a new key to a random name, and a
  locally encrypted one is renamed to a random name; its record in the vault
  carries the new name and key. A plain original is deleted only once the lock
  is stored, and a failed lock undoes the sealing. A file still being sent or
  received is not sealed. Deleted originals may remain recoverable from flash
  storage by forensic tools, which local file encryption (on by default) avoids.
- Decoy history (`Simplex.Chat.Duress.Decoy`): when the vaults are made, the only
  time the device holds the decoy key, the decoy vault is filled with small talk
  generated from a random seed that is used once and not kept. Each chat gets its
  own writing style per side; a line is never repeated within a chat; replies
  agree with their opener (time, dish, errand). There are about as many lines as
  the chat's messages so far (12 to 300), in exchanges placed on the days and at
  the times the chat is active, never before the contact was made (a decoy older
  than the contact would give itself away; a new contact gets little or none). Each item is
  stored as a delivered or read text message with a fresh shared message ID.
  Limits: the grammar ships with the app, so someone who knows the app can learn
  to recognise its lines; short replies ("yeah", "ok") are common to many chats,
  as in real ones; and the decoy does not grow after setup, while the real
  history does (vault sizes stay equal, but a long friendship with a short decoy
  can look odd).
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
