#!/usr/bin/env python3
"""Smart Tracker — แอปคอมพิวเตอร์ (Windows / macOS / Linux)

ทำได้เหมือนแอปมือถือ: เพิ่มสติ๊กเกอร์ด้วยรหัส, แสดงระยะ, อ้างสิทธิ์ Owner, ส่งเสียง,
โหมดล่องหน, เชิญ Member/Operator (แสดง QR), เปลี่ยนกุญแจติดตาม, โอน/ถอนสิทธิ์
ทำไม่ได้: สแกน QR ด้วยกล้อง (ให้วางรหัสแทน) และเรียกสติ๊กเกอร์ในโหมดล่องหน

โปรโตคอลตรงกับ firmware/src/main.c และ app/lib/main.dart
ต้องใช้: pip install -r requirements.txt  แล้วรัน  python tracker_desktop.py
"""
from __future__ import annotations

import asyncio
import json
import secrets
import threading
import time
from dataclasses import asdict, dataclass, field, fields
from pathlib import Path

from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

import updater

# ===================== โปรโตคอล =====================
COMPANY_ID = 0xFFFF
SVC_DATA_UUID = "0000fff0-0000-1000-8000-00805f9b34fb"
MAGIC_ADV, MAGIC_ADMIN = 0xA7, 0xA9
ROT_PERIOD = 86400
UNSYNCED = 0xFFFFFFFF
MAX_ADMINS, TAG_LEN, NO_SLOT = 4, 6, 0xFF
SVC_UUID = "7a1e0001-5a17-4e2b-9c3d-1f2e3d4c5b6a"
NONCE_CHR = "7a1e0002-5a17-4e2b-9c3d-1f2e3d4c5b6a"
CMD_CHR = "7a1e0003-5a17-4e2b-9c3d-1f2e3d4c5b6a"
RESP_CHR = "7a1e0004-5a17-4e2b-9c3d-1f2e3d4c5b6a"

(FIND, SET_TIME, SET_MODE, ROTATE, SET_FIXED, DFU_ENABLE, CLAIM, ADD_OPERATOR, REMOVE_ADMIN,
 TRANSFER_OWNER, LEAVE, REKEY, WHOAMI, GET_TRACKKEY) = range(1, 15)
ROLE_NONE, ROLE_OWNER, ROLE_OPERATOR = 0, 1, 2
ROLE_NAMES = {"owner": "Owner", "operator": "Operator", "member": "Member", "unclaimed": "ยังไม่มีเจ้าของ"}

STORE = Path.home() / ".smart_tracker" / "tags.json"


def aes(key: bytes, block16: bytes) -> bytes:
    enc = Cipher(algorithms.AES(key), modes.ECB()).encryptor()
    return enc.update(block16) + enc.finalize()


def derive(key: bytes, label: int) -> bytes:
    return aes(key, bytes([label]) + bytes(15))


def xor(a: bytes, b: bytes) -> bytes:
    return bytes(x ^ y for x, y in zip(a, b))


def be32(v: int) -> bytes:
    return (v & 0xFFFFFFFF).to_bytes(4, "big")


def epoch_block(epoch: int, offset: int) -> bytes:
    return be32(epoch) + be32(offset) + bytes(8)


def now() -> int:
    return int(time.time())


def est_distance(rssi: float, tx: float, n: float = 2.5) -> float:
    """log-distance path loss: d = 10^((tx - rssi) / (10n))"""
    return 10 ** ((tx - rssi) / (10 * n))


@dataclass
class Tag:
    id: str
    name: str
    role: str                      # unclaimed | owner | operator | member
    track: str = ""                # กุญแจติดตาม (hex)
    seed: str | None = None        # seed บนสติ๊กเกอร์ ใช้ตอนอ้างสิทธิ์
    admin: str | None = None       # กุญแจส่วนตัว Owner/Operator
    slot: int = NO_SLOT
    slot_roles: list = field(default_factory=lambda: [0] * MAX_ADMINS)
    op_names: dict = field(default_factory=dict)   # "ช่อง" -> ชื่อ
    op_keys: dict = field(default_factory=dict)    # "ช่อง" -> กุญแจ (ไว้แสดง QR เชิญซ้ำ)
    rot_offset: int = 0
    fixed: bool = False
    fixed_epoch: int = UNSYNCED
    stealth: bool = False
    tx1m: float = -59.0

    @property
    def is_admin(self) -> bool:
        return self.role in ("owner", "operator")

    @property
    def is_owner(self) -> bool:
        return self.role == "owner"

    def _epochs(self) -> set[int]:
        if self.fixed:
            return {UNSYNCED, self.fixed_epoch}
        e = now() // ROT_PERIOD
        return {UNSYNCED, e - 1, e, e + 1}

    def match_track(self, ident: bytes) -> int | None:
        """จับคู่รหัสหลัก [A7][ver][id 16] ด้วยกุญแจติดตาม"""
        if not self.track:
            return None
        k = derive(bytes.fromhex(self.track), 0x01)
        for off in (self.rot_offset, self.rot_offset + 1):
            for e in self._epochs():
                if aes(k, epoch_block(e, off)) == ident:
                    return off
        return None

    def match_admin(self, svc: bytes) -> int | None:
        """จับคู่ป้ายของ Owner/Operator ใน scan response [A9][tag 6 x 4]"""
        if not self.is_admin or not self.admin or self.slot >= MAX_ADMINS:
            return None
        start = 1 + self.slot * TAG_LEN
        want = svc[start:start + TAG_LEN]
        if len(want) < TAG_LEN:
            return None
        k = derive(bytes.fromhex(self.admin), 0x01)
        for off in (self.rot_offset, self.rot_offset + 1):
            for e in self._epochs():
                if aes(k, epoch_block(e, off))[:TAG_LEN] == want:
                    return off
        return None


def parse_code(code: str, name: str) -> Tag | None:
    """รหัสจาก QR: TRK1:<seed> (บนสติ๊กเกอร์) / TRKM:<กุญแจ> (Member) / TRKO:<ช่อง>:<กุญแจ> (Operator)"""
    parts = code.strip().split(":")
    tid = secrets.token_hex(8)
    try:
        if len(parts) == 2 and parts[0] == "TRK1" and len(bytes.fromhex(parts[1])) == 16:
            return Tag(tid, name, "unclaimed", track=parts[1].lower(), seed=parts[1].lower())
        if len(parts) == 2 and parts[0] == "TRKM" and len(bytes.fromhex(parts[1])) == 16:
            return Tag(tid, name, "member", track=parts[1].lower())
        if len(parts) == 3 and parts[0] == "TRKO" and len(bytes.fromhex(parts[2])) == 16:
            return Tag(tid, name, "operator", admin=parts[2].lower(), slot=int(parts[1]))
    except ValueError:
        return None
    return None


def build_msg(nonce: bytes, cmd: int, slot: int, args: bytes, payload: bytes | None,
              kmac: bytes, kenc: bytes) -> bytes:
    """M(16) | payload ⊕ AES(k_enc, nonce) | AES(k_mac, AES(k_mac, nonce ⊕ M) ⊕ P_enc)"""
    m = (bytes([cmd, slot]) + bytes(args)).ljust(16, b"\0")
    penc = xor(payload or bytes(16), aes(kenc, nonce))
    mac = aes(kmac, xor(aes(kmac, xor(nonce, m)), penc))
    return m + penc + mac


def decode_resp(resp: bytes, nonce: bytes, kenc: bytes) -> bytes:
    n2 = bytes([nonce[0] ^ 0x80]) + nonce[1:]
    return xor(resp, aes(kenc, n2))


async def run_commands(tag: Tag, link, cmds, claim: bool = False, sync: bool = True) -> None:
    """ส่งคำสั่งผ่าน link (มี read(uuid) / write(uuid, data)) — ใช้ได้ทั้ง BLE จริงและตัวจำลอง

    cmds: รายการ (รหัสคำสั่ง, args bytes, payload bytes หรือ None)
    """
    if claim:
        seed = bytes.fromhex(tag.seed)
        kmac, kenc, slot = derive(seed, 0x04), derive(seed, 0x06), NO_SLOT
    else:
        if not tag.is_admin:
            raise PermissionError("Member สั่งงานสติ๊กเกอร์ไม่ได้")
        ak = bytes.fromhex(tag.admin)
        kmac, kenc, slot = derive(ak, 0x02), derive(ak, 0x05), tag.slot
    seq = [] if claim else [(SET_TIME, be32(now()), None)]
    seq += list(cmds)
    if not claim and sync:
        seq += [(WHOAMI, b"", None), (GET_TRACKKEY, b"", None)]

    for code, args, payload in seq:
        nonce = bytes(await link.read(NONCE_CHR))
        await link.write(CMD_CHR, build_msg(nonce, code, slot, args, payload, kmac, kenc))
        if code in (WHOAMI, GET_TRACKKEY):
            plain = decode_resp(bytes(await link.read(RESP_CHR)), nonce, kenc)
            if code == WHOAMI:
                tag.role = "owner" if plain[0] == ROLE_OWNER else "operator"
                tag.slot_roles = list(plain[2:2 + MAX_ADMINS])
            elif plain.hex() != tag.track:
                tag.track = plain.hex()
                tag.rot_offset = 0
        else:
            await asyncio.sleep(0.25)  # ให้ชิปทำคำสั่งเสร็จก่อน


def friendly(err: Exception) -> str:
    text = str(err) or err.__class__.__name__
    low = text.lower()
    if "author" in low or "permission" in low or "0x08" in low or "not permitted" in low:
        return "สติ๊กเกอร์ปฏิเสธคำสั่ง (ไม่มีสิทธิ์ หรือถูกถอดสิทธิ์แล้ว)"
    if "not found" in low or "timeout" in low or "timed out" in low:
        return "เชื่อมต่อสติ๊กเกอร์ไม่ได้ ลองเข้าใกล้ขึ้นแล้วกดใหม่"
    return text


# ===================== Bluetooth + ข้อมูล =====================
class BleakLink:
    def __init__(self, client):
        self.client = client

    async def read(self, uuid: str) -> bytes:
        return bytes(await self.client.read_gatt_char(uuid))

    async def write(self, uuid: str, data: bytes) -> None:
        await self.client.write_gatt_char(uuid, data, response=True)


class Tracker:
    """เก็บรายการสติ๊กเกอร์ + สแกน Bluetooth ในเธรดแยก (GUI อ่านค่าไปแสดงเอง)"""

    def __init__(self, path: Path = STORE, start_loop: bool = True):
        self.path = path
        self.tags: list[Tag] = []
        self.seen: dict[str, dict] = {}
        self.status = "กำลังเริ่มสแกน Bluetooth…"
        self._lock = threading.Lock()
        self._syncing: set[str] = set()
        self.scanner = None
        self.loop = asyncio.new_event_loop()
        if start_loop:
            threading.Thread(target=self.loop.run_forever, daemon=True).start()

    def submit(self, coro):
        return asyncio.run_coroutine_threadsafe(coro, self.loop)

    def load(self) -> None:
        if self.path.exists():
            names = {f.name for f in fields(Tag)}
            raw = json.loads(self.path.read_text(encoding="utf-8"))
            self.tags = [Tag(**{k: v for k, v in d.items() if k in names}) for d in raw]

    def save(self) -> None:
        with self._lock:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            tmp = self.path.with_suffix(".tmp")
            tmp.write_text(json.dumps([asdict(t) for t in self.tags], ensure_ascii=False, indent=1),
                           encoding="utf-8")
            tmp.replace(self.path)

    async def start_scan(self) -> None:
        from bleak import BleakScanner
        if self.scanner is None:
            self.scanner = BleakScanner(detection_callback=self.on_adv)
        await self.scanner.start()
        self.status = "กำลังสแกน Bluetooth"

    async def stop_scan(self) -> None:
        if self.scanner is not None:
            await self.scanner.stop()

    def on_adv(self, device, adv) -> None:
        self.handle(device, adv.rssi, adv.manufacturer_data, adv.service_data)

    def handle(self, device, rssi: int, mfg: dict, svc_data: dict) -> None:
        m = mfg.get(COMPANY_ID)
        ident = bytes(m[2:18]) if m and len(m) >= 18 and m[0] == MAGIC_ADV else None
        svc = svc_data.get(SVC_DATA_UUID)
        svc = bytes(svc) if svc and svc[0] == MAGIC_ADMIN else None
        if ident is None and svc is None:
            return
        for t in list(self.tags):
            off = t.match_track(ident) if ident else None
            if off is None and svc:
                off = t.match_admin(svc)
            if off is None:
                continue
            if off != t.rot_offset:
                t.rot_offset = off
                self.save()
            s = self.seen.get(t.id)
            if s is None:
                self.seen[t.id] = {"device": device, "rssi": float(rssi), "at": time.time()}
            else:
                win = s.setdefault("recent", [])
                win.append(rssi)
                del win[:-15]
                med = sorted(win)[len(win) // 2]   # มัธยฐาน: ตัดค่ากระโดด
                s.update(device=device, rssi=s["rssi"] * 0.85 + med * 0.15, at=time.time())
            # Operator ที่เพิ่งได้รับเชิญยังไม่มีกุญแจติดตาม: ขอจากชิปเอง
            if t.is_admin and not t.track and t.id not in self._syncing:
                self._syncing.add(t.id)
                self.submit(self._auto_sync(t))

    async def _auto_sync(self, t: Tag) -> None:
        try:
            await self.exec(t, [])
        except Exception:
            pass
        finally:
            self._syncing.discard(t.id)

    async def exec(self, t: Tag, cmds, claim: bool = False, sync: bool = True) -> None:
        s = self.seen.get(t.id)
        if not s:
            raise RuntimeError("ยังไม่พบสัญญาณสติ๊กเกอร์ ลองเข้าใกล้ขึ้น")
        from bleak import BleakClient
        await self.stop_scan()
        try:
            try:
                async with BleakClient(s["device"], timeout=20) as client:
                    await run_commands(t, BleakLink(client), cmds, claim, sync)
            except Exception:
                # คอมพิวเตอร์จำลองสติ๊กเกอร์: GATT อยู่คนละสัญญาณกับรหัส ให้หาจาก service UUID
                from bleak import BleakScanner
                dev = await BleakScanner.find_device_by_filter(
                    lambda d, a: SVC_UUID in [u.lower() for u in a.service_uuids], timeout=8)
                if dev is None:
                    raise
                async with BleakClient(dev, timeout=20) as client:
                    await run_commands(t, BleakLink(client), cmds, claim, sync)
        finally:
            try:
                await self.start_scan()
            except Exception as e:  # สแกนต่อไม่ได้ ให้แสดงในแถบสถานะ
                self.status = f"สแกนต่อไม่ได้: {e}"
        self.save()

    async def claim(self, t: Tag) -> None:
        owner_key = secrets.token_bytes(16)
        try:
            await self.exec(t, [(CLAIM, b"", owner_key)], claim=True)
        except Exception as e:
            raise RuntimeError("สติ๊กเกอร์นี้มีเจ้าของแล้ว หรือเชื่อมต่อไม่ได้") from e
        t.role, t.slot, t.admin = "owner", 0, owner_key.hex()
        self.save()
        await asyncio.sleep(0.5)
        # เปลี่ยนกุญแจติดตามทันที: QR บนสติ๊กเกอร์จะใช้ติดตามไม่ได้อีก
        await self.exec(t, [(REKEY, b"", secrets.token_bytes(16))])


# ===================== หน้าจอ (tkinter) =====================
class App:
    def __init__(self, tracker: Tracker):
        import tkinter as tk
        from tkinter import messagebox, simpledialog, ttk
        self.tk, self.ttk, self.mb, self.sd = tk, ttk, messagebox, simpledialog
        self.tr = tracker
        self.busy = False
        self.root = tk.Tk()
        self.root.title("Smart Tracker")
        self.root.geometry("860x540")
        self.root.minsize(720, 460)
        self._setup_font()

        main = ttk.Frame(self.root, padding=12)
        main.pack(fill="both", expand=True)

        right = ttk.Frame(main, padding=(18, 0, 0, 0))
        right.pack(side="right", fill="y")
        self.dist = ttk.Label(right, text="—", font=(self.family, 34, "bold"))
        self.dist.pack(anchor="w")
        self.sub = ttk.Label(right, text="เลือกสติ๊กเกอร์ทางซ้าย", wraplength=260)
        self.sub.pack(anchor="w", pady=(0, 12))
        self.buttons = {}
        for key, text, cmd in (
            ("claim", "อ้างสิทธิ์เป็น Owner", self.claim),
            ("find", "ให้ส่งเสียง / กะพริบ", self.find),
            ("stealth", "เปิดโหมดล่องหน", self.toggle_stealth),
            ("member", "เชิญ Member (แสดง QR)", self.share_member),
            ("rekey", "เปลี่ยนกุญแจติดตาม", self.rekey),
            ("ops", "จัดการ Operator", self.manage_ops),
            ("calib", "ปรับเทียบระยะ (วางห่าง 1 เมตร)", self.calibrate),
            ("leave", "ถอนสิทธิ์ / ลบออก", self.leave),
        ):
            b = ttk.Button(right, text=text, command=cmd, width=30)
            b.pack(fill="x", pady=3)
            self.buttons[key] = b

        left = ttk.Frame(main)
        left.pack(side="left", fill="both", expand=True)
        self.tree = ttk.Treeview(left, columns=("role", "dist", "status"), show="tree headings")
        for col, text, width in (("#0", "ชื่อ", 190), ("role", "สิทธิ์", 120),
                                 ("dist", "ระยะ", 90), ("status", "สถานะ", 150)):
            self.tree.heading(col, text=text)
            self.tree.column(col, width=width, anchor="w")
        self.tree.pack(fill="both", expand=True)
        self.tree.bind("<<TreeviewSelect>>", lambda _e: self.refresh_panel())
        ttk.Button(left, text="+ เพิ่มสติ๊กเกอร์", command=self.add_tag).pack(anchor="w", pady=(8, 0))

        bottom = ttk.Frame(self.root, padding=(12, 4))
        bottom.pack(fill="x", side="bottom")
        self.update_bar = updater.UpdateBar(self.root, bottom, "SmartTracker.exe").pack(side="right")
        self.status = ttk.Label(bottom, text=self.tr.status, anchor="w")
        self.status.pack(side="left", fill="x", expand=True)
        self.message = ""

    # ---------- ทั่วไป ----------
    def _setup_font(self) -> None:
        from tkinter import font as tkfont
        families = set(tkfont.families(self.root))
        default = tkfont.nametofont("TkDefaultFont").actual("family")
        self.family = next((f for f in ("Leelawadee UI", "Tahoma", "Thonburi", "Noto Sans Thai",
                                        "Sarabun", "Loma") if f in families), default)
        for name in ("TkDefaultFont", "TkTextFont", "TkHeadingFont", "TkMenuFont"):
            try:
                tkfont.nametofont(name).configure(family=self.family, size=11)
            except self.tk.TclError:
                pass

    def selected(self) -> Tag | None:
        sel = self.tree.selection()
        return next((t for t in self.tr.tags if sel and t.id == sel[0]), None)

    def run(self, label: str, coro, on_ok=None) -> None:
        if self.busy:
            coro.close()
            return
        self.busy = True
        self.message = f"{label}…"
        fut = self.tr.submit(coro)

        def poll():
            if not fut.done():
                self.root.after(200, poll)
                return
            self.busy = False
            try:
                fut.result()
                self.message = f"{label} สำเร็จ"
                if on_ok:
                    on_ok()
            except Exception as e:  # แสดงข้อความที่อ่านเข้าใจ
                self.message = f"{label} ไม่สำเร็จ"
                self.mb.showerror("ไม่สำเร็จ", f"{label} ไม่สำเร็จ: {friendly(e)}", parent=self.root)
            self.refresh()
        poll()

    def tick(self) -> None:
        self.refresh()
        self.root.after(700, self.tick)

    def refresh(self) -> None:
        ids = {t.id for t in self.tr.tags}
        for iid in self.tree.get_children():
            if iid not in ids:
                self.tree.delete(iid)
        for t in self.tr.tags:
            s = self.tr.seen.get(t.id)
            if s is None:
                dist, status = "—", "ยังไม่พบสัญญาณ"
            else:
                ago = time.time() - s["at"]
                dist = f"~{est_distance(s['rssi'], t.tx1m):.1f} ม." if ago < 15 else "—"
                status = "พบสัญญาณ" if ago < 15 else f"เห็นล่าสุด {int(ago // 60)} นาทีก่อน"
            values = (ROLE_NAMES.get(t.role, t.role), dist, status)
            if self.tree.exists(t.id):
                self.tree.item(t.id, text=t.name, values=values)
            else:
                self.tree.insert("", "end", iid=t.id, text=t.name, values=values)
        self.status.configure(text=f"{self.tr.status}   {self.message}")
        self.refresh_panel()

    def refresh_panel(self) -> None:
        t = self.selected()
        state = {k: False for k in self.buttons}
        if t is None:
            self.dist.configure(text="—")
            self.sub.configure(text="เลือกสติ๊กเกอร์ทางซ้าย")
        else:
            s = self.tr.seen.get(t.id)
            fresh = s is not None and time.time() - s["at"] < 15
            self.dist.configure(text=f"~{est_distance(s['rssi'], t.tx1m):.1f} ม." if fresh else "—")
            self.sub.configure(text=f"{t.name} · {ROLE_NAMES.get(t.role, t.role)}"
                               + (f" · RSSI {s['rssi']:.0f} dBm" if fresh else " · กำลังค้นหา…"))
            state.update(claim=t.role == "unclaimed", find=t.is_admin, stealth=t.is_admin,
                         member=t.is_admin and bool(t.track), rekey=t.is_admin, ops=t.is_owner,
                         calib=s is not None, leave=True)
            self.buttons["stealth"].configure(text="ปิดโหมดล่องหน" if t.stealth else "เปิดโหมดล่องหน")
            self.buttons["leave"].configure(text="ถอนสิทธิ์ตัวเอง" if t.is_admin else "ลบออกจากแอป")
        for k, b in self.buttons.items():
            b.state(["!disabled"] if state[k] and not self.busy else ["disabled"])

    def show_qr(self, title: str, data: str, note: str) -> None:
        import qrcode
        from PIL import ImageTk
        tk, ttk = self.tk, self.ttk
        win = tk.Toplevel(self.root)
        win.title(title)
        img = qrcode.make(data, box_size=8, border=2)
        img = getattr(img, "get_image", lambda: img)()
        photo = ImageTk.PhotoImage(img.resize((280, 280)))
        label = ttk.Label(win, image=photo)
        label.image = photo
        label.pack(padx=20, pady=(20, 8))
        entry = ttk.Entry(win, width=48)
        entry.insert(0, data)
        entry.configure(state="readonly")
        entry.pack(padx=20)
        ttk.Label(win, text=note, wraplength=340).pack(padx=20, pady=8)

        def copy():
            self.root.clipboard_clear()
            self.root.clipboard_append(data)
        ttk.Button(win, text="คัดลอกรหัส", command=copy).pack(pady=(0, 16))

    # ---------- ปุ่ม ----------
    def add_tag(self) -> None:
        tk, ttk = self.tk, self.ttk
        win = tk.Toplevel(self.root)
        win.title("เพิ่มสติ๊กเกอร์")
        frm = ttk.Frame(win, padding=16)
        frm.pack(fill="both")
        ttk.Label(frm, text="ชื่อ").grid(row=0, column=0, sticky="w")
        name = ttk.Entry(frm, width=40)
        name.insert(0, "กระเป๋า")
        name.grid(row=1, column=0, pady=(0, 10))
        ttk.Label(frm, text="รหัสจาก QR (TRK1 / TRKM / TRKO) — วางได้ด้วย Ctrl+V").grid(row=2, column=0, sticky="w")
        code = ttk.Entry(frm, width=40)
        code.grid(row=3, column=0, pady=(0, 10))
        ttk.Label(frm, wraplength=320, text="QR ใต้แผ่นลอก = เป็น Owner · QR จาก Owner = เป็น Operator · "
                  "QR แชร์ = เป็น Member").grid(row=4, column=0, sticky="w")

        def save():
            t = parse_code(code.get(), name.get().strip() or "สติ๊กเกอร์")
            if t is None:
                self.mb.showerror("รหัสไม่ถูกต้อง", "ตรวจรหัสอีกครั้ง", parent=win)
                return
            self.tr.tags.append(t)
            self.tr.save()
            win.destroy()
            self.refresh()
        ttk.Button(frm, text="บันทึก", command=save).grid(row=5, column=0, pady=(12, 0), sticky="e")

    def claim(self) -> None:
        t = self.selected()
        if t:
            self.run("อ้างสิทธิ์", self.tr.claim(t))

    def find(self) -> None:
        t = self.selected()
        if t:
            self.run("สั่งส่งเสียง", self.tr.exec(t, [(FIND, b"", None)]))

    def toggle_stealth(self) -> None:
        t = self.selected()
        if not t:
            return
        new = not t.stealth

        def ok():
            t.stealth = new
            self.tr.save()
        self.run("เปลี่ยนโหมด", self.tr.exec(t, [(SET_MODE, bytes([1 if new else 0]), None)]), ok)

    def share_member(self) -> None:
        t = self.selected()
        if t and t.track:
            self.show_qr("เชิญเป็น Member", f"TRKM:{t.track}",
                         "คนที่สแกนจะดูตำแหน่งได้อย่างเดียว ถ้าจะยกเลิกสิทธิ์ ให้กด \"เปลี่ยนกุญแจติดตาม\"")

    def rekey(self) -> None:
        t = self.selected()
        if not t or not self.mb.askyesno(
                "เปลี่ยนกุญแจติดตาม",
                "Member ทุกคนจะติดตามไม่ได้จนกว่าจะได้ QR ใหม่ ส่วน Owner และ Operator ใช้ต่อได้ตามปกติ",
                parent=self.root):
            return
        self.run("เปลี่ยนกุญแจ", self.tr.exec(t, [(REKEY, b"", secrets.token_bytes(16))]), self.share_member)

    def calibrate(self) -> None:
        t = self.selected()
        s = self.tr.seen.get(t.id) if t else None
        if s:
            t.tx1m = s["rssi"]
            self.tr.save()
            self.message = "ปรับเทียบระยะแล้ว"

    def leave(self) -> None:
        t = self.selected()
        if not t:
            return
        last = t.is_owner and ROLE_OPERATOR not in t.slot_roles
        if not t.is_admin:
            body = "ลบสติ๊กเกอร์นี้ออกจากแอป"
        elif last:
            body = "ไม่มี Operator เหลืออยู่ สติ๊กเกอร์จะรีเซ็ตกลับไปใช้ QR บนสติ๊กเกอร์ และทุกคนหมดสิทธิ์"
        elif t.is_owner:
            body = "Operator ที่ถูกแต่งตั้งก่อนสุดจะเป็น Owner แทน และคุณจะยุ่งกับสติ๊กเกอร์นี้ไม่ได้อีก"
        else:
            body = "คุณจะยุ่งกับสติ๊กเกอร์นี้ไม่ได้อีก"
        if not self.mb.askyesno("ถอนสิทธิ์ตัวเอง", body, parent=self.root):
            return

        def remove():
            self.tr.tags.remove(t)
            self.tr.seen.pop(t.id, None)
            self.tr.save()
            self.refresh()
        if t.is_admin:
            self.run("ถอนสิทธิ์", self.tr.exec(t, [(LEAVE, b"", None)], sync=False), remove)
        else:
            remove()

    def manage_ops(self) -> None:
        t = self.selected()
        if not t or not t.is_owner:
            return
        tk, ttk = self.tk, self.ttk
        win = tk.Toplevel(self.root)
        win.title("จัดการ Operator")
        frm = ttk.Frame(win, padding=16)
        frm.pack(fill="both", expand=True)

        def rebuild():
            for w in frm.winfo_children():
                w.destroy()
            if ROLE_OPERATOR not in t.slot_roles:
                ttk.Label(frm, wraplength=380, text="แนะนำให้มี Operator สำรองอย่างน้อย 1 คน "
                          "ถ้ามือถือหายจะยังมีคนดูแลสติ๊กเกอร์ต่อได้").pack(anchor="w", pady=(0, 10))
            for i, role in enumerate(t.slot_roles):
                if role == ROLE_NONE:
                    continue
                row = ttk.Frame(frm)
                row.pack(fill="x", pady=3)
                me = i == t.slot
                label = "คุณ (Owner)" if me else f"{t.op_names.get(str(i), 'ไม่ทราบชื่อ')} (Operator ช่อง {i})"
                ttk.Label(row, text=label, width=30).pack(side="left")
                if me:
                    continue
                if str(i) in t.op_keys:
                    ttk.Button(row, text="QR เชิญ", command=lambda i=i: invite(i)).pack(side="left", padx=2)
                ttk.Button(row, text="โอน Owner", command=lambda i=i: transfer(i)).pack(side="left", padx=2)
                ttk.Button(row, text="ถอดสิทธิ์", command=lambda i=i: remove(i)).pack(side="left", padx=2)
            ttk.Button(frm, text="+ เพิ่ม Operator", command=add).pack(anchor="w", pady=(12, 0))

        def invite(i):
            self.show_qr(f"เชิญ {t.op_names.get(str(i), 'Operator')}", f"TRKO:{i}:{t.op_keys[str(i)]}",
                         "ให้ Operator สแกนต่อหน้าเท่านั้น ห้ามส่งรูปนี้ผ่านแชท")

        def add():
            free = [i for i, r in enumerate(t.slot_roles) if r == ROLE_NONE]
            if not free:
                self.mb.showinfo("เต็มแล้ว", f"มี Operator ได้สูงสุด {MAX_ADMINS - 1} คน", parent=win)
                return
            name = self.sd.askstring("เพิ่ม Operator", "ชื่อ", parent=win)
            if not name:
                return
            slot, key = free[0], secrets.token_bytes(16)

            def ok():
                t.op_names[str(slot)] = name
                t.op_keys[str(slot)] = key.hex()
                self.tr.save()
                rebuild()
                invite(slot)
            self.run("เพิ่ม Operator", self.tr.exec(t, [(ADD_OPERATOR, bytes([slot]), key)]), ok)

        def remove(i):
            def ok():
                t.op_names.pop(str(i), None)
                t.op_keys.pop(str(i), None)
                self.tr.save()
                rebuild()
            # คนที่ถูกถอดยังรู้กุญแจติดตามเดิม จึงเปลี่ยนกุญแจทันที
            self.run("ถอดสิทธิ์", self.tr.exec(
                t, [(REMOVE_ADMIN, bytes([i]), None), (REKEY, b"", secrets.token_bytes(16))]), ok)

        def transfer(i):
            if self.mb.askyesno("โอนสิทธิ์ Owner", "คุณจะกลายเป็น Operator ยืนยันไหม", parent=win):
                self.run("โอน Owner", self.tr.exec(t, [(TRANSFER_OWNER, bytes([i]), None)]), win.destroy)

        rebuild()

    def mainloop(self) -> None:
        fut = self.tr.submit(self.tr.start_scan())

        def check():
            if not fut.done():
                self.root.after(300, check)
                return
            try:
                fut.result()
            except Exception as e:
                self.tr.status = f"ใช้ Bluetooth ไม่ได้: {friendly(e)} (เปิด Bluetooth แล้วเปิดแอปใหม่)"
        check()
        self.tick()
        self.root.mainloop()


def main() -> None:
    tracker = Tracker()
    tracker.load()
    App(tracker).mainloop()


if __name__ == "__main__":
    main()
