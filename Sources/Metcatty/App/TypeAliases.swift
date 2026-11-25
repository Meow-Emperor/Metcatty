// Metcatty — GPL-3.0-or-later.
import MetcattyCore

/// Foundation also exports a `Host` class (NSHost); module-level aliases
/// take precedence over imported names, so `Host` means the vault model here.
typealias Host = MetcattyCore.Host

import SwiftUI

/// The macOS 27 SDK declares a `@State` *macro* implemented by the
/// SwiftUIMacros compiler plugin, which only ships with full Xcode. Referring
/// to the `SwiftUI.State` property-wrapper struct through an alias keeps the
/// project buildable with Command Line Tools alone.
typealias ViewState = SwiftUI.State
