// Metcatty — GPL-3.0-or-later.
// Client user authentication, following OpenSSH's order: public keys (vault /
// files, certificates first), ssh-agent identities, then password and
// keyboard-interactive (RFC 4256). Keyboard-interactive prompts are answered
// from the host's TOTP secret or saved password when they clearly ask for
// them; everything else is shown to the user.
import Foundation
import MetcattyCore
import NIOCore
import NIOSSH

/// One public key credential to offer.
struct AuthKey: @unchecked Sendable {
    var key: NIOSSHPrivateKey
    var certificate: NIOSSHCertifiedPublicKey?
    var label: String
}

final class MultiAuthDelegate: NIOSSHClientUserAuthenticationDelegate, @unchecked Sendable {
    struct Options {
        var username: String
        var hostname: String
        var keys: [AuthKey]
        var agent: SSHAgentClient?
        var legacyRSA = false
        var password: String?
        var allowPassword = true
        /// Try keyboard-interactive before password (host "requires MFA").
        var preferKeyboardInteractive = false
        var totp: TOTPConfig?
        var totpPattern: String?
        var totpAutoSubmit = true
    }

    struct Callbacks: Sendable {
        var askPassword: @Sendable () async -> String?
        var answerKeyboardInteractive: @Sendable (KeyboardInteractiveChallenge) async -> [String]?
        var log: @Sendable (String) -> Void
    }

    private static let maxKeyboardInteractiveAttempts = 3
    private static let maxPasswordPrompts = 3

    private let lock = NSLock()
    private let options: Options
    private let callbacks: Callbacks
    private var pendingKeys: [AuthKey]
    private var agentLoaded = false
    private var savedPasswordUsed = false
    private var passwordPrompts = 0
    private var keyboardInteractiveAttempts = 0
    private var keyboardInteractiveCancelled = false

    init(options: Options, callbacks: Callbacks) {
        self.options = options
        self.callbacks = callbacks
        self.pendingKeys = options.keys
    }

    // MARK: NIOSSHClientUserAuthenticationDelegate

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        enum Step { case key(AuthKey), loadAgent(SSHAgentClient), keyboardInteractive, password(String), askPassword, done }

        let step: Step = lock.withLock {
            if availableMethods.contains(.publicKey) {
                if !pendingKeys.isEmpty { return .key(pendingKeys.removeFirst()) }
                if let agent = options.agent, !agentLoaded {
                    agentLoaded = true
                    return .loadAgent(agent)
                }
            }
            let passwordOK = options.allowPassword && availableMethods.contains(.password)
            let kiOK = availableMethods.contains(.keyboardInteractive)
                && !keyboardInteractiveCancelled
                && keyboardInteractiveAttempts < Self.maxKeyboardInteractiveAttempts
            if options.preferKeyboardInteractive && kiOK {
                keyboardInteractiveAttempts += 1
                return .keyboardInteractive
            }
            if passwordOK, let pw = options.password, !savedPasswordUsed {
                savedPasswordUsed = true
                return .password(pw)
            }
            if kiOK {
                keyboardInteractiveAttempts += 1
                return .keyboardInteractive
            }
            if passwordOK, passwordPrompts < Self.maxPasswordPrompts {
                passwordPrompts += 1
                return .askPassword
            }
            return .done
        }

        let user = options.username
        switch step {
        case .key(let k):
            callbacks.log(String(localized: "Trying public key \(k.label)…"))
            let offer: NIOSSHUserAuthenticationOffer.Offer.PrivateKey = k.certificate
                .map { .init(privateKey: k.key, certifiedKey: $0) } ?? .init(privateKey: k.key)
            nextChallengePromise.succeed(.init(username: user, serviceName: "", offer: .privateKey(offer)))

        case .loadAgent(let agent):
            let legacy = options.legacyRSA
            DispatchQueue.global(qos: .userInitiated).async {
                var keys: [AuthKey] = []
                do {
                    for identity in try agent.identities() {
                        let label = identity.comment.isEmpty ? identity.type : identity.comment
                        keys += SSHAgentKeys.keys(for: identity, agent: agent, legacyRSA: legacy)
                            .map { AuthKey(key: $0, certificate: nil, label: String(localized: "\(label) (agent)")) }
                    }
                    if keys.isEmpty { self.callbacks.log(String(localized: "The SSH agent has no usable keys.")) }
                } catch {
                    self.callbacks.log(error.localizedDescription)
                }
                self.lock.withLock { self.pendingKeys += keys }
                self.nextAuthenticationType(availableMethods: availableMethods, nextChallengePromise: nextChallengePromise)
            }

        case .keyboardInteractive:
            callbacks.log(String(localized: "Trying keyboard-interactive authentication…"))
            nextChallengePromise.succeed(.init(username: user, serviceName: "", offer: .keyboardInteractive(.init())))

        case .password(let pw):
            callbacks.log(String(localized: "Trying saved password…"))
            nextChallengePromise.succeed(.init(username: user, serviceName: "", offer: .password(.init(password: pw))))

        case .askPassword:
            let ask = callbacks.askPassword
            Task {
                if let pw = await ask() {
                    nextChallengePromise.succeed(.init(username: user, serviceName: "", offer: .password(.init(password: pw))))
                } else {
                    nextChallengePromise.succeed(nil)
                }
            }

        case .done:
            nextChallengePromise.succeed(nil)
        }
    }

    func keyboardInteractiveRequest(_ request: NIOSSHKeyboardInteractiveRequest, responsePromise: EventLoopPromise<[String]?>) {
        // Rounds without prompts (instructions / banners) are acknowledged silently.
        guard !request.prompts.isEmpty else {
            responsePromise.succeed([])
            return
        }

        var totpUsed = false
        var autoAnswers: [String?] = []
        lock.withLock {
            for prompt in request.prompts {
                if let totp = options.totp, TOTP.isTotpPrompt(prompt.prompt, extraPattern: options.totpPattern) {
                    autoAnswers.append(TOTP.code(totp))
                    totpUsed = true
                } else if !prompt.echo, options.allowPassword, let pw = options.password, !savedPasswordUsed,
                          prompt.prompt.range(of: "password|passphrase|密码", options: [.regularExpression, .caseInsensitive]) != nil {
                    // The same password must not be submitted twice (once here, once as "password").
                    savedPasswordUsed = true
                    autoAnswers.append(pw)
                } else {
                    autoAnswers.append(nil)
                }
            }
        }

        if autoAnswers.allSatisfy({ $0 != nil }) && (!totpUsed || options.totpAutoSubmit) {
            callbacks.log(totpUsed ? String(localized: "Answered the one-time code prompt automatically.") : String(localized: "Answered the password prompt automatically."))
            responsePromise.succeed(autoAnswers.map { $0! })
            return
        }

        let challenge = KeyboardInteractiveChallenge(
            hostname: options.hostname,
            username: options.username,
            name: request.name,
            instruction: request.instruction,
            prompts: zip(request.prompts, autoAnswers).map { prompt, suggested in
                .init(text: prompt.prompt, echo: prompt.echo, suggested: suggested)
            }
        )
        let answer = callbacks.answerKeyboardInteractive
        Task {
            let answers = await answer(challenge)
            if answers == nil { self.lock.withLock { self.keyboardInteractiveCancelled = true } }
            responsePromise.succeed(answers)
        }
    }
}
