#!/usr/bin/env python3
# -*- coding: utf-8 -*-
# ============================================================
# webui_server.py
# سيرفر ويب خفيف (مكتبة بايثون القياسية فقط، بدون أي حزمة خارجية)
# يوفّر لوحة تحكم ويب على المنفذ 8001 لأداة SSH Quota Guard.
#
# لا يعيد كتابة أي منطق للحظر/iptables: كل عملية إدارية تُنفَّذ عبر
# استدعاء نفس سكربتات bash الموجودة أصلاً (manage_user.sh, guard.sh,
# setup_rules.sh) كعمليات فرعية، بحيث تبقى الأداة الأصلية هي مصدر
# الحقيقة الوحيد ولا يوجد أي ازدواج للمنطق.
#
# التشغيل المعتاد: عبر systemd service (ssh-quota-guard-web.service)
# الذي ينشئه install.sh/update.sh تلقائياً ويشغّل هذا الملف بصلاحيات
# root (مطلوبة لأن manage_user.sh/guard.sh نفسها تحتاج root).
# ============================================================

import base64
import hashlib
import hmac
import http.server
import json
import os
import secrets
import socketserver
import subprocess
import sys
import time
import urllib.parse

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
BASE_DIR = os.path.dirname(SCRIPT_DIR)
WEB_DIR = os.path.join(BASE_DIR, "web")
CONF_DIR = os.path.join(BASE_DIR, "conf")
AUTH_FILE = os.path.join(CONF_DIR, "webui_auth.conf")
SETTINGS_FILE = os.path.join(CONF_DIR, "settings.conf")
USERS_CONF = os.path.join(CONF_DIR, "users.conf")
LOG_FILE = os.path.join(BASE_DIR, "logs", "guard.log")

MANAGE_USER = os.path.join(SCRIPT_DIR, "manage_user.sh")
GUARD_SH = os.path.join(SCRIPT_DIR, "guard.sh")
SETUP_RULES = os.path.join(SCRIPT_DIR, "setup_rules.sh")

PORT = int(os.environ.get("SQG_WEB_PORT", "8001"))
BIND_HOST = os.environ.get("SQG_WEB_HOST", "0.0.0.0")

# التوكنات الفعّالة حالياً (بالذاكرة فقط، تُبطَل عند إعادة تشغيل السيرفس
# أو عند تغيير بيانات الدخول). كل توكن صالح لمدة 12 ساعة.
ACTIVE_TOKENS = {}
TOKEN_TTL_SECONDS = 12 * 60 * 60


# ------------------------------------------------------------
# إدارة بيانات دخول اللوحة (يوزر/باسورد) - مخزّنة بملف منفصل تماماً
# عن users.conf (مستخدمي SSH)، بصيغة username:pbkdf2_hash:salt
# ------------------------------------------------------------
def _hash_password(password: str, salt: bytes) -> str:
    dk = hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), salt, 200_000)
    return dk.hex()


def load_auth():
    if not os.path.isfile(AUTH_FILE):
        return None
    with open(AUTH_FILE, "r", encoding="utf-8") as f:
        line = f.read().strip()
    parts = line.split(":")
    if len(parts) != 3:
        return None
    username, salt_hex, hash_hex = parts
    return {"username": username, "salt": bytes.fromhex(salt_hex), "hash": hash_hex}


def save_auth(username: str, password: str):
    salt = secrets.token_bytes(16)
    hashed = _hash_password(password, salt)
    os.makedirs(CONF_DIR, exist_ok=True)
    with open(AUTH_FILE, "w", encoding="utf-8") as f:
        f.write(f"{username}:{salt.hex()}:{hashed}")
    os.chmod(AUTH_FILE, 0o600)
    # إبطال كل التوكنات القديمة فور تغيير بيانات الدخول
    ACTIVE_TOKENS.clear()


def verify_credentials(username: str, password: str) -> bool:
    auth = load_auth()
    if not auth:
        return False
    if not hmac.compare_digest(auth["username"], username):
        return False
    computed = _hash_password(password, auth["salt"])
    return hmac.compare_digest(computed, auth["hash"])


def create_token() -> str:
    token = secrets.token_hex(32)
    ACTIVE_TOKENS[token] = time.time() + TOKEN_TTL_SECONDS
    return token


def token_valid(token: str) -> bool:
    exp = ACTIVE_TOKENS.get(token)
    if not exp:
        return False
    if time.time() > exp:
        ACTIVE_TOKENS.pop(token, None)
        return False
    return True


# ------------------------------------------------------------
# قراءة إعدادات settings.conf كقاموس بسيط (بدون تنفيذ الملف كـ shell،
# فقط تحليل سطور KEY=VALUE لعرضها في اللوحة، للقراءة فقط)
# ------------------------------------------------------------
def read_settings():
    result = {}
    if not os.path.isfile(SETTINGS_FILE):
        return result
    with open(SETTINGS_FILE, "r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            if "=" not in line:
                continue
            key, _, val = line.partition("=")
            key = key.strip()
            val = val.strip().strip('"').strip("'")
            result[key] = val
    return result


def get_data_dir():
    settings = read_settings()
    data_dir = settings.get("DATA_DIR", "").replace("${BASE_DIR}", BASE_DIR)
    if not data_dir:
        data_dir = os.path.join(BASE_DIR, "data")
    return data_dir


def read_usage_mb(username: str) -> float:
    data_dir = get_data_dir()
    f = os.path.join(data_dir, f"{username}.usage")
    if not os.path.isfile(f):
        return 0.0
    try:
        with open(f, "r", encoding="utf-8") as fh:
            raw = fh.read().strip()
        return int(raw) / 1024 / 1024 if raw else 0.0
    except (ValueError, OSError):
        return 0.0


def user_exists_on_system(username: str) -> bool:
    return subprocess.run(["id", username], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0


def parse_users_conf():
    users = []
    if not os.path.isfile(USERS_CONF):
        return users
    with open(USERS_CONF, "r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            if ":" not in line:
                continue
            username, _, limit = line.partition(":")
            username = username.strip()
            limit = limit.strip()
            if not username:
                continue
            try:
                limit_mb = int(limit)
            except ValueError:
                continue
            users.append({
                "username": username,
                "limit_mb": limit_mb,
                "used_mb": read_usage_mb(username),
                "exists": user_exists_on_system(username),
            })
    return users


VALID_USERNAME_RE = __import__("re").compile(r"^[a-z_][a-z0-9_-]{0,31}$")


def valid_username(username: str) -> bool:
    return bool(VALID_USERNAME_RE.match(username or ""))


def run_script(args, timeout=60):
    """تنفيذ سكربت bash تابع للأداة وإرجاع (success, stdout, stderr)."""
    try:
        proc = subprocess.run(
            args, capture_output=True, text=True, timeout=timeout
        )
        return proc.returncode == 0, proc.stdout, proc.stderr
    except subprocess.TimeoutExpired:
        return False, "", "انتهت مهلة تنفيذ العملية (timeout)."
    except FileNotFoundError:
        return False, "", "السكربت المطلوب غير موجود على السيرفر."


# ------------------------------------------------------------
# الـ HTTP handler
# ------------------------------------------------------------
class Handler(http.server.BaseHTTPRequestHandler):
    server_version = "SSHQuotaGuardWeb/1.0"

    def log_message(self, fmt, *args):
        # نوجّه لوق الوصول لملف بسيط بدل stderr الافتراضي المزعج تحت systemd
        pass

    # ---------- أدوات رد موحّدة ----------
    def _send_json(self, status, payload):
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self._send_security_headers()
        self.end_headers()
        self.wfile.write(body)

    def _send_security_headers(self):
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Cache-Control", "no-store")

    def _send_file(self, path, content_type):
        if not os.path.isfile(path):
            self._send_json(404, {"error": "not found"})
            return
        with open(path, "rb") as f:
            body = f.read()
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self._send_security_headers()
        self.end_headers()
        self.wfile.write(body)

    def _read_json_body(self):
        length = int(self.headers.get("Content-Length", 0) or 0)
        if length == 0:
            return {}
        raw = self.rfile.read(length)
        try:
            return json.loads(raw.decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            return {}

    def _authed(self):
        auth_header = self.headers.get("Authorization", "")
        if not auth_header.startswith("Bearer "):
            return False
        token = auth_header[len("Bearer "):].strip()
        return token_valid(token)

    def _require_auth(self):
        if not self._authed():
            self._send_json(401, {"error": "unauthorized"})
            return False
        return True

    # ---------- التوجيه ----------
    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path

        if path == "/" or path == "/index.html":
            self._send_file(os.path.join(WEB_DIR, "index.html"), "text/html; charset=utf-8")
            return

        if path == "/api/me":
            if not self._require_auth():
                return
            self._send_json(200, {"ok": True})
            return

        if path == "/api/users":
            if not self._require_auth():
                return
            self._send_json(200, {"users": parse_users_conf()})
            return

        if path.startswith("/api/users/") and path.count("/") == 3:
            if not self._require_auth():
                return
            username = urllib.parse.unquote(path.split("/")[-1])
            if not valid_username(username):
                self._send_json(400, {"error": "اسم مستخدم غير صالح"})
                return
            for u in parse_users_conf():
                if u["username"] == username:
                    self._send_json(200, {"user": u})
                    return
            self._send_json(404, {"error": "المستخدم غير مسجّل في المراقبة"})
            return

        if path == "/api/logs":
            if not self._require_auth():
                return
            lines = []
            if os.path.isfile(LOG_FILE):
                with open(LOG_FILE, "r", encoding="utf-8", errors="replace") as f:
                    all_lines = f.readlines()
                lines = [l.rstrip("\n") for l in all_lines[-200:]]
            self._send_json(200, {"lines": lines})
            return

        if path == "/api/settings":
            if not self._require_auth():
                return
            settings = read_settings()
            # لا داعي لعرض مسارات النظام الداخلية الطويلة لكل الحقول، لكن
            # نعرض كل شيء بشفافية فيما عدا لا شيء حساس هنا أصلاً (لا باسوردات).
            self._send_json(200, {"settings": settings})
            return

        self._send_json(404, {"error": "not found"})

    def do_POST(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path

        if path == "/api/login":
            body = self._read_json_body()
            username = str(body.get("username", "")).strip()
            password = str(body.get("password", ""))
            if not username or not password:
                self._send_json(400, {"error": "من فضلك أدخل اسم المستخدم وكلمة المرور"})
                return
            if not verify_credentials(username, password):
                # تأخير بسيط لتقليل فعالية محاولات التخمين المتكررة
                time.sleep(0.6)
                self._send_json(401, {"error": "اسم المستخدم أو كلمة المرور غير صحيحة"})
                return
            token = create_token()
            self._send_json(200, {"token": token})
            return

        if path == "/api/users":
            if not self._require_auth():
                return
            body = self._read_json_body()
            username = str(body.get("username", "")).strip()
            limit_mb = body.get("limit_mb")
            if not valid_username(username):
                self._send_json(400, {"error": "اسم مستخدم غير صالح"})
                return
            try:
                limit_mb = int(limit_mb)
                if limit_mb < 0:
                    raise ValueError
            except (TypeError, ValueError):
                self._send_json(400, {"error": "الحد يجب أن يكون رقماً صحيحاً موجباً"})
                return
            ok, out, err = run_script([MANAGE_USER, "add", username, str(limit_mb)])
            if not ok:
                self._send_json(400, {"error": (err or out or "فشلت إضافة المستخدم").strip().splitlines()[-1] if (err or out) else "فشلت إضافة المستخدم"})
                return
            self._send_json(200, {"ok": True})
            return

        if path.endswith("/reset") and path.startswith("/api/users/"):
            if not self._require_auth():
                return
            username = urllib.parse.unquote(path.split("/")[3])
            if not valid_username(username):
                self._send_json(400, {"error": "اسم مستخدم غير صالح"})
                return
            ok, out, err = run_script([MANAGE_USER, "reset", username])
            if not ok:
                self._send_json(400, {"error": "فشل تصفير الاستهلاك"})
                return
            self._send_json(200, {"ok": True})
            return

        if path == "/api/run-guard":
            if not self._require_auth():
                return
            ok, out, err = run_script([GUARD_SH], timeout=120)
            self._send_json(200, {"ok": ok, "output": (out or "") + (err or "")})
            return

        if path == "/api/sync-rules":
            if not self._require_auth():
                return
            ok, out, err = run_script([SETUP_RULES], timeout=120)
            if not ok:
                self._send_json(400, {"error": "فشلت مزامنة قواعد iptables"})
                return
            self._send_json(200, {"ok": True})
            return

        if path == "/api/credentials":
            if not self._require_auth():
                return
            body = self._read_json_body()
            new_username = body.get("username")
            new_password = body.get("password")
            auth = load_auth()
            current_username = auth["username"] if auth else "admin"
            username_to_save = str(new_username).strip() if new_username else current_username
            if new_password:
                if len(new_password) < 6:
                    self._send_json(400, {"error": "كلمة المرور يجب أن تكون 6 أحرف على الأقل"})
                    return
                save_auth(username_to_save, new_password)
            elif new_username:
                # تغيير اليوزر فقط بدون تغيير كلمة المرور: نحتاج نفس الهاش القديم
                if not auth:
                    self._send_json(400, {"error": "لا توجد بيانات دخول محفوظة بعد"})
                    return
                os.makedirs(CONF_DIR, exist_ok=True)
                with open(AUTH_FILE, "w", encoding="utf-8") as f:
                    f.write(f"{username_to_save}:{auth['salt'].hex()}:{auth['hash']}")
                os.chmod(AUTH_FILE, 0o600)
                ACTIVE_TOKENS.clear()
            self._send_json(200, {"ok": True})
            return

        self._send_json(404, {"error": "not found"})

    def do_PUT(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        if path.startswith("/api/users/") and path.count("/") == 3:
            if not self._require_auth():
                return
            username = urllib.parse.unquote(path.split("/")[-1])
            if not valid_username(username):
                self._send_json(400, {"error": "اسم مستخدم غير صالح"})
                return
            body = self._read_json_body()
            try:
                limit_mb = int(body.get("limit_mb"))
                if limit_mb < 0:
                    raise ValueError
            except (TypeError, ValueError):
                self._send_json(400, {"error": "الحد يجب أن يكون رقماً صحيحاً موجباً"})
                return
            ok, out, err = run_script([MANAGE_USER, "update", username, str(limit_mb)])
            if not ok:
                self._send_json(400, {"error": "فشل تحديث الحد"})
                return
            self._send_json(200, {"ok": True})
            return
        self._send_json(404, {"error": "not found"})

    def do_DELETE(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        if path.startswith("/api/users/") and path.count("/") == 3:
            if not self._require_auth():
                return
            username = urllib.parse.unquote(path.split("/")[-1])
            if not valid_username(username):
                self._send_json(400, {"error": "اسم مستخدم غير صالح"})
                return
            ok, out, err = run_script([MANAGE_USER, "remove", username])
            if not ok:
                self._send_json(400, {"error": "فشلت إزالة المستخدم من المراقبة"})
                return
            self._send_json(200, {"ok": True})
            return
        self._send_json(404, {"error": "not found"})


class ThreadingHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def main():
    if not os.path.isfile(AUTH_FILE):
        print(
            "[FATAL] لم يتم ضبط بيانات دخول اللوحة بعد. "
            "شغّل install.sh أو استخدم أمر ضبط بيانات الدخول أولاً.",
            file=sys.stderr,
        )
        sys.exit(1)

    os.makedirs(WEB_DIR, exist_ok=True)
    server = ThreadingHTTPServer((BIND_HOST, PORT), Handler)
    print(f"[INFO] SSH Quota Guard Web UI يعمل على المنفذ {PORT}")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
