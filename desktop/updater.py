"""อัปเดตแอปคอมพิวเตอร์จากหน้า Releases ของ GitHub (repo ต้องเป็น Public)

GitHub Actions ฝังไฟล์ build_info.py (เลข build + ชื่อ repo) มากับแอปทุกครั้ง
แอปจึงรู้ว่าตัวเองเป็น build อะไร แล้วเทียบกับ Release "build-N" ล่าสุดที่มีไฟล์ของแอปนั้น

- latest(asset)            → Update ของ Release ล่าสุดที่มีไฟล์ชื่อ asset (หรือ None)
- check(asset)             → Update ถ้าใหม่กว่าตัวที่เปิดอยู่
- install_and_restart(u)   → (Windows .exe) โหลดไฟล์ใหม่ ปิดตัวเอง สลับไฟล์ แล้วเปิดตัวใหม่
- UpdateBar(...)           → แถบเล็ก ๆ บนหน้าจอ tkinter: เลข build + ปุ่มอัปเดต
"""
from __future__ import annotations

import base64
import json
import os
import re
import subprocess
import sys
import threading
import urllib.request
import webbrowser
from dataclasses import dataclass
from pathlib import Path

try:  # สร้างโดย GitHub Actions ตอน build
    from build_info import BUILD, REPO  # type: ignore
except ImportError:  # รันจากโค้ดเอง: ไม่รู้เลข build
    BUILD, REPO = 0, "Tempfrien/smart-tracker"

API = os.environ.get("TRK_UPDATE_API", "https://api.github.com")  # เปลี่ยนได้ตอนทดสอบ
TAG = re.compile(r"^build-(\d+)$")
HEADERS = {"User-Agent": "SmartTracker-updater", "Accept": "application/vnd.github+json"}
CREATE_NO_WINDOW = 0x08000000
CREATE_NEW_PROCESS_GROUP = 0x00000200


@dataclass
class Update:
    build: int
    url: str
    size: int
    page: str


def _get(url: str, timeout: float = 15) -> bytes:
    req = urllib.request.Request(url, headers=HEADERS)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read()


def latest(asset: str) -> Update | None:
    """Release build-N ที่เลขสูงสุดและมีไฟล์ชื่อ asset"""
    releases = json.loads(_get(f"{API}/repos/{REPO}/releases?per_page=30"))
    best = None
    for rel in releases:
        if rel.get("draft"):
            continue
        m = TAG.match(str(rel.get("tag_name", "")))
        if not m:
            continue
        n = int(m.group(1))
        for a in rel.get("assets") or []:
            if a.get("name") == asset and (best is None or n > best.build):
                best = Update(n, a["browser_download_url"], int(a.get("size") or 0),
                              str(rel.get("html_url", "")))
    return best


def check(asset: str) -> Update | None:
    u = latest(asset)
    return u if u and u.build > BUILD else None


def can_self_update() -> bool:
    """สลับไฟล์เองได้เฉพาะ .exe ที่ GitHub สร้างบน Windows"""
    return sys.platform == "win32" and bool(getattr(sys, "frozen", False))


def download(url: str, dest: Path, progress=None) -> None:
    req = urllib.request.Request(url, headers={"User-Agent": HEADERS["User-Agent"]})
    done = 0
    with urllib.request.urlopen(req, timeout=60) as r, open(dest, "wb") as f:
        total = int(r.headers.get("Content-Length") or 0)
        while True:
            chunk = r.read(256 * 1024)
            if not chunk:
                break
            f.write(chunk)
            done += len(chunk)
            if progress:
                progress(done, total)
    if total and done != total:
        raise OSError("ดาวน์โหลดไม่ครบ ลองใหม่อีกครั้ง")


def swap_script(pids: list[int], new: Path, exe: Path) -> str:
    """สคริปต์ PowerShell: รอโปรแกรมปิด → เอาไฟล์ใหม่ทับ → เปิดโปรแกรมใหม่"""
    def q(p: Path) -> str:
        return "'" + str(p).replace("'", "''") + "'"
    return "\n".join([
        "$ErrorActionPreference = 'SilentlyContinue'",
        f"foreach ($p in @({','.join(str(p) for p in pids)})) {{ Wait-Process -Id $p -Timeout 30 }}",
        f"$new = {q(new)}",
        f"$exe = {q(exe)}",
        "for ($i = 0; $i -lt 60; $i++) {",
        "  try { Move-Item -LiteralPath $new -Destination $exe -Force -ErrorAction Stop; break }",
        "  catch { Start-Sleep -Milliseconds 500 }",
        "}",
        "Start-Process -FilePath $exe",
    ])


def clean_env() -> dict:
    """ให้โปรแกรมตัวใหม่เริ่มเป็นโปรแกรมอิสระ ไม่ใช้โฟลเดอร์ชั่วคราวของตัวเก่าที่กำลังจะถูกลบ"""
    env = {k: v for k, v in os.environ.items() if not k.startswith("_PYI_") and k != "_MEIPASS2"}
    env["PYINSTALLER_RESET_ENVIRONMENT"] = "1"
    return env


def install_and_restart(update: Update, progress=None) -> None:
    """โหลด .exe ใหม่ไว้ข้างไฟล์เดิม แล้วสั่งสคริปต์สลับไฟล์หลังโปรแกรมนี้ปิด
    เมื่อฟังก์ชันนี้คืนค่า ผู้เรียกต้องปิดโปรแกรมทันที (os._exit)"""
    exe = Path(sys.executable).resolve()
    new = exe.with_name(exe.stem + ".new.exe")
    download(update.url, new, progress)
    with open(new, "rb") as f:
        if f.read(2) != b"MZ":
            new.unlink()
            raise OSError("ไฟล์ที่โหลดมาไม่ใช่โปรแกรม Windows")
    pids = [os.getpid()]
    meipass = getattr(sys, "_MEIPASS", "")
    if Path(meipass).name.startswith("_MEI"):  # แบบไฟล์เดียว: มีโปรเซสแม่ที่ต้องรอด้วย
        pids.append(os.getppid())
    script = swap_script(pids, new, exe)
    encoded = base64.b64encode(script.encode("utf-16-le")).decode("ascii")
    subprocess.Popen(
        ["powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
         "-WindowStyle", "Hidden", "-EncodedCommand", encoded],
        env=clean_env(), close_fds=True,
        creationflags=CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP)


def cleanup_leftovers() -> None:
    """ลบไฟล์ .new.exe ที่ค้างจากการอัปเดตที่ไม่สำเร็จ"""
    if can_self_update():
        try:
            exe = Path(sys.executable).resolve()
            exe.with_name(exe.stem + ".new.exe").unlink(missing_ok=True)
        except OSError:
            pass


def version_text() -> str:
    return f"build {BUILD}" if BUILD else "เวอร์ชันทดสอบ (รันจากโค้ด)"


class UpdateBar:
    """แถบ: [build N ...] [ปุ่ม] — เช็กอัปเดตตอนเปิดโปรแกรม (ในเธรดแยก)"""

    def __init__(self, root, parent, asset: str):
        from tkinter import messagebox, ttk
        self.root, self.asset, self.mb = root, asset, messagebox
        self.frame = ttk.Frame(parent)
        self.label = ttk.Label(self.frame, text=version_text(), foreground="#555")
        self.label.pack(side="left")
        self.button = ttk.Button(self.frame, text="เช็กอัปเดต", command=self.on_click)
        self.button.pack(side="right", padx=(8, 0))
        self.found: Update | None = None
        self._job = None          # งานในเธรดแยก: ("check", silent) หรือ ("install", update)
        self._result = None
        self._progress = None
        cleanup_leftovers()
        if BUILD:
            self._start(("check", True))

    def pack(self, **kw):
        self.frame.pack(**kw)
        return self

    # ---------- เธรดแยก ----------
    def _start(self, job) -> None:
        if self._job:
            return
        self._job, self._result, self._progress = job, None, None
        self.button.state(["disabled"])
        threading.Thread(target=self._work, daemon=True).start()
        self.root.after(200, self._poll)

    def _work(self) -> None:
        kind, arg = self._job
        try:
            if kind == "check":
                self._result = ("ok", check(self.asset))
            else:
                install_and_restart(arg, lambda d, t: setattr(self, "_progress", (d, t)))
                self._result = ("ok", None)
        except Exception as e:  # เน็ตหลุด / repo ยังเป็น Private / อื่น ๆ
            self._result = ("err", e)

    def _poll(self) -> None:
        if self._result is None:
            if self._progress:
                d, t = self._progress
                self.label.config(text=f"กำลังดาวน์โหลด {d * 100 // t}%" if t else
                                  f"กำลังดาวน์โหลด {d // 1048576} MB")
            self.root.after(200, self._poll)
            return
        (kind, arg), (status, value) = self._job, self._result
        self._job = None
        self.button.state(["!disabled"])
        if kind == "check":
            self._after_check(arg, status, value)
        elif status == "ok":
            self.root.destroy()
            os._exit(0)  # ปิดทันที ให้สคริปต์สลับไฟล์ได้
        else:
            self.label.config(text=version_text())
            self.mb.showerror("อัปเดตไม่สำเร็จ", str(value))

    def _after_check(self, silent: bool, status: str, value) -> None:
        if status == "err":
            self.label.config(text=version_text())
            if not silent:
                self.mb.showwarning("เช็กอัปเดตไม่ได้",
                                    f"{value}\n\nต้องต่อเน็ต และ repo บน GitHub ต้องเป็น Public")
            return
        self.found = value
        if value:
            self.label.config(text=f"มีเวอร์ชันใหม่: build {value.build}", foreground="#b45309")
            self.button.config(text="อัปเดตเลย")
        else:
            self.label.config(text=f"{version_text()} (ล่าสุดแล้ว)" if BUILD else version_text(),
                              foreground="#555")
            if not silent:
                self.mb.showinfo("อัปเดต", "ใช้เวอร์ชันล่าสุดอยู่แล้ว")

    # ---------- ปุ่ม ----------
    def on_click(self) -> None:
        u = self.found
        if u is None:
            self._start(("check", False))
            return
        size = f"{u.size / 1048576:.0f} MB" if u.size else "ไม่ทราบขนาด"
        if not can_self_update():
            if self.mb.askyesno("มีเวอร์ชันใหม่",
                                f"build {u.build} ({size})\nเปิดหน้าดาวน์โหลดในเบราว์เซอร์?"):
                webbrowser.open(u.page or f"https://github.com/{REPO}/releases")
            return
        if self.mb.askyesno("อัปเดต",
                            f"อัปเดตจาก build {BUILD} เป็น build {u.build} ({size})\n"
                            "โหลดเสร็จแล้วโปรแกรมจะปิดและเปิดใหม่เอง"):
            self._start(("install", u))
