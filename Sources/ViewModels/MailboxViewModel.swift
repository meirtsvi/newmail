import Foundation
import Observation
import AppKit
import UserNotifications
import SwiftData

/// Drives the entire UI. Holds one `Session` per configured account (each with
/// its own provider), the per-account folder trees, the current message list,
/// selection, search state, and the action methods invoked by the toolbar,
/// hover buttons, and context menu (one shared command surface).
///
/// Only one folder is "open" at a time (Outlook-style): the message list and all
/// actions route to the provider of the currently selected folder's account.
@MainActor
@Observable
final class MailboxViewModel {

    /// An account plus its live provider.
    struct Session: Identifiable {
        var account: MailAccount
        let provider: MailProvider
        var id: String { account.id }
    }

    let store = MailStore()
    let contactStore = ContactStore()
    let accountStore = AccountStore()
    /// Online/offline state; offline, actions are saved and sent later.
    let network = NetworkMonitor()
    /// Mail actions waiting to reach the server (see `PendingActionQueue`).
    @ObservationIgnored let pendingQueue = PendingActionQueue()
    @ObservationIgnored private let syncEngine: SyncEngine
    @ObservationIgnored private let bodyPrefetcher: BodyPrefetcher
    /// Number of queued actions, shown in the status bar.
    var pendingActionCount = 0
    /// First-download progress ("Downloading mail for offline use… 1,200
    /// messages"); nil when idle.
    var syncProgress: String?
    /// False until the first sync pass of this launch completes: mail that
    /// arrived while the app was closed doesn't raise popups.
    @ObservationIgnored private var hasCompletedFirstSync = false
    @ObservationIgnored private var isFlushing = false
    @ObservationIgnored private var contactsSyncedAt: Date = .distantPast
    @ObservationIgnored private var contactsNoticeShown = false
    private var refreshTimer: Timer?
    /// Runs the incremental sync (new mail, changes from other devices).
    private var inboxPollTimer: Timer?
    /// Background pass that flags the current folder's calendar invites.
    private var calendarScanTask: Task<Void, Never>?

    // Accounts / folders
    private(set) var sessions: [Session] = []
    var foldersByAccount: [String: [MailFolder]] = [:]
    var favorites: [MailFolder] = []
    // Ordered list of favorite folder composite ids (UserDefaults preserves order).
    private var favoriteOrder: [String] = UserDefaults.standard.stringArray(forKey: "favoriteFolderIds2") ?? []

    // Quick-move bar: a separate, user-configured ordered set of target folders.
    var quickMoveFolders: [MailFolder] = []
    private var quickMoveOrder: [String] = UserDefaults.standard.stringArray(forKey: "quickMoveFolderIds") ?? []

    // Sweep rules: move-bar chips that move every loaded message from a set of
    // senders into a chosen folder in one click.
    var sweepRules: [SweepRule] = SweepRule.load()
    /// Rule the sweep editor sheet should open on; set from the message context menu.
    var sweepEditorRuleId: UUID?

    // One MSAL app backs all Microsoft accounts; created lazily on first use.
    private var _graphAuth: GraphAuth?
    // Per-account snooze timers.
    private var snoozeServices: [String: SnoozeService] = [:]
    // Cached Gmail write-scope status (Graph accounts can always write).
    private var gmailWriteScope = true
    // Cached full-mailbox scope status, needed only to delete the source copy of
    // a message moved out to another account.
    private var gmailFullScope = true

    // RSS feeds: a single service polls the chosen Gmail account and inserts new
    // feed items into its Inbox. `feedSubscriptions` backs the Settings editor.
    @ObservationIgnored private var feedService: FeedService?
    @ObservationIgnored private var digestScheduler: DigestScheduler?
    var feedSubscriptions: [FeedSubscription] = []

    /// Email of the currently selected account (used as the compose "from").
    var accountEmail = ""

    // Currently presented modal sheet (custom snooze).
    var activeSheet: ActiveSheet?
    // The message shown in the read-only detail window, and its loaded body.
    // The window reads these reactively, so reopening retargets the same window.
    var modalHeader: MessageHeader?
    var modalBody: MessageBody?

    // Compose/reply/forward open in their own non-modal, movable, resizable windows.
    @ObservationIgnored private let composeWindows = ComposeWindowController()
    // The double-click message view opens in its own resizable window too.
    @ObservationIgnored private let messageWindows = MessageWindowController()

    // New-mail popups shown in a floating panel pinned to the top-right of the screen.
    var notifications: [MailNotification] = []
    // Calendar event reminder popups shown in the same floating panel.
    var eventReminders: [EventReminder] = []
    @ObservationIgnored private var reminderService: CalendarReminderService?
    // Last time the alert sound played, to debounce simultaneous pop-ups.
    @ObservationIgnored private var lastAlertSound: Date?
    // The currently playing alert; file-based NSSounds stop if released mid-play.
    @ObservationIgnored private var alertSound: NSSound?
    @ObservationIgnored private var notificationPanel: NotificationPanelController?
    // Per-popup auto-dismiss timers (cancelled if the user starts a reply).
    @ObservationIgnored private var dismissTasks: [String: Task<Void, Never>] = [:]
    // Newsletter messages queued for Hebrew pre-translation, worked one at a time.
    @ObservationIgnored private var pretranslateQueue: [MailNotification] = []
    @ObservationIgnored private var pretranslateWorkerRunning = false
    private static let maxNotifications = 5
    private static let autoDismissSeconds = 10
    /// App Group shared with the Share extension; must match both targets' entitlements.
    static let appGroupID = "group.com.meirt.newmail"

    // Sidebar selection (tag like "acct:<accountId>\u{1}<folderId>").
    var sidebarSelection: String?
    var currentFolder: MailFolder?
    private(set) var currentAccountId: String?

    // Message list
    var messages: [MessageHeader] = []
    var selection: Set<String> = []
    /// Message ids known to be calendar invitations (drives the calendar column).
    /// Populated lazily from cached bodies and as bodies are fetched this session.
    var calendarMessageIds: Set<String> = []
    var sortOrder: [KeyPathComparator<MessageHeader>] = [
        .init(\MessageHeader.date, order: .reverse),
        // Unique tiebreaker: see `stableComparators`. Keeping it in the bound
        // sort order makes the Table's own click→row resolution unambiguous too.
        .init(\MessageHeader.id)
    ]
    var nextPageToken: String?

    /// Whether the list can pull an older page on demand — for both the folder
    /// listing and search results (`loadMore()` pages whichever is on screen).
    var canLoadMore: Bool { nextPageToken != nil && network.isOnline }

    /// `nextPageToken` value meaning "older mail comes from listing the folder
    /// from the top": set when a synced folder is shown from the cache, which
    /// already holds the newest pages.
    private static let listFromTopToken = ""

    // Preview
    var currentBody: MessageBody?
    var isLoadingBody = false

    // Calendar context for the invitation currently shown (Gmail only).
    var inviteContextHeaderId: String?
    var inviteDayEvents: [CalEvent] = []
    var inviteEventsLoading = false
    var inviteNeedsCalendarAuth = false
    var inviteEventsError: String?
    /// The user's Google Calendar events per day (keyed by start of day), fetched
    /// ahead of time for invitations so the card's timeline shows at once.
    @ObservationIgnored private var inviteDayCache: [Date: [CalEvent]] = [:]
    @ObservationIgnored private var inviteDaysLoading: Set<Date> = []

    // Search
    var searchText = ""
    var searchScope: SearchScope = .currentFolder
    // Whether the list currently shows search results (not the plain folder listing).
    var isSearching = false
    // True only while a search request is in flight — drives the inline search-bar
    // spinner and the "Searching…" status, distinct from the background-sync `isLoading`.
    var isSearchInProgress = false
    // Set when a search completes ("Found 23 results" / "No results"); shown in the
    // status bar while viewing results. Cleared on clear / folder switch / new search.
    var searchResultSummary: String?
    // The query backing the current result set, so `loadMore()` can page it.
    private var activeSearchQuery: String?
    // The in-flight search, cancelled when a newer query supersedes it.
    private var searchTask: Task<Void, Never>?
    // Toggled by ⌘F / ⌘T to pull keyboard focus into the search field.
    var focusSearchRequested = false
    // Natural-language search: Gemini's operator rewrite of the search text,
    // shown as an editable proposal in the toolbar. Nil = no proposal showing.
    var nlProposedQuery: String?
    // True while Gemini is rewriting the search text (drives the sparkles spinner).
    var isRewritingSearch = false
    // ⌘K quick-open palette over the loaded message list.
    var showMessagePalette = false
    // Set by the palette on Enter; the message list scrolls this row into view.
    var scrollToMessageId: String?

    // Status
    var isLoading = false
    var errorMessage: String?
    // Non-modal status-bar message for connection / sync / load problems (shown
    // in the bottom bar instead of an alert). Cleared on the next success.
    var statusMessage: String?
    /// A short-lived confirmation ("Moved 3 messages to …") for the status bar,
    /// shown with a plain check rather than `statusMessage`'s warning icon.
    var noticeMessage: String?
    var authMessage: String?
    var isSigningIn = false
    var hasWriteScope = true
    // Initial Google setup: no client credentials in the Keychain yet, so the
    // setup sheet asks for the credentials JSON (see GoogleCredentialStore).
    var needsGoogleSetup = false
    var googleSetupError: String?
    // Conversation-cleanup progress and its transient result line in the status bar.
    var isCleaningUp = false
    // The live phase message shown while cleanup runs (started → comparing → …).
    var cleanupProgress: String?
    var cleanupResult: String?

    // Newsletter category: the toolbar's list filter, digest-generation
    // progress/result for the status bar, and each Gmail account's id for the
    // "Newsletter" label (resolved lazily — created on the first rule).
    var newsletterFilter: NewsletterFilter =
        NewsletterFilter(rawValue: UserDefaults.standard.string(forKey: "newsletterFilter") ?? "") ?? .focused {
        didSet {
            UserDefaults.standard.set(newsletterFilter.rawValue, forKey: "newsletterFilter")
            if newsletterFilter != .focused { lastOtherNewsletterFilter = newsletterFilter }
        }
    }
    /// The non-Focused filter the toolbar button's click returns to.
    private(set) var lastOtherNewsletterFilter: NewsletterFilter =
        NewsletterFilter(rawValue: UserDefaults.standard.string(forKey: "lastOtherNewsletterFilter") ?? "")
            .flatMap { $0 == .focused ? nil : $0 } ?? .onlyDigests {
        didSet { UserDefaults.standard.set(lastOtherNewsletterFilter.rawValue, forKey: "lastOtherNewsletterFilter") }
    }
    /// Senders (lowercased) and RSS feed titles whose newsletter rule opts out
    /// of the digest — the same match `DigestService.digestExclusion` makes.
    /// Cached so the list filter doesn't fetch rules on every render.
    private var digestExcludedSenders: Set<String> = []
    private var digestExcludedFeedTitles: Set<String> = []
    var isGeneratingDigest = false
    var digestProgress: String?
    var digestResult: String?
    /// The digest whose source mails are being trashed, so its button can show
    /// progress while the provider calls run.
    var deletingDigestSourcesId: String?
    @ObservationIgnored private var newsletterLabelIds: [String: String] = [:]
    /// Replied/forwarded marks, keyed by `CachedReplyMark.key`; the message list
    /// shows a tag for each header whose `Message-ID` has one.
    private(set) var replyMarks: [String: ReplyState] = [:]

    init() {
        syncEngine = SyncEngine(store: store)
        bodyPrefetcher = BodyPrefetcher(store: store)
        pendingActionCount = pendingQueue.count
        syncEngine.pendingIds = { [weak self] in self?.pendingQueue.pendingMessageIds(accountId: $0) ?? [] }
        syncEngine.onUpdate = { [weak self] in self?.applySyncUpdate($0) }
        syncEngine.onProgress = { [weak self] in self?.syncProgress = $0 }
        bodyPrefetcher.onBody = { [weak self] in self?.noteFetchedBody($0) }
        replyMarks = store.replyMarks()
        store.onReplyMarks = { [weak self] in self?.replyMarks.merge($0) { _, new in new } }
        network.onReconnect = { [weak self] in
            Task { await self?.reconnected() }
        }
    }

    var isOnline: Bool { network.isOnline }

    /// Provider for the currently selected account.
    var currentProvider: MailProvider? {
        sessions.first { $0.account.id == currentAccountId }?.provider
    }

    /// Folders of the currently selected account (move targets, etc.).
    var currentFolders: [MailFolder] {
        foldersByAccount[currentAccountId ?? ""] ?? []
    }

    var displayedMessages: [MessageHeader] {
        let base: [MessageHeader]
        switch newsletterFilter {
        case .focused: base = messages.filter { !isDigestBound($0) }
        case .onlyDigests: base = messages.filter { isDigestMessage($0) }
        case .pending: base = messages.filter { isDigestBound($0) }
        case .all: base = messages
        }
        if let primary = sortOrder.first, primary.keyPath == \MessageHeader.flagSort {
            let flaggedFirst = primary.order == .forward
            return base.sorted { a, b in
                if a.isFlagged != b.isFlagged {
                    return flaggedFirst ? a.isFlagged : b.isFlagged
                }
                if a.date != b.date { return a.date > b.date }
                return a.id < b.id
            }
        }
        if let primary = sortOrder.first, primary.keyPath == \MessageHeader.categorySort {
            let categorizedFirst = primary.order == .forward
            return base.sorted { a, b in
                if a.categorySort != b.categorySort {
                    return categorizedFirst ? a.categorySort > b.categorySort
                                            : a.categorySort < b.categorySort
                }
                if a.date != b.date { return a.date > b.date }
                return a.id < b.id
            }
        }
        return base.sorted(using: stableComparators)
    }

    /// The count shown beside the folder title and in the status bar. With a
    /// newsletter filter on, the folder's server total no longer describes what's
    /// on screen, so the number of listed rows is used instead — and it follows
    /// the filter as it changes.
    var listedCount: Int? {
        if newsletterFilter != .all { return displayedMessages.count }
        guard let total = currentFolder?.totalCount, total > 0 else { return nil }
        return total
    }

    /// The active sort with a unique `id` tiebreaker appended so no two rows ever
    /// compare equal. Messages that share a sort value (e.g. the same timestamp)
    /// are otherwise ambiguous to the Table, and a click can land on the wrong
    /// tied row — selecting/opening a different message than the one clicked.
    private var stableComparators: [KeyPathComparator<MessageHeader>] {
        if sortOrder.contains(where: { $0.keyPath == \MessageHeader.id }) { return sortOrder }
        return sortOrder + [KeyPathComparator(\MessageHeader.id)]
    }

    var selectedHeaders: [MessageHeader] {
        messages.filter { selection.contains($0.id) }
    }

    /// Whether the message is a known calendar invitation.
    func isCalendarEvent(_ id: String) -> Bool { calendarMessageIds.contains(id) }

    /// Remembers a fetched body's calendar status so the column updates as soon as
    /// a message is opened (and across launches via the cache), and files its Cc
    /// list in the address book — Cc travels with the body, so this is the only
    /// place the compose autocomplete can learn the people you were copied with.
    private func noteFetchedBody(_ body: MessageBody) {
        contactStore.record(body.cc)
        if let invite = body.calendar {
            calendarMessageIds.insert(body.headerId)
            applyCategoryFlags()
            prefetchInviteDays([invite])
        }
    }

    /// Hydrates the calendar-event set from already-cached bodies for the listed ids.
    private func hydrateCalendarIds() {
        let ids = messages.map(\.id)
        calendarMessageIds.formUnion(store.calendarMessageIds(among: ids))
        applyCategoryFlags()
        if currentAccountIsGmail { prefetchInviteDays(store.cachedInvites(among: ids)) }
    }

    /// Fetches the user's calendar for the days of upcoming invitations that
    /// aren't cached yet, so opening one shows its timeline without waiting.
    private func prefetchInviteDays(_ invites: [CalendarInvite]) {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let days = Set(invites
            .filter { $0.method == .request || $0.method == .cancel || $0.method == .counter }
            .compactMap(\.start).map { cal.startOfDay(for: $0) })
            .filter { $0 >= today && inviteDayCache[$0] == nil && !inviteDaysLoading.contains($0) }
        guard !days.isEmpty, network.isOnline else { return }
        inviteDaysLoading.formUnion(days)
        Task {
            defer { inviteDaysLoading.subtract(days) }
            guard (try? await GoogleAuth.shared.hasCalendarScope) == true else { return }
            for day in days {
                if let events = try? await GoogleCalendarService.shared.events(onDayOf: day) {
                    inviteDayCache[day] = events
                }
            }
        }
    }

    /// Mirrors the invite set and Newsletter-label membership onto the loaded
    /// headers so the Category column reads and (when sorted) orders correctly.
    private func applyCategoryFlags() {
        for i in messages.indices {
            let isEvent = calendarMessageIds.contains(messages[i].id)
            if messages[i].isCalendarEvent != isEvent { messages[i].isCalendarEvent = isEvent }
            let isNews = isNewsletterMessage(messages[i])
            if messages[i].isNewsletter != isNews { messages[i].isNewsletter = isNews }
            let isDigest = isDigestMessage(messages[i])
            if messages[i].isDigest != isDigest { messages[i].isDigest = isDigest }
        }
    }

    /// Background pass: asks the provider which messages in the folder are invites
    /// and flags the column for the whole list (cancelled/superseded on folder change).
    private func scanCalendarEvents(for folder: MailFolder) {
        calendarScanTask?.cancel()
        guard let provider = currentProvider, network.isOnline else { return }
        let folderId = folder.id
        let accountId = folder.accountId
        calendarScanTask = Task { [weak self] in
            guard let ids = try? await provider.calendarInviteIds(folderId: folderId) else { return }
            guard let self, !Task.isCancelled,
                  self.currentFolder?.id == folderId, self.currentAccountId == accountId else { return }
            self.calendarMessageIds.formUnion(ids)
            self.applyCategoryFlags()
        }
    }

    /// Sums unread in every account's inbox and reflects it on the Dock icon.
    private func updateDockBadge() {
        let unread = sessions.reduce(0) { sum, session in
            sum + (foldersByAccount[session.account.id]?.first { $0.kind == .inbox }?.unreadCount ?? 0)
        }
        UNUserNotificationCenter.current().setBadgeCount(unread)
    }

    // MARK: - Bootstrap & accounts

    func bootstrap() async {
        needsGoogleSetup = GoogleCredentialStore.loadToken() == nil
        let accounts = ensureSeedAccounts()
        buildSessions(for: accounts)

        // Paint cached folders for an instant UI.
        for session in sessions {
            let cached = store.cachedFolders(accountId: session.account.id)
            if !cached.isEmpty { foldersByAccount[session.account.id] = cached }
        }
        recomputeFavorites()
        // Show the unread badge straight from cache: a warm start usually fetches
        // identical folders, so `loadFolders` returns early without updating it.
        updateDockBadge()
        backfillContacts()

        // Arm the refresh timers before any network work: everything below is an
        // `await`, and one stalled request (a wedged connection, a token refresh
        // that never returns) used to leave the app running a whole session with
        // no periodic refresh at all — new mail only showed up after a relaunch.
        startPeriodicRefresh()

        // Open the first account's inbox straight from the cached folder tree, so
        // the cached message list paints before any network round-trip. The network
        // refresh inside `selectFolder` runs in the background while the account
        // reconcile below proceeds concurrently.
        if let first = sessions.first,
           let inbox = foldersByAccount[first.account.id]?.first(where: { $0.kind == .inbox }) {
            sidebarSelection = "acct:\(inbox.compositeId)"
            Task { await self.selectFolder(inbox) }
        }

        // Reconcile every account from the network concurrently (a slow account
        // no longer delays the others or the first paint). Connection failures go
        // to the status bar (non-modal) rather than an interrupting alert.
        statusMessage = nil
        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                self.gmailWriteScope = (try? await GoogleAuth.shared.hasWriteScope) ?? false
                self.gmailFullScope = (try? await GoogleAuth.shared.hasFullMailScope) ?? false
                self.hasWriteScope = self.currentAccountCanWrite
            }
            for session in sessions {
                group.addTask { @MainActor in
                    do {
                        try await session.provider.loadProfile()
                        self.updateAccountEmail(session.account.id, email: session.provider.accountEmail)
                        try await self.loadFolders(for: session)
                        self.startSnooze(for: session)
                        Task { await self.scanSentReplies(for: session) }
                    } catch {
                        // Offline, the status bar already says so and cached mail shows.
                        guard self.network.isOnline else { return }
                        self.statusMessage = "Couldn’t connect \(self.connectLabel(session)): \(error.localizedDescription)"
                    }
                }
            }
        }

        // First launch (no cached folders yet): open the inbox now that the
        // folder list has arrived from the server.
        if currentFolder == nil, let first = sessions.first,
           let inbox = foldersByAccount[first.account.id]?.first(where: { $0.kind == .inbox }) {
            sidebarSelection = "acct:\(inbox.compositeId)"
            await selectFolder(inbox)
        }

        // Float the new-mail popup panel and record a baseline of what's already
        // in each inbox (so the existing backlog doesn't pop on launch).
        // Created at most once: `bootstrap` re-runs when the main window is closed
        // and reopened (its `.task` fires again), and replacing a visible panel
        // would orphan it on screen — still live and mirroring every card, but
        // with no controller left to hide or reposition it.
        if notificationPanel == nil {
            notificationPanel = NotificationPanelController(
                rootView: NotificationStackView().environment(self)
            )
        }
        // The first sync of an account downloads 90 days of mail, which can take
        // minutes; it runs in the background rather than holding up the rest.
        Task { await runSync() }
        await startCalendarReminders()
        reloadFeedSubscriptions()
        startFeeds()
        await resolveNewsletterLabels()
    }

    /// Begins the background calendar-reminder scheduler for the Google account
    /// (no-op unless the token carries the calendar scope).
    private func startCalendarReminders() async {
        guard reminderService == nil,
              (try? await GoogleAuth.shared.hasCalendarScope) == true else { return }
        let service = CalendarReminderService()
        service.onFire = { [weak self] reminders in self?.presentReminders(reminders) }
        service.onCancelled = { [weak self] ids in self?.cancelReminders(ids) }
        service.onUpdate = { [weak self] reminders in self?.updateReminders(reminders) }
        service.start()
        reminderService = service
    }

    /// Loads persisted accounts, seeding a Gmail account on first launch (its
    /// credentials arrive through the Google setup sheet).
    private func ensureSeedAccounts() -> [MailAccount] {
        var accounts = accountStore.load()
        if accounts.isEmpty {
            let gmail = MailAccount(id: "gmail", providerKind: .gmail, email: "", displayName: "Google")
            accountStore.upsert(gmail)
            accounts = [gmail]
        }
        return accounts
    }

    private func buildSessions(for accounts: [MailAccount]) {
        var built: [Session] = []
        for account in accounts {
            switch account.providerKind {
            case .gmail:
                built.append(Session(account: account, provider: GmailProvider(accountId: account.id)))
            case .graph:
                do {
                    let auth = try graphAuth()
                    built.append(Session(account: account, provider: GraphProvider(account: account, auth: auth)))
                } catch {
                    errorMessage = "Couldn't initialize \(account.email): \(error.localizedDescription)"
                }
            }
        }
        sessions = built
    }

    private func graphAuth() throws -> GraphAuth {
        if let auth = _graphAuth { return auth }
        guard AppConfig.isMicrosoftConfigured else {
            throw MailError.auth("Microsoft client ID not set — fill in AppConfig.microsoftClientID.")
        }
        let auth = try GraphAuth(clientId: AppConfig.microsoftClientID)
        _graphAuth = auth
        return auth
    }

    private func loadFolders(for session: Session) async throws {
        let folders = try await session.provider.listFolders()
        // Skip the work (and the sidebar re-render) when nothing changed. The
        // periodic refresh runs this often; rebuilding an identical tree only
        // churns the List and is the main trigger for a stale selection
        // highlight lingering on a previously-selected row.
        guard foldersByAccount[session.account.id] != folders else { return }
        foldersByAccount[session.account.id] = folders
        store.saveFolders(folders, accountId: session.account.id)
        recomputeFavorites()
        updateDockBadge()
    }

    // MARK: - Folder management

    /// Number of sub-folders nested under `folder` (used to phrase the delete
    /// confirmation). Derived from the cached folder list by path prefix.
    func descendantCount(of folder: MailFolder) -> Int {
        let prefix = folder.path + "/"
        return (foldersByAccount[folder.accountId] ?? []).filter { $0.path.hasPrefix(prefix) }.count
    }

    /// Creates a folder named `name` in `accountId`, optionally nested under
    /// `parent`, then refreshes that account's folder list.
    func createFolder(named name: String, under parent: MailFolder?, accountId: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard !trimmed.contains("/") else {
            errorMessage = "Folder names can't contain a “/”."
            return
        }
        guard let session = sessions.first(where: { $0.account.id == accountId }) else { return }
        await perform {
            _ = try await session.provider.createFolder(named: trimmed, parentId: parent?.id)
            try await self.loadFolders(for: session)
        }
    }

    /// Deletes `folder` and all of its sub-folders, then refreshes the folder
    /// list and clears the folder (and any descendants) from favorites, the
    /// quick-move bar, and the current selection.
    func deleteFolder(_ folder: MailFolder) async {
        guard let session = sessions.first(where: { $0.account.id == folder.accountId }) else { return }

        // Composite ids of the folder plus its descendants, captured before the
        // reload so favorites/quick-move can be pruned.
        let prefix = folder.path + "/"
        let removedIds = Set(([folder] + (foldersByAccount[folder.accountId] ?? [])
            .filter { $0.path.hasPrefix(prefix) }).map { $0.compositeId })

        errorMessage = nil
        await perform {
            try await session.provider.deleteFolder(id: folder.id)
            try await self.loadFolders(for: session)
        }
        guard errorMessage == nil else { return }

        favoriteOrder.removeAll { removedIds.contains($0) }
        quickMoveOrder.removeAll { removedIds.contains($0) }
        UserDefaults.standard.set(quickMoveOrder, forKey: "quickMoveFolderIds")
        persistFavorites()
        recomputeFavorites()

        if let current = currentFolder, removedIds.contains(current.compositeId) {
            currentFolder = nil
            messages = []
            currentBody = nil
            if let inbox = foldersByAccount[session.account.id]?.first(where: { $0.kind == .inbox }) {
                sidebarSelection = "acct:\(inbox.compositeId)"
                await selectFolder(inbox)
            }
        }
    }

    /// Whether the user replied to or forwarded this message.
    func replyState(of header: MessageHeader) -> ReplyState? {
        guard !header.rfcMessageId.isEmpty else { return nil }
        return replyMarks[CachedReplyMark.key(accountId: header.accountId, rfcMessageId: header.rfcMessageId)]
    }

    /// Gmail keeps no replied/forwarded state, so marks come from sent mail: the
    /// 500 most recent sent messages are read once per account, and sync picks up
    /// new ones after that (see `MailStore.recordReplyMarks(from:)`).
    private func scanSentReplies(for session: Session) async {
        guard session.account.providerKind == .gmail else { return }
        let key = "sentReplyScan.\(session.account.id)"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        var token: String?
        for _ in 0..<5 {
            guard let page = try? await session.provider.listMessages(folderId: "SENT", query: nil, pageToken: token)
            else { return }
            store.recordReplyMarks(from: page.headers)
            token = page.nextPageToken
            if token == nil { break }
        }
        UserDefaults.standard.set(true, forKey: key)
    }

    /// Marks the original of a sent reply or forward, locally and on the server.
    private func recordReplySent(_ reply: ReplyContext) {
        guard !reply.rfcMessageId.isEmpty else { return }
        store.recordReplyMarks([(reply.accountId, reply.rfcMessageId, reply.state, Date())])
        guard let provider = sessions.first(where: { $0.account.id == reply.accountId })?.provider else { return }
        Task { try? await provider.markReplyState(id: reply.messageId, state: reply.state) }
    }

    private func startSnooze(for session: Session) {
        guard snoozeServices[session.account.id] == nil else { return }
        let service = SnoozeService(provider: session.provider, accountId: session.account.id)
        service.onWake = { [weak self] in
            Task { await self?.reloadCurrentFolder() }
        }
        service.start()
        snoozeServices[session.account.id] = service
    }

    // MARK: - RSS Feeds

    /// Gmail sessions, the only accounts that can host inserted feed messages.
    var gmailSessions: [Session] { sessions.filter { $0.account.providerKind == .gmail } }

    private var feedContext: ModelContext { Persistence.container.mainContext }

    /// (Re)starts the feed poller against the account chosen in Settings (or the
    /// first Gmail account). Safe to call repeatedly — the picker calls it on change.
    func startFeeds() {
        let gmail = gmailSessions
        guard !gmail.isEmpty else {
            feedService?.stop(); feedService = nil
            digestScheduler?.stop(); digestScheduler = nil
            return
        }
        let chosenId = UserDefaults.standard.string(forKey: "feedAccountId")
        let session = gmail.first { $0.account.id == chosenId } ?? gmail[0]
        let service = FeedService(provider: session.provider, accountId: session.account.id)
        service.onNewItems = { [weak self] in Task { await self?.reloadCurrentFolder() } }
        feedService?.stop()
        feedService = service
        service.start()

        // The scheduled digest runs off the same accounts as the feed poller,
        // so its lifetime is the poller's.
        let scheduler = DigestScheduler { [weak self] in await self?.generateDigest() }
        digestScheduler?.stop()
        digestScheduler = scheduler
        scheduler.start()
    }

    func reloadFeedSubscriptions() {
        let descriptor = FetchDescriptor<FeedSubscription>(
            sortBy: [SortDescriptor(\.createdAt, order: .forward)]
        )
        feedSubscriptions = (try? feedContext.fetch(descriptor)) ?? []
        refreshDigestExclusion()
    }

    /// Adds a feed URL (http/https). No-op on an invalid or duplicate URL. Kicks an
    /// immediate poll so its recent items appear without waiting for the timer.
    func addFeed(_ urlString: String) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
        guard !feedSubscriptions.contains(where: { $0.url == trimmed }) else { return }
        feedContext.insert(FeedSubscription(url: trimmed, title: url.host ?? trimmed))
        try? feedContext.save()
        reloadFeedSubscriptions()
        Task { await feedService?.refreshAll() }
    }

    func removeFeed(_ subscription: FeedSubscription) {
        // Drop the feed and its de-dup records so re-adding it later starts fresh.
        let prefix = subscription.url + "\u{1}"
        let seen = (try? feedContext.fetch(FetchDescriptor<SeenFeedItem>()))?
            .filter { $0.key.hasPrefix(prefix) } ?? []
        for item in seen { feedContext.delete(item) }
        feedContext.delete(subscription)
        try? feedContext.save()
        reloadFeedSubscriptions()
    }

    // MARK: - Newsletter category

    /// What a newsletter rule for this message would target: the whole feed for an
    /// RSS item (all items of that feed URL, not just this message), otherwise the
    /// sender address. Nil for non-Gmail accounts (the label is Gmail-only) and for
    /// feed items whose subscription can no longer be resolved.
    private struct NewsletterTarget {
        let key: String          // rule key: sender email (lowercased) or feed URL
        let kindRaw: String      // "sender" | "feed"
        let displayName: String
        let fromEmail: String    // cache-matching fields (all feed items share one
        let fromName: String?    // sender, so feeds also match on the display name)
    }

    private func newsletterTarget(for header: MessageHeader) -> NewsletterTarget? {
        guard sessions.first(where: { $0.account.id == header.accountId })?.account.providerKind == .gmail
        else { return nil }
        if header.from.email == FeedService.fromAddress {
            guard let sub = feedSubscriptions.first(where: { $0.title == header.from.name }) else { return nil }
            return NewsletterTarget(key: sub.url, kindRaw: "feed", displayName: sub.title,
                                    fromEmail: FeedService.fromAddress, fromName: sub.title)
        }
        let email = header.from.email.lowercased()
        guard !email.isEmpty else { return nil }
        return NewsletterTarget(key: email, kindRaw: "sender", displayName: header.from.email,
                                fromEmail: header.from.email, fromName: nil)
    }

    private func newsletterRules() -> [NewsletterRule] {
        (try? feedContext.fetch(FetchDescriptor<NewsletterRule>())) ?? []
    }

    /// Whether the message is a generated digest. Keyed on the From address
    /// rather than the `Digest` label: the label exists so digests are findable
    /// in Gmail on every device, but it arrives asynchronously, while the
    /// address is true the instant the message lands (and is already what
    /// `digestSourceCount` keys on).
    func isDigestMessage(_ header: MessageHeader) -> Bool {
        header.from.email == DigestService.fromAddress
    }

    /// Whether the message is newsletter mail waiting to be digested: labeled,
    /// and its sender or feed isn't excluded from the digest. Mirrors the
    /// digest's own source selection, so "Focused" hides exactly what the next
    /// digest will cover.
    func isDigestBound(_ header: MessageHeader) -> Bool {
        guard isNewsletterMessage(header) else { return false }
        let excluded = header.from.email == FeedService.fromAddress
            ? digestExcludedFeedTitles.contains(header.from.name)
            : digestExcludedSenders.contains(header.from.email.lowercased())
        return !excluded
    }

    private func refreshDigestExclusion() {
        let excluded = newsletterRules().filter { !$0.includeInDigest }
        let senders = Set(excluded.filter { $0.kindRaw == "sender" }.map(\.key))
        let feedURLs = Set(excluded.filter { $0.kindRaw == "feed" }.map(\.key))
        let titles = Set(feedSubscriptions.filter { feedURLs.contains($0.url) }.map(\.title))
        if senders != digestExcludedSenders { digestExcludedSenders = senders }
        if titles != digestExcludedFeedTitles { digestExcludedFeedTitles = titles }
    }

    /// Whether the message carries its account's Newsletter label.
    func isNewsletterMessage(_ header: MessageHeader) -> Bool {
        guard let labelId = newsletterLabelIds[header.accountId] else { return false }
        return header.labelIds.contains(labelId)
    }

    /// Whether the header matches a newsletter rule — by sender address, or for an
    /// RSS item, by its feed being in the Newsletter category. Rule-based (unlike
    /// `isNewsletterMessage`) so it works before the label has been applied.
    private func matchesNewsletterRule(_ header: MessageHeader) -> Bool {
        let rules = newsletterRules()
        guard !rules.isEmpty else { return false }
        if header.from.email == FeedService.fromAddress {
            let feedURLs = Set(rules.filter { $0.kindRaw == "feed" }.map(\.key))
            return feedSubscriptions.contains { feedURLs.contains($0.url) && $0.title == header.from.name }
        }
        return rules.contains { $0.kindRaw == "sender" && $0.key == header.from.email.lowercased() }
    }

    /// The context-menu entry for this message: add or remove, with the exact
    /// title (feed items name the feed — the rule covers the whole feed URL).
    /// Nil when the category doesn't apply (Graph account, unresolvable feed).
    func newsletterMenuEntry(for id: String) -> NewsletterMenuEntry? {
        guard let header = messages.first(where: { $0.id == id }),
              let target = newsletterTarget(for: header) else { return nil }
        let exists = newsletterRules().contains { $0.key == target.key }
        switch (target.kindRaw == "feed", exists) {
        case (true, false): return .add("Add Feed “\(target.displayName)” to Newsletter Category")
        case (true, true): return .remove("Remove Feed “\(target.displayName)” from Newsletter Category")
        case (false, false): return .add("Add Sender to Newsletter Category")
        case (false, true): return .remove("Remove Sender from Newsletter Category")
        }
    }

    /// The digest toggle for a message whose sender (or feed) is already in the
    /// Newsletter category; nil otherwise. Title names the action to take.
    func digestInclusionMenuTitle(for id: String) -> String? {
        guard let header = messages.first(where: { $0.id == id }),
              let target = newsletterTarget(for: header),
              let rule = newsletterRules().first(where: { $0.key == target.key }) else { return nil }
        let what = target.kindRaw == "feed" ? "Feed “\(target.displayName)”" : "Sender"
        return rule.includeInDigest ? "Exclude \(what) from Digest" : "Include \(what) in Digest"
    }

    /// Flips whether the message's newsletter rule feeds the digest. The mail
    /// stays labeled and pre-translated either way.
    func toggleDigestInclusion(forMessage id: String) {
        guard let header = messages.first(where: { $0.id == id }),
              let target = newsletterTarget(for: header),
              let rule = newsletterRules().first(where: { $0.key == target.key }) else { return }
        rule.includeInDigest.toggle()
        try? feedContext.save()
        refreshDigestExclusion()
        setNotice(rule.includeInDigest
            ? "\(target.displayName) will be included in the digest"
            : "\(target.displayName) will be translated and summarized but left out of the digest")
    }

    func addNewsletterRule(forMessage id: String) async {
        guard let header = messages.first(where: { $0.id == id }),
              let target = newsletterTarget(for: header) else { return }
        if !newsletterRules().contains(where: { $0.key == target.key }) {
            feedContext.insert(NewsletterRule(key: target.key, kindRaw: target.kindRaw,
                                              displayName: target.displayName))
            try? feedContext.save()
        }
        await setNewsletterLabel(matching: target, on: true)
    }

    func removeNewsletterRule(forMessage id: String) async {
        guard let header = messages.first(where: { $0.id == id }),
              let target = newsletterTarget(for: header) else { return }
        for rule in newsletterRules() where rule.key == target.key {
            feedContext.delete(rule)
        }
        try? feedContext.save()
        refreshDigestExclusion()
        await setNewsletterLabel(matching: target, on: false)
    }

    /// Applies/clears the Newsletter label on every cached message matching the
    /// rule — server-side (batchModify), in the header cache, and on screen.
    private func setNewsletterLabel(matching target: NewsletterTarget, on: Bool) async {
        for session in gmailSessions {
            let accountId = session.account.id
            guard let gmail = session.provider as? GmailProvider,
                  let labelId = await newsletterLabelId(accountId: accountId) else { continue }
            let ids = store.messageIds(fromEmail: target.fromEmail, fromName: target.fromName,
                                       accountId: accountId)
            guard !ids.isEmpty else { continue }
            do {
                try await gmail.setLabel(ids: ids, labelId: labelId, on: on)
                markLabeledLocally(ids: ids, labelId: labelId, on: on)
            } catch {
                statusMessage = "Couldn’t update the Newsletter category: \(error.localizedDescription)"
            }
        }
        applyCategoryFlags()
    }

    /// Reflects a server-side label change in the header cache and the on-screen list.
    private func markLabeledLocally(ids: [String], labelId: String, on: Bool) {
        store.updateLabel(ids: ids, label: labelId, present: on)
        let set = Set(ids)
        for i in messages.indices where set.contains(messages[i].id) {
            if on {
                if !messages[i].labelIds.contains(labelId) { messages[i].labelIds.append(labelId) }
            } else {
                messages[i].labelIds.removeAll { $0 == labelId }
            }
        }
    }

    /// The account's Newsletter label id, resolving (and caching) it on first use.
    /// The label is only created once at least one rule exists, so users who never
    /// touch the feature never get a label added to their Gmail.
    private func newsletterLabelId(accountId: String) async -> String? {
        if let id = newsletterLabelIds[accountId] { return id }
        guard !newsletterRules().isEmpty,
              let session = gmailSessions.first(where: { $0.account.id == accountId }),
              let id = try? await session.provider.ensureFolder(named: NewsletterCategory.labelName)
        else { return nil }
        newsletterLabelIds[accountId] = id
        return id
    }

    /// Resolves each Gmail account's Newsletter label id at launch (when rules
    /// exist), so cached headers render their category icons immediately.
    private func resolveNewsletterLabels() async {
        guard !newsletterRules().isEmpty else { return }
        for session in gmailSessions {
            _ = await newsletterLabelId(accountId: session.account.id)
        }
        applyCategoryFlags()
        // The first inbox poll ran before the label ids were known; catch up on
        // newsletter mail that arrived while the app was closed.
        await enqueueNewsletterTranslationBacklog()
    }

    /// Labels freshly-synced headers that match a newsletter rule but don't carry
    /// the label yet (mail that arrived since the rule was created). Fire-and-forget:
    /// a failure is retried naturally on the next sync pass.
    private func applyNewsletterRules(to headers: [MessageHeader], accountId: String) {
        guard sessions.first(where: { $0.account.id == accountId })?.account.providerKind == .gmail
        else { return }
        let rules = newsletterRules()
        guard !rules.isEmpty else { return }
        let senderKeys = Set(rules.filter { $0.kindRaw == "sender" }.map(\.key))
        let feedURLs = Set(rules.filter { $0.kindRaw == "feed" }.map(\.key))
        let feedTitles = Set(feedSubscriptions.filter { feedURLs.contains($0.url) }.map(\.title))
        Task { [weak self] in
            guard let self, let labelId = await self.newsletterLabelId(accountId: accountId) else { return }
            let matching = headers.filter { header in
                guard !header.labelIds.contains(labelId) else { return false }
                if header.from.email == FeedService.fromAddress {
                    return feedTitles.contains(header.from.name)
                }
                return senderKeys.contains(header.from.email.lowercased())
            }.map(\.id)
            guard !matching.isEmpty,
                  let gmail = self.sessions.first(where: { $0.account.id == accountId })?.provider as? GmailProvider
            else { return }
            guard (try? await gmail.setLabel(ids: matching, labelId: labelId, on: true)) != nil else { return }
            self.markLabeledLocally(ids: matching, labelId: labelId, on: true)
            self.applyCategoryFlags()
        }
    }

    /// The toolbar button's click: Focused ⇄ the last other filter used.
    func toggleNewsletterFilter() {
        newsletterFilter = newsletterFilter == .focused ? lastOtherNewsletterFilter : .focused
    }

    private func updateAccountEmail(_ accountId: String, email: String) {
        guard !email.isEmpty, let i = sessions.firstIndex(where: { $0.account.id == accountId }) else { return }
        guard sessions[i].account.email != email else { return }
        sessions[i].account.email = email
        if sessions[i].account.displayName.isEmpty || sessions[i].account.displayName == sessions[i].account.providerKind.providerName {
            sessions[i].account.displayName = email
        }
        accountStore.upsert(sessions[i].account)
        if currentAccountId == accountId { accountEmail = email }
    }

    /// Runs the Microsoft interactive sign-in and adds the account.
    func addMicrosoftAccount() async {
        guard !isSigningIn else { return }
        guard AppConfig.isMicrosoftConfigured else {
            errorMessage = "Set your Azure client ID in AppConfig.microsoftClientID before adding a Microsoft account."
            return
        }
        isSigningIn = true
        defer { isSigningIn = false }
        do {
            let auth = try graphAuth()
            let result = try await auth.signIn()
            let accountId = "graph:\(result.homeAccountId)"

            // Reuse an existing session if present (it may be half-loaded from a
            // prior failed attempt); otherwise create and persist a new one. We
            // always (re)load the profile + folders so an incomplete account
            // finishes loading rather than getting stuck behind an early return.
            let session: Session
            let isNew: Bool
            if let existing = sessions.first(where: { $0.account.id == accountId }) {
                session = existing
                isNew = false
            } else {
                let account = MailAccount(
                    id: accountId, providerKind: .graph, email: result.email,
                    displayName: result.email, externalId: result.homeAccountId
                )
                accountStore.upsert(account)
                session = Session(account: account, provider: GraphProvider(account: account, auth: auth))
                sessions.append(session)
                isNew = true
            }

            do {
                try await session.provider.loadProfile()
                updateAccountEmail(session.account.id, email: session.provider.accountEmail)
                try await loadFolders(for: session)
            } catch {
                // Don't leave a brand-new account half-added if it can't load.
                if isNew { removeAccount(session.account.id) }
                throw error
            }
            startSnooze(for: session)
            authMessage = "Added \(session.provider.accountEmail)."

            if let inbox = foldersByAccount[session.account.id]?.first(where: { $0.kind == .inbox }) {
                sidebarSelection = "acct:\(inbox.compositeId)"
                await selectFolder(inbox)
            }
        } catch {
            errorMessage = "Microsoft sign-in failed: \(error.localizedDescription)"
        }
    }

    func removeAccount(_ accountId: String) {
        guard let session = sessions.first(where: { $0.account.id == accountId }) else { return }
        if session.account.providerKind == .graph {
            _graphAuth?.signOut(homeAccountId: session.account.externalId)
        }
        snoozeServices[accountId]?.stop()
        snoozeServices[accountId] = nil
        syncEngine.forget(accountId: accountId)
        sessions.removeAll { $0.account.id == accountId }
        foldersByAccount[accountId] = nil
        accountStore.remove(id: accountId)
        favoriteOrder.removeAll { $0.hasPrefix("\(accountId)\u{1}") }
        quickMoveOrder.removeAll { $0.hasPrefix("\(accountId)\u{1}") }
        UserDefaults.standard.set(quickMoveOrder, forKey: "quickMoveFolderIds")
        persistFavorites()
        recomputeFavorites()

        if currentAccountId == accountId {
            currentAccountId = nil
            currentFolder = nil
            messages = []
            currentBody = nil
            if let first = sessions.first,
               let inbox = foldersByAccount[first.account.id]?.first(where: { $0.kind == .inbox }) {
                sidebarSelection = "acct:\(inbox.compositeId)"
                Task { await selectFolder(inbox) }
            }
        }
    }

    func startPeriodicRefresh() {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
            Task { await self?.reloadCurrentFolder() }
        }
        // Poll inboxes more often than the folder refresh so new-mail popups feel timely.
        inboxPollTimer?.invalidate()
        inboxPollTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { await self?.runSync() }
        }
        // `scheduledTimer` installs in the default run-loop mode only, which is
        // suspended while AppKit tracks an open menu, a live resize or a scroll
        // drag. Adding the common modes keeps both polls firing throughout.
        for timer in [refreshTimer, inboxPollTimer].compactMap({ $0 }) {
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    // MARK: - Favorites

    func isFavorite(_ folder: MailFolder) -> Bool { favoriteOrder.contains(favKey(folder)) }

    func toggleFavorite(_ folder: MailFolder) {
        let key = favKey(folder)
        if let idx = favoriteOrder.firstIndex(of: key) { favoriteOrder.remove(at: idx) }
        else { favoriteOrder.append(key) }
        persistFavorites()
        recomputeFavorites()
    }

    /// Reorders favorites (drag-to-reorder in the sidebar). Offsets are indices
    /// into the displayed `favorites` list; ids for folders not currently loaded
    /// keep their relative position at the end.
    func moveFavorite(fromOffsets: IndexSet, toOffset: Int) {
        var displayed = favorites.map { favKey($0) }
        let moving = fromOffsets.sorted().map { displayed[$0] }
        for i in fromOffsets.sorted(by: >) { displayed.remove(at: i) }
        let insertAt = min(max(toOffset - fromOffsets.filter { $0 < toOffset }.count, 0), displayed.count)
        displayed.insert(contentsOf: moving, at: insertAt)
        let shown = Set(displayed)
        favoriteOrder = displayed + favoriteOrder.filter { !shown.contains($0) }
        persistFavorites()
        recomputeFavorites()
    }

    private func favKey(_ folder: MailFolder) -> String { folder.compositeId }

    private func persistFavorites() {
        UserDefaults.standard.set(favoriteOrder, forKey: "favoriteFolderIds2")
    }

    private func recomputeFavorites() {
        let all = sessions.flatMap { foldersByAccount[$0.account.id] ?? [] }
        if favoriteOrder.isEmpty {
            // Seed each account's inbox.
            for folders in all where folders.kind == .inbox {
                favoriteOrder.append(favKey(folders))
            }
            persistFavorites()
        }
        let byId = Dictionary(all.map { (favKey($0), $0) }, uniquingKeysWith: { first, _ in first })
        favorites = favoriteOrder.compactMap { byId[$0] }
        recomputeQuickMove()
    }

    // MARK: - Quick-move bar

    /// Quick-move targets for the current account: its own folders plus those of an
    /// account it can move across to (Outlook ↔ Gmail). The open folder is left out.
    var quickMoveForCurrentAccount: [MailFolder] {
        quickMoveFolders.filter {
            $0.compositeId != currentFolder?.compositeId
                && ($0.accountId == currentAccountId || canMoveAcross(toAccountId: $0.accountId))
        }
    }

    /// The owning account's email when another quick-move folder shares this
    /// folder's name (e.g. "Inbox" on both accounts), so the two can be told apart.
    func quickMoveSuffix(_ folder: MailFolder) -> String? {
        let collides = quickMoveFolders.contains {
            $0.compositeId != folder.compositeId && $0.name == folder.name
        }
        guard collides else { return nil }
        return sessions.first { $0.account.id == folder.accountId }?.account.email
    }

    /// Quick-move targets for a specific account — used by a new-mail popup, whose
    /// message may belong to an account other than the one currently on screen.
    func quickMoveForAccount(_ accountId: String) -> [MailFolder] {
        quickMoveFolders.filter { $0.accountId == accountId }
    }

    func isQuickMove(_ folder: MailFolder) -> Bool { quickMoveOrder.contains(folder.compositeId) }

    func toggleQuickMove(_ folder: MailFolder) {
        let key = folder.compositeId
        if let i = quickMoveOrder.firstIndex(of: key) { quickMoveOrder.remove(at: i) }
        else { quickMoveOrder.append(key) }
        UserDefaults.standard.set(quickMoveOrder, forKey: "quickMoveFolderIds")
        recomputeQuickMove()
    }

    private func recomputeQuickMove() {
        let all = sessions.flatMap { foldersByAccount[$0.account.id] ?? [] }
        let byId = Dictionary(all.map { ($0.compositeId, $0) }, uniquingKeysWith: { first, _ in first })
        quickMoveFolders = quickMoveOrder.compactMap { byId[$0] }
    }

    // MARK: - Sweep rules

    /// The folder a rule moves into, if it still exists.
    func sweepTarget(_ rule: SweepRule) -> MailFolder? {
        foldersByAccount.values.lazy.flatMap { $0 }.first { $0.compositeId == rule.targetFolderId }
    }

    /// Rules whose target folder is in the current account (moves stay within a provider).
    var sweepRulesForCurrentAccount: [SweepRule] {
        sweepRules.filter { sweepTarget($0)?.accountId == currentAccountId }
    }

    /// Ids of the loaded messages sent from one of the rule's addresses.
    func sweepMatches(_ rule: SweepRule) -> [String] {
        let addresses = Set(rule.addresses.map { $0.lowercased() })
        return messages.filter { addresses.contains($0.from.email.lowercased()) }.map(\.id)
    }

    /// Moves every loaded message matching the rule into its target folder.
    func runSweep(_ rule: SweepRule) async {
        guard let folder = sweepTarget(rule),
              folder.compositeId != currentFolder?.compositeId else { return }
        let ids = sweepMatches(rule)
        guard !ids.isEmpty else {
            setNotice("No messages from \(rule.name) here.")
            return
        }
        errorMessage = nil
        await moveDropped(ids, to: folder)
        if errorMessage == nil {
            setNotice("Moved \(ids.count) to \(folder.name).")
        }
    }

    @discardableResult
    func addSweepRule(name: String, addresses: [String] = []) -> SweepRule {
        let rule = SweepRule(id: UUID(), name: name, addresses: addresses, targetFolderId: "")
        sweepRules.append(rule)
        SweepRule.save(sweepRules)
        return rule
    }

    func updateSweepRule(_ rule: SweepRule) {
        guard let i = sweepRules.firstIndex(where: { $0.id == rule.id }) else { return }
        sweepRules[i] = rule
        SweepRule.save(sweepRules)
    }

    func deleteSweepRule(_ id: UUID) {
        sweepRules = sweepRules.filter { $0.id != id }
        SweepRule.save(sweepRules)
    }

    /// Adds the sender to the rule, or takes it out if already there.
    func toggleSweepSender(_ email: String, in ruleId: UUID) {
        guard var rule = sweepRules.first(where: { $0.id == ruleId }) else { return }
        if let i = rule.addresses.firstIndex(where: { $0.caseInsensitiveCompare(email) == .orderedSame }) {
            rule.addresses.remove(at: i)
        } else {
            rule.addresses.append(email)
        }
        updateSweepRule(rule)
    }

    /// Whether `folder` can receive a drop of the current selection: not the folder
    /// already being viewed, and either in the same account or a supported
    /// cross-account target (Outlook → Gmail).
    func isDropTarget(_ folder: MailFolder) -> Bool {
        guard folder.compositeId != currentFolder?.compositeId else { return false }
        return folder.accountId == currentAccountId || canMoveAcross(toAccountId: folder.accountId)
    }

    /// Cross-account moves run in both directions between an Outlook and a Gmail
    /// account: Gmail imports via `messages.insert`, Outlook via IMAP `APPEND`
    /// (Graph would only create a draft). Two accounts on the same provider are
    /// not supported. The source is always the current account.
    private func canMoveAcross(toAccountId destId: String) -> Bool {
        guard destId != currentAccountId,
              let src = sessions.first(where: { $0.account.id == currentAccountId }),
              let dest = sessions.first(where: { $0.account.id == destId }) else { return false }
        return src.account.providerKind != dest.account.providerKind
    }

    /// Moves dropped/quick-moved messages, routing same-account moves through the
    /// label/folder change and supported cross-account moves through a real
    /// export → import → delete transfer.
    func moveDropped(_ ids: [String], to folder: MailFolder) async {
        guard !ids.isEmpty, folder.compositeId != currentFolder?.compositeId else { return }
        if folder.accountId == currentAccountId {
            await move(ids, to: folder)
        } else if canMoveAcross(toAccountId: folder.accountId) {
            await moveAcrossAccounts(ids, to: folder)
        } else {
            statusMessage = "Can’t move into this account."
        }
    }

    // MARK: - Selection

    private func parseTag(_ tag: String) -> (accountId: String, folderId: String)? {
        guard let colon = tag.firstIndex(of: ":") else { return nil }
        let composite = String(tag[tag.index(after: colon)...])
        let parts = composite.split(separator: "\u{1}", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 else { return nil }
        return (parts[0], parts[1])
    }

    func selectRow(_ rowId: String) async {
        guard let (accountId, folderId) = parseTag(rowId),
              let folder = foldersByAccount[accountId]?.first(where: { $0.id == folderId }) else { return }
        await selectFolder(folder)
    }

    func selectFolder(_ folder: MailFolder) async {
        // Clicking the folder that's already open: normally a no-op, but while
        // showing search results it means "back to the folder listing".
        guard currentFolder?.compositeId != folder.compositeId else {
            if isSearching || !searchText.isEmpty { await clearSearch() }
            return
        }
        currentAccountId = folder.accountId
        currentFolder = folder
        accountEmail = sessions.first { $0.account.id == folder.accountId }?.account.email ?? ""
        hasWriteScope = currentAccountCanWrite
        selection = []
        currentBody = nil
        searchTask?.cancel()
        searchTask = nil
        searchText = ""
        isSearching = false
        isSearchInProgress = false
        activeSearchQuery = nil
        searchResultSummary = nil
        nlProposedQuery = nil
        nextPageToken = nil
        // A synced folder's recent mail is all in the cache and kept current by
        // the sync, so it's shown from there without a server listing; older
        // mail loads on demand ("Load older messages").
        let synced = isSynced(folder)
        messages = store.cachedHeaders(folderId: folder.id, accountId: folder.accountId,
                                       limit: synced ? 3000 : 300)
        hydrateCalendarIds()
        guard network.isOnline else { return }
        scanCalendarEvents(for: folder)
        if synced {
            nextPageToken = Self.listFromTopToken
            // Pick up this folder's latest changes now (Outlook syncs the open
            // folder every pass; this makes switching feel current).
            Task { await runSync() }
            await refreshCurrentFolderCount(trustLocalList: false)
            return
        }
        // Fetch the folder's count right away, concurrently with the header load —
        // the load can take several paged round-trips, and the sidebar's unread
        // badge shouldn't wait behind it.
        let countRefresh = Task { await refreshCurrentFolderCount(trustLocalList: false) }
        await loadMessages()
        await countRefresh.value
        await refreshCurrentFolderCount()
    }

    private var currentAccountCanWrite: Bool {
        guard let session = sessions.first(where: { $0.account.id == currentAccountId }) else { return true }
        switch session.account.providerKind {
        case .graph: return true
        case .gmail: return gmailWriteScope
        }
    }

    /// Refreshes the current folder's (unread, total) in the sidebar — the folder
    /// tree and the Favorites copies — and on the Dock badge. Pass
    /// `trustLocalList: false` while a header load is still in flight, so a list
    /// showing only cached headers isn't mistaken for a fully loaded one.
    private func refreshCurrentFolderCount(trustLocalList: Bool = true) async {
        guard let folder = currentFolder, let provider = currentProvider else { return }
        let count: (unread: Int, total: Int)
        // The server's label counters lag behind deletes/moves by seconds. When the
        // folder is fully loaded on screen (no further pages), the list itself is
        // authoritative — use it, so a cleaned-out folder reads 0 immediately.
        if trustLocalList, !isSearching, nextPageToken == nil {
            count = (unread: messages.filter { !$0.isRead }.count, total: messages.count)
        } else {
            guard let fetched = try? await provider.folderCount(id: folder.id),
                  currentFolder?.id == folder.id else { return }
            count = fetched
        }
        currentFolder?.unreadCount = count.unread
        currentFolder?.totalCount = count.total
        if let i = foldersByAccount[folder.accountId]?.firstIndex(where: { $0.id == folder.id }),
           foldersByAccount[folder.accountId]?[i].unreadCount != count.unread
            || foldersByAccount[folder.accountId]?[i].totalCount != count.total {
            // Only write on an actual change: rewriting an identical count would
            // re-render the sidebar List and can leave a stale selection highlight.
            foldersByAccount[folder.accountId]?[i].unreadCount = count.unread
            foldersByAccount[folder.accountId]?[i].totalCount = count.total
            // Favorites hold copies of the folder rows, so refresh their badges too.
            recomputeFavorites()
        }
        updateDockBadge()
    }

    /// Refreshes the current account's Drafts folder count so its sidebar badge
    /// reflects a just-saved or just-sent draft (the periodic per-folder refresh
    /// only covers the folder currently on screen).
    private func refreshDraftsCount(accountId: String? = nil) async {
        guard let accountId = accountId ?? currentAccountId,
              let draftsId = foldersByAccount[accountId]?.first(where: { $0.kind == .drafts })?.id
        else { return }
        await refreshFolderCount(draftsId, accountId: accountId)
    }

    /// Fetches one folder's counts from the server and updates its sidebar and
    /// favorites badges — for folders that aren't on screen, which the periodic
    /// refresh doesn't cover.
    private func refreshFolderCount(_ folderId: String, accountId: String) async {
        guard let provider = sessions.first(where: { $0.account.id == accountId })?.provider,
              let count = try? await provider.folderCount(id: folderId) else { return }
        var changed = false
        if let i = foldersByAccount[accountId]?.firstIndex(where: { $0.id == folderId }),
           foldersByAccount[accountId]?[i].unreadCount != count.unread
            || foldersByAccount[accountId]?[i].totalCount != count.total {
            foldersByAccount[accountId]?[i].unreadCount = count.unread
            foldersByAccount[accountId]?[i].totalCount = count.total
            changed = true
        }
        if currentFolder?.id == folderId {
            currentFolder?.unreadCount = count.unread
            currentFolder?.totalCount = count.total
        }
        if changed {
            recomputeFavorites()
            updateDockBadge()
        }
    }

    // MARK: - Message loading

    /// How many headers to pull when first opening a folder. Providers page in
    /// small batches (Graph 50, Gmail 100), so we keep fetching until we reach
    /// this many — otherwise the list stops a week or two back and older mail is
    /// only reachable via search. Further pages load on demand via `loadMore()`.
    private static let initialLoadTarget = 500

    func loadMessages() async {
        guard let folder = currentFolder, let provider = currentProvider, network.isOnline else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            var result = try await provider.listMessages(folderId: folder.id, query: nil, pageToken: nil)
            // Network fetches suspend at `await`, during which the user may switch
            // folders (which starts a fresh `loadMessages` for the new folder) or
            // start a search (which replaces `messages` with results). Bail before
            // touching the shared `messages`/`nextPageToken` so this folder's
            // pages never overwrite — or get appended onto — the list now on screen.
            guard currentFolder?.id == folder.id, !isSearching else { return }
            // Merge the first page into the cached list already on screen rather than
            // replacing it. A hard `messages = result.headers` shrinks the list down to
            // the first page (Gmail 100 / Graph 50) before paging back up to the target,
            // which flickers and snaps the table to the top. `mergeFresh` updates rows
            // in place and prepends genuinely new mail — and on a cold (empty) cache it
            // simply becomes the first page, so there's no regression there.
            var pageHeaders = withoutTombstoned(result.headers, folderId: folder.id)
            var serverHeaders = pageHeaders
            mergeFresh(pageHeaders)
            nextPageToken = result.nextPageToken
            store.saveHeaders(pageHeaders)
            hydrateCalendarIds()
            recordContacts(from: pageHeaders, folder: folder)

            // Keep paging until we hit the target or run out of mail, re-checking the
            // folder after each fetch for the same reason as above. Append only ids not
            // already shown (the cached tail may overlap these older pages).
            while messages.count < Self.initialLoadTarget, let token = result.nextPageToken {
                result = try await provider.listMessages(folderId: folder.id, query: nil, pageToken: token)
                guard currentFolder?.id == folder.id, !isSearching else { return }
                pageHeaders = withoutTombstoned(result.headers, folderId: folder.id)
                serverHeaders.append(contentsOf: pageHeaders)
                let known = Set(messages.map(\.id))
                messages.append(contentsOf: pageHeaders.filter { !known.contains($0.id) })
                nextPageToken = result.nextPageToken
                store.saveHeaders(pageHeaders)
                recordContacts(from: pageHeaders, folder: folder)
            }
            // Merging never removes, so drop any cached rows that fall within the
            // freshly-fetched (newest-first) window but the server no longer lists —
            // mail that left the folder since it was last cached. Rows older than the
            // window stay; they're the not-yet-refreshed tail reachable via `loadMore`.
            pruneStale(within: serverHeaders, folder: folder,
                       complete: result.nextPageToken == nil)
            applyNewsletterRules(to: serverHeaders, accountId: folder.accountId)
            statusMessage = nil
            // Paged to the end without navigating away: `messages` is now the complete
            // server-side contents of this folder, so reconcile the cache to evict rows
            // that have since left it (e.g. a sent draft keeping a stale DRAFT label).
            if result.nextPageToken == nil {
                store.reconcileFolder(folderId: folder.id, accountId: folder.accountId,
                                      keepIds: messages.map(\.id))
            }
        } catch {
            guard currentFolder?.id == folder.id, !isSearching else { return }
            if messages.isEmpty {
                messages = store.cachedHeaders(folderId: folder.id, accountId: folder.accountId)
            }
            guard network.isOnline, !NetworkMonitor.isConnectivityError(error) else { return }
            statusMessage = "Couldn’t load \(folder.name): \(error.localizedDescription)"
        }
    }

    func loadMore() async {
        guard let folder = currentFolder, let provider = currentProvider,
              let token = nextPageToken, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        let wasSearching = isSearching
        do {
            let result: (headers: [MessageHeader], nextPageToken: String?)
            if isSearching, let query = activeSearchQuery {
                // Page the search results, not the folder listing — mirror the scope
                // routing in `performSearch`.
                switch searchScope {
                case .currentFolder:
                    result = try await provider.listMessages(folderId: folder.id, query: query, pageToken: token)
                case .allFolders:
                    result = try await provider.search(query: query, pageToken: token)
                }
            } else if token == Self.listFromTopToken {
                // A synced folder shown from the cache: list from the top, skipping
                // pages the cache already holds, until older mail turns up.
                var known = Set(messages.map(\.id))
                var listing = try await provider.listMessages(folderId: folder.id, query: nil, pageToken: nil)
                var pages = 1
                while listing.headers.allSatisfy({ known.contains($0.id) }),
                      let next = listing.nextPageToken, pages < 30 {
                    known.formUnion(listing.headers.map(\.id))
                    listing = try await provider.listMessages(folderId: folder.id, query: nil, pageToken: next)
                    pages += 1
                }
                result = (listing.headers.filter { !known.contains($0.id) }, listing.nextPageToken)
            } else {
                result = try await provider.listMessages(folderId: folder.id, query: nil, pageToken: token)
            }
            // Don't append this page onto a list the user has since switched away
            // from — a different folder, or search mode entered/exited meanwhile
            // (a folder page must not land in search results, nor vice versa).
            guard currentFolder?.id == folder.id, isSearching == wasSearching else { return }
            let shown = Set(messages.map(\.id))
            let page = withoutTombstoned(result.headers, folderId: folder.id).filter { !shown.contains($0.id) }
            messages.append(contentsOf: page)
            nextPageToken = result.nextPageToken
            store.saveHeaders(page)
            hydrateCalendarIds()
            recordContacts(from: page, folder: folder)
            applyNewsletterRules(to: page, accountId: folder.accountId)
            statusMessage = nil
        } catch {
            statusMessage = "Couldn’t load more: \(error.localizedDescription)"
        }
    }

    func reloadCurrentFolder() async {
        // An auto/periodic refresh must not disturb what the user is looking at:
        //  - while searching, leave the result list alone — re-running the search
        //    would replace it (briefly flashing folder mail) and reset scroll;
        //  - otherwise merge fresh mail in place so scroll position is preserved.
        guard network.isOnline else { return }
        // A synced folder is kept current by `runSync`; only unsynced ones
        // (still downloading) need the listing refresh.
        if !isSearching, let folder = currentFolder, !isSynced(folder) {
            await refreshMessages()
        }
        if let session = sessions.first(where: { $0.account.id == currentAccountId }) {
            try? await loadFolders(for: session)
        }
        if !isSearching, let folder = currentFolder { scanCalendarEvents(for: folder) }
        await refreshCurrentFolderCount()
    }

    /// In-place refresh used by the periodic timer and manual sync: updates the
    /// headers already on screen and prepends any new mail without rebuilding the
    /// list, so the scroll position is preserved. (A full `loadMessages` momentarily
    /// shrinks the list to the first page, which snaps the table back to the top.)
    private func refreshMessages() async {
        guard let folder = currentFolder, let provider = currentProvider else { return }
        do {
            let result = try await provider.listMessages(folderId: folder.id, query: nil, pageToken: nil)
            // Bail if the user navigated away or started a search meanwhile.
            guard currentFolder?.id == folder.id, !isSearching else { return }
            let fresh = withoutTombstoned(result.headers, folderId: folder.id)
            mergeFresh(fresh)
            // Also drop rows the server no longer lists (e.g. mail deleted from
            // another device) — merging alone never removes anything.
            pruneStale(within: fresh, folder: folder,
                       complete: result.nextPageToken == nil)
            store.saveHeaders(fresh)
            recordContacts(from: fresh, folder: folder)
            hydrateCalendarIds()
            applyNewsletterRules(to: fresh, accountId: folder.accountId)
            statusMessage = nil
        } catch {
            guard network.isOnline, !NetworkMonitor.isConnectivityError(error) else { return }
            statusMessage = "Couldn’t refresh \(folder.name): \(error.localizedDescription)"
        }
    }

    // MARK: - Delete tombstones
    //
    // Gmail (and Graph) listings are eventually consistent: for a few seconds
    // after a message is trashed/moved, the server can still list it in its old
    // folder. Without a guard, the periodic refresh re-adds the row ("I deleted
    // it and it came back") and re-caches the stale header. Each local removal
    // records a short-lived tombstone keyed by (folder, message); fetched headers
    // matching a live tombstone are dropped before they're merged or cached.

    /// "folderId\u{1}messageId" → time the tombstone expires.
    private var deleteTombstones: [String: Date] = [:]
    private static let tombstoneTTL: TimeInterval = 90

    private func addTombstones(ids: [String], folderId: String?) {
        guard let folderId else { return }
        let expiry = Date().addingTimeInterval(Self.tombstoneTTL)
        for id in ids { deleteTombstones["\(folderId)\u{1}\(id)"] = expiry }
    }

    /// Clears tombstones for messages deliberately restored (undo), so the next
    /// refresh doesn't hide them again.
    private func clearTombstones(ids: [String], folderId: String?) {
        guard let folderId else { return }
        for id in ids { deleteTombstones.removeValue(forKey: "\(folderId)\u{1}\(id)") }
    }

    /// The mirror image of a tombstone: "folderId\u{1}messageId" → expiry for
    /// messages just restored by ⌘Z. Untrash has the same consistency lag as
    /// trash — for a few seconds the server listing still omits the restored
    /// message — so without a grace `pruneStale` treats the restored row as
    /// deleted-elsewhere and removes it again right after the undo.
    private var restoreGraces: [String: Date] = [:]

    private func addRestoreGraces(ids: [String], folderId: String) {
        let expiry = Date().addingTimeInterval(Self.tombstoneTTL)
        for id in ids { restoreGraces["\(folderId)\u{1}\(id)"] = expiry }
    }

    /// Drops headers that were recently removed from `folderId` locally but that a
    /// lagging server listing still returns. Expired tombstones are purged.
    private func withoutTombstoned(_ headers: [MessageHeader], folderId: String) -> [MessageHeader] {
        guard !deleteTombstones.isEmpty else { return headers }
        let now = Date()
        deleteTombstones = deleteTombstones.filter { $0.value > now }
        guard !deleteTombstones.isEmpty else { return headers }
        return headers.filter { deleteTombstones["\(folderId)\u{1}\($0.id)"] == nil }
    }

    /// Merges a freshly fetched first page into `messages`: updates the fields of
    /// messages still present (read/flag/…) and prepends genuinely new mail, leaving
    /// already-loaded older messages — and the array's order/identity — intact.
    private func mergeFresh(_ fresh: [MessageHeader]) {
        let freshById = Dictionary(fresh.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for i in messages.indices {
            guard var updated = freshById[messages[i].id] else { continue }
            // Keep the runtime-derived calendar flag (not part of list metadata).
            updated.isCalendarEvent = messages[i].isCalendarEvent
            if updated != messages[i] { messages[i] = updated }
        }
        let existingIds = Set(messages.map(\.id))
        let additions = fresh.filter { !existingIds.contains($0.id) }
        if !additions.isEmpty { messages.insert(contentsOf: additions, at: 0) }
    }

    /// Removes on-screen rows that sit within the date range just fetched from the
    /// server but aren't in the server's authoritative list — mail that left the
    /// folder since it was cached. Because the provider lists newest-first and we
    /// fetch contiguous pages from the top, anything dated at or after the oldest
    /// fetched header should be present in `server` if it's still in the folder;
    /// rows older than that window are the not-yet-refreshed tail and are kept.
    /// An empty `server` means the folder is empty, so the list is cleared.
    ///
    /// `complete` means the fetch reached the folder's end (no next-page token),
    /// so `server` is the folder's entire contents and anything absent from it is
    /// stale no matter its date. Without this, a folder that shrank below one
    /// page keeps rows older than its remaining mail forever: the date window
    /// collapses to just the surviving messages, and older deleted-elsewhere
    /// rows are mistaken for an unrefreshed tail.
    private func pruneStale(within server: [MessageHeader], folder: MailFolder, complete: Bool) {
        let serverIds = Set(server.map(\.id))
        let oldest = server.map(\.date).min()
        let now = Date()
        restoreGraces = restoreGraces.filter { $0.value > now }
        let stale = messages.filter { header in
            guard !serverIds.contains(header.id) else {
                // The listing has caught up with the restore; the grace is done.
                restoreGraces.removeValue(forKey: "\(folder.id)\u{1}\(header.id)")
                return false
            }
            // A just-restored message can be missing from the listing for a few
            // seconds (same lag as trash, in reverse) — don't re-remove it.
            if restoreGraces["\(folder.id)\u{1}\(header.id)"] != nil { return false }
            if complete { return true }
            // Only messages inside the fetched page's date range can be judged;
            // anything older simply wasn't listed. An empty page means the
            // folder itself is empty, so everything in it is stale.
            guard let oldest else { return true }
            return header.date >= oldest
        }.map(\.id)
        guard !stale.isEmpty else { return }
        let staleIds = Set(stale)
        messages.removeAll { staleIds.contains($0.id) }
        // Mirror the drop into the cache. `saveHeaders` only ever adds or updates
        // rows a listing returned, so without this a message deleted on another
        // device keeps its stale folder label forever — and whatever reads the
        // cache directly rather than the server (the digest's newsletter scan)
        // goes on treating it as mail still sitting in this folder.
        store.updateLabel(ids: stale, label: folder.id, present: false)
    }

    /// Mark-as-read is deferred: standing on a message only marks it read once
    /// the user has stayed on it for 3 seconds (cancelled if they move away).
    private var markReadTask: Task<Void, Never>?

    /// Schedule the selected message to be marked read after a 3-second dwell.
    /// Replaces any previously scheduled mark-read so quickly skimming messages
    /// doesn't mark them all read.
    func scheduleMarkRead(_ id: String) {
        markReadTask?.cancel()
        guard let header = messages.first(where: { $0.id == id }), !header.isRead else { return }
        markReadTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self else { return }
            // Only mark read if this is still the sole selected message.
            guard self.selection.count == 1, self.selection.first == id else { return }
            guard let header = self.messages.first(where: { $0.id == id }), !header.isRead else { return }
            await self.markRead([id], read: true)
        }
    }

    func openMessage(_ id: String) async {
        guard let provider = currentProvider else { return }
        scheduleMarkRead(id)
        backfillMessageId(id, provider: provider)
        // Paint the cached body instantly so the preview is immediate; only show the
        // loading spinner when there's nothing cached to display yet.
        let cached = store.cachedBody(id: id)
        if let cached {
            currentBody = cached
            isLoadingBody = false
            Task { await loadInviteContextIfNeeded(headerId: id, body: cached) }
        } else {
            isLoadingBody = true
        }
        // Offline (or a draft saved on this Mac): the cached copy is all there is.
        guard network.isOnline, !id.hasPrefix(MailStore.localDraftPrefix) else {
            isLoadingBody = false
            if currentBody?.headerId != id {
                currentBody = nil
                statusMessage = "This message hasn’t been downloaded yet. It will open when you’re back online."
            }
            return
        }
        defer { isLoadingBody = false }
        do {
            let body = try await provider.fetchBody(id: id)
            store.saveBody(body)
            noteFetchedBody(body)
            // Ignore a late network result if the user has moved to another message.
            if selection.count == 1, selection.first == id {
                currentBody = body
                // Already loaded from the cached copy unless the invite changed.
                if body.calendar != cached?.calendar {
                    await loadInviteContextIfNeeded(headerId: id, body: body)
                }
            }
        } catch {
            if currentBody == nil, !Self.isCancellation(error) { errorMessage = error.localizedDescription }
        }
        prefetchAdjacentBodies(around: id)
    }

    /// Rows cached before Message-IDs were stored have none, so their
    /// replied/forwarded tag can't be looked up: fetch the header once when such
    /// a message is opened. Only the Message-ID and marks are taken from it, so
    /// local changes still owed to the server aren't overwritten.
    private func backfillMessageId(_ id: String, provider: MailProvider) {
        guard network.isOnline, !id.hasPrefix(MailStore.localDraftPrefix),
              messages.first(where: { $0.id == id })?.rfcMessageId.isEmpty == true else { return }
        Task {
            guard let fresh = try? await provider.fetchHeaders(ids: [id]).first,
                  !fresh.rfcMessageId.isEmpty else { return }
            store.setRfcMessageId(fresh.rfcMessageId, forId: id)
            store.recordReplyMarks(from: [fresh])
            mutateLocal(ids: [id]) { $0.rfcMessageId = fresh.rfcMessageId }
        }
    }

    /// Network/task cancellations are benign — a superseded body fetch (e.g. the
    /// selection jumped to the next message right after a delete) or a torn-down
    /// view — so they must never surface as a "Something went wrong" alert.
    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }

    /// Bodies for which a background prefetch is already in flight (avoids
    /// duplicate fetches when navigating back and forth).
    private var prefetchingBodies: Set<String> = []

    /// Warms the on-disk body cache for the messages immediately above and below
    /// `id` so navigating to a neighbour (arrow keys or click) is instant.
    private func prefetchAdjacentBodies(around id: String) {
        guard let provider = currentProvider, network.isOnline else { return }
        let ids = displayedMessages.map(\.id)
        guard let idx = ids.firstIndex(of: id) else { return }
        let neighbours = [idx - 1, idx + 1].filter(ids.indices.contains).map { ids[$0] }
        for nid in neighbours where store.cachedBody(id: nid) == nil && !prefetchingBodies.contains(nid) {
            prefetchingBodies.insert(nid)
            Task {
                defer { prefetchingBodies.remove(nid) }
                if let body = try? await provider.fetchBody(id: nid) {
                    store.saveBody(body)
                    noteFetchedBody(body)
                }
            }
        }
    }

    /// Loads calendar context for an invitation body, or clears it otherwise.
    private func loadInviteContextIfNeeded(headerId: String, body: MessageBody) async {
        if let invite = body.calendar,
           invite.method == .request || invite.method == .cancel || invite.method == .counter {
            await loadInviteContext(headerId: headerId, invite: invite)
        } else if inviteContextHeaderId == headerId {
            inviteContextHeaderId = nil
            inviteDayEvents = []
        }
    }

    func openInWindow(_ id: String) {
        guard let header = messages.first(where: { $0.id == id }), let provider = currentProvider else { return }
        // A draft opens in the compose window so it can be edited and resent,
        // rather than in the read-only message window.
        if isDraft(header) {
            openDraftForEditing(header, provider: provider)
            return
        }
        modalHeader = header
        modalBody = store.cachedBody(id: id)
        messageWindows.open(vm: self)
        Task {
            do {
                let body = try await provider.fetchBody(id: id)
                modalBody = body
                store.saveBody(body)
                noteFetchedBody(body)
                await loadInviteContextIfNeeded(headerId: id, body: body)
            } catch {
                if modalBody == nil, !Self.isCancellation(error) { errorMessage = error.localizedDescription }
            }
            // Mark read only after the message has been open for 3 seconds.
            if !header.isRead {
                try? await Task.sleep(for: .seconds(3))
                if let header = messages.first(where: { $0.id == id }), !header.isRead {
                    try? await provider.setRead(ids: [id], read: true)
                    mutateLocal(ids: [id]) { $0.isRead = true }
                    store.updateRead(ids: [id], read: true)
                }
            }
        }
    }

    /// Whether the header is an editable draft (lives in its account's Drafts folder).
    private func isDraft(_ header: MessageHeader) -> Bool {
        guard let draftsId = foldersByAccount[header.accountId]?.first(where: { $0.kind == .drafts })?.id
        else { return false }
        return header.labelIds.contains(draftsId)
    }

    /// Opens a Drafts message in the compose window pre-filled with its recipients,
    /// subject, body, and attachments, reusing its server draft id so continuing the
    /// draft updates the same one (and sending removes it) instead of duplicating it.
    private func openDraftForEditing(_ header: MessageHeader, provider: MailProvider) {
        Task {
            let body = await ensureBody(for: header)
            let draftId = header.id.hasPrefix(MailStore.localDraftPrefix)
                ? nil : try? await provider.draftId(forMessageId: header.id)
            // Images embedded in the body are re-adopted inline by the editor, so
            // drop image-typed attachments here to avoid sending them twice; non-image
            // files (PDFs, etc.) are still carried as attachments.
            let files = (body?.attachments ?? []).filter { !$0.mimeType.lowercased().hasPrefix("image/") }
            // Seed recipients as bare addresses (like reply does): MIMEBuilder writes
            // the To/Cc headers verbatim, so an unquoted display name with a comma
            // would be misread as extra recipients.
            let request = ComposeRequest(
                kind: .draft,
                to: header.to.map(\.email).filter { !$0.isEmpty }.joined(separator: ", "),
                subject: header.subject,
                attachments: files
            )
            request.cc = (body?.cc ?? []).map(\.email).filter { !$0.isEmpty }.joined(separator: ", ")
            request.bodyHTML = body?.html ?? ""
            // A draft saved on this Mac is identified by its local key.
            request.draftId = header.id.hasPrefix(MailStore.localDraftPrefix) ? header.id : draftId
            request.draftMessageId = header.id
            composeWindows.open(request, vm: self)
        }
    }

    /// Opens a message for editing. Drafts get the true draft editor; any other
    /// message opens in an "Edit" compose window whose Save replaces it with an
    /// edited copy (see `saveEditedMessage`).
    func editMessage(_ id: String) {
        guard let header = messages.first(where: { $0.id == id }), let provider = currentProvider else { return }
        if isDraft(header) {
            openDraftForEditing(header, provider: provider)
            return
        }
        // Replacing a message requires inserting a raw copy into its folder, which
        // only Gmail supports (Graph's MIME POST can only create drafts). Block edit
        // on Outlook up front so the user doesn't lose their changes on a doomed save.
        if sessions.first(where: { $0.account.id == header.accountId })?.account.providerKind == .graph {
            statusMessage = "Editing messages isn’t supported for Outlook accounts."
            return
        }
        Task {
            let body = await ensureBody(for: header)
            let files = (body?.attachments ?? []).filter { !$0.mimeType.lowercased().hasPrefix("image/") }
            let request = ComposeRequest(
                kind: .edit,
                to: header.to.map(\.email).filter { !$0.isEmpty }.joined(separator: ", "),
                subject: header.subject,
                attachments: files
            )
            request.cc = (body?.cc ?? []).map(\.email).filter { !$0.isEmpty }.joined(separator: ", ")
            request.bodyHTML = body?.html ?? ""
            request.originalMessageId = header.id
            request.originalFrom = header.from.nameAndEmail
            request.originalDate = header.date
            request.originalFolderId = currentFolder?.id
            request.originalIsRead = header.isRead
            request.originalIsFlagged = header.isFlagged
            composeWindows.open(request, vm: self)
        }
    }

    /// Saves an edit by inserting a new copy of the message with the user's changes
    /// (preserving the original sender and date) into its folder, then deleting the
    /// original. Messages are immutable on the server, so this replace is the only
    /// way to "edit"; the original is removed only after the insert succeeds.
    func saveEditedMessage(_ request: ComposeRequest, html: String, attachments: [URL],
                           inlineImages: [ComposeInlineImage]) async {
        guard let provider = currentProvider, let originalId = request.originalMessageId else { return }
        let scoped = attachments.filter { $0.startAccessingSecurityScopedResource() }
        defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
        let mime = MIMEBuilder.buildHTML(
            from: request.originalFrom, to: request.to, cc: request.cc, subject: request.subject,
            html: html, attachments: attachments, inlineImages: inlineImages, date: request.originalDate
        )
        let folderId = request.originalFolderId ?? currentFolder?.id ?? "INBOX"
        do {
            let newId = try await provider.importRawMessage(mime, toFolderId: folderId, markUnread: !request.originalIsRead)
            // Re-apply the flag (insert only carries the folder + unread labels).
            if request.originalIsFlagged {
                try? await provider.setFlagged(ids: [newId], flagged: true)
            }
            // Trash (not permanent delete) so it works with Gmail's modify scope and
            // the pre-edit original stays recoverable in Trash.
            try await provider.trash(ids: [originalId])
            removeLocal(ids: [originalId])
            await reloadCurrentFolder()
            // Land back on the message that was just edited (it's a new message on
            // the server, so the old selection is gone) and bring it into view.
            if messages.contains(where: { $0.id == newId }) {
                selection = [newId]
                scrollToMessageId = newId
            }
        } catch {
            errorMessage = "Couldn’t save edits: \(error.localizedDescription)"
        }
    }

    func requestCustomSnooze(_ ids: [String]) {
        activeSheet = .customSnooze(ids)
    }

    /// Reloads the Drafts list after a compose window closes so its rows stay current.
    /// A draft save changes the underlying message (Gmail re-versions it on update,
    /// Graph deletes and recreates it), and the in-place merge can't drop the now-dead
    /// row — leaving a stale/duplicate entry that reopens to a deleted message. A full
    /// reload reconciles the list to the drafts that actually exist.
    func reloadDraftsAfterCompose() async {
        guard currentFolder?.kind == .drafts else { return }
        await loadMessages()
    }

    /// Gmail-only: re-authorize the current Google account for write access.
    /// `setupPassword` comes from the setup sheet's password box and can unlock
    /// the legacy built-in OAuth client.
    func signInForWriteAccess(setupPassword: String? = nil) async {
        guard !isSigningIn else { return }
        isSigningIn = true
        defer { isSigningIn = false }
        do {
            let override = setupPassword.flatMap(BuiltInGoogleClient.legacyClient(forSetupPassword:))
            try await OAuthService.shared.signIn(clientOverride: override)
            needsGoogleSetup = false
            googleSetupError = nil
            gmailWriteScope = (try? await GoogleAuth.shared.hasWriteScope) ?? false
            gmailFullScope = (try? await GoogleAuth.shared.hasFullMailScope) ?? false
            hasWriteScope = currentAccountCanWrite
            // New scopes may include contacts: sync them on the next pass.
            contactsSyncedAt = .distantPast
            contactsNoticeShown = false
            if gmailWriteScope {
                authMessage = "Signed in successfully. Write access (delete, move, snooze, send) is now enabled."
            } else {
                authMessage = "Signed in, but write scopes were not granted. Your organization may restrict modify/send for this app."
            }
            await reconcileGmailSessions()
        } catch {
            errorMessage = "Sign-in failed: \(error.localizedDescription)"
            // The setup sheet shows its own error label while it's up.
            if needsGoogleSetup { googleSetupError = errorMessage }
        }
    }

    /// Imports the Google OAuth credentials JSON picked in the setup sheet and
    /// stores it in the Keychain. A token.json connects immediately; a
    /// credentials.json continues into the interactive browser sign-in.
    func importGoogleCredentials(from url: URL) async {
        do {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            let data = try Data(contentsOf: url)
            let hadToken = try GoogleCredentialStore.importCredentials(data)
            await GoogleAuth.shared.invalidateCache()
            Self.removeLegacyTokenFile()
            googleSetupError = nil
            needsGoogleSetup = false
            if hadToken {
                gmailWriteScope = (try? await GoogleAuth.shared.hasWriteScope) ?? false
                gmailFullScope = (try? await GoogleAuth.shared.hasFullMailScope) ?? false
                hasWriteScope = currentAccountCanWrite
                await reconcileGmailSessions()
            } else {
                await signInForWriteAccess()
            }
        } catch {
            googleSetupError = error.localizedDescription
        }
    }

    /// Deletes the plaintext token.json older builds kept in Application
    /// Support — superseded by the Keychain, and a credential leak on disk.
    private static func removeLegacyTokenFile() {
        let url = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("newmail", isDirectory: true)
            .appendingPathComponent("token.json")
        try? FileManager.default.removeItem(at: url)
    }

    /// Whether any Google account has actually connected (its profile loaded at
    /// least once). Drives the sidebar's "Add Google Account" offer and the
    /// Settings wording ("Sign in…" vs "Sign in again…").
    var hasConnectedGoogleAccount: Bool {
        gmailSessions.contains { !$0.account.email.isEmpty }
    }

    /// Microsoft (Graph) sessions, for the Settings account rows.
    var graphSessions: [Session] { sessions.filter { $0.account.providerKind == .graph } }

    /// Whether any Microsoft account has connected — same role as
    /// `hasConnectedGoogleAccount` for the Settings wording.
    var hasConnectedMicrosoftAccount: Bool {
        graphSessions.contains { !$0.account.email.isEmpty }
    }

    /// Re-runs the Gmail side of `bootstrap` after an interactive sign-in: loads
    /// each session's profile and folders and clears the stale connection error
    /// from the failed attempt — so the fix takes effect without relaunching.
    private func reconcileGmailSessions() async {
        statusMessage = nil
        for session in gmailSessions {
            do {
                try await session.provider.loadProfile()
                updateAccountEmail(session.account.id, email: session.provider.accountEmail)
                try await loadFolders(for: session)
                startSnooze(for: session)
            } catch {
                statusMessage = "Couldn’t connect \(connectLabel(session)): \(error.localizedDescription)"
            }
        }
        // First successful connect: no folder was ever opened — open the inbox.
        if currentFolder == nil, let first = gmailSessions.first,
           let inbox = foldersByAccount[first.account.id]?.first(where: { $0.kind == .inbox }) {
            sidebarSelection = "acct:\(inbox.compositeId)"
            await selectFolder(inbox)
        } else {
            await reloadCurrentFolder()
        }
    }

    // MARK: - Search

    /// Called when the user clears the search field (the X button or Escape):
    /// empties the field, drops search mode, and reloads the folder's full
    /// message list. Restores the cached folder list synchronously so it reappears
    /// instantly, then refreshes from the server in the background.
    func clearSearch() async {
        searchTask?.cancel()
        searchTask = nil
        isSearching = false
        isSearchInProgress = false
        searchText = ""
        activeSearchQuery = nil
        searchResultSummary = nil
        nlProposedQuery = nil
        if let folder = currentFolder {
            messages = store.cachedHeaders(folderId: folder.id, accountId: folder.accountId)
            // Re-highlight the folder deselected when the search started. Setting
            // the same-folder selection re-enters selectFolder, which no-ops.
            if sidebarSelection == nil { sidebarSelection = "acct:\(folder.compositeId)" }
        }
        await loadMessages()
    }

    func runSearch() async {
        let text = searchText.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else {
            await clearSearch()
            return
        }
        // A newer query supersedes any search still in flight, so its late response
        // can't overwrite these results.
        searchTask?.cancel()
        let task = Task {
            let query = await autoRewrite(text)
            guard !Task.isCancelled else { return }
            await performSearch(query)
        }
        searchTask = task
        await task.value
    }

    /// Smart search on Enter: natural-language text is rewritten by Gemini into
    /// the provider's search operators, and the rewrite replaces the text in the
    /// field so it's visible (and editable) what ran. Text that already uses
    /// operators, a single word, no Gemini key, or being offline skips the
    /// rewrite, as does a failed rewrite — then the text runs as typed.
    private func autoRewrite(_ text: String) async -> String {
        let words = text.split(whereSeparator: \.isWhitespace)
        let hasOperator = words.contains { $0.contains(":") }
        guard GeminiConfig.isConfigured, network.isOnline, words.count >= 2, !hasOperator else { return text }
        isRewritingSearch = true
        defer { isRewritingSearch = false }
        let kind = sessions.first { $0.account.id == currentAccountId }?.account.providerKind ?? .gmail
        guard let rewritten = try? await NaturalSearchService.rewrite(text, dialect: .init(kind)),
              !Task.isCancelled else { return text }
        searchText = rewritten
        return rewritten
    }

    /// Rewrites the free text in the search field into the current provider's
    /// search operators via Gemini. The result lands in `nlProposedQuery` and is
    /// shown as an editable proposal — nothing runs until the user confirms it.
    func rewriteSearchQuery() async {
        let text = searchText.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, !isRewritingSearch else { return }
        guard GeminiConfig.isConfigured else {
            errorMessage = "Add a Gemini API key in Settings → AI to use natural-language search."
            return
        }
        isRewritingSearch = true
        defer { isRewritingSearch = false }
        let kind = sessions.first { $0.account.id == currentAccountId }?.account.providerKind ?? .gmail
        do {
            nlProposedQuery = try await NaturalSearchService.rewrite(text, dialect: .init(kind))
        } catch {
            errorMessage = "Couldn’t rewrite the search: \(error.localizedDescription)"
        }
    }

    /// Runs the (possibly user-edited) proposed operator query through the
    /// normal search path, replacing the natural-language text in the field.
    func runProposedSearch() async {
        guard let query = nlProposedQuery?.trimmingCharacters(in: .whitespaces),
              !query.isEmpty else { return }
        nlProposedQuery = nil
        searchText = query
        await runSearch()
    }

    private func performSearch(_ text: String) async {
        guard let provider = currentProvider else { return }
        isSearching = true
        // Deselect the folder row while showing results: search is its own mode,
        // and only a selection *change* re-fires the sidebar's onChange — so this
        // is what lets clicking the current folder exit search mode.
        sidebarSelection = nil
        searchResultSummary = nil
        let scope = searchScope
        // Mail saved on this Mac answers first (and is all there is offline);
        // the server's results are added when they arrive.
        let local = store.localSearch(text, accountId: currentAccountId ?? "",
                                      folderId: scope == .currentFolder ? (currentFolder?.id ?? "INBOX") : nil)
        messages = local
        nextPageToken = nil
        activeSearchQuery = text
        hydrateCalendarIds()
        guard network.isOnline else {
            searchResultSummary = local.isEmpty
                ? "No results in mail saved on this Mac"
                : "Found \(local.count) in mail saved on this Mac (offline)"
            return
        }
        isSearchInProgress = true
        defer { isSearchInProgress = false }
        do {
            let result: (headers: [MessageHeader], nextPageToken: String?)
            switch scope {
            case .currentFolder:
                let folderId = currentFolder?.id ?? "INBOX"
                result = try await provider.listMessages(folderId: folderId, query: text, pageToken: nil)
            case .allFolders:
                result = try await provider.search(query: text, pageToken: nil)
            }
            // A newer search (or a clear) started while this one was suspended at the
            // network await — discard this stale response rather than flash it on screen.
            guard !Task.isCancelled else { return }
            let serverIds = Set(result.headers.map(\.id))
            messages = result.headers + local.filter { !serverIds.contains($0.id) }
            nextPageToken = result.nextPageToken
            store.saveHeaders(result.headers)
            hydrateCalendarIds()
            if messages.isEmpty {
                searchResultSummary = "No results"
            } else {
                let more = result.nextPageToken != nil ? "+" : ""
                searchResultSummary = "Found \(messages.count)\(more) result(s)"
            }
        } catch {
            // A superseded search cancels the in-flight request, which surfaces as
            // either Task cancellation or a URLError(.cancelled); neither is a real
            // failure, so don't flash a "Something went wrong" alert.
            guard !Task.isCancelled, !Self.isCancellation(error) else { return }
            if NetworkMonitor.isConnectivityError(error) {
                searchResultSummary = "Found \(local.count) in mail saved on this Mac (server unreachable)"
                return
            }
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Actions

    func markRead(_ ids: [String], read: Bool) async {
        let ids = ids.filter { !$0.hasPrefix(MailStore.localDraftPrefix) }
        guard !ids.isEmpty else { return }
        guard let provider = currentProvider, let accountId = currentAccountId else {
            errorMessage = "No account is selected."
            return
        }
        let set = Set(ids)
        let changed = messages.filter { set.contains($0.id) && $0.isRead != read }.count
        mutateLocal(ids: ids) { $0.isRead = read }
        store.updateRead(ids: ids, read: read)
        adjustCurrentFolderCounts(total: 0, unread: read ? -changed : changed)
        do {
            try await submit(PendingActionQueue.make(.markRead, accountId: accountId, ids: ids, flag: read),
                             provider: provider)
        } catch {
            report(error)
        }
    }

    func toggleFlag(_ ids: [String]) async {
        let ids = ids.filter { !$0.hasPrefix(MailStore.localDraftPrefix) }
        guard !ids.isEmpty else { return }
        guard let provider = currentProvider, let accountId = currentAccountId else {
            errorMessage = "No account is selected."
            return
        }
        let shouldFlag = !(selectedAllFlagged(ids))
        mutateLocal(ids: ids) { $0.isFlagged = shouldFlag }
        store.updateFlag(ids: ids, flagged: shouldFlag)
        do {
            try await submit(PendingActionQueue.make(.flag, accountId: accountId, ids: ids, flag: shouldFlag),
                             provider: provider)
        } catch {
            report(error)
        }
    }

    func deleteMessages(_ ids: [String]) async {
        guard let provider = currentProvider, let accountId = currentAccountId else {
            errorMessage = "No account is selected."
            return
        }
        // Drafts saved on this Mac never reached the server: just drop them.
        let localDrafts = ids.filter { $0.hasPrefix(MailStore.localDraftPrefix) }
        for key in localDrafts { _ = takeLocalDraft(key) }
        let ids = ids.filter { !$0.hasPrefix(MailStore.localDraftPrefix) }
        guard !ids.isEmpty else { return }
        // Remove from the list right away so deletion feels instant, then trash on
        // the server in the background. `removeLocal` runs synchronously before the
        // first `await`, so the UI updates immediately; if the trash fails we put
        // the messages back and report the error.
        let removed = messages.filter { ids.contains($0.id) }
        let sourceFolderId = currentFolder?.id
        let sourceAccountId = currentAccountId
        removeLocal(ids: ids)
        // Tombstone right away so a refresh racing the server-side trash can't
        // resurrect the rows; a failure below removes the tombstones again.
        addTombstones(ids: ids, folderId: sourceFolderId)
        do {
            try await submit(PendingActionQueue.make(.trash, accountId: accountId, ids: ids), provider: provider)
            // Remember this delete so ⌘Z can put it back where it came from.
            if let sourceFolderId, let sourceAccountId {
                lastDeleted = (removed, sourceFolderId, sourceAccountId)
            }
        } catch {
            clearTombstones(ids: ids, folderId: sourceFolderId)
            restoreLocal(removed)
            errorMessage = "Couldn’t delete: \(error.localizedDescription)"
        }
    }

    /// The most recent delete, retained so ⌘Z can restore it to its source folder.
    private var lastDeleted: (headers: [MessageHeader], folderId: String, accountId: String)?

    /// ⌘Z: restores the most recently deleted messages to the folder they were
    /// deleted from, then forgets them (single-level undo).
    func undoLastDelete() async {
        guard let batch = lastDeleted,
              let session = sessions.first(where: { $0.account.id == batch.accountId }) else { return }
        lastDeleted = nil
        let ids = batch.headers.map(\.id)
        // Deleted offline and not sent yet: just forget the queued delete.
        if pendingQueue.cancelTrash(ids: ids, accountId: batch.accountId) {
            pendingActionCount = pendingQueue.count
            clearTombstones(ids: ids, folderId: batch.folderId)
            if currentAccountId == batch.accountId, currentFolder?.id == batch.folderId {
                restoreLocal(batch.headers)
            } else {
                store.saveHeaders(batch.headers)
            }
            return
        }
        do {
            try await submit(PendingActionQueue.make(.untrash, accountId: batch.accountId, ids: ids,
                                                     folderId: batch.folderId),
                             provider: session.provider)
            // Forget the delete's tombstones or the next refresh would hide the
            // restored messages again for the tombstones' lifetime — and grace the
            // restored ids so pruneStale doesn't drop them while the server listing
            // still lags behind the untrash.
            clearTombstones(ids: batch.headers.map(\.id), folderId: batch.folderId)
            addRestoreGraces(ids: batch.headers.map(\.id), folderId: batch.folderId)
            // Reappear instantly if that folder is still on screen. (For Graph the
            // restored copy has a fresh id, so these rows are cosmetic until the
            // next folder refresh reconciles them; Gmail keeps the same id.)
            if currentAccountId == batch.accountId, currentFolder?.id == batch.folderId {
                restoreLocal(batch.headers)
            }
            await refreshCurrentFolderCount()
        } catch {
            errorMessage = "Couldn’t undo delete: \(error.localizedDescription)"
        }
    }

    /// Removes redundant messages in the selected message's conversation: any earlier
    /// message whose content is quoted in full by the selected message (e.g. an
    /// intermediate reply still sitting in the folder) is trashed. Reports the count
    /// in the status bar and shows progress while it runs. Single-selection only.
    func cleanupConversation() async {
        guard selection.count == 1, let selectedId = selection.first,
              let selected = messages.first(where: { $0.id == selectedId }) else { return }
        isCleaningUp = true
        cleanupResult = nil
        cleanupProgress = "Cleanup started…"
        defer { isCleaningUp = false; cleanupProgress = nil }

        guard let selectedBody = await ensureBody(for: selected) else {
            setCleanupResult("Cleanup: couldn’t load the selected message.")
            return
        }
        let forms = canonicalForms(selectedBody)
        guard max(forms.plain.count, forms.html.count) >= 8 else {
            setCleanupResult("Cleanup: nothing to compare."); return
        }

        let toDelete = await redundantMessages(quotedBy: selected) { index, count in
            cleanupProgress = "Cleaning up… comparing \(index) of \(count)"
        }

        if toDelete.isEmpty {
            setCleanupResult("Cleanup: no redundant messages found.")
        } else {
            await deleteMessages(toDelete)
            let n = toDelete.count
            setCleanupResult("Cleanup: deleted \(n) message\(n == 1 ? "" : "s").")
        }
    }

    /// Runs the conversation cleanup across every message in the current folder: each
    /// message trashes the earlier same-thread messages it fully quotes. Posts a status
    /// line when the sweep starts and a summary when it finishes, with live progress in
    /// between. Deletions happen once at the end so the folder stays stable while walking.
    func cleanupFolder() async {
        guard !messages.isEmpty else { return }
        isCleaningUp = true
        cleanupResult = nil
        defer { isCleaningUp = false; cleanupProgress = nil }

        let folderName = currentFolder?.name ?? "folder"
        let all = messages
        cleanupProgress = "Cleaning up “\(folderName)”…"

        var deleted: Set<String> = []
        for (index, message) in all.enumerated() {
            cleanupProgress = "Cleaning up “\(folderName)”… message \(index + 1) of \(all.count)"
            if deleted.contains(message.id) { continue }
            let redundant = await redundantMessages(quotedBy: message, excluding: deleted)
            deleted.formUnion(redundant)
        }

        if deleted.isEmpty {
            setCleanupResult("Cleanup “\(folderName)”: no redundant messages found.")
        } else {
            await deleteMessages(Array(deleted))
            let n = deleted.count
            setCleanupResult("Cleanup “\(folderName)”: deleted \(n) message\(n == 1 ? "" : "s").")
        }
    }

    /// Returns the ids of earlier same-thread messages whose content is quoted in full by
    /// `selected` (and so are redundant). `excluded` are ids already slated for deletion —
    /// skipped as candidates. `progress` is called per comparison with (current, total).
    private func redundantMessages(quotedBy selected: MessageHeader,
                                   excluding excluded: Set<String> = [],
                                   progress: (Int, Int) -> Void = { _, _ in }) async -> [String] {
        guard let selectedBody = await ensureBody(for: selected) else { return [] }
        let target = canonicalForms(selectedBody)
        guard max(target.plain.count, target.html.count) >= 8 else { return [] }

        // An older message quoted in full by this one is redundant. Same thread, or —
        // for conversations the server split (ticket systems often break threading) —
        // the same subject once Re:/Fwd: prefixes are dropped.
        let subject = Self.normalizedSubject(selected.subject)
        let candidates = messages.filter {
            $0.id != selected.id && !excluded.contains($0.id)
                && ($0.threadId == selected.threadId
                    || (!subject.isEmpty && Self.normalizedSubject($0.subject) == subject))
                && $0.date <= selected.date
        }
        var toDelete: [String] = []
        for (index, cand) in candidates.enumerated() {
            progress(index + 1, candidates.count)
            guard let body = await ensureBody(for: cand) else { continue }
            let content = canonicalForms(body)
            // The plain-text and HTML parts of a message are rendered independently by
            // senders and drift apart (e.g. Zendesk bolds with ** in one and <b> in the
            // other), so containment in either representation counts.
            let plainHit = content.plain.count >= 8 && content.plain.count <= target.plain.count
                && target.plain.contains(content.plain)
            let htmlHit = content.html.count >= 8 && content.html.count <= target.html.count
                && target.html.contains(content.html)
            if plainHit || htmlHit { toDelete.append(cand.id) }
        }
        return toDelete
    }

    /// Subject with leading Re:/Fwd:/Fw: prefixes dropped and lowercased, so replies in
    /// a server-split conversation still compare as the same one.
    private static func normalizedSubject(_ subject: String) -> String {
        var s = subject.trimmingCharacters(in: .whitespaces)
        while let prefix = ["re:", "fwd:", "fw:"].first(where: { s.lowercased().hasPrefix($0) }) {
            s = String(s.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        return s.lowercased()
    }

    /// Shows a cleanup result in the status bar, auto-clearing after a few seconds.
    private func setCleanupResult(_ message: String) {
        cleanupResult = message
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            if self?.cleanupResult == message { self?.cleanupResult = nil }
        }
    }

    /// The plain-text and HTML parts of a body, each normalized for containment checks.
    private func canonicalForms(_ body: MessageBody) -> (plain: String, html: String) {
        (canonicalContent(body.plainText), canonicalContent(Self.stripHTML(body.html)))
    }

    /// Normalizes text to a comparable token stream: strips quote markers, markdown
    /// emphasis (* and #), separator runs of dashes and URLs, collapses whitespace, and
    /// lowercases — so a quoted copy matches the original regardless of re-wrapping or
    /// the sender re-rendering emphasis and links.
    private func canonicalContent(_ text: String) -> String {
        text
            .replacingOccurrences(of: ">", with: " ")
            .replacingOccurrences(of: "*", with: "")
            .replacingOccurrences(of: "#", with: "")
            .lowercased()
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { token in
                guard !token.isEmpty, !token.allSatisfy({ $0 == "-" }) else { return false }
                let bare = token.hasPrefix("<") ? String(token.dropFirst()) : token
                return !bare.hasPrefix("http://") && !bare.hasPrefix("https://")
                    && !bare.hasPrefix("www.")
            }
            .joined(separator: " ")
    }

    /// Crude tag strip for bodies with no plain-text part (drops style/script blocks
    /// first so their contents don't leak into the comparison).
    private static func stripHTML(_ html: String) -> String {
        html.replacingOccurrences(of: "<style[^>]*>[\\s\\S]*?</style>", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "<script[^>]*>[\\s\\S]*?</script>", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
    }

    func archiveMessages(_ ids: [String]) async {
        let target = currentFolders.first { $0.kind == .archive }?.id
        await moveLocally(ids, kind: .archive, toFolderId: target, removeFromList: currentFolder?.kind == .inbox)
    }

    /// Junk-folder action: removes the messages from Spam and files them in the Inbox.
    func markNotSpam(_ ids: [String]) async {
        let inbox = currentFolders.first { $0.kind == .inbox }?.id
        await moveLocally(ids, kind: .notSpam, toFolderId: inbox, removeFromList: true)
    }

    /// Shared path of archive / not-spam: updates the list and cache at once,
    /// then sends (or queues) the action; a refusal puts the rows back.
    private func moveLocally(_ ids: [String], kind: PendingActionQueue.Kind, toFolderId: String?,
                             removeFromList: Bool) async {
        guard let provider = currentProvider, let accountId = currentAccountId else {
            errorMessage = "No account is selected."
            return
        }
        let moved = messages.filter { ids.contains($0.id) }
        let fromFolderId = currentFolder?.id
        if removeFromList {
            removeLocal(ids: ids, keepingCacheAs: provider.syncsPerFolder ? nil : toFolderId, from: fromFolderId)
            addTombstones(ids: ids, folderId: fromFolderId)
        }
        do {
            try await submit(PendingActionQueue.make(kind, accountId: accountId, ids: ids), provider: provider)
        } catch {
            if removeFromList {
                clearTombstones(ids: ids, folderId: fromFolderId)
                restoreLocal(moved)
            }
            report(error)
        }
    }

    // MARK: - Learned move targets

    /// Remembers, per sender, the last folder their mail was moved to, so the
    /// Move picker and menus can offer it first. Trash, Junk and Inbox aren't
    /// filing decisions and are not learned.
    private func learnMoveTarget(_ ids: [String], to folder: MailFolder) {
        guard ![.inbox, .trash, .junk].contains(folder.kind) else { return }
        let set = Set(ids)
        let senders = Set(messages.filter { set.contains($0.id) }.compactMap(MoveTargetMemory.key(for:)))
        MoveTargetMemory.record(senders: senders, folderId: folder.compositeId)
    }

    /// The learned folder for the messages being moved: the one folder all of
    /// their senders were last filed to. Nil when nothing is learned or the
    /// senders disagree.
    func learnedMoveTarget(for ids: [String]) -> String? {
        let set = Set(ids)
        let targets = Set(messages.filter { set.contains($0.id) }
            .compactMap(MoveTargetMemory.key(for:))
            .compactMap(MoveTargetMemory.folderId(for:)))
        return targets.count == 1 ? targets.first : nil
    }

    /// The learned target for `ids` as a folder of any signed-in account.
    func learnedMoveFolder(for ids: [String]) -> MailFolder? {
        guard let learned = learnedMoveTarget(for: ids) else { return nil }
        return foldersByAccount.values.lazy.flatMap { $0 }.first { $0.compositeId == learned }
    }

    /// `folders` with the learned target for `ids` (if among them) moved to the front.
    func orderedMoveTargets(_ folders: [MailFolder], for ids: [String]) -> [MailFolder] {
        guard let learned = learnedMoveTarget(for: ids),
              let index = folders.firstIndex(where: { $0.compositeId == learned }) else { return folders }
        var ordered = folders
        ordered.insert(ordered.remove(at: index), at: 0)
        return ordered
    }

    func move(_ ids: [String], to folder: MailFolder) async {
        // Moving into the folder that's already open is a no-op (and Gmail
        // rejects add+remove of the same label with a 400).
        guard folder.compositeId != currentFolder?.compositeId else { return }
        learnMoveTarget(ids, to: folder)
        guard let provider = currentProvider else {
            errorMessage = "No account is selected."
            return
        }
        // Remove from the list right away so the move feels instant, then move on
        // the server in the background. `removeLocal` runs synchronously before the
        // first `await`, so the UI updates immediately; if the move fails we put the
        // messages back and report the error.
        let removed = messages.filter { ids.contains($0.id) }
        let fromFolderId = currentFolder?.id
        removeLocal(ids: ids, keepingCacheAs: provider.syncsPerFolder ? nil : folder.id, from: fromFolderId)
        addTombstones(ids: ids, folderId: fromFolderId)
        do {
            try await submit(PendingActionQueue.make(.move, accountId: folder.accountId, ids: ids,
                                                     folderId: folder.id, fromFolderId: fromFolderId ?? ""),
                             provider: provider)
        } catch {
            clearTombstones(ids: ids, folderId: fromFolderId)
            restoreLocal(removed)
            errorMessage = "Couldn’t move: \(error.localizedDescription)"
        }
    }

    /// Moves messages between an Outlook and a Gmail account (either direction):
    /// exports each message's original MIME, re-creates it as a real message in the
    /// destination, then removes the source copy — purged outright where the account
    /// allows it, trashed otherwise. The removal only runs after the import succeeds,
    /// so a failure never loses mail; on the first failure we stop and leave
    /// already-moved messages moved.
    func moveAcrossAccounts(_ ids: [String], to folder: MailFolder) async {
        guard network.isOnline else {
            statusMessage = "Moving mail to another account needs a connection."
            return
        }
        guard let source = sessions.first(where: { $0.account.id == currentAccountId }),
              let dest = sessions.first(where: { $0.account.id == folder.accountId }) else { return }
        learnMoveTarget(ids, to: folder)
        // Importing into Gmail needs write scope; prompt for it rather than 403-ing.
        if dest.account.providerKind == .gmail, !gmailWriteScope {
            statusMessage = "Grant Gmail write access to move messages into Gmail."
            await signInForWriteAccess()
            guard gmailWriteScope else { return }
        }
        // Purging the Gmail copy needs the full-mailbox scope. Without it the move
        // still runs — the source is trashed instead (Gmail empties it after 30
        // days). No prompt: a Workspace org that hasn't approved this OAuth client
        // blocks the re-consent outright, so asking would only be a dead end.
        let purgesSource = source.account.providerKind != .gmail || gmailFullScope
        let batch = messages.filter { ids.contains($0.id) }
        // Remove from the list right away so the move feels instant, then export,
        // import, and delete each message on the server in the background. The source
        // copy is only deleted after its import succeeds, so a failure never loses
        // mail; any message that didn't make it over is put back in the list.
        removeLocal(ids: batch.map(\.id))
        var moved = 0
        for (index, header) in batch.enumerated() {
            do {
                let raw = try await source.provider.exportRawMessage(id: header.id)
                _ = try await dest.provider.importRawMessage(raw, toFolderId: folder.id, markUnread: !header.isRead)
                if purgesSource {
                    try await source.provider.permanentlyDelete(ids: [header.id])
                } else {
                    try await source.provider.trash(ids: [header.id])
                }
                addTombstones(ids: [header.id], folderId: currentFolder?.id)
                moved += 1
            } catch {
                // Put back this message and any not yet processed, then stop.
                restoreLocal(Array(batch[index...]))
                errorMessage = "Couldn’t move “\(header.subject)”: \(error.localizedDescription)"
                break
            }
        }
        if moved > 0 {
            let name = dest.account.displayName.isEmpty ? dest.account.email : dest.account.displayName
            let note = purgesSource ? "" : " Source copies are in Gmail’s Trash."
            setNotice("Moved \(moved) message\(moved == 1 ? "" : "s") to \(name).\(note)")
        }
    }

    func snoozeMessages(_ ids: [String], until wake: Date) async {
        guard network.isOnline else {
            statusMessage = "Snoozing needs a connection."
            return
        }
        guard let accountId = currentAccountId, let service = snoozeServices[accountId] else { return }
        let headers = messages.filter { ids.contains($0.id) }
        let from = currentFolder?.id ?? "INBOX"
        // Drop the rows first so the snooze registers instantly, then do the folder
        // work (ensure "Snoozed", move, record wake times) in the background. A
        // failure puts the messages back and reports the error.
        removeLocal(ids: ids)
        addTombstones(ids: ids, folderId: from)
        Task {
            do {
                try await service.snooze(ids: ids, headers: headers, until: wake, fromFolderId: from)
            } catch {
                clearTombstones(ids: ids, folderId: from)
                restoreLocal(headers)
                errorMessage = "Couldn’t snooze: \(error.localizedDescription)"
            }
        }
    }

    func unsnoozeMessages(_ ids: [String]) async {
        guard let accountId = currentAccountId, let service = snoozeServices[accountId] else { return }
        await perform {
            try await service.unsnooze(ids: ids)
        }
        removeLocal(ids: ids)
        addTombstones(ids: ids, folderId: currentFolder?.id)
    }

    /// Wake time for a snoozed message (drives the "Snoozed Until" column).
    func snoozedUntil(_ messageId: String) -> Date? {
        guard let accountId = currentAccountId else { return nil }
        return snoozeServices[accountId]?.wakeDate(forMessageId: messageId)
    }

    func sync() async {
        statusMessage = nil
        await runSync()
        await reloadCurrentFolder()
    }

    // MARK: - Newsletter digest

    /// Generates the on-demand Hebrew digest: every newsletter-category message
    /// (all Gmail accounts) no previous digest has covered, deduplicated and
    /// summarized by Gemini, delivered as a real Inbox message that is then
    /// selected in the list. Progress shows in the status bar (same slot as cleanup).
    func generateDigest() async {
        guard !isGeneratingDigest else { return }
        guard GeminiConfig.isConfigured else {
            setDigestResult("Digest: add Resources/gemini.json to enable Gemini.")
            return
        }
        // Deliver into the same Gmail account that receives RSS feeds.
        let gmail = gmailSessions
        let chosenId = UserDefaults.standard.string(forKey: "feedAccountId")
        guard let dest = gmail.first(where: { $0.account.id == chosenId }) ?? gmail.first else {
            setDigestResult("Digest: a Gmail account is required.")
            return
        }
        isGeneratingDigest = true
        digestResult = nil
        digestProgress = "Digest: collecting newsletter mail…"
        defer { isGeneratingDigest = false; digestProgress = nil }

        var accounts: [DigestService.SourceAccount] = []
        for session in gmail {
            if let labelId = await newsletterLabelId(accountId: session.account.id) {
                accounts.append(.init(accountId: session.account.id,
                                      provider: session.provider, labelId: labelId))
            }
        }
        guard !accounts.isEmpty else {
            setDigestResult("Digest: no newsletter category yet — mark some mail as newsletter first.")
            return
        }

        let service = DigestService(store: store, context: feedContext)
        do {
            guard let result = try await service.generate(
                accounts: accounts,
                destination: dest.provider,
                progress: { [weak self] phase in self?.digestProgress = phase }
            ) else {
                setDigestResult("Digest: nothing new since the last digest.")
                return
            }
            applyArchivedDigestSources(result.archived)
            if let sendError = result.sendError {
                setDigestResult("Digest ready, but sending it to the extra recipients failed: \(sendError)")
            } else {
                setDigestResult("Digest ready — \(result.sourceCount) item\(result.sourceCount == 1 ? "" : "s") covered.")
            }
            await focusDigestMessage(result.digestId, accountId: dest.account.id)
        } catch {
            setDigestResult("Digest failed: \(error.localizedDescription)")
        }
    }

    /// Shows a digest result in the status bar, auto-clearing after a few seconds.
    /// Shows `message` as a status-bar notice for a few seconds. It replaces any
    /// standing problem message, as the success it reports used to.
    func setNotice(_ message: String) {
        statusMessage = nil
        noticeMessage = message
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            if self?.noticeMessage == message { self?.noticeMessage = nil }
        }
    }

    private func setDigestResult(_ message: String) {
        digestResult = message
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            if self?.digestResult == message { self?.digestResult = nil }
        }
    }

    /// Opens the delivering account's Inbox and selects the fresh digest message.
    private func focusDigestMessage(_ id: String, accountId: String) async {
        // The digest itself isn't newsletter-labeled, so "Pending" would hide
        // the row we're about to select. Every other filter shows it.
        if newsletterFilter == .pending { newsletterFilter = .focused }
        if let inbox = foldersByAccount[accountId]?.first(where: { $0.kind == .inbox }) {
            sidebarSelection = "acct:\(inbox.compositeId)"
            await selectFolder(inbox)
            if !messages.contains(where: { $0.id == id }) {
                await refreshMessages()
            }
        }
        guard messages.contains(where: { $0.id == id }) else { return }
        selection = [id]
        await openMessage(id)
    }

    /// Number of source messages behind a digest message, or nil when the header
    /// isn't a digest — drives the reading pane's "Delete source mails" button.
    func digestSourceCount(for header: MessageHeader) -> Int? {
        guard header.from.email == DigestService.fromAddress else { return nil }
        let count = digestRecord(for: header.id)?.sources.count ?? 0
        return count > 0 ? count : nil
    }

    /// Mirrors the digest's best-effort source archiving into the local cache,
    /// the same way `deleteDigestSources` mirrors a trash — the messages have
    /// left the Inbox on the server, so the list must stop showing them.
    private func applyArchivedDigestSources(_ archived: [String: [String]]) {
        for (accountId, ids) in archived where !ids.isEmpty {
            let inboxId = foldersByAccount[accountId]?.first { $0.kind == .inbox }?.id
            addTombstones(ids: ids, folderId: inboxId)
            if currentAccountId == accountId {
                removeLocal(ids: ids)
            } else {
                store.deleteMessages(ids: ids)
            }
        }
    }

    /// Trashes every message the digest covered, via each message's own account,
    /// then forgets the ones that are gone — so the button's count reflects what
    /// is actually left and disappears once nothing is. Without that, a
    /// successful purge left the button showing its original count, and clicking
    /// it again silently re-trashed already-trashed mail: it read as broken.
    func deleteDigestSources(for header: MessageHeader) async {
        guard deletingDigestSourcesId == nil, let record = digestRecord(for: header.id) else { return }
        deletingDigestSourcesId = header.id
        defer { deletingDigestSourcesId = nil }
        var byAccount: [String: [String]] = [:]
        for source in record.sources {
            byAccount[source.accountId, default: []].append(source.messageId)
        }
        var deleted = 0
        var remaining: [(accountId: String, messageId: String)] = []
        var failure: String?
        for (accountId, ids) in byAccount {
            guard let session = sessions.first(where: { $0.account.id == accountId }) else {
                // Keep them: a signed-out account may come back.
                remaining.append(contentsOf: ids.map { (accountId, $0) })
                failure = failure ?? "one of the accounts isn’t signed in"
                continue
            }
            do {
                try await session.provider.trash(ids: ids)
                deleted += ids.count
                let inboxId = foldersByAccount[accountId]?.first { $0.kind == .inbox }?.id
                addTombstones(ids: ids, folderId: inboxId)
                if currentAccountId == accountId {
                    removeLocal(ids: ids)
                } else {
                    store.deleteMessages(ids: ids)
                }
            } catch {
                remaining.append(contentsOf: ids.map { (accountId, $0) })
                failure = failure ?? error.localizedDescription
            }
        }
        record.sourcesRaw = remaining
            .map { "\($0.accountId)\u{1}\($0.messageId)" }
            .joined(separator: ",")
        try? feedContext.save()

        if let failure {
            errorMessage = "Couldn’t delete every digest source: \(failure)"
        }
        // The sources are usually already archived out of the Inbox by the time
        // this runs, so nothing visibly moves — say what happened explicitly.
        setDigestResult(deleted == 0
            ? "No digest sources were deleted."
            : "Moved \(deleted) digest source message\(deleted == 1 ? "" : "s") to Trash.")
    }

    /// Number of digests remembered in the ledger (drives the Settings button).
    var digestLedgerCount: Int {
        (try? feedContext.fetchCount(FetchDescriptor<DigestRecord>())) ?? 0
    }

    /// Forgets every generated digest, so the next digest covers all
    /// newsletter-category mail again — including already-digested items.
    /// (Old digest messages lose their "Delete source mails" button.)
    func clearDigestLedger() {
        for record in (try? feedContext.fetch(FetchDescriptor<DigestRecord>())) ?? [] {
            feedContext.delete(record)
        }
        try? feedContext.save()
        setDigestResult("Digest history cleared — the next digest covers everything.")
    }

    /// Number of stories the cross-day ledger remembers (drives the Settings button).
    var storyLedgerCount: Int {
        (try? feedContext.fetchCount(FetchDescriptor<StoryRecord>())) ?? 0
    }

    /// Forgets every remembered story, so the next digest treats everything as
    /// new again instead of reporting only what changed.
    func clearStoryLedger() {
        for record in (try? feedContext.fetch(FetchDescriptor<StoryRecord>())) ?? [] {
            feedContext.delete(record)
        }
        try? feedContext.save()
        setDigestResult("Story memory cleared — the next digest reports everything as new.")
    }

    private func digestRecord(for digestMessageId: String) -> DigestRecord? {
        (try? feedContext.fetch(
            FetchDescriptor<DigestRecord>(
                predicate: #Predicate { $0.digestMessageId == digestMessageId }
            )
        ))?.first
    }

    // MARK: - Compose

    /// Ranked address suggestions for the compose To/Cc autocomplete and the body's
    /// `@mention` popup.
    func contactSuggestions(_ query: String, limit: Int = 6) -> [MailAddress] {
        contactStore.suggestions(matching: query, limit: limit)
    }

    /// Seeds the address book from everything already in the message cache, so the
    /// autocomplete knows the people you've corresponded with rather than only those
    /// seen since the feature landed. Runs once — recording is what counts uses, so
    /// repeating it every launch would inflate the ranking.
    private func backfillContacts() {
        let key = "contactsBackfillVersion"
        guard UserDefaults.standard.integer(forKey: key) < 1 else { return }
        contactStore.record(store.allCachedAddresses())
        UserDefaults.standard.set(1, forKey: key)
    }

    func startNewMail() {
        composeWindows.open(ComposeRequest(kind: .new), vm: self)
    }

    /// Opens a new compose addressed to the current account's own address, with
    /// focus in Subject. `flagged` pre-sets "send flagged" (Mail Me Work).
    func startMailMe(flagged: Bool = false) {
        let request = ComposeRequest(kind: .new, to: composeSession(nil)?.account.email ?? "")
        request.startsInSubject = true
        request.startsFlagged = flagged
        composeWindows.open(request, vm: self)
    }

    /// Opens a fresh compose window addressed to a single recipient (used by the
    /// reading pane's recipient chips).
    func startNewMail(to address: String) {
        composeWindows.open(ComposeRequest(kind: .new, to: address), vm: self)
    }

    /// Handles a `mailto:` URL (e.g. the app is the default mail client and the
    /// user clicked a mail link) by opening a compose window pre-filled from the
    /// URL's recipient and `subject`/`cc`/`body` query parameters.
    func handleMailto(_ url: URL) {
        guard url.scheme?.lowercased() == "mailto" else { return }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        // The recipient list is the URL's opaque body (everything before `?`);
        // `.path` and query-item values are already percent-decoded.
        let to = components?.path ?? ""
        let items = components?.queryItems ?? []
        func value(_ name: String) -> String {
            items.first { $0.name.lowercased() == name }?.value ?? ""
        }
        let request = ComposeRequest(kind: .new, to: to, subject: value("subject"))
        request.cc = value("cc")
        request.body = value("body")
        composeWindows.open(request, vm: self)
    }

    /// Picks up image/PDF files the Share extension staged in the shared App Group
    /// container and opens a new compose with them attached. Each staged batch becomes
    /// one compose. Safe to call repeatedly (processed batches are removed), so it runs
    /// both on the `newmail://share` wake-up and whenever the app becomes active.
    func openSharedAttachments() {
        let fm = FileManager.default
        guard let inbox = fm.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupID)?
            .appendingPathComponent("SharedInbox", isDirectory: true),
              let batches = try? fm.contentsOfDirectory(at: inbox, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return
        }
        var openedAny = false
        for batch in batches {
            guard (try? batch.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  let files = try? fm.contentsOfDirectory(at: batch, includingPropertiesForKeys: nil),
                  !files.isEmpty else {
                try? fm.removeItem(at: batch)
                continue
            }
            // Copy out of the shared container into our temp dir so the compose's URLs
            // survive once we delete the staged batch.
            let dest = fm.temporaryDirectory.appendingPathComponent("shared-\(UUID().uuidString)", isDirectory: true)
            try? fm.createDirectory(at: dest, withIntermediateDirectories: true)
            var local: [URL] = []
            for file in files {
                let dst = dest.appendingPathComponent(file.lastPathComponent)
                if (try? fm.copyItem(at: file, to: dst)) != nil { local.append(dst) }
            }
            try? fm.removeItem(at: batch)
            if !local.isEmpty {
                composeWindows.open(ComposeRequest(kind: .new, localAttachments: local), vm: self)
                openedAny = true
            }
        }
        guard openedAny else { return }
        NSApp.activate(ignoringOtherApps: true)
        for window in NSApp.windows where !(window is FloatingPanel) && window.canBecomeMain {
            window.makeKeyAndOrderFront(nil)
            break
        }
    }

    /// Opens a new compose with the given files attached — used by Finder's "Open With"
    /// (the app is registered as a handler for images and PDFs). Files are copied into a
    /// temp dir (under security-scoped access) so the compose's URLs stay valid.
    func openCompose(withFiles urls: [URL]) {
        let fm = FileManager.default
        let dest = fm.temporaryDirectory.appendingPathComponent("opened-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: dest, withIntermediateDirectories: true)
        var local: [URL] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            let dst = dest.appendingPathComponent(url.lastPathComponent)
            if (try? fm.copyItem(at: url, to: dst)) != nil { local.append(dst) }
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        guard !local.isEmpty else { return }
        // `composeWindows.open` already brings the new compose to the front and
        // activates the app — don't raise the main window afterwards or it would
        // cover the compose.
        composeWindows.open(ComposeRequest(kind: .new, localAttachments: local), vm: self)
    }

    func startReply(all: Bool) {
        guard let header = selectedHeaders.first else { return }
        Task {
            let body = await ensureBody(for: header)
            openReplyCompose(header: header, body: body, all: all)
        }
    }

    func startForward() {
        guard let header = selectedHeaders.first else { return }
        Task {
            let body = await ensureBody(for: header)
            openForwardCompose(header: header, body: body)
        }
    }

    /// Reply from a new-mail popup: the same full compose as the reading pane's
    /// Reply, quoting the body fetched via the account that received the message.
    /// Closes the popup — the interaction continues in the compose window.
    func startReply(_ note: MailNotification, all: Bool) {
        dismissNotification(note.id)
        Task {
            let body = await notificationBody(note)
            openReplyCompose(header: note.header, body: body, all: all)
        }
    }

    /// Forward from a new-mail popup; see `startReply(_:all:)`.
    func startForward(_ note: MailNotification) {
        dismissNotification(note.id)
        Task {
            let body = await notificationBody(note)
            openForwardCompose(header: note.header, body: body)
        }
    }

    private func openReplyCompose(header: MessageHeader, body: MessageBody?, all: Bool) {
        let quoted = """
        <br><br>
        <p>On \(header.date.mailFullString), \(escape(header.from.display)) &lt;\(escape(header.from.email))&gt; wrote:</p>
        <blockquote style="margin:0 0 0 8px;padding-left:10px;border-left:2px solid #ccc">
        \(quotedBody(body, fallbackSnippet: header.snippet))
        </blockquote>
        """
        // Reply All answers everyone the original went to: the sender plus the other
        // To recipients, with the original Cc list carried over as Cc. Your own
        // addresses are dropped so you don't mail yourself a copy.
        var to = [header.from.email]
        var cc: [String] = []
        if all {
            let mine = Set(sessions.map { $0.account.email.lowercased() })
            var seen = Set([header.from.email.lowercased()])
            func keep(_ addresses: [MailAddress]) -> [String] {
                addresses.map(\.email).filter { email in
                    let key = email.lowercased()
                    guard !key.isEmpty, !mine.contains(key), seen.insert(key).inserted else { return false }
                    return true
                }
            }
            to += keep(header.to)
            cc = keep(body?.cc ?? [])
        }
        let request = ComposeRequest(
            kind: all ? .replyAll : .reply,
            to: to.filter { !$0.isEmpty }.joined(separator: ", "),
            subject: header.subject.hasPrefix("Re:") ? header.subject : "Re: \(header.subject)",
            quotedHTML: quoted
        )
        request.cc = cc.joined(separator: ", ")
        request.replyContext = ReplyContext(header: header, state: .replied)
        composeWindows.open(request, vm: self)
    }

    private func openForwardCompose(header: MessageHeader, body: MessageBody?) {
        let forwardHeader = """
        <p>---------- Forwarded message ----------<br>
        From: \(escape(header.from.display)) &lt;\(escape(header.from.email))&gt;<br>
        Date: \(header.date.mailFullString)<br>
        Subject: \(escape(header.subject))</p>
        """
        let request = ComposeRequest(
            kind: .forward,
            subject: header.subject.hasPrefix("Fwd:") ? header.subject : "Fwd: \(header.subject)",
            quotedHTML: forwardHeader + quotedBody(body, fallbackSnippet: header.snippet),
            attachments: body?.attachments ?? []
        )
        request.replyContext = ReplyContext(header: header, state: .forwarded)
        composeWindows.open(request, vm: self)
    }

    /// Returns the message body for quoting/forwarding: the open preview, then the
    /// disk cache, then a fresh fetch — so reply/forward include the full original
    /// even when the message wasn't the one being previewed.
    private func ensureBody(for header: MessageHeader) async -> MessageBody? {
        if let body = bodyFor(header) { return body }
        if let cached = store.cachedBody(id: header.id) { return cached }
        guard let provider = currentProvider, network.isOnline else { return nil }
        if let body = try? await provider.fetchBody(id: header.id) {
            store.saveBody(body)
            noteFetchedBody(body)
            return body
        }
        return nil
    }

    /// The original content to quote: HTML when present, else plain text, else the
    /// list snippet as a last resort. The HTML is carried through verbatim (only the
    /// `<body>` fragment is taken so it nests cleanly), preserving the original
    /// formatting — including inline images, which `fetchBody` has already embedded.
    private func quotedBody(_ body: MessageBody?, fallbackSnippet snippet: String) -> String {
        if let html = body?.html, !html.isEmpty { return PlainTextHTML.bodyFragment(html) }
        if let text = body?.plainText, !text.isEmpty {
            return "<p>\(escape(text).replacingOccurrences(of: "\n", with: "<br>"))</p>"
        }
        return "<p>\(escape(snippet))</p>"
    }

    private func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
    }

    /// Opens every http(s) link in the message body in the default browser.
    /// Backs the "Open All Links" context-menu action; fetches the body if it
    /// isn't already loaded.
    func openAllLinks(in id: String) {
        guard let header = messages.first(where: { $0.id == id }) else { return }
        Task {
            guard let body = await ensureBody(for: header) else { return }
            for url in PlainTextHTML.extractLinks(html: body.html, plainText: body.plainText) {
                NSWorkspace.shared.open(url)
            }
        }
    }

    private func bodyFor(_ header: MessageHeader) -> MessageBody? {
        if currentBody?.headerId == header.id { return currentBody }
        if modalBody?.headerId == header.id { return modalBody }
        return nil
    }

    func sendComposed(from accountId: String?, to: String, cc: String, subject: String, html: String, attachments: [URL], inlineImages: [ComposeInlineImage] = [], draftId: String? = nil, draftMessageId: String? = nil, flagged: Bool = false, reply: ReplyContext? = nil) async {
        // Remember who we send to so they autocomplete next time.
        contactStore.record(MailAddress.parseList(to) + MailAddress.parseList(cc))
        guard let session = composeSession(accountId) else {
            errorMessage = "No account is selected."
            return
        }
        let provider = session.provider
        let scoped = attachments.filter { $0.startAccessingSecurityScopedResource() }
        defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
        let mime = MIMEBuilder.buildHTML(
            from: session.account.email, to: to, cc: cc, subject: subject, html: html,
            attachments: attachments, inlineImages: inlineImages, inReplyTo: reply?.rfcMessageId
        )
        // Offline there's no outbox: the message is kept as a draft to send by hand.
        guard network.isOnline else {
            saveOfflineDraft(mime: mime, session: session, to: to, cc: cc, subject: subject,
                             html: html, draftId: draftId)
            statusMessage = "You’re offline. The message was saved to Drafts. Send it when you’re back online."
            return
        }
        do {
            // The thread id only means something in the original's own mailbox.
            let threadId = reply?.accountId == session.account.id ? reply?.threadId : nil
            try await provider.send(rawMIME: mime, flagged: flagged, threadId: threadId)
        } catch {
            if NetworkMonitor.isConnectivityError(error) {
                saveOfflineDraft(mime: mime, session: session, to: to, cc: cc, subject: subject,
                                 html: html, draftId: draftId)
                statusMessage = "Couldn’t reach the server. The message was saved to Drafts. Send it when you’re back online."
            } else {
                errorMessage = error.localizedDescription
            }
            return
        }
        if let reply { recordReplySent(reply) }
        // Only drop the saved draft once the send actually succeeds.
        await discardSentDraft(id: draftId, messageId: draftMessageId, session: session)
    }

    // MARK: Local (offline) drafts

    /// Keeps a message as a draft on this Mac: queued to be saved to the
    /// server's Drafts when the connection is back, and shown in Drafts until
    /// then. `draftId` is the compose window's current draft — a server draft
    /// (which the local one will replace) or an earlier local draft (updated in
    /// place). Returns the local draft's key.
    @discardableResult
    private func saveOfflineDraft(mime: Data, session: Session, to: String, cc: String, subject: String,
                                  html: String, draftId: String?) -> String {
        let accountId = session.account.id
        let key: String
        if let draftId, draftId.hasPrefix(MailStore.localDraftPrefix) {
            key = draftId
        } else {
            key = MailStore.localDraftPrefix + UUID().uuidString
        }
        if let pending = pendingQueue.localDraft(key: key) {
            pending.raw = mime
            pendingQueue.add(pending)   // saves the change
        } else {
            let replaces = (draftId?.hasPrefix(MailStore.localDraftPrefix) == false) ? (draftId ?? "") : ""
            pendingQueue.add(PendingAction(accountId: accountId, kindRaw: PendingActionQueue.Kind.saveDraft.rawValue,
                                           raw: mime, localKey: key, replacesDraftId: replaces))
        }
        pendingActionCount = pendingQueue.count
        if let draftsId = foldersByAccount[accountId]?.first(where: { $0.kind == .drafts })?.id {
            store.saveLocalDraft(id: key, accountId: accountId, draftsFolderId: draftsId,
                                 to: MailAddress.parseList(to), cc: MailAddress.parseList(cc),
                                 subject: subject, html: html)
            if currentAccountId == accountId, currentFolder?.id == draftsId, !isSearching {
                messages.removeAll { $0.id == key }
                messages.append(contentsOf: store.cachedHeaders(folderId: draftsId, accountId: accountId)
                    .filter { $0.id == key })
            }
        }
        return key
    }

    /// Ends a local draft: drops its queued save and its Drafts row, and returns
    /// the server draft it stands for — the one it was replacing, or the one it
    /// became after reaching the server — so the caller can update or delete that.
    private func takeLocalDraft(_ key: String) -> (draftId: String?, messageId: String?) {
        removeLocalDraftRow(key)
        if let synced = pendingQueue.syncedDrafts[key] { return (synced.id, synced.messageId) }
        if let pending = pendingQueue.localDraft(key: key) {
            let replaces = pending.replacesDraftId
            pendingQueue.remove(pending)
            pendingActionCount = pendingQueue.count
            return (replaces.isEmpty ? nil : replaces, nil)
        }
        return (nil, nil)
    }

    /// Removes a local draft's row from the cache and the list (it reached the
    /// server, which the next sync shows, or it was discarded).
    private func removeLocalDraftRow(_ key: String) {
        store.deleteMessages(ids: [key])
        if messages.contains(where: { $0.id == key }) {
            messages.removeAll { $0.id == key }
            selection.remove(key)
            if currentBody?.headerId == key { currentBody = nil }
        }
    }

    /// The account a compose window sends from: the one picked in its From menu,
    /// or the selected account when none was picked (or it has since been removed).
    private func composeSession(_ accountId: String?) -> Session? {
        sessions.first { $0.account.id == accountId }
            ?? sessions.first { $0.account.id == currentAccountId }
    }

    /// Deletes a compose window's autosaved draft from `accountId` — used when the
    /// From account changes, so the draft doesn't stay behind on the old account.
    func discardDraft(id: String?, messageId: String?, accountId: String?) async {
        guard let session = composeSession(accountId) else { return }
        var id = id
        var messageId = messageId
        if let key = id ?? messageId, key.hasPrefix(MailStore.localDraftPrefix) {
            (id, messageId) = takeLocalDraft(key)
            guard id != nil, network.isOnline else { return }
        }
        var draftId = id
        if draftId == nil, let messageId, !messageId.isEmpty {
            draftId = try? await session.provider.draftId(forMessageId: messageId)
        }
        guard let draftId, (try? await session.provider.deleteDraft(id: draftId)) != nil else { return }
        if let messageId, !messageId.isEmpty { forgetDraftRow(messageId: messageId, accountId: session.account.id) }
        await refreshDraftsCount(accountId: session.account.id)
    }

    /// Removes the draft a just-sent message was composed in. This runs after the
    /// send succeeded, so failing here strands a draft rather than losing mail —
    /// worth a retry, and worth saying so if it still doesn't take.
    private func discardSentDraft(id: String?, messageId: String?, session: Session) async {
        let provider = session.provider
        var id = id
        var messageId = messageId
        if let key = id ?? messageId, key.hasPrefix(MailStore.localDraftPrefix) {
            (id, messageId) = takeLocalDraft(key)
        }
        // A draft opened from the Drafts list whose draft id couldn't be resolved
        // back then (Gmail's ids differ from message ids) would otherwise survive
        // the send; resolve it from its message id now.
        var draftId = id
        if draftId == nil, let messageId, !messageId.isEmpty {
            draftId = try? await provider.draftId(forMessageId: messageId)
        }
        guard let draftId else { return }
        do {
            try await provider.deleteDraft(id: draftId)
        } catch {
            // One retry: the delete lands moments after the draft was last written,
            // and a single transient failure would strand it for good.
            try? await Task.sleep(for: .seconds(1))
            do {
                try await provider.deleteDraft(id: draftId)
            } catch {
                errorMessage = "The message was sent, but its draft couldn’t be deleted: \(error.localizedDescription)"
                return
            }
        }
        // The draft is gone from the server, but listings are eventually consistent:
        // without a tombstone the reload that follows the compose window closing can
        // fetch the dead draft again and re-cache its row.
        if let messageId, !messageId.isEmpty { forgetDraftRow(messageId: messageId, accountId: session.account.id) }
        await refreshDraftsCount(accountId: session.account.id)
    }

    /// Drops a deleted draft's row from the list and the cache, and tombstones it so
    /// a lagging listing can't put it back (the same guard used for delete and move).
    private func forgetDraftRow(messageId: String, accountId: String) {
        guard let draftsId = foldersByAccount[accountId]?.first(where: { $0.kind == .drafts })?.id
        else { return }
        addTombstones(ids: [messageId], folderId: draftsId)
        removeLocal(ids: [messageId])
    }

    /// Saves (or replaces) the autosaved draft for an in-progress compose, returning
    /// the saved draft so the caller can keep updating it and later delete it.
    /// Returns nil on failure; the caller keeps the draft it already had rather than
    /// forgetting an id that's still live on the server.
    func saveDraft(from accountId: String?, to: String, cc: String, subject: String, html: String,
                   attachments: [URL], inlineImages: [ComposeInlineImage] = [], draftId: String?) async -> SavedDraft? {
        guard let session = composeSession(accountId) else { return nil }
        let provider = session.provider
        let scoped = attachments.filter { $0.startAccessingSecurityScopedResource() }
        defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
        let mime = MIMEBuilder.buildHTML(
            from: session.account.email, to: to, cc: cc, subject: subject, html: html,
            attachments: attachments, inlineImages: inlineImages
        )
        // Offline: keep the draft on this Mac (sent to the server later).
        guard network.isOnline else {
            let key = saveOfflineDraft(mime: mime, session: session, to: to, cc: cc, subject: subject,
                                       html: html, draftId: draftId)
            return SavedDraft(id: key, messageId: key)
        }
        // Back online with a local draft: continue the server draft it stands for.
        var draftId = draftId
        if let key = draftId, key.hasPrefix(MailStore.localDraftPrefix) {
            draftId = takeLocalDraft(key).draftId
        }
        let saved: SavedDraft
        do {
            saved = try await provider.saveDraft(id: draftId, rawMIME: mime)
        } catch {
            guard NetworkMonitor.isConnectivityError(error) else { return nil }
            let key = saveOfflineDraft(mime: mime, session: session, to: to, cc: cc, subject: subject,
                                       html: html, draftId: draftId)
            return SavedDraft(id: key, messageId: key)
        }
        // A brand-new draft (no prior id) changes the Drafts folder count; an
        // in-place update of an existing draft leaves the count unchanged.
        if draftId == nil { await refreshDraftsCount(accountId: session.account.id) }
        return saved
    }

    // MARK: - New-mail notifications

    // MARK: Sync

    /// One sync pass: sends queued actions, pulls changes from every account
    /// (see `SyncEngine`), refreshes contacts when due, then lets the body
    /// prefetcher download what's new for offline reading. Run every 30 s,
    /// on manual Sync, and when the connection comes back.
    func runSync() async {
        guard network.isOnline else { return }
        await flushPending()
        // A pass is still running (a first download can take minutes).
        guard !syncEngine.running else { return }
        let accounts = sessions.compactMap { session -> SyncEngine.Account? in
            guard let folders = foldersByAccount[session.account.id], !folders.isEmpty else { return nil }
            return SyncEngine.Account(id: session.account.id, provider: session.provider, folders: folders)
        }
        touchedAccounts = []
        let error = await syncEngine.sync(accounts, priorityFolderIds: Set([currentFolder?.id].compactMap { $0 }))
        if let error, network.isOnline {
            statusMessage = "Couldn’t sync: \(error.localizedDescription)"
        }
        hasCompletedFirstSync = true
        // Unread badges of inboxes that just changed but aren't on screen.
        for accountId in touchedAccounts where accountId != currentAccountId {
            if let inbox = foldersByAccount[accountId]?.first(where: { $0.kind == .inbox }) {
                await refreshFolderCount(inbox.id, accountId: accountId)
            }
        }
        if let accountId = currentAccountId, touchedAccounts.contains(accountId) {
            await refreshCurrentFolderCount()
        }
        // Pick up newsletter mail whose headers just landed in the cache.
        await enqueueNewsletterTranslationBacklog()
        await syncContactsIfDue()
        let providers = Dictionary(sessions.map { ($0.account.id, $0.provider) }, uniquingKeysWith: { a, _ in a })
        Task { [weak self] in
            await self?.bodyPrefetcher.run(providers: providers) { [weak self] in self?.network.isOnline ?? false }
        }
    }

    /// Accounts with changes in the current sync pass (their badges need a refresh).
    @ObservationIgnored private var touchedAccounts: Set<String> = []

    /// Reflects one batch of synced changes on screen: the open folder's list,
    /// newsletter labels, the address book, and new-mail popups.
    private func applySyncUpdate(_ update: SyncEngine.Update) {
        touchedAccounts.insert(update.accountId)
        applyNewsletterRules(to: update.upserted, accountId: update.accountId)
        contactStore.record(update.upserted.filter { update.newIds.contains($0.id) }.map(\.from))

        if currentAccountId == update.accountId, let folder = currentFolder, !isSearching {
            let shows = { (h: MessageHeader) in
                h.labelIds.contains(folder.id) && !Self.hiddenInFolder(h, folderId: folder.id)
            }
            mergeFresh(withoutTombstoned(update.upserted.filter(shows), folderId: folder.id))
            var gone = Set(update.upserted.filter { !shows($0) }.map(\.id))
            if update.folderId == nil || update.folderId == folder.id { gone.formUnion(update.removedIds) }
            if messages.contains(where: { gone.contains($0.id) }) {
                messages.removeAll { gone.contains($0.id) }
                selection.subtract(gone)
                if let body = currentBody, gone.contains(body.headerId) { currentBody = nil }
            }
            hydrateCalendarIds()
        }

        // Popups for mail that just arrived (not on a first download, nor for
        // the backlog that came in while the app was closed).
        guard hasCompletedFirstSync, !update.isInitial,
              let inbox = foldersByAccount[update.accountId]?.first(where: { $0.kind == .inbox }) else { return }
        let dayAgo = Date().addingTimeInterval(-86_400)
        let arrived = update.upserted
            .filter { update.newIds.contains($0.id) && $0.labelIds.contains(inbox.id) && !$0.isRead && $0.date > dayAgo }
            .filter { !hebrewRewrittenIds.contains($0.id) }
            .sorted { $0.date < $1.date }
        for header in arrived { presentNotification(header, accountId: update.accountId) }
    }

    /// Whether the cache view of `folderId` hides this message (Trash/Spam mail
    /// shows only in Trash/Spam; mirrors `MailStore.cachedHeaders`).
    private static func hiddenInFolder(_ header: MessageHeader, folderId: String) -> Bool {
        guard folderId != "TRASH", folderId != "SPAM" else { return false }
        return header.labelIds.contains("TRASH") || header.labelIds.contains("SPAM")
    }

    /// Whether the open folder's recent mail is fully in the cache, so it can
    /// be shown without listing it from the server.
    private func isSynced(_ folder: MailFolder) -> Bool {
        guard let provider = sessions.first(where: { $0.account.id == folder.accountId })?.provider else { return false }
        return syncEngine.isSynced(folder, provider: provider)
    }

    /// Sends queued actions. An action the server refuses is dropped; its
    /// messages are re-read so the cache shows the server's state again.
    private func flushPending() async {
        guard !isFlushing, pendingQueue.count > 0 else { return }
        isFlushing = true
        defer {
            isFlushing = false
            pendingActionCount = pendingQueue.count
        }
        var refused: [(accountId: String, ids: [String], error: Error)] = []
        await pendingQueue.flush(
            provider: { [weak self] id in self?.sessions.first { $0.account.id == id }?.provider },
            onRefused: { action, error in
                refused.append((action.accountId, PendingActionQueue.ids(action), error))
            },
            onDraftSynced: { [weak self] key, _ in self?.removeLocalDraftRow(key) }
        )
        for item in refused {
            statusMessage = "A change made offline didn’t go through: \(item.error.localizedDescription)"
            guard let provider = sessions.first(where: { $0.account.id == item.accountId })?.provider,
                  let headers = try? await provider.fetchHeaders(ids: item.ids) else { continue }
            store.saveHeaders(headers)
            let found = Set(headers.map(\.id))
            store.deleteMessages(ids: item.ids.filter { !found.contains($0) })
            if currentAccountId == item.accountId, !isSearching, let folder = currentFolder {
                mergeFresh(headers.filter { $0.labelIds.contains(folder.id) })
            }
        }
    }

    /// Sends a mail action now, or saves it for later when offline (or when
    /// earlier actions for the account are still waiting, to keep the order).
    /// Throws only when the server refused it or failed for another reason
    /// while online; the caller rolls back and reports.
    private func submit(_ action: PendingAction, provider: MailProvider) async throws {
        if network.isOnline, !pendingQueue.hasPending(accountId: action.accountId) {
            do {
                try await PendingActionQueue.run(action, on: provider)
                return
            } catch {
                guard NetworkMonitor.isConnectivityError(error) else { throw error }
            }
        }
        pendingQueue.add(action)
        pendingActionCount = pendingQueue.count
        if network.isOnline { Task { await flushPending() } }
    }

    /// Reports an action's failure, ignoring benign cancellations.
    private func report(_ error: Error) {
        guard !Self.isCancellation(error) else { return }
        errorMessage = error.localizedDescription
    }

    /// Back online: connects accounts that couldn't connect at launch, then syncs.
    private func reconnected() async {
        statusMessage = nil
        for session in sessions where foldersByAccount[session.account.id]?.isEmpty ?? true
            || snoozeServices[session.account.id] == nil {
            do {
                try await session.provider.loadProfile()
                updateAccountEmail(session.account.id, email: session.provider.accountEmail)
                try await loadFolders(for: session)
                startSnooze(for: session)
            } catch {
                statusMessage = "Couldn’t connect \(connectLabel(session)): \(error.localizedDescription)"
            }
        }
        if currentFolder == nil, let first = sessions.first,
           let inbox = foldersByAccount[first.account.id]?.first(where: { $0.kind == .inbox }) {
            sidebarSelection = "acct:\(inbox.compositeId)"
            await selectFolder(inbox)
        }
        await runSync()
    }

    /// Refreshes the address book from every account's contacts, at most every
    /// six hours (and right after signing in again).
    private func syncContactsIfDue() async {
        guard Date().timeIntervalSince(contactsSyncedAt) > 6 * 3600 else { return }
        contactsSyncedAt = Date()
        for session in sessions {
            do {
                contactStore.saveSynced(try await session.provider.fetchContacts())
            } catch {
                guard network.isOnline, !NetworkMonitor.isConnectivityError(error), !contactsNoticeShown else { continue }
                contactsNoticeShown = true
                if case MailError.auth(let message) = error {
                    statusMessage = message
                } else {
                    statusMessage = "Couldn’t sync contacts for \(connectLabel(session)): \(error.localizedDescription)"
                }
            }
        }
    }

    private func presentNotification(_ header: MessageHeader, accountId: String) {
        guard NotificationPrefs.mailPopupsEnabled else { return }
        guard !notifications.contains(where: { $0.id == header.id }) else { return }
        let note = MailNotification(header: header, accountId: accountId)
        notifications.insert(note, at: 0)
        if notifications.count > Self.maxNotifications {
            notifications.removeLast(notifications.count - Self.maxNotifications)
        }
        syncNotificationPanel()
        if NotificationPrefs.mailSoundEnabled {
            playAlertSound(customKey: NotificationPrefs.mailSoundFileKey)
        }
        // Auto-dismiss the card after a few seconds (unless the user starts a reply).
        scheduleAutoDismiss(header.id)
        enqueuePretranslation(note)
    }

    /// Pre-computes and caches the Hebrew translation + summary for a just-popped
    /// newsletter message in the background (warming the body cache on the way), so
    /// the Translate/Summary toggles — on the expanded card and in the viewer —
    /// show instantly instead of waiting on Gemini at click time. Only newsletter
    /// messages (per the Newsletter category rules) are pre-translated; other mail
    /// still translates on demand (and caches the result).
    private func enqueuePretranslation(_ note: MailNotification) {
        guard matchesNewsletterRule(note.header) else { return }
        enqueuePretranslations([note])
    }

    /// How many recent newsletter messages the catch-up sweep considers, so a
    /// fresh rule doesn't send a sender's whole history to Gemini.
    private static let pretranslateBacklogLimit = 30

    /// Queues the most recent Inbox newsletter messages that still lack a cached
    /// translation or summary — mail that arrived while the app was closed, or
    /// whose pre-translation was interrupted. Runs at launch and after each
    /// inbox poll; already-translated and already-queued messages are skipped,
    /// so repeat sweeps are cheap.
    private func enqueueNewsletterTranslationBacklog() async {
        for (accountId, labelId) in newsletterLabelIds {
            let recent = await MailStore.newestHeaders(withLabel: labelId, accountId: accountId,
                                                       limit: Self.pretranslateBacklogLimit)
            enqueuePretranslations(recent.map { MailNotification(header: $0, accountId: accountId) })
        }
    }

    /// Appends messages missing a translation or summary to the pre-translation
    /// queue and starts the single background worker draining it.
    private func enqueuePretranslations(_ notes: [MailNotification]) {
        guard GeminiConfig.apiKey != nil else { return }
        let queued = Set(pretranslateQueue.map(\.id))
        let missing = notes.filter { note in
            guard !queued.contains(note.id) else { return false }
            let cached = store.cachedTranslation(id: note.id)
            return cached.translated == nil || cached.summary == nil
        }
        guard !missing.isEmpty else { return }
        pretranslateQueue.append(contentsOf: missing)
        guard !pretranslateWorkerRunning else { return }
        pretranslateWorkerRunning = true
        Task { [weak self] in
            while let next = self?.dequeuePretranslation() {
                await self?.pretranslate(next)
            }
            self?.pretranslateWorkerRunning = false
        }
    }

    private func dequeuePretranslation() -> MailNotification? {
        pretranslateQueue.isEmpty ? nil : pretranslateQueue.removeFirst()
    }

    private func pretranslate(_ note: MailNotification) async {
        guard let body = await notificationBody(note) else { return }
        let existing = store.cachedTranslation(id: note.id)
        if existing.translated == nil,
           let translated = try? await TranslationService.shared.translateHTMLToHebrew(body.html) {
            store.saveTranslation(id: note.id, translated: translated)
        }
        if existing.summary == nil,
           let summary = try? await TranslationService.shared.summarizeInHebrew(
               plainText: body.plainText, html: body.html) {
            store.saveTranslation(id: note.id, summary: summary)
        }
        let done = store.cachedTranslation(id: note.id)
        if let translated = done.translated, let summary = done.summary {
            await rewriteWithHebrewTabs(note, body: body, translated: translated, summary: summary)
        }
    }

    /// Copies of newsletters rewritten with Hebrew tabs, so their arrival on the
    /// next sync doesn't pop a second notification; also the originals already
    /// rewritten, so a second pass over one doesn't insert another copy.
    @ObservationIgnored private var hebrewRewrittenIds: Set<String> = []

    /// Replaces a Gmail newsletter on the server with a copy whose body carries
    /// Original / Hebrew / Summary tabs, so the translation is readable on devices
    /// without newmail (e.g. Apple Mail on iPhone). Messages are immutable on the
    /// server, so — like `saveEditedMessage` — this inserts the copy (same sender,
    /// date, labels, read and star state) and trashes the original only after the
    /// insert succeeds. Skips messages with attachments or inline images, which
    /// the rebuilt single-part HTML mail wouldn't carry over.
    private func rewriteWithHebrewTabs(_ note: MailNotification, body: MessageBody,
                                       translated: String, summary: String) async {
        guard gmailWriteScope,
              let gmail = sessions.first(where: { $0.account.id == note.accountId })?.provider as? GmailProvider,
              body.attachments.isEmpty,
              !body.html.contains(TranslationService.hebrewTabsMarker) else { return }
        let header = messages.first(where: { $0.id == note.id }) ?? note.header
        // The backlog sweep can re-queue a message while the worker is still on
        // it; claim the id before the first await so only one pass inserts a copy.
        guard header.labelIds.contains("INBOX"), hebrewRewrittenIds.insert(note.id).inserted else { return }
        do {
            let html = try await TranslationService.shared.hebrewTabsHTML(
                original: body.html, translated: translated, summary: summary)
            let mime = MIMEBuilder.buildHTML(
                from: header.from.nameAndEmail,
                to: header.to.map(\.email).filter { !$0.isEmpty }.joined(separator: ", "),
                cc: body.cc.map(\.email).filter { !$0.isEmpty }.joined(separator: ", "),
                subject: header.subject, html: html, attachments: [], date: header.date)
            let newId = try await gmail.importRawMessage(mime, toFolderId: "INBOX", markUnread: !header.isRead)
            hebrewRewrittenIds.insert(newId)
            store.saveTranslation(id: newId, translated: translated, summary: summary)
            if header.isFlagged { try? await gmail.setFlagged(ids: [newId], flagged: true) }
            // Insert only carries INBOX/UNREAD; re-apply the user labels (Newsletter
            // included) and Gmail categories.
            let system: Set<String> = ["INBOX", "UNREAD", "STARRED", "SENT", "DRAFT", "TRASH", "SPAM", "CHAT"]
            for labelId in header.labelIds where !system.contains(labelId) {
                try? await gmail.setLabel(ids: [newId], labelId: labelId, on: true)
            }
            try await gmail.trash(ids: [note.id])
            let wasOpen = selection.contains(note.id) || currentBody?.headerId == note.id
            addTombstones(ids: [note.id], folderId: "INBOX")
            if currentAccountId == note.accountId {
                removeLocal(ids: [note.id])
                await reloadCurrentFolder()
                if wasOpen, messages.contains(where: { $0.id == newId }) {
                    selection = [newId]
                }
            } else {
                store.deleteMessages(ids: [note.id])
            }
        } catch {
            // Best effort: on failure the original stays in place untouched.
        }
    }

    /// (Re)starts a card's auto-dismiss timer. Called when a card first appears and
    /// again when the mouse leaves it, so hovering keeps the popup on screen.
    func scheduleAutoDismiss(_ id: String) {
        dismissTasks[id]?.cancel()
        dismissTasks[id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.autoDismissSeconds))
            guard !Task.isCancelled else { return }
            self?.dismissNotification(id)
        }
    }

    /// Trashes a popup's message via the account that received it (not necessarily
    /// the currently-selected one) and closes the card.
    func deleteNotification(_ note: MailNotification) async {
        // Close the popup right away; perform the delete in the background.
        dismissNotification(note.id)
        guard let session = sessions.first(where: { $0.account.id == note.accountId }) else { return }
        let inboxId = foldersByAccount[note.accountId]?.first(where: { $0.kind == .inbox })?.id
        do {
            try await session.provider.trash(ids: [note.id])
            addTombstones(ids: [note.id], folderId: inboxId)
            // Reflect the removal in the list if that account's folder is on screen.
            if currentAccountId == note.accountId { removeLocal(ids: [note.id]) }
        } catch {
            errorMessage = "Couldn’t delete message: \(error.localizedDescription)"
        }
    }

    /// Moves a popup's message into a quick-move folder via the account that received
    /// it (not necessarily the current one), then dismisses the card. The target is
    /// always within that same account, so no cross-account import is needed.
    func moveNotification(_ note: MailNotification, to folder: MailFolder) async {
        // Close the popup right away; perform the move in the background.
        dismissNotification(note.id)
        guard let session = sessions.first(where: { $0.account.id == note.accountId }) else { return }
        let inboxId = foldersByAccount[note.accountId]?.first(where: { $0.kind == .inbox })?.id
        do {
            try await session.provider.move(ids: [note.id], toFolderId: folder.id, fromFolderId: inboxId)
            addTombstones(ids: [note.id], folderId: inboxId)
            // Reflect the removal in the list if that account's folder is on screen.
            if currentAccountId == note.accountId { removeLocal(ids: [note.id]) }
        } catch {
            errorMessage = "Couldn’t move message: \(error.localizedDescription)"
        }
    }

    /// Flags or unflags a popup's message via the account that received it. The
    /// card stays open. Returns whether the server accepted the change.
    func setNotificationFlagged(_ note: MailNotification, _ flagged: Bool) async -> Bool {
        guard let session = sessions.first(where: { $0.account.id == note.accountId }) else { return false }
        do {
            try await session.provider.setFlagged(ids: [note.id], flagged: flagged)
            // Reflect the change in the list if that account's folder is on screen.
            if currentAccountId == note.accountId { mutateLocal(ids: [note.id]) { $0.isFlagged = flagged } }
            store.updateFlag(ids: [note.id], flagged: flagged)
            return true
        } catch {
            errorMessage = "Couldn’t flag message: \(error.localizedDescription)"
            return false
        }
    }

    func dismissNotification(_ id: String) {
        cancelAutoDismiss(id)
        notifications.removeAll { $0.id == id }
        syncNotificationPanel()
    }

    /// Stops a card's auto-dismiss timer — called when the user opens its reply
    /// editor so it doesn't disappear while they're typing.
    func cancelAutoDismiss(_ id: String) {
        dismissTasks[id]?.cancel()
        dismissTasks[id] = nil
    }

    /// Clicking a popup brings the app forward and selects the message in its
    /// account's inbox (loading it into the preview), then closes the card.
    func focusMessage(_ note: MailNotification) async {
        NSApp.activate(ignoringOtherApps: true)
        // Bring the main window (not our floating panel) to the front.
        for window in NSApp.windows where !(window is FloatingPanel) && window.canBecomeMain {
            window.makeKeyAndOrderFront(nil)
            break
        }
        if let inbox = foldersByAccount[note.accountId]?.first(where: { $0.kind == .inbox }) {
            sidebarSelection = "acct:\(inbox.compositeId)"
            await selectFolder(inbox)
            // The message may have arrived after the inbox last listed (or selectFolder
            // was a no-op because we were already there), so its row can be absent from
            // the list. Seed it from the notification's header so the row exists and is
            // selectable — the open below then fetches the body.
            if !messages.contains(where: { $0.id == note.id }) {
                messages.append(note.header)
                store.saveHeaders([note.header])
            }
        }
        selection = [note.id]
        await openMessage(note.id)
        dismissNotification(note.id)
    }

    /// The fully rendered body of a popup's message (with inline images already
    /// embedded), fetched via the account that received it (not necessarily the
    /// selected one), for the expanded hover preview. Returns nil if the body can't be
    /// fetched. The fetched body is cached by the store so opening it later is instant.
    /// A cached body doesn't carry the parsed ICS, so a message known to be a calendar
    /// invitation is refetched to recover the invite the popup's RSVP controls need.
    func notificationBody(_ note: MailNotification) async -> MessageBody? {
        let cached = store.cachedBody(id: note.id)
        if let cached, store.calendarMessageIds(among: [note.id]).isEmpty { return cached }
        guard let provider = sessions.first(where: { $0.account.id == note.accountId })?.provider,
              let fetched = try? await provider.fetchBody(id: note.id) else { return cached }
        store.saveBody(fetched)
        noteFetchedBody(fetched)
        return fetched
    }

    /// The user's Google Calendar events on an invitation's day, for a popup card's
    /// timeline. Quietly returns an empty schedule when the account isn't Gmail, the
    /// calendar scope hasn't been granted, or the fetch fails — the popup isn't the
    /// place to walk through Calendar auth (the reading pane's card handles that).
    func notificationDayEvents(for invite: CalendarInvite, accountId: String) async -> [CalEvent] {
        guard let day = invite.start,
              sessions.first(where: { $0.account.id == accountId })?.account.providerKind == .gmail,
              (try? await GoogleAuth.shared.hasCalendarScope) == true else { return [] }
        return (try? await GoogleCalendarService.shared.events(onDayOf: day)) ?? []
    }

    /// Sends a quick plain-text reply to a popup's message via the account that
    /// received it (not necessarily the currently-selected one).
    func sendQuickReply(_ note: MailNotification, text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let session = sessions.first(where: { $0.account.id == note.accountId }) else { return }
        let header = note.header
        let subject = header.subject.hasPrefix("Re:") ? header.subject : "Re: \(header.subject)"
        let mime = MIMEBuilder.buildHTML(
            from: session.account.email, to: header.from.email, cc: "",
            subject: subject, html: quickReplyHTML(text: trimmed, replyingTo: header), attachments: [],
            inReplyTo: header.rfcMessageId
        )
        do {
            try await session.provider.send(rawMIME: mime, flagged: false, threadId: header.threadId)
            recordReplySent(ReplyContext(header: header, state: .replied))
            contactStore.record([header.from])
            dismissNotification(note.id)
        } catch {
            errorMessage = "Couldn’t send reply: \(error.localizedDescription)"
        }
    }

    /// The typed reply followed by a simple attribution + snippet quote of the
    /// original (the popup quotes the list snippet rather than fetching the full body).
    private func quickReplyHTML(text: String, replyingTo header: MessageHeader) -> String {
        let typed = escape(text).replacingOccurrences(of: "\n", with: "<br>")
        let quoted = """
        <p>On \(header.date.mailFullString), \(escape(header.from.display)) &lt;\(escape(header.from.email))&gt; wrote:</p>
        <blockquote style="margin:0 0 0 8px;padding-left:10px;border-left:2px solid #ccc">
        <p>\(escape(header.snippet))</p>
        </blockquote>
        """
        return "<html><head><meta charset=\"utf-8\"></head><body><p>\(typed)</p><br>\(quoted)</body></html>"
    }

    // MARK: - Unsubscribe

    /// Unsubscribes from the mailing list that sent `header`, Gmail-style:
    /// a one-click POST when the list advertises it (RFC 8058), else an
    /// unsubscribe email to the `mailto:` target, else the web page in the
    /// browser. Results land in the status bar.
    func unsubscribe(from header: MessageHeader, info: UnsubscribeInfo) async {
        do {
            if info.oneClick, let url = info.web {
                var request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                request.httpBody = Data("List-Unsubscribe=One-Click".utf8)
                let (_, response) = try await URLSession.shared.data(for: request)
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    throw MailError.api(http.statusCode, "The list rejected the unsubscribe request.")
                }
            } else if let mailto = info.mailto {
                try await sendUnsubscribeMail(to: mailto, accountId: header.accountId)
            } else if let url = info.web {
                NSWorkspace.shared.open(url)
                return
            } else {
                return
            }
            setCleanupResult("Unsubscribed from \(header.from.display).")
        } catch {
            // The silent paths failed — fall back to the sender's page so the
            // user can still get off the list by hand.
            if let url = info.web { NSWorkspace.shared.open(url) }
            errorMessage = "Couldn’t unsubscribe: \(error.localizedDescription)"
        }
    }

    /// Sends the RFC 2369 unsubscribe message: To/Subject/Body come from the
    /// `mailto:` URL's target and query parameters, via the account that
    /// received the newsletter.
    private func sendUnsubscribeMail(to mailto: URL, accountId: String) async throws {
        guard let session = sessions.first(where: { $0.account.id == accountId }) ?? sessions.first,
              let components = URLComponents(url: mailto, resolvingAgainstBaseURL: false),
              !components.path.isEmpty else {
            throw MailError.other("The unsubscribe address is invalid.")
        }
        func param(_ name: String) -> String? {
            components.queryItems?.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
        let subject = param("subject") ?? "Unsubscribe"
        let bodyText = param("body") ?? "Please unsubscribe me from this mailing list."
        let mime = MIMEBuilder.buildHTML(
            from: session.account.email, to: components.path, cc: "",
            subject: subject,
            html: "<html><body><p>\(escape(bodyText))</p></body></html>",
            attachments: []
        )
        try await session.provider.send(rawMIME: mime)
    }

    private func syncNotificationPanel() {
        if notifications.isEmpty && eventReminders.isEmpty { notificationPanel?.hide() }
        else { notificationPanel?.show() }
    }

    // MARK: - Calendar reminders

    /// Raises a popup card for each fired reminder. Unlike mail popups, reminder
    /// cards have no auto-dismiss timer — they persist until the user acts.
    private func presentReminders(_ reminders: [EventReminder]) {
        guard NotificationPrefs.reminderPopupsEnabled else { return }
        var didAdd = false
        for reminder in reminders where !eventReminders.contains(where: { $0.id == reminder.id }) {
            eventReminders.insert(reminder, at: 0)
            didAdd = true
        }
        syncNotificationPanel()
        if didAdd, NotificationPrefs.reminderSoundEnabled {
            playAlertSound(customKey: NotificationPrefs.reminderSoundFileKey)
        }
    }

    /// Plays a single alert sound when popup cards (new mail or reminders) appear:
    /// the user's custom sound for the source if one is set (see Settings →
    /// Notifications), else the built-in Glass. Callers check their own sound
    /// preference first. Debounced so a batch firing together (or back-to-back
    /// ticks) makes one sound, not one per card.
    private func playAlertSound(customKey: String) {
        let now = Date()
        if let last = lastAlertSound, now.timeIntervalSince(last) < 2 { return }
        lastAlertSound = now
        let custom = NotificationPrefs.customSoundURL(forKey: customKey)
            .flatMap { NSSound(contentsOf: $0, byReference: true) }
        alertSound = custom ?? NSSound(named: "Glass") ?? NSSound(named: "Ping")
        alertSound?.play()
    }

    func snoozeReminder(_ reminder: EventReminder, preset: CalendarReminderService.SnoozePreset) {
        // Close the popup first; defer the bookkeeping to the next runloop tick so
        // the card disappears immediately instead of after the service work.
        eventReminders.removeAll { $0.id == reminder.id }
        syncNotificationPanel()
        DispatchQueue.main.async { [weak self] in
            self?.reminderService?.snooze(reminder, preset: preset)
        }
    }

    func dismissReminder(_ id: String) {
        // Close the popup first; defer the bookkeeping to the next runloop tick so
        // the card disappears immediately instead of after the service work.
        eventReminders.removeAll { $0.id == id }
        syncNotificationPanel()
        DispatchQueue.main.async { [weak self] in
            self?.reminderService?.dismiss(id)
        }
    }

    func dismissAllReminders() {
        for reminder in eventReminders { reminderService?.dismiss(reminder.id) }
        eventReminders.removeAll()
        syncNotificationPanel()
    }

    /// Pulls cards for reminders the service found are gone or moved out of range
    /// (reconciled once a minute while a popup is showing).
    private func cancelReminders(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        let gone = Set(ids)
        eventReminders.removeAll { gone.contains($0.id) }
        syncNotificationPanel()
    }

    /// Refreshes visible reminder cards in place when their event changed (new time,
    /// title, location, or meeting link), so the card shows the current details.
    private func updateReminders(_ updated: [EventReminder]) {
        for reminder in updated {
            if let i = eventReminders.firstIndex(where: { $0.id == reminder.id }) {
                eventReminders[i] = reminder
            }
        }
    }

    // MARK: - Calendar invites

    private var currentAccountIsGmail: Bool {
        sessions.first { $0.account.id == currentAccountId }?.account.providerKind == .gmail
    }

    /// Loads the user's Google Calendar events for the invitation's day so the
    /// card can show their schedule. Gmail-only; no-op (with an auth prompt) when
    /// the calendar scope hasn't been granted.
    /// A day fetched ahead of time shows at once and is then refreshed quietly.
    func loadInviteContext(headerId: String, invite: CalendarInvite) async {
        inviteContextHeaderId = headerId
        inviteNeedsCalendarAuth = false
        inviteEventsError = nil
        guard let day = invite.start, currentAccountIsGmail else {
            inviteDayEvents = []
            return
        }
        let key = Calendar.current.startOfDay(for: day)
        let cached = inviteDayCache[key]
        inviteDayEvents = cached ?? []
        guard (try? await GoogleAuth.shared.hasCalendarScope) == true else {
            if inviteContextHeaderId == headerId {
                inviteDayEvents = []
                inviteNeedsCalendarAuth = true
            }
            return
        }
        if cached == nil { inviteEventsLoading = true }
        defer { if cached == nil { inviteEventsLoading = false } }
        do {
            let events = try await GoogleCalendarService.shared.events(onDayOf: day)
            inviteDayCache[key] = events
            if inviteContextHeaderId == headerId { inviteDayEvents = events }
        } catch {
            // With a cached day on screen, a failed refresh is left silent.
            guard inviteContextHeaderId == headerId, cached == nil else { return }
            // Distinguish a missing/insufficient scope (re-consent helps → show the
            // Connect button) from any other failure such as the Calendar API being
            // disabled in the Cloud project (re-consent won't help → show the error,
            // which carries Google's "enable the API" link).
            if case let MailError.api(403, body) = error,
               body.contains("ACCESS_TOKEN_SCOPE_INSUFFICIENT") {
                inviteNeedsCalendarAuth = true
            } else {
                inviteEventsError = error.localizedDescription
            }
        }
    }

    /// Re-runs Google sign-in (now including the calendar scope) and reloads.
    func connectGoogleCalendar(forHeaderId headerId: String, invite: CalendarInvite) async {
        await signInForWriteAccess()
        await loadInviteContext(headerId: headerId, invite: invite)
        if inviteNeedsCalendarAuth {
            authMessage = """
            Calendar access wasn’t granted. On Google’s sign-in screen: pick your account; if it warns \
            “Google hasn’t verified this app”, click Advanced → “Go to newmail (unsafe)”; then keep the \
            “View and edit events on all your calendars” permission checked and click Continue.
            """
        }
    }

    /// Accept / Maybe / Decline from the reading pane: the invitation leaves the
    /// list at once and the RSVP is sent in the background. The message is
    /// trashed only once the RSVP went out; if it fails the message is put back.
    func respondToInviteAndRemove(_ invite: CalendarInvite, response: InviteResponse, note: String,
                                  messageId: String) {
        guard let provider = currentProvider, let accountId = currentAccountId else {
            errorMessage = "No account is selected."
            return
        }
        let removed = messages.filter { $0.id == messageId }
        let body = store.cachedBody(id: messageId)
        let folderId = currentFolder?.id
        removeLocal(ids: [messageId])
        addTombstones(ids: [messageId], folderId: folderId)
        func putBack() {
            clearTombstones(ids: [messageId], folderId: folderId)
            if currentAccountId == accountId, currentFolder?.id == folderId {
                restoreLocal(removed)
            } else {
                store.saveHeaders(removed)
            }
            if let body { store.saveBody(body) }
        }
        Task {
            guard await respondToInvite(invite, response: response, note: note, accountId: accountId) else {
                putBack()
                return
            }
            do {
                try await submit(PendingActionQueue.make(.trash, accountId: accountId, ids: [messageId]),
                                 provider: provider)
            } catch {
                putBack()
                errorMessage = "Couldn’t delete: \(error.localizedDescription)"
            }
        }
    }

    /// RSVPs to the invitation — via the Google Calendar API when possible (so
    /// Google sends the organizer its standard notification mail), otherwise as
    /// an iCalendar REPLY email to the organizer.
    /// Returns whether the response was sent (the caller updates its UI state).
    /// Sends via `accountId`'s account when given (a popup's invite may belong to
    /// an account other than the selected one); defaults to the current account.
    @discardableResult
    func respondToInvite(_ invite: CalendarInvite, response: InviteResponse, note: String = "",
                         accountId: String? = nil) async -> Bool {
        guard let session = sessions.first(where: { $0.account.id == (accountId ?? currentAccountId) }) else {
            errorMessage = "No account is selected."
            return false
        }
        guard let organizer = invite.organizer, !organizer.email.isEmpty else {
            errorMessage = "This invitation has no organizer to reply to."
            return false
        }
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)

        // Google accounts: record the RSVP on the calendar event itself, so Google
        // mails the organizer its own notification — identical to responding in the
        // Google Calendar UI. Falls back to the emailed iCalendar REPLY below when
        // the API can't (token still on calendar.readonly, event not on the
        // calendar, user not an attendee).
        if session.account.providerKind == .gmail, !invite.uid.isEmpty,
           (try? await GoogleAuth.shared.hasCalendarWriteScope) == true {
            do {
                try await GoogleCalendarService.shared.respond(
                    icalUID: invite.uid, attendeeEmail: session.account.email,
                    status: response.googleResponseStatus, comment: trimmedNote
                )
                return true
            } catch {
                // Fall through to the email REPLY.
            }
        }

        let me = MailAddress(name: "", email: session.account.email)
        let ics = ICSReplyBuilder.reply(to: invite, attendee: me, response: response,
                                        comment: trimmedNote, now: Date())
        let subject = "\(response.subjectPrefix): \(invite.summary)"
        let mime = MIMEBuilder.buildICSReply(
            from: session.account.email, to: organizer.email, subject: subject, ics: ics, note: trimmedNote
        )
        do {
            try await session.provider.send(rawMIME: mime)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    // MARK: - Attachments

    /// Opens an attachment with the system default app.
    func openAttachment(_ att: MailAttachment) async {
        if let url = await downloadToTemp(att) { NSWorkspace.shared.open(url) }
    }

    /// Copies the attachment to the clipboard as a file (like Finder's Copy), so
    /// it can be pasted into Finder, a chat, a new mail, etc.
    func copyAttachment(_ att: MailAttachment) async {
        guard let url = await downloadToTemp(att) else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([url as NSURL])
    }

    /// Saves a single attachment to ~/Downloads and reveals it in Finder.
    func downloadAttachment(_ att: MailAttachment) async {
        await saveToDownloads([att])
    }

    /// Saves all of a message's attachments to ~/Downloads.
    func downloadAllAttachments(_ atts: [MailAttachment]) async {
        await saveToDownloads(atts)
    }

    /// Previews attachments in Quick Look (optionally starting at one of them).
    func previewAttachments(_ atts: [MailAttachment], start: MailAttachment? = nil) async {
        var urls: [URL] = []
        for att in atts {
            if let url = await downloadToTemp(att) { urls.append(url) }
        }
        guard !urls.isEmpty else { return }
        let index = start.flatMap { s in atts.firstIndex { $0.id == s.id } } ?? 0
        QuickLookController.shared.preview(urls, startIndex: index)
    }

    /// Downloads remote attachments to temp files so they can be re-sent (forward).
    func materializeAttachments(_ atts: [MailAttachment]) async -> [URL] {
        var urls: [URL] = []
        for att in atts {
            if let url = await downloadToTemp(att) { urls.append(url) }
        }
        return urls
    }

    /// An attachment's bytes: the copy saved on this Mac when there is one,
    /// else downloaded (and saved, if small, for next time).
    private func attachmentData(_ att: MailAttachment) async throws -> Data {
        if let cached = AttachmentCache.data(for: att) { return cached }
        guard network.isOnline else {
            throw MailError.other("You’re offline, and this attachment wasn’t downloaded ahead of time.")
        }
        guard let provider = currentProvider else { throw MailError.other("No account is selected.") }
        let data = try await provider.fetchAttachment(messageId: att.messageId, attachmentId: att.id)
        if data.count <= AttachmentCache.maxPrefetchBytes { AttachmentCache.store(data, for: att) }
        return data
    }

    private func downloadToTemp(_ att: MailAttachment) async -> URL? {
        do {
            let data = try await attachmentData(att)
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("attachments", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(att.filename)
            try data.write(to: url)
            return url
        } catch {
            statusMessage = "Couldn’t open \(att.filename): \(error.localizedDescription)"
            return nil
        }
    }

    private func saveToDownloads(_ atts: [MailAttachment]) async {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        var savedURLs: [URL] = []
        for att in atts {
            do {
                let data = try await attachmentData(att)
                let url = Self.uniqueURL(in: downloads, filename: att.filename)
                try data.write(to: url)
                savedURLs.append(url)
            } catch {
                statusMessage = "Couldn’t download \(att.filename): \(error.localizedDescription)"
            }
        }
        if savedURLs.count == 1 {
            NSWorkspace.shared.activateFileViewerSelecting(savedURLs)
        } else if savedURLs.count > 1 {
            setNotice("Downloaded \(savedURLs.count) attachments to Downloads.")
        }
    }

    private static func uniqueURL(in dir: URL, filename: String) -> URL {
        let fm = FileManager.default
        let base = (filename as NSString).deletingPathExtension
        let ext = (filename as NSString).pathExtension
        var url = dir.appendingPathComponent(filename)
        var i = 1
        while fm.fileExists(atPath: url.path) {
            let name = ext.isEmpty ? "\(base) \(i)" : "\(base) \(i).\(ext)"
            url = dir.appendingPathComponent(name)
            i += 1
        }
        return url
    }

    // MARK: - Helpers

    /// Feeds the autocomplete address book: senders of every message, plus the
    /// recipients of mail in the Sent folder ("addresses I've sent mail to").
    private func recordContacts(from headers: [MessageHeader], folder: MailFolder) {
        contactStore.record(headers.map(\.from))
        if folder.kind == .sent {
            contactStore.record(headers.flatMap(\.to))
        }
    }

    /// A human label for an account used in connection status messages.
    private func connectLabel(_ session: Session) -> String {
        let email = session.provider.accountEmail
        if !email.isEmpty, email != "me" { return email }
        return session.account.displayName.isEmpty
            ? session.account.providerKind.providerName
            : session.account.displayName
    }

    private func selectedAllFlagged(_ ids: [String]) -> Bool {
        let set = Set(ids)
        let chosen = messages.filter { set.contains($0.id) }
        return !chosen.isEmpty && chosen.allSatisfy { $0.isFlagged }
    }

    private func perform(_ work: @escaping () async throws -> Void) async {
        do {
            try await work()
        } catch {
            // A superseded operation (e.g. the auto mark-as-read cancelled when a
            // delete moves the selection) surfaces as a cancellation, which is
            // benign — don't flash a "Something went wrong" alert for it.
            guard !Self.isCancellation(error) else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func mutateLocal(ids: [String], _ change: (inout MessageHeader) -> Void) {
        let set = Set(ids)
        for i in messages.indices where set.contains(messages[i].id) {
            change(&messages[i])
        }
    }

    /// Re-inserts headers that were optimistically removed (e.g. a delete whose
    /// server trash failed). The list's sort restores their display position; the
    /// selection is left wherever it landed after the optimistic removal.
    private func restoreLocal(_ headers: [MessageHeader]) {
        let existing = Set(messages.map(\.id))
        let toAdd = headers.filter { !existing.contains($0.id) }
        guard !toAdd.isEmpty else { return }
        messages.append(contentsOf: toAdd)
        store.saveHeaders(toAdd)
        adjustCurrentFolderCounts(total: toAdd.count,
                                  unread: toAdd.filter { !$0.isRead }.count)
    }

    /// `keepingCacheAs`: instead of dropping the rows from the cache, keep them
    /// (and their bodies, for offline reading) relabelled from `from` to this
    /// folder. Used for Gmail moves, whose message ids survive the move; Graph
    /// mints new ids, so its moved rows are dropped and re-synced.
    private func removeLocal(ids: [String], keepingCacheAs destination: String?, from source: String?) {
        guard let destination else {
            removeLocal(ids: ids)
            return
        }
        let moved = messages.filter { ids.contains($0.id) }.map { header -> MessageHeader in
            var h = header
            h.labelIds.removeAll { $0 == source }
            if !h.labelIds.contains(destination) { h.labelIds.append(destination) }
            return h
        }
        removeLocal(ids: ids)
        store.saveHeaders(moved)
    }

    private func removeLocal(ids: [String]) {
        let set = Set(ids)
        // Remember where the removed rows sat (in the visible order) so we can
        // land the selection on whatever message takes their place.
        let firstRemovedIndex = displayedMessages.firstIndex { set.contains($0.id) }
        let removedHeaders = messages.filter { set.contains($0.id) }

        messages.removeAll { set.contains($0.id) }
        selection.subtract(set)
        if let body = currentBody, set.contains(body.headerId) { currentBody = nil }
        store.deleteMessages(ids: ids)

        // If the removal cleared the selection, advance to the next message (or
        // the last one when the tail was removed) so the list keeps a focused row
        // and the preview follows along.
        if selection.isEmpty, let idx = firstRemovedIndex {
            let remaining = displayedMessages
            if !remaining.isEmpty {
                selection = [remaining[min(idx, remaining.count - 1)].id]
            }
        }

        adjustCurrentFolderCounts(total: -removedHeaders.count,
                                  unread: -removedHeaders.filter { !$0.isRead }.count)
    }

    /// Applies an optimistic delta to the current folder's sidebar counts, so a
    /// delete/move/read is reflected immediately instead of waiting out the lag in
    /// the server's label counters.
    private func adjustCurrentFolderCounts(total: Int, unread: Int) {
        guard total != 0 || unread != 0, let folder = currentFolder, !isSearching else { return }
        let newTotal = max(0, folder.totalCount + total)
        let newUnread = max(0, folder.unreadCount + unread)
        currentFolder?.totalCount = newTotal
        currentFolder?.unreadCount = newUnread
        if let i = foldersByAccount[folder.accountId]?.firstIndex(where: { $0.id == folder.id }) {
            foldersByAccount[folder.accountId]?[i].totalCount = newTotal
            foldersByAccount[folder.accountId]?[i].unreadCount = newUnread
            // Favorites hold copies of the folder rows, so refresh their badges too.
            recomputeFavorites()
        }
        updateDockBadge()
    }
}

/// The toolbar's newsletter filter over the message list. Raw values persist.
enum NewsletterFilter: String, CaseIterable {
    /// Everything but newsletter mail a digest will cover (the default view).
    case focused
    case onlyDigests
    /// Only newsletter mail waiting for the next digest.
    case pending
    case all

    var title: String {
        switch self {
        case .focused: return "Focused"
        case .onlyDigests: return "Digests"
        case .pending: return "Pending Digest"
        case .all: return "All Mail"
        }
    }

    var systemImage: String {
        switch self {
        case .focused: return "tray"
        case .onlyDigests: return "sparkles.rectangle.stack"
        case .pending: return "newspaper"
        case .all: return "tray.full"
        }
    }

    var help: String {
        switch self {
        case .focused: return "Hiding mail waiting for the digest"
        case .onlyDigests: return "Showing only digests"
        case .pending: return "Showing only mail waiting for the digest"
        case .all: return "Showing all mail"
        }
    }
}

/// A context-menu entry for the Newsletter category, carrying its exact title.
enum NewsletterMenuEntry {
    case add(String)
    case remove(String)
}

/// A newly-arrived message shown as a top-right popup card.
struct MailNotification: Identifiable, Hashable {
    let header: MessageHeader
    let accountId: String
    var id: String { header.id }
}

enum ActiveSheet: Identifiable {
    case customSnooze([String])

    var id: String {
        switch self {
        case .customSnooze: return "snooze"
        }
    }
}

enum ComposeKind {
    case new, reply, replyAll, forward, draft, edit
    var title: String {
        switch self {
        case .new: return "New Message"
        case .reply: return "Reply"
        case .replyAll: return "Reply All"
        case .forward: return "Forward"
        case .draft: return "Draft"
        case .edit: return "Edit Message"
        }
    }
}

/// The original of a reply or forward: threads the sent message under it and
/// marks it replied/forwarded once sent.
struct ReplyContext {
    let accountId: String
    /// Provider id of the original.
    let messageId: String
    let rfcMessageId: String
    let threadId: String
    let state: ReplyState

    init(header: MessageHeader, state: ReplyState) {
        accountId = header.accountId
        messageId = header.id
        rfcMessageId = header.rfcMessageId
        threadId = header.threadId
        self.state = state
    }
}

@Observable
final class ComposeRequest: Identifiable {
    let id = UUID()
    let kind: ComposeKind
    var to: String
    var cc: String
    var subject: String
    var body: String
    /// Existing HTML body to load into the editor when continuing a saved draft.
    var bodyHTML: String = ""
    var quotedHTML: String
    /// Remote attachments to carry over (used when forwarding); fetched and
    /// attached by the compose view on appear.
    var attachments: [MailAttachment]
    /// Local files to attach on appear (e.g. shared in via the Share extension).
    var localAttachments: [URL]
    /// Server-side id of the autosaved draft for this compose, once one exists.
    var draftId: String?
    /// Id of the *message* that draft is stored as — the row the Drafts list shows.
    /// Seeded when an existing draft is opened and re-pointed by every save, so
    /// sending can drop the row locally and, if `draftId` was never resolved, still
    /// find the draft to delete.
    var draftMessageId: String?
    /// The account this message is sent (and its draft saved) from. Seeded with the
    /// selected account when the window opens; the From menu changes it.
    var fromAccountId: String?

    // MARK: - Edit (kind == .edit): the original message being replaced on Save.
    /// The message this edit replaces; Save inserts an edited copy and deletes it.
    var originalMessageId: String?
    /// The original sender ("Name <email>"), preserved so the edited copy looks the same.
    var originalFrom: String = ""
    /// The original date, preserved on the edited copy.
    var originalDate: Date?
    /// The folder the original lives in; the edited copy is inserted there.
    var originalFolderId: String?
    /// The original read state, so the edited copy keeps it.
    var originalIsRead: Bool = true
    /// The original flagged state, re-applied to the edited copy.
    var originalIsFlagged: Bool = false

    /// The message being replied to or forwarded (reply/forward kinds only).
    var replyContext: ReplyContext?

    /// Mail Me: focus starts in Subject (To is already filled in).
    var startsInSubject = false
    /// Mail Me Work: the compose opens with "send flagged" already on.
    var startsFlagged = false

    init(kind: ComposeKind, to: String = "", subject: String = "", quoted: String = "",
         quotedHTML: String = "", attachments: [MailAttachment] = [], localAttachments: [URL] = []) {
        self.kind = kind
        self.to = to
        self.cc = ""
        self.subject = subject
        self.body = quoted
        self.quotedHTML = quotedHTML
        self.attachments = attachments
        self.localAttachments = localAttachments
    }
}
