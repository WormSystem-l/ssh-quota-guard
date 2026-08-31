#!/bin/bash
# ============================================================
# install.sh
# تثبيت أداة SSH Quota Guard على السيرفر:
#   - نسخ الملفات إلى /opt/ssh-quota-guard
#   - ضبط الصلاحيات
#   - إضافة مهمة cron لتشغيل guard.sh كل 5 دقائق
#   - تفعيل قواعد iptables للمستخدمين الموجودين حالياً بـ users.conf
#   - إعداد لوحة تحكم ويب (يوزر/باسورد تحددهما الآن) على المنفذ 8001
#     وتشغيلها كخدمة systemd دائمة (ssh-quota-guard-web.service)
#
# التشغيل: sudo bash install.sh
# ============================================================

set -euo pipefail

if [[ "$EUID" -ne 0 ]]; then
    echo "[FATAL] يجب تشغيل التثبيت بصلاحيات root (sudo)." >&2
    exit 1
fi

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="/opt/ssh-quota-guard"
WEB_PORT="${SQG_WEB_PORT:-8001}"

echo ">> نسخ ملفات الأداة إلى ${INSTALL_DIR} ..."
mkdir -p "$INSTALL_DIR"

# لا نستبدل users.conf إذا كان موجوداً مسبقاً (تثبيت متكرر / تحديث)
if [[ -f "${INSTALL_DIR}/conf/users.conf" ]]; then
    echo ">> ملف users.conf موجود مسبقاً، سيتم الاحتفاظ به دون استبدال."
    cp -r "$SRC_DIR"/bin "$INSTALL_DIR"/
    cp -n "$SRC_DIR"/conf/settings.conf "$INSTALL_DIR"/conf/settings.conf 2>/dev/null || true
else
    mkdir -p "$INSTALL_DIR"/conf "$INSTALL_DIR"/logs "$INSTALL_DIR"/data
    cp -r "$SRC_DIR"/bin "$INSTALL_DIR"/
    cp "$SRC_DIR"/conf/users.conf "$INSTALL_DIR"/conf/users.conf
    cp "$SRC_DIR"/conf/settings.conf "$INSTALL_DIR"/conf/settings.conf
fi

mkdir -p "$INSTALL_DIR"/logs "$INSTALL_DIR"/data "$INSTALL_DIR"/backups

echo ">> نسخ ملفات لوحة الويب ..."
mkdir -p "$INSTALL_DIR"/web
cp -r "$SRC_DIR"/web/. "$INSTALL_DIR"/web/
cp "$SRC_DIR"/conf/ssh-quota-guard-web.service.template "$INSTALL_DIR"/conf/ssh-quota-guard-web.service.template

chmod +x "$INSTALL_DIR"/bin/*.sh
chmod +x "$INSTALL_DIR"/bin/*.py 2>/dev/null || true

echo ">> فحص توفر iptables ..."
if ! command -v iptables &>/dev/null; then
    echo "[FATAL] الأمر iptables غير مثبت. ثبّته أولاً: apt install iptables" >&2
    exit 1
fi

echo ">> فحص توفر python3 (مطلوب للوحة الويب) ..."
if ! command -v python3 &>/dev/null; then
    echo "[FATAL] الأمر python3 غير مثبت. ثبّته أولاً: apt install python3" >&2
    exit 1
fi

echo ">> إعداد قواعد iptables الأولية للمستخدمين الموجودين في users.conf ..."
bash "$INSTALL_DIR/bin/setup_rules.sh"

echo ">> إعداد مهمة cron لتشغيل الفحص كل 5 دقائق ..."
CRON_MARK="# ssh-quota-guard-auto"
CRON_LINE="*/5 * * * * root ${INSTALL_DIR}/bin/guard.sh >> ${INSTALL_DIR}/logs/cron.log 2>&1 ${CRON_MARK}"
CRON_FILE="/etc/cron.d/ssh-quota-guard"

echo "$CRON_LINE" > "$CRON_FILE"
chmod 644 "$CRON_FILE"

# إعادة تفعيل قواعد iptables تلقائياً بعد كل إعادة تشغيل للسيرفر
REBOOT_CRON_LINE="@reboot root ${INSTALL_DIR}/bin/setup_rules.sh >> ${INSTALL_DIR}/logs/cron.log 2>&1 ${CRON_MARK}"
echo "$REBOOT_CRON_LINE" >> "$CRON_FILE"

# ------------------------------------------------------------
# إعداد بيانات دخول لوحة الويب (يوزر/باسورد) - لو أول تثبيت، أو
# لو محدد QUOTA_WEB_USER/QUOTA_WEB_PASS كمتغيرات بيئة للتشغيل
# غير التفاعلي (سكربتات آلية)، وإلا نسأل تفاعلياً.
# ------------------------------------------------------------
AUTH_FILE="${INSTALL_DIR}/conf/webui_auth.conf"

if [[ -f "$AUTH_FILE" ]]; then
    echo ">> بيانات دخول لوحة الويب موجودة مسبقاً، سيتم الاحتفاظ بها."
else
    echo ""
    echo "=================================================="
    echo " إعداد لوحة تحكم الويب (المنفذ ${WEB_PORT})"
    echo "=================================================="
    if [[ -n "${QUOTA_WEB_USER:-}" && -n "${QUOTA_WEB_PASS:-}" ]]; then
        WEB_USER="$QUOTA_WEB_USER"
        WEB_PASS="$QUOTA_WEB_PASS"
    elif [[ -t 0 ]]; then
        read -r -p " اسم مستخدم لوحة الويب: " WEB_USER
        while true; do
            read -r -s -p " كلمة مرور لوحة الويب (6 أحرف على الأقل): " WEB_PASS
            echo ""
            read -r -s -p " تأكيد كلمة المرور: " WEB_PASS_CONFIRM
            echo ""
            if [[ "$WEB_PASS" != "$WEB_PASS_CONFIRM" ]]; then
                echo " كلمتا المرور غير متطابقتين، حاول مرة أخرى."
                continue
            fi
            if [[ "${#WEB_PASS}" -lt 6 ]]; then
                echo " كلمة المرور قصيرة جداً، حاول مرة أخرى."
                continue
            fi
            break
        done
    else
        # تشغيل غير تفاعلي بدون متغيرات بيئة: نولّد بيانات دخول عشوائية آمنة
        WEB_USER="admin"
        WEB_PASS="$(python3 -c 'import secrets; print(secrets.token_urlsafe(12))')"
        echo " تشغيل غير تفاعلي: تم توليد بيانات دخول تلقائياً (احتفظ بها الآن، لن تظهر مرة أخرى)."
    fi

    if [[ -z "${WEB_USER:-}" ]]; then
        WEB_USER="admin"
    fi

    python3 "$INSTALL_DIR/bin/set_webui_creds.py" "$WEB_USER" "$WEB_PASS"
    GENERATED_USER="$WEB_USER"
    GENERATED_PASS="$WEB_PASS"
    unset WEB_PASS WEB_PASS_CONFIRM
fi

# ------------------------------------------------------------
# إعداد وتفعيل خدمة systemd للوحة الويب
# ------------------------------------------------------------
echo ">> إعداد خدمة systemd للوحة الويب ..."
SERVICE_FILE="/etc/systemd/system/ssh-quota-guard-web.service"
sed \
    -e "s#__INSTALL_DIR__#${INSTALL_DIR}#g" \
    "$INSTALL_DIR/conf/ssh-quota-guard-web.service.template" > "$SERVICE_FILE"

# لو المستخدم غيّر البورت عبر SQG_WEB_PORT
if [[ "$WEB_PORT" != "8001" ]]; then
    sed -i "s/SQG_WEB_PORT=8001/SQG_WEB_PORT=${WEB_PORT}/" "$SERVICE_FILE"
fi

systemctl daemon-reload
systemctl enable ssh-quota-guard-web.service &>/dev/null || true
systemctl restart ssh-quota-guard-web.service

sleep 1
if systemctl is-active --quiet ssh-quota-guard-web.service; then
    WEB_STATUS="تعمل ✅"
else
    WEB_STATUS="تعذّر تشغيلها ⚠️ (راجع: journalctl -u ssh-quota-guard-web -n 50)"
fi

# فتح البورت في جدار الحماية لو ufw مفعّل
if command -v ufw &>/dev/null && ufw status | grep -q "Status: active"; then
    ufw allow "${WEB_PORT}"/tcp &>/dev/null || true
fi

echo ""
echo "=================================================="
echo " تم تثبيت SSH Quota Guard بنجاح."
echo "=================================================="
echo " مسار الأداة      : $INSTALL_DIR"
echo " ملف المستخدمين   : $INSTALL_DIR/conf/users.conf"
echo " ملف الإعدادات    : $INSTALL_DIR/conf/settings.conf"
echo " اللوق            : $INSTALL_DIR/logs/guard.log"
echo ""
echo " لوحة تحكم الويب  : http://<IP_السيرفر>:${WEB_PORT}"
echo " حالة الخدمة      : ${WEB_STATUS}"
if [[ -n "${GENERATED_USER:-}" ]]; then
echo " اليوزر           : ${GENERATED_USER}"
fi
if [[ -n "${GENERATED_PASS:-}" ]]; then
echo " الباسورد         : ${GENERATED_PASS}   (احتفظ بها الآن)"
fi
echo ""
echo " يمكنك تغيير يوزر/باسورد اللوحة لاحقاً من داخل اللوحة نفسها"
echo " (تبويب الإعدادات) أو بالأمر:"
echo "   sudo python3 $INSTALL_DIR/bin/set_webui_creds.py <user> <pass>"
echo ""
echo " لإضافة مستخدم جديد عبر سطر الأوامر:"
echo "   sudo $INSTALL_DIR/bin/manage_user.sh add <username> <limit_mb>"
echo ""
echo " أو استخدم لوحة الترمينال التفاعلية القديمة:"
echo "   sudo $INSTALL_DIR/bin/dashboard.sh"
echo ""
echo " الفحص يعمل تلقائياً كل 5 دقائق عبر: $CRON_FILE"
echo "=================================================="
