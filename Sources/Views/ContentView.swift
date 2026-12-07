import SwiftUI
import AppKit

/// Root 3-pane layout: Sidebar | Message list | Preview, with the toolbar,
/// search field, and error alert. (Compose opens in its own window.)
struct ContentView: View {
    @Environment(MailboxViewModel.self) private var vm
    @State private var customSnoozeDate = Date().addingTimeInterval(3600)

    var body: some View {
        @Bindable var vm = vm
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 220, ideal: 220)
        } content: {
            VStack(spacing: 0) {
                // Always visible so it's ready the instant you switch folders —
                // tap a chip to move the selection, or drag messages onto one.
                MoveBarView()
                Divider()
                MessageListView()
                Divider()
                StatusBar()
            }
            // navigationSplitViewColumnWidth (not .frame) is what actually
            // constrains the split-view divider drag on macOS; with only a
            // .frame minWidth the divider can be dragged past the limit and
            // the fixed-width pane overflows under its neighbor.
            .navigationSplitViewColumnWidth(min: 440, ideal: 540)
        } detail: {
            MessagePreviewView()
                // 440 keeps the header's fixed controls (zoom, reply, forward,
                // delete, translate) on screen even with the sender name fully
                // truncated.
                .navigationSplitViewColumnWidth(min: 440, ideal: 600)
        }
        .toolbar {
            MailToolbar(vm: vm)
            // Wide search field on the leading side, right after the compose button.
            ToolbarItem(placement: .navigation) {
                ToolbarSearchField(vm: vm)
            }
        }
        // Drop the window title so the search field and action buttons reclaim that
        // space and the whole toolbar fits without an overflow (») menu.
        .toolbar(removing: .title)
        // Escape clears the search field and reloads the folder's full list.
        .onKeyPress(.escape) {
            guard !vm.searchText.isEmpty else { return .ignored }
            Task { await vm.clearSearch() }
            return .handled
        }
        // ⌘F focuses the search field (ToolbarSearchField observes this toggle).
        .onKeyPress(keys: ["f"]) { press in
            guard press.modifiers.contains(.command) else { return .ignored }
            vm.focusSearchRequested.toggle()
            return .handled
        }
        // ⌥1–⌥4 quick actions when focus is outside the message list (e.g. the
        // sidebar — whose own built-in key handling must not see the chord either).
        .onKeyPress(phases: .down) { press in
            QuickActions.keyPress(press, vm: vm)
        }
        // ⌘T (search) and ⌘K (palette) ride hidden buttons: a window-level key
        // equivalent fires even when nothing has keyboard focus, which onKeyPress
        // (used for ⌘F above) doesn't — e.g. right after launch.
        .background {
            Button("") { vm.focusSearchRequested.toggle() }
                .keyboardShortcut("t", modifiers: .command)
                .hidden()
            Button("") { vm.showMessagePalette = true }
                .keyboardShortcut("k", modifiers: .command)
                .hidden()
            Button("") { vm.startNewMail() }
                .keyboardShortcut("n", modifiers: .command)
                .hidden()
            Button("") { vm.startMailMe() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .hidden()
            Button("") { vm.startMailMe(flagged: true) }
                .keyboardShortcut("w", modifiers: [.command, .shift])
                .hidden()
            // ⌥1–⌥4 quick actions (flag / quick move / snooze / delete). An event
            // monitor, not key equivalents: the focused message table eats
            // Option-digit as typed text before equivalents can match.
            QuickActionKeyHandler(vm: vm)
        }
        .sheet(isPresented: $vm.showMessagePalette) {
            MessagePaletteView()
        }
        // First launch on this Mac: import the Google OAuth credentials JSON
        // (kept in the Keychain; the bundle no longer ships credentials).
        .sheet(isPresented: $vm.needsGoogleSetup) {
            GoogleSetupView()
        }
        // The custom-snooze picker is the only remaining sheet (the message
        // detail view now opens in its own resizable window).
        .sheet(item: $vm.activeSheet) { sheet in
            switch sheet {
            case .customSnooze(let ids):
                CustomSnoozeSheet(date: $customSnoozeDate) {
                    Task { await vm.snoozeMessages(ids, until: customSnoozeDate) }
                }
            }
        }
        .alert(
            "Something went wrong",
            isPresented: Binding(
                get: { vm.errorMessage != nil },
                set: { if !$0 { vm.errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) { vm.errorMessage = nil }
        } message: {
            Text(vm.errorMessage ?? "")
        }
        .alert(
            "Accounts",
            isPresented: Binding(
                get: { vm.authMessage != nil },
                set: { if !$0 { vm.authMessage = nil } }
            )
        ) {
            Button("OK") { vm.authMessage = nil }
        } message: {
            Text(vm.authMessage ?? "")
        }
    }
}

/// Centered toolbar search field (replaces the system `.searchable`) with a
/// scope menu (current folder / all folders) and an inline clear button.
private struct ToolbarSearchField: View {
    @Bindable var vm: MailboxViewModel
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            if vm.isSearchInProgress {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
            }
            TextField("Search mail — try from:, to:, subject:", text: $vm.searchText)
                .textFieldStyle(.plain)
                .focused($focused)
                .onSubmit { Task { await vm.runSearch() } }
                .onKeyPress(.escape) {
                    guard !vm.searchText.isEmpty else { return .ignored }
                    Task { await vm.clearSearch() }
                    return .handled
                }
                // Emptying the field leaves search mode. Without this, deleting the
                // query character by character left `isSearching` true with no way
                // out (both Escape above and the X below are gated on non-empty
                // text) — and the periodic refresh skips the message list while
                // searching, so the inbox went stale until the app was relaunched.
                .onChange(of: vm.searchText) { _, text in
                    if text.isEmpty, vm.isSearching { Task { await vm.clearSearch() } }
                }
                // NSToolbar sizes the item at its ideal width and moves it to the
                // » overflow menu when that doesn't fit — it never compresses. A
                // small ideal keeps the field visible on a 13"/14" MacBook Pro
                // display; maxWidth lets it stretch when the window is wider.
                .frame(minWidth: 160, idealWidth: 300, maxWidth: 640)
            // Always laid out (just invisible while empty) so the toolbar item's
            // measured width includes it — on a narrow display NSToolbar won't
            // grant the extra width when it appears later, clipping it entirely.
            Button { Task { await vm.clearSearch() } } label: {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .opacity(vm.searchText.isEmpty ? 0 : 1)
            .disabled(vm.searchText.isEmpty)
            .help("Clear search (Esc)")
            // Natural-language search: sparkles asks Gemini to rewrite the typed
            // text into search operators; the proposal opens in the popover below.
            if vm.isRewritingSearch {
                ProgressView().controlSize(.small)
            } else {
                Button { Task { await vm.rewriteSearchQuery() } } label: {
                    Image(systemName: "sparkles")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(vm.searchText.isEmpty)
                .help("Rewrite as search operators with AI (⌘↩)")
            }
            Menu {
                Picker("Scope", selection: $vm.searchScope) {
                    ForEach(SearchScope.allCases) { scope in
                        Text(scope.rawValue).tag(scope)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                // Combobox-style label that shows the active scope's text, so the
                // current search reach is visible without opening the menu.
                HStack(spacing: 4) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                    Text(vm.searchScope.rawValue)
                    Image(systemName: "chevron.up.chevron.down")
                        .imageScale(.small)
                        .foregroundStyle(.secondary)
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Search scope")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(maxWidth: 900)
        // The editable AI-rewrite proposal, anchored under the search field.
        .popover(isPresented: Binding(
            get: { vm.nlProposedQuery != nil },
            set: { if !$0 { vm.nlProposedQuery = nil } }
        ), arrowEdge: .bottom) {
            NaturalSearchProposal(vm: vm)
        }
        // Re-run the search when the scope changes while a query is active.
        .onChange(of: vm.searchScope) { _, _ in
            if !vm.searchText.isEmpty { Task { await vm.runSearch() } }
        }
        // ⌘F / ⌘T (handled in ContentView) toggle this to pull focus here.
        .onChange(of: vm.focusSearchRequested) { _, _ in
            focused = true
            // FocusState alone can't pull keyboard focus into a toolbar-hosted
            // TextField when nothing in the window has focus yet (e.g. right
            // after launch) — walk to the backing NSTextField and make it the
            // first responder directly.
            DispatchQueue.main.async { Self.focusToolbarSearchField() }
        }
    }

    /// Finds the toolbar search field's backing NSTextField (the toolbar lives in
    /// the titlebar, outside `contentView`, so the walk starts at the window's
    /// root frame view) and gives it keyboard focus.
    private static func focusToolbarSearchField() {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow,
              let root = window.contentView?.superview else { return }
        if let field = searchField(in: root) {
            window.makeFirstResponder(field)
        }
    }

    private static func searchField(in view: NSView) -> NSTextField? {
        if let tf = view as? NSTextField, tf.isEditable,
           tf.placeholderString?.hasPrefix("Search mail") == true { return tf }
        for sub in view.subviews {
            if let found = searchField(in: sub) { return found }
        }
        return nil
    }
}

/// The editable "chip" showing Gemini's operator rewrite of the natural-language
/// search text. Return (or Search) runs it through the normal search path;
/// Escape or Cancel dismisses without searching.
private struct NaturalSearchProposal: View {
    @Bindable var vm: MailboxViewModel
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("AI search query", systemImage: "sparkles")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("Search query", text: proposedQuery)
                .textFieldStyle(.roundedBorder)
                .font(.body.monospaced())
                .focused($focused)
                .onSubmit { run() }
                .frame(width: 440)
            HStack {
                Text("Edit if needed, then press Return to search.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer()
                Button("Cancel") { vm.nlProposedQuery = nil }
                Button("Search") { run() }
                    .buttonStyle(.borderedProminent)
                    .disabled(trimmedQuery.isEmpty)
            }
        }
        .padding(14)
        .onAppear { focused = true }
    }

    private var proposedQuery: Binding<String> {
        // Ignore write-backs once dismissed (nil): the TextField pushes its last
        // value while the popover tears down, which would re-open it empty.
        Binding(get: { vm.nlProposedQuery ?? "" },
                set: { if vm.nlProposedQuery != nil { vm.nlProposedQuery = $0 } })
    }

    private var trimmedQuery: String {
        (vm.nlProposedQuery ?? "").trimmingCharacters(in: .whitespaces)
    }

    private func run() {
        guard !trimmedQuery.isEmpty else { return }
        Task { await vm.runProposedSearch() }
    }
}

/// Thin bottom bar showing non-modal connection / sync status. Connection and
/// load errors land here (orange) instead of interrupting with an alert.
struct StatusBar: View {
    @Environment(MailboxViewModel.self) private var vm
    /// Shows the full (untruncated) status message in a popover on click.
    @State private var showStatusDetail = false

    var body: some View {
        HStack(spacing: 6) {
            statusContent
            Spacer()
            if !vm.isOnline || vm.pendingActionCount > 0 {
                connectionStatus
                Text("·").foregroundStyle(.tertiary)
            }
            if vm.selection.count > 1 {
                Text("\(vm.selection.count) selected")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Text("·").foregroundStyle(.tertiary)
            }
            if let listed = vm.listedCount {
                Text("\(listed) messages")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            if vm.statusMessage != nil {
                Button {
                    Task { await vm.sync() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Retry")
            }
        }
        .font(.caption)
        .padding(.horizontal, 12)
        .frame(height: 24)
        .background(.bar)
    }

    /// "Offline" and the number of changes waiting to reach the server.
    private var connectionStatus: some View {
        HStack(spacing: 4) {
            if !vm.isOnline {
                Image(systemName: "wifi.slash")
                Text("Offline")
            }
            if vm.pendingActionCount > 0 {
                if !vm.isOnline { Text("·").foregroundStyle(.tertiary) }
                Text("\(vm.pendingActionCount) change\(vm.pendingActionCount == 1 ? "" : "s") waiting to sync")
                    .monospacedDigit()
            }
        }
        .foregroundStyle(.secondary)
        .help(vm.isOnline
              ? "Sending changes made while offline."
              : "No connection. Mail saved on this Mac stays readable; your changes are sent when you’re back online.")
    }

    @ViewBuilder
    private var statusContent: some View {
        if let status = vm.statusMessage {
            // The bar truncates long errors to one line; clicking opens the
            // full, selectable message in a popover.
            Button {
                showStatusDetail = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(status)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .buttonStyle(.plain)
            .help("Click to see the full message")
            .popover(isPresented: $showStatusDetail, arrowEdge: .top) {
                ScrollView {
                    Text(status)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                .frame(width: 440)
                .frame(maxHeight: 300)
            }
        } else if let notice = vm.noticeMessage {
            Image(systemName: "checkmark.circle")
                .foregroundStyle(.secondary)
            Text(notice).foregroundStyle(.secondary).lineLimit(1).help(notice)
        } else if vm.isCleaningUp {
            ProgressView().controlSize(.small)
            Text(vm.cleanupProgress ?? "Cleaning up conversation…").foregroundStyle(.secondary)
        } else if let result = vm.cleanupResult {
            Image(systemName: "checkmark.circle")
                .foregroundStyle(.secondary)
            Text(result).foregroundStyle(.secondary).lineLimit(1)
        } else if vm.isGeneratingDigest {
            ProgressView().controlSize(.small)
            Text(vm.digestProgress ?? "Generating digest…").foregroundStyle(.secondary)
        } else if let result = vm.digestResult {
            Image(systemName: "checkmark.circle")
                .foregroundStyle(.secondary)
            Text(result).foregroundStyle(.secondary).lineLimit(1)
        } else if vm.isSearchInProgress {
            ProgressView().controlSize(.small)
            Text("Searching…").foregroundStyle(.secondary)
        } else if vm.isSearching, let summary = vm.searchResultSummary {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            Text(summary).foregroundStyle(.secondary).lineLimit(1)
        } else if let progress = vm.syncProgress {
            ProgressView().controlSize(.small)
            Text(progress).foregroundStyle(.secondary).lineLimit(1)
        } else if vm.isLoading {
            ProgressView().controlSize(.small)
            Text("Updating…").foregroundStyle(.secondary)
        } else {
            Image(systemName: "checkmark.circle")
                .foregroundStyle(.secondary)
            Text(vm.accountEmail.isEmpty ? "Ready" : vm.accountEmail)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}
