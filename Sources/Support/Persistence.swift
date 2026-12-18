import Foundation
import SwiftData

// MARK: - Snooze

/// Persistent record of a snoozed message. Gmail has no per-message custom
/// property, so the wake time is tracked here while the message carries the
/// `Snoozed` label on the server.
@Model
final class SnoozeRecord {
    @Attribute(.unique) var messageId: String
    var accountId: String = ""
    var accountEmail: String
    var wakeDate: Date
    var originLabelId: String
    var snoozedLabelId: String
    var createdAt: Date

    init(
        messageId: String,
        accountId: String,
        accountEmail: String,
        wakeDate: Date,
        originLabelId: String,
        snoozedLabelId: String,
        createdAt: Date = .init()
    ) {
        self.messageId = messageId
        self.accountId = accountId
        self.accountEmail = accountEmail
        self.wakeDate = wakeDate
        self.originLabelId = originLabelId
        self.snoozedLabelId = snoozedLabelId
        self.createdAt = createdAt
    }
}

// MARK: - Accounts

/// Persisted list of configured accounts (so they reload across launches).
@Model
final class PersistedAccount {
    @Attribute(.unique) var id: String
    var providerKindRaw: String
    var email: String
    var displayName: String
    var externalId: String
    var sortIndex: Int

    init(id: String, providerKindRaw: String, email: String, displayName: String, externalId: String, sortIndex: Int) {
        self.id = id
        self.providerKindRaw = providerKindRaw
        self.email = email
        self.displayName = displayName
        self.externalId = externalId
        self.sortIndex = sortIndex
    }
}

// MARK: - Cache models

@Model
final class CachedFolder {
    /// Composite "accountId\u{1}folderId" — unique across accounts.
    @Attribute(.unique) var key: String
    var accountId: String
    var id: String
    var name: String
    var kindRaw: String
    var unreadCount: Int
    var totalCount: Int
    var sortIndex: Int
    var path: String = ""

    init(accountId: String, id: String, name: String, kindRaw: String, unreadCount: Int, totalCount: Int, sortIndex: Int, path: String) {
        self.key = "\(accountId)\u{1}\(id)"
        self.accountId = accountId
        self.id = id
        self.name = name
        self.kindRaw = kindRaw
        self.unreadCount = unreadCount
        self.totalCount = totalCount
        self.sortIndex = sortIndex
        self.path = path
    }
}

@Model
final class CachedMessage {
    @Attribute(.unique) var id: String
    var accountId: String = ""
    var threadId: String
    var fromName: String
    var fromEmail: String
    var toRaw: String          // "Name|email" entries joined by "‖"
    var subject: String
    var snippet: String
    var date: Date
    var isRead: Bool
    var isFlagged: Bool
    var hasAttachments: Bool
    /// Label membership wrapped in delimiters, e.g. ",INBOX,Label_12," so a
    /// folder query can match ",<id>," without partial collisions.
    var labelIdsRaw: String
    /// The RFC `Message-ID`, so cached rows can show their replied/forwarded
    /// mark. Defaulted so the additive schema change migrates in place.
    var rfcMessageId: String = ""

    init(
        id: String, accountId: String, threadId: String, fromName: String, fromEmail: String, toRaw: String,
        subject: String, snippet: String, date: Date, isRead: Bool, isFlagged: Bool,
        hasAttachments: Bool, labelIdsRaw: String
    ) {
        self.id = id
        self.accountId = accountId
        self.threadId = threadId
        self.fromName = fromName
        self.fromEmail = fromEmail
        self.toRaw = toRaw
        self.subject = subject
        self.snippet = snippet
        self.date = date
        self.isRead = isRead
        self.isFlagged = isFlagged
        self.hasAttachments = hasAttachments
        self.labelIdsRaw = labelIdsRaw
    }
}

/// Records that the user replied to or forwarded the message with this
/// `Message-ID` in this account. Kept apart from `CachedMessage` because the
/// evidence (a sent reply) can arrive before or without the original's row.
@Model
final class CachedReplyMark {
    @Attribute(.unique) var key: String   // "<accountId>|<Message-ID>"
    var accountId: String
    var rfcMessageId: String
    var stateRaw: Int
    /// When the reply or forward was sent; the latest one wins.
    var date: Date

    init(accountId: String, rfcMessageId: String, stateRaw: Int, date: Date) {
        self.key = CachedReplyMark.key(accountId: accountId, rfcMessageId: rfcMessageId)
        self.accountId = accountId
        self.rfcMessageId = rfcMessageId
        self.stateRaw = stateRaw
        self.date = date
    }

    static func key(accountId: String, rfcMessageId: String) -> String { "\(accountId)|\(rfcMessageId)" }
}

/// A known recipient/sender, used to autocomplete the compose To/Cc fields.
/// Collected from message senders and the recipients of mail you've sent.
@Model
final class CachedContact {
    @Attribute(.unique) var email: String   // lowercased; the match + dedupe key
    var name: String
    var useCount: Int
    var lastSeen: Date
    /// True for addresses synced from the server's address book (Google
    /// Contacts / Outlook People) rather than only collected from mail.
    /// Defaulted so the additive schema change migrates in place.
    var isSaved: Bool = false

    init(email: String, name: String, useCount: Int, lastSeen: Date, isSaved: Bool = false) {
        self.email = email
        self.name = name
        self.useCount = useCount
        self.lastSeen = lastSeen
        self.isSaved = isSaved
    }
}

// MARK: - Offline sync

/// A mail action taken while offline (or whose request failed for lack of a
/// connection), kept until it reaches the server. Replayed oldest-first.
/// `idsRaw` joins message ids with "\u{1}". `localKey` identifies a local
/// draft (`saveDraft`), whose MIME is in `raw` and which replaces the server
/// draft `replacesDraftId` (empty = a new draft).
@Model
final class PendingAction {
    @Attribute(.unique) var id: String
    var accountId: String
    var kindRaw: String
    var idsRaw: String
    var folderId: String
    var fromFolderId: String
    var flag: Bool
    var raw: Data?
    var localKey: String
    var replacesDraftId: String
    var createdAt: Date

    init(id: String = UUID().uuidString, accountId: String, kindRaw: String, idsRaw: String = "",
         folderId: String = "", fromFolderId: String = "", flag: Bool = false, raw: Data? = nil,
         localKey: String = "", replacesDraftId: String = "", createdAt: Date = .init()) {
        self.id = id
        self.accountId = accountId
        self.kindRaw = kindRaw
        self.idsRaw = idsRaw
        self.folderId = folderId
        self.fromFolderId = fromFolderId
        self.flag = flag
        self.raw = raw
        self.localKey = localKey
        self.replacesDraftId = replacesDraftId
        self.createdAt = createdAt
    }
}

/// Where incremental sync left off: a Gmail `historyId` (key = accountId) or a
/// Graph folder's delta link (key = "accountId\u{1}folderId").
@Model
final class SyncCursor {
    @Attribute(.unique) var key: String
    var cursor: String
    var updatedAt: Date

    init(key: String, cursor: String, updatedAt: Date = .init()) {
        self.key = key
        self.cursor = cursor
        self.updatedAt = updatedAt
    }
}

@Model
final class CachedBody {
    @Attribute(.unique) var id: String
    var html: String
    var plainText: String
    var attachmentsJSON: String
    /// Cc recipients as "Name|email" entries joined by "‖" (same encoding as a
    /// header's To). Defaulted so the additive schema change migrates in place
    /// without discarding the cache.
    var ccRaw: String = ""
    /// Whether this message carries a calendar invitation (drives the list's
    /// calendar-event column). Defaulted so the additive schema change migrates
    /// in place without discarding the cache.
    var isCalendar: Bool = false
    /// The parsed invitation as JSON (empty when there is none), so an invite's
    /// card shows from the cache without refetching the message.
    var calendarJSON: String = ""

    init(id: String, html: String, plainText: String, attachmentsJSON: String, ccRaw: String = "", isCalendar: Bool = false,
         calendarJSON: String = "") {
        self.id = id
        self.html = html
        self.plainText = plainText
        self.attachmentsJSON = attachmentsJSON
        self.ccRaw = ccRaw
        self.isCalendar = isCalendar
        self.calendarJSON = calendarJSON
    }
}

/// Cached Hebrew translation and summary of a message body, keyed by message id.
/// Written when a translation/summary is produced — on demand from the viewers'
/// toggle buttons, or ahead of time for newsletter messages — so showing
/// either again (including across launches) is instant. Empty string = not yet
/// produced for that variant.
@Model
final class CachedTranslation {
    @Attribute(.unique) var id: String
    var translatedHTML: String
    var summaryHTML: String
    var createdAt: Date

    init(id: String, translatedHTML: String = "", summaryHTML: String = "", createdAt: Date = .init()) {
        self.id = id
        self.translatedHTML = translatedHTML
        self.summaryHTML = summaryHTML
        self.createdAt = createdAt
    }
}

// MARK: - RSS Feeds

/// A subscribed RSS/Atom feed. Polled every few minutes; each new item is inserted
/// into the Gmail Inbox as a real received message (see `FeedService`).
@Model
final class FeedSubscription {
    @Attribute(.unique) var url: String
    /// The feed's own `<title>`, resolved on first fetch; falls back to the host.
    var title: String
    var createdAt: Date

    init(url: String, title: String, createdAt: Date = .init()) {
        self.url = url
        self.title = title
        self.createdAt = createdAt
    }
}

/// Records a feed item that has already been imported (or intentionally skipped on
/// first add), so it is never imported twice. `key` is `feedURL + "\u{1}" + guid`.
@Model
final class SeenFeedItem {
    @Attribute(.unique) var key: String
    var createdAt: Date

    init(key: String, createdAt: Date = .init()) {
        self.key = key
        self.createdAt = createdAt
    }
}

// MARK: - Newsletter category

/// A user-defined rule marking mail as "Newsletter": every message from a sender
/// (or every item of an RSS feed) carries the Newsletter Gmail label, past and
/// future. `key` is the sender email (lowercased) for sender rules, or the feed's
/// URL for feed rules (all feed items share one sender address, so the feed URL —
/// resolved from the From display name via `FeedSubscription` — is the stable key).
/// A rule can opt its mail out of the digest (`includeInDigest`).
@Model
final class NewsletterRule {
    @Attribute(.unique) var key: String
    var kindRaw: String            // "sender" | "feed"
    var displayName: String        // shown in menus: the sender email or feed title
    /// False keeps the sender's mail out of the digest while it stays in the
    /// Newsletter category (label, Hebrew translation + summary). Defaulted so
    /// rules stored before the flag existed migrate as included.
    var includeInDigest: Bool = true
    var createdAt: Date

    init(key: String, kindRaw: String, displayName: String, includeInDigest: Bool = true,
         createdAt: Date = .init()) {
        self.key = key
        self.kindRaw = kindRaw
        self.displayName = displayName
        self.includeInDigest = includeInDigest
        self.createdAt = createdAt
    }
}

/// Maps a generated digest message to the newsletter messages it covered, so the
/// digest's "Delete source mails" button knows exactly what to trash — and so the
/// next digest covers only messages no earlier digest has.
/// Sources are "accountId\u{1}messageId" pairs joined by ",".
@Model
final class DigestRecord {
    @Attribute(.unique) var digestMessageId: String
    var sourcesRaw: String
    var createdAt: Date

    init(digestMessageId: String, sourcesRaw: String, createdAt: Date = .init()) {
        self.digestMessageId = digestMessageId
        self.sourcesRaw = sourcesRaw
        self.createdAt = createdAt
    }
}

/// One news story remembered across digest runs, so a story first reported on
/// Monday is recognized on Tuesday and reported only as *what changed*.
/// `entitiesRaw` holds normalized entity names wrapped in delimiters
/// (",gpt55,openai,") so a shortlist scan can match ",<entity>," without
/// partial collisions. `sourcesRaw` is "vendor\u{1}url" pairs joined by \u{2}.
@Model
final class StoryRecord {
    @Attribute(.unique) var id: String
    var titleHe: String
    /// The story's accumulated state — each matched item's delta is appended,
    /// bounded in length. This is what the matcher compares against.
    var gistHe: String
    var entitiesRaw: String
    var firstSeen: Date
    var lastSeen: Date
    var mentionCount: Int
    var sourcesRaw: String

    init(id: String = UUID().uuidString, titleHe: String, gistHe: String,
         entitiesRaw: String, firstSeen: Date = .init(), lastSeen: Date = .init(),
         mentionCount: Int = 1, sourcesRaw: String = "") {
        self.id = id
        self.titleHe = titleHe
        self.gistHe = gistHe
        self.entitiesRaw = entitiesRaw
        self.firstSeen = firstSeen
        self.lastSeen = lastSeen
        self.mentionCount = mentionCount
        self.sourcesRaw = sourcesRaw
    }
}

// MARK: - Container

enum Persistence {
    static let container: ModelContainer = {
        let schema = Schema([
            SnoozeRecord.self, CachedFolder.self, CachedMessage.self, CachedBody.self,
            PersistedAccount.self, CachedContact.self,
            FeedSubscription.self, SeenFeedItem.self, CachedTranslation.self,
            NewsletterRule.self, DigestRecord.self, StoryRecord.self,
            PendingAction.self, SyncCursor.self, CachedReplyMark.self,
        ])
        // Versioned store file: the multi-account schema is incompatible with the
        // single-account one, and the cache is disposable (re-fetched from the
        // server), so we use a fresh file rather than a migration.
        let dir = URL.applicationSupportDirectory.appending(path: "newmail", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let storeURL = dir.appending(path: "cache-v2.store")
        do {
            return try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: storeURL))
        } catch {
            // Last resort: a fresh in-memory store so the app still launches.
            let config = ModelConfiguration(isStoredInMemoryOnly: true)
            return try! ModelContainer(for: schema, configurations: config)
        }
    }()
}
