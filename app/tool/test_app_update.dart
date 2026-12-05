// ทดสอบ lib/app_update.dart กับเซิร์ฟเวอร์ GitHub จำลองในเครื่อง
// ใช้: dart run tool/test_app_update.dart
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:smart_tracker/app_update.dart';

void check(bool ok, String what) {
  if (!ok) {
    stderr.writeln('ไม่ผ่าน: $what');
    exit(1);
  }
}

Future<void> main() async {
  final blob = List<int>.generate(300000, (_) => Random().nextInt(256));
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final host = 'http://127.0.0.1:${server.port}';
  server.listen((req) async {
    final p = req.uri.path;
    final res = req.response;
    if (p == '/repos/me/repo/releases') {
      Map rel(String tag, List<String> names) => {
            'tag_name': tag,
            'draft': false,
            'assets': [
              for (final n in names) {'name': n, 'size': blob.length, 'browser_download_url': '$host/dl/$tag/$n'}
            ],
          };
      res.headers.contentType = ContentType.json;
      res.write(jsonEncode([
        rel('microbit-9', ['SmartTag-microbit.hex']),
        rel('build-7', ['SmartTracker.exe']),
        rel('build-6', ['SmartTracker.apk', 'SmartTracker.exe']),
        rel('build-5', ['SmartTracker.apk']),
        {'tag_name': 'build-99', 'draft': true, 'assets': []},
      ]));
    } else if (p.startsWith('/dl/')) {
      res.statusCode = 302;
      res.headers.set('location', '$host/blob');
    } else if (p == '/blob') {
      res.contentLength = blob.length;
      res.add(blob);
    } else {
      res.statusCode = 404;
    }
    await res.close();
  });

  final u = await fetchLatest(api: host, repo: 'me/repo');
  check(u != null && u.build == 6, 'เลือก build-6 (ตัวล่าสุดที่มี .apk)');
  check(u!.url.endsWith('/dl/build-6/SmartTracker.apk'), 'ลิงก์ไฟล์ถูกต้อง');
  check((await fetchLatest(api: host, repo: 'me/repo', asset: 'SmartTracker.exe'))!.build == 7, 'เลือกตามชื่อไฟล์');
  check(await fetchLatest(api: host, repo: 'me/repo', asset: 'none.apk') == null, 'ไม่มีไฟล์ = null');
  check(u.isNewer == (6 > kBuild), 'เทียบเลข build');

  var failed = '';
  try {
    await fetchLatest(api: host, repo: 'private/repo');
  } catch (e) {
    failed = '$e';
  }
  check(failed.contains('Public'), 'repo ส่วนตัวต้องบอกให้เปลี่ยนเป็น Public');

  final dir = await Directory.systemTemp.createTemp('upd');
  final f = File('${dir.path}/update.apk');
  var last = 0, total = 0;
  await downloadTo(u.url, f, (d, t) {
    last = d;
    total = t;
  });
  final got = await f.readAsBytes();
  check(got.length == blob.length && last == blob.length && total == blob.length, 'โหลดครบพร้อมความคืบหน้า');
  for (var i = 0; i < blob.length; i++) {
    if (got[i] != blob[i]) check(false, 'เนื้อไฟล์ตรงกัน');
  }
  await dir.delete(recursive: true);
  await server.close(force: true);
  print('ตัวอัปเดตในแอปมือถือผ่านทุกกรณี ✓ (build ในแอปนี้ = $kBuild)');
}
