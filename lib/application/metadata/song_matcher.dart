import 'package:connectivity_plus/connectivity_plus.dart';

import '../../data/remote/itunes_api.dart';
import '../../data/remote/musicbrainz_api.dart';
import '../../domain/entities/library_entities.dart';
import 'metadata_cleaner.dart';

/// Given a cleaned filename (+ any tags already on the file), queries
/// metadata sources in priority order and returns the best-scoring match.
///
/// Source priority:
///   iTunes (multi-storefront) → MusicBrainz (fallback)
///
/// iTunes is queried first because it has no strict 1 req/sec global throttle,
/// carries cover artwork URLs, genre, release year, and track number, and
/// covers Indian/English/JP/RU/AE catalogs well (~15-25 min for 2,000 songs).
/// MusicBrainz runs as fallback when iTunes finds no match or low confidence,
/// throttled to >= 1.1 s between calls to respect its 1 req/sec limit.
class SongMatcher {
  final MusicBrainzApi musicBrainz;
  final ItunesApi itunes;

  SongMatcher({required this.musicBrainz, required this.itunes});

  /// Ordered storefront attempts: 'in' (Tamil/Hindi/Telugu/Malayalam + English),
  /// 'us' (broad global), 'jp' (anime/eurobeat), 'ru', 'ae'.
  static const List<String> _storefrontsToTry = ['in', 'us', 'jp', 'ru', 'ae'];

  /// Confidence at/above which a storefront result (e.g. Title + Artist = 0.8)
  /// is accepted immediately without querying remaining storefronts.
  static const double _earlyStopConfidence = 0.80;

  /// MusicBrainz enforces a strict 1 req/sec global limit.
  static DateTime? _lastMbRequestAt;

  static Future<void> _throttleMusicBrainz() async {
    final last = _lastMbRequestAt;
    if (last != null) {
      final elapsed = DateTime.now().difference(last).inMilliseconds;
      if (elapsed < 1100) {
        await Future.delayed(Duration(milliseconds: 1100 - elapsed));
      }
    }
    _lastMbRequestAt = DateTime.now();
  }

  static String? _extractPrimaryArtist(String? rawArtist) {
    if (rawArtist == null) return null;
    final trimmed = rawArtist.trim();
    if (trimmed.isEmpty || trimmed.toLowerCase().contains('unknown')) return null;

    final cleaned = MetadataCleaner.clean(trimmed);
    if (cleaned.isEmpty) return null;

    // Split multi-artist credits (e.g. "A.R. Rahman/ Shreya Ghoshal",
    // "Anirudh Ravichander, Super Subu") while preserving stylised names like "ALEX&RUS".
    final primary = cleaned
        .split(RegExp(r'\s*(?:,|/|;|\s+&\s+|\bfeat\.?|\bft\.?)\s*', caseSensitive: false))
        .first
        .trim();
    return primary.isNotEmpty ? primary : cleaned;
  }

  /// Returns true when we are on Wi-Fi (or when the check can't be run).
  static Future<bool> isOnWifi() async {
    try {
      final result = await Connectivity().checkConnectivity();
      return result.contains(ConnectivityResult.wifi);
    } catch (_) {
      return true; // fail-open: don't block if check throws
    }
  }

  Future<MetadataResult?> match({
    required String rawFilename,
    String? knownTitle,
    String? knownArtist,
    String? knownAlbum,
    Duration? knownDuration,
    /// When true and MusicBrainz matches without artwork, still query iTunes
    /// so coverless tracks can receive album art.
    bool needArtwork = false,
    /// When true, skip network calls and return null immediately.
    bool offlineMode = false,
  }) async {
    if (offlineMode) return null;

    // Prefer clean knownTitle if available, otherwise clean the filename
    String cleanedQuery = '';
    if (knownTitle != null &&
        knownTitle.trim().isNotEmpty &&
        !knownTitle.toLowerCase().contains('unknown') &&
        !knownTitle.contains(RegExp(r'\.(mp3|m4a|flac|wav|ogg)$', caseSensitive: false))) {
      cleanedQuery = MetadataCleaner.clean(knownTitle);
    }
    if (cleanedQuery.isEmpty) {
      cleanedQuery = MetadataCleaner.clean(rawFilename);
    }
    if (cleanedQuery.isEmpty) return null;

    // Clean and extract primary artist; filter out "Unknown Artist" placeholders
    // and site tags like "- MassTamilan.org" that poison API queries.
    final effectiveArtist = _extractPrimaryArtist(knownArtist);

    // --- 1. Try iTunes first (fast, covers + genre/year/track) ---
    MetadataResult? best;
    double bestScore = 0;
    String? networkError;

    final itunesTerm = (effectiveArtist != null &&
            !cleanedQuery.toLowerCase().contains(effectiveArtist.toLowerCase()))
        ? '$cleanedQuery $effectiveArtist'
        : cleanedQuery;

    for (var i = 0; i < _storefrontsToTry.length; i++) {
      final country = _storefrontsToTry[i];
      try {
        var candidates = await itunes.search(term: itunesTerm, limit: 5, country: country);
        if (candidates.isEmpty && itunesTerm != cleanedQuery) {
          candidates = await itunes.search(term: cleanedQuery, limit: 5, country: country);
        }

        for (final c in candidates) {
          final score = _score(
            candidateTitle: c['trackName'] as String? ?? '',
            candidateArtist: c['artistName'] as String? ?? '',
            candidateAlbum: c['collectionName'] as String?,
            candidateDurationMs: (c['trackTimeMillis'] as num?)?.toInt(),
            cleanedQuery: cleanedQuery,
            knownArtist: effectiveArtist,
            knownAlbum: knownAlbum,
            knownDuration: knownDuration,
          );
          final artUrl = c['artworkUrl100'] as String?;
          final upgradesMissingArt = needArtwork &&
              best != null &&
              best.artworkUrl == null &&
              artUrl != null &&
              score >= bestScore;
          if (score > bestScore || upgradesMissingArt) {
            bestScore = score;
            best = MetadataResult(
              id: '',
              officialTitle: c['trackName'] as String? ?? cleanedQuery,
              officialArtist: c['artistName'] as String? ?? 'Unknown Artist',
              album: c['collectionName'] as String?,
              genre: c['primaryGenreName'] as String?,
              year: _yearFrom(c['releaseDate'] as String?),
              track: c['trackNumber'] as int?,
              artworkUrl: artUrl,
              confidence: score,
              source: 'itunes ($country)',
            );
          }
        }
      } catch (e) {
        networkError ??= e.toString();
      }

      if (bestScore >= _earlyStopConfidence && (!needArtwork || best?.artworkUrl != null)) {
        return best;
      }

      if (i < _storefrontsToTry.length - 1) {
        await Future.delayed(const Duration(milliseconds: 120));
      }
    }

    // If iTunes got a decent match (and cover if needed), skip MusicBrainz throttle.
    if (best != null && bestScore >= 0.65 && (!needArtwork || best.artworkUrl != null)) {
      return best;
    }

    // --- 2. Fall back to MusicBrainz (throttled to 1 req/sec) ---
    try {
      await _throttleMusicBrainz();
      List<Map<String, dynamic>> mbCandidates;
      try {
        mbCandidates = await musicBrainz.searchRecording(
          title: cleanedQuery,
          artist: effectiveArtist,
          limit: 5,
        );
      } catch (e) {
        if (e.toString().contains('503')) {
          await Future.delayed(const Duration(milliseconds: 1500));
          _lastMbRequestAt = DateTime.now();
          mbCandidates = await musicBrainz.searchRecording(
            title: cleanedQuery,
            artist: effectiveArtist,
            limit: 5,
          );
        } else {
          rethrow;
        }
      }

      for (final c in mbCandidates) {
        final title = c['title'] as String? ?? '';
        final artistCreditList = c['artist-credit'] as List?;
        final artistCredit = (artistCreditList != null && artistCreditList.isNotEmpty)
            ? artistCreditList.first
            : null;
        final artist = (artistCredit != null && artistCredit is Map)
            ? ((artistCredit['artist'] as Map?)?['name'] as String?) ?? ''
            : '';
        final releases = c['releases'] as List?;
        String? album;
        if (releases != null && releases.isNotEmpty) {
          final firstRelease = releases.first;
          if (firstRelease is Map) {
            album = firstRelease['title'] as String?;
          }
        }

        if (title.isEmpty) continue;

        final score = _score(
          candidateTitle: title,
          candidateArtist: artist,
          candidateAlbum: album,
          candidateDurationMs: ((c['length'] as num?)?.toInt()),
          cleanedQuery: cleanedQuery,
          knownArtist: effectiveArtist,
          knownAlbum: knownAlbum,
          knownDuration: knownDuration,
        );

        if (best == null || score > bestScore) {
          bestScore = score;
          best = MetadataResult(
            id: '',
            officialTitle: title.isNotEmpty ? title : cleanedQuery,
            officialArtist: artist.isNotEmpty ? artist : 'Unknown Artist',
            album: album,
            artworkUrl: best?.artworkUrl, // preserve any iTunes artwork URL if found
            confidence: score,
            source: 'musicbrainz',
          );
        }
      }
    } catch (e) {
      networkError ??= e.toString();
    }

    if (best == null && networkError != null) {
      throw Exception(networkError);
    }

    return best;
  }

  /// Weighted scoring: Title, Artist, Album, Duration
  double _score({
    required String candidateTitle,
    required String candidateArtist,
    String? candidateAlbum,
    int? candidateDurationMs,
    required String cleanedQuery,
    String? knownArtist,
    String? knownAlbum,
    Duration? knownDuration,
  }) {
    double score = 0.4; // base confidence for having a candidate

    final cTitle = MetadataCleaner.clean(candidateTitle).toLowerCase();
    final qTitle = cleanedQuery.toLowerCase();
    if (cTitle.isNotEmpty &&
        (cTitle == qTitle || cTitle.contains(qTitle) || qTitle.contains(cTitle))) {
      score += 0.2;
    }

    if (knownArtist != null &&
        knownArtist.isNotEmpty &&
        candidateArtist.toLowerCase().contains(
            MetadataCleaner.clean(knownArtist).toLowerCase())) {
      score += 0.2;
    }
    if (knownAlbum != null &&
        knownAlbum.isNotEmpty &&
        candidateAlbum != null &&
        candidateAlbum.toLowerCase().contains(knownAlbum.toLowerCase())) {
      score += 0.1;
    }
    if (knownDuration != null && candidateDurationMs != null) {
      final diff = (knownDuration.inMilliseconds - candidateDurationMs).abs();
      if (diff < 3000) score += 0.1; // within 3 seconds
    }

    return score.clamp(0.0, 1.0);
  }

  int? _yearFrom(String? releaseDate) {
    if (releaseDate == null || releaseDate.length < 4) return null;
    return int.tryParse(releaseDate.substring(0, 4));
  }
}