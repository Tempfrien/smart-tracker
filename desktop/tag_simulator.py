"""Smart Tracker — ให้คอมพิวเตอร์ Windows 10/11 ทำงานแทนสติ๊กเกอร์ 100%

ทำเหมือน firmware/src/main.c ทุกอย่าง:
  - ส่งสัญญาณรหัสหมุนเวียน (manufacturer data A7 02 + id16) และป้ายแอดมิน (service data FFF0)
  - GATT service เดียวกัน: nonce / cmd / resp พร้อมตรวจ MAC และสิทธิ์ Owner/Operator
  - คำสั่งครบ: FIND (เสียงบี๊บจากคอม), SET_TIME, SET_MODE (ล่องหน), ROTATE, SET_FIXED,
    CLAIM, ADD_OPERATOR, REMOVE_ADMIN, TRANSFER_OWNER, LEAVE, REKEY, WHOAMI, GET_TRACKKEY
  - โหมดล่องหน: หยุดส่งสัญญาณ ฟังสัญญาณเรียก (A8) แล้วตื่น 120 วินาที

ต่างจากของจริงเรื่องเดียว: Windows ส่งสัญญาณรหัสกับ GATT แยกกันคนละชุด
แอปจึงหาเครื่องที่มี GATT service ของเราเองตอนจะส่งคำสั่ง (แอปเวอร์ชันใหม่ทำให้แล้ว)

ใช้: pip install bless bleak cryptography qrcode[pil] pillow
      winrt-runtime winrt-Windows.Devices.Bluetooth.Advertisement winrt-Windows.Storage.Streams
     python desktop/tag_simulator.py
"""
from __future__ import annotations

import asyncio
import json
import os
import secrets
import sys
import threading
import time
from pathlib import Path

from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

COMPANY_ID = 0xFFFF
SVC_UUID16 = 0xFFF0
MAGIC_ADV, MAGIC_CALL, MAGIC_ADMIN, PROTO = 0xA7, 0xA8, 0xA9, 0x02
ROT_PERIOD_S = 86400
UNSYNCED = 0xFFFFFFFF
MAX_ADMINS = 4
NO_SLOT = 0xFF
OWNER, OPERATOR = 1, 2
LISTEN_EVERY_S, AWAKE_S = 30, 120
(FIND, SET_TIME, SET_MODE, ROTATE, SET_FIXED, DFU, CLAIM, ADD_OP, REMOVE, TRANSFER,
 LEAVE, REKEY, WHOAMI, GET_TK) = range(1, 15)
CMD_NAMES = {FIND: "FIND (ส่งเสียง)", SET_TIME: "ตั้งเวลา", SET_MODE: "เปลี่ยนโหมด", ROTATE: "หมุนรหัส",
             SET_FIXED: "ล็อกรหัส", DFU: "อัปเดต", CLAIM: "อ้างสิทธิ์ (Claim)", ADD_OP: "เพิ่ม Operator",
             REMOVE: "ถอดสิทธิ์", TRANSFER: "โอน Owner", LEAVE: "ออกจากแท็ก", REKEY: "เปลี่ยนกุญแจติดตาม",
             WHOAMI: "ถามบทบาท", GET_TK: "ขอกุญแจติดตาม"}

SVC = "7a1e0001-5a17-4e2b-9c3d-1f2e3d4c5b6a"
NONCE_CHR = "7a1e0002-5a17-4e2b-9c3d-1f2e3d4c5b6a"
CMD_CHR = "7a1e0003-5a17-4e2b-9c3d-1f2e3d4c5b6a"
RESP_CHR = "7a1e0004-5a17-4e2b-9c3d-1f2e3d4c5b6a"

STORE = Path.home() / ".smart_tracker" / "sim_tag.json"


def aes(k: bytes, b: bytes) -> bytes:
    e = Cipher(algorithms.AES(bytes(k)), modes.ECB()).encryptor()
    return e.update(bytes(b)) + e.finalize()


def derive(k: bytes, label: int) -> bytes:
    return aes(k, bytes([label]) + bytes(15))


def xor(a: bytes, b: bytes) -> bytes:
    return bytes(x ^ y for x, y in zip(a, b))


class Denied(Exception):
    pass


# ===================== ตรรกะของชิป (ไม่เกี่ยวกับ Bluetooth ทดสอบได้ทุกเครื่อง) =====================
class TagCore:
    def __init__(self, path: Path | None = STORE):
        self.path = path
        self.lock = threading.RLock()
        self.log: list[str] = []
        self.on_change = lambda: None
        self.on_find = lambda: None
        self.nonce = os.urandom(16)
        self.resp = bytes(16)
        self.time_offset: float | None = None   # unix ของแอป - เวลาคอม
        self.awake_until = 0.0
        data = None
        if path and path.exists():
            try:
                data = json.loads(path.read_text("utf-8"))
            except Exception:
                data = None
        if data:
            self.seed = bytes.fromhex(data["seed"])
            self.cfg = data["cfg"]
        else:
            self.seed = secrets.token_bytes(16)
            self.factory_reset(log=False)

    # ---------- เก็บค่า ----------
    def factory_reset(self, log: bool = True) -> None:
        self.cfg = {"track": self.seed.hex(), "rot_offset": 0, "fixed": 0, "fixed_epoch": UNSYNCED,
                    "mode": 0, "next_order": 1, "slots": [None] * MAX_ADMINS}
        self.save()
        if log:
            self.note("รีเซ็ตกลับเป็นค่าเริ่มต้น: QR บนสติ๊กเกอร์ใช้ได้อีกครั้ง")

    def new_seed(self) -> None:
        self.seed = secrets.token_bytes(16)
        self.factory_reset(log=False)
        self.note("สร้าง seed ใหม่แล้ว (เหมือนได้สติ๊กเกอร์ใบใหม่)")

    def save(self) -> None:
        if self.path:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            self.path.write_text(json.dumps({"seed": self.seed.hex(), "cfg": self.cfg}), "utf-8")

    def note(self, msg: str) -> None:
        self.log.append(time.strftime("%H:%M:%S ") + msg)
        del self.log[:-200]
        self.on_change()

    # ---------- สถานะ ----------
    @property
    def track(self) -> bytes:
        return bytes.fromhex(self.cfg["track"])

    @property
    def slots(self) -> list:
        return self.cfg["slots"]

    def claimed(self) -> bool:
        return any(self.slots)

    def now_unix(self) -> int | None:
        return None if self.time_offset is None else int(time.time() + self.time_offset)

    def raw_epoch(self) -> int:
        n = self.now_unix()
        return UNSYNCED if n is None else n // ROT_PERIOD_S

    def epoch(self) -> int:
        return self.cfg["fixed_epoch"] if self.cfg["fixed"] else self.raw_epoch()

    def stealth(self) -> bool:
        return self.cfg["mode"] == 1

    def advertising(self) -> bool:
        return not self.stealth() or time.time() < self.awake_until

    def adv_payloads(self) -> tuple[bytes, bytes]:
        """คืน (manufacturer data ไม่รวม company id, service data ไม่รวม UUID)"""
        block = self.epoch().to_bytes(4, "big") + self.cfg["rot_offset"].to_bytes(4, "big") + bytes(8)
        ident = aes(derive(self.track, 1), block)
        tags = b""
        for s in self.slots:
            tags += aes(derive(bytes.fromhex(s["key"]), 1), block)[:6] if s else os.urandom(6)
        return bytes([MAGIC_ADV, PROTO]) + ident, bytes([MAGIC_ADMIN]) + tags

    # ---------- GATT ----------
    def read(self, uuid: str) -> bytes:
        uuid = uuid.lower()
        if uuid == NONCE_CHR:
            return self.nonce
        if uuid == RESP_CHR:
            return self.resp
        return b""

    def write(self, uuid: str, msg: bytes) -> None:
        if uuid.lower() != CMD_CHR:
            return
        with self.lock:
            try:
                self._write(bytes(msg))
            except Denied as e:
                self.note(f"ปฏิเสธคำสั่ง: {e}")
                raise

    def _write(self, msg: bytes) -> None:
        if len(msg) != 48:
            raise Denied("ความยาวข้อมูลผิด")
        used, self.nonce = self.nonce, os.urandom(16)   # nonce ใช้ได้ครั้งเดียว
        m, penc, mac = msg[:16], msg[16:32], msg[32:]
        cmd, slot = m[0], m[1]
        if slot == NO_SLOT:
            if cmd != CLAIM or self.claimed():
                raise Denied("มีเจ้าของแล้ว")
            kmac, kenc, role = derive(self.seed, 4), derive(self.seed, 6), 0
        else:
            if slot >= MAX_ADMINS or not self.slots[slot]:
                raise Denied("ไม่มีสิทธิ์ในช่องนี้")
            k = bytes.fromhex(self.slots[slot]["key"])
            kmac, kenc, role = derive(k, 2), derive(k, 5), self.slots[slot]["role"]
        if aes(kmac, xor(aes(kmac, xor(used, m)), penc)) != mac:
            raise Denied("รหัสยืนยันไม่ถูกต้อง")
        if cmd in (ADD_OP, REMOVE, TRANSFER) and role != OWNER:
            raise Denied("คำสั่งนี้เฉพาะ Owner")

        who = "QR สติ๊กเกอร์" if slot == NO_SLOT else ("Owner" if role == OWNER else "Operator") + f" ช่อง {slot}"
        if cmd in (WHOAMI, GET_TK):
            plain = (bytes([role, slot] + [s["role"] if s else 0 for s in self.slots]) + bytes(10)
                     if cmd == WHOAMI else self.track)
            self.resp = xor(plain, aes(kenc, bytes([used[0] ^ 0x80]) + used[1:]))
            return
        p = xor(penc, aes(kenc, used))
        self._apply(cmd, m, p, slot)
        if cmd != SET_TIME:
            self.note(f"{who}: {CMD_NAMES.get(cmd, cmd)}")

    def _apply(self, cmd: int, m: bytes, p: bytes, me: int) -> None:
        s, c = m[2], self.cfg
        if cmd == FIND:
            self.on_find()
        elif cmd == SET_TIME:
            self.time_offset = int.from_bytes(m[2:6], "big") - time.time()
        elif cmd == SET_MODE:
            c["mode"] = 1 if m[2] else 0
        elif cmd == ROTATE:
            c["rot_offset"] += 1
        elif cmd == SET_FIXED:
            c["fixed_epoch"], c["fixed"] = self.raw_epoch(), 1 if m[2] else 0
        elif cmd == CLAIM and not self.claimed():
            self.slots[0] = {"role": OWNER, "order": c["next_order"], "key": p.hex()}
            c["next_order"] += 1
        elif cmd == ADD_OP and s < MAX_ADMINS and not self.slots[s]:
            self.slots[s] = {"role": OPERATOR, "order": c["next_order"], "key": p.hex()}
            c["next_order"] += 1
        elif cmd == REMOVE and s < MAX_ADMINS and s != me:
            self.slots[s] = None
        elif cmd == TRANSFER and s < MAX_ADMINS and self.slots[s] and self.slots[s]["role"] == OPERATOR:
            self.slots[s]["role"], self.slots[me]["role"] = OWNER, OPERATOR
        elif cmd == LEAVE:
            was_owner = self.slots[me]["role"] == OWNER
            self.slots[me] = None
            if was_owner:
                ops = [(x["order"], i) for i, x in enumerate(self.slots) if x and x["role"] == OPERATOR]
                if ops:
                    self.slots[min(ops)[1]]["role"] = OWNER
                else:
                    self.save()
                    self.factory_reset()
                    return
        elif cmd == REKEY:
            c["track"], c["rot_offset"] = p.hex(), 0
        self.save()

    # ---------- โหมดล่องหน: สัญญาณเรียกจากมือถือ ----------
    def check_call(self, data: bytes) -> bool:
        """data = manufacturer data ไม่รวม company id: [A8][tokA 8][tokB 8]"""
        if len(data) < 17 or data[0] != MAGIC_CALL or not self.stealth() or self.advertising():
            return False
        k = derive(self.track, 3)
        hit = False
        n = self.now_unix()
        if n is not None:
            minute = n // 60
            hit = any(aes(k, (minute + d).to_bytes(4, "big") + bytes(12))[:8] == data[1:9] for d in (-1, 0, 1))
        else:
            hit = aes(k, UNSYNCED.to_bytes(4, "big") + bytes(12))[:8] == data[9:17]
        if hit:
            self.awake_until = time.time() + AWAKE_S
            self.note("ได้รับสัญญาณเรียก: ตื่นส่งสัญญาณ 120 วินาที")
        return hit


# ===================== Bluetooth ของ Windows =====================
class Radio:
    """ส่งสัญญาณ + GATT server + ฟังสัญญาณเรียก ในเธรด asyncio แยก"""

    def __init__(self, core: TagCore):
        self.core = core
        self.status = "กำลังเริ่ม Bluetooth…"
        self.gatt_ok = False
        self.adv_ok = False
        self.admin_adv_ok = False
        self.loop = asyncio.new_event_loop()
        self._pubs: list = []
        self._last_payload = None
        threading.Thread(target=self._run, daemon=True).start()

    def _run(self) -> None:
        asyncio.set_event_loop(self.loop)
        self.loop.run_until_complete(self._main())

    async def _main(self) -> None:
        errors = []
        try:
            await self._start_gatt()
            self.gatt_ok = True
        except Exception as e:
            errors.append(f"รับคำสั่ง: {type(e).__name__}: {e}")
        try:
            await self._start_listener()
        except Exception as e:
            errors.append(f"ฟังสัญญาณเรียก: {type(e).__name__}: {e}")
        while True:
            try:
                self._update_adv()
            except Exception as e:
                self.adv_ok = False
                self._last_payload = None
                msg = f"ส่งสัญญาณ: {type(e).__name__}: {e}"
                errors = [x for x in errors if not x.startswith("ส่งสัญญาณ")] + [msg]
            parts = []
            parts.append("ส่งสัญญาณ ✓" if self.adv_ok else ("ล่องหน (เงียบ)" if not self.core.advertising() else "ส่งสัญญาณ ✗"))
            parts.append("รับคำสั่ง ✓" if self.gatt_ok else "รับคำสั่ง ✗")
            self.status = "   ".join(parts) + ("\n" + "\n".join(errors) if errors else "")
            await asyncio.sleep(1)

    # ----- GATT (ใช้ไลบรารี bless) -----
    async def _start_gatt(self) -> None:
        from bless import BlessServer, GATTAttributePermissions as Perm, GATTCharacteristicProperties as Prop

        core = self.core
        server = BlessServer(name="SmartTag", loop=self.loop)

        def on_read(characteristic, **kwargs):
            return bytearray(core.read(str(characteristic.uuid)))

        def on_write(characteristic, value, **kwargs):
            try:
                core.write(str(characteristic.uuid), bytes(value))
            except Denied:
                pass   # ปฏิเสธแล้ว: ไม่ทำอะไร แอปจะอ่านคำตอบไม่ออก

        server.read_request_func = on_read
        server.write_request_func = on_write
        await server.add_new_service(SVC)
        rp, wp = Perm.readable, Perm.writeable
        await server.add_new_characteristic(SVC, NONCE_CHR, Prop.read, None, rp)
        await server.add_new_characteristic(SVC, CMD_CHR, Prop.write, None, wp)
        await server.add_new_characteristic(SVC, RESP_CHR, Prop.read, None, rp)
        await server.start()
        self.server = server

    # ----- ส่งสัญญาณรหัส (WinRT publisher) -----
    def _update_adv(self) -> None:
        from winrt.windows.devices.bluetooth.advertisement import (
            BluetoothLEAdvertisementDataSection, BluetoothLEAdvertisementPublisher,
            BluetoothLEManufacturerData)
        from winrt.windows.storage.streams import DataWriter

        def buf(b: bytes):
            w = DataWriter()
            try:
                w.write_bytes(bytes(b))
            except TypeError:
                try:
                    from winrt.system import Array
                except ImportError:
                    from bleak_winrt.system import Array
                w.write_bytes(Array("B", bytes(b)))
            return w.detach_buffer()

        want = self.core.advertising()
        mfg, svc = self.core.adv_payloads() if want else (None, None)
        key = (want, mfg[:18] if mfg else None)
        if key == self._last_payload:
            return
        for p in self._pubs:
            p.stop()
        self._pubs = []
        self._last_payload = key
        self.adv_ok = False
        if not want:
            return

        p1 = BluetoothLEAdvertisementPublisher()
        md = BluetoothLEManufacturerData()
        md.company_id = COMPANY_ID
        md.data = buf(mfg)
        p1.advertisement.manufacturer_data.append(md)
        p1.start()
        self._pubs.append(p1)
        self.adv_ok = True

        # ป้ายแอดมินยาว 29 ไบต์ ต้องใช้ extended advertising (Windows บางเครื่องไม่รองรับ ข้ามได้)
        try:
            p2 = BluetoothLEAdvertisementPublisher()
            p2.use_extended_advertisement = True
            sec = BluetoothLEAdvertisementDataSection()
            sec.data_type = 0x16
            sec.data = buf(SVC_UUID16.to_bytes(2, "little") + svc)
            p2.advertisement.data_sections.append(sec)
            p2.start()
            self._pubs.append(p2)
            self.admin_adv_ok = True
        except Exception:
            self.admin_adv_ok = False

    # ----- ฟังสัญญาณเรียก (bleak) -----
    async def _start_listener(self) -> None:
        from bleak import BleakScanner

        def cb(device, adv):
            d = adv.manufacturer_data.get(COMPANY_ID)
            if d and self.core.check_call(bytes(d)):
                self._last_payload = None

        self.scanner = BleakScanner(detection_callback=cb)
        await self.scanner.start()


# ===================== หน้าจอ =====================
def beep_async(core: TagCore) -> None:
    def run():
        try:
            import winsound
            for _ in range(10):
                winsound.Beep(2700, 200)
                time.sleep(0.15)
        except Exception:
            for _ in range(10):
                print("\a", end="", flush=True)
                time.sleep(0.35)
    threading.Thread(target=run, daemon=True).start()


def main() -> None:
    import tkinter as tk
    from tkinter import messagebox

    core = TagCore()
    root = tk.Tk()
    root.title("Smart Tracker — คอมพิวเตอร์แทนสติ๊กเกอร์")
    root.geometry("760x560")
    flash = {"until": 0.0}

    def on_find():
        flash["until"] = time.time() + 6
        beep_async(core)
    core.on_find = on_find

    radio = Radio(core) if sys.platform == "win32" else None

    left = tk.Frame(root, padx=10, pady=10)
    right = tk.Frame(root, padx=10, pady=10)
    right.pack(side="right", fill="y")
    left.pack(side="left", fill="both", expand=True)

    qr_label = tk.Label(right)
    qr_label.pack()
    tk.Label(right, text="QR บนสติ๊กเกอร์\n(ให้แอปสแกนตอนเพิ่มแท็ก)", justify="center").pack()
    seed_var = tk.StringVar()
    tk.Entry(right, textvariable=seed_var, width=36, state="readonly", justify="center").pack(pady=4)

    def draw_qr():
        code = "TRK1:" + core.seed.hex()
        seed_var.set(code)
        try:
            import qrcode
            from PIL import ImageTk
            img = qrcode.make(code).resize((240, 240))
            qr_label.img = ImageTk.PhotoImage(img)
            qr_label.config(image=qr_label.img)
        except Exception as e:
            qr_label.config(text=f"(แสดง QR ไม่ได้: {e})")
    draw_qr()

    def do_reset():
        if messagebox.askyesno("รีเซ็ต", "ลบ Owner/Operator ทั้งหมด แล้วกลับไปใช้ QR เดิม?"):
            with core.lock:
                core.factory_reset()
    def do_new():
        if messagebox.askyesno("สติ๊กเกอร์ใหม่", "สร้าง seed ใหม่? ทุกคนที่เพิ่มแท็กนี้ไว้จะหาไม่เจออีก"):
            with core.lock:
                core.new_seed()
            draw_qr()
    tk.Button(right, text="ทดสอบเสียง", command=on_find).pack(fill="x", pady=2)
    tk.Button(right, text="รีเซ็ตเป็นค่าเริ่มต้น", command=do_reset).pack(fill="x", pady=2)
    tk.Button(right, text="สร้างสติ๊กเกอร์ใบใหม่ (seed ใหม่)", command=do_new).pack(fill="x", pady=2)
    import updater
    updater.UpdateBar(root, right, "SmartTag-Simulator.exe").pack(side="bottom", fill="x", pady=(10, 0))

    big = tk.Label(left, text="", font=("Segoe UI", 20, "bold"))
    big.pack(anchor="w")
    info = tk.Label(left, text="", justify="left", anchor="w", font=("Segoe UI", 10))
    info.pack(anchor="w", fill="x")
    radio_lbl = tk.Label(left, text="", justify="left", anchor="w", fg="#555", wraplength=470)
    radio_lbl.pack(anchor="w", fill="x", pady=(6, 6))
    tk.Label(left, text="บันทึกคำสั่ง", anchor="w").pack(anchor="w")
    log = tk.Text(left, height=14, state="disabled")
    log.pack(fill="both", expand=True)
    shown = {"n": 0}

    def tick():
        with core.lock:
            if core.stealth() and not core.advertising() and core.awake_until:
                core.awake_until = 0
            ringing = time.time() < flash["until"]
            big.config(text="🔔 กำลังส่งเสียง!" if ringing else "🏷️ สติ๊กเกอร์จำลอง",
                       fg="#d00" if ringing and int(time.time() * 4) % 2 else "#000")
            names = {OWNER: "Owner", OPERATOR: "Operator"}
            rows = [f"ช่อง {i}: {names[s['role']]}" if s else f"ช่อง {i}: ว่าง" for i, s in enumerate(core.slots)]
            n = core.now_unix()
            mode = "ล่องหน" + (" (ตื่นอยู่)" if core.advertising() else " (เงียบ)") if core.stealth() else "ปกติ"
            info.config(text="\n".join([
                f"สถานะ: {'มีเจ้าของแล้ว' if core.claimed() else 'ยังไม่มีเจ้าของ (รอ Claim)'}",
                f"โหมด: {mode}    รหัสถูกล็อก: {'ใช่' if core.cfg['fixed'] else 'ไม่'}",
                f"เวลา: {'ยังไม่ตั้ง' if n is None else time.strftime('%d/%m %H:%M:%S', time.localtime(n))}",
                f"กุญแจติดตาม: {'ตรงกับ QR' if core.track == core.seed else 'เปลี่ยนแล้ว (QR ใช้ติดตามไม่ได้)'}",
                *rows]))
            new = core.log[shown["n"]:] if shown["n"] <= len(core.log) else core.log
            shown["n"] = len(core.log)
        if new:
            log.config(state="normal")
            for line in new:
                log.insert("end", line + "\n")
            log.see("end")
            log.config(state="disabled")
        radio_lbl.config(text=radio.status if radio else "โหมดทดสอบ (ไม่ใช่ Windows): ไม่มี Bluetooth")
        root.after(250, tick)
    tick()
    root.mainloop()


if __name__ == "__main__":
    main()
