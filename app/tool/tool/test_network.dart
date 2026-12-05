// ทดสอบ lib/network.dart
//   ปกติ: ใช้เซิร์ฟเวอร์จำลองในเครื่อง (เลียนแบบ Supabase/PostgREST)
//   ทดสอบกับเซิร์ฟเวอร์จริง: TRK_TEST_REST=http://127.0.0.1:3300 dart run tool/test_network.dart
import 'dart:convert';
import 'dart:io';

import 'package:smart_tracker/locate.dart';
import 'package:smart_tracker/network.dart';

void check(bool ok, String what) {
  if (!ok) {
    stderr.writeln('ไม่ผ่าน: $what');
    exit(1);
  }
  print('✓ $what');
}

/// เซิร์ฟเวอร์จำลอง: รับ POST /reports และ POST /rpc/find_reports แบบเดียวกับ PostgREST
Future<(HttpServer, String)> fakeServer() async {
  final rows = <Map<String, dynamic>>[];
  final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  s.listen((req) async {
    final body = await utf8.decoder.bind(req).join();
    final res = req.response;
    if (req.headers.value('apikey') != 'test-key') {
      res.statusCode = 401;
    } else if (req.method == 'POST' && req.uri.path == '/reports') {
      for (final r in jsonDecode(body) as List) {
        rows.add({...r as Map<String, dynamic>, 'created_at': DateTime.now().toUtc().toIso8601String()});
      }
      res.statusCode = 201;
    } else if (req.method == 'POST' && req.uri.path == '/rpc/find_reports') {
      final want = ((jsonDecode(body) as Map)['hashes'] as List).toSet();
      res.write(jsonEncode([for (final r in rows.reversed) if (want.contains(r['rid_hash'])) r]));
    } else {
      res.statusCode = 404;
    }
    await res.close();
  });
  return (s, 'http://127.0.0.1:${s.port}');
}

Future<void> main() async {
  check(ridHash([1, 2, 3]) == '039058c6f2c0cb492c533b0a4d14ef77cc0f78abccced5287d84a1a2011cfb81', 'SHA-256 ถูกต้อง');

  final real = Platform.environment['TRK_TEST_REST'];
  HttpServer? fake;
  late final String base;
  if (real != null) {
    base = real;
  } else {
    final f = await fakeServer();
    fake = f.$1;
    base = f.$2;
  }
  final api = ServerApi('$base/', 'test-key');
  final rep = Reporter(api);
  final now = DateTime.now();
  final rid = List<int>.generate(16, (i) => (i * 37 + now.millisecond) & 0xFF); // รหัสไม่ซ้ำทุกครั้งที่ทดสอบ
  final other = List<int>.generate(16, (i) => (i * 11 + 5 + now.second) & 0xFF);
  final fix = PhoneFix(13.7563, 100.5018, 6, now, 1009.42);

  rep.heard(rid, -72, fix, now);
  rep.heard(rid, -70, fix, now.add(const Duration(seconds: 30))); // ซ้ำเร็วเกิน: ไม่นับ
  rep.heard(other, -80, fix, now);
  rep.heard(rid, -60, PhoneFix(1, 1, 6, now.subtract(const Duration(minutes: 5))), now); // GPS เก่า: ไม่นับ
  check(rep.pending == 2, 'ได้ยินซ้ำ/GPS เก่า ไม่ส่งซ้ำ (ค้าง ${rep.pending} รายการ)');
  check(await rep.flush() == 2 && rep.pending == 0, 'ส่งรายงานเป็นชุดขึ้นเซิร์ฟเวอร์');

  final got = await api.find([ridHash(rid)]);
  check(got.length == 1 && got.first.rssi == -72 && (got.first.lat - 13.7563).abs() < 1e-6, 'เจ้าของดึงได้เฉพาะของตัวเอง');
  check(got.first.hpa != null && (got.first.hpa! - 1009.42).abs() < 0.01, 'ส่งความดันอากาศไปด้วย (บอกชั้น)');
  check((await api.find(['0' * 64])).isEmpty, 'ลายนิ้วมืออื่นไม่ได้อะไร');
  final s = got.first.toSighting();
  check(s.dist > 3 && s.dist < 10, 'แปลงเป็นจุดบนแผนที่ (ระยะ ~${s.dist.toStringAsFixed(1)} ม.)');

  final offline = Reporter(ServerApi('http://127.0.0.1:1/', 'test-key')); // ต่อไม่ติด = เน็ตหลุด
  offline.heard(rid, -70, fix, now);
  check(await offline.flush() == 0 && offline.pending == 1, 'เน็ตหลุด: เก็บไว้ส่งรอบหน้า');
  if (real == null) {
    final wrong = Reporter(ServerApi('$base/', 'wrong-key'));
    wrong.heard(rid, -70, fix, now);
    check(await wrong.flush() == 0 && wrong.pending == 1, 'คีย์ผิด: ไม่ทิ้งรายงาน');
  }

  await fake?.close(force: true);
  print('เครือข่ายช่วยหาผ่านทุกกรณี ✓${real != null ? ' (เซิร์ฟเวอร์จริง)' : ''}');
}
