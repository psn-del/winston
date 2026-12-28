//
//  searchUsers.swift
//  winston
//
//  Created by Igor Marcossi on 11/07/23.
//

import Foundation
import Alamofire

extension RedditAPI {
  func searchUsers(_ query: String) async -> [UserData]? {
    await searchUsersPage(query)?.users
  }
  
  func searchUsersPage(_ query: String, after: String? = nil) async -> (users: [UserData], after: String?)? {
    let params = SearchUserPayload(q: query, after: after ?? "")
    switch await self.doRequest("\(RedditAPI.redditApiURLBase)/users/search.json", method: .get, params: params, paramsLocation: .queryString, decodable: Listing<Either<UserData, BannedUser>>.self, webSessionAuth: .cookie())  {
    case .success(let data):
      guard let listing = data.data else { return nil }
      var result: [UserData] = []
      listing.children?.forEach({ x in
        switch x.data {
        case .first(let el):
          result.append(el)
        case .second(_):
          break
        case .none:
          break
        }
      })
      return (result, listing.after)
    case .failure(let error):
      print(error)
      return nil
    }
  }
  
  struct BannedUser: Codable, Hashable {
    let is_suspended: Bool?
    let is_blocked: Bool?
    let name: String?
  }
  
  struct SearchUserPayload: Codable {
    var count = 0
    var limit = 100
    var show = "all"
    var q: String
    var after = ""
    var search_query_id = UUID().uuidString
    var typeahead_active = false
    var sr_detail = true
    var sort = "relevance"
    var raw_json = 1
    
    init(q: String, after: String) {
      self.q = q
      self.after = after
    }
  }
}
