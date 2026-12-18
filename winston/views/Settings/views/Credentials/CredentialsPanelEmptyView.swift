//
//  CredentialsPanelEmptyView.swift
//  winston
//
//  Created by Igor Marcossi on 31/12/23.
//

import SwiftUI
import Defaults

struct CredentialsPanelEmptyView: View {
  var body: some View {
    VStack(spacing: 20) {
      VStack(spacing: 16) {
        Image(.emptyCredential)
          .resizable()
          .frame(136)
          .clipShape(Circle())
        VStack(spacing: 4) {
          Text("Omg, no credentials!")
            .fontSize(24, .bold)
          Text("Sign in with your Reddit account. No API key needed.").fontSize(16, .medium).opacity(0.75)
        }
      }
      
      VStack(spacing: 16) {
        Button("Sign in with Reddit", systemImage: "person.fill.badge.plus") {
          Defaults[.GeneralDefSettings].onboardingState = .active
          Nav.present(.onboarding)
        }
        .buttonStyle(.action)
        
        Button("Use my own API key") {
          Nav.present(.editingCredential(.init()))
        }
        .buttonStyle(.actionOutlined)
      }
      
    }
    .compositingGroup()
    .multilineTextAlignment(.center)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}
