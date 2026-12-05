# Smart Tracker Tag — ต้นแบบเฟิร์มแวร์ + แอป

```
smart-tracker/
├─ firmware/      เฟิร์มแวร์ชิป (nRF Connect SDK, ทดสอบบน nRF52840 Dongle)
├─ app/           แอปโทรศัพท์ (Flutter: Android + iOS)
├─ desktop/       แอปคอมพิวเตอร์ (Python: Windows / macOS / Linux)
├─ tools/         provision.py สร้าง seed + QR · protocol_test.py จำลองโปรโตคอล
└─ .github/       สั่งให้ GitHub สร้างแอปสำเร็จรูปให้อัตโนมัติ
```

> สถานะ: ตรรกะโปรโตคอลและแอปคอมพิวเตอร์ผ่านการทดสอบกับชิปจำลองแล้ว ส่วนแอปมือถือและเฟิร์มแวร์
> **ยังไม่เคย build บนเครื่องจริง** ครั้งแรกอาจต้องแก้ error เล็กน้อย

---

## 0. ทางลัด: ให้ GitHub สร้างแอปสำเร็จรูป (ไม่ต้องติดตั้งอะไรบนคอม)

1. สมัคร github.com (ฟรี) → กด **New repository** → ตั้งชื่อ `smart-tracker` → เลือก **Public** → Create
   (ต้องเป็น Public ปุ่มอัปเดตในแอปถึงจะโหลดเวอร์ชันใหม่ได้)
2. ในหน้า repository กด **uploading an existing file** → ลากไฟล์และโฟลเดอร์**ทั้งหมดที่อยู่ข้างใน** `smart-tracker`
   (รวมโฟลเดอร์ `.github` ด้วย) ไปวาง → กด **Commit changes**
   - บน Mac โฟลเดอร์ `.github` ถูกซ่อนไว้ กด Cmd+Shift+. ใน Finder เพื่อให้มองเห็นก่อน
3. ไปที่แท็บ **Actions** รอจนขึ้นเครื่องหมายถูกสีเขียว (ประมาณ 10–15 นาที)
4. ไปที่หน้า **Releases** (เมนูขวามือของหน้า repository) แล้วดาวน์โหลด
   - มือถือ Android: `SmartTracker.apk` → เปิดไฟล์ → อนุญาต "ติดตั้งแอปที่ไม่รู้จัก" → ติดตั้ง
   - Windows: `SmartTracker.exe` → ถ้าขึ้น "Windows protected your PC" กด **More info → Run anyway**
   - Mac (M1 ขึ้นไป): `SmartTracker-macOS.zip` → แตกไฟล์ → คลิกขวาที่แอป → **Open**
5. ถ้า Actions ขึ้นกากบาทสีแดง ให้กดเข้าไปดู คัดลอกข้อความ error มาให้ Claude ช่วยแก้

ทุกครั้งที่แก้โค้ดแล้วอัปโหลดใหม่ GitHub จะสร้างแอปเวอร์ชันใหม่ให้เอง (repository แบบ Public build ฟรีไม่จำกัด)

### อัปเดตในแอป (ไม่ต้องโหลดเอง)
- แอปมือถือ: เปิดแอปแล้วจะมีแถบ "มีแอปเวอร์ชันใหม่" → แตะ → โหลดเสร็จ Android ถามให้กด **ติดตั้ง** อีกครั้ง
  (ปุ่ม 🔄 มุมขวาบนใช้เช็กเองได้ ครั้งแรก Android จะขอให้อนุญาต "ติดตั้งแอปจากแหล่งนี้")
- แอปคอม / Simulator บน Windows: มุมล่างขวามีปุ่ม **อัปเดตเลย** → โหลดแล้วปิด-เปิดตัวใหม่เอง
- แอปเทียบเลข build ของตัวเองกับ Release `build-N` ล่าสุด (GitHub ใส่เลขให้ตอน build)
- **ต้องตั้ง Secret ครั้งเดียว:** Settings → Secrets and variables → Actions → New repository secret
  ชื่อ `ANDROID_KEYSTORE_B64` ค่า = ไฟล์กุญแจเซ็นแอป (keystore) แปลงเป็น base64
  ทุก build จะเซ็นด้วยกุญแจเดียวกัน Android จึงยอมให้ติดตั้งทับตัวเก่า (ถ้าไม่ตั้ง แอปยังใช้ได้แต่อัปเดตทับไม่ได้)
  สร้างกุญแจเองได้ด้วย: `keytool -genkeypair -keystore release.jks -storetype PKCS12 -alias smarttracker
  -keyalg RSA -keysize 2048 -validity 10000 -storepass smarttracker -keypass smarttracker -dname "CN=Smart Tracker"`
  แล้ว `base64 -w0 release.jks` (เก็บไฟล์ไว้ให้ดี ถ้าหายต้องลบแอปแล้วลงใหม่ 1 ครั้ง)
### แผนที่ (OpenStreetMap ฟรี ไม่ต้องใช้ API key)
- หน้าสติ๊กเกอร์ → **ดูบนแผนที่**: วงสีแดง = บริเวณที่น่าจะอยู่, วงกระเพื่อม = กำลังได้ยินสัญญาณตอนนี้
- ทุกครั้งที่ได้ยินสัญญาณ แอปจดตำแหน่ง GPS ของโทรศัพท์ + ระยะจาก RSSI (เก็บ 60 จุดล่าสุดในเครื่อง)
- ได้ยินจากที่เดียว = วงรอบตัว / เดินวัดจากหลายมุม = หาจุดตัดของวงกลม (trilateration) วงจะเล็กลง
- ทดสอบจำลอง (tool/test_locate.dart): เดินรอบ 4–8 จุด คลาดกลาง ~4–8 ม. วงครอบสติ๊กเกอร์จริง ~87%
- แผนที่จาก tile.openstreetmap.org ใช้ได้ฟรีสำหรับงานต้นแบบ (ต้องแสดงเครดิต OpenStreetMap ซึ่งแอปแสดงให้แล้ว)
### เครือข่ายช่วยหา (หาเจอไกลกว่าระยะ Bluetooth)
- มือถือทุกเครื่องที่ลงแอปได้ยินสติ๊กเกอร์ตัวไหนก็ตาม → ส่ง SHA-256 ของรหัสหมุนเวียน + พิกัด GPS ขึ้นเซิร์ฟเวอร์
  (ไม่รู้ว่าเป็นของใคร รหัสเปลี่ยนทุกวัน ส่งซ้ำตัวเดิมไม่ถี่กว่า 2 นาที ปิดได้ที่เมนู ⋮ → ช่วยหาสติ๊กเกอร์ของคนอื่น)
- เจ้าของคำนวณรหัสของสติ๊กเกอร์ตัวเองย้อนหลัง 3 วัน แล้วถามเซิร์ฟเวอร์เฉพาะลายนิ้วมือเหล่านั้น → แสดงบนแผนที่
- เซิร์ฟเวอร์: Supabase (ฟรี) รัน `server/setup.sql` ใน SQL Editor
  ใครก็เพิ่มรายงานได้ แต่อ่านทั้งตาราง/ลบไม่ได้ เจ้าของดึงได้ผ่านฟังก์ชัน `find_reports` เท่านั้น รายงานเก่ากว่า 7 วันลบเอง
- ตั้งค่าใน GitHub: Settings → Secrets and variables → Actions → แท็บ **Variables**
  `SERVER_URL` = Project URL (https://xxxx.supabase.co) และ `SERVER_KEY` = Publishable key (หรือ anon key)
  ถ้าไม่ตั้ง แอปยังใช้ได้ปกติ แค่ไม่มีเครือข่ายช่วยหา
- ทดสอบ: `dart run tool/test_network.dart` (เซิร์ฟเวอร์จำลอง) หรือกับ PostgREST จริงด้วย `TRK_TEST_REST=...`
- เฟิร์มแวร์ micro:bit ไม่ลงในหน้า Releases เพราะไฟล์ .hex มี seed อยู่ข้างใน (Actions แค่ตรวจว่าคอมไพล์ผ่าน)

**แอปคอมพิวเตอร์ทำอะไรได้:** เหมือนแอปมือถือทุกอย่าง ยกเว้นสแกน QR ด้วยกล้อง (ให้คัดลอกรหัสมาวางแทน)
และปุ่มเรียกสติ๊กเกอร์ในโหมดล่องหน คอมพิวเตอร์ต้องมี Bluetooth (โน้ตบุ๊กส่วนใหญ่มี)
รันจากโค้ดโดยตรงก็ได้: `pip install -r desktop/requirements.txt` แล้ว `python desktop/tracker_desktop.py`

---

## 1. ระดับสิทธิ์ (v2)

| ระดับ | ได้มาอย่างไร | ทำอะไรได้ |
|---|---|---|
| **Owner** (1 คน) | คนแรกที่สแกน QR บนสติ๊กเกอร์ (`TRK1:`) แล้วกด "อ้างสิทธิ์" | ทุกอย่าง + แต่งตั้ง/ถอด Operator + โอนสิทธิ์ Owner |
| **Operator** (สูงสุด 3 คน) | Owner เชิญด้วย QR (`TRKO:`) | ส่งเสียง, ตั้งค่า, เปลี่ยนกุญแจติดตาม, เชิญ Member, อัปเดตเฟิร์มแวร์ |
| **Member** | Owner/Operator แชร์ QR (`TRKM:`) | ดูตำแหน่งได้อย่างเดียว (และเรียกสติ๊กเกอร์ในโหมดล่องหน) |

**กติกา**
- อ้างสิทธิ์แล้ว แอปเปลี่ยนกุญแจติดตามทันที → QR บนสติ๊กเกอร์ใช้อ้างสิทธิ์หรือติดตามไม่ได้อีก
- ถอด Operator → แอปเปลี่ยนกุญแจติดตามให้อัตโนมัติ (เพราะคนที่ถูกถอดรู้กุญแจเดิม) แล้วต้องส่ง QR Member ใหม่
- ถอด Member → กด "เปลี่ยนกุญแจติดตาม" แล้วส่ง QR ใหม่ให้คนที่ยังไว้ใจ
- Owner ถอนตัว → Operator ที่แต่งตั้งก่อนสุดเป็น Owner แทน ถ้าไม่มีเลย สติ๊กเกอร์รีเซ็ตกลับไปใช้ QR บนสติ๊กเกอร์
- Owner/Operator หาสติ๊กเกอร์เจอเสมอด้วยกุญแจส่วนตัว แม้มีคนเปลี่ยนกุญแจติดตาม และแอปซิงก์กุญแจใหม่ให้เอง
- ข้อจำกัด: ถ้า Owner ทำมือถือหายและไม่มี Operator เลย จะกู้สิทธิ์ไม่ได้ แอปจึงแนะนำให้มี Operator สำรอง

## 2. กุญแจและข้อมูลในชิป

| ข้อมูล | ที่มา | หน้าที่ |
|---|---|---|
| **seed บนสติ๊กเกอร์** (`key.h`) | ตอนผลิต (provision.py) | อ้างสิทธิ์ Owner ครั้งแรก + เป็นกุญแจติดตามตอนยังไม่มีเจ้าของ |
| **กุญแจติดตาม** | Owner/Operator ตั้ง | Member ใช้หาสติ๊กเกอร์ |
| **กุญแจส่วนตัว x4 ช่อง** | สุ่มในแอปของแต่ละคน | ใช้สั่งงาน + หาสติ๊กเกอร์ของ Owner/Operator |
| เวลา, โหมด, รหัสคงที่, rot_offset | แอปสั่ง | เหมือน v1 |

### สัญญาณที่ชิปส่ง
| ส่วน | ข้อมูล |
|---|---|
| Advertising (Manufacturer 0xFFFF) | `A7 02 <id 16>` · id = AES(derive(กุญแจติดตาม,1), [epoch][offset][0…]) |
| Scan response (Service data 0xFFF0) | `A9 <tag 6> x 4 ช่อง` · tag = AES(derive(กุญแจส่วนตัว,1), [epoch][offset][0…]) 6 ไบต์แรก ช่องว่างเป็นค่าสุ่ม |
| สัญญาณเรียก (จากโทรศัพท์) | `A8 <tokA 8> <tokB 8>` จาก derive(กุญแจติดตาม,3) |

### รูปแบบคำสั่ง (เขียน 48 ไบต์)
```
M     = [cmd][slot][args 14]       slot = ช่องผู้สั่ง หรือ 0xFF ตอนอ้างสิทธิ์
P_enc = payload ⊕ AES(k_enc, nonce)  ใช้ส่งกุญแจแบบเข้ารหัส
MAC   = AES(k_mac, AES(k_mac, nonce ⊕ M) ⊕ P_enc)
k_mac, k_enc = derive(กุญแจส่วนตัว, 2 / 5)  หรือ derive(seed, 4 / 6) ตอนอ้างสิทธิ์
คำตอบ (คำสั่ง 13, 14) อ่านจาก …0004 แล้ว ⊕ AES(k_enc, nonce ที่กลับบิตสูงของไบต์แรก)
```

| รหัส | คำสั่ง | ใครสั่งได้ | args / payload |
|---|---|---|---|
| 1 | ส่งเสียง/กะพริบ | Owner, Operator | – |
| 2 | ตั้งเวลา | Owner, Operator | unix 4B |
| 3 | ตั้งโหมด | Owner, Operator | 0 ปกติ / 1 ล่องหน |
| 4 | เปลี่ยนรหัสตอนนี้ | Owner, Operator | – |
| 5 | รหัสคงที่ | Owner, Operator | 0 / 1 |
| 6 | เปิดรับอัปเดต 10 นาที | Owner, Operator | – |
| 7 | อ้างสิทธิ์ Owner | ใครก็ได้ที่มี seed (ครั้งเดียว) | payload = กุญแจส่วนตัว |
| 8 | เพิ่ม Operator | Owner | ช่อง / payload = กุญแจ |
| 9 | ถอดสิทธิ์ | Owner | ช่อง |
| 10 | โอน Owner | Owner | ช่อง (ต้องเป็น Operator) |
| 11 | ถอนสิทธิ์ตัวเอง | Owner, Operator | – |
| 12 | เปลี่ยนกุญแจติดตาม | Owner, Operator | payload = กุญแจใหม่ |
| 13 | ถามบทบาท | Owner, Operator | ตอบ [role][slot][บทบาท 4 ช่อง] |
| 14 | ขอกุญแจติดตาม | Owner, Operator | ตอบกุญแจ 16B |

GATT service `7a1e0001-5a17-4e2b-9c3d-1f2e3d4c5b6a`: `…0002` nonce (read) · `…0003` คำสั่ง (write 48B) · `…0004` คำตอบ (read)

**ทดสอบตรรกะโดยไม่ต้องมีฮาร์ดแวร์:** `python3 tools/protocol_test.py` จำลองชิปกับแอป 8 สถานการณ์ (อ้างสิทธิ์, คนที่สองอ้างไม่ได้, เชิญ, สิทธิ์ไม่พอ, เปลี่ยนกุญแจ, โอน, ถอนตัว, รีเซ็ต)

---

## 2.1 สิ่งที่แอปมี
- เพิ่มสติ๊กเกอร์ด้วย QR 3 แบบ: `TRK1:` (บนสติ๊กเกอร์), `TRKO:` (เชิญ Operator), `TRKM:` (เชิญ Member)
- แสดงระยะจาก RSSI (log-distance n = 2.5 + กรองค่า + ปรับเทียบที่ 1 เมตร)
- ปุ่มตามสิทธิ์: อ้างสิทธิ์, ส่งเสียง, โหมดล่องหน, เชิญ Member, เปลี่ยนกุญแจติดตาม, จัดการ Operator (Owner), อัปเดตเฟิร์มแวร์, ถอนสิทธิ์ตัวเอง
- เรียกสติ๊กเกอร์ในโหมดล่องหน (Android, ใช้โค้ด Kotlin ของเราเองใน `ci/MainActivity.kt.in`)
- อัปเดตเฟิร์มแวร์จากแอปยังไม่มีในเวอร์ชันนี้ (ตัดออกเพื่อให้ build ง่าย) ใช้แอป nRF Connect Device Manager แทนได้
- ทุกครั้งที่ Owner/Operator เชื่อมต่อ แอปถามบทบาทและกุญแจติดตามล่าสุดจากชิปเอง

**ยังไม่มี (เฟส 2):** แผนที่ + เครือข่ายช่วยหา + ส่งกุญแจใหม่ให้ Member อัตโนมัติผ่านเซิร์ฟเวอร์

---

## 3. วิธี build เฟิร์มแวร์
1. ติดตั้ง nRF Connect for VS Code + nRF Connect SDK
2. สร้าง seed: `pip install cryptography qrcode[pil]` แล้ว `python3 tools/provision.py`
3. build: `west build -b nrf52840dongle/nrf52840 firmware`
   (SDK รุ่นเก่ากว่า v2.7 ใช้ชื่อบอร์ด `nrf52840dongle_nrf52840`)
4. แฟลชผ่านแอป nRF Connect Programmer (กดปุ่ม reset ข้างดองเกิลให้ไฟแดงกะพริบก่อน)
5. ตรวจ: เปิดแอป **nRF Connect** บนมือถือ สแกนแล้วดู Manufacturer data ต้องตรงกับ "ค่าทดสอบ" ที่ provision.py พิมพ์ออกมา

ถ้า build ฟ้องว่าไม่รู้จักบรรทัดไหนใน `prj.conf` ให้ลบบรรทัดนั้น เพราะชื่อตัวเลือกบางตัวต่างกันตามรุ่น SDK

## 4. วิธี build แอป
```
cd app
flutter create . --platforms=android --org com.smarttracker
python ci/patch_android.py    # ใส่สิทธิ์ Bluetooth/กล้อง, minSdk 24, โค้ดปุ่มเรียกสติ๊กเกอร์ ให้อัตโนมัติ
flutter pub get
flutter run
```
`ci/patch_android.py` ทำสิ่งเหล่านี้ให้ (ถ้าจะทำเองก็ได้):
**Android** — เพิ่มใน `android/app/src/main/AndroidManifest.xml` (ก่อน `<application>`):
```xml
<uses-permission android:name="android.permission.BLUETOOTH_SCAN" android:usesPermissionFlags="neverForLocation"/>
<uses-permission android:name="android.permission.BLUETOOTH_CONNECT"/>
<uses-permission android:name="android.permission.BLUETOOTH_ADVERTISE"/>
<uses-permission android:name="android.permission.ACCESS_FINE_LOCATION" android:maxSdkVersion="30"/>
<uses-permission android:name="android.permission.CAMERA"/>
```
ตั้ง `minSdk = 24` ใน `android/app/build.gradle(.kts)` และแทน `MainActivity.kt` ด้วย `ci/MainActivity.kt.in`

**iOS** — เพิ่มใน `ios/Runner/Info.plist`:
```xml
<key>NSBluetoothAlwaysUsageDescription</key><string>ใช้ค้นหาสติ๊กเกอร์</string>
<key>NSCameraUsageDescription</key><string>ใช้สแกน QR seed</string>
```

---

## 5. อัปเดตเฟิร์มแวร์ (OTA)

ป้องกัน 2 ชั้น
1. **MCUboot ตรวจลายเซ็น**: ชิปติดตั้งเฉพาะไฟล์ที่เซ็นด้วยกุญแจของเรา ไฟล์ปลอมจะถูกปฏิเสธ
2. **ต้องเป็น Owner หรือ Operator**: แอปส่งคำสั่ง 6 (เปิดรับอัปเดต) ก่อน ชิปจึงยอมรับไฟล์ในอีก 10 นาที

ถ้าอัปเดตล้มเหลวกลางทาง เฟิร์มแวร์เดิมยังอยู่ในอีกช่อง สติ๊กเกอร์ไม่พัง

**ตั้งค่าครั้งแรก** (ทำครั้งเดียว เก็บกุญแจไว้ให้ดี ถ้าหายจะอัปเดตสติ๊กเกอร์ที่ขายไปแล้วไม่ได้อีก)
```
pip install imgtool
mkdir firmware/keys
imgtool keygen -k firmware/keys/sign_key.pem -t ecdsa-p256
```

**ออกเวอร์ชันใหม่**
1. build แบบเปิดระบบอัปเดต (ปกติระบบนี้ปิดไว้ เพื่อให้ build ครั้งแรกผ่านง่าย):
   `west build -b nrf52840dk/nrf52840 firmware --sysbuild -- -DEXTRA_CONF_FILE=overlay-ota.conf -DSB_CONF_FILE=sysbuild-ota.conf`
2. ไฟล์ที่ได้: `build/firmware/zephyr/zephyr.signed.bin`
3. ส่งไฟล์เข้ามือถือ → แอป → เลือกสติ๊กเกอร์ → **อัปเดตเฟิร์มแวร์** → เลือกไฟล์

**หมายเหตุ**
- nRF52840 Dongle มี bootloader ของ Nordic ติดมา การใช้ MCUboot บนดองเกิลยุ่งกว่าปกติ ถ้าจะทดสอบ OTA แนะนำบอร์ด nRF52840 DK หรือโมดูลที่แฟลชผ่าน SWD ได้
- ชิปต้องมีแฟลชพอสำหรับ bootloader + เฟิร์มแวร์ 2 ช่อง

## 6. ข้อจำกัดที่รู้อยู่
- iPhone ไม่รองรับ Coded PHY จึงเห็นเฉพาะสัญญาณ 1M และใช้ปุ่ม "เรียก" ไม่ได้ (iOS จำกัดการส่งสัญญาณ BLE แบบกำหนดเอง)
- Android จะเห็นสัญญาณ Coded PHY หรือไม่ ขึ้นกับรุ่นโทรศัพท์และตัวเลือกสแกนของ flutter_blue_plus ต้องทดสอบ
- seed เก็บใน SharedPreferences ซึ่งยังไม่ปลอดภัยพอ ของจริงควรใช้ flutter_secure_storage
- Company ID 0xFFFF ใช้ทดสอบเท่านั้น
- ถ้าถอดถ่าน นาฬิกาในชิปจะหาย ชิปจะกลับไปใช้รหัสแบบยังไม่ตั้งเวลา ซึ่งแอปยังจับคู่ได้ และจะตั้งเวลาใหม่ตอนเชื่อมต่อครั้งถัดไป
- ถ้าเวอร์ชันไลบรารีใน pubspec.yaml ใหม่กว่านี้แล้ว API อาจเปลี่ยน ดู error แล้วปรับตาม

## 7. พอร์ตไป PHY6222
ส่วนที่ต้องเปลี่ยนมีแค่ชั้นฮาร์ดแวร์: ฟังก์ชันส่งสัญญาณ/สแกน, AES (PHY6222 มี AES ในตัว), GATT และแฟลช
ตรรกะโปรโตคอลทั้งหมดใช้ต่อได้เหมือนเดิม ไม่ต้องแก้แอป

## บอกชั้น (ในตึก)
- ใช้บารอมิเตอร์ในมือถือ: ความดันอากาศของคนที่ได้ยินสติ๊กเกอร์ เทียบกับมือถือเรา → "อยู่สูงกว่าคุณ ~2 ชั้น"
- แสดงเฉพาะเมื่อพิกัดนั้นเป็นอาคารในข้อมูล OpenStreetMap, รายงานใหม่ไม่เกิน 20 นาที และต่อเน็ตได้
- ไม่มีตึก / ไม่มีเน็ต / มือถือไม่มีบารอมิเตอร์ = ไม่แสดงชั้น
- ความแม่น ~±1 ชั้น (เซ็นเซอร์มือถือแต่ละรุ่นต่างกันเล็กน้อย)
