#!/usr/bin/env python3
"""จำลองโปรโตคอล v2 (ชิป + แอป) บนคอมพิวเตอร์ เพื่อเช็กว่าตรรกะสิทธิ์ถูกต้อง

ใช้: pip install cryptography && python3 tools/protocol_test.py
ไม่ต้องมีฮาร์ดแวร์ ใช้ทดสอบหลังแก้โปรโตคอลทุกครั้ง
"""
import os

from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

UNSYNCED = 0xFFFFFFFF
NO_SLOT = 0xFF
OWNER, OPERATOR = 1, 2
(FIND, SET_TIME, SET_MODE, ROTATE, SET_FIXED, DFU, CLAIM, ADD_OP, REMOVE, TRANSFER,
 LEAVE, REKEY, WHOAMI, GET_TK) = range(1, 15)


def aes(k, b):
    e = Cipher(algorithms.AES(k), modes.ECB()).encryptor()
    return e.update(b) + e.finalize()


def derive(k, label):
    return aes(k, bytes([label]) + bytes(15))


def xor(a, b):
    return bytes(x ^ y for x, y in zip(a, b))


def block(epoch, off):
    return epoch.to_bytes(4, "big") + off.to_bytes(4, "big") + bytes(8)


class Chip:
    """ตรรกะเดียวกับ firmware/src/main.c"""

    def __init__(self, seed):
        self.seed = seed
        self.reset()

    def reset(self):
        self.track = self.seed
        self.slots = [None] * 4  # (role, order, key)
        self.next_order = 1

    def claimed(self):
        return any(self.slots)

    def adv(self):
        ids = aes(derive(self.track, 1), block(UNSYNCED, 0))
        tags = [aes(derive(s[2], 1), block(UNSYNCED, 0))[:6] if s else os.urandom(6)
                for s in self.slots]
        return ids, tags

    def write(self, nonce, msg):
        m, penc, mac = msg[:16], msg[16:32], msg[32:]
        cmd, slot = m[0], m[1]
        if slot == NO_SLOT:
            if cmd != CLAIM or self.claimed():
                raise PermissionError("claimed")
            kmac, kenc, role = derive(self.seed, 4), derive(self.seed, 6), 0
        else:
            if slot >= 4 or not self.slots[slot]:
                raise PermissionError("no slot")
            k = self.slots[slot][2]
            kmac, kenc, role = derive(k, 2), derive(k, 5), self.slots[slot][0]
        if aes(kmac, xor(aes(kmac, xor(nonce, m)), penc)) != mac:
            raise PermissionError("bad mac")
        if cmd in (ADD_OP, REMOVE, TRANSFER) and role != OWNER:
            raise PermissionError("owner only")
        if cmd in (WHOAMI, GET_TK):
            plain = bytes([role, slot] + [s[0] if s else 0 for s in self.slots]) + bytes(10) \
                if cmd == WHOAMI else self.track
            n2 = bytes([nonce[0] ^ 0x80]) + nonce[1:]
            return xor(plain, aes(kenc, n2))
        p = xor(penc, aes(kenc, nonce))
        s = m[2]
        if cmd == CLAIM:
            self.slots[0] = (OWNER, self.next_order, p)
            self.next_order += 1
        elif cmd == ADD_OP and not self.slots[s]:
            self.slots[s] = (OPERATOR, self.next_order, p)
            self.next_order += 1
        elif cmd == REMOVE and s != slot:
            self.slots[s] = None
        elif cmd == TRANSFER and self.slots[s] and self.slots[s][0] == OPERATOR:
            self.slots[s] = (OWNER,) + self.slots[s][1:]
            self.slots[slot] = (OPERATOR,) + self.slots[slot][1:]
        elif cmd == LEAVE:
            was_owner = self.slots[slot][0] == OWNER
            self.slots[slot] = None
            if was_owner:
                ops = [(x[1], i) for i, x in enumerate(self.slots) if x and x[0] == OPERATOR]
                if ops:
                    i = min(ops)[1]
                    self.slots[i] = (OWNER,) + self.slots[i][1:]
                else:
                    self.reset()
        elif cmd == REKEY:
            self.track = p
        return None


class App:
    """ตรรกะเดียวกับ app/lib/main.dart"""

    def __init__(self, role, track=b"", seed=None, slot=NO_SLOT, key=None):
        self.role, self.track, self.seed, self.slot, self.key = role, track, seed, slot, key

    def finds(self, chip):
        ids, tags = chip.adv()
        if self.track and aes(derive(self.track, 1), block(UNSYNCED, 0)) == ids:
            return True
        return bool(self.key and self.slot < 4 and
                    aes(derive(self.key, 1), block(UNSYNCED, 0))[:6] == tags[self.slot])

    def send(self, chip, cmd, args=b"", payload=bytes(16), claim=False):
        nonce = os.urandom(16)
        if claim:
            kmac, kenc, slot = derive(self.seed, 4), derive(self.seed, 6), NO_SLOT
        else:
            kmac, kenc, slot = derive(self.key, 2), derive(self.key, 5), self.slot
        m = (bytes([cmd, slot]) + args).ljust(16, b"\0")
        penc = xor(payload, aes(kenc, nonce))
        mac = aes(kmac, xor(aes(kmac, xor(nonce, m)), penc))
        r = chip.write(nonce, m + penc + mac)
        if r is not None:
            n2 = bytes([nonce[0] ^ 0x80]) + nonce[1:]
            return xor(r, aes(kenc, n2))
        return None

    def sync(self, chip):
        who = self.send(chip, WHOAMI)
        self.role = "owner" if who[0] == OWNER else "operator"
        self.track = self.send(chip, GET_TK)


def expect_denied(f):
    try:
        f()
    except PermissionError:
        return
    raise AssertionError("ควรถูกปฏิเสธแต่ผ่าน")


def main():
    seed = os.urandom(16)
    chip = Chip(seed)

    # 1) คนแรกสแกน QR บนสติ๊กเกอร์ → Owner แล้วเปลี่ยนกุญแจติดตาม
    a = App("unclaimed", track=seed, seed=seed)
    assert a.finds(chip)
    a.key = os.urandom(16)
    a.send(chip, CLAIM, payload=a.key, claim=True)
    a.role, a.slot = "owner", 0
    a.send(chip, REKEY, payload=os.urandom(16))
    a.sync(chip)
    assert a.role == "owner" and a.finds(chip)

    # 2) คนที่สองสแกน QR เดิม → อ้างสิทธิ์ไม่ได้ และติดตามไม่ได้
    thief = App("unclaimed", track=seed, seed=seed)
    expect_denied(lambda: thief.send(chip, CLAIM, payload=os.urandom(16), claim=True))
    assert not thief.finds(chip)

    # 3) Owner เชิญ Operator (B) และ Member (C)
    kb = os.urandom(16)
    a.send(chip, ADD_OP, bytes([1]), kb)
    b = App("operator", slot=1, key=kb)
    assert b.finds(chip)          # หาเจอด้วยป้าย admin แม้ยังไม่มีกุญแจติดตาม
    b.sync(chip)
    assert b.track == a.track
    c = App("member", track=a.track)
    assert c.finds(chip)

    # 4) Member สั่งงานไม่ได้, Operator ทำคำสั่งของ Owner ไม่ได้
    expect_denied(lambda: App("x", slot=1, key=os.urandom(16)).send(chip, FIND))
    expect_denied(lambda: b.send(chip, ADD_OP, bytes([2]), os.urandom(16)))

    # 5) Operator เปลี่ยนกุญแจติดตาม → Member หลุด แต่ Owner ยังหาเจอและซิงก์ได้
    b.send(chip, REKEY, payload=os.urandom(16))
    assert not c.finds(chip)
    assert a.finds(chip)
    a.sync(chip)
    assert a.track == chip.track

    # 6) Owner โอนสิทธิ์ให้ B
    a.send(chip, TRANSFER, bytes([1]))
    a.sync(chip)
    b.sync(chip)
    assert a.role == "operator" and b.role == "owner"

    # 7) Owner (B) ถอนตัว → A (Operator ที่เหลือ) ได้เป็น Owner
    b.send(chip, LEAVE)
    expect_denied(lambda: b.send(chip, FIND))
    a.sync(chip)
    assert a.role == "owner"

    # 8) Owner คนสุดท้ายถอนตัว → รีเซ็ตกลับไปใช้ QR บนสติ๊กเกอร์
    a.send(chip, LEAVE)
    assert not chip.claimed() and chip.track == seed
    new = App("unclaimed", track=seed, seed=seed)
    assert new.finds(chip)
    new.key = os.urandom(16)
    new.send(chip, CLAIM, payload=new.key, claim=True)

    print("ผ่านทุกกรณี ✓ (8 สถานการณ์)")


if __name__ == "__main__":
    main()
