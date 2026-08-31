#!/bin/bash
# ============================================================
# guard.sh
# السكربت الرئيسي الذي يعمل دورياً عبر cron كل 5 دقائق.
#
# لكل مستخدم في users.conf:
#   1) يقرأ عدد البايتات المُسجَّل في سلسلة iptables الخاصة به
#      منذ آخر تصفير (iptables -Z يصفّر العداد بعد القراءة).
#   2) يضيف هذا الرقم إلى الاستهلاك التراكمي المخزَّن بملف
#      (لأن الحد شهري/سنوي وليس لحظياً، ولازم تراكم دائم
#      إلى أن يُصفَّر يدوياً عند تجديد اشتراك المستخدم).
#   3) يقارن التراكم بالحد المسموح (limit_in_mb).
#   4) إذا تجاوز الحد:
#        - يقطع كل جلسات SSH الحالية للمستخدم فوراً (pkill).
#        - وفق BLOCK_ACTION في settings.conf:
#            delete -> حذف الحساب نهائياً من النظام (userdel -r)
#                      + محاولة تنظيف سطره من قاعدة بيانات اللوحة
#            lock   -> تجميد الحساب فقط (passwd -l + nologin)
#        - يزيل قواعد iptables الخاصة به (تنظيف).
#        - يسجل كل شيء في اللوق.
# ============================================================

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/common.sh"

require_root
check_required_commands
ensure_dirs

# قفل مشترك لمنع تعارض guard.sh مع manage_user.sh/setup_rules.sh
# (بدون انتظار طويل هنا: لو مشغولة عملية تانية، نتخطى هذه الدورة
# ونحاول تاني بعد 5 دقائق مع الـ cron القادم بدل التعليق).
if ! acquire_global_lock "guard.sh" 5 "no"; then
    log_warn "تعذّر الحصول على القفل المشترك (عملية أخرى قيد التنفيذ). تم تخطي هذه الدورة."
    exit 0
fi

# قراءة عدد البايتات المسجلة في سلسلة مستخدم معيّن، ثم تصفيرها (Zero)
# ملاحظة: نستخدم "-L ... -Z" في أمر iptables واحد وقتما أمكن ذلك،
# فالتصفير يحدث فور طباعة القيم في نفس الاستدعاء، فتقل الفجوة
# الزمنية بين "القراءة" و"التصفير" مقارنة باستدعاءين منفصلين
# (لا يمكن إلغاؤها بالكامل لأن iptables نفسه لا يضمن ذرّية اللحظتين،
# لكن التقارب الزمني هنا يقلل احتمال ضياع بايتات وصلت بينهما).
read_and_zero_chain_bytes() {
    local chain="$1"
    local bytes=0

    if ! chain_exists "$chain"; then
        echo 0
        return
    fi

    bytes="$(iptables -t mangle -L "$chain" -Z "$chain" -n -v -x 2>/dev/null \
        | awk 'NR>2 {sum+=$2} END {print sum+0}')"

    echo "${bytes:-0}"
}

# إزالة كل قواعد iptables الخاصة بمستخدم (تنظيف كامل بعد الحظر/الحذف)
remove_user_iptables_rules() {
    local username="$1"
    local uid="$2"
    local chain
    chain="$(chain_name_for "$username")"

    local MASTER_OUTPUT_CHAIN="${CHAIN_PREFIX}_OUT_MARK"
    local MASTER_INPUT_CHAIN="${CHAIN_PREFIX}_IN_RESTORE"

    # حذف القواعد المرجعية في السلاسل الرئيسية أولاً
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

    # ثم حذف السلسلة نفسها
    if chain_exists "$chain"; then
        iptables -t mangle -F "$chain" &>/dev/null
        iptables -t mangle -X "$chain" &>/dev/null
    fi

    log_info "تم تنظيف قواعد iptables الخاصة بالمستخدم '$username'."
}

# محاولة تنظيف سطر المستخدم من ملف قاعدة بيانات اللوحة (اختياري وآمن)
clean_panel_db_entry() {
    local username="$1"

    if [[ "${CLEAN_PANEL_DB:-no}" != "yes" ]]; then
        return
    fi

    if [[ ! -f "${PANEL_DB_FILE:-}" ]]; then
        log_warn "ملف قاعدة بيانات اللوحة غير موجود (${PANEL_DB_FILE:-غير محدد})، تم تخطي التنظيف."
        return
    fi

    # نتحقق أولاً أن اسم المستخدم يظهر كـ "كلمة كاملة" وليس جزء من اسم آخر
    if grep -qE "(^|[^A-Za-z0-9_])${username}([^A-Za-z0-9_]|$)" "${PANEL_DB_FILE}"; then
        local backup="${PANEL_DB_FILE}.bak.$(date +%s)"
        cp -a "${PANEL_DB_FILE}" "$backup"
        grep -vE "(^|[^A-Za-z0-9_])${username}([^A-Za-z0-9_]|$)" "${PANEL_DB_FILE}" > "${PANEL_DB_FILE}.tmp" \
            && mv "${PANEL_DB_FILE}.tmp" "${PANEL_DB_FILE}"
        log_action "تم حذف سطر المستخدم '$username' من ${PANEL_DB_FILE} (نسخة احتياطية: $backup)."
    else
        log_info "لم يُعثر على سطر صريح للمستخدم '$username' في ${PANEL_DB_FILE} (تخطي)."
    fi
}

# إزالة سطر المستخدم من users.conf نفسه بعد تنفيذ الحظر بنجاح، حتى لا
# يظل مسجّلاً في قائمة المراقبة إلى الأبد ويظهر كل دورة "غير موجود،
# تخطي" رغم أن الأداة نفسها هي من نفّذت الحذف بالفعل.
remove_from_users_conf() {
    local username="$1"

    [[ ! -f "$USERS_CONF" ]] && return

    if grep -qE "^${username}:" "$USERS_CONF"; then
        sed -i "/^${username}:/d" "$USERS_CONF"
        log_action "تمت إزالة سطر المستخدم '$username' من users.conf تلقائياً بعد تنفيذ الحظر (لم يعد بحاجة للمراقبة)."
    fi
}

# تنفيذ إجراء الحظر الفعلي عند تجاوز الحد
enforce_block() {
    local username="$1"

    # نسخة احتياطية سريعة قبل أي إجراء لا رجعة فيه
    backup_state "before_block_${username}"

    log_action "!!! المستخدم '$username' تجاوز حد استهلاك البيانات المسموح به (بعد انتهاء فترة السماح). تنفيذ إجراء القطع."

    # 1) قطع كل الجلسات الحالية فوراً (SSH وأي عملية أخرى تابعة له)
    pkill -KILL -u "$username" 2>/dev/null
    log_action "تم قطع كافة جلسات/عمليات المستخدم '$username' فوراً."

    # 2) تنفيذ سياسة الحظر المختارة
    local deleted_from_system="no"
    case "${BLOCK_ACTION:-delete}" in
        delete)
            # حذف الحساب نهائياً من النظام مع مجلده الرئيسي
            if userdel -r "$username" &>/dev/null; then
                log_action "تم حذف حساب المستخدم '$username' نهائياً من النظام (userdel -r)."
                deleted_from_system="yes"
            else
                # لو فشل الحذف الكامل (مثلاً ملفات مستخدمة)، نجرب حذف بدون -r ثم نقفل كإجراء احتياطي
                log_warn "فشل الحذف الكامل لـ '$username' بـ userdel -r، محاولة حذف بديلة..."
                if userdel "$username" &>/dev/null; then
                    log_action "تم حذف حساب '$username' (بدون حذف المجلد الرئيسي بسبب تعارض)."
                    deleted_from_system="yes"
                else
                    log_error "تعذّر حذف المستخدم '$username' نهائياً. تم اللجوء لقفل الحساب كإجراء احتياطي."
                    passwd -l "$username" &>/dev/null
                    usermod -s /usr/sbin/nologin "$username" &>/dev/null
                fi
            fi
            ;;
        lock)
            passwd -l "$username" &>/dev/null
            usermod -s /usr/sbin/nologin "$username" &>/dev/null
            log_action "تم تجميد حساب المستخدم '$username' (قفل + shell=nologin) دون حذفه."
            ;;
        *)
            log_error "قيمة BLOCK_ACTION غير معروفة: ${BLOCK_ACTION:-}. لم يُتخذ أي إجراء حظر."
            ;;
    esac

    # 3) محاولة تنظيف سطره من قاعدة بيانات اللوحة (إن وُجد)
    clean_panel_db_entry "$username"

    # 4) تنظيف بيانات المتابعة الخاصة به (ملف الاستهلاك + علامة فترة السماح)
    rm -f "$(usage_file_for "$username")"
    clear_overlimit_marker "$username"

    # 5) لو الحساب اتحذف فعلياً من النظام (مش مجرد قفل)، نشيل سطره من
    # users.conf كمان حتى لا يظل مسجَّلاً في قائمة المراقبة إلى الأبد.
    # في حالة "lock" نتعمّد الإبقاء عليه في users.conf لأن الحساب نفسه
    # لسه موجود على النظام (مجمّد بس) وقد يُفتح يدوياً لاحقاً.
    if [[ "$deleted_from_system" == "yes" ]]; then
        remove_from_users_conf "$username"
    fi
}

# معالجة مستخدم واحد
process_user() {
    local username="$1"
    local limit_mb="$2"

    if ! valid_username "$username"; then
        log_error "سطر غير صالح في users.conf: اسم مستخدم '$username' مرفوض (تجاهل الحماية منعاً للأخطاء)."
        return
    fi

    if ! user_exists "$username"; then
        log_warn "المستخدم '$username' غير موجود على النظام (ربما حُذف مسبقاً). تخطي."
        return
    fi

    if ! [[ "$limit_mb" =~ ^[0-9]+$ ]]; then
        log_error "سطر غير صالح في users.conf للمستخدم '$username': الحد '$limit_mb' ليس رقماً. تجاهل."
        return
    fi

    local uid
    uid="$(get_uid "$username")"
    local chain
    chain="$(chain_name_for "$username")"

    # قراءة البايتات الجديدة منذ آخر فحص وتصفيرها
    local new_bytes
    new_bytes="$(read_and_zero_chain_bytes "$chain")"

    # تحديث الاستهلاك التراكمي
    local old_total new_total
    old_total="$(read_stored_usage "$username")"
    new_total=$(( old_total + new_bytes ))
    write_stored_usage "$username" "$new_total"

    # إذا الحد = 0 يعني مراقبة فقط بدون حظر
    if [[ "$limit_mb" -eq 0 ]]; then
        log_info "المستخدم '$username': استهلاك تراكمي $(bytes_to_mb_display "$new_total") MB (مراقبة فقط، بدون حد)."
        return
    fi

    local limit_bytes
    limit_bytes="$(mb_to_bytes "$limit_mb")"

    # تنبيه مبكر عند اقتراب الحد (اختياري، للّوق فقط)
    local warn_bytes
    warn_bytes=$(( limit_bytes * WARN_THRESHOLD_PERCENT / 100 ))
    if [[ "$new_total" -ge "$warn_bytes" && "$new_total" -lt "$limit_bytes" ]]; then
        log_warn "المستخدم '$username' اقترب من حده: $(bytes_to_mb_display "$new_total") MB من أصل ${limit_mb} MB."
    fi

    if [[ "$new_total" -ge "$limit_bytes" ]]; then
        local grace="${GRACE_PERIOD_SECONDS:-0}"
        if [[ "$grace" -le 0 ]]; then
            # فترة السماح معطّلة: نفّذ الحظر فوراً (السلوك القديم)
            log_action "المستخدم '$username' استهلك $(bytes_to_mb_display "$new_total") MB من أصل ${limit_mb} MB المسموحة."
            enforce_block "$username"
            remove_user_iptables_rules "$username" "$uid"
        else
            local elapsed
            elapsed="$(mark_overlimit_and_get_elapsed "$username")"
            if [[ "$elapsed" -ge "$grace" ]]; then
                log_action "المستخدم '$username' استهلك $(bytes_to_mb_display "$new_total") MB من أصل ${limit_mb} MB، وانتهت فترة السماح (${grace}s). تنفيذ الحظر."
                enforce_block "$username"
                remove_user_iptables_rules "$username" "$uid"
                clear_overlimit_marker "$username"
            else
                log_warn "المستخدم '$username' تجاوز الحد ($(bytes_to_mb_display "$new_total")/${limit_mb} MB) منذ ${elapsed}s. سيُنفَّذ الحظر بعد $(( grace - elapsed ))s ما لم يُرفَع الحد."
            fi
        fi
    else
        # لو رجع تحت الحد (مثلاً بعد رفع الحد يدوياً أثناء فترة السماح) نلغي العدّاد
        clear_overlimit_marker "$username"
        log_info "المستخدم '$username': $(bytes_to_mb_display "$new_total") / ${limit_mb} MB."
    fi
}

main() {
    if [[ ! -f "$USERS_CONF" ]]; then
        log_error "ملف المستخدمين غير موجود: $USERS_CONF"
        exit 1
    fi

    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${line// /}" ]] && continue

        local username limit
        username="$(echo "$line" | cut -d: -f1 | xargs)"
        limit="$(echo "$line" | cut -d: -f2 | xargs)"

        [[ -z "$username" ]] && continue
        [[ -z "$limit" ]] && limit=0

        process_user "$username" "$limit"
    done < "$USERS_CONF"
}

main "$@"
