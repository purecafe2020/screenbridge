import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'l10n.dart';
import 'magnet_client.dart' show MagnetFile, MagnetTask;

/// 内置磁力引擎（libtorrent，BSD）的 Dart FFI 桥。
///
/// 零配置：引擎随包内置（Android arm64 / Windows x64 各一份精简
/// 原生库，见 native/sb_torrent），粘贴磁力即下、边下边播，
/// 不需要用户自建服务器。旧的网关+qBittorrent 路线降级为可选
/// 高级项（magnet_client.dart），默认不暴露。
///
/// 本包未内置引擎时（本地开发构建/不支持的平台）[available] 为
/// false，UI 如实提示，不崩溃、不假装可用。

/// 引擎抽象：真实现走 FFI，单测注入假实现。
abstract class TorrentEngine {
  bool get available;
  String get unavailableReason;
  Future<void> init(String saveDir, String resumeDir);

  /// 添加磁力（先暂停取元数据）。返回引擎内任务 id。
  int addMagnet(String magnet);
  List<MagnetTask> list();
  ({bool ready, List<MagnetFile> files}) files(int id);
  void setFilePriorities(int id, List<bool> selected);
  void pause(int id);
  void resume(int id);
  void remove(int id, {required bool deleteFiles});
  String filePath(int id, int fileIndex);

  /// 边下边播：优先下载 [offset, offset+len) 覆盖的 piece。
  void prioritizeRange(int id, int fileIndex, int offset, int len);

  /// 区间 piece 是否全部到齐（流服务器据此等待/放行）。
  bool rangeComplete(int id, int fileIndex, int offset, int len);
  void saveResumeAll();
}

/// 桥 JSON → MagnetTask（与网关版共用模型，state 词表已对齐：
/// meta/downloading/seeding/paused/checking/error/finished 在
/// magnet_page 的 _stateLabel 里都有对应文案）。
MagnetTask torrentTaskFromJson(Map<String, dynamic> j) => MagnetTask(
      hash: '${j['id']}',
      name: j['name'] as String? ?? '',
      state: switch (j['state'] as String? ?? '') {
        'meta' => 'metaDL',
        'paused' => 'pausedDL',
        'seeding' => 'uploading',
        'finished' => 'pausedUP',
        'checking' => 'checkingDL',
        'error' => 'error',
        _ => 'downloading',
      },
      progress: (j['progress'] as num?)?.toDouble() ?? 0,
      size: (j['size'] as num?)?.toInt() ?? 0,
      downloaded: (j['downloaded'] as num?)?.toInt() ?? 0,
      dlSpeed: (j['dl'] as num?)?.toInt() ?? 0,
      upSpeed: (j['ul'] as num?)?.toInt() ?? 0,
      etaSec: (j['eta'] as num?)?.toInt() ?? -1,
      ratio: (j['ratio'] as num?)?.toDouble() ?? 0,
      numSeeds: (j['seeds'] as num?)?.toInt() ?? 0,
      numLeechs: (j['peers'] as num?)?.toInt() ?? 0,
    );

List<MagnetTask> parseTorrentListJson(String json) {
  final obj = jsonDecode(json);
  if (obj is! List) return const [];
  return obj
      .whereType<Map<String, dynamic>>()
      .map(torrentTaskFromJson)
      .toList();
}

({bool ready, List<MagnetFile> files}) parseTorrentFilesJson(String json) {
  final obj = jsonDecode(json);
  if (obj is! Map<String, dynamic>) return (ready: false, files: const <MagnetFile>[]);
  return (
    ready: obj['ready'] == true,
    files: ((obj['files'] as List?) ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(MagnetFile.fromJson)
        .toList(),
  );
}

/// 做种上限策略（纯函数可单测）：分享率 ≥1.0 或做种 ≥24 小时
/// 先到为准，达到即应暂停做种。
bool seedingLimitReached({
  required double ratio,
  required Duration seedingTime,
  double ratioLimit = 1.0,
  Duration timeLimit = const Duration(hours: 24),
}) =>
    ratio >= ratioLimit || seedingTime >= timeLimit;

typedef _SbInitNative = Int32 Function(Pointer<Utf8>, Pointer<Utf8>);
typedef _SbInit = int Function(Pointer<Utf8>, Pointer<Utf8>);
typedef _SbIntNative = Int32 Function(Int32);
typedef _SbInt = int Function(int);
typedef _SbAddNative = Int32 Function(Pointer<Utf8>);
typedef _SbAdd = int Function(Pointer<Utf8>);
typedef _SbJsonNative = Pointer<Utf8> Function();
typedef _SbJson = Pointer<Utf8> Function();
typedef _SbJsonIdNative = Pointer<Utf8> Function(Int32);
typedef _SbJsonId = Pointer<Utf8> Function(int);
typedef _SbSetPrioNative = Int32 Function(Int32, Pointer<Utf8>);
typedef _SbSetPrio = int Function(int, Pointer<Utf8>);
typedef _SbRemoveNative = Int32 Function(Int32, Int32);
typedef _SbRemove = int Function(int, int);
typedef _SbFilePathNative = Pointer<Utf8> Function(Int32, Int32);
typedef _SbFilePath = Pointer<Utf8> Function(int, int);
typedef _SbRangeNative = Int32 Function(Int32, Int32, Int64, Int64);
typedef _SbRange = int Function(int, int, int, int);
typedef _SbVoidNative = Void Function();
typedef _SbVoid = void Function();
typedef _SbFreeNative = Void Function(Pointer<Utf8>);
typedef _SbFree = void Function(Pointer<Utf8>);
typedef _SbVersionNative = Pointer<Utf8> Function();
typedef _SbVersion = Pointer<Utf8> Function();

class FfiTorrentEngine implements TorrentEngine {
  DynamicLibrary? _lib;
  String _unavailableReason = '';
  bool _initialized = false;

  late final _SbInit _init;
  late final _SbAdd _add;
  late final _SbJson _listJson;
  late final _SbJsonId _filesJson;
  late final _SbSetPrio _setPrio;
  late final _SbInt _pause;
  late final _SbInt _resume;
  late final _SbRemove _remove;
  late final _SbFilePath _filePath;
  late final _SbRange _prioritize;
  late final _SbRange _rangeComplete;
  late final _SbVoid _saveResume;
  late final _SbFree _free;

  @override
  bool get available => _lib != null;

  @override
  String get unavailableReason => _unavailableReason;

  /// 尝试加载原生库；失败只记录原因（UI 如实提示），绝不抛。
  void tryLoad() {
    if (_lib != null) return;
    final candidates = <String>[
      if (Platform.isAndroid) 'libsb_torrent.so',
      if (Platform.isWindows) 'sb_torrent.dll',
      if (Platform.isLinux) 'libsb_torrent.so',
      if (Platform.isMacOS) 'libsb_torrent.dylib',
    ];
    Object? lastError;
    for (final name in candidates) {
      try {
        final lib = DynamicLibrary.open(name);
        // 探活符号，防加载到同名无关库。
        final version = lib
            .lookupFunction<_SbVersionNative, _SbVersion>('sb_version')();
        if (!version.toDartString().startsWith('sb_torrent')) {
          lastError = 'unexpected library';
          continue;
        }
        _bind(lib);
        _lib = lib;
        _unavailableReason = '';
        return;
      } catch (e) {
        lastError = e;
      }
    }
    _unavailableReason = S.tr(
        '此安装包未内置磁力引擎（{e}）。请使用官方发布的 Android/Windows 包；其余功能不受影响。',
        {'e': '$lastError'});
  }

  void _bind(DynamicLibrary lib) {
    _init = lib.lookupFunction<_SbInitNative, _SbInit>('sb_init');
    _add = lib.lookupFunction<_SbAddNative, _SbAdd>('sb_add_magnet');
    _listJson = lib.lookupFunction<_SbJsonNative, _SbJson>('sb_list_json');
    _filesJson =
        lib.lookupFunction<_SbJsonIdNative, _SbJsonId>('sb_files_json');
    _setPrio =
        lib.lookupFunction<_SbSetPrioNative, _SbSetPrio>('sb_set_file_priorities');
    _pause = lib.lookupFunction<_SbIntNative, _SbInt>('sb_pause');
    _resume = lib.lookupFunction<_SbIntNative, _SbInt>('sb_resume');
    _remove = lib.lookupFunction<_SbRemoveNative, _SbRemove>('sb_remove');
    _filePath =
        lib.lookupFunction<_SbFilePathNative, _SbFilePath>('sb_file_path');
    _prioritize =
        lib.lookupFunction<_SbRangeNative, _SbRange>('sb_prioritize_range');
    _rangeComplete =
        lib.lookupFunction<_SbRangeNative, _SbRange>('sb_range_complete');
    _saveResume =
        lib.lookupFunction<_SbVoidNative, _SbVoid>('sb_save_resume_all');
    _free = lib.lookupFunction<_SbFreeNative, _SbFree>('sb_free');
  }

  String _takeJson(Pointer<Utf8> p) {
    if (p == nullptr) return '';
    final s = p.toDartString();
    _free(p);
    return s;
  }

  @override
  Future<void> init(String saveDir, String resumeDir) async {
    tryLoad();
    if (!available || _initialized) return;
    final a = saveDir.toNativeUtf8();
    final b = resumeDir.toNativeUtf8();
    try {
      final rc = _init(a, b);
      if (rc != 0) {
        _unavailableReason =
            S.tr('磁力引擎启动失败（代码 {c}），其余功能不受影响。', {'c': '$rc'});
        _lib = null;
        return;
      }
      _initialized = true;
    } finally {
      calloc.free(a);
      calloc.free(b);
    }
  }

  void _require() {
    if (!available) throw StateError(_unavailableReason);
  }

  @override
  int addMagnet(String magnet) {
    _require();
    final p = magnet.toNativeUtf8();
    try {
      final id = _add(p);
      if (id <= 0) {
        throw StateError(S.tr('磁力链接无法解析，请确认链接完整。'));
      }
      return id;
    } finally {
      calloc.free(p);
    }
  }

  @override
  List<MagnetTask> list() {
    if (!available) return const [];
    return parseTorrentListJson(_takeJson(_listJson()));
  }

  @override
  ({bool ready, List<MagnetFile> files}) files(int id) {
    _require();
    return parseTorrentFilesJson(_takeJson(_filesJson(id)));
  }

  @override
  void setFilePriorities(int id, List<bool> selected) {
    _require();
    final csv = selected.map((s) => s ? '1' : '0').join(',');
    final p = csv.toNativeUtf8();
    try {
      _setPrio(id, p);
    } finally {
      calloc.free(p);
    }
  }

  @override
  void pause(int id) {
    if (available) _pause(id);
  }

  @override
  void resume(int id) {
    if (available) _resume(id);
  }

  @override
  void remove(int id, {required bool deleteFiles}) {
    if (available) _remove(id, deleteFiles ? 1 : 0);
  }

  @override
  String filePath(int id, int fileIndex) {
    _require();
    return _takeJson(_filePath(id, fileIndex));
  }

  @override
  void prioritizeRange(int id, int fileIndex, int offset, int len) {
    if (available) _prioritize(id, fileIndex, offset, len);
  }

  @override
  bool rangeComplete(int id, int fileIndex, int offset, int len) {
    if (!available) return false;
    return _rangeComplete(id, fileIndex, offset, len) == 1;
  }

  @override
  void saveResumeAll() {
    if (available) _saveResume();
  }
}
