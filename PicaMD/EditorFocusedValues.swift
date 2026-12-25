import SwiftUI

/// `FocusedBinding` keys that let the App's `Commands` block reach
/// into the active document window's per-scene state (outline,
/// inspector, Focus / Typewriter / Reflow Mode, Command Palette).
///
/// This is the SwiftUI-blessed way to drive per-window menu items
/// from a global `Commands` definition: each `ContentView` publishes
/// its bindings via `.focusedSceneValue(\.…, $flag)`, and the menu
/// reads them via `@FocusedBinding(\.…)`. The shortcut becomes a
/// no-op (and the menu item disabled) when there's no active window.
/// The menus themselves are in `ViewCommands` and `FormatCommands`.

/// What the File menu's export actions need from the active window,
/// surfaced via `@FocusedValue`. A stable reference whose accessors read
/// the live values at export time: publishing a struct with the whole
/// document text changed the focused value on every keystroke (menu
/// updates each time), and the filename captured once at window-open
/// stayed "Untitled" after the first save.
@MainActor
final class ActiveDocumentContext {
    var source: () -> String = { "" }
    var palette: () -> Palette? = { nil }
    weak var window: NSWindow?

    /// The document's current file URL (nil while untitled).
    var fileURL: URL? { window?.representedURL }
}

extension FocusedValues {
    @Entry var focusModeBinding: Binding<Bool>?
    @Entry var typewriterModeBinding: Binding<Bool>?
    @Entry var reflowModeBinding: Binding<Bool>?
    /// Outline sidebar shown in the active window (`@SceneStorage`).
    @Entry var outlineVisibleBinding: Binding<Bool>?
    /// Inspector column shown in the active window.
    @Entry var inspectorVisibleBinding: Binding<Bool>?
    @Entry var commandPaletteBinding: Binding<Bool>?
    @Entry var activeDocumentContext: ActiveDocumentContext?
    /// The active editor window's find/replace model, so the Find menu
    /// can drive ⌘F / ⌘G / Replace on whichever window is frontmost.
    @Entry var searchModel: SearchModel?
}
