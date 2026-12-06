// หาว่าสติ๊กเกอร์น่าจะอยู่ตรงไหน จากจุดที่โทรศัพท์เคยได้ยินสัญญาณ
//
// ทุกครั้งที่ได้ยินสัญญาณ แอปจดไว้ 1 จุด: ตำแหน่ง GPS ของโทรศัพท์ + ระยะที่ประมาณจาก RSSI
// - ได้ยินจากที่เดียว      → สติ๊กเกอร์อยู่ในวงกลมรอบจุดนั้น (รัศมี = ระยะ + ความคลาดของ GPS)
// - ได้ยินจากหลายที่      → หาจุดที่ "ห่างจากทุกจุดเท่ากับระยะที่วัดได้" มากที่สุด (trilateration)
//                           วงกลมจะเล็กลงเรื่อย ๆ เมื่อเดินวัดจากหลายมุม
// Bluetooth บอกได้แค่ระยะ ไม่บอกทิศ จึงต้องอาศัยหลายจุดช่วยกัน
//
// ไฟล์นี้ไม่ใช้ Flutter จึงทดสอบได้ด้วย dart ธรรมดา (ดู tool/test_locate.dart)

import 'dart:math';

/// ตำแหน่งของโทรศัพท์ (จาก GPS)
class PhoneFix {
  PhoneFix(this.lat, this.lon, this.acc, this.at, [this.hpa]);
  final double lat, lon;
  final double acc; // ความคลาดของ GPS (เมตร)
  final DateTime at;
  final double? hpa; // ความดันอากาศจากบารอมิเตอร์ (null = เครื่องนี้ไม่มีเซ็นเซอร์)
}

/// ได้ยินสติ๊กเกอร์ 1 ครั้ง: ตอนนั้นโทรศัพท์อยู่ที่ไหน และสติ๊กเกอร์ห่างประมาณกี่เมตร
class Sighting {
  Sighting(this.lat, this.lon, this.acc, this.dist, this.at);
  final double lat, lon;
  final double acc; // ความคลาดของ GPS (เมตร)
  final double dist; // ระยะจาก RSSI (เมตร)
  final DateTime at;

  List<num> toJson() => [lat, lon, acc, dist, at.millisecondsSinceEpoch];

  static Sighting fromJson(List j) => Sighting(
        (j[0] as num).toDouble(),
        (j[1] as num).toDouble(),
        (j[2] as num).toDouble(),
        (j[3] as num).toDouble(),
        DateTime.fromMillisecondsSinceEpoch((j[4] as num).toInt()),
      );
}

/// บริเวณที่สติ๊กเกอร์น่าจะอยู่ (วงกลม)
class Area {
  Area(this.lat, this.lon, this.radius, this.used);
  final double lat, lon;
  final double radius; // เมตร
  final int used; // ใช้กี่จุดคำนวณ
}

const double _earthR = 6371000.0;

/// ระยะทางบนพื้นโลกระหว่าง 2 พิกัด (เมตร)
double metersBetween(double lat1, double lon1, double lat2, double lon2) {
  final p1 = lat1 * pi / 180, p2 = lat2 * pi / 180;
  final dp = p2 - p1, dl = (lon2 - lon1) * pi / 180;
  final a = sin(dp / 2) * sin(dp / 2) + cos(p1) * cos(p2) * sin(dl / 2) * sin(dl / 2);
  return 2 * _earthR * atan2(sqrt(a), sqrt(1 - a));
}

double _median(List<double> v) {
  final s = [...v]..sort();
  return s[s.length ~/ 2];
}

/// ประมาณบริเวณจากจุดในช่วง [window] ล่าสุด (สติ๊กเกอร์อาจถูกย้าย จึงไม่ใช้จุดเก่าเกินไป)
Area? estimateArea(List<Sighting> all, {Duration window = const Duration(minutes: 15)}) {
  if (all.isEmpty) return null;
  final newest = all.map((s) => s.at).reduce((a, b) => a.isAfter(b) ? a : b);
  var pts = all.where((s) => newest.difference(s.at) <= window).toList();
  if (pts.length > 30) pts = pts.sublist(pts.length - 30);

  // แปลงเป็นพิกัดเมตรบนพื้นราบรอบจุดกลาง (ระยะไม่กี่ร้อยเมตร ถือว่าพื้นโลกแบน)
  final lat0 = pts.map((s) => s.lat).reduce((a, b) => a + b) / pts.length;
  final lon0 = pts.map((s) => s.lon).reduce((a, b) => a + b) / pts.length;
  final ky = _earthR * pi / 180;
  final kx = ky * cos(lat0 * pi / 180);
  final xs = [for (final s in pts) (s.lon - lon0) * kx];
  final ys = [for (final s in pts) (s.lat - lat0) * ky];
  // ระยะจาก RSSI คลาดเป็น % ของระยะ: จุดที่ใกล้สติ๊กเกอร์ให้น้ำหนักมากกว่า
  final ws = [for (final s in pts) 1 / pow(s.dist + s.acc + 1, 2)];
  final wSum = ws.reduce((a, b) => a + b);

  var cx = 0.0, cy = 0.0;
  for (var i = 0; i < pts.length; i++) {
    cx += ws[i] * xs[i];
    cy += ws[i] * ys[i];
  }
  cx /= wSum;
  cy /= wSum;

  final medR = _median([for (final s in pts) s.dist]);
  final medAcc = _median([for (final s in pts) s.acc]);
  var spread = 0.0;
  for (var i = 0; i < pts.length; i++) {
    spread = max(spread, sqrt(pow(xs[i] - cx, 2) + pow(ys[i] - cy, 2)));
  }

  Area disk(double x, double y) =>
      Area(lat0 + y / ky, lon0 + x / kx, max(3.0, medR + medAcc), pts.length);

  // ได้ยินจากที่เดียว (หรือเดินน้อยกว่าความคลาดของ GPS): บอกได้แค่ว่าอยู่ในวงรอบตัว
  if (pts.length < 3 || spread < max(max(5.0, 2 * medAcc), 0.3 * medR)) return disk(cx, cy);

  // Gauss-Newton: หาจุด p ที่ |p - จุดที่ได้ยิน| ใกล้กับระยะที่วัดได้ที่สุด
  var px = cx, py = cy;
  for (var iter = 0; iter < 100; iter++) {
    var a11 = 0.0, a12 = 0.0, a22 = 0.0, b1 = 0.0, b2 = 0.0;
    for (var i = 0; i < pts.length; i++) {
      final dx = px - xs[i], dy = py - ys[i];
      final d = max(sqrt(dx * dx + dy * dy), 1e-6);
      final res = d - pts[i].dist;
      final jx = dx / d, jy = dy / d;
      a11 += ws[i] * jx * jx;
      a12 += ws[i] * jx * jy;
      a22 += ws[i] * jy * jy;
      b1 += ws[i] * jx * res;
      b2 += ws[i] * jy * res;
    }
    final damp = 1e-3 * (a11 + a22) + 1e-12;
    a11 += damp;
    a22 += damp;
    final det = a11 * a22 - a12 * a12;
    if (det.abs() < 1e-18) break;
    final sx = (a22 * b1 - a12 * b2) / det, sy = (a11 * b2 - a12 * b1) / det;
    px -= sx;
    py -= sy;
    if (sx * sx + sy * sy < 1e-4) break;
  }

  // คำตอบหลุดไปไกลผิดปกติ: กลับไปใช้วงรอบตัวแทน
  final maxR = pts.map((s) => s.dist).reduce(max);
  if (sqrt(pow(px - cx, 2) + pow(py - cy, 2)) > maxR + spread) return disk(cx, cy);

  var err = 0.0;
  for (var i = 0; i < pts.length; i++) {
    final d = sqrt(pow(px - xs[i], 2) + pow(py - ys[i], 2));
    err += ws[i] * pow(d - pts[i].dist, 2);
  }
  final rms = sqrt(err / wSum);

  // เดินเป็นเส้นตรง (เช่น ตามถนน): บอกไม่ได้ว่าสติ๊กเกอร์อยู่ฝั่งซ้ายหรือขวาของเส้น
  // ให้วงกลมอยู่บนเส้นทางที่เดิน แล้วกว้างพอครอบทั้งสองฝั่ง
  var sxx = 0.0, syy = 0.0, sxy = 0.0;
  for (var i = 0; i < pts.length; i++) {
    sxx += ws[i] * pow(xs[i] - cx, 2);
    syy += ws[i] * pow(ys[i] - cy, 2);
    sxy += ws[i] * (xs[i] - cx) * (ys[i] - cy);
  }
  sxx /= wSum;
  syy /= wSum;
  sxy /= wSum;
  final tr = sxx + syy, gap = sqrt(pow(sxx - syy, 2) + 4 * sxy * sxy);
  final minorStd = sqrt(max(0.0, (tr - gap) / 2));
  if (minorStd < max(3.0, medAcc)) {
    final angle = 0.5 * atan2(2 * sxy, sxx - syy); // ทิศของเส้นทางที่เดิน
    final ux = cos(angle), uy = sin(angle);
    final along = (px - cx) * ux + (py - cy) * uy;
    final qx = cx + along * ux, qy = cy + along * uy;
    final side = sqrt(pow(px - qx, 2) + pow(py - qy, 2));
    return Area(lat0 + qy / ky, lon0 + qx / kx, max(3.0, side + rms + medAcc), pts.length);
  }

  final radius = (rms + medAcc).clamp(3.0, max(3.0, medR + medAcc)).toDouble();
  return Area(lat0 + py / ky, lon0 + px / kx, radius, pts.length);
}

/// ระดับซูมแผนที่ที่เห็นวงกลมรัศมี [radius] เมตรพอดีจอ
double zoomForRadius(double radius) {
  if (radius < 15) return 19;
  if (radius < 35) return 18;
  if (radius < 70) return 17;
  if (radius < 140) return 16;
  if (radius < 280) return 15;
  if (radius < 560) return 14;
  return 13;
}

/// "เมื่อสักครู่" / "5 นาทีก่อน" / "2 ชม. ก่อน" / "3 วันก่อน"
/// เวลาแบบ 15:42
String clockText(DateTime t) => '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

String agoText(DateTime t, [DateTime? now]) {
  final d = (now ?? DateTime.now()).difference(t);
  if (d.inSeconds < 60) return 'เมื่อสักครู่';
  if (d.inMinutes < 60) return '${d.inMinutes} นาทีก่อน';
  if (d.inHours < 24) return '${d.inHours} ชม. ก่อน';
  return '${d.inDays} วันก่อน';
}
