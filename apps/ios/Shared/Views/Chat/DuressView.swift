//
//  DuressView.swift
//  SimpleX (iOS)
//
//  Copyright © 2026 SimpleX Chat. All rights reserved.
//

import SwiftUI
import SimpleXChat

let DEFAULT_DURESS_IDLE_LOCK = "duressIdleLock"
let duressIdleLockOptions = [60, 300, 900, 1800, 0]

// Spec: spec/client/chat-view.md#duress-code-words
struct DuressView: View {
    @EnvironmentObject var theme: AppTheme
    @ObservedObject private var chatModel = ChatModel.shared
    var contact: Contact
    @State private var info: DuressInfo?
    @State private var showAcceptAlert = false
    @State private var showBurnAlert = false

    var body: some View {
        DuressLayout(
            contact: contact,
            info: info,
            alert: chatModel.duressAlertContactIds.contains(contact.contactId),
            reload: reload,
            lockChat: { run { try await apiLockDuressChat(contact.contactId) } },
            acceptPhrases: { showAcceptAlert = true },
            requestCheck: { run { try await apiRequestDuressCheck(contact.contactId) } },
            answerUnlock: { showDuressDecisionAlert(contact, answered: reload) },
            clearAlert: {
                run {
                    try await apiClearDuressAlert(contact.contactId)
                    await MainActor.run { _ = chatModel.duressAlertContactIds.remove(contact.contactId) }
                }
            },
            burnKey: { showBurnAlert = true }
        )
        .task { reload() }
        .alert(isPresented: $showAcceptAlert) {
            Alert(
                title: Text("Accept new code words?"),
                message: Text("\(contact.displayName) set new code words. Accept them only after checking with them in person: whoever holds their phone could have set them. Until then, the new words count as wrong words."),
                primaryButton: .default(Text("Accept")) { run { try await apiAcceptDuressSetup(contact.contactId) } },
                secondaryButton: .cancel()
            )
        }
        .actionSheet(isPresented: $showBurnAlert) {
            ActionSheet(
                title: Text("Destroy their history key?"),
                message: Text("\(contact.displayName) won't be able to open their history of this chat again, the real one or the made-up one. This cannot be undone."),
                buttons: [
                    .destructive(Text("Destroy")) { run { try await apiBurnDuressKey(contact.contactId) } },
                    .cancel()
                ]
            )
        }
    }

    private func reload() {
        Task {
            do {
                let i = try await apiGetDuressInfo(contact.contactId)
                await MainActor.run { info = i }
            } catch let error {
                logger.error("apiGetDuressInfo: \(responseError(error))")
            }
        }
    }

    private func run(_ action: @escaping () async throws -> Void) {
        Task {
            do {
                try await action()
            } catch let error {
                logger.error("duress: \(responseError(error))")
            }
            reload()
        }
    }
}

struct DuressLayout: View {
    @EnvironmentObject var theme: AppTheme
    @AppStorage(DEFAULT_DURESS_IDLE_LOCK) private var idleLock = 900
    var contact: Contact
    var info: DuressInfo?
    var alert: Bool
    var reload: () -> Void
    var lockChat: () -> Void
    var acceptPhrases: () -> Void
    var requestCheck: () -> Void
    var answerUnlock: () -> Void
    var clearAlert: () -> Void
    var burnKey: () -> Void

    var body: some View {
        List {
            Section {
                NavigationLink {
                    DuressPhrasesView(contact: contact, change: info?.ownPhrasesSet == true, done: reload)
                        .modifier(ThemedBackground(grouped: true))
                } label: {
                    Label(info?.ownPhrasesSet == true ? "Change code words" : "Set code words", systemImage: "shield")
                }
                if let info, info.chatProtected {
                    HStack {
                        Text("This chat")
                        Spacer()
                        Text(info.chatLocked ? "Locked" : "Unlocked").foregroundColor(theme.colors.secondary)
                    }
                    if !info.chatLocked {
                        Button(action: lockChat) {
                            Label("Lock chat now", systemImage: "lock")
                        }
                    }
                }
                if info?.ownPhrasesSet == true {
                    Picker("Lock after inactivity", selection: $idleLock) {
                        ForEach(duressIdleLockOptions, id: \.self) { t in
                            Text(duressIdleLockText(t))
                        }
                    }
                    .frame(height: 36)
                }
            } header: {
                Text("Your code words").foregroundColor(theme.colors.secondary)
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("The chat locks when you leave it or the app. Its history stays on this device, sealed, and only \(contact.displayName)'s device can return the key: start your first message with a clear word to get your real history back. The duress word opens a made-up history on both phones and warns them; with no code word they choose which history you get.")
                    if info?.ownPhrasesSet == true {
                        Text("To lock every code-word chat at once, press and hold \"Chats\" at the top of the chat list.")
                    }
                }
                .foregroundColor(theme.colors.secondary)
            }

            Section {
                if info?.contactUnlockPending == true {
                    Button(action: answerUnlock) {
                        Label("Answer their unlock", systemImage: "lock.open").foregroundColor(.orange)
                    }
                }
                if alert {
                    Button(action: clearAlert) {
                        Label("Clear warning", systemImage: "checkmark")
                    }
                }
                if info?.contactPhrasesChanged == true {
                    Button(action: acceptPhrases) {
                        Label("Accept new code words", systemImage: "checkmark.circle").foregroundColor(.orange)
                    }
                }
                if info?.contactPhrasesSet == true {
                    Button(action: requestCheck) {
                        Label("Ask them to unlock again", systemImage: "arrow.clockwise")
                    }
                    Button(role: .destructive, action: burnKey) {
                        Label("Destroy their history key", systemImage: "trash").foregroundColor(.red)
                    }
                } else {
                    Text("\(contact.displayName) hasn't set code words.").foregroundColor(theme.colors.secondary)
                }
            } header: {
                Text("\(contact.displayName)'s code words").foregroundColor(theme.colors.secondary)
            } footer: {
                Text("If they unlock with the duress word, you are warned and this chat shows their made-up history until they next unlock with a clear word. Talk only about what it shows.")
                    .foregroundColor(theme.colors.secondary)
            }
        }
        .navigationTitle("Code words")
        .navigationBarTitleDisplayMode(.large)
    }

    private func duressIdleLockText(_ t: Int) -> LocalizedStringKey {
        t == 0 ? "Never" : "\(t / 60) minutes"
    }
}

// The core enforces the same rules; checking here only keeps Save disabled until they hold.
func duressPhraseWords(_ phrase: String) -> [String] {
    String(phrase.lowercased().map { $0.isLetter || $0.isNumber ? $0 : " " })
        .split(separator: " ")
        .map(String.init)
}

func validDuressPhrase(_ phrase: String) -> Bool {
    let words = duressPhraseWords(phrase)
    return words.count == 1 && words[0].count >= 4
}

func validDuressPhrases(_ clear: [String], _ duress: String) -> Bool {
    let all = (clear + [duress]).map(duressPhraseWords)
    return (1...5).contains(clear.count) && (clear + [duress]).allSatisfy(validDuressPhrase) && Set(all).count == all.count
}

struct DuressPhrasesView: View {
    @Environment(\.dismiss) var dismiss: DismissAction
    @EnvironmentObject var theme: AppTheme
    var contact: Contact
    var change: Bool
    var done: () -> Void
    @State private var clear: [String] = [""]
    @State private var duress = ""
    @State private var saving = false

    var body: some View {
        List {
            Section {
                ForEach(clear.indices, id: \.self) { i in
                    phraseField("Clear word", $clear[i])
                }
                if clear.count < 5 {
                    Button {
                        clear.append("")
                    } label: {
                        Label("Add a clear word", systemImage: "plus")
                    }
                }
            } header: {
                Text("Clear words").foregroundColor(theme.colors.secondary)
            } footer: {
                Text("One word each, 4 letters or more, up to 5, agreed in person. Any of them unlocks the chat each time: start your first message after the chat locks with it, alone or in a sentence.")
                    .foregroundColor(theme.colors.secondary)
            }

            Section {
                phraseField("Duress word", $duress)
            } header: {
                Text("Duress word").foregroundColor(theme.colors.secondary)
            } footer: {
                Text("If you are forced to unlock, start your message with this word: \(contact.displayName) is warned, and both chats show a made-up history. If you are asked for your code word, give this one.")
                    .foregroundColor(theme.colors.secondary)
            }

            Section {
                Button {
                    save()
                } label: {
                    Label("Save code words", systemImage: "checkmark")
                }
                .disabled(saving || !validDuressPhrases(clear, duress))
            } footer: {
                Text("Your words are sent to your contact's device as salted hashes and are not kept on this device.")
                    .foregroundColor(theme.colors.secondary)
            }
        }
        .navigationTitle(change ? "Change code words" : "Set code words")
        .navigationBarTitleDisplayMode(.large)
    }

    private func phraseField(_ placeholder: LocalizedStringKey, _ text: Binding<String>) -> some View {
        SecureField(placeholder, text: text)
            .textInputAutocapitalization(.never)
            .disableAutocorrection(true)
            .foregroundColor(text.wrappedValue.isEmpty || validDuressPhrase(text.wrappedValue) ? theme.colors.onBackground : .red)
    }

    private func save() {
        saving = true
        Task {
            do {
                try await apiSetDuressPhrases(contact.contactId, DuressPhrases(clearWords: clear, duressWords: duress))
                await MainActor.run {
                    done()
                    dismiss()
                }
            } catch let error {
                logger.error("apiSetDuressPhrases: \(responseError(error))")
                await MainActor.run {
                    saving = false
                    showAlert(NSLocalizedString("Error saving code words", comment: "alert title"), message: responseError(error))
                }
            }
        }
    }
}

// The contact used the duress word, or this user chose the made-up history for them: this chat now shows it.
func showDuressAlert(_ contact: Contact) {
    showAlert(
        String.localizedStringWithFormat(NSLocalizedString("%@ used the duress word", comment: "alert title"), contact.displayName),
        message: NSLocalizedString("They may be forced to unlock. Your chat with them now shows their made-up history until they next unlock with a clear word. Talk only about what it shows, and don't mention this warning.", comment: "alert message")
    )
}

// The contact unlocked without a code word: this user chooses which history their chat opens.
// Without an answer the chat stays locked; it can be answered later in the code words screen.
func showDuressDecisionAlert(_ contact: Contact, answered: @escaping () -> Void = {}) {
    func answer(_ real: Bool) {
        Task {
            do {
                try await apiAnswerDuressUnlock(contact.contactId, realHistory: real)
                await MainActor.run { answered() }
            } catch let error {
                logger.error("apiAnswerDuressUnlock: \(responseError(error))")
            }
        }
    }
    showAlert(
        String.localizedStringWithFormat(NSLocalizedString("%@ unlocked without a code word", comment: "alert title"), contact.displayName),
        message: NSLocalizedString("Choose which history their chat opens. If they may not be safe, choose the made-up history: both chats show it, as for the duress word. The chat stays locked until you choose or they send a clear word.", comment: "alert message"),
        actions: {[
            UIAlertAction(title: NSLocalizedString("Unlock real history", comment: "alert action"), style: .default) { _ in answer(true) },
            UIAlertAction(title: NSLocalizedString("Show made-up history", comment: "alert action"), style: .destructive) { _ in answer(false) },
            UIAlertAction(title: NSLocalizedString("Decide later", comment: "alert action"), style: .cancel)
        ]}
    )
}

// Offered when a new contact connects: verify the security code, then set code words.
func offerDuressSetup(_ contact: Contact) {
    showAlert(
        String.localizedStringWithFormat(NSLocalizedString("Set up code words with %@?", comment: "alert title"), contact.displayName),
        message: NSLocalizedString("Code words protect this chat if your phone is taken. Do it together, in person: first verify the security code, then choose your words.", comment: "alert message"),
        actions: {[
            UIAlertAction(title: NSLocalizedString("Set up", comment: "alert action"), style: .default) { _ in
                let sheet = UIHostingController(rootView: NavigationView { DuressSetupView(contact: contact) }.environmentObject(AppTheme.shared))
                getTopViewController()?.present(sheet, animated: true)
            },
            UIAlertAction(title: NSLocalizedString("Later", comment: "alert action"), style: .cancel)
        ]}
    )
}

struct DuressSetupView: View {
    @Environment(\.dismiss) var dismiss: DismissAction
    @EnvironmentObject var theme: AppTheme
    @State var contact: Contact
    @State private var code: String?

    var body: some View {
        Group {
            if contact.verified {
                DuressPhrasesView(contact: contact, change: false, done: {})
            } else if let code {
                VStack {
                    VerifyCodeView(
                        displayName: contact.displayName,
                        connectionCode: code,
                        connectionVerified: false,
                        verify: { newCode in
                            if let r = apiVerifyContact(contact.contactId, connectionCode: newCode) {
                                let (verified, existingCode) = r
                                if verified {
                                    contact.activeConn?.connectionCode = SecurityCode(securityCode: existingCode, verifiedAt: .now)
                                    let ct = contact
                                    DispatchQueue.main.async { ChatModel.shared.updateContact(ct) }
                                }
                                return r
                            }
                            return nil
                        }
                    )
                    Text("Step 1 of 2: compare the security code with \(contact.displayName) in person. Code words can be set only for a verified contact.")
                        .font(.footnote)
                        .foregroundColor(theme.colors.secondary)
                        .padding()
                }
                .navigationTitle("Security code")
            } else {
                ProgressView()
            }
        }
        .modifier(ThemedBackground(grouped: true))
        .task {
            do {
                let (_, c) = try await apiGetContactCode(contact.contactId)
                await MainActor.run { code = c }
            } catch let error {
                logger.error("apiGetContactCode: \(responseError(error))")
            }
        }
    }
}

// Locks a chat when the user leaves it, every chat after a period without touches,
// and every chat on the panic gesture (press and hold "Chats" in the chat list).
final class DuressLock: NSObject, UIGestureRecognizerDelegate {
    static let shared = DuressLock()
    private(set) var lastActivity: TimeInterval = ProcessInfo.processInfo.systemUptime
    private var idleLocked = false
    private var openChatId: String?
    private var timer: Timer?
    private weak var window: UIWindow?

    static func idleExpired(now: TimeInterval, lastActivity: TimeInterval, timeout: Int) -> Bool {
        timeout > 0 && now - lastActivity >= Double(timeout)
    }

    static func contactId(_ chatId: String?) -> Int64? {
        if let chatId, chatId.hasPrefix(ChatType.direct.rawValue) {
            Int64(chatId.dropFirst(ChatType.direct.rawValue.count))
        } else {
            nil
        }
    }

    func unlocked() {
        idleLocked = false
    }

    func touched() {
        lastActivity = ProcessInfo.processInfo.systemUptime
        idleLocked = false
    }

    // Called when the scene becomes active: records touches in the key window and checks for inactivity.
    func start() {
        touched()
        let keyWindow = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
        if let keyWindow, keyWindow !== window {
            let recognizer = ActivityRecognizer(target: nil, action: nil)
            recognizer.cancelsTouchesInView = false
            recognizer.delaysTouchesBegan = false
            recognizer.delaysTouchesEnded = false
            recognizer.delegate = self
            keyWindow.addGestureRecognizer(recognizer)
            window = keyWindow
        }
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.checkIdle() }
        }
    }

    func chatChanged(to chatId: String?) {
        let left = openChatId
        openChatId = chatId
        if left != chatId, let contactId = DuressLock.contactId(left), ChatModel.shared.chatRunning == true {
            Task {
                do {
                    try await apiLockDuressChat(contactId)
                } catch let error {
                    logger.error("apiLockDuressChat: \(responseError(error))")
                }
            }
        }
    }

    func lockAllNow() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        dismissAllSheets(animated: false)
        ChatModel.shared.chatId = nil
        if ChatModel.shared.chatRunning == true {
            Task { await apiLockAllDuressChats() }
        }
    }

    private func checkIdle() {
        let timeout = UserDefaults.standard.integer(forKey: DEFAULT_DURESS_IDLE_LOCK)
        if !idleLocked,
           ChatModel.shared.chatRunning == true,
           DuressLock.idleExpired(now: ProcessInfo.processInfo.systemUptime, lastActivity: lastActivity, timeout: timeout) {
            idleLocked = true
            Task { await apiLockAllDuressChats() }
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }

    private final class ActivityRecognizer: UIGestureRecognizer {
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            DuressLock.shared.touched()
            state = .failed
        }
    }
}

struct DuressLayout_Previews: PreviewProvider {
    static var previews: some View {
        NavigationView {
            DuressLayout(
                contact: Contact.sampleData,
                info: DuressInfo(ownPhrasesSet: true, contactPhrasesSet: true, contactPhrasesChanged: true, contactAlert: true, chatProtected: true, chatLocked: false, contactUnlockPending: true),
                alert: true,
                reload: {}, lockChat: {}, acceptPhrases: {}, requestCheck: {}, answerUnlock: {}, clearAlert: {}, burnKey: {}
            )
        }
        .environmentObject(CurrentColors.toAppTheme())
    }
}
