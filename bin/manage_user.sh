#!/bin/bash
# ============================================================
# manage_user.sh
# أداة سطر أوامر سهلة لإدارة مستخدمي الأداة، بدلاً من تعديل
# ملف users.conf يدوياً.
#
# الاستخدام:
#   manage_user.sh add    <username> <limit_mb>
#   manage_user.sh update <username> <new_limit_mb>
#   manage_user.sh remove <username>
#   manage_user.sh list
#   manage_user.sh reset  <username>      # تصفير عداد الاستهلاك التراكمي (عند التجديد الشهري/السنوي)
#   manage_user.sh status <username>      # عرض الاستهلاك الحالي مقابل الحد
# ============================================================

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/common.sh"

require_root
check_required_commands
ensure_dirs

# قفل مشترك: يمنع أي تعارض مع guard.sh أو setup_rules.sh لو اتشغلوا
# في نفس اللحظة (مثلاً: إضافة مستخدم وقت ما دورة الفحص الدورية شغالة)
acquire_global_lock "manage_user.sh" "${MAX_LOCK_WAIT_SECONDS:-30}"

usage() {
    cat <<EOF
الاستخدام:
  $0 add    <username> <limit_mb>     إضافة مستخدم جديد للمراقبة (وينشئ قواعد iptables تلقائياً)
  $0 update <username> <new_limit_mb> تعديل حد مستخدم موجود
  $0 remove <username>                إيقاف مراقبة مستخدم وإزالة قواعده (بدون حذف حسابه من النظام)
  $0 list                             عرض كل المستخدمين المراقَبين وحدودهم
  $0 reset  <username>                تصفير عداد الاستهلاك التراكمي (استخدمه عند تجديد الاشتراك)
  $0 status <username>                عرض الاستهلاك الحالي مقابل الحد المسموح
EOF
    exit 1
}

[[ $# -lt 1 ]] && usage

cmd="$1"
shift || true

case "$cmd" in
    add)
        [[ $# -ne 2 ]] && usage
        username="$1"
        limit_mb="$2"

        require_valid_username "$username"

        if ! user_exists "$username"; then
            log_error "المستخدم '$username' غير موجود على النظام. أنشئه أولاً من لوحة SSH Plus ثم أعد المحاولة."
            exit 1
        fi

        if ! [[ "$limit_mb" =~ ^[0-9]+$ ]]; then
            log_error "الحد يجب أن يكون رقماً صحيحاً بالميجابايت."
            exit 1
        fi

        if grep -qE "^${username}:" "$USERS_CONF"; then
            log_warn "المستخدم '$username' موجود بالفعل في users.conf. استخدم 'update' بدلاً من 'add'."
            exit 1
        fi

        backup_state "add_${username}"
        echo "${username}:${limit_mb}" >> "$USERS_CONF"
        log_action "تمت إضافة المستخدم '$username' بحد ${limit_mb} MB."

        # إنشاء قواعد iptables فوراً لهذا المستخدم دون الحاجة لانتظار الدورة القادمة
        # (نستخدم --no-lock لأن هذا السكربت نفسه ماسك القفل المشترك بالفعل،
        # وتشغيل setup_rules.sh عادي كان سيتعلّق في انتظار قفل ماسكه نفس العملية)
        bash "${SCRIPT_DIR}/setup_rules.sh" --no-lock
        echo "تمت إضافة '$username' بنجاح بحد ${limit_mb} ميجابايت، وتم تفعيل المراقبة فوراً."
        ;;

    update)
        [[ $# -ne 2 ]] && usage
        username="$1"
        new_limit="$2"

        require_valid_username "$username"

        if ! [[ "$new_limit" =~ ^[0-9]+$ ]]; then
            log_error "الحد يجب أن يكون رقماً صحيحاً بالميجابايت."
            exit 1
        fi

        if ! grep -qE "^${username}:" "$USERS_CONF"; then
            log_error "المستخدم '$username' غير موجود في users.conf. استخدم 'add' لإضافته."
            exit 1
        fi

        backup_state "update_${username}"
        sed -i "s/^${username}:.*/${username}:${new_limit}/" "$USERS_CONF"
        log_action "تم تحديث حد المستخدم '$username' إلى ${new_limit} MB."
        # لو تم رفع الحد فوق الاستهلاك الحالي، نلغي أي علامة فترة سماح قائمة
        clear_overlimit_marker "$username"
        echo "تم تحديث الحد بنجاح."
        ;;

    remove)
        [[ $# -ne 1 ]] && usage
        username="$1"

        require_valid_username "$username"

        if ! grep -qE "^${username}:" "$USERS_CONF"; then
            log_warn "المستخدم '$username' غير موجود أصلاً في users.conf."
            exit 0
        fi

        backup_state "remove_${username}"
        sed -i "/^${username}:/d" "$USERS_CONF"

        uid="$(get_uid "$username")"
        chain="$(chain_name_for "$username")"
        MASTER_OUTPUT_CHAIN="${CHAIN_PREFIX}_OUT_MARK"
        MASTER_INPUT_CHAIN="${CHAIN_PREFIX}_IN_RESTORE"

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
        if chain_exists "$chain"; then
            iptables -t mangle -F "$chain" &>/dev/null
            iptables -t mangle -X "$chain" &>/dev/null
        fi

        rm -f "$(usage_file_for "$username")"
        clear_overlimit_marker "$username"
        log_action "تمت إزالة المستخدم '$username' من المراقبة (حسابه بالنظام لم يُمس)."
        echo "تمت إزالة '$username' من قائمة المراقبة."
        ;;

    list)
        printf "%-20s %-15s %-20s\n" "المستخدم" "الحد (MB)" "الاستهلاك الحالي (MB)"
        printf "%-20s %-15s %-20s\n" "--------" "---------" "----------------------"
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ "$line" =~ ^[[:space:]]*# ]] && continue
            [[ -z "${line// /}" ]] && continue
            u="$(echo "$line" | cut -d: -f1 | xargs)"
            l="$(echo "$line" | cut -d: -f2 | xargs)"
            [[ -z "$u" ]] && continue
            if ! valid_username "$u"; then
                printf "%-20s %-15s %-20s\n" "(سطر غير صالح)" "-" "-"
                continue
            fi
            used_bytes="$(read_stored_usage "$u")"
            used_mb="$(bytes_to_mb_display "$used_bytes")"
            printf "%-20s %-15s %-20s\n" "$u" "$l" "$used_mb"
        done < "$USERS_CONF"
        ;;

    reset)
        [[ $# -ne 1 ]] && usage
        username="$1"
        require_valid_username "$username"
        backup_state "reset_${username}"
        write_stored_usage "$username" 0
        clear_overlimit_marker "$username"
        log_action "تم تصفير عداد الاستهلاك التراكمي للمستخدم '$username' (تجديد اشتراك)."
        echo "تم تصفير الاستهلاك المسجل لـ '$username'."
        ;;

    status)
        [[ $# -ne 1 ]] && usage
        username="$1"
        require_valid_username "$username"
        if ! grep -qE "^${username}:" "$USERS_CONF"; then
            echo "المستخدم '$username' غير مسجّل في المراقبة."
            exit 1
        fi
        limit="$(grep -E "^${username}:" "$USERS_CONF" | cut -d: -f2 | xargs)"
        used_bytes="$(read_stored_usage "$username")"
        used_mb="$(bytes_to_mb_display "$used_bytes")"
        echo "المستخدم: $username"
        echo "الحد المسموح: ${limit} MB"
        echo "الاستهلاك الحالي: ${used_mb} MB"
        ;;

    *)
        usage
        ;;
esac
