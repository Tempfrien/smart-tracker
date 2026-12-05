// อัปเดตแอปจากหน้า Releases ของ GitHub (repo ต้องเป็น Public)
//
// GitHub Actions ใส่เลข build ลงแอปตอนสร้าง (--dart-define=BUILD_NUMBER=...)
// แอปเทียบกับ Release "build-N" ล่าสุดที่มีไฟล์ SmartTracker.apk ถ้าใหม่กว่าก็ให้อัปเดต
//
// ไฟล์นี้ใช้แค่ dart:io จึงทดสอบได้โดยไม่ต้องมีมือถือ (ดู tool/test_app_update.dart)

import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;

/// เลข build ของแอปที่เปิดอยู่ (0 = สร้างเองจากโค้ด ไม่ใช่จาก GitHub)
const int kBuild = int.fromEnvironment('BUILD_NUMBER');

/// repo ที่ใช้เช็กอัปเดต (GitHub Actions ใส่ให้เอง)
const String kRepo = String.fromEnvironment('REPO', defaultValue: 'Tempfrien/smart-tracker');

const String kApkName = 'SmartTracker.apk';
final RegExp _tag = RegExp(r'^build-(\d+)$');

class AppUpdate {
  AppUpdate(this.build, this.url, this.size);
  final int build;
  final String url;
  final int size;

  bool get isNewer => build > kBuild;
  String get sizeText => size > 0 ? '${(size / 1048576).toStringAsFixed(0)} MB' : 'ไม่ทราบขนาด';
}

/// Release build-N ที่เลขสูงสุดและมีไฟล์ชื่อ [asset]
Future<AppUpdate?> fetchLatest({
  String asset = kApkName,
  String api = 'https://api.github.com',
  String repo = kRepo,
}) async {
  final client = io.HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final req = await client.getUrl(Uri.parse('$api/repos/$repo/releases?per_page=30'));
    req.headers.set(io.HttpHeaders.acceptHeader, 'application/vnd.github+json');
    req.headers.set(io.HttpHeaders.userAgentHeader, 'SmartTracker-app');
    final res = await req.close().timeout(const Duration(seconds: 20));
    final body = await res.transform(utf8.decoder).join();
    if (res.statusCode == 404) throw 'ไม่พบ repo (ต้องเปลี่ยนเป็น Public ก่อน)';
    if (res.statusCode != 200) throw 'GitHub ตอบกลับ ${res.statusCode}';

    AppUpdate? best;
    for (final rel in jsonDecode(body) as List) {
      if (rel is! Map || rel['draft'] == true) continue;
      final m = _tag.firstMatch('${rel['tag_name']}');
      if (m == null) continue;
      final n = int.parse(m.group(1)!);
      for (final a in (rel['assets'] as List?) ?? const []) {
        if (a is Map && a['name'] == asset && (best == null || n > best.build)) {
          best = AppUpdate(n, '${a['browser_download_url']}', (a['size'] as num?)?.toInt() ?? 0);
        }
      }
    }
    return best;
  } finally {
    client.close();
  }
}

/// ดาวน์โหลดไฟล์ (ตามลิงก์ redirect ของ GitHub ให้เอง) พร้อมรายงานความคืบหน้า
Future<void> downloadTo(String url, io.File out, void Function(int done, int total) onProgress) async {
  final client = io.HttpClient()..connectionTimeout = const Duration(seconds: 15);
  try {
    final req = await client.getUrl(Uri.parse(url));
    req.headers.set(io.HttpHeaders.userAgentHeader, 'SmartTracker-app');
    final res = await req.close();
    if (res.statusCode != 200) throw 'ดาวน์โหลดไม่ได้ (${res.statusCode})';
    final total = res.contentLength;
    final sink = out.openWrite();
    var done = 0;
    try {
      await for (final chunk in res) {
        sink.add(chunk);
        done += chunk.length;
        onProgress(done, total);
      }
    } finally {
      await sink.close();
    }
    if (total > 0 && done != total) throw 'ดาวน์โหลดไม่ครบ ลองใหม่อีกครั้ง';
  } finally {
    client.close();
  }
}
