#!/usr/bin/env python3
"""ปรับโฟลเดอร์ android/ ที่ `flutter create` สร้าง ให้พร้อม build แอป Smart Tracker

- ใส่สิทธิ์ Bluetooth / กล้อง / ตำแหน่ง / อินเทอร์เน็ต / ติดตั้งอัปเดต ใน AndroidManifest.xml
- ตั้งชื่อแอปที่เห็นบนมือถือเป็น "Smart Tracker"
- ตั้ง minSdk = 24
- เซ็นแอปด้วยกุญแจเดียวกันทุก build (จาก GitHub Secret) แอปจึงอัปเดตทับตัวเก่าได้
- แทน MainActivity.kt ด้วยโค้ดส่งสัญญาณเรียกสติ๊กเกอร์ + ติดตั้งอัปเดต (ci/MainActivity.kt.in)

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
    '<uses-permission android:name="android.permission.ACCESS_FINE_LOCATION"/>',      # สแกน BLE (Android 11-) + แผนที่
    '<uses-permission android:name="android.permission.ACCESS_COARSE_LOCATION"/>',
    '<uses-permission android:name="android.permission.CAMERA"/>',
    '<uses-permission android:name="android.permission.INTERNET"/>',                  # เช็ก/โหลดอัปเดต
    '<uses-permission android:name="android.permission.REQUEST_INSTALL_PACKAGES"/>',  # ติดตั้งอัปเดต
    '<uses-permission android:name="android.permission.POST_NOTIFICATIONS"/>',          # แจ้งเตือนเจอของที่หาย
    '<uses-permission android:name="android.permission.VIBRATE"/>',                     # แจ้งเตือนแบบสั่น
    '<uses-permission android:name="android.permission.FOREGROUND_SERVICE"/>',          # โหมดของหาย: ทำงานเบื้องหลัง
    '<uses-permission android:name="android.permission.FOREGROUND_SERVICE_LOCATION"/>',
]

# บริการเบื้องหลังของโหมดของหาย (คลาสอยู่ใน ci/MainActivity.kt.in)
SERVICE = '<service android:name=".LostWatchService" android:exported="false" android:foregroundServiceType="location"/>'

# กุญแจเซ็นแอป: build.yml ถอดจาก Secret ANDROID_KEYSTORE_B64 แล้วบอกตำแหน่งผ่านตัวแปร TRK_KEYSTORE
# ถ้าไม่มี Secret จะใช้กุญแจ debug ที่สุ่มใหม่ทุก build (แอปยังใช้ได้ แต่อัปเดตทับกันไม่ได้)
SIGNING_GROOVY = """    signingConfigs {
        release {
            def ks = System.getenv("TRK_KEYSTORE")
            if (ks != null && new File(ks).exists()) {
                storeFile = file(ks)
                storePassword = System.getenv("TRK_KEYSTORE_PASS")
                keyAlias = System.getenv("TRK_KEY_ALIAS")
                keyPassword = System.getenv("TRK_KEYSTORE_PASS")
            }
        }
    }

"""
SIGNING_KTS = """    signingConfigs {
        create("release") {
            val ks = System.getenv("TRK_KEYSTORE")
            if (ks != null && java.io.File(ks).exists()) {
                storeFile = file(ks)
                storePassword = System.getenv("TRK_KEYSTORE_PASS")
                keyAlias = System.getenv("TRK_KEY_ALIAS")
                keyPassword = System.getenv("TRK_KEYSTORE_PASS")
            }
        }
    }

"""


def patch_manifest() -> None:
    path = ANDROID / "app/src/main/AndroidManifest.xml"
    text = path.read_text(encoding="utf-8")
    missing = [p for p in PERMISSIONS if re.search(r'android:name="([^"]+)"', p).group(1) not in text]
    if missing:
        block = "".join(f"    {p}\n" for p in missing)
        text = re.sub(r"(\n\s*<application)", "\n" + block.rstrip("\n") + r"\1", text, count=1)
    text = re.sub(r'android:label="[^"]*"', 'android:label="Smart Tracker"', text, count=1)
    if "LostWatchService" not in text:
        text = text.replace("</application>", f"    {SERVICE}\n    </application>", 1)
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
        text = patch_signing(text, kts=name.endswith(".kts"))
        path.write_text(text, encoding="utf-8")
        done = done or "24" in text
        print("patched", path)
    if not done:
        sys.exit("ไม่พบ minSdk ใน android/app/build.gradle(.kts)")


def patch_signing(text: str, kts: bool) -> str:
    if "TRK_KEYSTORE" in text:
        return text
    if "    buildTypes {" not in text:
        sys.exit("ไม่พบ buildTypes ใน android/app/build.gradle")
    text = text.replace("    buildTypes {", (SIGNING_KTS if kts else SIGNING_GROOVY) + "    buildTypes {", 1)
    if kts:
        new = ('signingConfig = if (signingConfigs.getByName("release").storeFile != null) '
               'signingConfigs.getByName("release") else signingConfigs.getByName("debug")')
        text, n = re.subn(r'signingConfig\s*=\s*signingConfigs\.getByName\("debug"\)', new, text)
    else:
        new = ("signingConfig = signingConfigs.release.storeFile != null ? "
               "signingConfigs.release : signingConfigs.debug")
        text, n = re.subn(r"signingConfig\s*=?\s*signingConfigs\.debug", new, text)
    if n != 1:
        sys.exit("แก้ signingConfig ของ release ไม่สำเร็จ")
    return text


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
