//
//  Onboarding.swift
//  winston
//
//  Created by Igor Marcossi on 31/07/23.
//

import SwiftUI
import Defaults
import WebKit
import UIKit

struct Onboarding: View {
  @State private var showingSignIn = false
  @State private var errorMessage: String?
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    NavigationStack {
      Group {
        if showingSignIn {
          RedditWebSignInView(
            onCancel: { showingSignIn = false },
            onSignedIn: { credential in
              var signedIn = credential
              if let existing = RedditCredentialsManager.shared.credentials.first(where: {
                $0.id != signedIn.id && $0.isWebSession && $0.userName?.lowercased() == signedIn.userName?.lowercased()
              }) {
                signedIn.id = existing.id
              }
              Defaults[.GeneralDefSettings].redditCredentialSelectedID = signedIn.id
              signedIn.save()
              RedditCredentialsManager.shared.updateMe(altCred: signedIn)
              Nav.present(nil)
            },
            onFailure: { errorMessage = "Sign-in couldn't be completed. Check your connection and try again." }
          )
        } else {
          welcome
        }
      }
      .background(
        LinearGradient(
          gradient: Gradient(stops: generateGradientStops(Color.starsBGGradient)),
          startPoint: .top,
          endPoint: .bottom
        )
        .frame(maxWidth: .infinity, maxHeight: colorScheme == .dark ? 220 : .infinity)
        .ignoresSafeArea(),
        alignment: .bottom
      )
    }
  }

  private var welcome: some View {
    VStack(spacing: 20) {
      Spacer()

      Image(.winstonNoBG)
        .resizable()
        .scaledToFit()
        .frame(height: 128)

      VStack(spacing: 8) {
        Text("Winston for Reddit")
          .fontSize(34, .bold)

        Text("Sign in with your Reddit account. No API key needed — choose Continue with Google on Reddit's sign-in page if you want.")
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: 320)
          .foregroundStyle(.secondary)
      }
      .multilineTextAlignment(.center)

      VStack(spacing: 12) {
        Button {
          errorMessage = nil
          showingSignIn = true
        } label: {
          Label("Sign in with Reddit", systemImage: "person.fill.badge.plus")
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.action)
        .controlSize(.large)

        Button("Use my own API key instead") {
          Defaults[.GeneralDefSettings].onboardingState = .dismissed
          Nav.present(.editingCredential(.init()))
        }
        .buttonStyle(.actionOutlined)
      }
      .frame(maxWidth: 340)

      if let errorMessage {
        Text(errorMessage)
          .fontSize(14, .medium)
          .foregroundStyle(.red)
          .multilineTextAlignment(.center)
      }

      Text("Your sign-in goes directly to Reddit. Winston has no account server and no analytics.")
        .fontSize(13)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: 300)

      Spacer()
    }
    .padding(.horizontal, 24)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .overlay(alignment: .topTrailing) {
      Button("Not now") {
        Defaults[.GeneralDefSettings].onboardingState = .dismissed
        Nav.present(nil)
      }
      .padding()
      .foregroundStyle(.secondary)
    }
  }
}

struct RedditWebSignInView: View {
  var onCancel: () -> Void
  var onSignedIn: (RedditCredential) -> Void
  var onFailure: () -> Void

  @State private var phase: Phase = .browsing
  @State private var attempt = 0

  private enum Phase: Equatable {
    case browsing, finishing, failed
  }

  var body: some View {
    RedditWebLoginWebView { cookies, userAgent in
      await finish(cookies: cookies, userAgent: userAgent)
    } onLoadFailed: {
      phase = .failed
      onFailure()
    }
    .id(attempt)
    .overlay {
      if phase != .browsing {
        VStack(spacing: 16) {
          switch phase {
          case .browsing:
            EmptyView()
          case .finishing:
            ProgressView()
            Text("Signing in…").fontSize(17, .semibold)
          case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
              .fontSize(40)
              .foregroundStyle(.orange)
            Text("Couldn't sign in to Reddit")
              .fontSize(17, .semibold)
            Button("Try again", systemImage: "arrow.clockwise", action: startOver)
              .buttonStyle(.action)
          }
        }
        .multilineTextAlignment(.center)
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
      }
    }
    .navigationTitle("Sign in with Reddit")
    .navigationBarTitleDisplayMode(.inline)
    .navigationBarBackButtonHidden(phase == .finishing)
    .interactiveDismissDisabled(phase == .finishing)
    .toolbar {
      if phase != .finishing {
        ToolbarItem(placement: .topBarLeading) {
          Button("Cancel", action: onCancel)
        }
      }
    }
  }

  private func startOver() {
    attempt += 1
    phase = .browsing
  }

  @MainActor
  private func finish(cookies: String, userAgent: String) async -> Bool {
    phase = .finishing
    if let signedIn = await RedditWebSession.signIn(cookies: cookies, userAgent: userAgent) {
      onSignedIn(signedIn)
    } else {
      phase = .failed
      onFailure()
    }
    return true
  }
}

private struct RedditWebLoginWebView: UIViewRepresentable {
  var onSession: @MainActor (_ cookies: String, _ userAgent: String) async -> Bool
  var onLoadFailed: @MainActor () -> Void

  func makeCoordinator() -> Coordinator {
    Coordinator(onSession: onSession, onLoadFailed: onLoadFailed)
  }

  func makeUIView(context: Context) -> WKWebView {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    let webView = WKWebView(frame: .zero, configuration: configuration)
    webView.navigationDelegate = context.coordinator
    webView.uiDelegate = context.coordinator
    webView.allowsBackForwardNavigationGestures = true
    webView.load(URLRequest(url: RedditWebSession.loginURL))
    context.coordinator.startPolling(webView)
    return webView
  }

  func updateUIView(_: WKWebView, context _: Context) {}

  static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
    coordinator.stop()
    webView.stopLoading()
  }

  @MainActor
  final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
    private let onSession: @MainActor (String, String) async -> Bool
    private let onLoadFailed: @MainActor () -> Void
    private var popup: WKWebView?
    private var poll: Task<Void, Never>?
    private var pageLoaded = false
    private var checking = false
    private var done = false
    private var reportedSession: String?

    init(onSession: @escaping @MainActor (String, String) async -> Bool, onLoadFailed: @escaping @MainActor () -> Void) {
      self.onSession = onSession
      self.onLoadFailed = onLoadFailed
    }

    func startPolling(_ webView: WKWebView) {
      poll = Task { [weak self, weak webView] in
        while !Task.isCancelled {
          try? await Task.sleep(for: .seconds(2))
          guard let self, let webView, !Task.isCancelled else { return }
          await self.checkSignedIn(webView)
        }
      }
    }

    func stop() {
      done = true
      poll?.cancel()
      closePopup()
    }

    func webView(_ webView: WKWebView, didFinish _: WKNavigation!) {
      guard webView !== popup else { return }
      pageLoaded = true
      Task { await checkSignedIn(webView) }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation _: WKNavigation!, withError error: Error) {
      guard webView !== popup, !pageLoaded, (error as? URLError)?.code != .cancelled else { return }
      onLoadFailed()
    }

    private static let signInPopupHosts = ["appleid.apple.com", "accounts.google.com"]

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures _: WKWindowFeatures) -> WKWebView? {
      guard let host = navigationAction.request.url?.host?.lowercased(), Self.signInPopupHosts.contains(host), popup == nil else {
        webView.load(navigationAction.request)
        return nil
      }
      let popup = WKWebView(frame: webView.bounds, configuration: configuration)
      popup.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      popup.navigationDelegate = self
      popup.uiDelegate = self
      webView.addSubview(popup)
      self.popup = popup
      return popup
    }

    func webViewDidClose(_ webView: WKWebView) {
      if webView === popup {
        closePopup()
      }
    }

    private func closePopup() {
      popup?.stopLoading()
      popup?.removeFromSuperview()
      popup = nil
    }

    private func checkSignedIn(_ webView: WKWebView) async {
      guard pageLoaded, !checking, !done else { return }
      checking = true
      defer { checking = false }

      let cookies = await allCookies(webView)
      guard
        let session = RedditWebSession.sessionCookieValue(from: cookies), session != reportedSession,
        let header = RedditWebSession.cookieHeader(from: cookies), !done
      else { return }

      let userAgent = await userAgent(webView)
      guard !done else { return }
      reportedSession = session
      if await onSession(header, userAgent) {
        stop()
      }
    }

    private func allCookies(_ webView: WKWebView) async -> [HTTPCookie] {
      await withCheckedContinuation { continuation in
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
          continuation.resume(returning: cookies)
        }
      }
    }

    private func userAgent(_ webView: WKWebView) async -> String {
      await withCheckedContinuation { continuation in
        webView.evaluateJavaScript("navigator.userAgent") { result, _ in
          continuation.resume(returning: result as? String ?? RedditCredential.defaultUserAgent())
        }
      }
    }
  }
}

func generateGradientStops(_ color: Color) -> [Gradient.Stop] {
  let opacities = [
    0.0, 0.004, 0.014, 0.03, 0.051, 0.075, 0.102, 0.131, 0.159, 0.188, 0.215, 0.239, 0.26, 0.276, 0.286, 0.29
  ]
  let locations = [
    0.0, 0.081, 0.155, 0.225, 0.29, 0.353, 0.412, 0.471, 0.529, 0.588, 0.647, 0.71, 0.775, 0.845, 0.919, 1.0
  ]
  
  return zip(opacities, locations).map { Gradient.Stop(color: color.opacity($0.0), location: $0.1) }
}
