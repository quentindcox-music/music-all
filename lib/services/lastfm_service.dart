import 'dart:convert';
import 'package:http/http.dart' as http;

class LastFmService {
  LastFmService({required this.apiKey});

  final String apiKey;
  static const _baseUrl = 'https://ws.audioscrobbler.com/2.0/';

  // Simple in-memory caches to avoid repeating requests during a session.
  final Map<String, Future<LastFmArtistInfo?>> _artistInfoCache = {};
  final Map<String, Future<String?>> _artistImageCache = {};
  final Map<String, Future<LastFmAlbumInfo?>> _albumInfoCache = {};

  // Last.fm returns a well-known "no image" placeholder with a star.
  // Example path often includes this hash:
  // 2a96cbd8b46e442fc41c2b86b821562f.png
  static bool _isLastFmPlaceholderImage(String? url) {
    if (url == null) return true;
    final u = url.trim();
    if (u.isEmpty) return true;

    final lower = u.toLowerCase();

    // Most common Last.fm placeholder hash
    if (lower.contains('2a96cbd8b46e442fc41c2b86b821562f')) return true;

    // Generic "no image" signals
    if (lower.contains('noimage')) return true;

    return false;
  }

  // -----------------------
  // Album
  // -----------------------

  /// Get album info with listener count (name-based).
  Future<LastFmAlbumInfo?> getAlbumInfo(String artist, String album) {
    final a = artist.trim();
    final b = album.trim();
    if (a.isEmpty || b.isEmpty) return Future.value(null);

    final cacheKey = 'album:$a::$b';
    return _albumInfoCache.putIfAbsent(cacheKey, () async {
      try {
        final url = Uri.parse(
          '$_baseUrl?method=album.getinfo&api_key=$apiKey'
          '&artist=${Uri.encodeComponent(a)}'
          '&album=${Uri.encodeComponent(b)}&format=json',
        );

        final resp = await http.get(url).timeout(const Duration(seconds: 5));
        if (resp.statusCode != 200) return null;

        final data = jsonDecode(resp.body) as Map<String, dynamic>;
        final albumData = data['album'] as Map<String, dynamic>?;
        if (albumData == null) return null;

        return LastFmAlbumInfo(
          name: albumData['name'] as String? ?? '',
          artist: albumData['artist'] as String? ?? '',
          listeners: int.tryParse(albumData['listeners']?.toString() ?? '') ?? 0,
          playcount: int.tryParse(albumData['playcount']?.toString() ?? '') ?? 0,
        );
      } catch (_) {
        return null;
      }
    });
  }

  // -----------------------
  // Artist
  // -----------------------

  /// Get artist info with listener count.
  /// ✅ Tries MBID first when provided, then optionally falls back to name.
  Future<LastFmArtistInfo?> getArtistInfo(
    String artist, {
    String? mbid,
    bool allowNameFallback = true,
  }) {
    final name = artist.trim();
    final id = (mbid ?? '').trim();

    // Prefer MBID cache key when present
    final cacheKey = id.isNotEmpty ? 'artist_mbid:$id' : 'artist_name:${name.toLowerCase()}';

    return _artistInfoCache.putIfAbsent(cacheKey, () async {
      // 1) Try MBID
      if (id.isNotEmpty) {
        final byMbid = await _fetchArtistInfoByMbid(id);
        if (byMbid != null) return byMbid;

        // If not allowed to fallback, stop here.
        if (!allowNameFallback) return null;
      }

      // 2) Fallback by name
      if (name.isEmpty) return null;
      return _fetchArtistInfoByName(name);
    });
  }

  Future<LastFmArtistInfo?> _fetchArtistInfoByMbid(String mbid) async {
    try {
      final url = Uri.parse(
        '$_baseUrl?method=artist.getinfo&api_key=$apiKey'
        '&mbid=${Uri.encodeComponent(mbid)}&format=json',
      );

      final resp = await http.get(url).timeout(const Duration(seconds: 5));
      if (resp.statusCode != 200) return null;

      final data = jsonDecode(resp.body);
      if (data is! Map<String, dynamic>) return null;

      // Last.fm often returns { "error": ..., "message": ... }
      if (data.containsKey('error')) return null;

      final artistData = data['artist'] as Map<String, dynamic>?;
      if (artistData == null) return null;

      final stats = artistData['stats'] as Map<String, dynamic>?;

      return LastFmArtistInfo(
        name: artistData['name'] as String? ?? '',
        listeners: int.tryParse(stats?['listeners']?.toString() ?? '') ?? 0,
        playcount: int.tryParse(stats?['playcount']?.toString() ?? '') ?? 0,
      );
    } catch (_) {
      return null;
    }
  }

  Future<LastFmArtistInfo?> _fetchArtistInfoByName(String artist) async {
    try {
      final url = Uri.parse(
        '$_baseUrl?method=artist.getinfo&api_key=$apiKey'
        '&artist=${Uri.encodeComponent(artist)}&format=json',
      );

      final resp = await http.get(url).timeout(const Duration(seconds: 5));
      if (resp.statusCode != 200) return null;

      final data = jsonDecode(resp.body);
      if (data is! Map<String, dynamic>) return null;

      if (data.containsKey('error')) return null;

      final artistData = data['artist'] as Map<String, dynamic>?;
      if (artistData == null) return null;

      final stats = artistData['stats'] as Map<String, dynamic>?;

      return LastFmArtistInfo(
        name: artistData['name'] as String? ?? '',
        listeners: int.tryParse(stats?['listeners']?.toString() ?? '') ?? 0,
        playcount: int.tryParse(stats?['playcount']?.toString() ?? '') ?? 0,
      );
    } catch (_) {
      return null;
    }
  }

  /// Get best available artist image URL (Last.fm).
  /// ✅ Uses MBID first if provided, then optional fallback to name.
  /// ✅ Filters out Last.fm "no image" placeholder URLs so UI can fallback to initials/Deezer.
  Future<String?> getArtistImageUrl(
    String artist, {
    String? mbid,
    bool allowNameFallback = true,
  }) {
    final name = artist.trim();
    final id = (mbid ?? '').trim();

    final cacheKey = id.isNotEmpty ? 'img_mbid:$id' : 'img_name:${name.toLowerCase()}';

    return _artistImageCache.putIfAbsent(cacheKey, () async {
      Map<String, dynamic>? artistData;

      // 1) MBID
      if (id.isNotEmpty) {
        artistData = await _fetchArtistGetInfoJson(mbid: id);
        if (artistData == null && !allowNameFallback) return null;
      }

      // 2) Name fallback
      artistData ??= await _fetchArtistGetInfoJson(artist: name);
      if (artistData == null) return null;

      final images = artistData['image'];
      if (images is! List) return null;

      const preferred = ['mega', 'extralarge', 'large', 'medium', 'small'];

      String? pickForSize(String size) {
        for (final img in images) {
          if (img is Map) {
            final s = img['size']?.toString();
            if (s == size) {
              final url = img['#text']?.toString().trim() ?? '';
              if (url.isNotEmpty && !_isLastFmPlaceholderImage(url)) return url;
            }
          }
        }
        return null;
      }

      for (final size in preferred) {
        final u = pickForSize(size);
        if (u != null) return u;
      }

      for (final img in images) {
        if (img is Map) {
          final u = img['#text']?.toString().trim() ?? '';
          if (u.isNotEmpty && !_isLastFmPlaceholderImage(u)) return u;
        }
      }

      return null;
    });
  }

  Future<Map<String, dynamic>?> _fetchArtistGetInfoJson({String? artist, String? mbid}) async {
    try {
      final a = (artist ?? '').trim();
      final id = (mbid ?? '').trim();
      if (a.isEmpty && id.isEmpty) return null;

      final url = Uri.parse(
        '$_baseUrl?method=artist.getinfo&api_key=$apiKey'
        '${id.isNotEmpty ? '&mbid=${Uri.encodeComponent(id)}' : ''}'
        '${id.isEmpty ? '&artist=${Uri.encodeComponent(a)}' : ''}'
        '&format=json',
      );

      final resp = await http.get(url).timeout(const Duration(seconds: 5));
      if (resp.statusCode != 200) return null;

      final data = jsonDecode(resp.body);
      if (data is! Map<String, dynamic>) return null;
      if (data.containsKey('error')) return null;

      return data['artist'] as Map<String, dynamic>?;
    } catch (_) {
      return null;
    }
  }

  // -----------------------
  // Batch helpers
  // -----------------------

  /// Batch fetch popularity for multiple albums (unchanged behavior).
  Future<Map<String, int>> getAlbumListenerCounts(
    List<({String artist, String album, String id})> albums,
  ) async {
    final results = <String, int>{};

    final batches = <List<({String artist, String album, String id})>>[];
    for (var i = 0; i < albums.length; i += 5) {
      batches.add(albums.sublist(i, i + 5 > albums.length ? albums.length : i + 5));
    }

    for (final batch in batches) {
      final futures = batch.map((a) async {
        final info = await getAlbumInfo(a.artist, a.album);
        return (a.id, info?.listeners ?? 0);
      });

      final batchResults = await Future.wait(futures);
      for (final (id, listeners) in batchResults) {
        results[id] = listeners;
      }
    }

    return results;
  }

  /// Batch fetch popularity for multiple artists.
  ///
  /// ✅ Uses MBID (your MusicBrainz id) to disambiguate.
  /// ✅ If a name appears multiple times in this batch, we DO NOT fallback to name
  ///    for those duplicates (prevents the wrong artist inheriting big stats).
  Future<Map<String, int>> getArtistListenerCounts(
    List<({String name, String id})> artists,
  ) async {
    final results = <String, int>{};

    // Detect duplicate names in the current result set.
    final nameCounts = <String, int>{};
    for (final a in artists) {
      final key = a.name.trim().toLowerCase();
      nameCounts[key] = (nameCounts[key] ?? 0) + 1;
    }

    final batches = <List<({String name, String id})>>[];
    for (var i = 0; i < artists.length; i += 5) {
      batches.add(artists.sublist(i, i + 5 > artists.length ? artists.length : i + 5));
    }

    for (final batch in batches) {
      final futures = batch.map((a) async {
        final key = a.name.trim().toLowerCase();
        final hasDuplicateName = (nameCounts[key] ?? 0) > 1;

        final info = await getArtistInfo(
          a.name,
          mbid: a.id, // treat `id` as MBID (MusicBrainz artistId)
          allowNameFallback: !hasDuplicateName,
        );

        return (a.id, info?.listeners ?? 0);
      });

      final batchResults = await Future.wait(futures);
      for (final (id, listeners) in batchResults) {
        results[id] = listeners;
      }
    }

    return results;
  }
}

class LastFmAlbumInfo {
  LastFmAlbumInfo({
    required this.name,
    required this.artist,
    required this.listeners,
    required this.playcount,
  });

  final String name;
  final String artist;
  final int listeners;
  final int playcount;
}

class LastFmArtistInfo {
  LastFmArtistInfo({
    required this.name,
    required this.listeners,
    required this.playcount,
  });

  final String name;
  final int listeners;
  final int playcount;
}
