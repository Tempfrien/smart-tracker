#!/usr/bin/env python3
"""ปรับโฟลเดอร์ android/ ที่ `flutter create` สร้าง ให้พร้อม build แอป Smart Tracker

- ใส่สิทธิ์ Bluetooth / กล้อง ใน AndroidManifest.xml
- ตั้งชื่อแอปที่เห็นบนมือถือเป็น "Smart Tracker"
- ตั้ง minSdk = 24
- แทน MainActivity.kt ด้วยโค้ดส่งสัญญาณเรียกสติ๊กเกอร์ (ci/MainActivity.kt.in)

ใช้ใน GitHub Actions หรือรันเองหลัง `flutter create .` ก็ได้: python ci/patch_android.py
"""
import re
import sys
from pathlib import Path

APP = Path(__file__).resolve().parent.parent
ANDROID = APP / "android"

PERMISSIONS = [
    '<uses-permission android:name="android.permission.BLUETOOTH_SCAN" android:usesPermissionFlags="neverForLocation"/>',
    '<uses-permission android:name="android.permission.BLUETOOTH_CONNECT"/>',
    '<uses-permission android:name="android.permission.BLUETOOTH_ADVERTISE"/>',
    '<uses-permission android:name="android.permission.BLUETOOTH" android:maxSdkVersion="30"/>',
    '<uses-permission android:name="android.permission.BLUETOOTH_ADMIN" android:maxSdkVersion="30"/>',
    '<uses-permission android:name="android.permission.ACCESS_FINE_LOCATION" android:maxSdkVersion="30"/>',
    '<uses-permission android:name="android.permission.CAMERA"/>',
]


def patch_manifest() -> None:
    path = ANDROID / "app/src/main/AndroidManifest.xml"
    text = path.read_text(encoding="utf-8")
    if "BLUETOOTH_SCAN" not in text:
        block = "".join(f"    {p}\n" for p in PERMISSIONS)
        text = re.sub(r"(\n\s*<application)", "\n" + block.rstrip("\n") + r"\1", text, count=1)
    text = re.sub(r'android:label="[^"]*"', 'android:label="Smart Tracker"', text, count=1)
    path.write_text(text, encoding="utf-8")
    print("patched", path)


def patch_gradle() -> None:
    done = False
    for name in ("build.gradle.kts", "build.gradle"):
        path = ANDROID / "app" / name
        if not path.exists():
            continue
        text = path.read_text(encoding="utf-8")
        text = re.sub(r"minSdk\s*=\s*flutter\.minSdkVersion", "minSdk = 24", text)
        text = re.sub(r"minSdkVersion\s+flutter\.minSdkVersion", "minSdkVersion 24", text)
        path.write_text(text, encoding="utf-8")
        done = done or "24" in text
        print("patched", path)
    if not done:
        sys.exit("ไม่พบ minSdk ใน android/app/build.gradle(.kts)")


def patch_activity() -> None:
    found = list((ANDROID / "app/src/main").rglob("MainActivity.kt"))
    if not found:
        sys.exit("ไม่พบ MainActivity.kt — รัน `flutter create . --platforms=android` ก่อน")
    path = found[0]
    package = next(l for l in path.read_text(encoding="utf-8").splitlines() if l.startswith("package "))
    body = (APP / "ci/MainActivity.kt.in").read_text(encoding="utf-8")
    path.write_text(package + "\n\n" + body, encoding="utf-8")
    print("patched", path)


if __name__ == "__main__":
    patch_manifest()
    patch_gradle()
    patch_activity()
