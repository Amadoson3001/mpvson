import 'package:flutter/foundation.dart';

import '../../domain/models/library_models.dart';

abstract class MediaLibraryRepository extends ChangeNotifier {
  LibraryScanStatus get scanStatus;
  List<LibraryFolderRecord> get folders;
  bool get isReady;
  String? get initializationError;

  Future<void> initialize();
  Future<void> addFolder(String path);
  Future<void> removeFolder(String path);
  Future<List<LibraryFolderRecord>> getFolders();

  Future<void> upsertDiscoveredFiles(List<String> paths);
  Future<void> updateMediaMetadata(
    String canonicalSource, {
    required MediaKind kind,
    required MediaMetadata metadata,
    required int fileSize,
    required DateTime modifiedAt,
  });

  Future<List<MediaItemRecord>> queryMedia({
    MediaKind? kind,
    String? searchQuery,
    String? artist,
    String? album,
    bool? onlyFavorites,
    int? limit,
    int? offset,
    String? sortBy,
    bool ascending = true,
  });

  Future<MediaItemRecord?> getMediaByCanonicalSource(String canonicalSource);
  Future<MediaItemRecord?> getMediaById(String id);

  /// Resolves cached artwork on demand after older cache entries are evicted.
  Future<String?> resolveArtwork(String path) async => null;

  Future<void> toggleFavorite(String mediaId, bool isFavorite);
  Future<void> recordPlayback(String canonicalSource);

  /// Removes a media record from the library index without deleting its file on disk.
  Future<void> deleteMedia(String mediaId) async {}

  Future<List<PlaylistRecord>> getPlaylists();
  Future<PlaylistRecord> createPlaylist(String title);
  Future<void> deletePlaylist(String playlistId);
  Future<void> renamePlaylist(String playlistId, String newTitle);
  Future<void> addToPlaylist(String playlistId, List<String> mediaIds);
  Future<void> addPathsToPlaylist(String playlistId, List<String> paths);
  Future<void> removeFromPlaylist(String playlistId, String playlistEntryId);
  Future<void> reorderPlaylist(
    String playlistId,
    int oldIndex,
    int newIndex, {
    String? entryId,
  });
  Future<void> clearPlaylist(String playlistId);
  Future<List<PlaylistEntryRecord>> getPlaylistEntries(
    String playlistId, {
    int? limit,
  });

  Future<List<String>> getDistinctArtists({MediaKind? kind});
  Future<List<String>> getDistinctAlbums({String? artist});

  /// Returns distinct artists with representative artwork metadata in one query.
  Future<List<MediaCollectionSummary>> getArtistSummaries({
    MediaKind? kind,
  }) async {
    final names = await getDistinctArtists(kind: kind);
    return names
        .map((name) => MediaCollectionSummary(name: name))
        .toList(growable: false);
  }

  /// Returns distinct albums with representative artwork metadata in one query.
  Future<List<MediaCollectionSummary>> getAlbumSummaries({
    String? artist,
  }) async {
    final names = await getDistinctAlbums(artist: artist);
    return names
        .map((name) => MediaCollectionSummary(name: name))
        .toList(growable: false);
  }

  Future<void> markFolderAvailability(String folderPath, bool isAvailable);
  Future<void> rescanFolder(String folderPath);
  Future<void> rescanAll();
  Future<void> cancelScan();

  /// Releases SQLite unmapped memory back to the operating system immediately.
  Future<void> shrinkMemory() async {}

  /// Runs PRAGMA optimize on the database to maintain query planner statistics.
  Future<void> optimize() async {}

  /// Probes the media file at [path] to extract duration and metadata,
  /// updating the library database.
  Future<void> probeMedia(String path) async {}

  /// Updates duration for a single media item.
  Future<void> updateMediaDuration(
    String canonicalSource,
    Duration duration,
  ) async {}

  @override
  Future<void> dispose();
}
