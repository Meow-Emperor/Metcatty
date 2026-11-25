//===----------------------------------------------------------------------===//
//
// This source file is part of the SwiftNIO open source project
//
// Copyright (c) 2020 Apple Inc. and the SwiftNIO project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of SwiftNIO project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//
//
// Modified for Metcatty: keyboard-interactive (RFC 4256) callback.

import NIOCore

/// A ``NIOSSHClientUserAuthenticationDelegate`` is an object that can provide a sequence of
/// SSH user authentication methods based on the the acceptable list from the server.
///
/// This protocol defines the interface that will be used by the user authentication state
/// machine to move forward with challenges. Implementers of this protocol are free to take
/// time to actually get responses: for example, for password authentication it is possible
/// that the application would like to provide a user-interactive password prompt. This is
/// enabled by allowing implementers to satisfy a promise, rather than requiring that they
/// synchronously provide a response.
public protocol NIOSSHClientUserAuthenticationDelegate {
    /// Called when ``NIOSSH`` would like to attempt to offer a new authentication method.
    ///
    /// The callback is provided the authentictation methods that the server is willing to accept in
    /// `availableMethods`. The delegate needs to provide an authentication offer by completing
    /// `nextChallengePromise`. If no further authentication offers are available (perhaps because the server
    /// has rejected them all) then this promise should be failed, which will terminate connection establishment.
    ///
    /// - parameters:
    ///     - availableMethods: The authentication methods the server is willing to accept.
    ///     - nextChallengePromise: An `EventLoopPromise` to be fulfilled with the next authentication offer.
    func nextAuthenticationType(availableMethods: NIOSSHAvailableUserAuthenticationMethods, nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>)

    /// Metcatty: called for every SSH_MSG_USERAUTH_INFO_REQUEST received while a
    /// `.keyboardInteractive` offer is in flight (there may be several rounds,
    /// including rounds with zero prompts).
    ///
    /// Complete `responsePromise` exactly once with one answer per prompt. Completing
    /// it with `nil` abandons the round: NIOSSH then answers every prompt with an
    /// empty string so the server fails this attempt and
    /// `nextAuthenticationType` is asked again.
    func keyboardInteractiveRequest(_ request: NIOSSHKeyboardInteractiveRequest, responsePromise: EventLoopPromise<[String]?>)
}

extension NIOSSHClientUserAuthenticationDelegate {
    /// Metcatty: default for delegates that never offer keyboard-interactive.
    public func keyboardInteractiveRequest(_ request: NIOSSHKeyboardInteractiveRequest, responsePromise: EventLoopPromise<[String]?>) {
        responsePromise.succeed(request.prompts.isEmpty ? [] : nil)
    }
}
