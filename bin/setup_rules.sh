#!/bin/bash
# ============================================================
# setup_rules.sh
# ينشئ / يزامن قواعد iptables لمراقبة ترافيك كل مستخدم SSH
# بناءً على UID، باستخدام تقنية CONNMARK لالتقاط الترافيك
# الصادر (OUTPUT) والوارد المرتبط به (INPUT) معاً.
#
# آلية العمل باختصار:
#   1) في mangle/OUTPUT: أي حزمة صادرة من عملية تابعة لـ UID
#      المستخدم تُوسم (MARK) برقم مميز، ثم CONNMARK يحفظ هذه
#      العلامة على الاتصال (connection) بالكامل.
#   2) في mangle/INPUT: نسترجع العلامة المحفوظة على الاتصال
#      (connmark --restore-mark) فتُطبَّق نفس العلامة تلقائياً
#      على حزم الرد الواردة، حتى لو كانت الحزمة نفسها لا تحمل
#      معلومة UID مباشرة (اتصال SSH tunnel مثلاً).
#   3) لكل مستخدم سلسلة مخصصة تُستخدم فقط لعدّ البايتات
#      (byte counter) عبر iptables -L -v -x دون أي إجراء حظر
#      حقيقي هنا؛ الحظر مسؤولية guard.sh.
#
# يمكن تشغيل هذا السكربت بأمان أكثر من مرة (idempotent):
# لن يكرر القواعد الموجودة بالفعل.
# ============================================================

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/common.sh"

require_root
check_required_commands
ensure_dirs

# دعم --no-lock: يُستخدم فقط لما يستدعينا سكربت آخر (مثل manage_user.sh)
# يكون هو نفسه ماسك القفل المشترك بالفعل، لتفادي deadlock ذاتي.
SKIP_LOCK="no"
for arg in "$@"; do
    [[ "$arg" == "--no-lock" ]] && SKIP_LOCK="yes"
done
if [[ "$SKIP_LOCK" != "yes" ]]; then
    acquire_global_lock "setup_rules.sh" "${MAX_LOCK_WAIT_SECONDS:-30}"
fi

if [[ ! -f "$USERS_CONF" ]]; then
    log_error "ملف المستخدمين غير موجود: $USERS_CONF"
    exit 1
fi

# --- تجهيز السلاسل الرئيسية العامة (تُنشأ مرة واحدة فقط) ---

# سلسلة تجميعية عامة في OUTPUT لوسم الاتصالات الجديدة حسب UID
MASTER_OUTPUT_CHAIN="${CHAIN_PREFIX}_OUT_MARK"
MASTER_INPUT_CHAIN="${CHAIN_PREFIX}_IN_RESTORE"

create_master_chains() {
    if ! iptables -t mangle -L "$MASTER_OUTPUT_CHAIN" -n &>/dev/null; then
        iptables -t mangle -N "$MASTER_OUTPUT_CHAIN"
        log_info "تم إنشاء السلسلة الرئيسية: $MASTER_OUTPUT_CHAIN"
    fi
    if ! iptables -t mangle -C OUTPUT -j "$MASTER_OUTPUT_CHAIN" &>/dev/null; then
        iptables -t mangle -A OUTPUT -j "$MASTER_OUTPUT_CHAIN"
    fi

    if ! iptables -t mangle -L "$MASTER_INPUT_CHAIN" -n &>/dev/null; then
        iptables -t mangle -N "$MASTER_INPUT_CHAIN"
        log_info "تم إنشاء السلسلة الرئيسية: $MASTER_INPUT_CHAIN"
    fi
    if ! iptables -t mangle -C INPUT -j "$MASTER_INPUT_CHAIN" &>/dev/null; then
        iptables -t mangle -A INPUT -j "$MASTER_INPUT_CHAIN"
    fi

    # أول خطوة في INPUT: استرجاع أي علامة محفوظة على هذا الاتصال من قبل
    if ! iptables -t mangle -C "$MASTER_INPUT_CHAIN" -j CONNMARK --restore-mark &>/dev/null; then
        iptables -t mangle -A "$MASTER_INPUT_CHAIN" -j CONNMARK --restore-mark
    fi
}

# إنشاء قواعد مستخدم واحد
setup_user_rules() {
    local username="$1"
    local uid
    uid="$(get_uid "$username")"

    if [[ -z "$uid" ]]; then
        log_warn "تخطي: المستخدم '$username' غير موجود على النظام (تأكد من users.conf)."
        return 1
    fi

    local chain
    chain="$(chain_name_for "$username")"

    # 1) سلسلة العدّاد الخاصة بالمستخدم (لو موجودة نتجاهل الإنشاء)
    if ! iptables -t mangle -L "$chain" -n &>/dev/null; then
        iptables -t mangle -N "$chain"
        log_info "أُنشئت سلسلة العدّاد للمستخدم: $username (chain=$chain)"
    fi

    # قاعدة عدّ فقط (RETURN) — نعتمد على عداد الحزم/البايتات الخاص بهذه القاعدة
    if ! iptables -t mangle -C "$chain" -j RETURN &>/dev/null; then
        iptables -t mangle -A "$chain" -j RETURN
    fi

    # 2) في OUTPUT: أي اتصال جديد صادر من هذا الـ UID -> علّمه برقم UID نفسه ثم مرّره لسلسلة العدّاد
    if ! iptables -t mangle -C "$MASTER_OUTPUT_CHAIN" -m owner --uid-owner "$uid" -j CONNMARK --set-mark "$uid" &>/dev/null; then
        iptables -t mangle -A "$MASTER_OUTPUT_CHAIN" -m owner --uid-owner "$uid" -j CONNMARK --set-mark "$uid"
    fi
    if ! iptables -t mangle -C "$MASTER_OUTPUT_CHAIN" -m owner --uid-owner "$uid" -j "$chain" &>/dev/null; then
        iptables -t mangle -A "$MASTER_OUTPUT_CHAIN" -m owner --uid-owner "$uid" -j "$chain"
    fi

    # 3) في INPUT: بعد استرجاع العلامة، أي حزمة تحمل mark = uid هذا المستخدم -> مرّرها لسلسلة العدّاد
    if ! iptables -t mangle -C "$MASTER_INPUT_CHAIN" -m mark --mark "$uid" -j "$chain" &>/dev/null; then
        iptables -t mangle -A "$MASTER_INPUT_CHAIN" -m mark --mark "$uid" -j "$chain"
    fi

    log_info "تمت مزامنة قواعد iptables للمستخدم '$username' (UID=$uid)."
}

main() {
    create_master_chains

    local count=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        # تجاهل التعليقات والأسطر الفارغة
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${line// /}" ]] && continue

        local username limit
        username="$(echo "$line" | cut -d: -f1 | xargs)"
        limit="$(echo "$line" | cut -d: -f2 | xargs)"

        [[ -z "$username" ]] && continue

        if ! valid_username "$username"; then
            log_error "سطر غير صالح في users.conf: اسم مستخدم '$username' مرفوض (تجاهل)."
            continue
        fi

        setup_user_rules "$username"
        count=$((count + 1))
    done < "$USERS_CONF"

    log_info "انتهت مزامنة القواعد لعدد $count مستخدم/مستخدمين."
}

main "$@"
