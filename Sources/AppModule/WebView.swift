import SwiftUI
import UniformTypeIdentifiers
import WebKit
import UserNotifications
import Security
#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - Keychain (user-provided OpenAI key)
enum AIKeychain {
    private static let service = "com.phase.ai"
    private static let account = "openai_user_key"

    static func loadKey() -> String? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let str = String(data: data, encoding: .utf8),
              !str.isEmpty else { return nil }
        return str
    }

    @discardableResult
    static func saveKey(_ key: String) -> Bool {
        let data = Data(key.utf8)
        let baseQuery: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ]
        // Delete any existing value, then add fresh. Avoids merge edge cases.
        SecItemDelete(baseQuery as CFDictionary)
        var addQuery = baseQuery
        addQuery[kSecValueData] = data
        addQuery[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    static func clearKey() -> Bool {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

// MARK: - Debug Logging
@inline(__always)
private func phaseLog(_ items: Any..., separator: String = " ") {
    #if DEBUG
    print(items.map { "\($0)" }.joined(separator: separator))
    #endif
}

// MARK: - Navigation Delegate for Error Logging
class WebViewNavigationDelegate: NSObject, WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        phaseLog("🔗 Navigation started:", webView.url?.absoluteString ?? "unknown")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        phaseLog("✅ Navigation finished:", webView.url?.absoluteString ?? "unknown")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        phaseLog("❌ Provisional navigation failed:", error.localizedDescription)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        phaseLog("❌ Navigation failed:", error.localizedDescription)
    }

    /// Intercept link taps that point to anything outside our local phase://
    /// scheme and hand them to Safari. The buy-me-a-coffee support links use
    /// plain https:// anchors which WKWebView would otherwise try to load
    /// inline (and silently fail under our scheme handler).
    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let url = navigationAction.request.url,
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" || scheme == "mailto" || scheme == "tel" {
            DispatchQueue.main.async {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            }
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    /// Anchors with `target="_blank"` ask WebKit for a new web view. We don't
    /// have one — open the URL externally instead.
    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url {
            DispatchQueue.main.async {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            }
        }
        return nil
    }
}

/// WKWebView that suppresses the input accessory bar (Previous/Next/Done).
/// UIKit logs auto-layout warnings every time that bar lays out inside our
/// frame, and the buttons aren't useful for our React text inputs anyway.
final class NoAccessoryWebView: WKWebView {
    override var inputAccessoryView: UIView? { nil }
}

struct WebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        
        // Set up custom URL scheme handler for phase://
        configuration.setURLSchemeHandler(LocalWebSchemeHandler(), forURLScheme: "phase")
        
        // Configure security and privacy settings
        configuration.websiteDataStore = WKWebsiteDataStore.default()
        
        // Enable JavaScript using the new API
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        
        // Prevent input accessory issues on iOS
        configuration.ignoresViewportScaleLimits = false
        
        // Allow media playback
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.allowsInlineMediaPlayback = true
        
        // Set up message handlers for native communication
        let contentController = WKUserContentController()
        contentController.add(context.coordinator, name: "iosBridge")
        contentController.add(context.coordinator, name: "phaseAI")
        contentController.add(context.coordinator, name: "phaseAIConfig")
        
        configuration.userContentController = contentController

        let webView = NoAccessoryWebView(frame: .zero, configuration: configuration)
        // Tuning for perceived responsiveness:
        // - bounces stays off so the page doesn't rubber-band onto empty space
        // - decelerationRate = fast: scroll comes to rest sooner after a flick,
        //   which feels snappier on long lists like Settings
        // - delaysContentTouches off: taps register immediately instead of
        //   waiting on the scroll-view's hold-to-pan heuristic
        // - canCancelContentTouches stays true so a scroll still wins over a
        //   long press
        webView.scrollView.bounces = false
        webView.scrollView.isScrollEnabled = true
        webView.scrollView.showsVerticalScrollIndicator = false
        webView.scrollView.showsHorizontalScrollIndicator = false
        webView.scrollView.decelerationRate = .fast
        webView.scrollView.delaysContentTouches = false
        webView.scrollView.keyboardDismissMode = .interactive

        webView.customUserAgent = "Phase-App/1.0 (iOS)"
        // Cheap insurance: drawing the WebView with opaque=true skips alpha
        // compositing, which the SwiftUI host would otherwise do.
        webView.isOpaque = true
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        
        // Add navigation delegate for error logging
        let navigationDelegate = WebViewNavigationDelegate()
        webView.navigationDelegate = navigationDelegate
        webView.uiDelegate = navigationDelegate
        context.coordinator.navigationDelegate = navigationDelegate
        context.coordinator.webView = webView
        
        // Load the initial app URL
        webView.load(URLRequest(url: LocalWebSchemeHandler.appURL))

        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }
}

final class Coordinator: NSObject, WKScriptMessageHandler {
    var navigationDelegate: WebViewNavigationDelegate?
    weak var webView: WKWebView?
    
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        switch message.name {
        case "iosBridge":
            handleNotificationMessage(message)
        case "phaseAI":
            handleAIMessage(message)
        case "phaseAIConfig":
            handleAIConfigMessage(message)
        default:
            return
        }
    }

    // MARK: AI config (user-provided OpenAI key)
    private func handleAIConfigMessage(_ message: WKScriptMessage) {
        guard let dict = message.body as? [String: Any],
              let type = dict["type"] as? String else { return }
        let id = (dict["id"] as? String) ?? ""

        switch type {
        case "setKey":
            let key = (dict["key"] as? String) ?? ""
            let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
            let ok = !trimmed.isEmpty && AIKeychain.saveKey(trimmed)
            replyAIConfig(id: id, ok: ok, hint: ok ? Self.keyHint(trimmed) : nil)
        case "clearKey":
            let ok = AIKeychain.clearKey()
            replyAIConfig(id: id, ok: ok, hint: nil)
        case "status":
            let key = AIKeychain.loadKey()
            replyAIConfig(id: id, ok: true, hint: key.map { Self.keyHint($0) })
        default:
            break
        }
    }

    private static func keyHint(_ key: String) -> String {
        let suffix = key.suffix(4)
        return "…\(suffix)"
    }

    private func replyAIConfig(id: String, ok: Bool, hint: String?) {
        guard let webView, !id.isEmpty else { return }
        var payload: [String: Any] = ["id": id, "ok": ok]
        if let hint { payload["hint"] = hint }
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return }
        DispatchQueue.main.async {
            webView.evaluateJavaScript("window.__phaseAIConfigResolve && window.__phaseAIConfigResolve(\(json));", completionHandler: nil)
        }
    }

    // MARK: Notification bridge
    private func handleNotificationMessage(_ message: WKScriptMessage) {
        guard let dict = message.body as? [String: Any] else {
            phaseLog("Invalid message body for iosBridge")
            return
        }
        
        guard let title = dict["title"] as? String,
              let body = dict["body"] as? String else {
            phaseLog("Missing required fields in iosBridge message: title or body")
            return
        }
        
        let isCritical = (dict["isCritical"] as? Bool) ?? false

        // Request notification permissions asynchronously
        DispatchQueue.main.async {
            UNUserNotificationCenter.current().getNotificationSettings { settings in
                switch settings.authorizationStatus {
                case .notDetermined:
                    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
                        if granted {
                            Self.scheduleNotification(title: title, body: body, isCritical: isCritical)
                        } else if let error {
                            phaseLog("❌ Notification permission request failed:", error.localizedDescription)
                        }
                    }
                case .authorized, .provisional, .ephemeral:
                    Self.scheduleNotification(title: title, body: body, isCritical: isCritical)
                case .denied:
                    phaseLog("⚠️ Notification permission denied in Settings.")
                @unknown default:
                    break
                }
            }
        }
    }

    private static func scheduleNotification(title: String, body: String, isCritical: Bool) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        if isCritical, #available(iOS 15.0, *) {
            content.interruptionLevel = .timeSensitive
        }

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 60, repeats: false)
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: trigger)

        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                phaseLog("❌ Error scheduling notification:", error.localizedDescription)
            } else {
                phaseLog("✅ Notification scheduled successfully")
            }
        }
    }

    // MARK: AI bridge
    private func handleAIMessage(_ message: WKScriptMessage) {
        guard let dict = message.body as? [String: Any],
              let id = dict["id"] as? String else {
            phaseLog("Invalid AI message body")
            return
        }
        let prompt = (dict["prompt"] as? String) ?? ""
        let systemInstructions = (dict["instructions"] as? String)
        let preference = AIPreference(rawValue: (dict["preference"] as? String) ?? "auto") ?? .auto

        if #available(iOS 26.0, *) {
            AIService.shared.respond(id: id, prompt: prompt, instructions: systemInstructions, preference: preference) { [weak self] result in
                self?.resolveAI(id: id, result: result)
            }
        } else {
            // Pre-iOS 26 — no on-device model, go straight to cloud.
            _ = preference
            CloudAIClient.shared.respond(prompt: prompt, instructions: systemInstructions) { [weak self] result in
                switch result {
                case .success:
                    self?.resolveAI(id: id, result: result)
                case .failure(AIError.cloudNotConfigured):
                    self?.resolveAI(id: id, result: .failure(AIError.unavailable))
                case .failure:
                    self?.resolveAI(id: id, result: result)
                }
            }
        }
    }

    private func resolveAI(id: String, result: Result<String, Error>) {
        guard let webView else { return }
        let payload: [String: Any]
        switch result {
        case .success(let text):
            payload = ["id": id, "ok": true, "text": text]
        case .failure(let error):
            payload = ["id": id, "ok": false, "error": error.localizedDescription]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return }
        DispatchQueue.main.async {
            webView.evaluateJavaScript("window.__phaseAIResolve && window.__phaseAIResolve(\(json));", completionHandler: nil)
        }
    }
}

/// User-selectable AI engine preference, surfaced as a chip in the AskPhase chat.
enum AIPreference: String {
    case auto       // smart default (Slovak → cloud when configured, English → on-device)
    case onDevice   = "on-device"
    case cloud
}

enum AIError: LocalizedError {
    case unavailable
    case generationFailed(String)
    case cloudNotConfigured
    case cloudFailed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "AI is not available on this device."
        case .generationFailed(let message):
            return message
        case .cloudNotConfigured:
            return "Cloud AI is not configured. Connect your OpenAI account in Ask Phase to enable it."
        case .cloudFailed(let message):
            return message
        }
    }
}

/// Centralised AI configuration. Edit the API key here to enable the OpenAI
/// fallback used for devices without Apple Intelligence (everything before iOS 26
/// or non-eligible chipsets).
enum AIConfig {
    /// Set this to your OpenAI API key. Leave empty to disable the cloud fallback.
    static let openAIAPIKey: String = ""
    /// Model used for the OpenAI fallback. `gpt-4o-mini` is broadly available
    /// on standard user keys and supports Slovak well.
    static let openAIModel: String = "gpt-4o-mini"
    /// Endpoint. Override if you front the model with your own backend.
    static let openAIEndpoint: URL = URL(string: "https://api.openai.com/v1/chat/completions")!
}

/// Cloud-AI client used when on-device Apple Intelligence isn't available.
final class CloudAIClient {
    static let shared = CloudAIClient()
    private let session: URLSession
    private init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 90
        config.waitsForConnectivity = true
        self.session = URLSession(configuration: config)
    }

    /// True when either the user has saved their own key, or a fallback key is baked into AIConfig.
    var isConfigured: Bool {
        if AIKeychain.loadKey() != nil { return true }
        return !AIConfig.openAIAPIKey.isEmpty
    }

    func respond(prompt: String, instructions: String?, completion: @escaping (Result<String, Error>) -> Void) {
        // Prefer the user's own key from Keychain, fall back to a compile-time key.
        let key = AIKeychain.loadKey() ?? AIConfig.openAIAPIKey
        guard !key.isEmpty else {
            completion(.failure(AIError.cloudNotConfigured))
            return
        }
        var request = URLRequest(url: AIConfig.openAIEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")

        let systemMessage = (instructions?.isEmpty == false)
            ? instructions!
            : "You are Phase, a warm, evidence-based menstrual cycle assistant. Detect the user's language from their message and reply in the same language (Slovak or English). Keep answers short and practical."

        let payload: [String: Any] = [
            "model": AIConfig.openAIModel,
            "messages": [
                ["role": "system", "content": systemMessage],
                ["role": "user", "content": prompt]
            ]
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else {
            completion(.failure(AIError.cloudFailed("Failed to encode request")))
            return
        }
        request.httpBody = body

        let task = session.dataTask(with: request) { data, response, error in
            if let error {
                completion(.failure(AIError.cloudFailed(error.localizedDescription)))
                return
            }
            guard let data else {
                completion(.failure(AIError.cloudFailed("Empty response")))
                return
            }
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                let detail = String(data: data, encoding: .utf8) ?? "status \(http.statusCode)"
                completion(.failure(AIError.cloudFailed(detail)))
                return
            }
            do {
                guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let choices = json["choices"] as? [[String: Any]],
                      let first = choices.first,
                      let message = first["message"] as? [String: Any],
                      let content = message["content"] as? String else {
                    completion(.failure(AIError.cloudFailed("Unexpected response shape")))
                    return
                }
                completion(.success(content))
            } catch {
                completion(.failure(AIError.cloudFailed(error.localizedDescription)))
            }
        }
        task.resume()
    }
}

#if canImport(FoundationModels)
@available(iOS 26.0, *)
final class AIService {
    static let shared = AIService()
    private let queue = DispatchQueue(label: "com.phase.ai", qos: .userInitiated)

    private init() {}

    func respond(id: String, prompt: String, instructions: String?, preference: AIPreference = .auto, completion: @escaping (Result<String, Error>) -> Void) {
        let model = SystemLanguageModel.default
        let onDeviceAvailable: Bool
        if case .available = model.availability { onDeviceAvailable = true } else { onDeviceAvailable = false }
        let cloudConfigured = CloudAIClient.shared.isConfigured

        // Resolve the user's choice to a concrete first-try engine.
        let preferOnDevice: Bool
        switch preference {
        case .onDevice:
            preferOnDevice = onDeviceAvailable
        case .cloud:
            preferOnDevice = !cloudConfigured && onDeviceAvailable
        case .auto:
            // Auto: skip on-device for Slovak prompts when cloud is configured —
            // Apple's on-device model doesn't officially support Slovak yet.
            let slovak = Self.looksLikeSlovak(prompt)
            preferOnDevice = onDeviceAvailable && !(slovak && cloudConfigured)
        }

        if preferOnDevice {
            runOnDevice(prompt: prompt, instructions: instructions) { [weak self] result in
                switch result {
                case .success:
                    completion(result)
                case .failure:
                    // On-device failed — try the cloud fallback if it's configured.
                    if cloudConfigured {
                        CloudAIClient.shared.respond(prompt: prompt, instructions: instructions, completion: completion)
                    } else {
                        completion(result)
                    }
                    _ = self
                }
            }
        } else {
            CloudAIClient.shared.respond(prompt: prompt, instructions: instructions) { [weak self] result in
                switch result {
                case .success:
                    completion(result)
                case .failure(AIError.cloudNotConfigured):
                    // No cloud key — fall back to on-device if available.
                    if onDeviceAvailable {
                        self?.runOnDevice(prompt: prompt, instructions: instructions, completion: completion)
                    } else {
                        completion(.failure(AIError.unavailable))
                    }
                case .failure:
                    // Cloud network/other error — try on-device if we can.
                    if onDeviceAvailable {
                        self?.runOnDevice(prompt: prompt, instructions: instructions, completion: completion)
                    } else {
                        completion(result)
                    }
                }
            }
        }
    }

    private func runOnDevice(prompt: String, instructions: String?, completion: @escaping (Result<String, Error>) -> Void) {
        queue.async {
            Task {
                do {
                    let session = Self.makeSession(prompt: prompt, instructions: instructions)
                    let response = try await session.respond(to: prompt)
                    completion(.success(response.content))
                } catch {
                    completion(.failure(AIError.generationFailed(error.localizedDescription)))
                }
            }
        }
    }

    private static func makeSession(prompt: String, instructions: String?) -> LanguageModelSession {
        let resolved = instructions?.isEmpty == false
            ? instructions!
            : defaultInstructions(for: prompt)
        return LanguageModelSession(instructions: resolved)
    }

    private static func defaultInstructions(for prompt: String) -> String {
        if looksLikeSlovak(prompt) {
            return """
            You are Phase, a warm, evidence-based menstrual cycle health assistant. \
            The person's locale is sk_SK. You MUST respond in Slovak with correct \
            diacritics (á, é, í, ó, ú, ä, ô, ž, š, č, ľ, ĺ, ŕ, ť, ď, ň). \
            Keep responses short (3–5 sentences or up to 5 bullet points). \
            Never mix Slovak with English. Use metric units.
            """
        }
        return """
        You are Phase, a warm, evidence-based menstrual cycle health assistant. \
        Respond in English. Keep responses short (3–5 sentences or up to 5 bullet points). \
        Use metric units.
        """
    }

    private static func looksLikeSlovak(_ text: String) -> Bool {
        // Cheap heuristic: any character from the Slovak-specific diacritic set strongly suggests Slovak.
        let slovakChars: Set<Character> = ["á","é","í","ó","ú","ä","ô","ž","š","č","ľ","ĺ","ŕ","ť","ď","ň","Ž","Š","Č","Ľ","Ť","Ď","Ň"]
        if text.contains(where: { slovakChars.contains($0) }) { return true }
        // Common Slovak words that often appear in our prompts.
        let lower = text.lowercased()
        let words = ["menštruácia", "cyklus", "lekáreň", "slovenčina", "ako", "prečo", "kedy"]
        return words.contains(where: { lower.contains($0) })
    }
}
#else
final class AIService {
    static let shared = AIService()
    private init() {}

    func respond(id: String, prompt: String, instructions: String?, preference: AIPreference = .auto, completion: @escaping (Result<String, Error>) -> Void) {
        // No on-device model on this SDK — fall through to cloud directly.
        // The user's preference is irrelevant here, but accept it for API symmetry.
        _ = preference
        CloudAIClient.shared.respond(prompt: prompt, instructions: instructions, completion: completion)
    }
}
#endif

private final class LocalWebSchemeHandler: NSObject, WKURLSchemeHandler {
    static let appURL = URL(string: "phase://app/Onboarding")!

    private let webRoot: URL?
    private let ioQueue = DispatchQueue(label: "com.phase.webScheme.io", qos: .userInitiated, attributes: .concurrent)

    // In-memory cache for bundled static assets. The web bundle ships with
    // hashed filenames (Vite output), so contents never change at runtime and
    // we can keep them cached for the lifetime of the process. This eliminates
    // a disk read per asset on every navigation / soft-reload, which is the
    // bulk of the boot stall.
    private let cacheQueue = DispatchQueue(label: "com.phase.webScheme.cache")
    private var assetCache: [String: (data: Data, mimeType: String)] = [:]

    override init() {
        webRoot = Bundle.main
            .url(forResource: "index", withExtension: "html", subdirectory: "www")?
            .deletingLastPathComponent()
        super.init()
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        // Snapshot what we need on the calling thread; do the I/O on a background queue.
        let requestURL = urlSchemeTask.request.url ?? Self.appURL
        let request = urlSchemeTask.request

        ioQueue.async { [weak self] in
            self?.serve(urlSchemeTask: urlSchemeTask, requestURL: requestURL, request: request)
        }
    }

    private func serve(urlSchemeTask: WKURLSchemeTask, requestURL: URL, request: URLRequest) {
        guard let webRoot else {
            respondWithHTML("Bundled web resources were not found.", to: urlSchemeTask)
            return
        }

        let requestPath = requestURL.path.removingPercentEncoding ?? "/index.html"
        
        // Remove query string and fragment
        var cleanPath = requestPath
        if let queryIndex = cleanPath.firstIndex(of: "?") {
            cleanPath = String(cleanPath[..<queryIndex])
        }
        if let fragmentIndex = cleanPath.firstIndex(of: "#") {
            cleanPath = String(cleanPath[..<fragmentIndex])
        }
        
        let relativePath = normalizedRelativePath(from: cleanPath)
        
        phaseLog("🔍 Phase URL Scheme Request:", requestURL)
        phaseLog("   Relative Path:", relativePath)
        
        if relativePath.starts(with: "api/") {
            handleAPIRequest(urlSchemeTask, request: request, relativePath: relativePath)
            return
        }
        
        let fileURL = resolvedFileURL(for: relativePath, in: webRoot)
        let cacheKey = fileURL.path

        let cached: (data: Data, mimeType: String)? = cacheQueue.sync { assetCache[cacheKey] }
        if let cached {
            respondWith(data: cached.data, mimeType: cached.mimeType, requestURL: requestURL, to: urlSchemeTask)
            return
        }

        do {
            let data = try Data(contentsOf: fileURL)
            let mimeType = mimeType(for: fileURL)
            cacheQueue.sync { assetCache[cacheKey] = (data, mimeType) }
            respondWith(data: data, mimeType: mimeType, requestURL: requestURL, to: urlSchemeTask)
        } catch {
            phaseLog("   ❌ Error loading file:", error.localizedDescription)
            
            // Silently fall back to index.html for SPA routing
            do {
                let fallbackURL = webRoot.appendingPathComponent("index.html", isDirectory: false)
                let data = try Data(contentsOf: fallbackURL)
                
                let response = HTTPURLResponse(
                    url: requestURL,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "text/html; charset=utf-8",
                        "Content-Length": "\(data.count)"
                    ]
                ) ?? URLResponse(
                    url: requestURL,
                    mimeType: "text/html; charset=utf-8",
                    expectedContentLength: data.count,
                    textEncodingName: "utf-8"
                )
                urlSchemeTask.didReceive(response)
                urlSchemeTask.didReceive(data)
                urlSchemeTask.didFinish()
            } catch {
                phaseLog("   ❌ Fallback also failed:", error.localizedDescription)
                respondWithHTML("Unable to load resources.", to: urlSchemeTask)
            }
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
    }

    private func respondWith(data: Data, mimeType: String, requestURL: URL, to urlSchemeTask: WKURLSchemeTask) {
        // The bundle ships with Vite's content-hashed filenames (e.g.
        // `Home-DgWK1iyH.js`) so anything under /assets/ is immutable for
        // this build. Let WebKit cache it aggressively — that's what saves
        // re-parsing JS modules on every SPA navigation. Index.html and the
        // bare-route HTML fallbacks stay no-cache so a new build's index
        // always pulls the fresh references to the new hashed chunks.
        let path = requestURL.path
        let isImmutable = path.contains("/assets/") || mimeType.hasPrefix("image/") || mimeType.hasPrefix("font/")
        let cacheValue = isImmutable
            ? "public, max-age=31536000, immutable"
            : "no-cache"
        let headerFields = [
            "Content-Type": mimeType,
            "Content-Length": "\(data.count)",
            "Cache-Control": cacheValue
        ]
        let response = HTTPURLResponse(
            url: requestURL,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: headerFields
        ) ?? URLResponse(
            url: requestURL,
            mimeType: mimeType,
            expectedContentLength: data.count,
            textEncodingName: "utf-8"
        )
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    private func handleAPIRequest(_ urlSchemeTask: WKURLSchemeTask, request: URLRequest, relativePath: String) {
        let method = (request.httpMethod ?? "GET").uppercased()
        let components = relativePath.split(separator: "/").map(String.init)

        guard let entitiesIndex = components.firstIndex(of: "entities"), components.count > entitiesIndex + 1 else {
            respondWithJSON("{}", to: urlSchemeTask)
            return
        }

        let entityName = components[entitiesIndex + 1]
        let entityId = components.count > entitiesIndex + 2 ? components[entitiesIndex + 2] : nil

        if entityName == "User", entityId == "me" {
            respondWithJSONObject([
                "id": "local-user",
                "email": "local@phase.app",
                "role": "user"
            ], to: urlSchemeTask)
            return
        }

        var records = EntityStore.shared.load(entityName: entityName)

        switch method {
        case "GET":
            if let entityId {
                let record = records.first { ($0["id"] as? String) == entityId } ?? [:]
                respondWithJSONObject(record, to: urlSchemeTask)
            } else {
                let sortedRecords = sortedEntityRecords(records, for: request.url)
                respondWithJSONObject(limitedEntityRecords(sortedRecords, for: request.url), to: urlSchemeTask)
            }
        case "POST":
            var record = requestJSONObject(from: request)
            let now = ISO8601DateFormatter().string(from: Date())
            record["id"] = record["id"] as? String ?? UUID().uuidString
            record["created_date"] = record["created_date"] as? String ?? now
            record["updated_date"] = now
            records.append(record)
            EntityStore.shared.save(records, entityName: entityName)
            respondWithJSONObject(record, to: urlSchemeTask)
        case "PUT", "PATCH":
            guard let entityId else {
                respondWithJSONObject(["error": "Missing entity id"], statusCode: 400, to: urlSchemeTask)
                return
            }

            var updates = requestJSONObject(from: request)
            updates["updated_date"] = ISO8601DateFormatter().string(from: Date())

            if let index = records.firstIndex(where: { ($0["id"] as? String) == entityId }) {
                records[index].merge(updates) { _, new in new }
                EntityStore.shared.save(records, entityName: entityName)
                respondWithJSONObject(records[index], to: urlSchemeTask)
            } else {
                updates["id"] = entityId
                records.append(updates)
                EntityStore.shared.save(records, entityName: entityName)
                respondWithJSONObject(updates, to: urlSchemeTask)
            }
        case "DELETE":
            if let entityId {
                records.removeAll { ($0["id"] as? String) == entityId }
                EntityStore.shared.save(records, entityName: entityName)
            }
            respondWithJSONObject(["success": true], to: urlSchemeTask)
        default:
            respondWithJSONObject(["error": "Unsupported method"], statusCode: 405, to: urlSchemeTask)
        }
    }

    private func requestJSONObject(from request: URLRequest) -> [String: Any] {
        guard let data = request.httpBody ?? data(from: request.httpBodyStream),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return json
    }

    private func data(from stream: InputStream?) -> Data? {
        guard let stream else { return nil }
        stream.open()
        defer { stream.close() }

        var data = Data()
        let bufferSize = 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }

        while stream.hasBytesAvailable {
            let count = stream.read(buffer, maxLength: bufferSize)
            if count > 0 {
                data.append(buffer, count: count)
            } else if count < 0 {
                return nil
            } else {
                break
            }
        }
        return data
    }

    private func sortedEntityRecords(_ records: [[String: Any]], for url: URL?) -> [[String: Any]] {
        guard let url,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let sort = components.queryItems?.first(where: { $0.name == "sort" })?.value,
              !sort.isEmpty else {
            return records
        }

        let descending = sort.hasPrefix("-")
        let key = descending ? String(sort.dropFirst()) : sort
        return records.sorted { left, right in
            let leftValue = String(describing: left[key] ?? "")
            let rightValue = String(describing: right[key] ?? "")
            return descending ? leftValue > rightValue : leftValue < rightValue
        }
    }

    private func limitedEntityRecords(_ records: [[String: Any]], for url: URL?) -> [[String: Any]] {
        guard let url,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let limitString = components.queryItems?.first(where: { $0.name == "limit" })?.value,
              let limit = Int(limitString),
              limit >= 0 else {
            return records
        }
        return Array(records.prefix(limit))
    }

    private func normalizedRelativePath(from path: String) -> String {
        var trimmedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        if trimmedPath.isEmpty {
            return "index.html"
        }

        if trimmedPath.contains("..") {
            return "index.html"
        }

        if trimmedPath.hasPrefix("app/") {
            trimmedPath = String(trimmedPath.dropFirst(4))
        }

        if trimmedPath.isEmpty {
            return "index.html"
        }

        return trimmedPath
    }

    private func resolvedFileURL(for relativePath: String, in webRoot: URL) -> URL {
        let fileURL = webRoot.appendingPathComponent(relativePath, isDirectory: false)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            return fileURL
        }

        if relativePath.starts(with: "api/") {
            return fileURL
        }

        if relativePath.contains("assets/") {
            return webRoot.appendingPathComponent(relativePath, isDirectory: false)
        }

        if relativePath.contains("https://") {
            return webRoot.appendingPathComponent(relativePath, isDirectory: false)
        }

        if !relativePath.contains("/") && !relativePath.contains(".") {
            let htmlURL = webRoot.appendingPathComponent(relativePath + ".html", isDirectory: false)
            if FileManager.default.fileExists(atPath: htmlURL.path) {
                return htmlURL
            }
        }

        return fileURL
    }

    private func mimeType(for fileURL: URL) -> String {
        let fileExtension = fileURL.pathExtension.lowercased()
        let fileName = fileURL.lastPathComponent.lowercased()

        let mimeTypeMap: [String: String] = [
            "html": "text/html; charset=utf-8",
            "htm": "text/html; charset=utf-8",
            "js": "application/javascript; charset=utf-8",
            "mjs": "application/javascript; charset=utf-8",
            "css": "text/css; charset=utf-8",
            "json": "application/json; charset=utf-8",
            "svg": "image/svg+xml",
            "png": "image/png",
            "jpg": "image/jpeg",
            "jpeg": "image/jpeg",
            "gif": "image/gif",
            "webp": "image/webp",
            "ico": "image/x-icon",
            "woff": "font/woff",
            "woff2": "font/woff2",
            "ttf": "font/ttf",
            "eot": "application/vnd.ms-fontobject",
            "otf": "font/otf",
            "mp4": "video/mp4",
            "webm": "video/webm",
            "mp3": "audio/mpeg",
            "wav": "audio/wav",
            "pdf": "application/pdf"
        ]

        if let mimeType = mimeTypeMap[fileExtension] {
            return mimeType
        }

        let knownPages = ["home", "onboarding", "calendar", "cycleStats", "cyclestats", "askphase", "settings", "index"]
        if fileExtension.isEmpty && knownPages.contains(fileName) {
            return "text/html; charset=utf-8"
        }

        if let mimeType = UTType(filenameExtension: fileExtension)?.preferredMIMEType {
            if mimeType.starts(with: "text/") || mimeType.contains("javascript") {
                return mimeType + "; charset=utf-8"
            }
            return mimeType
        }

        if fileExtension.isEmpty {
            return "text/html; charset=utf-8"
        }

        return "application/octet-stream"
    }

    private func respondWithHTML(_ message: String, to urlSchemeTask: WKURLSchemeTask) {
        let html = """
        <!DOCTYPE html>
        <html lang="en">
        <head>
            <meta charset="UTF-8">
            <meta name="viewport" content="width=device-width, initial-scale=1.0">
            <title>Error</title>
            <style>
                body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; padding: 20px; }
                p { color: #333; line-height: 1.6; }
            </style>
        </head>
        <body>
            <p>\(message)</p>
        </body>
        </html>
        """
        let data = Data(html.utf8)
        let response = HTTPURLResponse(
            url: urlSchemeTask.request.url ?? Self.appURL,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": "text/html; charset=utf-8",
                "Content-Length": "\(data.count)"
            ]
        ) ?? URLResponse(
            url: urlSchemeTask.request.url ?? Self.appURL,
            mimeType: "text/html; charset=utf-8",
            expectedContentLength: data.count,
            textEncodingName: "utf-8"
        )
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    private func respondWithJSONObject(_ object: Any, statusCode: Int = 200, to urlSchemeTask: WKURLSchemeTask) {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object) else {
            respondWithJSON("{}", statusCode: statusCode, to: urlSchemeTask)
            return
        }
        respondWithJSONData(data, statusCode: statusCode, to: urlSchemeTask)
    }

    private func respondWithJSON(_ json: String, statusCode: Int = 200, to urlSchemeTask: WKURLSchemeTask) {
        respondWithJSONData(Data(json.utf8), statusCode: statusCode, to: urlSchemeTask)
    }

    private func respondWithJSONData(_ data: Data, statusCode: Int, to urlSchemeTask: WKURLSchemeTask) {
        let response = HTTPURLResponse(
            url: urlSchemeTask.request.url ?? Self.appURL,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": "application/json; charset=utf-8",
                "Content-Length": "\(data.count)"
            ]
        ) ?? URLResponse(
            url: urlSchemeTask.request.url ?? Self.appURL,
            mimeType: "application/json; charset=utf-8",
            expectedContentLength: data.count,
            textEncodingName: "utf-8"
        )
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }
}

// MARK: - File-backed entity store
private final class EntityStore {
    static let shared = EntityStore()
    private let queue = DispatchQueue(label: "com.phase.entityStore", qos: .userInitiated)
    private let baseURL: URL?
    // In-memory cache so we don't re-read from disk on every API hit.
    private var cache: [String: [[String: Any]]] = [:]

    private init() {
        let fm = FileManager.default
        let support = (try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
        let folder = support?.appendingPathComponent("PhaseEntities", isDirectory: true)
        if let folder, !fm.fileExists(atPath: folder.path) {
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        baseURL = folder
        migrateFromUserDefaultsIfNeeded()
    }

    func load(entityName: String) -> [[String: Any]] {
        queue.sync {
            if let cached = cache[entityName] {
                return cached
            }
            let records = readFromDisk(entityName: entityName)
            cache[entityName] = records
            return records
        }
    }

    func save(_ records: [[String: Any]], entityName: String) {
        queue.sync {
            cache[entityName] = records
            writeToDisk(records, entityName: entityName)
        }
    }

    private func fileURL(for entityName: String) -> URL? {
        guard let baseURL else { return nil }
        let safeName = entityName.replacingOccurrences(of: "/", with: "_")
        return baseURL.appendingPathComponent("\(safeName).json", isDirectory: false)
    }

    private func readFromDisk(entityName: String) -> [[String: Any]] {
        guard let url = fileURL(for: entityName),
              let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        return json
    }

    private func writeToDisk(_ records: [[String: Any]], entityName: String) {
        guard let url = fileURL(for: entityName),
              JSONSerialization.isValidJSONObject(records),
              let data = try? JSONSerialization.data(withJSONObject: records) else {
            return
        }
        try? data.write(to: url, options: .atomic)
    }

    /// One-time migration from the legacy UserDefaults-backed store.
    private func migrateFromUserDefaultsIfNeeded() {
        let migratedKey = "PhaseEntityStore_migrated_v1"
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: migratedKey) else { return }

        let prefix = "PhaseLocalEntityStore_"
        for (key, value) in defaults.dictionaryRepresentation() where key.hasPrefix(prefix) {
            let entityName = String(key.dropFirst(prefix.count))
            if let data = value as? Data,
               let records = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                writeToDisk(records, entityName: entityName)
            }
            defaults.removeObject(forKey: key)
        }
        defaults.set(true, forKey: migratedKey)
    }
}
