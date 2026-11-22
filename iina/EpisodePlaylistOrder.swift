//
//  EpisodePlaylistOrder.swift
//  iina
//

import Foundation

/// Filename-only ordering for the automatic queue created when one local file is opened.
enum EpisodePlaylistOrder {
  struct Candidate {
    let name: String
    let path: String
  }

  private struct Position: Hashable, Comparable {
    let season: Int?
    let episode: Int

    static func < (lhs: Position, rhs: Position) -> Bool {
      (lhs.season ?? -1, lhs.episode) < (rhs.season ?? -1, rhs.episode)
    }
  }

  private struct Episode {
    let series: String
    let position: Position
  }

  private static let seasonEpisode = try! NSRegularExpression(
    pattern: #"^(.+?)[\s._-]++s(?:eason)?[\s._-]*+([0-9]{1,3})[\s._-]*+e(?:p(?:isode)?)?[\s._-]*+([0-9]{1,4})(?:v[0-9]{1,2})?(?![\p{L}\p{N}])"#,
    options: .caseInsensitive)
  private static let xEpisode = try! NSRegularExpression(
    pattern: #"^(.+?)[\s._-]++([0-9]{1,3})x([0-9]{1,4})(?:v[0-9]{1,2})?(?![\p{L}\p{N}])"#,
    options: .caseInsensitive)
  private static let absoluteEpisode = try! NSRegularExpression(
    pattern: #"^(.+?)[\s._-]++e(?:p(?:isode)?)?[\s._-]*+([0-9]{1,4})(?:v[0-9]{1,2})?(?![\p{L}\p{N}])"#,
    options: .caseInsensitive)
  private static let releaseSuffix = try! NSRegularExpression(
    pattern: #"(?:[\s._-]*+(?:\[[^\[\]]*+\]|\([^()]*+\))|[\s._-]++(?:\d{3,4}p|4k|2160i|1080i|x26[45]|h\.?26[45]|hevc|av1|aac|webrip|web[ ._-]?dl|bluray|remux|v[0-9]{1,2}))+$"#,
    options: .caseInsensitive)
  private static let calendarDate = try! NSRegularExpression(
    pattern: #"(?:^|[^\p{N}])(?:19|20)[0-9]{2}[\s._-][0-9]{1,2}[\s._-][0-9]{1,2}$"#)
  private static let bareEpisode = try! NSRegularExpression(
    pattern: #"^(.+?)[\s._-]++([0-9]{1,3})(?:v[0-9]{1,2})?$"#,
    options: .caseInsensitive)
  private static let releasePrefix = try! NSRegularExpression(pattern: #"^(?:\s*\[[^\[\]]+\])+[\s._-]*(?=\S)"#)
  private static let titleQualityTag = try! NSRegularExpression(
    pattern: #"[\s._-]+(?:\[(?:[0-9]{3,4}p|4k)\]|\((?:[0-9]{3,4}p|4k)\))$"#,
    options: .caseInsensitive)

  private static func parse(_ name: String) -> Episode? {
    let source = name as NSString
    let range = NSRange(location: 0, length: source.length)
    let stem: NSString
    let match: NSTextCheckingResult
    let season: Int?
    let episodeGroup: Int
    if let marked = seasonEpisode.firstMatch(in: name, range: range)
      ?? xEpisode.firstMatch(in: name, range: range) {
      stem = source
      match = marked
      season = Int(stem.substring(with: match.range(at: 2)))
      episodeGroup = 3
    } else if let absolute = absoluteEpisode.firstMatch(in: name, range: range) {
      stem = source
      match = absolute
      season = nil
      episodeGroup = 2
    } else {
      let bare = releaseSuffix.stringByReplacingMatches(in: name, range: range, withTemplate: "")
      stem = bare as NSString
      let bareRange = NSRange(location: 0, length: stem.length)
      guard calendarDate.firstMatch(in: bare, range: bareRange) == nil,
            let found = bareEpisode.firstMatch(in: bare, range: bareRange) else { return nil }
      match = found
      season = nil
      episodeGroup = 2
    }
    guard let number = Int(stem.substring(with: match.range(at: episodeGroup))) else { return nil }
    let title = stem.substring(with: match.range(at: 1))
    let prefixRange = NSRange(location: 0, length: (title as NSString).length)
    let untagged = releasePrefix.stringByReplacingMatches(in: title, range: prefixRange, withTemplate: "")
    // A title that is itself bracketed ("[Show]") has no tag to strip; key from it as-is.
    let keyTitle = untagged.contains(where: { $0.isLetter || $0.isNumber }) ? untagged : title
    let titleRange = NSRange(location: 0, length: (keyTitle as NSString).length)
    let cleaned = titleQualityTag.stringByReplacingMatches(in: keyTitle, range: titleRange, withTemplate: "")
    let series = cleaned.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    guard !series.isEmpty else { return nil }
    return Episode(series: series, position: Position(season: season, episode: number))
  }

  static func orderedIndices(for candidates: [Candidate], current: Int, videoCount: Int,
                             checkCancellation: () throws -> Void) rethrows -> [Int] {
    func precedes(_ a: Int, _ b: Int) -> Bool {
      candidates[a].path.utf8.lexicographicallyPrecedes(candidates[b].path.utf8)
    }

    try checkCancellation()
    guard let anchor = parse(candidates[current].name) else {
      let result = candidates.indices.sorted { a, b in
        if (a < videoCount) != (b < videoCount) { return a < b }
        switch candidates[a].name.localizedStandardCompare(candidates[b].name) {
        case .orderedAscending: return true
        case .orderedDescending: return false
        case .orderedSame: return precedes(a, b)
        }
      }
      try checkCancellation()
      return result
    }

    var selected = [anchor.position: current]
    let matchingKind = current < videoCount ? 0..<videoCount : videoCount..<candidates.count
    for index in matchingKind where index != current {
      try checkCancellation()
      guard let candidate = parse(candidates[index].name), candidate.series == anchor.series,
            (candidate.position.season == nil) == (anchor.position.season == nil) else { continue }
      if let existing = selected[candidate.position], existing == current || !precedes(index, existing) {
        continue
      }
      selected[candidate.position] = index
    }
    return selected.keys.sorted().compactMap { selected[$0] }
  }
}
