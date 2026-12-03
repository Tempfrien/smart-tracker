#!/usr/bin/env python3
"""สร้าง seed ใหม่ให้สติ๊กเกอร์ 1 ดวง

ผลลัพธ์:
  firmware/src/key.h   ใส่ seed ลงเฟิร์มแวร์
  tools/seed_qr.png    QR ให้แอปสแกน (เนื้อหา: TRK1:<seed 32 hex>)
  และพิมพ์ "ค่าทดสอบ" ไว้เทียบกับข้อมูลที่เห็นในแอป nRF Connect

ใช้: pip install cryptography qrcode[pil]
     python3 tools/provision.py            # สุ่ม seed ใหม่
     python3 tools/provision.py <32 hex>   # ใช้ seed ที่กำหนดเอง
"""
import os
import sys
from pathlib import Path

from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

ROOT = Path(__file__).resolve().parent.parent
UNSYNCED = 0xFFFFFFFF


def aes(key: bytes, block: bytes) -> bytes:
    enc = Cipher(algorithms.AES(key), modes.ECB()).encryptor()
    return enc.update(block) + enc.finalize()


def derive(master: bytes, label: int) -> bytes:
    return aes(master, bytes([label]) + bytes(15))


def rolling_id(master: bytes, epoch: int, offset: int) -> bytes:
    block = epoch.to_bytes(4, "big") + offset.to_bytes(4, "big") + bytes(8)
    return aes(derive(master, 0x01), block)


def main() -> None:
    seed = bytes.fromhex(sys.argv[1]) if len(sys.argv) > 1 else os.urandom(16)
    assert len(seed) == 16, "seed ต้องยาว 16 ไบต์ (32 ตัวอักษร hex)"

    key_c = ", ".join(f"0x{b:02x}" for b in seed)
    (ROOT / "firmware/src/key.h").write_text(
        "/* สร้างโดย tools/provision.py — ห้ามแชร์ไฟล์นี้ */\n"
        "#pragma once\n#include <stdint.h>\n"
        f"static const uint8_t TRK_MASTER_KEY[16] = {{ {key_c} }};\n",
        encoding="utf-8",
    )

    text = f"TRK1:{seed.hex()}"
    try:
        import qrcode

        qrcode.make(text).save(ROOT / "tools/seed_qr.png")
        print("บันทึก QR ที่ tools/seed_qr.png")
    except ImportError:
        print("ไม่มีไลบรารี qrcode — ข้ามการสร้างรูป QR")

    rid = rolling_id(seed, UNSYNCED, 0)
    print(f"seed (ใส่ในแอป): {text}")
    print("ค่าทดสอบ: ก่อนแอปตั้งเวลา ชิปจะประกาศ Manufacturer data (0xFFFF) =")
    print(f"  A7 02 {rid.hex(' ').upper()}")


if __name__ == "__main__":
    main()
