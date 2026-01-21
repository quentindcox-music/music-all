import 'dart:async';
import 'dart:convert';
import 'package:http/http.dart' as http;

enum DeezerImageSize { small, medium, big, xl }

class DeezerService {
  static const _base = 'https://api.deezer.com';

  // ---------------------------
  // Public: Top Tracks (simple)
  // ---------------------------
  static Future<List<DeezerTrack>> getArtistTopTracks(String artistName) async {
    return getTopTracksForMusicBrainzArtist(
      artistName: artistName,
      mbType: null,
      country: null,
      disambiguation: null,
      limit: 5,
    );
  }

  // ---------------------------
  // Public: Top Tracks (safer matching)
  // ---------------------------
  static Future<List<DeezerTrack>> getTopTracksForMusicBrainzArtist({
    required String artistName,
    required String? mbType,
    required String? country,
    required String? disambiguation,
    int limit = 5,
  }) async {
    final q = artistName.trim();
    if (q.isEmpty) return const <DeezerTrack>[];

    try {
      // Deezer matching can be ambiguous; we pull a few candidates then score.
      final artists = await _searchArtists(q, limit: 8);
      if (artists.isEmpty) return const <DeezerTrack>[];

      final best = _pickBestArtistMatch(
        queryName: q,
        candidates: artists,
        mbType: mbType,
        country: country,
        disambiguation: disambiguation,
      );

      final artistId = best?['id'];
      if (artistId == null) return const <DeezerTrack>[];

      final tracksUrl = Uri.parse('$_base/artist/$artistId/top?limit=$limit');
      final tracksResp = await http.get(tracksUrl).timeout(const Duration(seconds: 10));
      if (tracksResp.statusCode != 200) return const <DeezerTrack>[];

      final tracksData = json.decode(tracksResp.body) as Map<String, dynamic>;
      final tracks = tracksData['data'] as List?;
      if (tracks == null) return const <DeezerTrack>[];

      return tracks
          .whereType<Map>()
          .map((t) => DeezerTrack.fromJson(Map<String, dynamic>.from(t)))
          .toList(growable: false);
    } catch (_) {
      return const <DeezerTrack>[];
    }
  }

  // ---------------------------
  // Public: Best artist image URL (Discover avatars)
  // ---------------------------
  // Accepts MB context args so your callers can pass them without compile errors.
  // Deezer's search result doesn't really expose country/type/disambiguation, but
  // we can use them lightly to influence scoring and (optionally) a second search.
  static Future<String?> getBestArtistImageUrl(
    String artistName, {
    String? mbType,
    String? country,
    String? disambiguation,
    int limit = 8,
    DeezerImageSize preferredSize = DeezerImageSize.small,
  }) async {
    final q = artistName.trim();
    if (q.isEmpty) return null;

    try {
      var artists = await _searchArtists(q, limit: limit);
      if (artists.isEmpty) return null;

      var best = _pickBestArtistMatch(
        queryName: q,
        candidates: artists,
        mbType: mbType,
        country: country,
        disambiguation: disambiguation,
      );

      // If we didn't get a confident match and we have useful disambiguation,
      // try a second query by appending a short hint (kept conservative).
      if (best == null && (disambiguation ?? '').trim().isNotEmpty) {
        final hint = _compactHint(disambiguation!);
        if (hint.isNotEmpty) {
          artists = await _searchArtists('$q $hint', limit: limit);
          best = _pickBestArtistMatch(
            queryName: q,
            candidates: artists,
            mbType: mbType,
            country: country,
            disambiguation: disambiguation,
          );
        }
      }

      if (best == null) return null;

      final pic = _pickPicture(best, preferredSize)?.trim();
      if (pic == null || pic.isEmpty) return null;

      return pic;
    } catch (_) {
      return null;
    }
  }

  // ---------------------------
  // Helpers
  // ---------------------------
  static Future<List<Map<String, dynamic>>> _searchArtists(
    String query, {
    required int limit,
  }) async {
    final url = Uri.parse(
      '$_base/search/artist?q=${Uri.encodeQueryComponent(query)}&limit=$limit',
    );

    final resp = await http.get(url).timeout(const Duration(seconds: 10));
    if (resp.statusCode != 200) return const <Map<String, dynamic>>[];

    final data = json.decode(resp.body) as Map<String, dynamic>;
    final list = data['data'];
    if (list is! List || list.isEmpty) return const <Map<String, dynamic>>[];

    return list
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList(growable: false);
  }

  static Map<String, dynamic>? _pickBestArtistMatch({
    required String queryName,
    required List<Map<String, dynamic>> candidates,
    required String? mbType,
    required String? country,
    required String? disambiguation,
  }) {
    final q = _norm(queryName);
    if (q.isEmpty) return null;

    final isPersonLike = _isPersonLikeMbType(mbType);

    Map<String, dynamic>? best;
    double bestScore = double.negativeInfinity;

    for (final c in candidates) {
      final name = (c['name']?.toString() ?? '').trim();
      if (name.isEmpty) continue;

      final n = _norm(name);
      if (n.isEmpty) continue;

      final nbFan = _asInt(c['nb_fan']);

      // --- Name similarity ---
      double score = 0.0;

      if (n == q) {
        score += 1000;
      } else if (n.startsWith(q) || q.startsWith(n)) {
        score += 700;
      } else if (n.contains(q) || q.contains(n)) {
        score += 400;
      } else {
        final overlap = _tokenOverlap(q, n);
        score += overlap * 50.0;
      }

      // --- Popularity tie-breaker ---
      score += (nbFan / 1000000.0); // scaled

      // --- Very light MB context nudges (conservative) ---
      // If MB says "Person", and Deezer candidate looks like "Various Artists" etc, penalize.
      if (isPersonLike) {
        final lowered = name.toLowerCase();
        if (lowered.contains('various') || lowered.contains('soundtrack')) {
          score -= 200;
        }
      }

      // If disambiguation contains something that appears in the Deezer "link", tiny boost.
      final dis = (disambiguation ?? '').trim().toLowerCase();
      if (dis.isNotEmpty) {
        final link = (c['link']?.toString() ?? '').toLowerCase();
        if (link.isNotEmpty && link.contains(_compactHint(dis))) {
          score += 10;
        }
      }

      if (score > bestScore) {
        bestScore = score;
        best = c;
      }
    }

    return best;
  }

  static String? _pickPicture(Map<String, dynamic> artist, DeezerImageSize preferred) {
    // Deezer provides picture_small/medium/big/xl (plus picture).
    // For list thumbnails, small or medium is ideal.
    String? read(String key) => artist[key]?.toString();

    switch (preferred) {
      case DeezerImageSize.small:
        return read('picture_small') ?? read('picture_medium') ?? read('picture_big') ?? read('picture_xl') ?? read('picture');
      case DeezerImageSize.medium:
        return read('picture_medium') ?? read('picture_big') ?? read('picture_xl') ?? read('picture_small') ?? read('picture');
      case DeezerImageSize.big:
        return read('picture_big') ?? read('picture_xl') ?? read('picture_medium') ?? read('picture_small') ?? read('picture');
      case DeezerImageSize.xl:
        return read('picture_xl') ?? read('picture_big') ?? read('picture_medium') ?? read('picture_small') ?? read('picture');
    }
  }

  static bool _isPersonLikeMbType(String? mbType) {
    final t = (mbType ?? '').trim().toLowerCase();
    return t == 'person' || t == 'character';
  }

  static int _asInt(dynamic v) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    return int.tryParse(v?.toString() ?? '') ?? 0;
  }

  static String _compactHint(String s) {
    // Keep it conservative: just a couple tokens max, alphanumeric only.
    final normed = _norm(s);
    if (normed.isEmpty) return '';
    final parts = normed.split(' ').where((p) => p.isNotEmpty).toList();
    if (parts.isEmpty) return '';
    if (parts.length == 1) return parts.first;
    return '${parts[0]} ${parts[1]}';
  }

  static String _norm(String s) {
    final lower = s.toLowerCase().trim();

    // Remove quotes/apostrophes using ONLY ASCII source (unicode via escapes)
    final strippedQuotes = lower.replaceAll(
      RegExp("[\"'`\\u2018\\u2019\\u201C\\u201D]"),
      '',
    );

    // Replace punctuation/runs with spaces (keep a-z0-9)
    final strippedPunct = strippedQuotes.replaceAll(
      RegExp(r'[^a-z0-9]+'),
      ' ',
    );

    // Collapse whitespace
    return strippedPunct.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  static int _tokenOverlap(String a, String b) {
    final ta = a.split(' ').where((t) => t.isNotEmpty).toSet();
    final tb = b.split(' ').where((t) => t.isNotEmpty).toSet();
    return ta.intersection(tb).length;
  }
}

class DeezerTrack {
  final String id;
  final String title;
  final int durationSeconds;
  final String? albumCoverUrl;
  final String? albumTitle;
  final String? previewUrl;

  DeezerTrack({
    required this.id,
    required this.title,
    required this.durationSeconds,
    this.albumCoverUrl,
    this.albumTitle,
    this.previewUrl,
  });

  factory DeezerTrack.fromJson(Map<String, dynamic> json) {
    final album = json['album'] as Map<String, dynamic>?;
    return DeezerTrack(
      id: json['id'].toString(),
      title: json['title'] as String? ?? '',
      durationSeconds: json['duration'] as int? ?? 0,
      albumCoverUrl: album?['cover_medium'] as String?,
      albumTitle: album?['title'] as String?,
      previewUrl: json['preview'] as String?,
    );
  }

  String get formattedDuration {
    final minutes = durationSeconds ~/ 60;
    final seconds = durationSeconds % 60;
    return '$minutes:${seconds.toString().padLeft(2, '0')}';
  }
}
