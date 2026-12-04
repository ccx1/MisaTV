import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

/// 发布包里的运行时原件只读；工作副本放到可写的应用数据目录。
class BundledRuntime {
  BundledRuntime._();

  static final _restoring = <String, Future<bool>>{};

  static Directory get root => Directory(
    p.join(File(Platform.resolvedExecutable).parent.path, 'runtimes'),
  );

  static bool available(String relative) =>
      Platform.isWindows &&
      File(p.join(root.path, relative, 'bundle.json')).existsSync();

  static bool _isStandard(Directory bundle) =>
      File(p.join(bundle.path, 'standard')).existsSync();

  static Directory jvmDirectory(
    String supportPath,
    String version, {
    Directory? bundleRoot,
  }) => Directory(
    p.join(
      supportPath,
      _isStandard(bundleRoot ?? root) ? 'jvm-standard' : 'jvm',
      version,
    ),
  );

  static Future<void> initialize(
    String supportPath, {
    Directory? bundleRoot,
  }) async {
    if (!Platform.isWindows && bundleRoot == null) return;
    final ready = File(p.join((bundleRoot ?? root).path, 'ready.json'));
    if (!await ready.exists()) return;
    final versions = jsonDecode(await ready.readAsString()) as Map;
    final jvmVersion = versions['jvm'] as String;
    final jvmRelative = 'jvm/$jvmVersion';
    for (final relative in [
      jvmRelative,
      'jvm/native/${versions['guard']}',
      'python/${versions['python']}',
      if (versions['mpv'] != null) 'mpv-yaozhi',
    ]) {
      if (!await restore(
        relative,
        relative == jvmRelative
            ? jvmDirectory(supportPath, jvmVersion, bundleRoot: bundleRoot)
            : Directory(p.join(supportPath, relative)),
        bundleRoot: bundleRoot,
      )) {
        throw StateError('内置运行时清单缺失：$relative');
      }
    }
  }

  /// 并发窗口各自调用时也只写完整文件，复制中断后下次会继续补齐。
  static Future<bool> restore(
    String relative,
    Directory destination, {
    Directory? bundleRoot,
  }) {
    if (!Platform.isWindows && bundleRoot == null) return Future.value(false);
    final bundle = bundleRoot ?? root;
    final source = Directory(p.join(bundle.path, relative));
    if (!File(p.join(source.path, 'bundle.json')).existsSync()) {
      return Future.value(false);
    }
    final key = '${source.path}|${destination.path}';
    final refreshJre =
        relative.startsWith('jvm/') &&
        !relative.startsWith('jvm/native/') &&
        _isStandard(bundle);
    return _restoring.putIfAbsent(key, () async {
      try {
        return await Isolate.run(
          () => _restore(source, destination, refreshJre: refreshJre),
        );
      } finally {
        _restoring.remove(key);
      }
    });
  }

  static bool _restore(
    Directory source,
    Directory destination, {
    required bool refreshJre,
  }) {
    final manifest = File(p.join(source.path, 'bundle.json'));
    if (!manifest.existsSync()) return false;
    final data = jsonDecode(manifest.readAsStringSync()) as Map;
    final files = Map<String, dynamic>.from(data['files'] as Map);
    final required = (data['required'] as List).cast<String>().toSet();
    final revision = data['revision'] as String;
    destination.createSync(recursive: true);
    // 主窗口与独立播放器各有 isolate，用文件锁共享同一份工作副本。
    final lock = File(p.join(destination.path, '.bundled-runtime.lock'))
        .openSync(mode: FileMode.append);
    try {
      lock.lockSync(FileLock.blockingExclusive);
      _restoreFiles(source, destination, files, required, revision, refreshJre);
      return true;
    } finally {
      lock.closeSync();
    }
  }

  static void _restoreFiles(
    Directory source,
    Directory destination,
    Map<String, dynamic> files,
    Set<String> required,
    String revision,
    bool refreshJre,
  ) {
    final marker = File(p.join(destination.path, '.bundled-runtime'));
    if (marker.existsSync() &&
        marker.readAsStringSync() == revision &&
        required.every((name) {
          final file = File(p.join(destination.path, name));
          return file.existsSync() && file.lengthSync() == files[name];
        })) {
      return;
    }
    final createdDirectories = <String>{};
    for (final entry in files.entries) {
      final input = File(p.join(source.path, entry.key));
      if (!input.existsSync() || input.lengthSync() != entry.value) {
        throw StateError('内置运行时文件缺失或损坏：${input.path}');
      }
      final output = File(p.join(destination.path, entry.key));
      // 保留 MPV 用户配置；损坏的程序文件与缺失文件从随包原件恢复。
      if (output.existsSync() &&
          !(refreshJre && entry.key.startsWith('jre/')) &&
          (!required.contains(entry.key) ||
              output.lengthSync() == entry.value)) {
        continue;
      }
      if (createdDirectories.add(output.parent.path)) {
        output.parent.createSync(recursive: true);
      }
      final temp = File(
        '${output.path}.${pid}_${DateTime.now().microsecondsSinceEpoch}.tmp',
      );
      try {
        input.copySync(temp.path);
        temp.renameSync(output.path);
      } finally {
        if (temp.existsSync()) temp.deleteSync();
      }
    }
    marker.writeAsStringSync(revision, flush: true);
  }

  /// 测试注入的 exe 目录；注入时跳过平台限制。
  @visibleForTesting
  static String? debugExeDir;

  /// 测试注入的安装目录可写性；null 表示真实探测。
  @visibleForTesting
  static bool? debugWritable;

  static bool? _directCache;

  /// 随包根目录（`runtime/` 或 `Contents/Resources/runtime/`）；不存在返回 null。
  static Directory? desktopRoot({String? exeDir}) {
    final injected = exeDir ?? debugExeDir;
    if (!Platform.isWindows && !Platform.isMacOS && injected == null) {
      return null;
    }
    try {
      final base = injected ?? File(Platform.resolvedExecutable).parent.path;
      final path = Platform.isMacOS && injected == null
          ? p.join(base, '..', 'Resources', 'runtime')
          : p.join(base, 'runtime');
      final dir = Directory(path);
      if (dir.existsSync()) return dir;
      if (injected == null) return null;
      final macos = Directory(p.join(base, '..', 'Resources', 'runtime'));
      return macos.existsSync() ? macos : null;
    } catch (_) {
      return null;
    }
  }

  /// 随包目录；不存在或非桌面平台返回 null。
  /// [exeDir] 仅供测试注入；注入时跳过平台限制。
  static Directory? locate(String name, {String? exeDir}) {
    final base = desktopRoot(exeDir: exeDir);
    if (base == null) return null;
    final dir = Directory(p.join(base.path, name));
    return dir.existsSync() ? dir : null;
  }

  /// 安装目录可写时直连随包运行时，省掉 userdata 里整份副本。
  /// 仅 Windows：macOS 往 .app 包内写 shims / runner 会破坏代码签名。
  static bool get directMode {
    final cached = _directCache;
    if (cached != null) return cached;
    final exeDir = debugExeDir;
    var ok = false;
    if (exeDir != null || (Platform.isWindows && !root.existsSync())) {
      final base = desktopRoot(exeDir: exeDir);
      if (base != null) ok = debugWritable ?? _probeWritable(base);
    }
    _directCache = ok;
    return ok;
  }

  @visibleForTesting
  static void resetDirectCache() => _directCache = null;

  /// 真实写一个探针文件再删掉：ACL 可能允许建目录却不允许写文件。
  static bool _probeWritable(Directory dir) {
    try {
      final probe = File(p.join(dir.path, '.misa-write-probe'));
      probe.writeAsStringSync('ok', flush: true);
      probe.deleteSync();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 把 `<exe>/runtime/<name>` 复制到 target。
  /// 仅补充缺失文件，不覆盖用户目录中已有的文件；返回 true 表示随包内容已复制。
  static bool seed(String name, Directory target, {String? exeDir}) {
    final src = locate(name, exeDir: exeDir);
    if (src == null) return false;
    // 直连模式下 target 就是随包目录本身，自复制会无限递归。
    if (p.equals(src.path, target.path)) return true;
    try {
      _copyTree(src, target);
      return true;
    } catch (_) {
      return false;
    }
  }

  static void _copyTree(Directory src, Directory dst) {
    dst.createSync(recursive: true);
    for (final entity in src.listSync()) {
      final dest = p.join(dst.path, p.basename(entity.path));
      if (entity is Directory) {
        _copyTree(entity, Directory(dest));
      } else if (entity is File) {
        if (!File(dest).existsSync()) {
          entity.copySync(dest);
          if (!Platform.isWindows) {
            final mode = entity.statSync().mode & 0x777;
            if (mode & 0x111 != 0) {
              Process.runSync('/bin/chmod', [mode.toRadixString(8), dest]);
            }
          }
        }
      }
    }
  }
}
