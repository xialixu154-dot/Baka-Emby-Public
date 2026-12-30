import 'package:flutter/foundation.dart';

enum DownloadStatus {
  waiting('等待中'),
  downloading('下载中'),
  paused('已暂停'),
  completed('已完成'),
  failed('下载失败');

  const DownloadStatus(this.label);
  final String label;
}

enum DownloadTaskKind { file, hls }

typedef DownloadProgress = ({int bytes, int total, double fraction});

class DownloadTask {
  static final _kinds = DownloadTaskKind.values.asNameMap();
  final String id;
  final String url;
  final String filename;
  final String title;
  final String? subtitle;
  final String? thumbnail;
  final int? bgmId;
  final int? episodeIndex;
  final int? episodeNumber;
  final int? seasonNumber;
  final DownloadTaskKind kind;
  // Opaque key only; credentials are reloaded from the saved source.
  final String? webDavScope;
  final String? groupKey;
  // Server-provided strong entity validator, not a token or media URL.
  String? downloadValidator;
  String? partialPath;
  int? partialCompleteLength;
  String get collectionKey {
    if (groupKey != null &&
        groupKey!.isNotEmpty &&
        !id.startsWith('_local_0_') &&
        !groupKey!.startsWith('series:_local_0_'))
      return groupKey!;
    // Legacy records with a real source-specific series prefix may still be
    // grouped. Ambiguous local id=0 and Emby's item hashes stay separate.
    final episode = episodeIndex;
    if (episode != null &&
        episode > 0 &&
        !id.startsWith('_local_0_') &&
        id.endsWith('_$episode') &&
        !url.startsWith('emby://')) {
      return 'legacy:${id.substring(0, id.length - '${episode}'.length)}:$title';
    }
    return 'item:$id';
  }

  static String? strongValidator(String? value) {
    if (value == null ||
        value.length < 2 ||
        value.length > 256 ||
        !value.startsWith('"') ||
        !value.endsWith('"'))
      return null;
    // Do not persist control characters or invalid quoted entity tags.
    for (final c in value.substring(1, value.length - 1).codeUnits) {
      if (c <= 32 || c >= 127 || c == 34) return null;
    }
    return value;
  }

  final bytesPerSecond = ValueNotifier<double>(0);
  final playbackWaiting = ValueNotifier<bool>(false);
  String? danmakuPath;
  String? filePath;
  String? failure;

  final ValueNotifier<DownloadStatus> statusNotifier;
  final ValueNotifier<DownloadProgress> progress;
  final DateTime createdAt;
  DateTime? completedAt;

  DownloadTask({
    required this.id,
    required this.url,
    required this.filename,
    required this.title,
    this.subtitle,
    this.thumbnail,
    this.bgmId,
    this.episodeIndex,
    this.episodeNumber,
    this.seasonNumber,
    DownloadTaskKind? kind,
    this.webDavScope,
    this.groupKey,
    this.downloadValidator,
    this.partialPath,
    this.partialCompleteLength,
    this.failure,
    this.danmakuPath,
    DownloadStatus status = DownloadStatus.waiting,
    DownloadProgress progress = (bytes: 0, total: 0, fraction: 0),
    this.filePath,
    DateTime? createdAt,
    this.completedAt,
  }) : statusNotifier = ValueNotifier(status),
       progress = ValueNotifier(progress),
       kind = kind ?? inferKind(url),
       createdAt = createdAt ?? DateTime.now();

  DownloadStatus get status => statusNotifier.value;
  set status(DownloadStatus s) => statusNotifier.value = s;

  void dispose() {
    statusNotifier.dispose();
    progress.dispose();
    bytesPerSecond.dispose();
    playbackWaiting.dispose();
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'url': url,
    'filename': filename,
    'title': title,
    'subtitle': subtitle,
    'thumbnail': thumbnail,
    'bgmId': bgmId,
    'episodeIndex': episodeIndex,
    'episodeNumber': episodeNumber,
    if (seasonNumber != null) 'seasonNumber': seasonNumber,
    'kind': kind.name,
    if (webDavScope != null) 'webDavScope': webDavScope,
    if (groupKey != null) 'groupKey': groupKey,
    if (strongValidator(downloadValidator) != null)
      'downloadValidator': downloadValidator,
    if (failure != null) 'failure': failure,
    'danmakuPath': danmakuPath,
    'status': status.index,
    'progress': progress.value.fraction,
    'downloadedBytes': progress.value.bytes,
    'totalBytes': progress.value.total,
    'createdAt': createdAt.millisecondsSinceEpoch,
    'completedAt': completedAt?.millisecondsSinceEpoch,
    'filePath': filePath,
    if (partialPath != null) 'partialPath': partialPath,
    if (partialCompleteLength != null)
      'partialCompleteLength': partialCompleteLength,
  };

  factory DownloadTask.fromJson(Map json) => DownloadTask(
    id: json['id'],
    url: json['url'],
    filename: json['filename'],
    title: json['title'],
    subtitle: json['subtitle'],
    thumbnail: json['thumbnail'],
    bgmId: json['bgmId'],
    episodeIndex: json['episodeIndex'],
    episodeNumber: json.containsKey('episodeNumber')
        ? json['episodeNumber']
        : json['episodeIndex'],
    seasonNumber:
        json['seasonNumber'] is int &&
            json['seasonNumber'] >= 0 &&
            json['seasonNumber'] <= 999
        ? json['seasonNumber'] as int
        : null,
    kind: _kinds[json['kind']],
    webDavScope: json['webDavScope'] as String?,
    groupKey: json['groupKey'] as String?,
    downloadValidator: strongValidator(json['downloadValidator'] as String?),
    failure: json['failure'] as String?,
    danmakuPath: json['danmakuPath'],
    status: DownloadStatus.values[json['status'] ?? 0],
    progress: (
      fraction: (json['progress'] as num?)?.toDouble() ?? 0,
      bytes: json['downloadedBytes'] as int? ?? 0,
      total: json['totalBytes'] as int? ?? 0,
    ),
    createdAt: json['createdAt'] != null
        ? DateTime.fromMillisecondsSinceEpoch(json['createdAt'])
        : null,
    completedAt: json['completedAt'] != null
        ? DateTime.fromMillisecondsSinceEpoch(json['completedAt'])
        : null,
    filePath: json['filePath'],
    partialPath: json['partialPath'] as String?,
    partialCompleteLength: json['partialCompleteLength'] as int?,
  );

  static DownloadTaskKind inferKind(String url) =>
      url.toLowerCase().contains('m3u8')
      ? DownloadTaskKind.hls
      : DownloadTaskKind.file;
}
