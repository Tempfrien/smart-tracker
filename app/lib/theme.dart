// ธีมพาสเทลน่ารัก (ชมพู-ม่วง): สี, ส่วนหัวไล่สี, การ์ด, ป้ายระยะ, แถบเย็น-ร้อน, อีโมจิของ

import 'dart:math';

import 'package:flutter/material.dart';

const kInk = Color(0xFF4A3B78); // ตัวหนังสือหลัก
const kInkSoft = Color(0xFF9A8BBD); // ตัวหนังสือรอง
const kPink = Color(0xFFFF9CC2);
const kLilac = Color(0xFFA99CFF);
const kBg = Color(0xFFFFFAFC);
const kHeaderGradient = LinearGradient(colors: [Color(0xFFFFD6E7), Color(0xFFD9D4FF)]);
const kFabGradient = LinearGradient(colors: [kPink, kLilac]);

final ThemeData cuteTheme = () {
  final scheme = ColorScheme.fromSeed(
    seedColor: const Color(0xFF8F7BE0),
    primary: const Color(0xFF7B6CF6),
    surface: kBg,
  );
  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: kBg,
    appBarTheme: const AppBarTheme(
      backgroundColor: Colors.transparent,
      foregroundColor: kInk,
      elevation: 0,
      scrolledUnderElevation: 0,
      titleTextStyle: TextStyle(fontSize: 22, fontWeight: FontWeight.w700, color: kInk),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.vertical(bottom: Radius.circular(28))),
    ),
    cardTheme: CardTheme(
      color: Colors.white,
      elevation: 3,
      shadowColor: const Color(0x33A08CC8),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
    ),
    listTileTheme: ListTileThemeData(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      iconColor: kInk,
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 18),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20))),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: Colors.white,
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(18), borderSide: BorderSide.none),
    ),
    dialogTheme: DialogTheme(shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28))),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: kInk,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
    ),
  );
}();

/// แถบหัวไล่สีชมพู-ม่วง มุมล่างโค้ง (ใช้แทน AppBar)
AppBar cuteAppBar({Widget? title, List<Widget>? actions}) => AppBar(
      title: title,
      actions: actions,
      flexibleSpace: const DecoratedBox(
        decoration: BoxDecoration(
          gradient: kHeaderGradient,
          borderRadius: BorderRadius.vertical(bottom: Radius.circular(28)),
        ),
      ),
    );

// ---------- อีโมจิของ ----------
const kEmojiChoices = ['🎒', '🔑', '💻', '👛', '📱', '🎧', '☂️', '🚲', '🐶', '🐱', '📚', '🧸', '⌚', '🏷️'];

/// ยังไม่ได้เลือกอีโมจิ: เดาจากชื่อ
String guessEmoji(String name) {
  final n = name.toLowerCase();
  const map = {
    'กระเป๋า': '🎒', 'bag': '🎒', 'กุญแจ': '🔑', 'key': '🔑', 'คอม': '💻', 'โน้ตบุ๊ก': '💻',
    'laptop': '💻', 'ตังค์': '👛', 'เงิน': '👛', 'wallet': '👛', 'มือถือ': '📱', 'โทรศัพท์': '📱',
    'หูฟัง': '🎧', 'ร่ม': '☂️', 'จักรยาน': '🚲', 'หมา': '🐶', 'แมว': '🐱', 'หนังสือ': '📚',
    'ตุ๊กตา': '🧸', 'นาฬิกา': '⌚',
  };
  for (final e in map.entries) {
    if (n.contains(e.key)) return e.value;
  }
  return '🏷️';
}

const _tints = [Color(0xFFE6F0FF), Color(0xFFFFE9F1), Color(0xFFFFF4D6), Color(0xFFDFF6EA), Color(0xFFEDE7FF)];
Color tintFor(String id) => _tints[id.hashCode.abs() % _tints.length];

/// กล่องอีโมจิมุมโค้ง
class EmojiAvatar extends StatelessWidget {
  const EmojiAvatar(this.emoji, {super.key, required this.tint, this.size = 56});
  final String emoji;
  final Color tint;
  final double size;
  @override
  Widget build(BuildContext context) => Container(
        width: size,
        height: size,
        alignment: Alignment.center,
        decoration: BoxDecoration(color: tint, borderRadius: BorderRadius.circular(size * 0.36)),
        child: Text(emoji, style: TextStyle(fontSize: size * 0.52)),
      );
}

// ---------- ป้ายระยะ ----------
enum Near { near, mid, lost }

class DistChip extends StatelessWidget {
  const DistChip(this.text, this.kind, {super.key});
  final String text;
  final Near kind;
  @override
  Widget build(BuildContext context) {
    final (bg, fg) = switch (kind) {
      Near.near => (const Color(0xFFD8F8E4), const Color(0xFF2F8F57)),
      Near.mid => (const Color(0xFFFFF1C9), const Color(0xFFA07A12)),
      Near.lost => (const Color(0xFFFFE0E6), const Color(0xFFC0476A)),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(99)),
      child: Text(text, style: TextStyle(color: fg, fontWeight: FontWeight.w700, fontSize: 13)),
    );
  }
}

/// แท่งสัญญาณ 3 ขีด (0-3)
class SignalBars extends StatelessWidget {
  const SignalBars(this.level, {super.key});
  final int level;
  @override
  Widget build(BuildContext context) => Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          for (var i = 0; i < 3; i++)
            Container(
              width: 4,
              height: 5.0 + i * 4.5,
              margin: const EdgeInsets.only(right: 2),
              decoration: BoxDecoration(
                color: i < level ? const Color(0xFF8F7BE0) : const Color(0xFFD9D2EF),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
        ],
      );
}

// ---------- กล่องสรุปบนหัวหน้าแรก ----------
class StatPill extends StatelessWidget {
  const StatPill(this.value, this.label, {super.key});
  final String value, label;
  @override
  Widget build(BuildContext context) => Expanded(
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 6),
          decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(18)),
          child: Column(children: [
            Text(value, style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: kInk)),
            Text(label, style: const TextStyle(fontSize: 12, color: kInkSoft), maxLines: 1),
          ]),
        ),
      );
}

// ---------- แถบเย็น → ร้อน ----------
/// 0 = ไกล/ไม่เจอ (เย็น), 1 = ติดตัว (ร้อน)
double warmth(double? d) => d == null ? 0 : (1 - log(max(1, d)) / log(40)).clamp(0.0, 1.0);

class WarmBar extends StatelessWidget {
  const WarmBar(this.value, {super.key});
  final double value;
  @override
  Widget build(BuildContext context) => Column(children: [
        SizedBox(
          height: 30,
          child: LayoutBuilder(
            builder: (context, c) => Stack(clipBehavior: Clip.none, children: [
              Positioned(
                left: 0,
                right: 0,
                top: 8,
                child: Container(
                  height: 14,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(99),
                    gradient: const LinearGradient(
                        colors: [Color(0xFFA9D8FF), Color(0xFFC7B9FF), Color(0xFFFFB3CF), Color(0xFFFF8A8A)]),
                  ),
                ),
              ),
              AnimatedPositioned(
                duration: const Duration(milliseconds: 600),
                curve: Curves.easeOutBack,
                left: (c.maxWidth - 26) * value,
                top: 0,
                child: const Text('💗', style: TextStyle(fontSize: 22)),
              ),
            ]),
          ),
        ),
        const Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
          Text('❄️ เย็น', style: TextStyle(fontSize: 12, color: kInkSoft)),
          Text('อุ่น', style: TextStyle(fontSize: 12, color: kInkSoft)),
          Text('ร้อน 🔥', style: TextStyle(fontSize: 12, color: kInkSoft)),
        ]),
      ]);
}

/// วงกลมซ้อนรอบอีโมจิ (หน้าตามหาของ) กระเพื่อมเบา ๆ ตอนได้ยินสัญญาณ
class RingBadge extends StatefulWidget {
  const RingBadge(this.emoji, {super.key, required this.active});
  final String emoji;
  final bool active;
  @override
  State<RingBadge> createState() => _RingBadgeState();
}

class _RingBadgeState extends State<RingBadge> with SingleTickerProviderStateMixin {
  late final AnimationController _c =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 1600))..repeat(reverse: true);

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: _c,
        builder: (context, _) {
          final s = widget.active ? 1 + 0.04 * _c.value : 1.0;
          return Transform.scale(
            scale: s,
            child: Container(
              width: 180,
              height: 180,
              decoration: const BoxDecoration(
                shape: BoxShape.circle,
                gradient: RadialGradient(
                  colors: [Colors.white, Colors.white, Color(0xFFFFE3EF), Color(0xFFFFE3EF), Color(0xFFEFE9FF)],
                  stops: [0, 0.52, 0.53, 0.76, 0.77],
                ),
              ),
              alignment: Alignment.center,
              child: Opacity(
                opacity: widget.active ? 1 : 0.45,
                child: Text(widget.emoji, style: const TextStyle(fontSize: 56)),
              ),
            ),
          );
        },
      );
}

/// ปุ่มสี่เหลี่ยมสีพาสเทล (อีโมจิ + ข้อความ)
class PastelButton extends StatelessWidget {
  const PastelButton(this.emoji, this.label, {super.key, required this.color, this.onTap});
  final String emoji, label;
  final Color color;
  final VoidCallback? onTap;
  @override
  Widget build(BuildContext context) => Opacity(
        opacity: onTap == null ? 0.5 : 1,
        child: Material(
          color: color,
          borderRadius: BorderRadius.circular(22),
          child: InkWell(
            borderRadius: BorderRadius.circular(22),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 8),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Text(emoji, style: const TextStyle(fontSize: 26)),
                const SizedBox(height: 4),
                Text(label,
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontWeight: FontWeight.w700, color: kInk, fontSize: 14)),
              ]),
            ),
          ),
        ),
      );
}

/// ปุ่ม + ไล่สีชมพู-ม่วง
class GradientFab extends StatelessWidget {
  const GradientFab({super.key, required this.label, required this.onPressed});
  final String label;
  final VoidCallback onPressed;
  @override
  Widget build(BuildContext context) => DecoratedBox(
        decoration: BoxDecoration(
          gradient: kFabGradient,
          borderRadius: BorderRadius.circular(22),
          boxShadow: const [BoxShadow(color: Color(0x80A99CFF), blurRadius: 18, offset: Offset(0, 8))],
        ),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(22),
            onTap: onPressed,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
              child: Text('＋ $label',
                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w700, fontSize: 16)),
            ),
          ),
        ),
      );
}

/// เลือกอีโมจิ (ใช้ตอนเพิ่ม/แก้สติ๊กเกอร์)
class EmojiPicker extends StatelessWidget {
  const EmojiPicker({super.key, required this.value, required this.onChanged});
  final String value;
  final ValueChanged<String> onChanged;
  @override
  Widget build(BuildContext context) => Wrap(spacing: 8, runSpacing: 8, children: [
        for (final e in kEmojiChoices)
          GestureDetector(
            onTap: () => onChanged(e),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 200),
              width: 46,
              height: 46,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: e == value ? const Color(0xFFFFE3EF) : Colors.white,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: e == value ? kPink : const Color(0xFFEDE7FF), width: 2),
              ),
              child: Text(e, style: const TextStyle(fontSize: 24)),
            ),
          ),
      ]);
}
