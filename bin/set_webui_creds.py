#!/usr/bin/env python3
# -*- coding: utf-8 -*-
# ============================================================
# set_webui_creds.py
# أداة سطر أوامر بسيطة لضبط/تغيير بيانات دخول لوحة الويب
# (يوزر وباسورد لتسجيل الدخول للوحة، منفصلة تماماً عن حسابات SSH).
#
# الاستخدام:
#   set_webui_creds.py <username> <password>
# ============================================================
import hashlib
import os
import secrets
import sys

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
BASE_DIR = os.path.dirname(SCRIPT_DIR)
CONF_DIR = os.path.join(BASE_DIR, "conf")
AUTH_FILE = os.path.join(CONF_DIR, "webui_auth.conf")


def main():
    if len(sys.argv) != 3:
        print("الاستخدام: set_webui_creds.py <username> <password>", file=sys.stderr)
        sys.exit(1)

    username, password = sys.argv[1], sys.argv[2]
    if not username or len(password) < 6:
        print("[FATAL] اسم المستخدم مطلوب وكلمة المرور يجب أن تكون 6 أحرف على الأقل.", file=sys.stderr)
        sys.exit(1)

    salt = secrets.token_bytes(16)
    hashed = hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), salt, 200_000).hex()

    os.makedirs(CONF_DIR, exist_ok=True)
    with open(AUTH_FILE, "w", encoding="utf-8") as f:
        f.write(f"{username}:{salt.hex()}:{hashed}")
    os.chmod(AUTH_FILE, 0o600)
    print(f"[OK] تم ضبط بيانات دخول اللوحة للمستخدم: {username}")


if __name__ == "__main__":
    main()
