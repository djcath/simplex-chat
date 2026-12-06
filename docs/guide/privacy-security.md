---
title: Privacy & security
---
# Privacy and Security

SimpleX Chat default configuration aims to balance privacy, security and convenience. You may want to change the default options.

This page lists the main features and options that affect privacy and security.

## Privacy and Security settings

These settings are available in [Your
privacy](./app-settings.md#privacy-and-security) settings.

## End-to-end encryption

Direct chats and groups are protected by end-to-end encryption. When a
conversation starts, the app shows: "Messages, files and calls are protected by
**end-to-end encryption** with perfect forward secrecy, repudiation and break-in
recovery." In a direct chat with quantum resistant encryption, it shows
**quantum resistant e2e encryption** instead.

Messages in channels are not end-to-end encrypted: "Chat relays can see these
messages." See [How channels work](./channels.md#how-channels-work).

## Security code verification

<img src="./images/privacy-security-verify-code.png" alt="Security code on iOS" width="288">

SimpleX Chat always establishes connection via link passed via an independent
channel, so servers cannot substitute the encryption keys. In some scenarios,
the invitation links can be substituted in transit (MITM attack). To protect
against such attacks, you should verify the security code with your contacts:

- open the conversation with the contact
- tap the contact name in the chat toolbar
- tap "Verify security code"
- ask your contact to do the same
- the connection is secure if you and your contact have the same security code

This can be validated by one of the following:

- one of you can scan the security code from their device (iOS and Android), if
  the codes match the contact will be marked as verified on the device that
  scanned the code.
- simply tap mark verified if you trust the confirmation from your contact that the code is verified.
- you can also read the code over the voice call.

You can verify the security code of a group member in the same way, in the
member's info.

Read more in [this post](../../blog/20230103-simplex-chat-v4.4-disappearing-messages.md#connection-security-verification)

## Duress code words

On iOS, Android and desktop, you can protect a chat with a contact whose security code you verified. Open the contact's info and tap **Code words**, then **Set code words**:

- **Clear phrases**: 1 to 5 short phrases, 2 to 4 words each, agreed in person. Any of them unlocks the chat, as often as you use it.
- **Duress phrase**: the phrase to use if someone forces you to unlock the chat, or asks you for your code word.

Your contact does the same on their device. After that, the chat locks when you leave it or the app: its messages leave the app's database, sealed, and only your contact's device can return the key. A locked chat keeps only its most recent messages (several thousand), and photos and voice messages up to 255 KB are kept with them; larger files are deleted when the chat locks. Nothing of the chat stays on your device outside the sealed history, and the made-up history takes exactly the same space as the real one. Keep **Encrypt local files** on in Privacy settings (the default), so that no unencrypted copy is ever written to your device. To unlock, include a clear phrase in your first message, for example "silver canoe at 6?", and stay in the chat: your real messages come back when your contact's device answers. If you leave the chat before it answers, the chat stays locked, and your next message asks again: include a clear phrase in it. Your contact sees your clear phrase as ••• in their chat, so it isn't kept readable on their phone.

If you use the duress phrase, a wrong phrase or none, the chat shows a made-up conversation instead, and your contact's app quietly warns them: a faint ring appears around your picture in their chat list. Your app behaves the same whichever phrase you used, so someone watching you can't tell.

When your contact is under duress, open their info, tap **Code words**, then **Show what their screen shows** to see the made-up conversation, and talk only about it.

If your contact sets new code words, accept them only after checking with them in person: someone holding their phone could have set them.

Code-word chats also lock after a time without use, 15 minutes by default: change it in **Code words**, **Lock after inactivity**. To lock them all at once, for example before handing your phone over, press and hold **Your chats** at the top of the chat list (**Chats** on iPhone). On desktop you can also right-click it. On desktop, chats lock when you minimize the window, but not when you switch to another window. On iPhone, turn on **Protect app screen** in Privacy settings, so that the app switcher doesn't show an open chat.

## Database passphrase

When installed, the app generates a random passphrase for the chat database and
stores it securely in Keychain (iOS) or using Keystore (Android, secure hardware
is used when available). The desktop app offers to set your own passphrase when
you create your first profile and, if you skip it, stores the random passphrase
in the app settings as plaintext. You can set your own passphrase and also
remove it from the device, in which case you will need to enter it every time
you start the app, and notifications may be limited, in the [Database
passphrase & export](./managing-data.md#database-passphrase) settings.

## Incognito mode

This feature generates a random profile name for a new contact or group, when
you choose it for the connection. Read more in [Incognito
mode](./app-settings.md#incognito).

## Hidden profiles

This feature allows to hide some of your chat profiles with the password. Read more in [Hiding and muting chat profiles](./chat-profiles.md#hiding-and-muting-chat-profiles).

## Network settings

[Transport isolation (BETA)](./app-settings.md#transport-isolation-beta) allows
to isolate the traffic of each chat profile (by default) or your traffic with
each contact in a different TCP connection (and Tor circuit, on Android and
desktop).

[Private message routing](./app-settings.md#advanced-network-settings) is used
by default: "To protect your IP address, private routing uses your SMP servers
to deliver messages."

**Protect IP address**, in **Your privacy** > **More privacy**, makes the app
ask you to confirm downloads of files from unknown file servers, unless you use
a SOCKS proxy or the .onion address of the server. It is on by default.

## Using Tor

To connect to SMP relays (messaging servers) via Tor you need to install Orbot
app or another app that provides a SOCKS proxy to Tor network.

Android: use Orbot app as SOCKS proxy on port 9050 (default) and enable [Use SOCKS proxy](./app-settings.md#use-socks-proxy).

Desktop: use a SOCKS proxy to Tor network in the same way.

iOS: use Orbot app as VPN provider and enable VPN, or set a SOCKS proxy to Tor
in [Advanced network settings](./app-settings.md#advanced-network-settings).

You can also change which server addresses are used with [Use .onion hosts option](./app-settings.md#use-onion-hosts).

Calls connect without the SOCKS proxy.
