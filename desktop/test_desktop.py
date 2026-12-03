#!/usr/bin/env python3
"""ทดสอบแอปคอมพิวเตอร์กับชิปจำลอง (ไม่ต้องมี Bluetooth): python test_desktop.py"""
import asyncio
import os
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent / "tools"))

import tracker_desktop as td  # noqa: E402
from protocol_test import Chip  # noqa: E402


class SimLink:
    """แทน BleakClient: คุยกับชิปจำลองแทนสัญญาณจริง"""

    def __init__(self, chip):
        self.chip, self.nonce, self.resp = chip, None, bytes(16)

    async def read(self, uuid):
        if uuid == td.NONCE_CHR:
            self.nonce = os.urandom(16)
            return self.nonce
        return self.resp

    async def write(self, uuid, data):
        r = self.chip.write(self.nonce, data)
        if r is not None:
            self.resp = r


def adv_of(chip):
    ids, tags = chip.adv()
    return ({td.COMPANY_ID: bytes([td.MAGIC_ADV, 0x02]) + ids},
            {td.SVC_DATA_UUID: bytes([td.MAGIC_ADMIN]) + b"".join(tags)})


def seen_by(tracker, chip, tag):
    tracker.seen.clear()
    tracker._syncing.add(tag.id)  # ไม่ให้ซิงก์อัตโนมัติระหว่างทดสอบ
    mfg, svc = adv_of(chip)
    tracker.handle("dev", -60, mfg, svc)
    return tag.id in tracker.seen


def denied(coro):
    try:
        asyncio.run(coro)
    except PermissionError:
        return True
    return False


def main():
    seed = os.urandom(16)
    chip = Chip(seed)
    link = SimLink(chip)
    tmp = Path(tempfile.mkdtemp()) / "tags.json"
    tr = td.Tracker(path=tmp, start_loop=False)
    run = lambda t, cmds, **kw: asyncio.run(td.run_commands(t, link, cmds, **kw))  # noqa: E731

    # 1) สแกน QR บนสติ๊กเกอร์ → เจอสัญญาณ → อ้างสิทธิ์ Owner → เปลี่ยนกุญแจ
    a = td.parse_code(f"TRK1:{seed.hex()}", "กระเป๋า")
    tr.tags = [a]
    assert seen_by(tr, chip, a)
    key_a = os.urandom(16)
    run(a, [(td.CLAIM, b"", key_a)], claim=True)
    a.role, a.slot, a.admin = "owner", 0, key_a.hex()
    run(a, [(td.REKEY, b"", os.urandom(16))])
    assert a.role == "owner" and bytes.fromhex(a.track) == chip.track and seen_by(tr, chip, a)

    # 2) คนที่สองสแกน QR เดิม: อ้างสิทธิ์ไม่ได้ และหาไม่เจอ
    thief = td.parse_code(f"TRK1:{seed.hex()}", "x")
    tr.tags = [thief]
    assert denied(td.run_commands(thief, link, [(td.CLAIM, b"", os.urandom(16))], claim=True))
    assert not seen_by(tr, chip, thief)

    # 3) เชิญ Operator ด้วย QR → หาเจอด้วยป้าย admin → ซิงก์ได้กุญแจติดตาม
    kb = os.urandom(16)
    run(a, [(td.ADD_OPERATOR, bytes([1]), kb)])
    b = td.parse_code(f"TRKO:1:{kb.hex()}", "แม่")
    tr.tags = [b]
    assert b.track == "" and seen_by(tr, chip, b)
    run(b, [])
    assert b.role == "operator" and b.track == a.track

    # 4) Member ดูตำแหน่งได้ แต่สั่งงานไม่ได้ / Operator ทำคำสั่งของ Owner ไม่ได้
    c = td.parse_code(f"TRKM:{a.track}", "เพื่อน")
    tr.tags = [c]
    assert seen_by(tr, chip, c)
    assert denied(td.run_commands(c, link, [(td.FIND, b"", None)]))
    assert denied(td.run_commands(b, link, [(td.ADD_OPERATOR, bytes([2]), os.urandom(16))]))

    # 5) Operator เปลี่ยนกุญแจ → Member หลุด, Owner ยังหาเจอแล้วซิงก์กุญแจใหม่
    run(b, [(td.REKEY, b"", os.urandom(16))])
    tr.tags = [c]
    assert not seen_by(tr, chip, c)
    tr.tags = [a]
    assert seen_by(tr, chip, a)
    run(a, [])
    assert bytes.fromhex(a.track) == chip.track

    # 6) โอน Owner ให้ B
    run(a, [(td.TRANSFER_OWNER, bytes([1]), None)])
    run(b, [])
    assert a.role == "operator" and b.role == "owner"

    # 7) Owner (B) ถอนตัว → A ได้เป็น Owner
    run(b, [(td.LEAVE, b"", None)], sync=False)
    assert denied(td.run_commands(b, link, [(td.FIND, b"", None)]))
    run(a, [])
    assert a.role == "owner"

    # 8) Owner คนสุดท้ายถอนตัว → รีเซ็ตกลับไปใช้ QR บนสติ๊กเกอร์
    run(a, [(td.LEAVE, b"", None)], sync=False)
    fresh = td.parse_code(f"TRK1:{seed.hex()}", "ใหม่")
    tr.tags = [fresh]
    assert seen_by(tr, chip, fresh)

    # 9) บันทึก/โหลดไฟล์ + รหัสผิดรูป
    tr.tags = [a, b, c, fresh]
    a.op_names["1"] = "แม่"
    tr.save()
    tr2 = td.Tracker(path=tmp, start_loop=False)
    tr2.load()
    assert [t.name for t in tr2.tags] == ["กระเป๋า", "แม่", "เพื่อน", "ใหม่"]
    assert tr2.tags[0].op_names == {"1": "แม่"}
    assert td.parse_code("hello", "x") is None and td.parse_code("TRKM:zz", "x") is None
    assert td.friendly(RuntimeError("ATT error 0x08 Insufficient Authorization")).startswith("สติ๊กเกอร์ปฏิเสธ")

    print("แอปคอมพิวเตอร์ผ่านทุกกรณี ✓ (9 สถานการณ์)")


if __name__ == "__main__":
    main()
