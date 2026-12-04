import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kniephos/services/bundled_runtime.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory temp;
  late Directory source;
  late Directory target;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('misatv-bundled-');
    source = Directory('${temp.path}/bundle/python/3.11.6');
    source.createSync(recursive: true);
    target = Directory('${temp.path}/readonly-appdata/python/3.11.6');
    for (final name in ['python.exe', 'Lib/site-packages/requests.py']) {
      final file = File('${source.path}/$name');
      file.parent.createSync(recursive: true);
      file.writeAsStringSync('bundled-$name');
    }
    File('${source.path}/bundle.json').writeAsStringSync(
      jsonEncode({
        'revision': 'test-v1',
        'files': {
          'python.exe': File('${source.path}/python.exe').lengthSync(),
          'Lib/site-packages/requests.py': File(
            '${source.path}/Lib/site-packages/requests.py',
          ).lengthSync(),
        },
        'required': ['python.exe'],
      }),
    );
  });

  tearDown(() => temp.deleteSync(recursive: true));

  Future<bool> restore() => BundledRuntime.restore(
    'python/3.11.6',
    target,
    bundleRoot: Directory('${temp.path}/bundle'),
  );

  test('首次离线初始化使用独立数据目录，保留随包原件', () async {
    expect(await restore(), isTrue);
    expect(
      File('${target.path}/python.exe').readAsStringSync(),
      'bundled-python.exe',
    );
    expect(File('${source.path}/python.exe').existsSync(), isTrue);
    expect(
      File('${target.path}/.bundled-runtime').readAsStringSync(),
      'test-v1',
    );
  });

  test('并发恢复共享任务并补齐中断的复制，保留用户配置', () async {
    target.createSync(recursive: true);
    final custom = File('${target.path}/Lib/site-packages/requests.py');
    custom.parent.createSync(recursive: true);
    custom.writeAsStringSync('user settings');
    final first = restore();
    final second = restore();
    expect(identical(first, second), isTrue);
    expect(await first, isTrue);
    expect(custom.readAsStringSync(), 'user settings');
    expect(File('${target.path}/python.exe').existsSync(), isTrue);
  });

  test('工作副本被另一窗口锁定时异步等待，释放后恢复', () async {
    target.createSync(recursive: true);
    final lock = File('${target.path}/.bundled-runtime.lock')
        .openSync(mode: FileMode.append);
    lock.lockSync();
    final task = restore();
    try {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(File('${target.path}/python.exe').existsSync(), isFalse);
    } finally {
      lock.closeSync();
      await task;
    }
    expect(await task, isTrue);
    expect(File('${target.path}/python.exe').existsSync(), isTrue);
  }, skip: !Platform.isWindows);

  test('已有标记但程序损坏时从随包原件恢复', () async {
    await restore();
    File('${target.path}/python.exe').writeAsStringSync('broken');
    expect(await restore(), isTrue);
    expect(
      File('${target.path}/python.exe').readAsStringSync(),
      'bundled-python.exe',
    );
  });

  test('损坏的随包文件不写成功标记，修复后可以重试', () async {
    final file = File('${source.path}/python.exe');
    file.writeAsStringSync('broken');
    await expectLater(restore(), throwsStateError);
    expect(File('${target.path}/.bundled-runtime').existsSync(), isFalse);
    file.writeAsStringSync('bundled-python.exe');
    expect(await restore(), isTrue);
  });

  test('源码构建没有内置包时沿用原安装流程', () async {
    File('${source.path}/bundle.json').deleteSync();
    expect(await restore(), isFalse);
    expect(target.existsSync(), isFalse);
  });
  group('BundledRuntime', () {
    late Directory tmp;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('bundled_rt_');
    });

    tearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    Directory makeBundled(String name, Map<String, String> files) {
      final dir = Directory(p.join(tmp.path, 'runtime', name));
      dir.createSync(recursive: true);
      files.forEach((rel, content) {
        final f = File(p.join(dir.path, rel));
        f.parent.createSync(recursive: true);
        f.writeAsStringSync(content);
      });
      return dir;
    }

    test('随包目录不存在时 locate 返回 null', () {
      expect(BundledRuntime.locate('jre', exeDir: tmp.path), isNull);
    });

    test('locate 命中 <exe>/runtime/<name>', () {
      makeBundled('jre', {'bin/java.exe': 'x'});
      final dir = BundledRuntime.locate('jre', exeDir: tmp.path);
      expect(dir, isNotNull);
      expect(File(p.join(dir!.path, 'bin/java.exe')).existsSync(), isTrue);
    });

    test('locate 命中 macOS Contents/Resources/runtime/<name>', () {
      final macos = Directory(
        p.join(tmp.path, 'kniephos.app', 'Contents', 'MacOS'),
      )..createSync(recursive: true);
      final bundled = Directory(
        p.join(
          tmp.path,
          'kniephos.app',
          'Contents',
          'Resources',
          'runtime',
          'jre',
        ),
      )..createSync(recursive: true);
      File(p.join(bundled.path, 'bin', 'java'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('java');
      final dir = BundledRuntime.locate('jre', exeDir: macos.path);
      expect(dir, isNotNull);
      expect(File(p.join(dir!.path, 'bin', 'java')).existsSync(), isTrue);
    });

    test('seed 把嵌套目录整体复制到目标', () {
      makeBundled('jre', {
        'bin/java.exe': 'java',
        'legal/java.base/LICENSE': 'GPL',
      });
      final target = Directory(p.join(tmp.path, 'out', 'jre'));
      expect(BundledRuntime.seed('jre', target, exeDir: tmp.path), isTrue);
      expect(
        File(p.join(target.path, 'bin/java.exe')).readAsStringSync(),
        'java',
      );
      expect(
        File(p.join(target.path, 'legal/java.base/LICENSE')).readAsStringSync(),
        'GPL',
      );
    });

    test('seed 在 Unix 平台保留可执行位', () {
      final bundled = makeBundled('node', {'bin/node': 'node'});
      final source = File(p.join(bundled.path, 'bin', 'node'));
      final chmod = Process.runSync('/bin/chmod', ['755', source.path]);
      expect(chmod.exitCode, 0);
      final target = Directory(p.join(tmp.path, 'out', 'node'));
      expect(BundledRuntime.seed('node', target, exeDir: tmp.path), isTrue);
      final copied = File(p.join(target.path, 'bin', 'node'));
      expect(copied.statSync().mode & 0x111, isNot(0));
    }, skip: Platform.isWindows);

    test('目标已存在时保留已有文件并补齐缺失文件', () {
      makeBundled('jre', {
        'bin/java.exe': 'bundled-java',
        'legal/java.base/LICENSE': 'GPL',
      });
      final target = Directory(p.join(tmp.path, 'out', 'jre'));
      target.createSync(recursive: true);
      File(p.join(target.path, 'bin', 'java.exe'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('existing-java');
      File(p.join(target.path, 'keep.txt')).writeAsStringSync('mine');
      expect(BundledRuntime.seed('jre', target, exeDir: tmp.path), isTrue);
      expect(File(p.join(target.path, 'keep.txt')).existsSync(), isTrue);
      expect(
        File(p.join(target.path, 'bin', 'java.exe')).readAsStringSync(),
        'existing-java',
      );
      expect(
        File(p.join(target.path, 'legal', 'java.base', 'LICENSE'))
            .readAsStringSync(),
        'GPL',
      );
    });

    test('随包缺失时 seed 返回 false（调用方回落到下载）', () {
      final target = Directory(p.join(tmp.path, 'out', 'python'));
      expect(BundledRuntime.seed('python', target, exeDir: tmp.path), isFalse);
    });

    test('seed 目标即随包目录时不自复制', () {
      final bundled = makeBundled('jre', {'bin/java.exe': 'java'});
      expect(BundledRuntime.seed('jre', bundled, exeDir: tmp.path), isTrue);
      expect(
        File(p.join(bundled.path, 'bin/java.exe')).readAsStringSync(),
        'java',
      );
    });

    test('安装目录可写时 directMode 为真且探针不留文件', () {
      makeBundled('jre', {'bin/java.exe': 'java'});
      BundledRuntime.debugExeDir = tmp.path;
      BundledRuntime.resetDirectCache();
      addTearDown(() {
        BundledRuntime.debugExeDir = null;
        BundledRuntime.resetDirectCache();
      });
      expect(BundledRuntime.directMode, isTrue);
      expect(
        File(p.join(tmp.path, 'runtime', '.misa-write-probe')).existsSync(),
        isFalse,
      );
    });

    test('安装目录不可写时 directMode 为假', () {
      makeBundled('jre', {'bin/java.exe': 'java'});
      BundledRuntime.debugExeDir = tmp.path;
      BundledRuntime.debugWritable = false;
      BundledRuntime.resetDirectCache();
      addTearDown(() {
        BundledRuntime.debugExeDir = null;
        BundledRuntime.debugWritable = null;
        BundledRuntime.resetDirectCache();
      });
      expect(BundledRuntime.directMode, isFalse);
    });

    test('没有随包目录时 directMode 为假', () {
      BundledRuntime.debugExeDir = tmp.path;
      BundledRuntime.debugWritable = true;
      BundledRuntime.resetDirectCache();
      addTearDown(() {
        BundledRuntime.debugExeDir = null;
        BundledRuntime.debugWritable = null;
        BundledRuntime.resetDirectCache();
      });
      expect(BundledRuntime.directMode, isFalse);
    });
  });
}
