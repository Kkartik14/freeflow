import Foundation
import AppKit

// MARK: - Data Models

struct GitHubRelease: Decodable {
    let tagName: String
    let name: String?
    let body: String?
    let htmlUrl: String
    let publishedAt: String
    let assets: [GitHubReleaseAsset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case body
        case htmlUrl = "html_url"
        case publishedAt = "published_at"
        case assets
    }
}

struct GitHubReleaseAsset: Decodable {
    let name: String
    let browserDownloadUrl: String
    let size: Int

    enum CodingKeys: String, CodingKey {
        case name
        case browserDownloadUrl = "browser_download_url"
        case size
    }
}

private struct SemanticRelease {
    let release: GitHubRelease
    let version: SemanticVersion
    let versionString: String
    let publishedDate: Date
    let releaseDateString: String
}

// MARK: - Update Status

enum UpdateStatus: Equatable {
    case idle
    case error(String)
}

// MARK: - Update Manager

@MainActor
final class UpdateManager: ObservableObject {
    static let shared = UpdateManager()

    @Published var updateAvailable = false
    @Published var latestRelease: GitHubRelease?
    @Published var latestReleaseVersion: String = ""
    @Published var latestReleaseDate: String = ""
    @Published var isChecking = false
    @Published var updateStatus: UpdateStatus = .idle
    @Published var lastCheckDate: Date? {
        didSet {
            if let date = lastCheckDate {
                UserDefaults.standard.set(date, forKey: "updateLastCheckDate")
            }
        }
    }

    var autoCheckEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "updateAutoCheckEnabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "updateAutoCheckEnabled") }
    }

    private var skippedVersion: String? {
        get { UserDefaults.standard.string(forKey: "updateSkippedVersion") }
        set { UserDefaults.standard.set(newValue, forKey: "updateSkippedVersion") }
    }

    private var lastPostTranscriptionReminderVersion: String? {
        get { UserDefaults.standard.string(forKey: "updateLastPostTranscriptionReminderVersion") }
        set { UserDefaults.standard.set(newValue, forKey: "updateLastPostTranscriptionReminderVersion") }
    }

    private var lastPostTranscriptionReminderDate: Date? {
        get { UserDefaults.standard.object(forKey: "updateLastPostTranscriptionReminderDate") as? Date }
        set { UserDefaults.standard.set(newValue, forKey: "updateLastPostTranscriptionReminderDate") }
    }

    private let releasesURL = URL(string: "https://api.github.com/repos/zachlatta/freeflow/releases?per_page=100")!
    private let stabilityBufferDays: TimeInterval = 3
    private let checkIntervalSeconds: TimeInterval = 7 * 24 * 60 * 60 // 7 days
    private let postTranscriptionReminderInterval: TimeInterval = 24 * 60 * 60 // 1 day
    private var periodicTimer: Timer?

    private init() {
        lastCheckDate = UserDefaults.standard.object(forKey: "updateLastCheckDate") as? Date
    }

    // MARK: - Periodic Checks

    func startPeriodicChecks() {
        // Initial check after 5 second delay
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                if self.shouldAutoCheck() {
                    await self.checkForUpdates(userInitiated: false)
                }
            }
        }

        // Re-evaluate hourly (handles sleep/wake)
        periodicTimer?.invalidate()
        periodicTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                if self.shouldAutoCheck() {
                    await self.checkForUpdates(userInitiated: false)
                }
            }
        }
        // Exact firing time does not matter for an hourly check; tolerance
        // lets the system coalesce the wakeup with other timers to save power.
        periodicTimer?.tolerance = 300
    }

    private func shouldAutoCheck() -> Bool {
        guard autoCheckEnabled else { return false }
        guard let lastCheck = lastCheckDate else { return true }
        return Date().timeIntervalSince(lastCheck) > checkIntervalSeconds
    }

    // MARK: - Check for Updates

    @MainActor
    func checkForUpdates(userInitiated: Bool) async {
        let currentBuildTag = Bundle.main.infoDictionary?["FreeFlowBuildTag"] as? String
        let currentVersionString = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"

        // Dev builds (no embedded tag): skip auto-checks, but allow manual checks
        if !userInitiated && currentBuildTag == nil {
            return
        }

        isChecking = true
        defer { isChecking = false }

        do {
            var request = URLRequest(url: releasesURL)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.cachePolicy = .reloadIgnoringLocalCacheData

            let (data, response) = try await URLSession.shared.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse else {
                if userInitiated { showErrorAlert("Could not reach GitHub.") }
                return
            }

            // 404 means no releases exist yet
            if httpResponse.statusCode == 404 {
                lastCheckDate = Date()
                updateAvailable = false
                latestRelease = nil
                latestReleaseVersion = ""
                latestReleaseDate = ""
                if userInitiated { showUpToDateAlert() }
                return
            }

            guard (200..<300).contains(httpResponse.statusCode) else {
                if userInitiated { showErrorAlert("GitHub returned status \(httpResponse.statusCode).") }
                return
            }

            let decoder = JSONDecoder()
            let releases = try decoder.decode([GitHubRelease].self, from: data)
            lastCheckDate = Date()

            guard let currentVersion = SemanticVersion(currentVersionString) else {
                updateAvailable = false
                if userInitiated {
                    showErrorAlert("The current app version does not use semantic versioning.")
                }
                return
            }

            let semanticReleases = releaseCandidates(from: releases)
            guard let latestSemanticRelease = semanticReleases.last else {
                updateAvailable = false
                latestRelease = nil
                latestReleaseVersion = ""
                latestReleaseDate = ""
                if userInitiated {
                    showErrorAlert("No semantic version release was found.")
                }
                return
            }

            let latestVersion = latestSemanticRelease.version
            let release = latestSemanticRelease.release
            let includedReleases = semanticReleases
                .filter { currentVersion < $0.version && $0.version <= latestVersion }
                .map(\.release)
            latestRelease = releaseWithAggregatedNotes(latest: release, includedReleases: includedReleases)
            latestReleaseVersion = latestSemanticRelease.versionString
            latestReleaseDate = latestSemanticRelease.releaseDateString

            // If this is the same or an older semantic version, no update is available.
            if let currentTag = currentBuildTag, release.tagName == currentTag {
                updateAvailable = false
                if userInitiated { showUpToDateAlert() }
                return
            }

            if latestVersion <= currentVersion {
                updateAvailable = false
                if userInitiated { showUpToDateAlert() }
                return
            }

            // Check stability buffer (3 days since published)
            let daysSincePublished = Date().timeIntervalSince(latestSemanticRelease.publishedDate) / (24 * 60 * 60)
            if daysSincePublished < stabilityBufferDays {
                if !userInitiated {
                    // Auto-check: silently skip, too new
                    updateAvailable = false
                    return
                }
                // Manual check: let user know and offer the update anyway
                updateAvailable = true
                showRecentReleaseAlert(daysSincePublished: daysSincePublished)
                return
            }

            // Check if user skipped this version (only for auto checks)
            if !userInitiated && skippedVersion == release.tagName {
                updateAvailable = false
                return
            }

            updateAvailable = true

            if userInitiated {
                showUpdateAlert()
            }
        } catch {
            if userInitiated {
                showErrorAlert("Failed to check for updates: \(error.localizedDescription)")
            }
        }
    }

    private func releaseCandidates(from releases: [GitHubRelease]) -> [SemanticRelease] {
        releases.compactMap { release in
            guard let version = SemanticVersion(release.tagName),
                  let publishedDate = releasePublishedDate(from: release.publishedAt) else {
                return nil
            }

            return SemanticRelease(
                release: release,
                version: version,
                versionString: normalizedVersionString(from: release.tagName),
                publishedDate: publishedDate,
                releaseDateString: displayDateString(from: publishedDate)
            )
        }
        .sorted { lhs, rhs in
            if lhs.version == rhs.version {
                return lhs.publishedDate < rhs.publishedDate
            }
            return lhs.version < rhs.version
        }
    }

    private func releaseWithAggregatedNotes(latest: GitHubRelease, includedReleases: [GitHubRelease]) -> GitHubRelease {
        GitHubRelease(
            tagName: latest.tagName,
            name: latest.name,
            body: aggregatedReleaseNotes(from: includedReleases) ?? latest.body,
            htmlUrl: latest.htmlUrl,
            publishedAt: latest.publishedAt,
            assets: latest.assets
        )
    }

    private func aggregatedReleaseNotes(from releases: [GitHubRelease]) -> String? {
        let notes = releases.reversed().compactMap { releaseNotesBody(from: $0.body) }
        guard !notes.isEmpty else { return nil }
        return notes.joined(separator: "\n\n")
    }

    private func releasePublishedDate(from value: String) -> Date? {
        let iso8601 = ISO8601DateFormatter()
        iso8601.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let iso8601Basic = ISO8601DateFormatter()
        iso8601Basic.formatOptions = [.withInternetDateTime]

        return iso8601.date(from: value) ?? iso8601Basic.date(from: value)
    }

    private func displayDateString(from date: Date) -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.dateStyle = .medium
        dateFormatter.timeStyle = .none
        return dateFormatter.string(from: date)
    }

    private func normalizedVersionString(from tagName: String) -> String {
        tagName.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(
            of: "^v",
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
    }

    func shouldShowPostTranscriptionReminder() -> Bool {
        guard updateAvailable,
              let release = latestRelease,
              updateStatus == .idle,
              skippedVersion != release.tagName else {
            return false
        }

        guard lastPostTranscriptionReminderVersion == release.tagName,
              let lastReminder = lastPostTranscriptionReminderDate else {
            return true
        }

        return Date().timeIntervalSince(lastReminder) > postTranscriptionReminderInterval
    }

    func markPostTranscriptionReminderShown() {
        guard let release = latestRelease else { return }
        lastPostTranscriptionReminderVersion = release.tagName
        lastPostTranscriptionReminderDate = Date()
    }

    private func suppressPostTranscriptionReminder(for tagName: String) {
        lastPostTranscriptionReminderVersion = tagName
        lastPostTranscriptionReminderDate = Date()
    }

    private func clearAvailableUpdate() {
        updateAvailable = false
        latestRelease = nil
        latestReleaseVersion = ""
        latestReleaseDate = ""
    }

    // MARK: - Alerts

    func showUpdateAlert() {
        guard let release = latestRelease else { return }

        let alert = NSAlert()
        alert.messageText = "A New Version is Available"
        let versionText = latestReleaseVersion.isEmpty ? release.tagName : "v\(latestReleaseVersion)"
        alert.informativeText = "\(AppName.displayName) \(versionText) was released \(latestReleaseDate).\n\nOpen the release page to download and install it yourself."
        alert.alertStyle = .informational
        alert.icon = NSApp.applicationIconImage
        alert.addButton(withTitle: "Open Release Page")
        alert.addButton(withTitle: "What's New")
        alert.addButton(withTitle: "Remind Me Later")
        alert.addButton(withTitle: "Skip This Version")

        let response = alert.runModal()
        switch response {
        case .alertFirstButtonReturn:
            openReleasePage(release: release)
        case .alertSecondButtonReturn:
            showReleaseNotes(for: release)
            showUpdateAlert()
        case .alertThirdButtonReturn:
            suppressPostTranscriptionReminder(for: release.tagName)
        case NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertThirdButtonReturn.rawValue + 1):
            skippedVersion = release.tagName
            clearAvailableUpdate()
        default:
            break
        }
    }

    private func showRecentReleaseAlert(daysSincePublished: Double) {
        guard let release = latestRelease else { return }

        let hoursAgo = Int(daysSincePublished * 24)
        let ageText = hoursAgo < 1 ? "less than an hour ago" : hoursAgo < 24 ? "\(hoursAgo) hour\(hoursAgo == 1 ? "" : "s") ago" : "\(Int(daysSincePublished)) day\(Int(daysSincePublished) == 1 ? "" : "s") ago"

        let alert = NSAlert()
        alert.messageText = "New Release Available"
        let versionText = latestReleaseVersion.isEmpty ? release.tagName : "v\(latestReleaseVersion)"
        alert.informativeText = "\(AppName.displayName) \(versionText) was released \(ageText). It's very recent — you can install it now or wait a few days for stability.\n\nWould you like to open the release page?"
        alert.alertStyle = .informational
        alert.icon = NSApp.applicationIconImage
        alert.addButton(withTitle: "Open Release Page")
        alert.addButton(withTitle: "What's New")
        alert.addButton(withTitle: "Wait")

        let response = alert.runModal()
        switch response {
        case .alertFirstButtonReturn:
            openReleasePage(release: release)
        case .alertSecondButtonReturn:
            showReleaseNotes(for: release)
            showRecentReleaseAlert(daysSincePublished: daysSincePublished)
        default:
            suppressPostTranscriptionReminder(for: release.tagName)
            updateAvailable = false
        }
    }

    func showUpToDateAlert() {
        let alert = NSAlert()
        alert.messageText = "You're Up to Date"
        alert.informativeText = "You're running the latest version of \(AppName.displayName)."
        alert.alertStyle = .informational
        alert.icon = NSApp.applicationIconImage
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    func showReleaseNotes() {
        guard let release = latestRelease else { return }
        showReleaseNotes(for: release)
    }

    private func showReleaseNotes(for release: GitHubRelease) {
        let alert = NSAlert()
        let versionText = latestReleaseVersion.isEmpty ? release.tagName : "v\(latestReleaseVersion)"
        alert.messageText = "What's New in \(AppName.displayName) \(versionText)"
        alert.informativeText = "Release notes from GitHub."
        alert.alertStyle = .informational
        alert.icon = NSApp.applicationIconImage
        alert.accessoryView = releaseNotesView(text: releaseNotesText(for: release))
        alert.addButton(withTitle: "OK")

        if let releaseURL = URL(string: release.htmlUrl) {
            alert.addButton(withTitle: "Open on GitHub")
            let response = alert.runModal()
            if response == .alertSecondButtonReturn {
                NSWorkspace.shared.open(releaseURL)
            }
        } else {
            alert.runModal()
        }
    }

    private func releaseNotesText(for release: GitHubRelease) -> String {
        guard let body = releaseNotesBody(from: release.body) else {
            return "No release notes were published for this version."
        }

        return body
    }

    private func releaseNotesBody(from body: String?) -> String? {
        guard let body = body?.trimmingCharacters(in: .whitespacesAndNewlines),
              !body.isEmpty else {
            return nil
        }

        if let downloadRange = body.range(of: "\n## Download") {
            let notes = String(body[..<downloadRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            return notes.isEmpty ? nil : notes
        }

        return body
    }

    private func releaseNotesView(text: String) -> NSView {
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 520, height: 280))
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder

        let textView = NSTextView(frame: scrollView.bounds)
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.textColor = .textColor
        textView.font = .systemFont(ofSize: NSFont.systemFontSize)
        textView.textContainerInset = NSSize(width: 10, height: 10)
        textView.textStorage?.setAttributedString(releaseNotesAttributedString(from: text))

        scrollView.documentView = textView
        return scrollView
    }

    private func releaseNotesAttributedString(from text: String) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let bodyFont = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let bulletFont = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let headingFont = NSFont.boldSystemFont(ofSize: NSFont.systemFontSize + 3)
        let subheadingFont = NSFont.boldSystemFont(ofSize: NSFont.systemFontSize + 1)
        let baseParagraph = NSMutableParagraphStyle()
        baseParagraph.lineSpacing = 2
        baseParagraph.paragraphSpacing = 6

        let bulletParagraph = NSMutableParagraphStyle()
        bulletParagraph.lineSpacing = 2
        bulletParagraph.paragraphSpacing = 4
        bulletParagraph.firstLineHeadIndent = 0
        bulletParagraph.headIndent = 16

        for rawLine in text.components(separatedBy: .newlines) {
            let trimmedLine = rawLine.trimmingCharacters(in: .whitespaces)
            let font: NSFont
            let paragraphStyle: NSParagraphStyle
            let renderedLine: String

            if trimmedLine.hasPrefix("### ") {
                font = subheadingFont
                paragraphStyle = baseParagraph
                renderedLine = String(trimmedLine.dropFirst(4))
            } else if trimmedLine.hasPrefix("## ") {
                font = headingFont
                paragraphStyle = baseParagraph
                renderedLine = String(trimmedLine.dropFirst(3))
            } else if trimmedLine.hasPrefix("- ") {
                font = bulletFont
                paragraphStyle = bulletParagraph
                renderedLine = "• \(trimmedLine.dropFirst(2))"
            } else {
                font = bodyFont
                paragraphStyle = baseParagraph
                renderedLine = rawLine
            }

            result.append(inlineMarkdownAttributedString(
                from: renderedLine,
                font: font,
                paragraphStyle: paragraphStyle
            ))
            result.append(NSAttributedString(string: "\n"))
        }

        return result
    }

    private func inlineMarkdownAttributedString(
        from text: String,
        font: NSFont,
        paragraphStyle: NSParagraphStyle
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()
        var remaining = text[...]

        while let markerRange = remaining.range(of: "**") {
            appendPlainMarkdownText(
                String(remaining[..<markerRange.lowerBound]),
                to: result,
                font: font,
                paragraphStyle: paragraphStyle
            )

            let boldStart = markerRange.upperBound
            guard let boldEndRange = remaining[boldStart...].range(of: "**") else {
                appendPlainMarkdownText(
                    String(remaining[markerRange.lowerBound...]),
                    to: result,
                    font: font,
                    paragraphStyle: paragraphStyle
                )
                return result
            }

            let boldText = String(remaining[boldStart..<boldEndRange.lowerBound])
            let boldFont = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
            appendPlainMarkdownText(
                boldText,
                to: result,
                font: boldFont,
                paragraphStyle: paragraphStyle
            )
            remaining = remaining[boldEndRange.upperBound...]
        }

        appendPlainMarkdownText(String(remaining), to: result, font: font, paragraphStyle: paragraphStyle)
        return result
    }

    private func appendPlainMarkdownText(
        _ text: String,
        to result: NSMutableAttributedString,
        font: NSFont,
        paragraphStyle: NSParagraphStyle
    ) {
        result.append(NSAttributedString(
            string: text,
            attributes: [
                .font: font,
                .foregroundColor: NSColor.textColor,
                .paragraphStyle: paragraphStyle
            ]
        ))
    }

    private func showErrorAlert(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Update Check Failed"
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.icon = NSApp.applicationIconImage
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    // MARK: - Manual update

    /// Opens the release page so the user installs the update themselves.
    ///
    /// The previous implementation downloaded the first `.dmg` in the release, checked no
    /// HTTP status, content length, hash, bundle identifier, version, signature, signer, or
    /// notarization, mounted it with `hdiutil -noverify`, and replaced the running
    /// application. That artifact-trust boundary is Milestone 12 work and cannot be
    /// specified until the update repository, release channel, signed-manifest trust root,
    /// key rotation policy, and rollback floor are frozen. Until then this app performs no
    /// self-replacement. See `local/research/decision-gate-a.md`.
    func openReleasePage(release: GitHubRelease) {
        guard let url = URL(string: release.htmlUrl) else { return }
        NSWorkspace.shared.open(url)
    }
}
