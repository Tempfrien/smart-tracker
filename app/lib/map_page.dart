// หน้าแผนที่: สติ๊กเกอร์น่าจะอยู่ตรงไหน (แผนที่ OpenStreetMap ฟรี ไม่ต้องใช้ API key)
//
//   วงสีแดง   = บริเวณที่สติ๊กเกอร์น่าจะอยู่ (เล็กลงเมื่อเดินวัดจากหลายจุด)
//   วงรอบตัวเรา = ระยะที่วัดได้ตอนนี้ (ตามตัวเราไปตลอด) + คลื่นเรดาร์กระเพื่อม
//   จุดสีน้ำเงิน = ตำแหน่งของโทรศัพท์

import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

import 'locate.dart';
import 'main.dart' show Tag, estDistance, fmtDist, model;
import 'network.dart' show networkConfigured;

class MapPage extends StatefulWidget {
  const MapPage({super.key, required this.tag});
  final Tag tag;
  @override
  State<MapPage> createState() => _MapPageState();
}

class _MapPageState extends State<MapPage> with SingleTickerProviderStateMixin {
  final _map = MapController();
  late final AnimationController _pulse =
      AnimationController(vsync: this, duration: const Duration(seconds: 2))..repeat();
  bool _ready = false; // แผนที่พร้อมให้สั่งเลื่อนแล้ว
  bool _centered = false; // เลื่อนไปหาสติ๊กเกอร์ครั้งแรกแล้ว
  Timer? _netTimer; // ถามเครือข่ายช่วยหาทุก 1 นาทีระหว่างเปิดหน้านี้

  Tag get t => widget.tag;

  @override
  void initState() {
    super.initState();
    model.startLocation();
    model.fetchNetwork(t, force: true);
    _netTimer = Timer.periodic(const Duration(minutes: 1), (_) => model.fetchNetwork(t));
  }

  @override
  void dispose() {
    _netTimer?.cancel();
    _pulse.dispose();
    _map.dispose();
    super.dispose();
  }

  void _goTo(LatLng p, double zoom) {
    if (_ready) _map.move(p, zoom);
  }

  Future<void> _clear() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('ล้างจุดบนแผนที่'),
        content: const Text('ลบจุดที่เคยได้ยินสัญญาณทั้งหมดของสติ๊กเกอร์นี้ แล้วเริ่มจดใหม่'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('ยกเลิก')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('ล้าง')),
        ],
      ),
    );
    if (ok == true) model.clearSightings(t);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(
          title: Text('${t.name} · แผนที่'),
          actions: [
            IconButton(tooltip: 'ล้างจุด', icon: const Icon(Icons.delete_sweep), onPressed: _clear),
          ],
        ),
        body: ListenableBuilder(listenable: model, builder: (context, _) => _body(context)),
        floatingActionButton: Column(mainAxisSize: MainAxisSize.min, children: [
          FloatingActionButton.small(
            heroTag: 'map_me',
            tooltip: 'ตำแหน่งของฉัน',
            onPressed: () {
              final p = model.phone;
              if (p != null) _goTo(LatLng(p.lat, p.lon), 18);
            },
            child: const Icon(Icons.my_location),
          ),
          const SizedBox(height: 10),
          FloatingActionButton.small(
            heroTag: 'map_tag',
            tooltip: 'ไปที่สติ๊กเกอร์',
            onPressed: () {
              final a = estimateArea(_allSightings());
              if (a != null) _goTo(LatLng(a.lat, a.lon), zoomForRadius(a.radius));
            },
            child: const Icon(Icons.sell),
          ),
        ]),
      );

  Widget _stat(BuildContext context, String label, String value) => Column(children: [
        Text(label, style: Theme.of(context).textTheme.labelMedium),
        Text(value, style: Theme.of(context).textTheme.headlineSmall),
      ]);

  /// จุดที่เราได้ยินเอง + รายงานจากเครือข่าย เรียงตามเวลา
  List<Sighting> _allSightings() => [
        ...?model.sightings[t.id],
        ...?model.netSightings[t.id],
      ]..sort((a, b) => a.at.compareTo(b.at));

  Widget _body(BuildContext context) {
    final list = _allSightings();
    final net = model.netSightings[t.id] ?? const <Sighting>[];
    final area = estimateArea(list);
    final phone = model.phone;
    final s = model.seen[t.id];
    final live = s != null && DateTime.now().difference(s.at).inSeconds < 10;
    final dNow = live ? estDistance(s.rssi, t.txAt1m) : null;
    final scheme = Theme.of(context).colorScheme;

    final areaPoint = area == null ? null : LatLng(area.lat, area.lon);
    final phonePoint = phone == null ? null : LatLng(phone.lat, phone.lon);
    final start = areaPoint ?? phonePoint;
    // ข้อมูลมาทีหลังตอนแผนที่เปิดอยู่: เลื่อนไปหาครั้งเดียว ไม่แย่งตอนผู้ใช้กำลังเลื่อนแผนที่เอง
    if (_ready && !_centered && start != null) {
      _centered = true;
      final zoom = area != null ? zoomForRadius(area.radius) : 17.0;
      WidgetsBinding.instance.addPostFrameCallback((_) => _goTo(start, zoom));
    }

    return Stack(children: [
      FlutterMap(
        mapController: _map,
        options: MapOptions(
          initialCenter: start ?? const LatLng(13.7563, 100.5018), // ยังไม่มีข้อมูล: กรุงเทพฯ
          initialZoom: start == null ? 11 : 17,
          maxZoom: 19,
          onMapReady: () {
            _centered = start != null;
            setState(() => _ready = true);
          },
        ),
        children: [
          TileLayer(
            urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
            userAgentPackageName: 'com.smarttracker.smart_tracker',
          ),
          CircleLayer(circles: [
            if (area != null)
              CircleMarker(
                point: areaPoint!,
                radius: area.radius,
                useRadiusInMeter: true,
                color: Colors.red.withOpacity(0.18),
                borderColor: Colors.red,
                borderStrokeWidth: 2.5,
              ),
          ]),
          if (phonePoint != null && dNow != null)
            AnimatedBuilder(
              animation: _pulse,
              builder: (context, _) => CircleLayer(circles: [
                // วงระยะรอบตัวเรา: เดินไปไหนวงก็ตามไป
                CircleMarker(
                  point: phonePoint,
                  radius: max(0.5, dNow),
                  useRadiusInMeter: true,
                  color: scheme.primary.withOpacity(0.08),
                  borderColor: scheme.primary,
                  borderStrokeWidth: 2,
                ),
                // คลื่นเรดาร์ขยายออกจากตัวเรา
                CircleMarker(
                  point: phonePoint,
                  radius: max(0.5, dNow * _pulse.value),
                  useRadiusInMeter: true,
                  color: scheme.primary.withOpacity(0.22 * (1 - _pulse.value)),
                  borderColor: scheme.primary.withOpacity(1 - _pulse.value),
                  borderStrokeWidth: 2,
                ),
              ]),
            ),
          MarkerLayer(markers: [
            if (areaPoint != null)
              Marker(
                point: areaPoint,
                width: 44,
                height: 44,
                alignment: Alignment.topCenter,
                child: const Icon(Icons.location_on, color: Colors.red, size: 44),
              ),
            if (phonePoint != null)
              Marker(
                point: phonePoint,
                width: 22,
                height: 22,
                child: Container(
                  decoration: BoxDecoration(
                    color: Colors.blue,
                    shape: BoxShape.circle,
                    border: Border.all(color: Colors.white, width: 3),
                    boxShadow: const [BoxShadow(blurRadius: 4, color: Colors.black26)],
                  ),
                ),
              ),
          ]),
          const RichAttributionWidget(
            alignment: AttributionAlignment.bottomLeft,
            attributions: [TextSourceAttribution('OpenStreetMap contributors')],
          ),
        ],
      ),
      Positioned(
        left: 10,
        right: 10,
        top: 10,
        child: Card(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Row(mainAxisAlignment: MainAxisAlignment.spaceAround, children: [
                // ยังได้ยินสัญญาณ: ใช้ระยะจากสัญญาณ (ตรงกับหน้าสติ๊กเกอร์)
                // หลุดสัญญาณแล้ว: ใช้ระยะบนแผนที่จาก GPS ของเราถึงหมุดสีแดง
                _stat(
                    context,
                    dNow != null ? 'ห่างจากของ (สัญญาณ)' : 'ห่างจากของ (แผนที่)',
                    dNow != null
                        ? fmtDist(dNow)
                        : area != null && phone != null
                            ? fmtDist(metersBetween(phone.lat, phone.lon, area.lat, area.lon))
                            : '—'),
                _stat(context, 'วงค้นหา', area != null ? fmtDist(area.radius) : '—'),
              ]),
              if (net.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text('📡 เครือข่ายช่วยหาเจอล่าสุด ${agoText(net.last.at)} (${net.length} ครั้ง)',
                      style: Theme.of(context).textTheme.bodySmall),
                )
              else if (networkConfigured && model.netError != null)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text('ต่อเครือข่ายช่วยหาไม่ได้', style: Theme.of(context).textTheme.bodySmall),
                ),
              if (model.locationProblem != null)
                TextButton(
                  onPressed: model.startLocation,
                  child: Text('เปิด GPS / อนุญาตตำแหน่ง', style: TextStyle(color: scheme.error)),
                ),
            ]),
          ),
        ),
      ),
    ]);
  }
}
