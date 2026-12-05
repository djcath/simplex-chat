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
  - `lockChat`: wraps fresh real and decoy vault keys to the contact's X25519
    duress key (ephemeral DH, HKDF-SHA256, ChaCha20-Poly1305).
  - `sealVaults` / `openVault`: both vaults padded to one size bucket, stored in
    random order; the owner's device opens whichever vault the returned key fits.
  - `checkPhrase` / `answerUnlock`: the contact's device scans the first 24
    words; the duress phrase wins over a clear phrase; a matched clear phrase is
    consumed; every outcome returns a 32-byte key.
- Protocol events and their tests (`/SimpleX chat protocol/`):

| Event | Params | Sent by |
|---|---|---|
| `x.duress.setup` | `setup`: public key, salt, phrase hashes | each party, once, after verification |
| `x.duress.unlock` | `wrappedKeys` | owner, with the first message of a session |
| `x.duress.key` | `vaultKey` | contact, in reply |
| `x.duress.check` | none | either party, to force a relock |

## Remaining work

1. Migration `M20261205_duress` (SQLite and Postgres, schema dumps regenerated):
   - `duress_own`: per contact, own duress key pair, wrapped vault keys, sealed vaults, locked flag.
   - `duress_peer`: per contact, the contact's phrase record and public key, alert state.
2. Subscriber (`Library/Subscriber.hs`, direct-contact branch beside `XInfoProbeOk`):
   - `XDuressSetup`: store the record; reject unless the contact is verified.
   - `XDuressUnlock`: hold the wrapped keys until the next `XMsgNew` from that
     contact, then run `answerUnlock` on its text, store the consumed record, set
     the alert state, and reply `XDuressKey`. No chat item is created.
   - `XDuressKey`: open the matching vault, restore its items, mark unlocked.
   - `XDuressCheck`: relock now.
3. Commands (`Library/Commands.hs`) and API docs: `APISetDuressPhrases`,
   `APILockChat`, `APIDuressBurnKey`; event `CEvtContactDuressAlert` for the
   contact's app only.
4. History storage: chat items of a locked contact move into the sealed vault
   (serialized, compressed); items received during a duress session go to the
   decoy vault only.
5. Decoy generator: on-device small-talk model, seeded per chat, no shared
   phrase lists, lines checked against earlier lines of that chat.
6. Apps: setup screen (in person, after verification), session lock on
   background, screen off, idle timeout and panic gesture, covert mode, alert cue.
7. Tamarin model of setup, lock and unlock; external audit before release.
