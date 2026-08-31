#!/bin/bash
# ============================================================
# update.sh
# تحديث تثبيت SSH Quota Guard موجود بالفعل على السيرفر (/opt/ssh-quota-guard)
# دون المساس بأي بيانات حية: users.conf، مجلد data (الاستهلاك التراكمي)،
# اللوق، بيانات دخول لوحة الويب (webui_auth.conf)، أو النسخ الاحتياطية.
#
# يقوم فقط بتحديث:
#   - سكربتات bin/*.sh و bin/*.py
#   - ملفات لوحة الويب web/*
#   - قالب خدمة systemd (وإعادة تشغيل الخدمة لتطبيق أي تعديل بها)
#   - دمج أي مفتاح إعداد جديد أُضيف إلى settings.conf دون حذف قيمك الحالية
#
# الاستخدام (من داخل مجلد المصدر الذي يحتوي هذا الملف):
#   sudo ./update.sh
# ============================================================

set -euo pipefail

log()  { echo -e "\033[1;36m[*]\033[0m $1"; }
ok()   { echo -e "\033[1;32m[+]\033[0m $1"; }
warn() { echo -e "\033[1;33m[!]\033[0m $1"; }
err()  { echo -e "\033[1;31m[!]\033[0m $1"; }

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    err "يجب تشغيل هذا السكربت بصلاحيات root."
    echo "الاستخدام الصحيح: sudo ./update.sh"
    exit 1
fi

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="/opt/ssh-quota-guard"

if [[ ! -d "$INSTALL_DIR" ]]; then
    err "لا يوجد تثبيت سابق في ${INSTALL_DIR}."
    echo "استخدم install.sh لتثبيت الأداة أولاً: sudo bash install.sh"
    exit 1
fi

log "تحديث تثبيت موجود في ${INSTALL_DIR} ..."

# ------------------------------------------------------------
# 1) نسخة احتياطية سريعة قبل التحديث (احتياط إضافي فوق backups/
#    التلقائية، تحديداً لمرحلة التحديث نفسها)
# ------------------------------------------------------------
TS="$(date +%Y%m%d_%H%M%S)"
PRE_UPDATE_BACKUP="${INSTALL_DIR}/backups/pre_update_${TS}"
mkdir -p "$PRE_UPDATE_BACKUP"
[[ -f "${INSTALL_DIR}/conf/users.conf" ]] && cp -a "${INSTALL_DIR}/conf/users.conf" "$PRE_UPDATE_BACKUP/"
[[ -f "${INSTALL_DIR}/conf/settings.conf" ]] && cp -a "${INSTALL_DIR}/conf/settings.conf" "$PRE_UPDATE_BACKUP/"
[[ -d "${INSTALL_DIR}/data" ]] && cp -a "${INSTALL_DIR}/data" "$PRE_UPDATE_BACKUP/"
ok "نسخة احتياطية قبل التحديث محفوظة في: $PRE_UPDATE_BACKUP"

# ------------------------------------------------------------
# 2) تحديث سكربتات bin (استبدال كامل، لأنها كود الأداة وليست بيانات)
# ------------------------------------------------------------
log "تحديث سكربتات bin ..."
mkdir -p "${INSTALL_DIR}/bin"
cp -f "$SRC_DIR"/bin/*.sh "${INSTALL_DIR}/bin/" 2>/dev/null || true
cp -f "$SRC_DIR"/bin/*.py "${INSTALL_DIR}/bin/" 2>/dev/null || true
chmod +x "${INSTALL_DIR}"/bin/*.sh
chmod +x "${INSTALL_DIR}"/bin/*.py 2>/dev/null || true
ok "تم تحديث سكربتات bin."

# ------------------------------------------------------------
# 3) تحديث لوحة الويب (ملفات web/) — استبدال كامل، لا بيانات هنا
# ------------------------------------------------------------
if [[ -d "$SRC_DIR/web" ]]; then
    log "تحديث ملفات لوحة الويب ..."
    mkdir -p "${INSTALL_DIR}/web"
    cp -rf "$SRC_DIR"/web/. "${INSTALL_DIR}/web/"
    ok "تم تحديث لوحة الويب."
fi

# ------------------------------------------------------------
# 4) دمج مفاتيح إعداد جديدة في settings.conf دون حذف/استبدال أي
#    قيمة موجودة بالفعل. أي مفتاح KEY= جديد في نسخة المصدر وغير
#    موجود في settings.conf الحالي يُضاف في نهاية الملف فقط.
# ------------------------------------------------------------
CUR_SETTINGS="${INSTALL_DIR}/conf/settings.conf"
SRC_SETTINGS="${SRC_DIR}/conf/settings.conf"
if [[ -f "$CUR_SETTINGS" && -f "$SRC_SETTINGS" ]]; then
    log "فحص وجود إعدادات جديدة لدمجها في settings.conf الحالي ..."
    ADDED=0
    while IFS= read -r line; do
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${line// /}" ]] && continue
        [[ "$line" != *"="* ]] && continue
        key="${line%%=*}"
        key="$(echo "$key" | xargs)"
        [[ -z "$key" ]] && continue
        if ! grep -qE "^${key}=" "$CUR_SETTINGS"; then
            {
                echo ""
                echo "# تمت إضافته تلقائياً بواسطة update.sh بتاريخ $(date '+%Y-%m-%d')"
                echo "$line"
            } >> "$CUR_SETTINGS"
            ADDED=$((ADDED + 1))
            log "  + تمت إضافة إعداد جديد: ${key}"
        fi
    done < "$SRC_SETTINGS"
    if [[ "$ADDED" -eq 0 ]]; then
        ok "لا توجد إعدادات جديدة، settings.conf الحالي محدَّث بالفعل."
    else
        ok "تمت إضافة ${ADDED} إعداد(ات) جديدة دون المساس بقيمك الحالية."
    fi
elif [[ ! -f "$CUR_SETTINGS" ]]; then
    warn "settings.conf غير موجود في التثبيت الحالي، سيتم نسخ النسخة الافتراضية."
    mkdir -p "${INSTALL_DIR}/conf"
    cp "$SRC_SETTINGS" "$CUR_SETTINGS"
fi

# ------------------------------------------------------------
# 5) users.conf, data/, webui_auth.conf, backups/, logs/ تبقى كما هي
#    تماماً — لا يتم لمسها إطلاقاً في هذا السكربت.
# ------------------------------------------------------------
ok "تم الحفاظ على users.conf وبيانات الاستهلاك وبيانات دخول اللوحة دون أي تغيير."

# ------------------------------------------------------------
# 6) تحديث/إنشاء خدمة systemd للوحة الويب إن لم تكن موجودة، أو
#    تحديث قالبها لو تغيّر، ثم إعادة تشغيلها لتطبيق كود السيرفر الجديد.
# ------------------------------------------------------------
SERVICE_FILE="/etc/systemd/system/ssh-quota-guard-web.service"
if [[ -f "$SRC_DIR/conf/ssh-quota-guard-web.service.template" ]]; then
    cp -f "$SRC_DIR/conf/ssh-quota-guard-web.service.template" "${INSTALL_DIR}/conf/ssh-quota-guard-web.service.template"
fi

if [[ -f "${INSTALL_DIR}/conf/ssh-quota-guard-web.service.template" ]]; then
    log "تحديث خدمة systemd للوحة الويب ..."
    # نحافظ على البورت الحالي لو كان معدَّلاً يدوياً في الخدمة القديمة
    CURRENT_PORT="8001"
    if [[ -f "$SERVICE_FILE" ]] && grep -qE '^Environment=SQG_WEB_PORT=' "$SERVICE_FILE"; then
        CURRENT_PORT="$(grep -E '^Environment=SQG_WEB_PORT=' "$SERVICE_FILE" | head -1 | cut -d= -f3)"
    fi
    sed -e "s#__INSTALL_DIR__#${INSTALL_DIR}#g" \
        "${INSTALL_DIR}/conf/ssh-quota-guard-web.service.template" > "$SERVICE_FILE"
    if [[ "$CURRENT_PORT" != "8001" && -n "$CURRENT_PORT" ]]; then
        sed -i "s/SQG_WEB_PORT=8001/SQG_WEB_PORT=${CURRENT_PORT}/" "$SERVICE_FILE"
    fi

    systemctl daemon-reload

    if [[ ! -f "${INSTALL_DIR}/conf/webui_auth.conf" ]]; then
        warn "لا توجد بيانات دخول للوحة الويب بعد. لن يتم تشغيل الخدمة الآن."
        echo "    اضبطها أولاً بالأمر:"
        echo "      sudo python3 ${INSTALL_DIR}/bin/set_webui_creds.py <username> <password>"
        echo "    ثم شغّل: sudo systemctl restart ssh-quota-guard-web"
    else
        systemctl enable ssh-quota-guard-web.service &>/dev/null || true
        systemctl restart ssh-quota-guard-web.service
        sleep 1
        if systemctl is-active --quiet ssh-quota-guard-web.service; then
            ok "تم إعادة تشغيل لوحة الويب بنجاح (المنفذ: ${CURRENT_PORT})."
        else
            err "تعذّر تشغيل خدمة لوحة الويب. راجع: journalctl -u ssh-quota-guard-web -n 50"
        fi
    fi
else
    warn "لم يُعثر على قالب خدمة لوحة الويب. لو هذا أول تحديث بعد إضافة اللوحة، شغّل install.sh مرة واحدة بدلاً من update.sh لإعداد اللوحة كاملة."
fi

# ------------------------------------------------------------
# 7) التأكد أن مهمة الـ cron لا تزال مضبوطة (لو كانت محذوفة يدوياً لأي سبب)
# ------------------------------------------------------------
CRON_FILE="/etc/cron.d/ssh-quota-guard"
if [[ ! -f "$CRON_FILE" ]]; then
    warn "مهمة cron الدورية غير موجودة، سيتم إعادة إنشائها ..."
    CRON_MARK="# ssh-quota-guard-auto"
    {
        echo "*/5 * * * * root ${INSTALL_DIR}/bin/guard.sh >> ${INSTALL_DIR}/logs/cron.log 2>&1 ${CRON_MARK}"
        echo "@reboot root ${INSTALL_DIR}/bin/setup_rules.sh >> ${INSTALL_DIR}/logs/cron.log 2>&1 ${CRON_MARK}"
    } > "$CRON_FILE"
    chmod 644 "$CRON_FILE"
    ok "تمت إعادة إنشاء مهمة cron."
fi

echo ""
echo "=================================================="
ok "تم تحديث SSH Quota Guard بنجاح."
echo "=================================================="
echo " مسار الأداة      : $INSTALL_DIR"
echo " لوحة تحكم الويب  : http://<IP_السيرفر>:${CURRENT_PORT:-8001}"
echo " نسخة احتياطية    : $PRE_UPDATE_BACKUP"
echo ""
echo " ملاحظة: users.conf وبيانات الاستهلاك وبيانات دخول اللوحة"
echo " لم تُمس إطلاقاً أثناء هذا التحديث."
echo "=================================================="
