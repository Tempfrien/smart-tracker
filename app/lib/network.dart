// เครือข่ายช่วยหา: มือถือทุกเครื่องที่ลงแอปช่วยรายงานว่าได้ยินสติ๊กเกอร์ที่ไหน
//
// ผู้ช่วยหา (ใครก็ได้ที่ลงแอป)
//   ได้ยินสติ๊กเกอร์ตัวไหนก็ตาม → ส่ง SHA-256 ของรหัสหมุนเวียน + พิกัด GPS + ความแรงสัญญาณ
//   ไม่รู้ว่าเป็นของใคร และรหัสเปลี่ยนทุกวัน จึงตามรอยใครไม่ได้
// เจ้าของ
//   คำนวณรหัสหมุนเวียนของสติ๊กเกอร์ตัวเองย้อนหลัง (ต้องมีกุญแจ) → ถามเซิร์ฟเวอร์เฉพาะลายนิ้วมือเหล่านั้น
//
// เซิร์ฟเวอร์ใช้ Supabase (ฟรี) ตั้งค่าตาม server/setup.sql
// ไฟล์นี้ไม่ใช้ Flutter จึงทดสอบได้ด้วย dart ธรรมดา (ดู tool/test_network.dart)

import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart' show SHA256Digest;

import 'locate.dart';

/// ที่อยู่โปรเจกต์ Supabase และคีย์สาธารณะ (GitHub Actions ใส่ให้จาก Repository variables)
const String kServerUrl = String.fromEnvironment('SERVER_URL');
const String kServerKey = String.fromEnvironment('SERVER_KEY');
bool get networkConfigured => kServerUrl.isNotEmpty && kServerKey.isNotEmpty;

/// ลายนิ้วมือของรหัสหมุนเวียน (เซิร์ฟเวอร์ไม่เห็นรหัสจริง)
String ridHash(List<int> rid) => SHA256Digest()
    .process(Uint8List.fromList(rid))
    .map((b) => b.toRadixString(16).padLeft(2, '0'))
    .join();

/// รายงานหนึ่งรายการจากเครือข่าย
class NetReport {
  NetReport(this.lat, this.lon, this.acc, this.rssi, this.source, this.at, [this.hpa]);
  final double lat, lon, acc;
  final int rssi;
  final String source; // app | gateway
  final DateTime at;
  final double? hpa; // ความดันอากาศตอนได้ยิน (ใช้บอกชั้น)

  /// แปลงเป็นจุดบนแผนที่ (ระยะประมาณจากความแรงสัญญาณ ใช้ค่ามาตรฐาน -59 dBm ที่ 1 ม.)
  Sighting toSighting() => Sighting(lat, lon, acc, pow(10, (-59 - rssi) / 25).toDouble(), at);
}

class ServerApi {
  /// [restBase] เช่น https://xxxx.supabase.co/rest/v1
  ServerApi(String restBase, this.key) : base = restBase.replaceAll(RegExp(r'/+$'), '');

  factory ServerApi.fromConfig() =>
      ServerApi('${kServerUrl.replaceAll(RegExp(r'/+$'), '')}/rest/v1', kServerKey);

  final String base;
  final String key;

  Future<(int, String)> _post(String path, Object body, {Map<String, String> extra = const {}}) async {
    final client = io.HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final req = await client.postUrl(Uri.parse('$base/$path'));
      req.headers.set('apikey', key);
      if (key.startsWith('eyJ')) req.headers.set('authorization', 'Bearer $key'); // คีย์แบบเก่า (JWT)
      req.headers.contentType = io.ContentType.json;
      extra.forEach(req.headers.set);
      req.add(utf8.encode(jsonEncode(body)));
      final res = await req.close().timeout(const Duration(seconds: 20));
      return (res.statusCode, await res.transform(utf8.decoder).join());
    } finally {
      client.close();
    }
  }

  /// ส่งรายงานหลายรายการในครั้งเดียว
  Future<void> send(List<Map<String, Object>> rows) async {
    if (rows.isEmpty) return;
    final (code, body) = await _post('reports', rows, extra: {'prefer': 'return=minimal'});
    if (code != 201 && code != 204) throw 'ส่งรายงานไม่สำเร็จ ($code) $body';
  }

  /// ถามหารายงานของลายนิ้วมือเหล่านี้ (ย้อนหลังไม่เกิน [hours] ชั่วโมง)
  Future<List<NetReport>> find(List<String> hashes, {int hours = 72}) async {
    if (hashes.isEmpty) return [];
    final (code, body) = await _post('rpc/find_reports', {'hashes': hashes.take(50).toList(), 'since_hours': hours});
    if (code != 200) throw 'ดึงข้อมูลไม่สำเร็จ ($code) $body';
    return [
      for (final r in jsonDecode(body) as List)
        NetReport(
          (r['lat'] as num).toDouble(),
          (r['lon'] as num).toDouble(),
          (r['acc'] as num).toDouble(),
          (r['rssi'] as num).toInt(),
          '${r['source']}',
          DateTime.parse('${r['created_at']}').toLocal(),
          (r['hpa'] as num?)?.toDouble(),
        ),
    ];
  }
}

/// คิวรายงาน: ได้ยินตัวเดิมซ้ำ ๆ ส่งแค่ทุก [minGap] เพื่อประหยัดเน็ตและแบต แล้วรวมส่งเป็นชุด
class Reporter {
  Reporter(this.api, {this.minGap = const Duration(minutes: 2), this.maxPending = 200});
  final ServerApi api;
  final Duration minGap;
  final int maxPending;
  final List<Map<String, Object>> _pending = [];
  final Map<String, DateTime> _last = {};
  bool _sending = false;

  int get pending => _pending.length;

  /// ได้ยินรหัส [rid] ความแรง [rssi] ขณะโทรศัพท์อยู่ที่ [fix]
  void heard(List<int> rid, int rssi, PhoneFix fix, DateTime now) {
    if (now.difference(fix.at).inSeconds > 30 || fix.acc > 150) return; // GPS เก่า/ไม่แม่น: ไม่ส่ง
    final h = ridHash(rid);
    final last = _last[h];
    if (last != null && now.difference(last) < minGap) return;
    _last[h] = now;
    _last.removeWhere((_, t) => now.difference(t) > const Duration(hours: 1));
    _pending.add({
      'rid_hash': h,
      'lat': double.parse(fix.lat.toStringAsFixed(6)),
      'lon': double.parse(fix.lon.toStringAsFixed(6)),
      'acc': double.parse(fix.acc.toStringAsFixed(1)),
      'rssi': rssi.clamp(-127, 20),
      'source': 'app',
      if (fix.hpa != null && fix.hpa! > 300 && fix.hpa! < 1100) 'hpa': double.parse(fix.hpa!.toStringAsFixed(2)),
    });
    // เน็ตหลุดนาน: ทิ้งรายงานเก่าสุด (ไม่ทิ้งระหว่างกำลังส่ง เพื่อไม่ให้ลบผิดรายการ)
    if (!_sending && _pending.length > maxPending) _pending.removeRange(0, _pending.length - maxPending);
  }

  /// ส่งที่ค้างอยู่ (ส่งไม่ได้ก็เก็บไว้ส่งรอบหน้า) คืนจำนวนที่ส่งสำเร็จ
  Future<int> flush() async {
    if (_sending || _pending.isEmpty) return 0;
    _sending = true;
    final batch = List<Map<String, Object>>.of(_pending);
    try {
      await api.send(batch);
      _pending.removeRange(0, batch.length);
      return batch.length;
    } catch (_) {
      return 0;
    } finally {
      _sending = false;
    }
  }
}
