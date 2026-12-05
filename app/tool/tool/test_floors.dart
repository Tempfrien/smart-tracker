// ทดสอบ lib/floors.dart: คำนวณชั้นจากความดัน + เช็กอาคาร (เซิร์ฟเวอร์ OpenStreetMap จำลอง)
// ใช้: dart run tool/test_floors.dart
import 'dart:convert';
import 'dart:io';

import 'package:smart_tracker/floors.dart';

void check(bool ok, String what) {
  if (!ok) {
    stderr.writeln('ไม่ผ่าน: $what');
    exit(1);
  }
  print('✓ $what');
}

Future<void> main() async {
  // ความดันลด 0.42 hPa ≈ สูงขึ้น 1 ชั้น (3.5 ม.)
  final oneFloor = heightDiff(1010.0, 1009.58);
  check(oneFloor > 3.3 && oneFloor < 4.0, 'ความดันลด 0.42 hPa = สูงขึ้น ${oneFloor.toStringAsFixed(2)} ม.');
  check(floorsAbove(1010.0, 1009.17).round() == 2, 'ของอยู่สูงกว่า 2 ชั้น');
  check(floorsAbove(1009.17, 1010.0).round() == -2, 'ของอยู่ต่ำกว่า 2 ชั้น');
  check(floorText(2.2) == 'อยู่สูงกว่าคุณ ~2 ชั้น' && floorText(-0.9) == 'อยู่ต่ำกว่าคุณ ~1 ชั้น', 'ข้อความชั้น');
  check(floorText(0.3).contains('ชั้นเดียวกับคุณ'), 'ชั้นเดียวกัน');

  // เซิร์ฟเวอร์ Overpass จำลอง: มีตึกเฉพาะแถว lat 13.75
  var calls = 0;
  final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  srv.listen((req) async {
    calls++;
    final body = Uri.splitQueryString(await utf8.decoder.bind(req).join());
    final q = body['data'] ?? '';
    final hasBuilding = q.contains('around:15,13.75') && q.contains('["building"]');
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode({
      'elements': hasBuilding ? [{'type': 'way', 'id': 123}] : [],
    }));
    await req.response.close();
  });
  final bc = BuildingCheck(endpoint: 'http://127.0.0.1:${srv.port}/api/interpreter');
  check(await bc.isBuilding(13.750001, 100.5) == true, 'พิกัดในโรงเรียน: มีอาคาร');
  check(await bc.isBuilding(13.800000, 100.5) == false, 'กลางสนาม: ไม่มีอาคาร');
  final before = calls;
  await bc.isBuilding(13.750002, 100.5);
  check(calls == before, 'จุดเดิม (ห่างไม่กี่เมตร) ใช้ผลเดิม ไม่ถามซ้ำ');
  await srv.close(force: true);

  final offline = BuildingCheck(endpoint: 'http://127.0.0.1:1/');
  check(await offline.isBuilding(13.75, 100.5) == null, 'ไม่มีเน็ต: ตอบว่าเช็กไม่ได้ (ไม่บอกชั้น)');
  print('ตัวบอกชั้นผ่านทุกกรณี ✓');
}
