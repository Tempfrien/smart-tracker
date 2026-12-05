// ทดสอบ lib/locate.dart ด้วยการจำลอง: ซ่อนสติ๊กเกอร์ไว้ แล้วเดินวัดจากหลายจุด (ระยะมีความคลาดแบบ RSSI จริง)
// ใช้: dart run tool/test_locate.dart
import 'dart:io';
import 'dart:math';

import 'package:smart_tracker/locate.dart';

const lat0 = 13.7563, lon0 = 100.5018; // กรุงเทพฯ
final rnd = Random(42);
const ky = 6371000.0 * pi / 180;
final kx = ky * cos(lat0 * pi / 180);

double gauss() => sqrt(-2 * log(rnd.nextDouble() + 1e-12)) * cos(2 * pi * rnd.nextDouble());

/// จุดที่โทรศัพท์อยู่ (x,y เมตร) → Sighting ที่มีความคลาด GPS และความคลาดระยะแบบ log-normal
Sighting sight(double x, double y, double tx, double ty, DateTime at, {double gps = 5, double sigma = 0.25}) {
  final trueD = sqrt(pow(x - tx, 2) + pow(y - ty, 2));
  final d = max(0.3, trueD * exp(sigma * gauss()));
  final gx = x + gps * 0.5 * gauss(), gy = y + gps * 0.5 * gauss();
  return Sighting(lat0 + gy / ky, lon0 + gx / kx, gps, d, at);
}

double errM(Area a, double tx, double ty) =>
    metersBetween(a.lat, a.lon, lat0 + ty / ky, lon0 + tx / kx);

void check(bool ok, String what) {
  if (!ok) {
    stderr.writeln('ไม่ผ่าน: $what');
    exit(1);
  }
  print('✓ $what');
}

void main() {
  final t0 = DateTime(2026, 12, 5, 12);
  check(metersBetween(13.0, 100.0, 13.0, 100.001).round() == 108, 'คำนวณระยะบนพื้นโลก');
  check(estimateArea([]) == null, 'ไม่มีจุด = ไม่มีบริเวณ');

  // 1) ยืนอยู่ที่เดียว สติ๊กเกอร์ห่าง 8 ม.: ได้วงรอบตัว ครอบสติ๊กเกอร์
  final still = [for (var i = 0; i < 10; i++) sight(0, 0, 8, 0, t0.add(Duration(seconds: 5 * i)))];
  final a1 = estimateArea(still)!;
  check(errM(a1, 0, 0) < 6 && a1.radius > 8 && a1.radius < 20, 'ยืนที่เดียว: วงรอบตัว รัศมี ${a1.radius.toStringAsFixed(1)} ม.');

  // 2) Monte Carlo: เดินเป็นวงรอบบริเวณ 4–8 จุด สติ๊กเกอร์อยู่ที่สุ่ม
  var inside = 0, n = 300;
  final errs = <double>[], radii = <double>[];
  for (var k = 0; k < n; k++) {
    final tx = (rnd.nextDouble() - 0.5) * 40, ty = (rnd.nextDouble() - 0.5) * 40;
    final m = 4 + rnd.nextInt(5);
    final pts = <Sighting>[];
    for (var i = 0; i < m; i++) {
      final ang = 2 * pi * i / m, r = 15 + rnd.nextDouble() * 15;
      pts.add(sight(r * cos(ang), r * sin(ang), tx, ty, t0.add(Duration(seconds: 20 * i))));
    }
    final a = estimateArea(pts)!;
    final e = errM(a, tx, ty);
    errs.add(e);
    radii.add(a.radius);
    if (e <= a.radius) inside++;
  }
  errs.sort();
  radii.sort();
  final cover = inside / n;
  print('   เดินรอบ: คลาดเฉลี่ยกลาง ${errs[n ~/ 2].toStringAsFixed(1)} ม. · รัศมีกลาง ${radii[n ~/ 2].toStringAsFixed(1)} ม. · วงครอบสติ๊กเกอร์ ${(cover * 100).round()}%');
  check(errs[n ~/ 2] < 8, 'เดินรอบหลายจุด: หาตำแหน่งได้ใกล้ (กลาง ${errs[n ~/ 2].toStringAsFixed(1)} ม.)');
  check(cover >= 0.75, 'วงสีแดงครอบสติ๊กเกอร์จริงส่วนใหญ่ (${(cover * 100).round()}%)');

  // 3) เดินตรงไปตามถนน สติ๊กเกอร์อยู่ในบ้านข้างทาง (ห่าง 12 ม.): บอกฝั่งไม่ได้ วงต้องกว้างพอครอบ
  var inside3 = 0;
  for (var k = 0; k < 100; k++) {
    final pts = [for (var i = 0; i < 8; i++) sight(-28.0 + 8 * i, 0, 3, 12, t0.add(Duration(seconds: 10 * i)))];
    final a = estimateArea(pts)!;
    if (errM(a, 3, 12) <= a.radius) inside3++;
  }
  check(inside3 >= 70, 'เดินตามถนน: วงครอบบ้านข้างทาง $inside3% ของครั้ง');

  // 4) จุดเก่าเกิน 15 นาทีไม่นับ (สติ๊กเกอร์อาจถูกย้าย)
  final old = [sight(500, 500, 500, 505, t0), ...still.map((s) => Sighting(s.lat, s.lon, s.acc, s.dist, s.at.add(const Duration(hours: 1))))];
  final a4 = estimateArea(old)!;
  check(errM(a4, 0, 0) < 6 && a4.used == still.length, 'ไม่ใช้จุดที่เก่าเกินไป');

  check(agoText(t0, t0.add(const Duration(minutes: 5))) == '5 นาทีก่อน', 'ข้อความเวลา');
  print('ตัวหาตำแหน่งผ่านทุกกรณี ✓');
}
