import AppKit
import CryptoKit
import PacerCore
import PacerMacSupport
import SwiftUI
import WebKit

/// One module's account credits, with a separate sign-in profile for each site.
@MainActor final class HarnessAccountConnection: ObservableObject {
    let provider: AgentProvider
    /// The last bill read, kept through a failed refresh so the bar dims it.
    @Published private(set) var credits: HarnessAccountCredits?
    @Published private(set) var reading: HarnessAccountCredits.Reading?
    @Published private(set) var state: HarnessAccountCredits.State = .signIn
    @Published private(set) var busy = false
    /// Called on the main actor after every change to the credits or state.
    var onChange: (() -> Void)?
    /// Called when the user signs out or switches accounts: the next reading
    /// may belong to someone else, so earlier notices no longer apply.
    var onAccountReset: (() -> Void)?

    private let definition: HarnessAccountCreditsDefinition
    private var enabled = false
    private let site: HarnessAccountCreditsDefinition.Site
    private let nativeSession: MacNativeAccountSession<HarnessAccountCredits>?
    private var operation: Task<Void, Never>?
    private var scheduled: Task<Void, Never>?
    private var profileClear: Task<Void, Never>?
    private var login: HarnessAccountLogin?
    private var revision = 0
    private let defaults: UserDefaults

    /// Each credits module signs in on its own single site.
    init(provider: AgentProvider, definition: HarnessAccountCreditsDefinition, defaults: UserDefaults) {
        self.provider = provider; self.definition = definition; self.defaults = defaults
        site = definition.sites[0]
        if provider == .workbuddy || provider == .workbuddyAI {
            nativeSession = MacNativeAccountSession(
                workBuddyStore: MacCredentialStore.nativeAccount(provider: provider, site: site.id), china: provider == .workbuddy)
        } else {
            nativeSession = nil
        }
    }

    var siteHost: String { site.url.host ?? "" }
    private var key: String { provider.rawValue + "AccountConnected." + site.id }
    /// One profile per module and site, so signing out of one leaves the others.
    private var dataStore: WKWebsiteDataStore {
        let digest = Array(SHA256.hash(data: Data(("pacer-account|" + provider.rawValue + "|" + site.id).utf8)))
        let uuid = UUID(uuid: (digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6] & 0x0f | 0x40, digest[7],
                               digest[8] & 0x3f | 0x80, digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]))
        return WKWebsiteDataStore(forIdentifier: uuid)
    }
    var signedIn: Bool { defaults.bool(forKey: key) || reading != nil }
    var canDisconnect: Bool { signedIn }

    /// - Parameter keepsReading: the module stays on and only pauses, as for
    ///   sleep: the last bill stays, and a failed read after waking dims it.
    func configure(enabled: Bool, keepsReading: Bool = false) {
        guard self.enabled != enabled else { return }
        if enabled || keepsReading { halt() } else { stop() }
        self.enabled = enabled
        if enabled, defaults.bool(forKey: key) { refresh() }
    }

    func refresh() {
        guard enabled, !busy, defaults.bool(forKey: key) else { return }
        Energy.live?.hit(.quotaStart, .workBuddyCredits)
        begin { [weak self] current in
            guard let self else { return }
            let result = try? await readCredits()
            guard revision == current, !Task.isCancelled else { return }
            apply(result)
        }
    }

    private func readCredits() async throws -> HarnessAccountCredits? {
        let origin = site.url
        let browserRead = { @MainActor in
            await HarnessAccountBrowserRead().read(origin: origin, script: self.definition.summaryScript, store: self.dataStore)
        }
        guard let nativeSession else { return await browserRead() }
        return switch try await nativeSession.read(extract: { try await Self.extractCredential(origin: origin, store: self.dataStore) },
            browser: { _ in
                guard let credits = await browserRead() else { return .offline }
                if credits.state == .signIn { return .signedOut }
                return credits.reading() == nil ? .invalid : .ready(credits)
            }, restoreCookies: { try await Self.restoreCookies($0, origin: origin, store: self.dataStore) }) {
        case .ready(let credits): credits
        case .signedOut: HarnessAccountCredits(state: .signIn, remaining: nil, total: nil, reserved: nil,
                                               plan: nil, cycle: nil, expiration: nil)
        case .offline, .invalid: nil
        }
    }

    private static func extractCredential(origin: URL, store: WKWebsiteDataStore) async throws -> MacAccountCredential? {
        let cookies = await store.httpCookieStore.allCookies().map(MacAccountCookie.init).filter { $0.belongs(to: origin) }
        try Task.checkCancellation()
        guard !cookies.isEmpty else { return nil }
        let (selected, userAgent) = try await HarnessAccountBrowserRead().accountContext(origin: origin, store: store)
        return MacAccountCredential(selectedAccount: selected, cookies: cookies, userAgent: userAgent)
    }

    private static func restoreCookies(_ cookies: [MacAccountCookie], origin: URL, store: WKWebsiteDataStore) async throws {
        let jar = store.httpCookieStore
        let existing = await jar.allCookies()
        let replacement = Dictionary(cookies.filter { $0.belongs(to: origin) }.map { ($0.key, $0) },
                                     uniquingKeysWith: { _, last in last })
        var unchanged: Set<MacAccountCookie.Key> = []
        for cookie in existing {
            try Task.checkCancellation()
            let saved = MacAccountCookie(cookie)
            guard saved.belongs(to: origin) else { continue }
            if saved == replacement[saved.key] { unchanged.insert(saved.key) }
            else if replacement[saved.key] == nil { await jar.deleteCookie(cookie) }
        }
        for (key, saved) in replacement where !unchanged.contains(key) {
            try Task.checkCancellation()
            if let cookie = saved.httpCookie { await jar.setCookie(cookie) }
        }
    }

    /// The window closes by itself once credits can be read. Switching
    /// accounts signs the current one out first, or it would read at once.
    func connect(switching: Bool = false) {
        guard enabled else { return }
        if let login { login.front(); return }
        guard switching || !busy else { return }
        halt()
        nativeSession?.clear()
        defaults.removeObject(forKey: key)
        update(nil, .signIn)
        if switching { onAccountReset?() }
        let store = dataStore
        let panel = HarnessAccountLogin(provider: provider, origin: site.url, loginPath: definition.loginPath,
                                        script: definition.summaryScript, store: store)
        login = panel
        begin { [weak self] current in
            guard let self else { return }
            if switching {
                await clearProfile(store)
            } else {
                await profileClear?.value
            }
            guard revision == current, !Task.isCancelled else { return }
            let result = await panel.signIn()
            guard revision == current, !Task.isCancelled else { return }
            login = nil
            if let result {
                let origin = site.url
                defaults.set(true, forKey: key)
                apply(result)
                try? await nativeSession?.capture { try await Self.extractCredential(origin: origin, store: store) }
            }
        }
    }

    func disconnect() {
        guard enabled, profileClear == nil else { return }
        halt()
        nativeSession?.clear()
        defaults.removeObject(forKey: key)
        update(nil, .signIn)
        onAccountReset?()
        let store = dataStore
        begin { [weak self] _ in await self?.clearProfile(store) }
    }

    private func clearProfile(_ store: WKWebsiteDataStore) async {
        if let profileClear { await profileClear.value; return }
        let task = Task { @MainActor [nativeSession] in
            await nativeSession?.waitForRead()
            await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        }
        profileClear = task
        await task.value
        profileClear = nil
    }

    func stop() {
        enabled = false
        halt()
        update(nil, .signIn)
    }

    /// Pauses for sleep; the last bill stays until a read replaces or dims it.
    func suspend() {
        enabled = false
        halt()
    }

    private func halt() {
        revision &+= 1
        nativeSession?.cancel()
        operation?.cancel(); operation = nil
        scheduled?.cancel(); scheduled = nil
        login?.close(); login = nil
        busy = false
    }

    /// Demo credits, with no account behind them.
    func showDemo(_ demo: HarnessAccountCredits?) {
        stop()
        update(demo?.reading() == nil ? nil : demo, demo?.reading() == nil ? .signIn : .ready)
    }

    private func begin(_ body: @escaping @MainActor (Int) async -> Void) {
        guard operation == nil else { return }
        busy = true
        let current = revision
        operation = Task { @MainActor [weak self] in
            await body(current)
            guard let self, revision == current else { return }
            operation = nil; busy = false
        }
    }

    /// Reads in a row that failed; the next try waits longer each time.
    private var failures = 0

    private func apply(_ result: HarnessAccountCredits?) {
        let energy = Energy.live?.span(.apply, .workBuddyCredits)
        defer { energy?() }
        failures = result?.reading() != nil || result?.state == .signIn ? 0 : failures + 1
        if result?.reading() != nil { update(result, .ready) }
        // An expired session needs signing in again, so the button returns.
        else if result?.state == .signIn { defaults.removeObject(forKey: key); update(nil, .signIn) }
        // A failed read keeps the last bill, dimmed.
        else { update(credits, .unavailable) }
        schedule()
    }

    /// Publishes and reports a change only when the bill or state differs,
    /// so starting, stopping or a repeated read stays quiet.
    private func update(_ value: HarnessAccountCredits?, _ next: HarnessAccountCredits.State) {
        guard value != credits || next != state else { return }
        credits = value; reading = value?.reading(); state = next
        onChange?()
    }

    /// Seconds until the next read, as on Windows: every two minutes while
    /// readings come in; after a failure 5, 10, then 20 minutes, and at most 30.
    static func nextRead(state: HarnessAccountCredits.State, failures: Int) -> Int {
        guard state != .ready else { return 120 }
        return min(1_800, 300 << max(0, min(failures, 4) - 1))
    }

    /// How often the sign-in window checks for credits: quickly while the
    /// user is likely signing in, then less often.
    static func loginCheckInterval(after elapsed: TimeInterval) -> Duration { elapsed < 120 ? .seconds(3) : .seconds(10) }

    /// The sign-in window opens a few popups for a sign-in step, often blank
    /// at first and then loading their https page; others stay closed.
    static func opensLoginPopup(_ url: URL?, open: Int) -> Bool {
        let scheme = url?.scheme?.lowercased()
        return open < 4 && (scheme == nil || scheme == "https" || scheme == "about")
    }

    private func schedule() {
        scheduled?.cancel(); scheduled = nil
        guard enabled, state != .signIn, defaults.bool(forKey: key) else { return }
        let seconds = Self.nextRead(state: state, failures: failures)
        scheduled = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { self?.refresh() }
        }
    }
}

/// Same-origin blank reader in an isolated content world.
@MainActor private final class HarnessAccountBrowserRead: NSObject, WKNavigationDelegate {
    private var view: WKWebView?
    private var origin = URL(fileURLWithPath: "/")
    private var script = ""
    private var reply: CheckedContinuation<Any?, Never>?
    private var deadline: Task<Void, Never>?

    func read(origin: URL, script: String, store: WKWebsiteDataStore) async -> HarnessAccountCredits? {
        guard let value = await evaluate(origin: origin, script: script, store: store), JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
        return try? JSONDecoder().decode(HarnessAccountCredits.self, from: data)
    }

    func accountContext(origin: URL, store: WKWebsiteDataStore) async throws -> (selected: String?, userAgent: String?) {
        let script = """
        return { selected: localStorage.getItem('CODEBUDDY_IDE_SELECTED_ACCOUNT_ID'), userAgent: navigator.userAgent };
        """
        let value = await evaluate(origin: origin, script: script, store: store)
        try Task.checkCancellation()
        guard let fields = value as? [String: Any] else { throw URLError(.cannotParseResponse) }
        return (fields["selected"] as? String, fields["userAgent"] as? String)
    }

    private func evaluate(origin: URL, script: String, store: WKWebsiteDataStore) async -> Any? {
        guard !Task.isCancelled else { return nil }
        self.origin = origin; self.script = script
        let config = WKWebViewConfiguration(); config.websiteDataStore = store
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let browser = WKWebView(frame: .zero, configuration: config)
        view = browser; browser.navigationDelegate = self
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                reply = continuation
                if Task.isCancelled { finish(nil); return }
                deadline = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(20))
                    if !Task.isCancelled { self?.finish(nil) }
                }
                let csp = "default-src 'none'; connect-src https://" + (origin.host ?? "")
                browser.loadHTMLString("<!doctype html><meta http-equiv='Content-Security-Policy' content=\"\(csp)\"><title>Pacer</title>", baseURL: origin)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(nil) }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webView.callAsyncJavaScript(script, in: nil, in: .defaultClient) { [weak self] result in
            MainActor.assumeIsolated { self?.finish(try? result.get()) }
        }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { finish(nil) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { finish(nil) }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let url = navigationAction.request.url
        decisionHandler(url == origin || url?.absoluteString == "about:blank" ? .allow : .cancel)
    }
    private func finish(_ value: Any?) {
        deadline?.cancel(); deadline = nil
        view?.navigationDelegate = nil; view?.stopLoading(); view = nil
        reply?.resume(returning: value); reply = nil
    }
}

/// The sign-in window, like Claude's and DeepSeek's: the shared banner above
/// the site's page. Credits are read through the window's own profile every
/// few seconds, wherever the page has gone (a QR or third-party step included),
/// and the first reading confirms the sign-in and closes the window.
@MainActor private final class HarnessAccountLogin: NSObject, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate {
    private let provider: AgentProvider
    private let origin: URL
    private let loginPath: String
    private let script: String
    private let store: WKWebsiteDataStore
    private let banner = WebLoginBannerState()
    private var window: NSWindow?
    private var browser: WKWebView?
    private var popups: [NSWindow] = []
    private var result: CheckedContinuation<HarnessAccountCredits?, Never>?
    private var polling: Task<Void, Never>?
    private var autoClose: Task<Void, Never>?
    private var signedIn: HarnessAccountCredits?

    init(provider: AgentProvider, origin: URL, loginPath: String, script: String, store: WKWebsiteDataStore) {
        self.provider = provider; self.origin = origin; self.loginPath = loginPath; self.script = script; self.store = store
    }

    private var loginURL: URL { origin.appendingPathComponent(loginPath) }

    func signIn() async -> HarnessAccountCredits? {
        await withCheckedContinuation { continuation in
            result = continuation
            let config = WKWebViewConfiguration(); config.websiteDataStore = store
            let page = WKWebView(frame: .zero, configuration: config)
            page.navigationDelegate = self; page.uiDelegate = self; browser = page
            let family = provider.rawValue + ".login."
            let copy = WebLoginBanner.Copy(prompt: L10n.text(family + "prompt"), promptDetail: L10n.text(family + "prompt_detail"),
                signedIn: L10n.text(family + "signed_in"), signedInDetail: L10n.text(family + "signed_in_detail"))
            let strip = NSHostingView(rootView: WebLoginBanner(provider: provider, copy: copy, state: banner,
                onReload: { [weak self] in self?.reloadPage() },
                onLater: { [weak self] in self?.window?.performClose(nil) },
                onDone: { [weak self] in self?.finish() }))
            let panel = makeWindow()
            panel.contentView = NSView.webLoginContainer(banner: strip, page: page)
            window = panel
            let opened = Date()
            polling = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: HarnessAccountConnection.loginCheckInterval(after: Date().timeIntervalSince(opened)))
                    guard let self, !Task.isCancelled else { return }
                    await self.check()
                }
            }
            page.load(URLRequest(url: loginURL))
            panel.center(); panel.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        }
    }
    func close() { window?.close() }
    func front() {
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func makeWindow() -> NSWindow {
        let available = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1024, height: 900)
        let frame = CGRect(x: 0, y: 0, width: min(760, max(420, available.width - 80)), height: min(720, max(400, available.height - 100)))
        let panel = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        panel.title = title(host: origin.host)
        panel.minSize = CGSize(width: 420, height: 400)
        panel.isReleasedWhenClosed = false; panel.delegate = self
        return panel
    }
    private func title(host: String?) -> String { L10n.text(provider.rawValue + ".login.title") + " · " + (host ?? "") }

    private func reloadPage() {
        guard let browser else { return }
        if banner.phase == .loadFailed { banner.phase = .prompt }
        // A failed first load leaves nothing to reload.
        if browser.url == nil { browser.load(URLRequest(url: loginURL)) } else { browser.reload() }
    }

    /// One reading through the window's profile; the first one that has
    /// credits shows the confirmation, then closes the window shortly after.
    private func check() async {
        guard window != nil, signedIn == nil else { return }
        let credits = await HarnessAccountBrowserRead().read(origin: origin, script: script, store: store)
        guard window != nil, signedIn == nil, let credits, credits.reading() != nil else { return }
        signedIn = credits
        banner.phase = .signedIn
        polling?.cancel(); polling = nil
        autoClose = Task { @MainActor [weak self] in
            try? await Task.sleep(for: WebLoginBanner.autoCloseDelay)
            guard !Task.isCancelled else { return }
            self?.finish()
        }
    }

    /// Done, the automatic close and closing the window by hand return the
    /// confirmed reading; closing it before one returns nothing.
    private func finish() {
        guard let credits = signedIn else { return }
        result?.resume(returning: credits); result = nil
        close()
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        if closing !== window { popups.removeAll { $0 === closing }; return }
        polling?.cancel(); polling = nil
        autoClose?.cancel(); autoClose = nil
        for popup in popups { popup.delegate = nil; popup.close() }
        popups.removeAll()
        browser?.stopLoading(); browser?.navigationDelegate = nil; browser?.uiDelegate = nil; browser = nil
        window = nil
        // Closed by hand after a confirmed reading: that reading counts, as on Windows.
        result?.resume(returning: signedIn); result = nil
    }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let scheme = navigationAction.request.url?.scheme?.lowercased()
        decisionHandler(scheme == "https" || scheme == "about" ? .allow : .cancel)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === browser else { return }
        window?.title = title(host: webView.url?.host ?? origin.host)
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        guard webView === browser, banner.phase == .prompt, (error as NSError).code != NSURLErrorCancelled else { return }
        banner.phase = .loadFailed
    }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard HarnessAccountConnection.opensLoginPopup(navigationAction.request.url, open: popups.count) else { return nil }
        let panel = makeWindow(), page = WKWebView(frame: .zero, configuration: configuration)
        page.navigationDelegate = self; page.uiDelegate = self
        panel.contentView = page; popups.append(panel); panel.makeKeyAndOrderFront(nil)
        return page
    }
    func webViewDidClose(_ webView: WKWebView) { webView.window?.close() }
}
