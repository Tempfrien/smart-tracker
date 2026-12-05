"""ทดสอบ updater.py กับเซิร์ฟเวอร์ GitHub จำลองในเครื่อง (ไม่ต้องใช้เน็ต)

ใช้: python desktop/test_updater.py
"""
import http.server
import json
import os
import sys
import tempfile
import threading
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

BLOB = b"MZ" + os.urandom(300_000)


class Fake(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_GET(self):
        host = f"http://127.0.0.1:{self.server.server_port}"
        if self.path.startswith("/repos/me/repo/releases"):
            rel = lambda tag, names: {
                "tag_name": tag, "draft": False, "html_url": f"{host}/page/{tag}",
                "assets": [{"name": n, "size": len(BLOB),
                            "browser_download_url": f"{host}/dl/{tag}/{n}"} for n in names]}
            body = json.dumps([
                rel("microbit-9", ["SmartTag-microbit.hex"]),       # ไม่ใช่ build-N: ต้องข้าม
                rel("build-7", ["SmartTracker.apk"]),               # ไม่มีไฟล์ .exe: ต้องข้าม
                rel("build-6", ["SmartTracker.exe", "SmartTag-Simulator.exe"]),
                rel("build-5", ["SmartTracker.exe"]),
                {"tag_name": "build-99", "draft": True, "assets": []},
            ]).encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif self.path.startswith("/dl/"):  # GitHub ส่งต่อ (302) ไปเซิร์ฟเวอร์ไฟล์
            self.send_response(302)
            self.send_header("Location", f"{host}/blob")
            self.end_headers()
        elif self.path == "/blob":
            self.send_response(200)
            self.send_header("Content-Length", str(len(BLOB)))
            self.end_headers()
            self.wfile.write(BLOB)
        else:
            self.send_response(404)
            self.end_headers()


def main():
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Fake)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    os.environ["TRK_UPDATE_API"] = f"http://127.0.0.1:{srv.server_port}"
    import updater
    updater.API = os.environ["TRK_UPDATE_API"]
    updater.REPO = "me/repo"

    u = updater.latest("SmartTracker.exe")
    assert u and u.build == 6, u
    assert updater.latest("SmartTag-Simulator.exe").build == 6
    assert updater.latest("SmartTracker.apk").build == 7
    assert updater.latest("nothing.exe") is None

    updater.BUILD = 5
    assert updater.check("SmartTracker.exe").build == 6
    updater.BUILD = 6
    assert updater.check("SmartTracker.exe") is None

    seen = []
    with tempfile.TemporaryDirectory() as d:
        out = Path(d) / "x.new.exe"
        updater.download(u.url, out, lambda a, b: seen.append((a, b)))
        assert out.read_bytes() == BLOB
        assert seen and seen[-1] == (len(BLOB), len(BLOB))

    s = updater.swap_script([11, 22], Path(r"C:\ผู้ใช้\it's\App.new.exe"), Path(r"C:\ผู้ใช้\it's\App.exe"))
    assert "@(11,22)" in s and "'C:\\ผู้ใช้\\it''s\\App.exe'" in s, s

    os.environ["_PYI_ARCHIVE_FILE"] = "x"
    env = updater.clean_env()
    assert "_PYI_ARCHIVE_FILE" not in env and env["PYINSTALLER_RESET_ENVIRONMENT"] == "1"
    assert not updater.can_self_update()  # ไม่ใช่ .exe บน Windows
    srv.shutdown()
    print("ตัวอัปเดตผ่านทุกกรณี ✓")


if __name__ == "__main__":
    main()
