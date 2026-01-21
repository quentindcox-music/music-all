import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/deezer_service.dart';
import '../services/fanart_service.dart';
import '../services/lastfm_service.dart';
import '../services/musicbrainz_service.dart';
import 'firebase_providers.dart';

typedef ArtistKey = ({String artistId, String artistName});

class ArtistHeader {
  const ArtistHeader({
    required this.artist,
    required this.images,
    required this.topTracks,
    required this.bestImageUrl,
    required this.lastFmListeners,
  });

  final MbArtist? artist;
  final ArtistImages? images;
  final List<DeezerTrack> topTracks;

  /// Best available image URL:
  /// Fanart (thumb/background) -> Last.fm -> Deezer.
  final String? bestImageUrl;

  /// Last.fm listener count (0 if unknown).
  final int lastFmListeners;
}

/// Small logger provider so we can debug without importing `foundation` everywhere.
final loggerProvider = Provider<void Function(String)>((ref) {
  return (msg) {
    if (kDebugMode) debugPrint(msg);
  };
});

/// Last.fm service provider (uses .env key)
final lastFmServiceProvider = Provider<LastFmService>((ref) {
  final apiKey = dotenv.env['LASTFM_API_KEY'] ?? '';
  return LastFmService(apiKey: apiKey);
});

/// Loads header data (artist meta + images + top tracks + best image + listeners).
/// Resilient: partial failures won't crash the page.
final artistHeaderProvider = FutureProvider.family<ArtistHeader, ArtistKey>((ref, key) async {
  final log = ref.read(loggerProvider);
  final lastFm = ref.read(lastFmServiceProvider);

  // 1) Fetch MusicBrainz artist (helps disambiguate and gives nice chips)
  MbArtist? artist;
  try {
    artist = await MusicBrainzService.fetchArtistDetails(key.artistId);
  } catch (e, st) {
    log('fetchArtistDetails failed for ${key.artistId}: $e\n$st');
  }

  Future<ArtistImages?> safeImages() async {
    try {
      return await FanartService.getArtistImages(key.artistId);
    } catch (e, st) {
      log('getArtistImages failed for ${key.artistId}: $e\n$st');
      return null;
    }
  }

  Future<List<DeezerTrack>> safeTopTracks() async {
    try {
      // Keep this to the method you already have in your DeezerService.
      return await DeezerService.getArtistTopTracks(key.artistName);
    } catch (e, st) {
      log('getArtistTopTracks failed for ${key.artistName}: $e\n$st');
      return const <DeezerTrack>[];
    }
  }

  Future<int> safeLastFmListeners() async {
    try {
      if (lastFm.apiKey.trim().isEmpty) return 0;
      final info = await lastFm.getArtistInfo(
        key.artistName,
        mbid: key.artistId,
        allowNameFallback: true,
      );
      return info?.listeners ?? 0;
    } catch (e, st) {
      log('Last.fm listeners failed for ${key.artistName}: $e\n$st');
      return 0;
    }
  }

  Future<String?> safeLastFmImageUrl() async {
    try {
      if (lastFm.apiKey.trim().isEmpty) return null;
      final url = await lastFm.getArtistImageUrl(
        key.artistName,
        mbid: key.artistId,
        allowNameFallback: true,
      );
      final trimmed = (url ?? '').trim();
      return trimmed.isEmpty ? null : trimmed;
    } catch (e, st) {
      log('Last.fm image failed for ${key.artistName}: $e\n$st');
      return null;
    }
  }

  Future<String?> safeDeezerImageUrl() async {
    try {
      // Only if you already have this method in DeezerService.
      final url = await DeezerService.getBestArtistImageUrl(key.artistName);
      final trimmed = (url ?? '').trim();
      return trimmed.isEmpty ? null : trimmed;
    } catch (e, st) {
      log('Deezer image failed for ${key.artistName}: $e\n$st');
      return null;
    }
  }

  final results = await Future.wait([
    safeImages(),
    safeTopTracks(),
    safeLastFmListeners(),
    safeLastFmImageUrl(),
    safeDeezerImageUrl(),
  ]);

  final images = results[0] as ArtistImages?;
  final topTracks = results[1] as List<DeezerTrack>;
  final lastFmListeners = results[2] as int;
  final lastFmImage = results[3] as String?;
  final deezerImage = results[4] as String?;

  // Fanart first
  final fanartThumb = (images?.artistThumb ?? '').trim();
  final fanartBg = (images?.artistBackground ?? '').trim();

  final bestImageUrl = fanartThumb.isNotEmpty
      ? fanartThumb
      : (fanartBg.isNotEmpty ? fanartBg : (lastFmImage ?? deezerImage));

  return ArtistHeader(
    artist: artist,
    images: images,
    topTracks: topTracks,
    bestImageUrl: bestImageUrl,
    lastFmListeners: lastFmListeners,
  );
});

final artistAlbumsQueryProvider = Provider.family<Query<Map<String, dynamic>>, String>((ref, artistId) {
  return ref
      .watch(firestoreProvider)
      .collection('albums')
      .where('primaryArtistId', isEqualTo: artistId)
      .orderBy('firstReleaseDate', descending: true);
});

/// Firestore album list for artist (normalized maps).
final artistAlbumsProvider = StreamProvider.family<List<Map<String, dynamic>>, String>((ref, artistId) {
  final query = ref.watch(artistAlbumsQueryProvider(artistId).select((q) => q));

  return query.snapshots().map((snap) {
    return snap.docs.map((d) {
      final data = d.data();

      final sec = data['secondaryTypes'];
      final List<String> secondaryTypes =
          sec is List ? sec.map((e) => e.toString()).toList(growable: false) : const <String>[];

      final cover = data['coverUrl'];
      final String? coverUrl = cover is String ? cover.trim() : null;

      return <String, dynamic>{
        ...data,
        'id': (data['id'] as String?) ?? d.id,
        'secondaryTypes': secondaryTypes,
        if (coverUrl != null) 'coverUrl': coverUrl,
      };
    }).toList(growable: false);
  });
});
