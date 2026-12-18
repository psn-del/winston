//
//  RedditCredential.swift
//  winston
//
//  Created by Igor Marcossi on 05/12/23.
//

import Foundation
import KeychainAccess
import Alamofire
import SwiftUI
import Defaults
import Combine

struct RedditCredential: Identifiable, Equatable, Hashable, Codable {
    static func defaultUserAgent(userName: String? = nil) -> String {
        return "ios:lo.cafe.winston:v0.1.0 (by /u/\(userName ?? "UnknownUser"))"
    }
    
    enum SignInMethod: String, Codable, Hashable {
        case apiKey, webSession
    }
    
    enum CodingKeys: String, CodingKey { case id, apiAppID, apiAppSecret, accessToken, refreshToken, userName, profilePicture, _userAgent, signInMethod, webSessionCookies }
    
    var id: UUID
    var apiAppID: String { willSet { if apiAppID != newValue { clearIdentity() } } }
    var apiAppSecret: String { willSet { if apiAppSecret != newValue { clearIdentity() } } }
    var accessToken: AccessToken? = nil
    var refreshToken: String? = nil
    var userName: String? = nil
    var _userAgent: String? = nil
    var userAgent: String {
        get {
            _userAgent ?? RedditCredential.defaultUserAgent(userName: userName)
        }
        set {
            _userAgent = newValue
        }
    }
    var profilePicture: String? = nil
    var signInMethod: SignInMethod = .apiKey
    var webSessionCookies: String? = nil
    var isWebSession: Bool { signInMethod == .webSession }
    func isInKeychain() -> Bool { RedditCredentialsManager.shared.credentials.contains { $0.id == self.id } }
    var validationStatus: CredentialValidationState {
        if isWebSession {
            guard let cookies = webSessionCookies, !cookies.isEmpty else { return .empty }
            return accessToken == nil ? .valid : .authorized
        }
        
        var newRedditAPIPairState: CredentialValidationState = .empty
        
        if self.apiAppID.count == 22 && self.apiAppSecret.count == 30 {
            newRedditAPIPairState = .valid
        } else if self.apiAppID.count > 10 && self.apiAppSecret.count > 20 {
            newRedditAPIPairState = .maybeValid
        } else if self.apiAppID.count > 0 || self.apiAppSecret.count > 0 {
            newRedditAPIPairState = .invalid
        }
        
        guard self.refreshToken != nil else { return newRedditAPIPairState }
        return .authorized
    }
    
    init(apiAppID: String = "", apiAppSecret: String = "", accessToken: String? = nil, refreshToken: String? = nil, expiration: Int? = nil, lastRefresh: Date? = nil, userName: String? = nil, profilePicture: String? = nil, signInMethod: SignInMethod = .apiKey, webSessionCookies: String? = nil) {
        self.id = UUID()
        self.apiAppID = apiAppID
        self.apiAppSecret = apiAppSecret
        if let accessToken = accessToken, let expiration = expiration, let lastRefresh = lastRefresh {
            let newAccessToken = AccessToken(token: accessToken, expiration: expiration, lastRefresh: lastRefresh)
            self.accessToken = newAccessToken
        }
        self.refreshToken = refreshToken
        self.userName = userName
        self.profilePicture = profilePicture
        self.signInMethod = signInMethod
        self.webSessionCookies = webSessionCookies
    }
    
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        apiAppID = try values.decode(String.self, forKey: .apiAppID)
        apiAppSecret = try values.decode(String.self, forKey: .apiAppSecret)
        accessToken = try values.decodeIfPresent(AccessToken.self, forKey: .accessToken)
        refreshToken = try values.decodeIfPresent(String.self, forKey: .refreshToken)
        userName = try values.decodeIfPresent(String.self, forKey: .userName)
        profilePicture = try values.decodeIfPresent(String.self, forKey: .profilePicture)
        _userAgent = try values.decodeIfPresent(String.self, forKey: ._userAgent)
        signInMethod = try values.decodeIfPresent(SignInMethod.self, forKey: .signInMethod) ?? .apiKey
        webSessionCookies = try values.decodeIfPresent(String.self, forKey: .webSessionCookies)
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        
        try container.encode(id, forKey: .id)
        try container.encode(apiAppID, forKey: .apiAppID)
        try container.encode(apiAppSecret, forKey: .apiAppSecret)
        try container.encodeIfPresent(accessToken, forKey: .accessToken)
        try container.encodeIfPresent(refreshToken, forKey: .refreshToken)
        try container.encodeIfPresent(userName, forKey: .userName)
        try container.encodeIfPresent(profilePicture, forKey: .profilePicture)
        try container.encodeIfPresent(_userAgent, forKey: ._userAgent)
        try container.encode(signInMethod, forKey: .signInMethod)
        try container.encodeIfPresent(webSessionCookies, forKey: .webSessionCookies)
    }
    
    mutating func clearIdentity() {
        accessToken = nil
        refreshToken = nil
        userName = nil
        profilePicture = nil
        _userAgent = nil
    }
    
    func save(_ forceCreate: Bool = true) {
        RedditCredentialsManager.shared.saveCred(self, forceCreate: forceCreate)
    }
    
    func delete() {
        RedditCredentialsManager.shared.deleteCred(self)
    }
    
    func getUpToDateToken(forceRenew: Bool = false, saveToken: Bool = true) async -> AccessToken? {
        if isWebSession {
            guard let cookies = webSessionCookies, !cookies.isEmpty else { return nil }
            if !forceRenew, let accessToken = accessToken, Self.isTokenUsable(accessToken) {
                return accessToken
            }
            guard let minted = await RedditWebSession.mintToken(cookies: cookies, userAgent: userAgent) else { return nil }
            let newAccessToken = AccessToken(token: minted.token, expiration: minted.expiresIn, lastRefresh: Date())
            if saveToken {
                var newSelf = self
                newSelf.accessToken = newAccessToken
                newSelf.webSessionCookies = minted.cookies
                RedditCredentialsManager.shared.saveCred(newSelf, forceCreate: false)
            }
            return newAccessToken
        }
        
        guard let refreshToken = self.refreshToken, !apiAppID.isEmpty && !apiAppSecret.isEmpty else { return nil }
        if !forceRenew, let accessToken = self.accessToken, Self.isTokenUsable(accessToken) {
            return accessToken
        }
        return await fetchNewToken()
        
        func fetchNewToken() async -> AccessToken? {
            let payload = RedditAPI.RefreshAccessTokenPayload(refresh_token: refreshToken)
            let result = await RedditAPI.shared._doRequest(authenticated: false) { headers in
                let result = await AF.request(
                    "\(RedditAPI.redditWWWApiURLBase)/api/v1/access_token",
                    method: .post,
                    parameters: payload,
                    encoder: URLEncodedFormParameterEncoder(destination: .httpBody),
                    headers: headers
                )
                    .authenticate(username: apiAppID, password: apiAppSecret, persistence: .none)
                    .validate()
                    .serializingDecodable(RedditAPI.RefreshAccessTokenResponse.self).response.result
                return result
            }
            
            switch result {
            case .success(let data):
                let newAccessToken = RedditCredential.AccessToken(token: data.access_token, expiration: data.expires_in, lastRefresh: Date())
                if saveToken {
                    var newSelf = self
                    newSelf.accessToken = newAccessToken
                    RedditCredentialsManager.shared.saveCred(newSelf, forceCreate: false)
                }
                return newAccessToken
            case .failure(let error):
                print("pipo", error, payload)
                switch error.responseCode {
                case 401:
                    var selfCopy = self
                    selfCopy.refreshToken = nil
                    selfCopy.accessToken = nil
                    selfCopy.userName = nil
                    selfCopy.profilePicture = nil
                    selfCopy.save(false)
                default:
                    break
                }
                return nil
            }
        }
    }
    
    private static func isTokenUsable(_ accessToken: AccessToken) -> Bool {
        let lastRefresh = Double(accessToken.lastRefresh.timeIntervalSince1970)
        let expiration = Double(max(0, accessToken.expiration - 100))
        let now = Double(Date().timeIntervalSince1970)
        return (now - lastRefresh) < expiration
    }
    
    struct AccessToken: Equatable, Hashable, Codable {
        let token: String
        let expiration: Int
        let lastRefresh: Date
    }
    
    enum CredentialValidationState: String {
        case authorized, valid, invalid, maybeValid, empty
        
        func getMeta() -> Meta {
            return switch self {
            case .authorized: .init(color: .green, lottieIcon: "thumbup", label: "Perfect", description: "This means you can use this account normally.")
            case .maybeValid, .valid: .init(color: .orange, lottieIcon: "warning-appear", label: "Unauthorized", description: "This means you need to allow your credentials to access your account.")
            case .empty, .invalid: .init(color: .red, lottieIcon: "thumbdown", label: "Invalid", description: "This means that you credential info is wrong.")
            }
        }
        
        struct Meta: Equatable {
            let color: Color
            let lottieIcon: String
            let label: String
            let description: String
        }
    }
}

enum RedditWebSession {
    static let clientID = "0R-WAMhuoo-MyQ"
    static let loginURL = URL(string: "https://www.reddit.com/login")!
    static let tokenURL = "https://accounts.reddit.com/api/access_token"
    static let sessionCookieName = "reddit_session"
    
    struct MintedToken {
        let token: String
        let expiresIn: Int
        let cookies: String
    }
    
    private struct TokenResponse: Decodable {
        let access_token: String
        let expires_in: Int
    }
    
    static func mintToken(cookies: String, userAgent: String) async -> MintedToken? {
        var headers: HTTPHeaders = [
            "User-Agent": userAgent,
            "Cookie": cookies,
        ]
        headers.add(.authorization(username: clientID, password: ""))
        let response = await AF.request(
            tokenURL,
            method: .post,
            parameters: ["scopes": ["*"]],
            encoder: JSONParameterEncoder.default,
            headers: headers,
            requestModifier: { request in
                request.httpShouldHandleCookies = false
                request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            }
        )
            .validate()
            .serializingDecodable(TokenResponse.self).response
        
        guard case .success(let data) = response.result else { return nil }
        guard tokenSubject(data.access_token) == .account else { return nil }
        
        var renewedCookies = cookies
        if let url = response.request?.url, let fields = response.response?.headers.dictionary {
            let setCookies = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
            renewedCookies = merging(cookies, with: setCookies)
        }
        return MintedToken(token: data.access_token, expiresIn: data.expires_in, cookies: renewedCookies)
    }
    
    static func signIn(cookies: String, userAgent: String) async -> RedditCredential? {
        guard let minted = await mintToken(cookies: cookies, userAgent: userAgent) else { return nil }
        var credential = RedditCredential(apiAppID: "", apiAppSecret: "", signInMethod: .webSession, webSessionCookies: minted.cookies)
        credential.userAgent = userAgent
        credential.accessToken = RedditCredential.AccessToken(token: minted.token, expiration: minted.expiresIn, lastRefresh: Date())
        guard let me = await RedditAPI.shared.fetchMe(force: true, altCredential: credential, saveToken: false) else { return nil }
        credential.userName = me.name
        if let avatar = (me.subreddit?.icon_img ?? me.icon_img ?? me.snoovatar_img), let rootAvatar = rootURL(avatar)?.absoluteString {
            credential.profilePicture = rootAvatar
        }
        return credential
    }
    
    static func merging(_ header: String, with setCookies: [HTTPCookie]) -> String {
        var pairs: [(name: String, value: String)] = header.split(separator: ";").compactMap { pair in
            let parts = pair.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { return nil }
            return (String(parts[0]), String(parts[1]))
        }
        for cookie in setCookies {
            pairs.removeAll { $0.name == cookie.name }
            let expired = cookie.expiresDate.map { $0 <= Date() } ?? false
            if !expired, !cookie.value.isEmpty {
                pairs.append((cookie.name, cookie.value))
            }
        }
        return pairs.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }
    
    static func sessionCookieValue(from cookies: [HTTPCookie]) -> String? {
        redditCookies(cookies).first { $0.name == sessionCookieName && !$0.value.isEmpty }?.value
    }
    
    static func cookieHeader(from cookies: [HTTPCookie]) -> String? {
        guard sessionCookieValue(from: cookies) != nil else { return nil }
        return redditCookies(cookies).map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }
    
    private static func redditCookies(_ cookies: [HTTPCookie]) -> [HTTPCookie] {
        cookies.filter { cookie in
            let domain = cookie.domain.lowercased()
            return domain == "reddit.com" || domain.hasSuffix(".reddit.com")
        }
    }
    
    private enum TokenSubject {
        case account, signedOut, unknown
    }
    
    private static func tokenSubject(_ token: String) -> TokenSubject {
        guard let subject = jwtClaims(token)?["sub"] as? String else { return .unknown }
        return subject.hasPrefix("loid") ? .signedOut : .account
    }
    
    private static func jwtClaims(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}
