import Foundation

private struct StopError: Error {}

private func c(_ name: String, path: String? = nil) -> EpisodePlaylistOrder.Candidate {
  EpisodePlaylistOrder.Candidate(name: name, path: path ?? "/media/\(name)")
}

private func order(_ candidates: [EpisodePlaylistOrder.Candidate], current: Int,
                   videoCount: Int) -> [Int] {
  EpisodePlaylistOrder.orderedIndices(for: candidates, current: current,
                                      videoCount: videoCount, checkCancellation: {})
}

private func order(_ candidates: [EpisodePlaylistOrder.Candidate], current: Int, videoCount: Int,
                   checkCancellation: () throws -> Void) rethrows -> [Int] {
  try EpisodePlaylistOrder.orderedIndices(for: candidates, current: current, videoCount: videoCount,
                                          checkCancellation: checkCancellation)
}

@main
struct EpisodePlaylistOrderChecks {
  static func main() {
    // Tagged seasoned series: E1 previous, current E2, then E3 -> E10 -> S2E1.
    // Unrelated titles, an absolute "Ep" of the same series, and same-series audio
    // must not join the queue.
    let tagged: [EpisodePlaylistOrder.Candidate] = [
      c("[Group] Show.Name S01E01 Title [720p]"),
      c("Unrelated Movie 2019"),
      c("[Group] Show.Name S01E02 Title [720p]"),
      c("Show Name Extra"),
      c("[Group] Show.Name S01E03 Title [720p]"),
      c("Show.Name Ep04"),
      c("[Group] Show.Name S01E10 Title [720p]"),
      c("Show.Name.S02E01.720p"),
      c("Another Show S01E02"),
      c("Show.Name S01E04"),  // audio partition
      c("Show.Name - 05"),    // audio partition
    ]
    precondition(order(tagged, current: 2, videoCount: 9) == [0, 2, 4, 6, 7],
                 "tagged seasoned series queues only recognized episodes")

    // Mixed explicit markers of one series: S, 1x, long-form Season/Episode.
    // A same-title absolute "Episode" must not cross into a seasoned queue.
    let markers: [EpisodePlaylistOrder.Candidate] = [
      c("Show S02E03"),
      c("Show 1x05"),
      c("Show Season 3 Episode 2"),
      c("Show S01E02"),
      c("Show Episode 4"),
    ]
    precondition(order(markers, current: 1, videoCount: 5) == [3, 1, 0, 2],
                 "mixed S/1x/Season-Episode markers order by (season, episode)")

    // Explicit season/episode markers win over x-form text inside the title.
    let markerInTitle = [c("Show 4x4 Eyes S02E03"), c("Show 4x4 Eyes S02E04"), c("Show S04E04")]
    precondition(order(markerInTitle, current: 0, videoCount: 3) == [0, 1],
                 "explicit marker beats x-form text in the title")

    // Resolution tags at the end of a title are stripped; year qualifiers are not.
    let titleQualifiers = [c("Show [1080p] S01E01"), c("Show S01E02"), c("Show (2024) S01E03"),
                           c("Show (720p) S01E04")]
    precondition(order(titleQualifiers, current: 0, videoCount: 4) == [0, 1, 3],
                 "quality tags merge into the series, year qualifiers stay distinct")

    // Spaced revision suffixes, bare E markers, Ep markers, and plain numbers
    // share one absolute queue.
    let spacedVersion = [c("Show - 01 v2"), c("Show E02"), c("Show Ep03"), c("Show - 04")]
    precondition(order(spacedVersion, current: 0, videoCount: 4) == [0, 1, 2, 3],
                 "spaced revisions and E/Ep markers join the absolute queue")

    // Duplicates: the loaded file keeps its own position even when its path sorts
    // after the duplicate copy; other duplicate positions pick the stable
    // lexicographically first path.
    let duplicates: [EpisodePlaylistOrder.Candidate] = [
      c("Show S01E02", path: "/a/Show S01E02.mkv"),
      c("Show S01E02", path: "/z/Show S01E02.mkv"),
      c("Show S01E01", path: "/m/Show S01E01.mkv"),
      c("Show S01E03", path: "/z/Show S01E03.mkv"),
      c("Show S01E03", path: "/a/Show S01E03.mkv"),
    ]
    precondition(order(duplicates, current: 1, videoCount: 5) == [2, 1, 4],
                 "current duplicate wins; other duplicates pick deterministic path")

    // Bare trailing numbers after release tags mix with Ep markers; seasoned
    // entries of the same title must not cross into an absolute queue.
    let bare: [EpisodePlaylistOrder.Candidate] = [
      c("Show - 01 [1080p]"),
      c("Show - 02 x265 WEB-DL"),
      c("Show - 03 BluRay REMUX"),
      c("Show - Ep04 (Group)"),
      c("Show - 05v2"),
      c("Another - 06"),
      c("Show - S01E07"),
    ]
    precondition(order(bare, current: 1, videoCount: 7) == [0, 1, 2, 3, 4],
                 "bare numbers and Ep markers share one absolute queue")

    // Crossing between seasons is fine: position order, not input order.
    let seasons: [EpisodePlaylistOrder.Candidate] = [
      c("Show S02E01"),
      c("Show S01E02"),
    ]
    precondition(order(seasons, current: 1, videoCount: 2) == [1, 0],
                 "recognized entries cross seasons in position order")

    // Sole recognized anchor queues nothing beyond itself.
    let unmatched: [EpisodePlaylistOrder.Candidate] = [
      c("Nothing Related"),
      c("Movie S01E01"),
      c("Also Unrelated 05"),
    ]
    precondition(order(unmatched, current: 1, videoCount: 3) == [1],
                 "unmatched anchor returns only itself")

    // Missing episodes are skipped without breaking the run.
    let gap: [EpisodePlaylistOrder.Candidate] = [
      c("Show - 01"),
      c("Show - 03"),
      c("Show - 04"),
    ]
    precondition(order(gap, current: 0, videoCount: 3) == [0, 1, 2],
                 "missing episodes are skipped")

    // Calendar dates and bare years are not episodes: generic folders keep
    // natural ordering with video before audio.
    let generic: [EpisodePlaylistOrder.Candidate] = [
      c("Beta Video"),
      c("Alpha Movie 2020"),
      c("Daily Show 2024.01.15"),
      c("Gamma Audio"),
      c("Aardvark Audio"),
    ]
    precondition(order(generic, current: 2, videoCount: 3) == [1, 0, 2, 4, 3],
                 "unrecognized folders keep natural sort, video before audio")

    // Loaded file is the last episode; single-entry lists are stable.
    let tail: [EpisodePlaylistOrder.Candidate] = [
      c("Show - 01"),
      c("Show - 02"),
      c("Show - 03"),
    ]
    precondition(order(tail, current: 2, videoCount: 3) == [0, 1, 2],
                 "current can be the last entry")
    precondition(order([c("Solo - 01")], current: 0, videoCount: 1) == [0],
                 "single recognized entry returns itself")
    precondition(order([c("Solo Song")], current: 0, videoCount: 0) == [0],
                 "single audio entry returns itself")

    // Unicode titles normalize like ASCII ones.
    let unicode: [EpisodePlaylistOrder.Candidate] = [
      c("アニメ - 01"),
      c("アニメ - 02"),
      c("別アニメ - 01"),
    ]
    precondition(order(unicode, current: 0, videoCount: 3) == [0, 1],
                 "unicode series titles match themselves only")
    let accents: [EpisodePlaylistOrder.Candidate] = [
      c("Café S01E01"),
      c("café S01E02"),
    ]
    precondition(order(accents, current: 0, videoCount: 2) == [0, 1],
                 "accented titles match case-insensitively")

    // Cancellation during the candidate scan propagates.
    var calls = 0
    do {
      _ = try order(tagged, current: 2, videoCount: 9) {
        calls += 1
        if calls == 3 { throw StopError() }
      }
      preconditionFailure("cancellation did not stop ordering")
    } catch is StopError {
      precondition(calls == 3, "cancellation should surface on the third check")
    } catch {
      preconditionFailure("unexpected error \(error)")
    }

    // Larger mixed library: only the anchor's series and marker kind may join,
    // in (season, episode) order.
    let library: [EpisodePlaylistOrder.Candidate] = [
      c("Mega Show S01E01 1080p"),
      c("Random Documentary"),
      c("Mega Show S01E03"),
      c("Mega Show S01E04v2"),
      c("Mega.Show.1x05.720p"),
      c("[SubGroup] Mega Show S01E06"),
      c("Mega Show S02E01"),
      c("Mega Show Season 2 Episode 3"),
      c("Mega Show S01E02E03"),
      c("Mega Show Ep07"),
      c("Mega Show - 08"),
      c("Mega Show S01E02"),
      c("Mega Show Extra Scenes"),
      c("Other Show S01E01"),
      c("Mega Show 2020"),
      c("Mega Show S01E05x"),
      c("MegaShow S01E01"),
      c("Mega Show S01E07"),
      c("Mega Show S1E9"),
      c("Mega Show S01 E10"),
      c("Daily Mega Show 2024.03.01"),
      c("Mega Show S01E11.English"),
      c("Mega Show S01E12E13"),
      c("Mega Show S01E15 [h264]"),
      c("Some Audio Note"),
      c("Mega Show S01E16 (BD)"),
      c("Mega Show S01E20"),
      c("Mega Show S01E30"),
      c("Mega Show S01E40"),
      c("Mega Show S01E50"),
      c("Mega Show S01E08"),  // audio partition
      c("Mega Show - 09"),    // audio partition
      c("Unrelated Song"),    // audio partition
    ]
    precondition(order(library, current: 11, videoCount: 30)
                 == [0, 11, 2, 3, 4, 5, 17, 18, 19, 21, 23, 25, 26, 27, 28, 29, 6, 7],
                 "mixed library queues only same-series recognized episodes")

    print("episode playlist order checks passed")
  }
}
