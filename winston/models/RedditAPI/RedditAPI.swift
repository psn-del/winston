//
//  RedditAPI.swift
//  winston
//
//  Created by Igor Marcossi on 24/06/23.
//

import Foundation
import KeychainAccess
import Alamofire
import SwiftUI
import Defaults
import Combine

@Observable
class RedditAPI {
    static let shared = RedditAPI()
    static let winstonAPIBase = "https://winston.lo.cafe/api"
    static let redditApiURLBase = "https://oauth.reddit.com"
    static let redditWWWApiURLBase = "https://www.reddit.com"
    static let appRedirectURI: String = "https://app.winston.cafe/auth-success"
    
    var lastAuthState: String?
    var me: User?
    
    enum WebSessionAuth: Equatable {
        case bearer
        case cookie(host: String? = nil)
        
        var isCookie: Bool {
            if case .cookie = self { return true }
            return false
        }
    }
    
    static func originReferer(for url: String?) -> String {
        guard let url, let components = URLComponents(string: url), let scheme = components.scheme, let host = components.host else {
            return "\(redditWWWApiURLBase)/"
        }
        return "\(scheme)://\(host)/"
    }
    
    static func resolveURL(_ url: String, for credential: RedditCredential?, webSessionAuth: WebSessionAuth) -> String {
        guard let credential, credential.isWebSession, case .cookie(let host?) = webSessionAuth, var components = URLComponents(string: url) else { return url }
        components.host = host
        return components.string ?? url
    }
    
    // This is a replacement for getRequestHeader. We need to replace every instance of the former by this one
    func fetchRequestHeaders(
        force: Bool = false,
        includeAuth: Bool = true,
        altCredential: RedditCredential? = nil,
        saveToken: Bool = true,
        webSessionAuth: WebSessionAuth = .bearer,
        requestURL: String? = nil
    ) async -> HTTPHeaders? {
        var headers: HTTPHeaders = [
            "User-Agent": RedditCredential.defaultUserAgent()
        ]
        if includeAuth {
            guard let selectedCredential = altCredential ?? RedditCredentialsManager.shared.selectedCredential else { return nil }
            if selectedCredential.isWebSession, webSessionAuth.isCookie {
                guard let cookies = selectedCredential.webSessionCookies, !cookies.isEmpty else { return nil }
                headers["Cookie"] = cookies
                headers["Referer"] = Self.originReferer(for: requestURL)
                headers["User-Agent"] = selectedCredential.userAgent
            } else if let accessToken = await selectedCredential.getUpToDateToken(forceRenew: force, saveToken: saveToken) {
                headers["Authorization"] = "Bearer \(accessToken.token)"
                headers["User-Agent"] = selectedCredential.userAgent
            } else {
                return nil
            }
        }
        
        HTTPCookieStorage.shared.cookies?.forEach(HTTPCookieStorage.shared.deleteCookie)
        
        return headers
    }
    
    private let reqAttempts = 2
    
    private let reqModifier: Session.RequestModifier = { urlReq in
        urlReq.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        urlReq.httpShouldHandleCookies = false
    }
    
    private func executeWithRouteFallback<D: Decodable>(
        url: String,
        method: HTTPMethod,
        authenticated: Bool,
        altCredential: RedditCredential?,
        saveToken: Bool,
        defaultAuth: WebSessionAuth,
        perform: @escaping (_ url: String, _ headers: HTTPHeaders) async -> (Result<D, AFError>, HTTPURLResponse?, Data?)
    ) async -> Result<D, AFError> {
        var credential = altCredential
        if authenticated, credential == nil {
            credential = RedditCredentialsManager.shared.selectedCredential
        }
        guard !authenticated || credential != nil else { return .failure(.serverTrustEvaluationFailed(reason: .noPublicKeysFound)) }
        
        let isWebSession = credential?.isWebSession == true
        
        let routes: [WebSessionRoute]
        if let credential, isWebSession {
            if WebSessionRoutePlanner.isFallbackEligible(method: method, url: url) {
                routes = WebSessionRoutePlanner.routes(for: url, method: method, defaultAuth: defaultAuth)
            } else {
                routes = [WebSessionRoutePlanner.primaryRoute(for: defaultAuth)]
            }
        } else {
            let host = URLComponents(string: Self.resolveURL(url, for: credential, webSessionAuth: defaultAuth))?.host ?? "oauth.reddit.com"
            routes = [WebSessionRoute(host: host, auth: defaultAuth.isCookie ? .cookie : .bearer)]
        }
        
        var lastResult: Result<D, AFError>?
        routeLoop: for route in routes {
            let resolvedURL = route.apply(to: url)
            var renewed = false
            var attempt = 0
            while true {
                guard let headers = await fetchRequestHeaders(force: renewed, includeAuth: authenticated, altCredential: credential, saveToken: saveToken, webSessionAuth: route.webSessionAuth, requestURL: resolvedURL) else {
                    lastResult = .failure(.serverTrustEvaluationFailed(reason: .noPublicKeysFound))
                    continue routeLoop
                }
                let (result, response, data) = await perform(resolvedURL, headers)
                switch result {
                case .success:
                    if isWebSession, route.auth == .cookie, Self.isSignedOutListing(data) {
                        lastResult = .failure(.responseValidationFailed(reason: .customValidationFailed(error: RouteRefusal())))
                        continue routeLoop
                    }
                    return result
                case .failure(let error):
                    lastResult = result
                    if Self.isRouteRefusal(response: response, data: data) {
                        continue routeLoop
                    }
                    if attempt == 0, authenticated, !renewed, error.responseCode == 401 {
                        renewed = true
                        attempt += 1
                        continue
                    }
                    if attempt < 2, Self.isTransient(error) {
                        attempt += 1
                        try? await Task.sleep(for: .milliseconds(300 * attempt))
                        continue
                    }
                    if isWebSession, route.auth == .bearer, let code = error.responseCode, [400, 401, 403].contains(code) {
                        continue routeLoop
                    }
                    return result
                }
            }
        }
        return lastResult ?? .failure(.explicitlyCancelled)
    }
    
    private struct RouteRefusal: Error {}
    
    private static func isTransient(_ error: AFError) -> Bool {
        if let code = error.responseCode {
            return (500...599).contains(code)
        }
        guard case .sessionTaskFailed(let underlying) = error, let urlError = underlying as? URLError else { return false }
        switch urlError.code {
        case .timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
            return true
        default:
            return false
        }
    }
    
    private static func utf8Head(_ data: Data, maxBytes: Int) -> String? {
        (max(0, maxBytes - 3)...maxBytes).reversed().lazy.compactMap { String(bytes: data.prefix($0), encoding: .utf8) }.first
    }
    
    private static func isSignedOutListing(_ data: Data?) -> Bool {
        guard let data, let head = utf8Head(data, maxBytes: 512) else { return false }
        let trimmed = head.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{") || trimmed.hasPrefix("["), head.contains("\"Listing\"") else { return false }
        guard let regex = try? NSRegularExpression(pattern: #""modhash"\s*:\s*"([^"]*)""#), let match = regex.firstMatch(in: head, range: NSRange(head.startIndex..., in: head)), let range = Range(match.range(at: 1), in: head) else {
            return false
        }
        return head[range].isEmpty
    }
    
    private static func isRouteRefusal(response: HTTPURLResponse?, data: Data?) -> Bool {
        guard let response else { return false }
        if response.statusCode == 403 { return true }
        guard response.statusCode == 200 else { return false }
        let contentType = response.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        if contentType.contains("text/html") || contentType.contains("application/xhtml") { return true }
        guard let prefix = data.flatMap({ utf8Head($0, maxBytes: 256) })?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        return prefix.hasPrefix("<")
    }
    
    func doRequest<D: Decodable, P: Encodable>(
        _ url: String,
        authenticated: Bool = true,
        method: HTTPMethod,
        params: P? = nil,
        paramsLocation: URLEncodedFormParameterEncoder.Destination = .httpBody,
        decodable: D.Type,
        altCredential: RedditCredential? = nil,
        attempt: Int = 0,
        saveToken: Bool = true,
        webSessionAuth: WebSessionAuth = .bearer
    ) async -> Result<D, AFError> {
        await executeWithRouteFallback(url: url, method: method, authenticated: authenticated, altCredential: altCredential, saveToken: saveToken, defaultAuth: webSessionAuth) { resolvedURL, headers in
            let req = AF.request(resolvedURL, method: method, parameters: params, encoder: URLEncodedFormParameterEncoder(destination: paramsLocation), headers: headers, requestModifier: self.reqModifier).validate()
            let response = await req.serializingDecodable(decodable).response
            return (response.result, response.response, response.data)
        }
    }
    
    func doRequest<D: Decodable>(
        _ url: String,
        authenticated: Bool = true,
        method: HTTPMethod,
        decodable: D.Type,
        altCredential: RedditCredential? = nil,
        attempt: Int = 0,
        saveToken: Bool = true,
        webSessionAuth: WebSessionAuth = .bearer
    ) async -> Result<D, AFError> {
        await executeWithRouteFallback(url: url, method: method, authenticated: authenticated, altCredential: altCredential, saveToken: saveToken, defaultAuth: webSessionAuth) { resolvedURL, headers in
            let req = AF.request(resolvedURL, method: method, parameters: ["raw_json": 1], headers: headers, requestModifier: self.reqModifier).validate()
            let response = await req.serializingDecodable(decodable).response
            return (response.result, response.response, response.data)
        }
    }
    
    func doRequest<P: Encodable>(
        _ url: String,
        authenticated: Bool = true,
        method: HTTPMethod,
        params: P,
        paramsLocation: URLEncodedFormParameterEncoder.Destination = .httpBody,
        altCredential: RedditCredential? = nil,
        attempt: Int = 0,
        saveToken: Bool = true,
        webSessionAuth: WebSessionAuth = .bearer
    ) async -> Result<String, AFError> {
        await executeWithRouteFallback(url: url, method: method, authenticated: authenticated, altCredential: altCredential, saveToken: saveToken, defaultAuth: webSessionAuth) { resolvedURL, headers in
            let req = AF.request(resolvedURL, method: method, parameters: params, encoder: URLEncodedFormParameterEncoder(destination: paramsLocation), headers: headers, requestModifier: self.reqModifier).validate()
            let response = await req.serializingString().response
            return (response.result, response.response, response.data)
        }
    }
    
    func doRequest(
        _ url: String,
        authenticated: Bool = true,
        method: HTTPMethod,
        paramsLocation: URLEncodedFormParameterEncoder.Destination = .httpBody,
        altCredential: RedditCredential? = nil,
        attempt: Int = 0,
        saveToken: Bool = true,
        webSessionAuth: WebSessionAuth = .bearer
    ) async -> Result<String, AFError> {
        await executeWithRouteFallback(url: url, method: method, authenticated: authenticated, altCredential: altCredential, saveToken: saveToken, defaultAuth: webSessionAuth) { resolvedURL, headers in
            let req = AF.request(resolvedURL, method: method, parameters: ["raw_json": 1], headers: headers, requestModifier: self.reqModifier).validate()
            let response = await req.serializingString().response
            return (response.result, response.response, response.data)
        }
    }
    
    func _doRequest<D: Decodable>(
        attempt: Int = 0,
        forceAuth: Bool = false,
        authenticated: Bool = true,
        altCredential: RedditCredential? = nil,
        saveToken: Bool = true,
        req: (HTTPHeaders) async -> Result<D, AFError>
    ) async -> Result<D, AFError> {
        guard let headers = await fetchRequestHeaders(force: forceAuth, includeAuth: authenticated, altCredential: altCredential, saveToken: saveToken) else { return .failure(.serverTrustEvaluationFailed(reason: .noPublicKeysFound)) }
        
        let result = await req(headers)
        if case .failure(let error) = result {
            print(error)
            if attempt < (authenticated ? 5 : 2) {
                return await self._doRequest(attempt: attempt + 1, forceAuth: authenticated && attempt == 2, authenticated: authenticated, altCredential: altCredential, saveToken: saveToken, req: req)
            }
        }
        return result
    }
    
    func injectFirstAccessTokenInto(_ credential: inout RedditCredential, authCode: String) async -> Bool {
        if !credential.apiAppID.isEmpty && !credential.apiAppSecret.isEmpty {
            let headers = await fetchRequestHeaders(includeAuth: false)
            var code = authCode
            if code.hasSuffix("#_") {
                code = "\(code.dropLast(2))"
            }
            let payload = GetAccessTokenPayload(code: authCode)
            let response = await AF.request(
                "\(RedditAPI.redditWWWApiURLBase)/api/v1/access_token",
                method: .post,
                parameters: payload,
                encoder: URLEncodedFormParameterEncoder(destination: .httpBody),
                headers: headers
            )
                .authenticate(username: credential.apiAppID, password: credential.apiAppSecret, persistence: .none)
                .serializingDecodable(GetAccessTokenResponse.self).response
            switch response.result {
            case .success(let data):
                let newAcessToken = RedditCredential.AccessToken(token: data.access_token, expiration: data.expires_in, lastRefresh: Date())
                credential.refreshToken = data.refresh_token
                credential.accessToken = newAcessToken
                if let meData = await self.fetchMe(force: true, altCredential: credential, saveToken: false) {
                    credential.userName = meData.name
                    if let avatar = (meData.subreddit?.icon_img ?? meData.icon_img ?? meData.snoovatar_img), let rootAvatar = rootURL(avatar)?.absoluteString {
                        credential.profilePicture = rootAvatar
                    }
                    return true
                }
                return true
            case .failure(let error):
                print(error)
                return false
            }
        }
        return false
    }
    
    func getAuthCodeFromURL(_ rawUrl: URL) -> String? {
        if let url = URL(string: rawUrl.absoluteString.replacingOccurrences(of: "winstonapp://", with: "https://app.winston.cafe/")), url.lastPathComponent == "auth-success", let query = URLComponents(url: url, resolvingAgainstBaseURL: false), let state = query.queryItems?.first(where: { $0.name == "state" })?.value, let code = query.queryItems?.first(where: { $0.name == "code" })?.value, state == lastAuthState {
            //      let res = await injectFirstAccessTokenInto(&credential, authCode: code)
            //      lastAuthState = nil
            //      return res
            return code
        } else {
            return nil
        }
    }
    
    func  getAuthorizationCodeURL(_ appID: String) -> URL {
        let response_type: String = "code"
        let state: String = UUID().uuidString
        let redirect_uri: String = RedditAPI.appRedirectURI
        let duration: String = "permanent"
        let scope: String = "identity,edit,flair,history,modconfig,modflair,modlog,modposts,modwiki,mysubreddits,privatemessages,read,report,save,submit,subscribe,vote,wikiedit,wikiread"
        
        lastAuthState = state
        
        return URL(string: "https://www.reddit.com/api/v1/authorize.compact?client_id=\(appID.trimmingCharacters(in: .whitespaces))&response_type=\(response_type)&state=\(state)&redirect_uri=\(redirect_uri)&duration=\(duration)&scope=\(scope)".addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!)!
    }
    
    struct RefreshAccessTokenResponse: Decodable {
        let access_token: String
        let token_type: String
        let expires_in: Int
        let scope: String
    }
    
    struct GetAccessTokenResponse: Decodable {
        let access_token: String
        let token_type: String
        let refresh_token: String
        let scope: String
        let expires_in: Int
    }
    
    struct RefreshAccessTokenPayload: Encodable {
        let grant_type = "refresh_token"
        let refresh_token: String
    }
    
    struct GetAccessTokenPayload: Encodable {
        let grant_type = "authorization_code"
        let code: String
        let redirect_uri = RedditAPI.appRedirectURI
    }
}

struct WebSessionRoute: Equatable, Hashable {
    enum Auth: Equatable, Hashable {
        case bearer
        case cookie
    }
    
    let host: String
    let auth: Auth
    let dotJSONSuffix: Bool
    
    init(host: String, auth: Auth, dotJSONSuffix: Bool = false) {
        self.host = host
        self.auth = auth
        self.dotJSONSuffix = dotJSONSuffix
    }
    
    static let oauthBearer = Self(host: "oauth.reddit.com", auth: .bearer)
    static let oauthCookie = Self(host: "oauth.reddit.com", auth: .cookie)
    static let wwwCookie = Self(host: "www.reddit.com", auth: .cookie)
    static let wwwDotJSONCookie = Self(host: "www.reddit.com", auth: .cookie, dotJSONSuffix: true)
    static let oldCookie = Self(host: "old.reddit.com", auth: .cookie)
    static let oldDotJSONCookie = Self(host: "old.reddit.com", auth: .cookie, dotJSONSuffix: true)
    static let apiCookie = Self(host: "api.reddit.com", auth: .cookie)
    
    var webSessionAuth: RedditAPI.WebSessionAuth {
        switch auth {
        case .bearer:
            .bearer
        case .cookie:
            .cookie(host: host)
        }
    }
    
    func apply(to url: String) -> String {
        guard var components = URLComponents(string: url) else { return url }
        components.host = host
        if dotJSONSuffix {
            let path = components.path
            if path.hasSuffix(".json") {
                let base = String(path.dropLast(5))
                if !base.hasSuffix("/") {
                    components.path = "\(base)/.json"
                }
            } else if !path.hasSuffix("/.json") {
                let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
                components.path = "\(trimmed)/.json"
            }
        }
        return components.string ?? url
    }
}

enum WebSessionRoutePlanner {
    static func isFallbackEligible(method: HTTPMethod, url: String) -> Bool {
        if method == .get { return true }
        if method == .post { return endpointKey(for: url) == "/api/morechildren" }
        return false
    }
    
    static func endpointKey(for url: String) -> String {
        let rawPath = URLComponents(string: url)?.path ?? url
        var path = rawPath.lowercased()
        while path.hasSuffix("/") {
            path.removeLast()
        }
        if path.hasSuffix(".json") {
            path.removeLast(5)
        }
        while path.hasSuffix("/") {
            path.removeLast()
        }
        while path.hasPrefix("/") {
            path.removeFirst()
        }
        return "/\(path)"
    }
    
    static func patternKey(for url: String) -> String {
        let key = endpointKey(for: url)
        let segments = key.split(separator: "/").map(String.init)
        guard !segments.isEmpty else { return "/" }
        if segments[0] == "api" {
            return key
        }
        if segments[0] == "r", segments.count >= 2 {
            let sub = segments[1]
            if sub == "all" || sub.hasPrefix("all-") || sub.hasPrefix("all+") {
                return segments.count == 2 ? "/r/all" : "/r/all/*"
            }
            if segments.count >= 3, segments[2] == "comments" {
                return "/r/*/comments/*"
            }
            if segments.count == 3, segments[2] == "search" {
                return sub.contains("+") ? "/r/+/search" : "/r/*/search"
            }
            if segments.count == 3, ["hot", "new", "rising"].contains(segments[2]) {
                return sub.contains("+") ? "/r/+/\(segments[2])" : "/r/*/\(segments[2])"
            }
            return sub.contains("+") ? "/r/+/*" : "/r/*/*"
        }
        if segments[0] == "comments" {
            return "/comments/*"
        }
        if segments.count == 1, ["hot", "new", "rising", "search"].contains(segments[0]) {
            return "/\(segments[0])"
        }
        if segments == ["subreddits", "search"] {
            return "/subreddits/search"
        }
        return key
    }
    
    static func primaryRoute(for defaultAuth: RedditAPI.WebSessionAuth) -> WebSessionRoute {
        switch defaultAuth {
        case .bearer:
            .oauthBearer
        case .cookie(let host):
            WebSessionRoute(host: host ?? "oauth.reddit.com", auth: .cookie)
        }
    }
    
    static func routes(for url: String, method: HTTPMethod, defaultAuth: RedditAPI.WebSessionAuth) -> [WebSessionRoute] {
        let primary = primaryRoute(for: defaultAuth)
        guard isFallbackEligible(method: method, url: url) else {
            return [primary]
        }
        let pattern = patternKey(for: url)
        let candidates: [WebSessionRoute] = switch pattern {
        case "/api/info", "/api/morechildren":
            [primary, .oauthCookie, .wwwDotJSONCookie, .oldCookie]
        case "/search", "/subreddits/search", "/subreddits/popular", "/users/search", "/r/*/search", "/r/+/search":
            [primary, .oauthCookie, .oldDotJSONCookie]
        case "/r/all", "/r/all/*":
            [primary, .oauthCookie, .apiCookie, .oldCookie]
        case "/r/*/comments/*", "/comments/*":
            [primary, .wwwCookie, .oauthCookie, .oldCookie]
        case "/hot", "/new", "/rising", "/r/*/hot", "/r/*/new", "/r/*/rising", "/r/+/hot", "/r/+/new", "/r/+/rising":
            [primary, .oauthCookie, .wwwCookie]
        default:
            primary.auth == .bearer ? [primary, .oauthCookie] : [primary]
        }
        var deduplicated: [WebSessionRoute] = []
        for route in candidates where !deduplicated.contains(route) {
            deduplicated.append(route)
        }
        return deduplicated
    }
}

struct ListingChild<T: Codable & Hashable>: Codable, Defaults.Serializable, Hashable {
    let kind: String?
    var data: T?
}

struct Listing<T: Codable & Hashable>: Codable, Defaults.Serializable, Hashable {
    let kind: String?
    var data: ListingData<T>?
}

struct ListingData<T: Codable & Hashable>: Codable, Defaults.Serializable, Hashable {
    let after: String?
    let dist: Int?
    let modhash: String?
    let geo_filter: String?
    var children: [ListingChild<T>]?
}

enum Either<A: Codable & Hashable, B: Codable & Hashable>: Codable, Hashable {
    case first(A)
    case second(B)
    
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        
        do {
            let firstType = try container.decode(A.self)
            self = .first(firstType)
        } catch let firstError {
            do {
                let secondType = try container.decode(B.self)
                self = .second(secondType)
            } catch let secondError {
                let context = DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Type mismatch for both types.", underlyingError: Swift.DecodingError.typeMismatch(Any.self, DecodingError.Context.init(codingPath: decoder.codingPath, debugDescription: "First type error: \(firstError). Second type error: \(secondError)")))
                throw DecodingError.dataCorrupted(context)
            }
        }
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .first(let value):
            try container.encode(value)
        case .second(let value):
            try container.encode(value)
        }
    }
}

