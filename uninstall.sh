#!/bin/bash
# ============================================================
# uninstall.sh
# إلغاء تثبيت SSH Quota Guard بالكامل من السيرفر بأمان:
#
#   1. إيقاف وحذف خدمة لوحة الويب (ssh-quota-guard-web.service).
#   2. تنظيف قواعد iptables الخاصة بكل مستخدم مسجَّل حالياً في
#      users.conf (سلاسل فردية) قبل حذف السلاسل الرئيسية، حتى
#      لا تتبقى سلاسل يتيمة (orphaned chains) في جدول mangle.
#   3. إزالة مهمة الـ cron (/etc/cron.d/ssh-quota-guard).
#   4. حذف السلاسل الرئيسية (QUOTA_OUT_MARK / QUOTA_IN_RESTORE)
#      والجَمبات الخاصة بها من OUTPUT/INPUT.
#   5. حذف مجلد التثبيت بالكامل (/opt/ssh-quota-guard) — بما في
#      ذلك users.conf وبيانات الاستهلاك واللوق والنسخ الاحتياطية
#      وبيانات دخول لوحة الويب.
#
# مهم جداً: هذا السكربت لا يمس حسابات المستخدمين على النظام نفسه
# ولا يحذفها (فقط يوقف مراقبتها ويزيل قواعد الجدار الناري الخاصة
# بها). أي حساب سبق وحُذف فعلياً بواسطة guard.sh (BLOCK_ACTION=delete)
# في الماضي يبقى محذوفاً كما هو ولا يمكن التراجع عن ذلك من هنا.
#
# الاستخدام:
#   chmod +x uninstall.sh
#   sudo ./uninstall.sh
#
# خيار غير تفاعلي (للأتمتة/السكربتات، يتخطى تأكيد الكتابة اليدوية):
#   sudo ./uninstall.sh --yes
# ============================================================

set -uo pipefail

log()  { echo -e "\033[1;36m[*]\033[0m $1"; }
ok()   { echo -e "\033[1;32m[+]\033[0m $1"; }
warn() { echo -e "\033[1;33m[!]\033[0m $1"; }
err()  { echo -e "\033[1;31m[!]\033[0m $1"; }
line() { echo "--------------------------------------------------------------"; }

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    err "يجب تشغيل هذا السكربت بصلاحيات root."
    echo "الاستخدام الصحيح: sudo ./uninstall.sh"
    exit 1
fi

# -----------------------------------------------------------------------------
# تحديد مسار التثبيت ومحاولة تحميل common.sh + settings.conf منه إن وُجد،
# حتى نحصل على نفس القيم الحقيقية المستخدمة فعلياً (CHAIN_PREFIX، إلخ)
# بدل افتراض قيم ثابتة قد تكون اختلفت عن التثبيت الفعلي.
# -----------------------------------------------------------------------------
INSTALL_DIR="/opt/ssh-quota-guard"
CRON_FILE="/etc/cron.d/ssh-quota-guard"

SETTINGS_LOADED="no"
if [[ -f "${INSTALL_DIR}/bin/common.sh" && -f "${INSTALL_DIR}/conf/settings.conf" ]]; then
    # shellcheck source=/dev/null
    source "${INSTALL_DIR}/conf/settings.conf" 2>/dev/null && SETTINGS_LOADED="yes"
fi

# قيم افتراضية احتياطية لو تعذّر تحميل الإعدادات الفعلية لأي سبب
: "${BASE_DIR:=$INSTALL_DIR}"
: "${USERS_CONF:=${BASE_DIR}/conf/users.conf}"
: "${CHAIN_PREFIX:=QUOTA}"
MASTER_OUTPUT_CHAIN="${CHAIN_PREFIX}_OUT_MARK"
MASTER_INPUT_CHAIN="${CHAIN_PREFIX}_IN_RESTORE"

# دالة توليد اسم السلسلة الفردية لمستخدم (مطابقة لنفس منطق common.sh)
chain_name_for() {
    local username="$1"
    echo "${CHAIN_PREFIX}_${username}" | cut -c1-28
}

valid_username() {
    local username="$1"
    [[ "$username" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]
}

clear
line
echo "  إلغاء تثبيت SSH Quota Guard بالكامل"
line
echo ""
echo "  سيقوم هذا السكربت بما يلي بشكل نهائي ولا يمكن التراجع عنه:"
echo "    - إيقاف وحذف خدمة لوحة الويب (ssh-quota-guard-web) والمنفذ 8001"
echo "    - إيقاف مهمة الـ cron الدورية (كل 5 دقائق) وحذفها"
echo "    - إزالة كل قواعد iptables الخاصة بالأداة (لكل مستخدم + السلاسل الرئيسية)"
echo "    - حذف مجلد التثبيت بالكامل: ${INSTALL_DIR}"
echo "      (بما فيه: users.conf، بيانات الاستهلاك التراكمي، اللوق، النسخ الاحتياطية،"
echo "       وبيانات دخول لوحة الويب)"
echo ""
echo "  ملاحظة: لن يتم حذف أي حساب مستخدم فعلي من النظام. الأداة فقط"
echo "  ستتوقف عن مراقبتهم. أي حساب سبق حذفه تلقائياً في الماضي (BLOCK_ACTION=delete)"
echo "  يبقى محذوفاً كما هو — هذا السكربت لا يستطيع استرجاعه."
echo ""

if [[ "$SETTINGS_LOADED" == "yes" ]]; then
    ok "تم العثور على تثبيت قائم وتحميل إعداداته الفعلية من ${INSTALL_DIR}."
else
    warn "تعذّر العثور على تثبيت كامل في ${INSTALL_DIR} (أو common.sh/settings.conf مفقودان)."
    warn "سيُكمل السكربت بالقيم الافتراضية (CHAIN_PREFIX=${CHAIN_PREFIX}) لتنظيف ما تبقى قدر الإمكان."
fi
echo ""

# -----------------------------------------------------------------------------
# التأكيد
# -----------------------------------------------------------------------------
AUTO_YES="no"
for arg in "$@"; do
    [[ "$arg" == "--yes" || "$arg" == "-y" ]] && AUTO_YES="yes"
done

if [[ "$AUTO_YES" != "yes" ]]; then
    read -rp "اكتب DELETE بالحروف الكبيرة للتأكيد والمتابعة: " CONFIRM
    if [[ "$CONFIRM" != "DELETE" ]]; then
        err "تم إلغاء العملية. لم يتم تغيير أي شيء."
        exit 1
    fi
else
    warn "تم تمرير --yes، تخطي التأكيد التفاعلي."
fi
echo ""

# -----------------------------------------------------------------------------
# 1. إيقاف وحذف خدمة لوحة الويب أولاً
# -----------------------------------------------------------------------------
log "الخطوة 1/6: إيقاف وحذف خدمة لوحة الويب..."
WEB_SERVICE_FILE="/etc/systemd/system/ssh-quota-guard-web.service"
if systemctl list-unit-files 2>/dev/null | grep -q "ssh-quota-guard-web.service"; then
    systemctl stop ssh-quota-guard-web.service &>/dev/null || true
    systemctl disable ssh-quota-guard-web.service &>/dev/null || true
    ok "تم إيقاف خدمة لوحة الويب."
else
    ok "خدمة لوحة الويب غير مسجَّلة أصلاً، تخطي."
fi
if [[ -f "$WEB_SERVICE_FILE" ]]; then
    rm -f "$WEB_SERVICE_FILE"
    systemctl daemon-reload &>/dev/null || true
    ok "تم حذف ملف خدمة systemd الخاص باللوحة."
fi

# -----------------------------------------------------------------------------
# 2. إيقاف مهمة الـ cron، حتى لا يشتغل guard.sh أثناء عملية الحذف
# -----------------------------------------------------------------------------
log "الخطوة 2/6: إزالة مهمة الـ cron..."
if [[ -f "$CRON_FILE" ]]; then
    rm -f "$CRON_FILE"
    ok "تم حذف ${CRON_FILE}"
else
    ok "ملف الـ cron غير موجود أصلاً، تخطي"
fi

# -----------------------------------------------------------------------------
# 2. تنظيف قواعد iptables الخاصة بكل مستخدم مُدرج حالياً في users.conf
#    (نفس منطق manage_user.sh remove، لكن بدون الحاجة للقفل المشترك
#    لأن الأداة كلها بصدد الإزالة وcron متوقف بالفعل).
# -----------------------------------------------------------------------------
log "الخطوة 3/6: تنظيف قواعد iptables الخاصة بكل مستخدم مراقَب..."
if command -v iptables &>/dev/null; then
    if [[ -f "$USERS_CONF" ]]; then
        cleaned_count=0
        while IFS= read -r line_raw || [[ -n "$line_raw" ]]; do
            [[ "$line_raw" =~ ^[[:space:]]*# ]] && continue
            [[ -z "${line_raw// /}" ]] && continue
            username="$(echo "$line_raw" | cut -d: -f1 | xargs)"
            [[ -z "$username" ]] && continue
            valid_username "$username" || continue

            uid="$(id -u "$username" 2>/dev/null || true)"
            chain="$(chain_name_for "$username")"

            if [[ -n "$uid" ]]; then
                while iptables -t mangle -C "$MASTER_OUTPUT_CHAIN" -m owner --uid-owner "$uid" -j CONNMARK --set-mark "$uid" &>/dev/null; do
                    iptables -t mangle -D "$MASTER_OUTPUT_CHAIN" -m owner --uid-owner "$uid" -j CONNMARK --set-mark "$uid"
                done
                while iptables -t mangle -C "$MASTER_OUTPUT_CHAIN" -m owner --uid-owner "$uid" -j "$chain" &>/dev/null; do
                    iptables -t mangle -D "$MASTER_OUTPUT_CHAIN" -m owner --uid-owner "$uid" -j "$chain"
                done
                while iptables -t mangle -C "$MASTER_INPUT_CHAIN" -m mark --mark "$uid" -j "$chain" &>/dev/null; do
                    iptables -t mangle -D "$MASTER_INPUT_CHAIN" -m mark --mark "$uid" -j "$chain"
                done
            fi

            if iptables -t mangle -L "$chain" -n &>/dev/null; then
                iptables -t mangle -F "$chain" &>/dev/null || true
                iptables -t mangle -X "$chain" &>/dev/null || true
                cleaned_count=$((cleaned_count + 1))
            fi
        done < "$USERS_CONF"
        ok "تم تنظيف قواعد ${cleaned_count} مستخدم/مستخدمين من iptables."
    else
        warn "ملف users.conf غير موجود (${USERS_CONF})، تخطي تنظيف المستخدمين الفرديين."
    fi

    # تأمين إضافي: أي سلاسل QUOTA_* فردية تبقّت (مثلاً من users.conf تالف
    # أو حُذف قبل التنظيف) نمسحها كلها بالبحث عن البادئة مباشرة في iptables
    log "  فحص إضافي عن أي سلاسل ${CHAIN_PREFIX}_* متبقية لم تُنظَّف بعد..."
    leftover_chains="$(iptables -t mangle -S 2>/dev/null | awk -v p="${CHAIN_PREFIX}_" '
        $1=="-N" && index($2,p)==1 && $2!="'"${MASTER_OUTPUT_CHAIN}"'" && $2!="'"${MASTER_INPUT_CHAIN}"'" {print $2}')"
    if [[ -n "$leftover_chains" ]]; then
        while IFS= read -r ch; do
            [[ -z "$ch" ]] && continue
            # نزيل أي مرجع لها من السلاسل الرئيسية أولاً (best-effort)
            iptables -t mangle -S "$MASTER_OUTPUT_CHAIN" 2>/dev/null | grep -F -- "-j ${ch}" | while IFS= read -r rule; do
                iptables -t mangle -D "$MASTER_OUTPUT_CHAIN" ${rule#-A "$MASTER_OUTPUT_CHAIN" } &>/dev/null || true
            done
            iptables -t mangle -S "$MASTER_INPUT_CHAIN" 2>/dev/null | grep -F -- "-j ${ch}" | while IFS= read -r rule; do
                iptables -t mangle -D "$MASTER_INPUT_CHAIN" ${rule#-A "$MASTER_INPUT_CHAIN" } &>/dev/null || true
            done
            iptables -t mangle -F "$ch" &>/dev/null || true
            iptables -t mangle -X "$ch" &>/dev/null || true
            ok "  تم تنظيف سلسلة متبقية: $ch"
        done <<< "$leftover_chains"
    else
        ok "  لا توجد سلاسل فردية متبقية."
    fi
else
    warn "iptables غير مثبت على هذا النظام، تخطي كل خطوات تنظيف الجدار الناري."
fi

# -----------------------------------------------------------------------------
# 3. حذف السلاسل الرئيسية والجَمبات المرتبطة بها من OUTPUT/INPUT
# -----------------------------------------------------------------------------
log "الخطوة 4/6: حذف السلاسل الرئيسية (${MASTER_OUTPUT_CHAIN} / ${MASTER_INPUT_CHAIN})..."
if command -v iptables &>/dev/null; then
    while iptables -t mangle -C OUTPUT -j "$MASTER_OUTPUT_CHAIN" &>/dev/null; do
        iptables -t mangle -D OUTPUT -j "$MASTER_OUTPUT_CHAIN"
    done
    while iptables -t mangle -C INPUT -j "$MASTER_INPUT_CHAIN" &>/dev/null; do
        iptables -t mangle -D INPUT -j "$MASTER_INPUT_CHAIN"
    done

    if iptables -t mangle -L "$MASTER_OUTPUT_CHAIN" -n &>/dev/null; then
        iptables -t mangle -F "$MASTER_OUTPUT_CHAIN" &>/dev/null || true
        iptables -t mangle -X "$MASTER_OUTPUT_CHAIN" &>/dev/null || true
        ok "تم حذف ${MASTER_OUTPUT_CHAIN}"
    fi
    if iptables -t mangle -L "$MASTER_INPUT_CHAIN" -n &>/dev/null; then
        iptables -t mangle -F "$MASTER_INPUT_CHAIN" &>/dev/null || true
        iptables -t mangle -X "$MASTER_INPUT_CHAIN" &>/dev/null || true
        ok "تم حذف ${MASTER_INPUT_CHAIN}"
    fi
else
    warn "iptables غير مثبت، تخطي."
fi

# -----------------------------------------------------------------------------
# 4. نسخة احتياطية أخيرة اختيارية خارج مجلد التثبيت قبل المسح النهائي
#    (طبقة أمان إضافية: حتى لو المستخدم أكد DELETE، نحتفظ بنسخة جانبية
#    من users.conf والبيانات لمدة معقولة في /root بدل الفقد الكامل الفوري)
# -----------------------------------------------------------------------------
log "الخطوة 5/6: أخذ نسخة احتياطية أخيرة خارج مجلد التثبيت قبل الحذف النهائي..."
FINAL_BACKUP_DIR="/root/ssh-quota-guard-uninstall-backup-$(date +%Y%m%d_%H%M%S)"
if [[ -d "$INSTALL_DIR" ]]; then
    mkdir -p "$FINAL_BACKUP_DIR"
    [[ -f "$USERS_CONF" ]] && cp -a "$USERS_CONF" "$FINAL_BACKUP_DIR/users.conf" 2>/dev/null
    [[ -d "${BASE_DIR}/data" ]] && cp -a "${BASE_DIR}/data" "$FINAL_BACKUP_DIR/data" 2>/dev/null
    [[ -f "${BASE_DIR}/logs/guard.log" ]] && cp -a "${BASE_DIR}/logs/guard.log" "$FINAL_BACKUP_DIR/guard.log" 2>/dev/null
    [[ -f "${BASE_DIR}/conf/webui_auth.conf" ]] && cp -a "${BASE_DIR}/conf/webui_auth.conf" "$FINAL_BACKUP_DIR/webui_auth.conf" 2>/dev/null
    ok "تم حفظ نسخة أخيرة في: ${FINAL_BACKUP_DIR}"
    echo "     (هذه النسخة لن تُحذف تلقائياً؛ احذفها يدوياً لاحقاً إذا لم تعد بحاجتها)"
else
    warn "مجلد التثبيت ${INSTALL_DIR} غير موجود أصلاً، تخطي النسخ الاحتياطي الأخير."
fi

# -----------------------------------------------------------------------------
# 5. حذف مجلد التثبيت بالكامل
# -----------------------------------------------------------------------------
log "الخطوة 6/6: حذف مجلد التثبيت ${INSTALL_DIR} بالكامل..."
if [[ -d "$INSTALL_DIR" ]]; then
    rm -rf "$INSTALL_DIR"
    ok "تم حذف ${INSTALL_DIR} وكل محتوياته نهائياً."
else
    ok "مجلد التثبيت غير موجود أصلاً، تخطي."
fi

echo ""
line
ok "تم إلغاء تثبيت SSH Quota Guard بالكامل."
line
echo ""
echo "  ملخص:"
echo "    - خدمة لوحة الويب (المنفذ 8001): أُوقفت وحُذفت"
echo "    - مهمة الـ cron: أُزيلت"
echo "    - قواعد iptables: نُظِّفت (تحقق يدوياً بـ: iptables -t mangle -L -n -v)"
echo "    - مجلد التثبيت: حُذف"
echo "    - نسخة احتياطية أخيرة محفوظة في: ${FINAL_BACKUP_DIR}"
echo ""
echo "  ملاحظة: حسابات المستخدمين على النظام نفسها لم تُمس بهذا السكربت."
echo ""
line
