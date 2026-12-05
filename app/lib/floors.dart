// บอกว่าของอยู่สูงหรือต่ำกว่าเรากี่ชั้น จากบารอมิเตอร์ (เซ็นเซอร์ความดันอากาศในมือถือ)
//
// ขึ้นสูง 1 ชั้น (~3.5 ม.) ความดันลดประมาณ 0.4 hPa
// มือถือคนที่ช่วยหาส่งความดันมากับรายงาน → เทียบกับความดันที่มือถือเรา → ต่างกันกี่ชั้น
//
// แสดงเฉพาะเมื่อ
//   - พิกัดนั้นอยู่ในหรือติดกับอาคาร (เช็กกับข้อมูลอาคารของ OpenStreetMap) ไม่มีตึก = ไม่บอกชั้น
//   - ต่อเน็ตได้ (เช็กอาคารไม่ได้ = ไม่บอกชั้น)
//   - รายงานใหม่ไม่เกิน 20 นาที (อากาศเปลี่ยน ความดันก็เปลี่ยน)
// ความแม่น ~±1 ชั้น เพราะเซ็นเซอร์มือถือแต่ละรุ่นอ่านค่าเพี้ยนต่างกันเล็กน้อย
//
// ไฟล์นี้ไม่ใช้ Flutter จึงทดสอบได้ด้วย dart ธรรมดา (ดู tool/test_floors.dart)

import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:math';

/// ความสูงต่างกัน (เมตร) ระหว่างจุดที่ความดัน [lowerHpa] กับ [upperHpa]
/// สมการความกดอากาศ (hypsometric) อุณหภูมิอากาศประมาณ 30°C
double heightDiff(double lowerHpa, double upperHpa) => 29.27 * 303.15 * log(lowerHpa / upperHpa);

/// ของอยู่สูงกว่าเรากี่ชั้น (ติดลบ = ต่ำกว่า)
double floorsAbove(double myHpa, double tagHpa, {double floorHeight = 3.5}) =>
    heightDiff(myHpa, tagHpa) / floorHeight;

String floorText(double floors) {
  final n = floors.round();
  if (n == 0) return 'อยู่ชั้นเดียวกับคุณ (โดยประมาณ)';
  return n > 0 ? 'อยู่สูงกว่าคุณ ~$n ชั้น' : 'อยู่ต่ำกว่าคุณ ~${-n} ชั้น';
}

/// เช็กกับข้อมูลอาคารของ OpenStreetMap ว่าพิกัดนี้อยู่ในหรือติดกับตึกไหม
class BuildingCheck {
  BuildingCheck({this.endpoint = 'https://overpass-api.de/api/interpreter', this.radius = 15});

  final String endpoint;
  final int radius; // เมตร: เผื่อ GPS คลาด
  final Map<String, bool> _cache = {};

  /// true = มีอาคาร, false = ไม่มี, null = เช็กไม่ได้ (ไม่มีเน็ต / เซิร์ฟเวอร์ไม่ตอบ)
  Future<bool?> isBuilding(double lat, double lon) async {
    final key = '${lat.toStringAsFixed(4)},${lon.toStringAsFixed(4)}'; // ช่องละ ~11 ม.
    final hit = _cache[key];
    if (hit != null) return hit;
    final la = lat.toStringAsFixed(6), lo = lon.toStringAsFixed(6);
    final query = '[out:json][timeout:10];'
        '(way(around:$radius,$la,$lo)["building"];relation(around:$radius,$la,$lo)["building"];);'
        'out ids;';
    final client = io.HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final req = await client.postUrl(Uri.parse(endpoint));
      req.headers.set(io.HttpHeaders.userAgentHeader, 'SmartTracker-app (student project)');
      req.headers.contentType = io.ContentType('application', 'x-www-form-urlencoded', charset: 'utf-8');
      req.write('data=${Uri.encodeQueryComponent(query)}');
      final res = await req.close().timeout(const Duration(seconds: 15));
      final body = await res.transform(utf8.decoder).join();
      if (res.statusCode != 200) return null;
      final found = ((jsonDecode(body) as Map)['elements'] as List? ?? const []).isNotEmpty;
      _cache[key] = found;
      return found;
    } catch (_) {
      return null;
    } finally {
      client.close();
    }
  }
}
