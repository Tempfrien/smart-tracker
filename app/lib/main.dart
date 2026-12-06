// Smart Tracker — แอปต้นแบบ v2 (Flutter: Android + iOS)
//
// ระดับสิทธิ์
//   Owner    : คนแรกที่สแกน QR บนสติ๊กเกอร์ (TRK1:) ทำได้ทุกอย่าง
//   Operator : Owner เชิญด้วย QR (TRKO:) ส่งเสียง ตั้งค่า เปลี่ยนกุญแจติดตาม
//   Member   : ได้ QR (TRKM:) จาก Owner/Operator ดูตำแหน่งได้อย่างเดียว
//
// โปรโตคอลต้องตรงกับ firmware/src/main.c

import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:pointycastle/export.dart' show AESEngine, KeyParameter;
import 'package:qr_flutter/qr_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_update.dart';
import 'theme.dart';
import 'floors.dart';
import 'locate.dart';
import 'map_page.dart';
import 'network.dart';

// ===================== โปรโตคอล =====================
const int kCompanyId = 0xFFFF;
const String kSvcData16 = '0000fff0-0000-1000-8000-00805f9b34fb';
const int kMagicAdv = 0xA7, kMagicCall = 0xA8, kMagicAdmin = 0xA9;
const int kRotPeriod = 86400;
const int kUnsynced = 0xFFFFFFFF;
const int kMaxAdmins = 4, kTagLen = 6, kNoSlot = 0xFF;
final Guid kSvc = Guid('7a1e0001-5a17-4e2b-9c3d-1f2e3d4c5b6a');
final Guid kNonceChr = Guid('7a1e0002-5a17-4e2b-9c3d-1f2e3d4c5b6a');
final Guid kCmdChr = Guid('7a1e0003-5a17-4e2b-9c3d-1f2e3d4c5b6a');
final Guid kRespChr = Guid('7a1e0004-5a17-4e2b-9c3d-1f2e3d4c5b6a');

const int cmdFind = 1, cmdSetTime = 2, cmdSetMode = 3, cmdRotate = 4, cmdSetFixed = 5;
const int cmdDfuEnable = 6, cmdClaim = 7, cmdAddOperator = 8, cmdRemoveAdmin = 9;
const int cmdTransferOwner = 10, cmdLeave = 11, cmdRekey = 12, cmdWhoami = 13;
const int cmdGetTrackKey = 14;

const int roleNone = 0, roleOwner = 1, roleOperator = 2;

// ช่องทางไปโค้ด Android (MainActivity.kt) สำหรับให้โทรศัพท์ส่งสัญญาณเรียกสติ๊กเกอร์
const _updChannel = MethodChannel('smart_tracker/update');
const _locChannel = MethodChannel('smart_tracker/location');
const _lostChannel = MethodChannel('smart_tracker/lost');

Uint8List aes128(Uint8List key, Uint8List block) {
  final e = AESEngine()..init(true, KeyParameter(key));
  final out = Uint8List(16);
  e.processBlock(block, 0, out, 0);
  return out;
}

Uint8List derive(Uint8List key, int label) => aes128(key, block16([label]));
List<int> be32(int v) => [(v >> 24) & 0xFF, (v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF];
Uint8List block16(List<int> head) => Uint8List(16)..setAll(0, head);
Uint8List xor16(List<int> a, List<int> b) =>
    Uint8List.fromList(List.generate(16, (i) => a[i] ^ b[i]));

Uint8List hexToBytes(String h) {
  final s = h.replaceAll(RegExp(r'[^0-9a-fA-F]'), '');
  return Uint8List.fromList(
      List.generate(s.length ~/ 2, (i) => int.parse(s.substring(i * 2, i * 2 + 2), radix: 16)));
}

String bytesToHex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
Uint8List randomKey() => Uint8List.fromList(List.generate(16, (_) => Random.secure().nextInt(256)));

bool listEq(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

int nowUnix() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

String roleName(String r) => switch (r) {
      'owner' => 'Owner',
      'operator' => 'Operator',
      'member' => 'Member',
      _ => 'ยังไม่มีเจ้าของ',
    };

// ===================== ข้อมูลสติ๊กเกอร์ =====================
class Tag {
  Tag({
    required this.id,
    required this.name,
    required this.role,
    this.trackKeyHex = '',
    this.seedHex,
    this.adminKeyHex,
    this.slot = kNoSlot,
    List<int>? slotRoles,
    Map<int, String>? opNames,
    Map<int, String>? opKeys,
    this.rotOffset = 0,
    this.fixed = false,
    this.fixedEpoch = kUnsynced,
    this.stealth = false,
    this.txAt1m = -59,
    this.emoji = '',
    this.lostSince,
    this.foundLat,
    this.foundLon,
    this.foundAt,
    this.foundBy = '',
  })  : slotRoles = slotRoles ?? List.filled(kMaxAdmins, 0),
        opNames = opNames ?? {},
        opKeys = opKeys ?? {};

  final String id; // ไอดีภายในแอป ไม่เปลี่ยนแม้เปลี่ยนกุญแจ
  String name;
  String role; // unclaimed | owner | operator | member
  String trackKeyHex; // กุญแจติดตาม (Member ใช้)
  String? seedHex; // seed บนสติ๊กเกอร์ (ใช้ตอนอ้างสิทธิ์)
  String? adminKeyHex; // กุญแจส่วนตัวของ Owner/Operator
  int slot;
  List<int> slotRoles; // บทบาทของแต่ละช่อง (อัปเดตจากชิป)
  Map<int, String> opNames; // Owner ตั้งชื่อ Operator
  Map<int, String> opKeys; // Owner เก็บไว้แสดง QR เชิญซ้ำ
  int rotOffset;
  bool fixed;
  int fixedEpoch;
  bool stealth;
  double txAt1m;
  String emoji; // อีโมจิที่เลือกเอง ('' = เดาจากชื่อ)
  // โหมดของหาย: กดแจ้งหายไว้ → เดินเข้าระยะเมื่อไหร่ แจ้งเตือน + ปักหมุดจุดที่เจอ
  DateTime? lostSince;
  double? foundLat, foundLon;
  DateTime? foundAt;
  String foundBy; // me = มือถือเราเจอเอง, net = มือถือคนอื่นในเครือข่ายเจอ

  bool get isLost => lostSince != null;

  String get icon => emoji.isNotEmpty ? emoji : guessEmoji(name);

  bool get isAdmin => role == 'owner' || role == 'operator';
  bool get isOwner => role == 'owner';

  Set<int> _epochs() {
    final s = <int>{kUnsynced};
    if (fixed) {
      s.add(fixedEpoch);
    } else {
      final e = nowUnix() ~/ kRotPeriod;
      s.addAll([e - 1, e, e + 1]);
    }
    return s;
  }

  Uint8List _block(int epoch, int off) => block16([...be32(epoch), ...be32(off)]);

  /// รหัสหมุนเวียนที่สติ๊กเกอร์อาจใช้ในช่วง [days] วันที่ผ่านมา (ใช้ถามเครือข่ายช่วยหา)
  List<Uint8List> recentIds({int days = 3}) {
    if (trackKeyHex.isEmpty) return [];
    final kId = derive(hexToBytes(trackKeyHex), 0x01);
    final e = nowUnix() ~/ kRotPeriod;
    final epochs = <int>{kUnsynced, if (fixed) fixedEpoch, e + 1, for (var d = 0; d < days; d++) e - d};
    return [
      for (final ep in epochs)
        for (final off in [rotOffset, rotOffset + 1]) aes128(kId, _block(ep, off)),
    ];
  }

  /// จับคู่รหัสหลัก [A7][ver][id16] ด้วยกุญแจติดตาม
  int? matchTrack(List<int> id) {
    if (trackKeyHex.isEmpty) return null;
    final kId = derive(hexToBytes(trackKeyHex), 0x01);
    for (final off in [rotOffset, rotOffset + 1]) {
      for (final e in _epochs()) {
        if (listEq(aes128(kId, _block(e, off)), id)) return off;
      }
    }
    return null;
  }

  /// จับคู่ป้ายของ admin ใน scan response [A9][tag6 x4]
  int? matchAdmin(List<int> svc) {
    if (!isAdmin || adminKeyHex == null || slot >= kMaxAdmins) return null;
    final start = 1 + slot * kTagLen;
    if (svc.length < start + kTagLen) return null;
    final want = svc.sublist(start, start + kTagLen);
    final k = derive(hexToBytes(adminKeyHex!), 0x01);
    for (final off in [rotOffset, rotOffset + 1]) {
      for (final e in _epochs()) {
        if (listEq(aes128(k, _block(e, off)).sublist(0, kTagLen), want)) return off;
      }
    }
    return null;
  }

  Uint8List callPayload() {
    final kCall = derive(hexToBytes(trackKeyHex), 0x03);
    final a = aes128(kCall, block16(be32(nowUnix() ~/ 60))).sublist(0, 8);
    final b = aes128(kCall, block16(be32(kUnsynced))).sublist(0, 8);
    return Uint8List.fromList([kMagicCall, ...a, ...b]);
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'role': role,
        'tk': trackKeyHex,
        'seed': seedHex,
        'ak': adminKeyHex,
        'slot': slot,
        'sr': slotRoles,
        'on': opNames.map((k, v) => MapEntry('$k', v)),
        'ok': opKeys.map((k, v) => MapEntry('$k', v)),
        'off': rotOffset,
        'fixed': fixed,
        'fe': fixedEpoch,
        'stealth': stealth,
        'tx': txAt1m,
        'em': emoji,
        if (lostSince != null) 'lost': lostSince!.millisecondsSinceEpoch,
        if (foundAt != null) 'fp': [foundLat, foundLon, foundAt!.millisecondsSinceEpoch, foundBy],
      };

  factory Tag.fromJson(Map<String, dynamic> j) => Tag(
        id: j['id'],
        name: j['name'],
        role: j['role'],
        trackKeyHex: j['tk'] ?? '',
        seedHex: j['seed'],
        adminKeyHex: j['ak'],
        slot: j['slot'] ?? kNoSlot,
        slotRoles: (j['sr'] as List?)?.cast<int>(),
        opNames: (j['on'] as Map?)?.map((k, v) => MapEntry(int.parse(k), v as String)),
        opKeys: (j['ok'] as Map?)?.map((k, v) => MapEntry(int.parse(k), v as String)),
        rotOffset: j['off'] ?? 0,
        fixed: j['fixed'] ?? false,
        fixedEpoch: j['fe'] ?? kUnsynced,
        stealth: j['stealth'] ?? false,
        txAt1m: (j['tx'] ?? -59).toDouble(),
        emoji: j['em'] ?? '',
        lostSince: j['lost'] == null ? null : DateTime.fromMillisecondsSinceEpoch(j['lost']),
        foundLat: (j['fp'] as List?)?[0]?.toDouble(),
        foundLon: (j['fp'] as List?)?[1]?.toDouble(),
        foundAt: j['fp'] == null ? null : DateTime.fromMillisecondsSinceEpoch((j['fp'] as List)[2]),
        foundBy: (j['fp'] as List?)?[3] ?? '',
      );
}

/// ปัดตัวเลขให้เหมาะกับความแม่นจริงของ RSSI (ไม่โชว์ทศนิยมที่แกว่ง)
String fmtDist(double d) {
  if (d < 1) return '< 1 ม.';
  if (d < 5) return '${(d * 2).round() / 2} ม.';
  if (d < 20) return '${d.round()} ม.';
  return '${(d / 5).round() * 5} ม.';
}

class Seen {
  Seen(this.device, this.rssi, this.at, [this.connectable = true]) {
    recent.add(rssi);
  }
  final List<double> recent = [];

  /// กรองสัญญาณแกว่ง: มัธยฐาน 15 ค่าล่าสุด (ตัดค่ากระโดด) แล้วเฉลี่ยแบบนุ่ม
  void add(int v) {
    recent.add(v.toDouble());
    if (recent.length > 15) recent.removeAt(0);
    final sorted = [...recent]..sort();
    final med = sorted[sorted.length ~/ 2];
    rssi = rssi * 0.85 + med * 0.15;
  }
  BluetoothDevice device;
  bool connectable;
  double rssi;
  DateTime at;
}

class Cmd {
  Cmd(this.code, [this.args = const [], this.payload]);
  final int code;
  final List<int> args;
  final Uint8List? payload;
}

double estDistance(double rssi, double tx, {double n = 2.5}) =>
    pow(10, (tx - rssi) / (10 * n)).toDouble();

// ===================== ที่เก็บข้อมูล + สแกน + ส่งคำสั่ง =====================
class TrackerModel extends ChangeNotifier {
  final List<Tag> tags = [];
  final Map<String, Seen> seen = {};
  final Set<String> _syncing = {};
  StreamSubscription<List<ScanResult>>? _sub;
  bool _paused = false;

  // ---------- แผนที่: จดว่าได้ยินสติ๊กเกอร์ที่ไหน ----------
  final Map<String, List<Sighting>> sightings = {}; // tag.id → จุดที่ได้ยิน (เก่า → ใหม่)
  PhoneFix? phone; // ตำแหน่งล่าสุดของโทรศัพท์
  String? locationProblem; // null = ใช้ตำแหน่งได้
  Timer? _locTimer, _saveTimer;

  // ---------- เครือข่ายช่วยหา ----------
  bool helpNetwork = true; // ช่วยรายงานสติ๊กเกอร์ของคนอื่นที่ได้ยิน (ปิดได้ในเมนู)
  final Reporter? _reporter = networkConfigured ? Reporter(ServerApi.fromConfig()) : null;
  Timer? _flushTimer;
  final Map<String, List<Sighting>> netSightings = {}; // tag.id → รายงานจากเครือข่าย (เก่า → ใหม่)
  final Map<String, DateTime> _netFetched = {};
  String? netError;
  // บอกชั้น: รายงานล่าสุดที่มีความดันอากาศ และพิกัดนั้นเป็นอาคาร (เช็กกับ OpenStreetMap)
  final Map<String, NetReport> netFloorRef = {};
  final BuildingCheck _buildings = BuildingCheck();

  // ---------- โหมดของหาย ----------
  final Map<String, DateTime> _lostNotified = {}; // กันแจ้งเตือนซ้ำถี่ (ชิ้นละ 10 นาที)
  Timer? _lostNetTimer;
  String? openTagRequest; // แตะการแจ้งเตือน → เปิดแผนที่ของชิ้นนี้
  String? lostProblem; // ทำงานเบื้องหลังไม่ได้ (เช่น ยังไม่อนุญาตตำแหน่ง)
  String alertMode = 'voice'; // แบบแจ้งเตือนตอนเจอ: voice | sound | vibrate | beep | silent

  Future<void> setAlertMode(String m) async {
    alertMode = m;
    final p = await SharedPreferences.getInstance();
    await p.setString('alertMode', m);
    notifyListeners();
  }

  /// ลองแจ้งเตือนแบบที่เลือก
  Future<void> testAlert() async {
    try {
      await _lostChannel.invokeMethod('askNotify');
      await _lostChannel.invokeMethod('notify', {
        'id': 99,
        'title': 'ทดสอบแจ้งเตือน 🔔',
        'body': 'พบ🎒 กระเป๋าของคุณอยู่ในบริเวณนี้ (ตัวอย่าง)',
        'tag': '',
        'mode': alertMode,
        'speak': 'พบกระเป๋าของคุณอยู่ในบริเวณนี้',
      });
    } catch (_) {}
  }

  List<Tag> get lostTags => [for (final t in tags) if (t.isLost) t];

  /// กด "แจ้งของหาย" / "เจอแล้ว"
  Future<void> setLost(Tag t, bool lost) async {
    if (lost) {
      t.lostSince = DateTime.now();
      t.foundAt = t.foundLat = t.foundLon = null;
      t.foundBy = '';
      final s = seen[t.id];
      if (s != null && DateTime.now().difference(s.at).inSeconds < 30) {
        _lostNotified[t.id] = DateTime.now(); // อยู่ใกล้ ๆ อยู่แล้ว: ไม่ต้องเตือนทันที
      } else {
        _lostNotified.remove(t.id);
      }
      try {
        await _lostChannel.invokeMethod('askNotify'); // Android 13+ ต้องขออนุญาตแจ้งเตือน
      } catch (_) {}
    } else {
      t.lostSince = null;
      _lostNotified.remove(t.id);
    }
    await save();
    await syncLostWatch();
  }

  /// เปิด/ปิดการทำงานเบื้องหลังตามว่ามีของหายอยู่ไหม
  Future<void> syncLostWatch() async {
    final lost = lostTags;
    try {
      await _lostChannel.invokeMethod('watch', {
        'on': lost.isNotEmpty,
        'text': 'กำลังตามหา: ${lost.map((t) => t.name).join(', ')}',
      });
      lostProblem = null;
    } on PlatformException catch (e) {
      lostProblem = 'ตามหาเบื้องหลังไม่ได้ (${e.message}) แอปจะเตือนเฉพาะตอนเปิดไว้';
    } on MissingPluginException {
      // เครื่องที่ไม่ใช่ Android
    }
    if (lost.isEmpty) {
      _lostNetTimer?.cancel();
      _lostNetTimer = null;
    } else {
      _lostNetTimer ??= Timer.periodic(const Duration(minutes: 2), (_) {
        for (final t in lostTags) {
          fetchNetwork(t);
        }
      });
      for (final t in lost) {
        fetchNetwork(t);
      }
    }
    notifyListeners();
  }

  /// แตะการแจ้งเตือนตอนแอปปิดอยู่: ถามว่าให้เปิดชิ้นไหน
  Future<void> takeOpenTag() async {
    _lostChannel.setMethodCallHandler((call) async {
      if (call.method == 'openTag') {
        openTagRequest = call.arguments as String?;
        notifyListeners();
      }
    });
    try {
      final id = await _lostChannel.invokeMethod<String>('takeOpenTag');
      if (id != null) {
        openTagRequest = id;
        notifyListeners();
      }
    } catch (_) {}
  }

  void _setFound(Tag t, double lat, double lon, DateTime at, String by) {
    final old = t.foundAt;
    // เพิ่งปักไว้ที่เดิม: ไม่ต้องบันทึกซ้ำทุกครั้งที่ได้ยิน
    if (old != null &&
        at.difference(old).inSeconds < 30 &&
        metersBetween(t.foundLat!, t.foundLon!, lat, lon) < 3) {
      return;
    }
    t.foundLat = lat;
    t.foundLon = lon;
    t.foundAt = at;
    t.foundBy = by;
    save();
  }

  /// ได้ยินของที่แจ้งหายไว้: ปักหมุดตรงที่เราอยู่ + แจ้งเตือน
  void _onLostSeen(Tag t, Seen s) {
    final now = DateTime.now();
    final p = phone;
    if (p != null && now.difference(p.at).inSeconds <= 60) _setFound(t, p.lat, p.lon, now, 'me');
    final last = _lostNotified[t.id];
    if (last != null && now.difference(last).inMinutes < 10) return;
    _lostNotified[t.id] = now;
    _notify(t, 'เจอของที่หายแล้ว 🎉',
        'พบ${t.icon} ${t.name}ของคุณอยู่ในบริเวณนี้ (ห่างประมาณ ${fmtDist(estDistance(s.rssi, t.txAt1m))}) แตะเพื่อดูหมุดบนแผนที่',
        'พบ${t.name}ของคุณอยู่ในบริเวณนี้');
  }

  Future<void> _notify(Tag t, String title, String body, String speak) async {
    try {
      await _lostChannel.invokeMethod('notify', {
        'id': 100 + (t.id.hashCode & 0xffff),
        'title': title,
        'body': body,
        'tag': t.id,
        'mode': alertMode,
        'speak': speak,
      });
    } catch (_) {}
  }

  Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString('tags2');
    if (raw != null) {
      tags.addAll((jsonDecode(raw) as List).map((e) => Tag.fromJson(e)));
    }
    helpNetwork = p.getBool('helpNetwork') ?? true;
    alertMode = p.getString('alertMode') ?? 'voice';
    final rawS = p.getString('sightings1');
    if (rawS != null) {
      try {
        (jsonDecode(rawS) as Map<String, dynamic>).forEach((id, list) {
          sightings[id] = [for (final e in list as List) Sighting.fromJson(e as List)];
        });
      } catch (_) {
        // ข้อมูลเสีย: เริ่มจดใหม่
      }
    }
    notifyListeners();
  }

  /// เริ่มรับตำแหน่ง GPS (ครั้งแรก Android จะถามขออนุญาต)
  Future<void> startLocation() async {
    try {
      await _locChannel.invokeMethod('start');
      locationProblem = null;
    } on PlatformException catch (e) {
      locationProblem = e.code == 'PERMISSION'
          ? 'ยังไม่ได้อนุญาตตำแหน่ง (ถ้าไม่มีหน้าต่างถาม ให้เปิดที่ ตั้งค่า → แอป → Smart Tracker → สิทธิ์)'
          : (e.message ?? e.code);
    } on MissingPluginException {
      locationProblem = 'อุปกรณ์นี้ยังไม่รองรับแผนที่';
      return;
    }
    _locTimer ??= Timer.periodic(const Duration(seconds: 3), (_) => _pollLocation());
    await _pollLocation();
  }

  Future<void> _pollLocation() async {
    try {
      final m = await _locChannel.invokeMapMethod<String, dynamic>('last');
      if (m == null) return;
      phone = PhoneFix(
        (m['lat'] as num).toDouble(),
        (m['lon'] as num).toDouble(),
        (m['acc'] as num).toDouble(),
        DateTime.now().subtract(Duration(milliseconds: (m['age'] as num).toInt())),
        (m['hpa'] as num?)?.toDouble(),
      );
      locationProblem = null;
      if (!_paused) notifyListeners();
    } catch (_) {
      // ยังไม่มีตำแหน่ง: ลองใหม่รอบหน้า
    }
  }

  /// ได้ยินสติ๊กเกอร์: จดตำแหน่งโทรศัพท์ + ระยะ ไว้วาดบนแผนที่
  void _recordSighting(Tag t, Seen s) {
    final p = phone;
    final now = DateTime.now();
    if (p == null || now.difference(p.at).inSeconds > 20 || p.acc > 100) return; // GPS เก่า/ไม่แม่น
    final list = sightings.putIfAbsent(t.id, () => []);
    final point = Sighting(p.lat, p.lon, p.acc, estDistance(s.rssi, t.txAt1m), now);
    if (list.isNotEmpty) {
      final last = list.last;
      if (now.difference(last.at).inSeconds < 5 && metersBetween(last.lat, last.lon, p.lat, p.lon) < 3) {
        list[list.length - 1] = point; // ยังอยู่ที่เดิม: อัปเดตจุดล่าสุดแทนการเพิ่ม
        _saveSightingsSoon();
        return;
      }
    }
    list.add(point);
    if (list.length > 60) list.removeAt(0);
    _saveSightingsSoon();
  }

  void _saveSightingsSoon() {
    _saveTimer ??= Timer(const Duration(seconds: 10), () async {
      _saveTimer = null;
      final p = await SharedPreferences.getInstance();
      await p.setString(
        'sightings1',
        jsonEncode(sightings.map((id, list) => MapEntry(id, [for (final x in list) x.toJson()]))),
      );
    });
  }

  Future<void> setHelpNetwork(bool v) async {
    helpNetwork = v;
    final p = await SharedPreferences.getInstance();
    await p.setBool('helpNetwork', v);
    notifyListeners();
  }

  /// ได้ยินสติ๊กเกอร์ตัวไหนก็ตาม: ใส่คิวรายงานขึ้นเครือข่าย (ไม่รู้ว่าเป็นของใคร)
  void _report(List<int> rid, int rssi) {
    final p = phone, rep = _reporter;
    if (!helpNetwork || p == null || rep == null) return;
    rep.heard(rid, rssi, p, DateTime.now());
  }

  /// ถามเครือข่ายว่ามีใครได้ยินสติ๊กเกอร์ของเราที่ไหนบ้าง (ไม่ถามถี่เกินนาทีละครั้ง)
  Future<void> fetchNetwork(Tag t, {bool force = false}) async {
    if (!networkConfigured) return;
    final last = _netFetched[t.id];
    if (!force && last != null && DateTime.now().difference(last).inSeconds < 60) return;
    _netFetched[t.id] = DateTime.now();
    try {
      final hashes = [for (final id in t.recentIds()) ridHash(id)];
      final got = await ServerApi.fromConfig().find(hashes);
      netSightings[t.id] = [for (final r in got.reversed) r.toSighting()];
      netError = null;
      // ของที่แจ้งหาย: มีมือถือคนอื่นได้ยินหลังจากกดแจ้งหาย → ปักหมุด + แจ้งเตือน
      final lostAt = t.lostSince;
      if (lostAt != null && got.isNotEmpty) {
        final r = got.first; // ใหม่สุด
        final old = t.foundAt;
        // เผื่อ 2 นาที: รายงานที่ได้ยินก่อนกดแจ้งหายแต่ส่งขึ้นเซิร์ฟเวอร์ช้า ไม่นับ
        if (r.at.isAfter(lostAt.add(const Duration(minutes: 2))) && (old == null || r.at.isAfter(old))) {
          _setFound(t, r.lat, r.lon, r.at, 'net');
          final key = 'net:${t.id}';
          final last = _lostNotified[key];
          if (last == null || DateTime.now().difference(last).inMinutes >= 10) {
            _lostNotified[key] = DateTime.now();
            _notify(t, 'มีคนช่วยเจอของของคุณ 📡',
                '${t.icon} ${t.name}ของคุณอยู่ในบริเวณที่ปักหมุดไว้ (เมื่อ ${agoText(r.at)}) แตะเพื่อดูแผนที่',
                'มีคนช่วยเจอ${t.name}ของคุณ ดูหมุดในแผนที่ได้เลย');
          }
        }
      }
      // รายงานใหม่สุดที่มีความดัน (ไม่เกิน 20 นาที) → เช็กว่าตรงนั้นเป็นตึกไหม
      NetReport? ref;
      for (final r in got) {
        if (r.hpa != null && DateTime.now().difference(r.at).inMinutes < 20) {
          ref = r;
          break;
        }
      }
      final inBuilding = ref == null ? null : await _buildings.isBuilding(ref.lat, ref.lon);
      if (ref != null && inBuilding == true) {
        netFloorRef[t.id] = ref;
      } else {
        netFloorRef.remove(t.id); // ไม่มีตึก / เช็กไม่ได้ (ไม่มีเน็ต) = ไม่บอกชั้น
      }
    } catch (e) {
      netError = '$e';
      netFloorRef.remove(t.id); // ไม่มีเน็ต = ไม่บอกชั้น
    }
    notifyListeners();
  }

  void clearSightings(Tag t) {
    sightings.remove(t.id);
    _saveSightingsSoon();
    notifyListeners();
  }

  // หมายเหตุ: ของจริงควรเก็บกุญแจใน flutter_secure_storage
  Future<void> save() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('tags2', jsonEncode(tags.map((t) => t.toJson()).toList()));
    notifyListeners();
  }

  Future<void> startScan() async {
    await FlutterBluePlus.adapterState.where((s) => s == BluetoothAdapterState.on).first;
    _sub ??= FlutterBluePlus.onScanResults.listen(_onResults);
    _flushTimer ??= Timer.periodic(const Duration(seconds: 30), (_) => _reporter?.flush());
    // เปิดแอปอยู่: สแกนไม่กรอง ได้ยินทุกสัญญาณต่อเนื่อง (ระยะอัปเดตตลอด)
    // แอปอยู่เบื้องหลัง + มีของหาย: ต้องใช้ตัวกรอง ไม่งั้น Android หยุดสแกนตอนปิดจอ
    //   แต่ตัวกรองทำให้มือถือหลายรุ่นส่งผลชิ้นเดิมแค่ครั้งแรก จึงเริ่มสแกนใหม่ทุก 2 นาที (ดู setBackground)
    _scanFiltered = _background && lostTags.isNotEmpty;
    await FlutterBluePlus.startScan(
      withMsd: _scanFiltered ? [MsdFilter(kCompanyId)] : [],
      withServiceData: _scanFiltered ? [ServiceDataFilter(Guid(kSvcData16))] : [],
      continuousUpdates: true,
      androidScanMode: AndroidScanMode.lowLatency,
    );
  }

  bool _background = false, _scanFiltered = false;
  Timer? _bgRestart;
  final Map<String, DateTime> _lastAdv = {}; // เวลาสัญญาณล่าสุดของแต่ละอุปกรณ์ (กันนับผลเก่าซ้ำ)

  /// แอปไปเบื้องหลัง / กลับมาหน้าจอ
  Future<void> setBackground(bool bg) async {
    if (bg == _background) return;
    _background = bg;
    _bgRestart?.cancel();
    _bgRestart = null;
    final want = bg && lostTags.isNotEmpty;
    if (want != _scanFiltered && !_paused) await _restartScan();
    if (want) {
      _bgRestart = Timer.periodic(const Duration(minutes: 2), (_) {
        if (!_paused) _restartScan();
      });
    }
  }

  Future<void> _restartScan() async {
    try {
      await FlutterBluePlus.stopScan();
      await startScan();
    } catch (_) {}
  }

  void _onResults(List<ScanResult> results) {
    var changed = false;
    for (final r in results) {
      // รายการผลสแกนสะสมของเก่าไว้ด้วย: ข้ามผลที่เคยนับแล้ว ไม่งั้นของที่หลุดระยะไปแล้วจะดูเหมือนยังได้ยินอยู่
      final dev = r.device.remoteId.str;
      final prev = _lastAdv[dev];
      if (prev != null && !r.timeStamp.isAfter(prev)) continue;
      _lastAdv[dev] = r.timeStamp;
      final ad = r.advertisementData;
      final m = ad.manufacturerData[kCompanyId];
      final id = (m != null && m.length >= 18 && m[0] == kMagicAdv) ? m.sublist(2, 18) : null;
      List<int>? svc;
      for (final e in ad.serviceData.entries) {
        if (e.key.str128.toLowerCase() == kSvcData16 && e.value.isNotEmpty && e.value[0] == kMagicAdmin) {
          svc = e.value;
        }
      }
      if (id == null && svc == null) continue;

      var mine = false;
      for (final t in tags) {
        final off = (id != null ? t.matchTrack(id) : null) ?? (svc != null ? t.matchAdmin(svc) : null);
        if (off == null) continue;
        mine = true;
        if (off != t.rotOffset) {
          t.rotOffset = off;
          save();
        }
        final s = seen[t.id];
        if (s == null) {
          seen[t.id] = Seen(r.device, r.rssi.toDouble(), r.timeStamp, r.advertisementData.connectable);
        } else {
          s.device = r.device;
          s.connectable = r.advertisementData.connectable;
          s.add(r.rssi);
          s.at = r.timeStamp;
        }
        _recordSighting(t, seen[t.id]!);
        if (t.isLost) _onLostSeen(t, seen[t.id]!);
        changed = true;
        // Operator ที่เพิ่งได้รับเชิญยังไม่มีกุญแจติดตาม: ขอจากชิปอัตโนมัติ
        if (t.isAdmin && t.trackKeyHex.isEmpty && !_syncing.contains(t.id)) {
          _syncing.add(t.id);
          exec(t, []).whenComplete(() => _syncing.remove(t.id)).ignore();
        }
      }
      // ช่วยหาเฉพาะของคนอื่น: ของเราเองไม่ต้องส่ง (ไม่งั้นแอปจะนึกว่า "มีคนช่วยเจอ")
      if (id != null && !mine) _report(id, r.rssi);
    }
    if (changed && !_paused) notifyListeners();
  }

  Future<BluetoothDevice?> _findGattDevice() async {
    final found = Completer<BluetoothDevice?>();
    final sub = FlutterBluePlus.onScanResults.listen((rs) {
      for (final r in rs) {
        if (r.advertisementData.serviceUuids.contains(kSvc) && !found.isCompleted) {
          found.complete(r.device);
        }
      }
    });
    await FlutterBluePlus.startScan(withServices: [kSvc], timeout: const Duration(seconds: 8));
    final d = await found.future.timeout(const Duration(seconds: 8), onTimeout: () => null);
    await sub.cancel();
    await FlutterBluePlus.stopScan();
    return d;
  }

  /// ส่งคำสั่งไปที่ชิป
  /// - claim: ใช้ seed บนสติ๊กเกอร์อ้างสิทธิ์ (ช่อง 0xFF)
  /// - sync : ต่อท้ายด้วยการถามบทบาทและกุญแจติดตามล่าสุด
  Future<void> exec(Tag t, List<Cmd> cmds, {bool claim = false, bool sync = true}) async {
    final s = seen[t.id];
    if (s == null) throw 'ยังไม่พบสัญญาณสติ๊กเกอร์ ลองเข้าใกล้ขึ้น';

    late final Uint8List kMac, kEnc;
    late final int slot;
    if (claim) {
      final seed = hexToBytes(t.seedHex!);
      kMac = derive(seed, 0x04);
      kEnc = derive(seed, 0x06);
      slot = kNoSlot;
    } else {
      if (!t.isAdmin) throw 'Member สั่งงานสติ๊กเกอร์ไม่ได้';
      final ak = hexToBytes(t.adminKeyHex!);
      kMac = derive(ak, 0x02);
      kEnc = derive(ak, 0x05);
      slot = t.slot;
    }
    final all = <Cmd>[
      if (!claim) Cmd(cmdSetTime, be32(nowUnix())),
      ...cmds,
      if (!claim && sync) Cmd(cmdWhoami),
      if (!claim && sync) Cmd(cmdGetTrackKey),
    ];

    _paused = true;
    await FlutterBluePlus.stopScan();
    // สติ๊กเกอร์จริงเชื่อมต่อได้ตรง ๆ ส่วนคอมพิวเตอร์จำลองส่ง GATT แยกอีกสัญญาณ ต้องหาเพิ่ม
    final dev = s.connectable ? s.device : (await _findGattDevice() ?? s.device);
    try {
      await dev.connect(timeout: const Duration(seconds: 10));
      final svc = (await dev.discoverServices()).firstWhere((x) => x.uuid == kSvc);
      BluetoothCharacteristic chr(Guid g) => svc.characteristics.firstWhere((c) => c.uuid == g);
      final nChr = chr(kNonceChr), cChr = chr(kCmdChr), rChr = chr(kRespChr);

      for (final c in all) {
        final nonce = Uint8List.fromList(await nChr.read());
        final m = block16([c.code, slot, ...c.args]);
        final penc = xor16(c.payload ?? Uint8List(16), aes128(kEnc, nonce));
        final mac = aes128(kMac, xor16(aes128(kMac, xor16(nonce, m)), penc));
        await cChr.write([...m, ...penc, ...mac]);

        if (c.code == cmdWhoami || c.code == cmdGetTrackKey) {
          final n2 = Uint8List.fromList(nonce)..[0] ^= 0x80;
          final plain = xor16(await rChr.read(), aes128(kEnc, n2));
          if (c.code == cmdWhoami) {
            t.role = plain[0] == roleOwner ? 'owner' : 'operator';
            t.slotRoles = plain.sublist(2, 2 + kMaxAdmins);
          } else {
            final hex = bytesToHex(plain);
            if (hex != t.trackKeyHex) {
              t.trackKeyHex = hex;
              t.rotOffset = 0;
            }
          }
        } else {
          await Future.delayed(const Duration(milliseconds: 250)); // ให้ชิปทำคำสั่งเสร็จก่อน
        }
      }
      await save();
    } finally {
      await dev.disconnect();
      _paused = false;
      await startScan();
    }
  }
}

final model = TrackerModel();

// ===================== UI =====================
void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const TrackerApp());
}

class TrackerApp extends StatelessWidget {
  const TrackerApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Smart Tracker',
        theme: cuteTheme,
        home: const HomePage(),
      );
}

void toast(BuildContext context, String m) {
  if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
}

/// อัปเดตแอป: ถามยืนยัน → ดาวน์โหลด .apk จาก GitHub → ให้ Android ติดตั้ง (ผู้ใช้กด "ติดตั้ง" อีกครั้ง)
Future<void> runAppUpdate(BuildContext context, AppUpdate u) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (c) => AlertDialog(
      title: Text('อัปเดตเป็น build ${u.build}'),
      content: Text('ตอนนี้ใช้ build $kBuild · ไฟล์ ${u.sizeText}\n\n'
          'โหลดเสร็จแล้ว Android จะถามให้กด "ติดตั้ง" อีกครั้ง '
          'ข้อมูลสติ๊กเกอร์ในแอปไม่หาย'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('ไว้ทีหลัง')),
        FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('อัปเดต')),
      ],
    ),
  );
  if (ok != true || !context.mounted) return;

  try {
    final allowed = await _updChannel.invokeMethod<bool>('canInstall') ?? false;
    if (!allowed) {
      if (context.mounted) {
        toast(context, 'เปิด "อนุญาตจากแหล่งนี้" ให้ Smart Tracker แล้วกลับมากดอัปเดตอีกครั้ง');
      }
      await _updChannel.invokeMethod('openInstallSettings');
      return;
    }
  } on MissingPluginException {
    if (context.mounted) toast(context, 'อัปเดตในแอปทำได้เฉพาะ Android');
    return;
  }
  if (!context.mounted) return;

  final progress = ValueNotifier<double?>(null);
  final nav = Navigator.of(context);
  var open = true;
  void closeDialog() {
    if (open) {
      open = false;
      nav.pop();
    }
  }

  unawaited(showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (c) => PopScope(
      canPop: false,
      child: AlertDialog(
        title: const Text('กำลังดาวน์โหลด…'),
        content: ValueListenableBuilder<double?>(
          valueListenable: progress,
          builder: (_, v, __) => Column(mainAxisSize: MainAxisSize.min, children: [
            LinearProgressIndicator(value: v),
            const SizedBox(height: 10),
            Text(v == null ? 'กำลังเชื่อมต่อ…' : '${(v * 100).toStringAsFixed(0)}%'),
          ]),
        ),
      ),
    ),
  ).whenComplete(() => open = false));

  try {
    final dir = await _updChannel.invokeMethod<String>('cacheDir');
    final file = io.File('$dir/update.apk');
    await downloadTo(u.url, file, (done, total) => progress.value = total > 0 ? done / total : null);
    closeDialog();
    await _updChannel.invokeMethod('install', {'path': file.path});
  } catch (e) {
    closeDialog();
    if (context.mounted) {
      toast(context, 'อัปเดตไม่สำเร็จ: ${e is PlatformException ? e.message : e}');
    }
  }
}

Future<void> showQr(BuildContext context, String title, String data, String warning) =>
    showDialog(
      context: context,
      builder: (_) => AlertDialog(
        title: Text(title),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          SizedBox(width: 220, height: 220, child: QrImageView(data: data)),
          const SizedBox(height: 12),
          Text(warning, style: const TextStyle(fontSize: 13)),
        ]),
        actions: [
          TextButton(
            onPressed: () => Clipboard.setData(ClipboardData(text: data)),
            child: const Text('คัดลอก'),
          ),
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('ปิด')),
        ],
      ),
    );

// ---------- เลือกแบบแจ้งเตือนตอนเจอของที่หาย ----------
const kAlertModes = [
  ('voice', '🗣️ ตรื้ด + เสียงพูด', 'ตรื้ด แล้วพูดว่า "พบ(ชื่อของ)ของคุณอยู่ในบริเวณนี้"'),
  ('sound', '🔔 เสียงแจ้งเตือน', 'ใช้เสียงแจ้งเตือนปกติของมือถือ'),
  ('vibrate', '📳 สั่นอย่างเดียว', 'ไม่มีเสียง เหมาะกับในห้องเรียน'),
  ('beep', '🎵 ตี๊ดๆ', 'เสียงตี๊ดๆ 6 ครั้ง ได้ยินชัด'),
  ('silent', '🔕 ขึ้นข้อความอย่างเดียว', 'ไม่มีเสียง ไม่สั่น'),
];

String alertModeName(String m) => kAlertModes.firstWhere((e) => e.$1 == m, orElse: () => kAlertModes.first).$2;

Future<void> showAlertModeDialog(BuildContext context) => showDialog(
      context: context,
      builder: (c) => ListenableBuilder(
        listenable: model,
        builder: (c, _) => AlertDialog(
          title: const Text('แจ้งเตือนตอนเจอของที่หาย'),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            for (final (id, name, desc) in kAlertModes)
              RadioListTile<String>(
                value: id,
                groupValue: model.alertMode,
                onChanged: (v) => model.setAlertMode(v!),
                title: Text(name),
                subtitle: Text(desc),
                contentPadding: EdgeInsets.zero,
              ),
          ]),
          actions: [
            TextButton(onPressed: model.testAlert, child: const Text('ลองฟัง')),
            FilledButton(onPressed: () => Navigator.pop(c), child: const Text('เสร็จ')),
          ],
        ),
      ),
    );

class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  AppUpdate? _update; // มีเวอร์ชันใหม่กว่าที่ใช้อยู่

  @override
  void initState() {
    super.initState();
    // ขอสิทธิ์ Bluetooth ก่อน แล้วค่อยขอตำแหน่ง (Android ถามได้ทีละเรื่อง)
    model.addListener(_maybeOpenTag);
    WidgetsBinding.instance.addObserver(this);
    model.load().then((_) {
      model.takeOpenTag(); // เปิดแอปจากการแจ้งเตือน "เจอของที่หาย"
      model.syncLostWatch();
      return model.startScan().whenComplete(model.startLocation);
    });
    if (kBuild > 0) _checkUpdate(silent: true); // แอปจาก GitHub: เช็กอัปเดตตอนเปิด
  }

  @override
  void dispose() {
    model.removeListener(_maybeOpenTag);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) model.setBackground(true);
    if (state == AppLifecycleState.resumed) model.setBackground(false);
  }

  /// แตะการแจ้งเตือน → เปิดแผนที่ของชิ้นนั้น (เห็นหมุดจุดที่เจอ)
  void _maybeOpenTag() {
    final id = model.openTagRequest;
    if (id == null || !mounted) return;
    model.openTagRequest = null;
    final i = model.tags.indexWhere((t) => t.id == id);
    if (i < 0) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.push(context, MaterialPageRoute(builder: (_) => MapPage(tag: model.tags[i])));
    });
  }

  Future<void> _checkUpdate({bool silent = false}) async {
    try {
      final u = await fetchLatest();
      if (!mounted) return;
      setState(() => _update = (u != null && u.isNewer) ? u : null);
      if (silent) return;
      if (_update != null) {
        await runAppUpdate(context, _update!);
      } else {
        toast(context, 'ใช้เวอร์ชันล่าสุดแล้ว (build $kBuild)');
      }
    } catch (e) {
      if (!silent && mounted) toast(context, 'เช็กอัปเดตไม่ได้: $e');
    }
  }

  /// ระยะตอนนี้ (null = ไม่ได้ยินใน 30 วินาที)
  double? _dist(Tag t) {
    final s = model.seen[t.id];
    if (s == null || DateTime.now().difference(s.at).inSeconds > 30) return null;
    return estDistance(s.rssi, t.txAt1m);
  }

  String _sub(Tag t) {
    final s = model.seen[t.id];
    final role = roleName(t.role);
    if (s == null) {
      final last = model.sightings[t.id];
      return last != null && last.isNotEmpty ? '$role · เจอ ${agoText(last.last.at)}' : '$role · ยังไม่เคยเจอ';
    }
    final ago = DateTime.now().difference(s.at).inSeconds;
    return ago <= 30 ? '$role · เจอเมื่อกี้' : '$role · เจอ ${agoText(s.at)}';
  }

  Widget _tagCard(Tag t) {
    final d = _dist(t);
    final kind = d == null ? Near.lost : (d < 5 ? Near.near : Near.mid);
    final bars = d == null ? 0 : (d < 3 ? 3 : (d < 12 ? 2 : 1));
    var chip = d == null ? 'หลุดสัญญาณ' : (kind == Near.near ? '${fmtDist(d)} 💚' : fmtDist(d));
    var chipKind = kind;
    if (t.isLost) {
      chip = d == null ? '🆘 กำลังตามหา' : '🎉 เจอแล้ว ${fmtDist(d)}';
      chipKind = d == null ? Near.lost : Near.near;
    }
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: InkWell(
        borderRadius: BorderRadius.circular(24),
        onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => TagPage(tag: t))),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Row(children: [
            EmojiAvatar(t.icon, tint: tintFor(t.id)),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(t.name,
                    style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: kInk),
                    overflow: TextOverflow.ellipsis),
                Text(_sub(t), style: const TextStyle(fontSize: 13, color: kInkSoft)),
                const SizedBox(height: 4),
                SignalBars(bars),
              ]),
            ),
            DistChip(chip, chipKind),
          ]),
        ),
      ),
    );
  }

  Widget _header(BuildContext context) => Container(
        decoration: const BoxDecoration(
          gradient: kHeaderGradient,
          borderRadius: BorderRadius.vertical(bottom: Radius.circular(30)),
        ),
        padding: EdgeInsets.fromLTRB(20, MediaQuery.of(context).padding.top + 12, 12, 16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            const Expanded(
              child: Text('ของของฉัน 🧸',
                  style: TextStyle(fontSize: 26, fontWeight: FontWeight.w800, color: kInk)),
            ),
            _roundIcon(
              Badge(isLabelVisible: _update != null, child: const Icon(Icons.system_update, color: kInk)),
              kBuild > 0 ? 'อัปเดตแอป (ตอนนี้ build $kBuild)' : 'อัปเดตแอป',
              () => _update != null ? runAppUpdate(context, _update!) : _checkUpdate(),
            ),
            Container(
              margin: const EdgeInsets.only(left: 6),
              decoration: BoxDecoration(color: Colors.white54, borderRadius: BorderRadius.circular(14)),
              child: PopupMenuButton<String>(
                icon: const Icon(Icons.more_horiz, color: kInk),
                onSelected: (v) {
                  if (v == 'help') model.setHelpNetwork(!model.helpNetwork);
                  if (v == 'alert') showAlertModeDialog(context);
                },
                itemBuilder: (_) => [
                  PopupMenuItem(value: 'alert', child: Text('แจ้งเตือนเจอของ: ${alertModeName(model.alertMode)}')),
                  if (networkConfigured)
                    CheckedPopupMenuItem(
                      value: 'help',
                      checked: model.helpNetwork,
                      child: const Text('ช่วยหาสติ๊กเกอร์ของคนอื่น'),
                    ),
                ],
              ),
            ),
          ]),
          const Text('สวัสดี! วันนี้ของอยู่ครบไหมนะ ✨', style: TextStyle(fontSize: 14, color: Color(0xFF6D5F9A))),
          const SizedBox(height: 12),
          Row(children: [
            StatPill('${model.tags.length}', 'สติ๊กเกอร์'),
            const SizedBox(width: 10),
            StatPill('${model.tags.where((t) => _dist(t) != null).length}', 'อยู่ใกล้ ๆ'),
            const SizedBox(width: 10),
            StatPill(networkConfigured && model.helpNetwork ? '📡' : '💤',
                networkConfigured && model.helpNetwork ? 'ช่วยหาอยู่' : 'ไม่ได้ช่วยหา'),
          ]),
        ]),
      );

  Widget _roundIcon(Widget icon, String tip, VoidCallback onTap) => Container(
        decoration: BoxDecoration(color: Colors.white54, borderRadius: BorderRadius.circular(14)),
        child: IconButton(tooltip: tip, icon: icon, onPressed: onTap),
      );

  @override
  Widget build(BuildContext context) => Scaffold(
        body: ListenableBuilder(
          listenable: model,
          builder: (context, _) => ListView(padding: EdgeInsets.zero, children: [
            _header(context),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 100),
              child: Column(children: [
                if (_update != null)
                  Card(
                    margin: const EdgeInsets.only(bottom: 12),
                    color: const Color(0xFFFFF1D1),
                    child: ListTile(
                      leading: const Text('🎁', style: TextStyle(fontSize: 26)),
                      title: Text('มีแอปเวอร์ชันใหม่ (build ${_update!.build})'),
                      subtitle: Text('ตอนนี้ build $kBuild · แตะเพื่ออัปเดต'),
                      onTap: () => runAppUpdate(context, _update!),
                    ),
                  ),
                for (final t in model.tags) _tagCard(t),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(22),
                    border: Border.all(color: const Color(0xFFE3D7F5), width: 2),
                  ),
                  child: Text(
                      model.tags.isEmpty ? 'ยังไม่มีสติ๊กเกอร์เลย แตะ ＋ เพื่อเพิ่มอันแรก 🐣' : 'แตะ ＋ เพื่อเพิ่มสติ๊กเกอร์ใหม่ 🐣',
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: Color(0xFFB0A3D0), fontSize: 13)),
                ),
              ]),
            ),
          ]),
        ),
        floatingActionButton: GradientFab(
          label: 'เพิ่ม',
          onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const AddTagPage())),
        ),
      );
}

// ---------- เพิ่มสติ๊กเกอร์ (รองรับ QR 3 แบบ) ----------
class AddTagPage extends StatefulWidget {
  const AddTagPage({super.key});
  @override
  State<AddTagPage> createState() => _AddTagPageState();
}

class _AddTagPageState extends State<AddTagPage> {
  final _name = TextEditingController(text: 'กระเป๋า');
  final _code = TextEditingController();
  String _emoji = ''; // '' = เดาจากชื่อ

  Future<void> _scanQr() async {
    final v = await Navigator.push<String>(
        context, MaterialPageRoute(builder: (_) => const QrPage()));
    if (v != null) _code.text = v;
  }

  Future<void> _add() async {
    final code = _code.text.trim();
    final parts = code.split(':');
    final id = bytesToHex(randomKey());
    final name = _name.text.trim();
    Tag? t;
    if (parts.length == 2 && parts[0] == 'TRK1' && hexToBytes(parts[1]).length == 16) {
      // QR บนสติ๊กเกอร์: ยังไม่มีเจ้าของ ต้องกดอ้างสิทธิ์ในหน้าถัดไป
      t = Tag(id: id, name: name, role: 'unclaimed', seedHex: parts[1], trackKeyHex: parts[1]);
    } else if (parts.length == 2 && parts[0] == 'TRKM' && hexToBytes(parts[1]).length == 16) {
      t = Tag(id: id, name: name, role: 'member', trackKeyHex: parts[1]);
    } else if (parts.length == 3 && parts[0] == 'TRKO' && hexToBytes(parts[2]).length == 16) {
      t = Tag(id: id, name: name, role: 'operator', slot: int.parse(parts[1]), adminKeyHex: parts[2]);
    }
    if (t == null) {
      toast(context, 'รหัสไม่ถูกต้อง');
      return;
    }
    t.emoji = _emoji;
    model.tags.add(t);
    await model.save();
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: cuteAppBar(title: const Text('เพิ่มสติ๊กเกอร์')),
        body: ListView(padding: const EdgeInsets.all(16), children: [
          TextField(
            controller: _name,
            decoration: const InputDecoration(labelText: 'ชื่อ'),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 12),
          const Text('เลือกไอคอน', style: TextStyle(color: kInkSoft)),
          const SizedBox(height: 6),
          EmojiPicker(
            value: _emoji.isEmpty ? guessEmoji(_name.text) : _emoji,
            onChanged: (e) => setState(() => _emoji = e),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _code,
            decoration: const InputDecoration(labelText: 'รหัส (TRK1 / TRKM / TRKO)'),
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            onPressed: _scanQr,
            icon: const Icon(Icons.qr_code_scanner),
            label: const Text('สแกน QR'),
          ),
          const SizedBox(height: 8),
          const Text(
            'QR ใต้แผ่นลอก = เป็น Owner · QR จาก Owner = เป็น Operator · QR แชร์ = เป็น Member',
            style: TextStyle(fontSize: 13),
          ),
          const SizedBox(height: 24),
          FilledButton(onPressed: _add, child: const Text('บันทึก')),
        ]),
      );
}

class QrPage extends StatefulWidget {
  const QrPage({super.key});
  @override
  State<QrPage> createState() => _QrPageState();
}

class _QrPageState extends State<QrPage> {
  bool _done = false;

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: cuteAppBar(title: const Text('สแกน QR')),
        body: MobileScanner(onDetect: (capture) {
          final v = capture.barcodes.firstOrNull?.rawValue;
          if (!_done && v != null && v.startsWith('TRK')) {
            _done = true;
            Navigator.pop(context, v);
          }
        }),
      );
}

// ---------- หน้าสติ๊กเกอร์ ----------
class TagPage extends StatefulWidget {
  const TagPage({super.key, required this.tag});
  final Tag tag;
  @override
  State<TagPage> createState() => _TagPageState();
}

class _TagPageState extends State<TagPage> {
  bool _busy = false;
  double? _lastD;

  Tag get t => widget.tag;

  Future<bool> _run(String label, Future<void> Function() f) async {
    setState(() => _busy = true);
    try {
      await f();
      toast(context, '$label สำเร็จ');
      return true;
    } catch (e) {
      toast(context, '$label ไม่สำเร็จ: $e');
      return false;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _confirm(String title, String body) async =>
      await showDialog<bool>(
        context: context,
        builder: (_) => AlertDialog(
          title: Text(title),
          content: Text(body),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('ยกเลิก')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('ยืนยัน')),
          ],
        ),
      ) ??
      false;

  // อ้างสิทธิ์เป็น Owner แล้วเปลี่ยนกุญแจติดตามทันที (QR บนสติ๊กเกอร์จะใช้ติดตามไม่ได้อีก)
  Future<void> _claim() => _run('อ้างสิทธิ์', () async {
        final ownerKey = randomKey();
        try {
          await model.exec(t, [Cmd(cmdClaim, [], ownerKey)], claim: true);
        } catch (_) {
          throw 'สติ๊กเกอร์นี้มีเจ้าของแล้ว';
        }
        t
          ..role = 'owner'
          ..slot = 0
          ..adminKeyHex = bytesToHex(ownerKey);
        await model.save();
        await Future.delayed(const Duration(milliseconds: 500));
        await model.exec(t, [Cmd(cmdRekey, [], randomKey())]);
      });

  Future<void> _rekey() async {
    if (!await _confirm('เปลี่ยนกุญแจติดตาม',
        'Member ทุกคนจะติดตามไม่ได้จนกว่าจะได้ QR ใหม่ ส่วน Owner และ Operator ใช้ต่อได้ตามปกติ')) {
      return;
    }
    if (await _run('เปลี่ยนกุญแจ', () => model.exec(t, [Cmd(cmdRekey, [], randomKey())])) &&
        mounted) {
      _shareMember();
    }
  }

  Future<void> _leave() async {
    final last = t.isOwner && !t.slotRoles.contains(roleOperator);
    final body = !t.isAdmin
        ? 'ลบสติ๊กเกอร์นี้ออกจากแอป'
        : last
            ? 'ไม่มี Operator เหลืออยู่ สติ๊กเกอร์จะรีเซ็ตกลับไปใช้ QR บนสติ๊กเกอร์ และทุกคนหมดสิทธิ์'
            : t.isOwner
                ? 'Operator ที่ถูกแต่งตั้งก่อนสุดจะเป็น Owner แทน และคุณจะยุ่งกับสติ๊กเกอร์นี้ไม่ได้อีก'
                : 'คุณจะยุ่งกับสติ๊กเกอร์นี้ไม่ได้อีก';
    if (!await _confirm('ถอนสิทธิ์ตัวเอง', body)) return;
    if (t.isAdmin && !await _run('ถอนสิทธิ์', () => model.exec(t, [Cmd(cmdLeave)], sync: false))) {
      return;
    }
    model.tags.remove(t);
    model.seen.remove(t.id);
    model.clearSightings(t);
    await model.save();
    if (mounted) Navigator.pop(context);
  }

  Future<void> _edit() async {
    final name = TextEditingController(text: t.name);
    var emoji = t.icon;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, set) => AlertDialog(
          title: const Text('แก้ชื่อ / ไอคอน'),
          content: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              TextField(controller: name, decoration: const InputDecoration(labelText: 'ชื่อ')),
              const SizedBox(height: 12),
              EmojiPicker(value: emoji, onChanged: (e) => set(() => emoji = e)),
            ]),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('ยกเลิก')),
            FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('บันทึก')),
          ],
        ),
      ),
    );
    if (ok != true) return;
    setState(() {
      if (name.text.trim().isNotEmpty) t.name = name.text.trim();
      t.emoji = emoji;
    });
    await model.save();
  }

  Future<void> _markLost() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text('แจ้ง${t.name}หาย?'),
        content: const Text('แอปจะตามหาอยู่เบื้องหลังแม้ปิดจอ เมื่อเดินเข้าระยะจะแจ้งเตือนและปักหมุดจุดที่เจอบนแผนที่\n\n'
            'อย่าปัดปิดแอปทิ้งจากหน้าแอปล่าสุด และกดอนุญาตการแจ้งเตือนเมื่อถูกถาม'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('ยกเลิก')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('แจ้งหาย')),
        ],
      ),
    );
    if (ok != true) return;
    await model.setLost(t, true);
    if (mounted) toast(context, 'เปิดโหมดของหายแล้ว 🆘');
  }

  String _cuteHint(double? d, String trend) {
    if (d == null) return 'ยังไม่ได้ยินสัญญาณ ลองเดินไปรอบ ๆ นะ 🔍';
    if (d < 2) return 'ใกล้มากแล้ว! มองรอบ ๆ ตัวเลย 👀';
    if (trend == 'ใกล้ขึ้น') return 'อุ่นขึ้นแล้ว เดินทางนี้ต่อเลย 🔥';
    if (trend == 'ไกลออก') return 'เย็นลง ลองเดินกลับทางเดิมนะ ❄️';
    return d < 10 ? 'อยู่แถวนี้แหละ ค่อย ๆ หานะ 🧐' : 'ได้ยินแล้ว แต่ยังอยู่ไกลหน่อย 🚶';
  }

  void _shareMember() => showQr(context, 'เชิญเป็น Member', 'TRKM:${t.trackKeyHex}',
      'คนที่สแกนจะดูตำแหน่งได้อย่างเดียว ถ้าจะยกเลิกสิทธิ์ ให้กด "เปลี่ยนกุญแจติดตาม"');

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: cuteAppBar(
          title: Text('${t.icon} ${t.name}'),
          actions: [
            IconButton(tooltip: 'แก้ชื่อ / ไอคอน', icon: const Icon(Icons.edit_outlined), onPressed: _edit),
          ],
        ),
        body: ListenableBuilder(
          listenable: model,
          builder: (context, _) {
            final s = model.seen[t.id];
            final fresh = s != null && DateTime.now().difference(s.at).inSeconds < 15;
            final d = fresh ? estDistance(s.rssi, t.txAt1m) : null;
            var hint = '';
            if (d != null && _lastD != null) {
              hint = d < _lastD! - 0.3 ? 'ใกล้ขึ้น' : (d > _lastD! + 0.3 ? 'ไกลออก' : '');
            }
            if (d != null) _lastD = d;
            final off = _busy;
            final last = model.sightings[t.id];
            return ListView(padding: const EdgeInsets.fromLTRB(20, 20, 20, 32), children: [
              if (t.isLost)
                Card(
                  color: const Color(0xFFFFE0E6),
                  margin: const EdgeInsets.only(bottom: 16),
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text('🆘 โหมดของหาย · ตั้งแต่ ${clockText(t.lostSince!)}',
                          style: const TextStyle(fontWeight: FontWeight.w700, color: Color(0xFFC0476A))),
                      const SizedBox(height: 4),
                      Text(
                          t.foundAt == null
                              ? 'ยังไม่เจอ แอปตามหาอยู่เบื้องหลัง เดินผ่านเมื่อไหร่จะแจ้งเตือนทันที'
                              : '📌 เจอล่าสุด ${clockText(t.foundAt!)} ${t.foundBy == 'net' ? '(มีคนในเครือข่ายช่วยเจอ)' : '(มือถือคุณเจอเอง)'} ดูหมุดได้ในแผนที่',
                          style: const TextStyle(color: kInk)),
                      TextButton.icon(
                        onPressed: () => showAlertModeDialog(context),
                        icon: const Icon(Icons.notifications_active_outlined, size: 18),
                        label: Text('แจ้งเตือนแบบ: ${alertModeName(model.alertMode)}'),
                        style: TextButton.styleFrom(padding: EdgeInsets.zero, visualDensity: VisualDensity.compact),
                      ),
                      if (model.lostProblem != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(model.lostProblem!, style: const TextStyle(fontSize: 12, color: kInkSoft)),
                        ),
                    ]),
                  ),
                ),
              Center(child: RingBadge(t.icon, active: d != null)),
              const SizedBox(height: 10),
              Text(d == null ? '—' : fmtDist(d),
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 44, fontWeight: FontWeight.w800, color: kInk)),
              Text(_cuteHint(d, hint),
                  textAlign: TextAlign.center, style: const TextStyle(fontSize: 15, color: kInkSoft)),
              Text('${roleName(t.role)}${s == null ? '' : ' · RSSI ${s.rssi.toStringAsFixed(0)} dBm'}',
                  textAlign: TextAlign.center, style: const TextStyle(fontSize: 12, color: Color(0xFFC0B6DC))),
              const SizedBox(height: 14),
              WarmBar(warmth(d)),
              const SizedBox(height: 18),
              GridView.count(
                crossAxisCount: 2,
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                mainAxisSpacing: 12,
                crossAxisSpacing: 12,
                childAspectRatio: 1.3,
                children: [
                  t.isLost
                      ? PastelButton('✅', 'เจอแล้ว\nปิดโหมดของหาย',
                          color: const Color(0xFFDFF6EA), onTap: () => model.setLost(t, false))
                      : PastelButton('🆘', 'แจ้งของหาย', color: const Color(0xFFFFE0E6), onTap: _markLost),
                  if (t.isAdmin)
                    PastelButton('🔔', 'ส่งเสียง + กะพริบ',
                        color: const Color(0xFFFFE3EF),
                        onTap: off ? null : () => _run('สั่งส่งเสียง', () => model.exec(t, [Cmd(cmdFind)]))),
                  PastelButton('🗺️', last != null && last.isNotEmpty ? 'ดูบนแผนที่\n(${agoText(last.last.at)})' : 'ดูบนแผนที่',
                      color: const Color(0xFFE6E0FF),
                      onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => MapPage(tag: t)))),
                  PastelButton('📏', 'ปรับเทียบระยะ\n(วางห่าง 1 ม.)',
                      color: const Color(0xFFDFF6EA),
                      onTap: s == null
                          ? null
                          : () {
                              t.txAt1m = s.rssi;
                              model.save();
                              toast(context, 'ปรับเทียบแล้ว');
                            }),
                  if (t.isAdmin)
                    PastelButton('💌', 'เชิญ Member',
                        color: const Color(0xFFFFF1D1), onTap: t.trackKeyHex.isEmpty ? null : _shareMember),
                ],
              ),
              const SizedBox(height: 12),
              if (t.role == 'unclaimed') ...[
                FilledButton.icon(
                  onPressed: off ? null : _claim,
                  icon: const Icon(Icons.verified_user),
                  label: const Text('อ้างสิทธิ์เป็น Owner'),
                ),
                const Text('คนแรกที่อ้างสิทธิ์จะเป็น Owner คนเดียว', textAlign: TextAlign.center),
              ],
              if (t.isAdmin) ...[
                ListTile(
                  leading: const Icon(Icons.key),
                  title: const Text('เปลี่ยนกุญแจติดตาม'),
                  subtitle: const Text('ยกเลิกสิทธิ์ Member ทุกคน'),
                  onTap: off ? null : _rekey,
                ),
                if (t.isOwner)
                  ListTile(
                    leading: const Icon(Icons.admin_panel_settings),
                    title: const Text('จัดการ Operator'),
                    onTap: () => Navigator.push(
                        context, MaterialPageRoute(builder: (_) => OperatorsPage(tag: t))),
                  ),
              ],
              ListTile(
                leading: const Icon(Icons.logout, color: Colors.red),
                title: Text(t.isAdmin ? 'ถอนสิทธิ์ตัวเอง' : 'ลบออกจากแอป',
                    style: const TextStyle(color: Colors.red)),
                onTap: off ? null : _leave,
              ),
            ]);
          },
        ),
      );
}

// ---------- Owner จัดการ Operator ----------
class OperatorsPage extends StatefulWidget {
  const OperatorsPage({super.key, required this.tag});
  final Tag tag;
  @override
  State<OperatorsPage> createState() => _OperatorsPageState();
}

class _OperatorsPageState extends State<OperatorsPage> {
  bool _busy = false;
  Tag get t => widget.tag;

  Future<void> _run(String label, Future<void> Function() f) async {
    setState(() => _busy = true);
    try {
      await f();
      toast(context, '$label สำเร็จ');
    } catch (e) {
      toast(context, '$label ไม่สำเร็จ: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _showInvite(int slot) => showQr(context, 'เชิญ ${t.opNames[slot] ?? 'Operator'}',
      'TRKO:$slot:${t.opKeys[slot]}',
      'ให้ Operator สแกนต่อหน้าเท่านั้น ห้ามส่งรูปนี้ผ่านแชท');

  Future<void> _add() async {
    final free = List.generate(kMaxAdmins, (i) => i).where((i) => t.slotRoles[i] == roleNone);
    if (free.isEmpty) {
      toast(context, 'ช่อง Operator เต็มแล้ว (สูงสุด ${kMaxAdmins - 1} คน)');
      return;
    }
    final nameCtl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('เพิ่ม Operator'),
        content: TextField(controller: nameCtl, decoration: const InputDecoration(labelText: 'ชื่อ')),
        actions: [
          FilledButton(onPressed: () => Navigator.pop(context, nameCtl.text), child: const Text('ถัดไป')),
        ],
      ),
    );
    if (name == null || name.isEmpty) return;
    final slot = free.first;
    final key = randomKey();
    await _run('เพิ่ม Operator', () async {
      await model.exec(t, [Cmd(cmdAddOperator, [slot], key)]);
      t.opNames[slot] = name;
      t.opKeys[slot] = bytesToHex(key);
      await model.save();
    });
    if (t.slotRoles[slot] == roleOperator && mounted) _showInvite(slot);
  }

  Future<void> _remove(int slot) => _run('ถอดสิทธิ์', () async {
        // คนที่ถูกถอดยังรู้กุญแจติดตามเดิม จึงเปลี่ยนกุญแจทันที
        await model.exec(t, [Cmd(cmdRemoveAdmin, [slot]), Cmd(cmdRekey, [], randomKey())]);
        t.opNames.remove(slot);
        t.opKeys.remove(slot);
        await model.save();
      });

  Future<void> _transfer(int slot) => _run('โอน Owner', () async {
        await model.exec(t, [Cmd(cmdTransferOwner, [slot])]);
        if (mounted) Navigator.pop(context);
      });

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: cuteAppBar(title: const Text('จัดการ Operator')),
        body: ListenableBuilder(
          listenable: model,
          builder: (context, _) => ListView(padding: const EdgeInsets.all(16), children: [
            if (!t.slotRoles.contains(roleOperator))
              const Card(
                child: Padding(
                  padding: EdgeInsets.all(16),
                  child: Text('แนะนำให้มี Operator สำรองอย่างน้อย 1 คน '
                      'ถ้ามือถือหายจะยังมีคนดูแลสติ๊กเกอร์ต่อได้'),
                ),
              ),
            for (var i = 0; i < kMaxAdmins; i++)
              if (t.slotRoles[i] != roleNone)
                ListTile(
                  leading: Icon(t.slotRoles[i] == roleOwner ? Icons.star : Icons.person),
                  title: Text(i == t.slot
                      ? 'คุณ (Owner)'
                      : '${t.opNames[i] ?? 'ไม่ทราบชื่อ'} (Operator ช่อง $i)'),
                  trailing: i == t.slot || _busy
                      ? null
                      : PopupMenuButton<String>(
                          onSelected: (v) {
                            if (v == 'qr') {
                              _showInvite(i);
                            } else if (v == 'owner') {
                              _transfer(i);
                            } else {
                              _remove(i);
                            }
                          },
                          itemBuilder: (_) => [
                            if (t.opKeys[i] != null)
                              const PopupMenuItem(value: 'qr', child: Text('แสดง QR เชิญ')),
                            const PopupMenuItem(value: 'owner', child: Text('โอนสิทธิ์ Owner ให้')),
                            const PopupMenuItem(value: 'remove', child: Text('ถอดสิทธิ์')),
                          ],
                        ),
                ),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: _busy ? null : _add,
              icon: const Icon(Icons.person_add),
              label: const Text('เพิ่ม Operator'),
            ),
          ]),
        ),
      );
}
