import SwiftUI
import WebKit

// MARK: - Drop's own YouTube login

/// The YouTube login Drop gets from its own sign-in window, kept as a cookie file that only Drop reads
/// (yt-dlp `--cookies <file>`). No browser, no Full Disk Access and no keychain are involved.
enum DropCookieJar {
    /// Tests point this at a temporary file so they never touch a real login.
    nonisolated(unsafe) static var overrideURL: URL?
    private nonisolated static let lock = NSLock()

    nonisolated static var url: URL {
        overrideURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Drop", isDirectory: true)
            .appendingPathComponent("youtube-cookies.txt")
    }

    nonisolated static var exists: Bool { FileManager.default.fileExists(atPath: url.path) }

    /// Writes the file (owner-only permissions) by replacing it whole, so a reader never sees half of one.
    nonisolated static func write(_ text: String, locked: Bool = false) throws {
        if !locked { lock.lock() }
        defer { if !locked { lock.unlock() } }
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temp = url.appendingPathExtension("tmp")
        try? fm.removeItem(at: temp)
        try text.write(to: temp, atomically: false, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
        try? fm.removeItem(at: url)
        try fm.moveItem(at: temp, to: url)
    }

    /// What the cookie file holds, for the log: how many cookies, and when the login ones run out. Never any value.
    nonisolated static func summary() -> String {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return "none" }
        let loginNames: Set<String> = ["SAPISID", "__Secure-3PAPISID", "__Secure-3PSID", "LOGIN_INFO"]
        var count = 0
        var expiries: [Int] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            var line = Substring(rawLine)
            if line.hasPrefix("#HttpOnly_") { line = line.dropFirst("#HttpOnly_".count) } else if line.hasPrefix("#") { continue }
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count >= 7 else { continue }
            count += 1
            if loginNames.contains(String(fields[5])), let expiry = Int(fields[4]) { expiries.append(expiry) }
        }
        guard let first = expiries.min(), let last = expiries.max() else { return "Drop's file has \(count) cookies but NO login cookies" }
        let day = ISO8601DateFormatter()
        day.formatOptions = [.withFullDate]
        let (a, b) = (day.string(from: Date(timeIntervalSince1970: TimeInterval(first))), day.string(from: Date(timeIntervalSince1970: TimeInterval(last))))
        return "Drop login present (\(count) cookies, login cookies expire \(a == b ? a : "\(a) to \(b)"))"
    }

    nonisolated static func delete() {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.removeItem(at: url)
    }

    /// A private copy for ONE yt-dlp run. yt-dlp rewrites the cookie file it is given when it exits, so
    /// runs that overlap must never share one.
    nonisolated static func makeRunCopy() -> URL? {
        lock.lock(); defer { lock.unlock() }
        guard exists else { return nil }
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("drop-cookies-\(UUID().uuidString).txt")
        do {
            try FileManager.default.copyItem(at: url, to: copy)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
            return copy
        } catch { return nil }
    }

    /// Keeps what a run learned (YouTube rotates cookies as they are used), but only if the copy still
    /// holds a login, so a run that ended badly can never wipe a good one.
    nonisolated static func mergeBack(_ copy: URL) {
        guard let text = try? String(contentsOf: copy, encoding: .utf8), YouTubeSignIn.hasLoginCookies(in: text) else { return }
        lock.lock(); defer { lock.unlock() }
        guard exists else { return }   // signed out while the run was going: do not bring it back
        try? write(text, locked: true)
    }
}

/// The cookie arguments for one yt-dlp run, and the clean-up after it. With Drop's own sign-in the run
/// gets a private copy of the cookie file (see `DropCookieJar.makeRunCopy`).
struct CookieRun {
    let args: [String]
    private let copy: URL?

    init(source: BrowserSource) {
        if source == .drop, let copy = DropCookieJar.makeRunCopy() {
            self.copy = copy
            self.args = ["--cookies", copy.path]
        } else if source == .drop {
            self.copy = nil
            self.args = []      // the login file is gone: run without one
        } else {
            self.copy = nil
            self.args = source.cookieArgs
        }
    }

    /// `keepChanges`: the run finished its job, so any rotated cookies are worth keeping.
    func finish(keepChanges: Bool) {
        guard let copy else { return }
        if keepChanges { DropCookieJar.mergeBack(copy) }
        try? FileManager.default.removeItem(at: copy)
    }
}

/// Whether Drop has a YouTube login, for the menu.
@MainActor
final class YouTubeAccount: ObservableObject {
    static let shared = YouTubeAccount()
    @Published private(set) var isSignedIn = DropCookieJar.exists
    func refresh() { isSignedIn = DropCookieJar.exists }
    func signOut() {
        DropCookieJar.delete()
        DropLog.write("YouTube sign-in cleared")
        refresh()
    }
}

/// The cookies in yt-dlp's file format (Netscape), limited to Google and YouTube.
enum NetscapeCookies {
    private nonisolated static let loginNames: Set<String> = ["SAPISID", "__Secure-3PAPISID", "__Secure-3PSID", "LOGIN_INFO"]

    nonisolated static func isGoogleOrYouTube(_ cookie: HTTPCookie) -> Bool {
        let domain = cookie.domain.lowercased()
        return domain.hasSuffix("google.com") || domain.hasSuffix("youtube.com")
    }

    /// True when these cookies hold a signed-in YouTube/Google session.
    nonisolated static func hasLogin(_ cookies: [HTTPCookie]) -> Bool {
        cookies.contains { isGoogleOrYouTube($0) && loginNames.contains($0.name) && !$0.value.isEmpty }
    }

    nonisolated static func make(from cookies: [HTTPCookie], now: Date = Date()) -> String {
        var lines = ["# Netscape HTTP Cookie File"]
        for cookie in cookies where isGoogleOrYouTube(cookie) {
            // A cookie with no expiry (a session cookie) gets a week, so yt-dlp does not drop it as expired.
            let expiry = Int((cookie.expiresDate ?? now.addingTimeInterval(7 * 86_400)).timeIntervalSince1970)
            let domain = (cookie.isHTTPOnly ? "#HttpOnly_" : "") + cookie.domain
            lines.append([domain, cookie.domain.hasPrefix(".") ? "TRUE" : "FALSE", cookie.path,
                          cookie.isSecure ? "TRUE" : "FALSE", String(expiry), cookie.name, cookie.value].joined(separator: "\t"))
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

// MARK: - The sign-in window

/// Drop's sign-in window for YouTube: Google's own sign-in page inside Drop. Used only when a video is
/// age-restricted, which YouTube only plays for a signed-in account.
@MainActor
final class WebSignInFlow: ObservableObject {
    static let shared = WebSignInFlow()

    enum Phase: Equatable { case loading, ready, blocked, failed, signedIn }

    @Published private(set) var isPresented = false
    @Published private(set) var phase: Phase = .loading
    /// What the page behind the window is showing, for the line under it.
    @Published private(set) var pageHost = ""
    @Published private(set) var pageTitle = ""
    /// A fresh web view for every presentation (so a cancelled attempt leaves nothing behind).
    @Published private(set) var session = UUID()
    /// Called once the login has been saved: the app opens again whatever was waiting for it.
    var onSignedIn: (() -> Void)?
    /// Called when the user chooses to carry on without signing in: the app opens the waiting links again,
    /// anonymously, so they can see for themselves what YouTube does.
    var onSkip: (() -> Void)?

    func present() {
        guard !isPresented else { return }
        DropLog.write("Sign-in window: opened")
        phase = .loading
        pageHost = ""
        pageTitle = ""
        session = UUID()
        withAnimation(.spring(response: 0.4)) { isPresented = true }
    }

    func cancel() {
        withAnimation(.spring(response: 0.4)) { isPresented = false }
    }

    func userCancelled() {
        DropLog.write("Sign-in window: cancelled")
        cancel()
    }

    func skip() {
        DropLog.write("Sign-in window: Try Without Signing In")
        cancel()
        onSkip?()
    }

    /// Safari fills in saved passwords and uses passkeys, which a window inside Drop cannot (both need
    /// Apple entitlements that only the site's own apps and browsers get).
    func useSafari() {
        DropLog.write("Sign-in window: Use Safari Instead")
        cancel()
        SetupFlow.shared.presentSignIn()
    }

    fileprivate func pageChanged(host: String, title: String) {
        pageHost = host
        pageTitle = title
    }

    fileprivate func setPhase(_ new: Phase) {
        if phase != .signedIn {
            if new != phase && (new == .blocked || new == .failed) { DropLog.write("Sign-in window: \(new == .blocked ? "Google refused the page (\"browser may not be secure\")" : "could not reach Google")") }
            phase = new
        }
    }

    /// The web view found a signed-in session: save it, show "Signed in", close, and carry on.
    fileprivate func complete(with cookies: [HTTPCookie]) {
        guard phase != .signedIn else { return }
        do { try DropCookieJar.write(NetscapeCookies.make(from: cookies)) } catch {
            DropLog.write("Sign-in window: could not save the login (\(error.localizedDescription))")
            setPhase(.blocked); return
        }
        DropLog.write("Sign-in window: signed in. YouTube sign-in: \(DropCookieJar.summary())")
        phase = .signedIn
        YouTubeAccount.shared.refresh()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 900_000_000)
            self.cancel()
            self.onSignedIn?()
        }
    }
}

struct WebSignInOverlayView: View {
    @ObservedObject var flow: WebSignInFlow

    var body: some View {
        ZStack {
            if flow.isPresented {
                Color.black.opacity(0.45).ignoresSafeArea().transition(.opacity)
                card.transition(.overlayPop)
            }
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "person.crop.circle")
                    .font(.appMono(size: 18, weight: .semibold))
                    .foregroundColor(DesignTokens.Accent.primaryLight)
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(Color.white.opacity(0.06)))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Sign in to YouTube")
                        .font(.appMono(size: 16, weight: .semibold))
                        .foregroundColor(.white.opacity(DesignTokens.Text.primary))
                    Text("This video is age-restricted. YouTube only plays it for a signed-in account.")
                        .font(.appMono(size: 11.5))
                        .foregroundColor(.white.opacity(DesignTokens.Text.secondary))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                GlassButton(label: "Cancel", icon: "xmark", tint: .white, fitContent: true) { flow.userCancelled() }
            }
            SignInWebView(flow: flow)
                .id(flow.session)
                .frame(maxWidth: .infinity)
                .frame(height: 470)
                .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
            statusLine
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                GlassButton(label: "Use Safari Instead", icon: "safari", tint: .white, fitContent: true) { flow.useSafari() }
                    .help("Safari can fill in your saved passwords and use passkeys. Drop then reads the sign-in from Safari, which needs Full Disk Access.")
                GlassButton(label: "Try Without Signing In", icon: "forward.end", tint: .white, fitContent: true) { flow.skip() }
                    .help("Closes this and opens the video again without a sign-in, so you can see what happens.")
            }
        }
        .padding(22)
        .frame(width: 520)
        .glassCard(cornerRadius: DesignTokens.Radius.large)
    }

    private var statusLine: some View {
        HStack(spacing: 8) {
            switch flow.phase {
            case .loading:
                ProgressView().controlSize(.small).scaleEffect(0.7).frame(width: 14, height: 14)
                Text("Opening Google's sign-in…")
            case .ready:
                Image(systemName: "lock.fill").accessibilityHidden(true)
                Text("Drop never sees your password.")
            case .blocked:
                Image(systemName: "exclamationmark.triangle.fill").accessibilityHidden(true)
                Text("Google would not open its sign-in page here.")
            case .failed:
                Image(systemName: "wifi.exclamationmark").accessibilityHidden(true)
                Text("Couldn't reach Google. Check your internet connection.")
            case .signedIn:
                Image(systemName: "checkmark.circle.fill").accessibilityHidden(true)
                Text("Signed in. Opening your video…")
            }
            Spacer(minLength: 0)
            if !flow.pageHost.isEmpty {
                Text(flow.pageHost).foregroundColor(.white.opacity(DesignTokens.Text.tertiary))
            }
        }
        .font(.appMono(size: 10.5))
        .foregroundColor(flow.phase == .blocked || flow.phase == .failed ? DesignTokens.Accent.warning
                         : flow.phase == .signedIn ? DesignTokens.Accent.success
                         : .white.opacity(DesignTokens.Text.secondary))
    }
}

/// A WKWebView on Google's sign-in page. Nothing is kept: the web view uses a non-persistent store, and
/// once a signed-in session shows up its cookies are saved to Drop's own file and the web session is dropped.
struct SignInWebView: NSViewRepresentable {
    let flow: WebSignInFlow

    func makeCoordinator() -> Coordinator { Coordinator(flow: flow) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // WebKit's own default user agent leaves out the "Safari" token, which makes Google treat the
        // page as an embedded app. This is still Safari's engine, so it only says so.
        configuration.applicationNameForUserAgent = "Version/18.0 Safari/605.1.15"
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.navigationDelegate = context.coordinator
        context.coordinator.attach(to: web)
        context.coordinator.begin(on: web)
        return web
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    static func dismantleNSView(_ web: WKWebView, coordinator: Coordinator) {
        coordinator.detach(from: web)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKHTTPCookieStoreObserver {
        private let flow: WebSignInFlow
        private weak var web: WKWebView?
        /// Google is more suspicious of a browser it has never seen. The first attempt in a brand-new web
        /// view often ended in "This browser may not be secure", while a second one in the same session
        /// worked, so the session is warmed up on YouTube first, as a visitor coming from YouTube's own
        /// Sign in button would be.
        private enum Stage { case warmUp, signIn }
        private var stage = Stage.warmUp
        private var retriesLeft = 1

        init(flow: WebSignInFlow) { self.flow = flow }

        func begin(on web: WKWebView) {
            web.load(URLRequest(url: URL(string: "https://www.youtube.com/")!))
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if (error as NSError).code == NSURLErrorCancelled { return }
            flow.setPhase(.failed)
        }

        func attach(to web: WKWebView) {
            self.web = web
            web.configuration.websiteDataStore.httpCookieStore.add(self)
        }

        func detach(from web: WKWebView) {
            web.configuration.websiteDataStore.httpCookieStore.remove(self)
            web.stopLoading()
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            flow.pageChanged(host: webView.url?.host ?? "", title: webView.title ?? "")
            if stage == .warmUp {
                stage = .signIn
                webView.load(URLRequest(url: BrowserSource.youTubeSignInURL))
                return
            }
            Task { @MainActor in
                let text = (try? await webView.evaluateJavaScript("document.body ? document.body.innerText.slice(0, 800) : ''") as? String) ?? ""
                let lowered = text.lowercased()
                if lowered.contains("may not be secure") || lowered.contains("disallowed_useragent") || lowered.contains("couldn't sign you in") {
                    // Once, start the sign-in over without showing the error (what "Try again" does).
                    if retriesLeft > 0 {
                        DropLog.write("Sign-in window: Google said the browser may not be secure, starting the sign-in over once")
                        retriesLeft -= 1
                        flow.setPhase(.loading)
                        webView.load(URLRequest(url: BrowserSource.youTubeSignInURL))
                    } else {
                        flow.setPhase(.blocked)
                    }
                } else {
                    flow.setPhase(.ready)
                }
                await checkForLogin()
            }
        }

        nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
            Task { @MainActor in await self.checkForLogin() }
        }

        /// Signed in once the login cookies exist and the page has reached YouTube (which finishes setting them).
        private func checkForLogin() async {
            guard let web, (web.url?.host ?? "").hasSuffix("youtube.com") else { return }
            let cookies = await web.configuration.websiteDataStore.httpCookieStore.allCookies()
            if NetscapeCookies.hasLogin(cookies) { flow.complete(with: cookies) }
        }
    }
}
