#!/usr/bin/env bash
# SmartDNS 生命周期与 1stream 管理入口；数据不依赖菜单下载版本目录。
# 依赖在 main.sh 显式登记；不改变 SOGA 配置、进程或路由。

SD_SOURCE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd) || exit 1
SD_STATE=/var/lib/vps-smartdns-manager
SD_CONFIG=/etc/vps-smartdns-manager.conf
SD_LIB=/usr/local/lib/vps-smartdns-manager
SD_BIN=$SD_LIB/run-smartdns
SD_SERVICE=vps-smartdns-manager.service
SD_RESOLV=/etc/resolv.conf
# 与旧菜单 2 共用系统 DNS 锁，阻止跨入口同时接管。
SD_LOCK=/run/lock/vps-smartdns.lock
SD_WORK=''

# shellcheck source=scripts/smartdns-config.sh
source "$SD_SOURCE_DIR/smartdns-config.sh" || return 1 2>/dev/null || exit 1
# shellcheck source=scripts/smartdns-system.sh
source "$SD_SOURCE_DIR/smartdns-system.sh" || return 1 2>/dev/null || exit 1

sd_yes() {
    local reply
    IFS= read -r -p "$1 [y/N]：" reply || return 1
    [[ $reply == y || $reply == Y ]]
}

sd_selected_mode() {
    local mode=''
    [[ ! -r $SD_STATE/mode ]] || IFS= read -r mode < "$SD_STATE/mode"
    case $mode in normal|1stream) printf '%s\n' "$mode" ;; *) printf 'other\n' ;; esac
}

sd_bundle_hash() {
    local dir=$1 file
    # 只比较影响配置的内容，避免时间戳导致假更新；不输出接入主机名。
    for file in upstreams host official.list custom.conf; do
        printf '%s\n' "$file"
        if [[ -f $dir/$file ]]; then sha256sum < "$dir/$file"; else printf 'missing\n'; fi
    done | sha256sum | cut -d ' ' -f 1
}

sd_candidate_ready() {
    [[ -s $SD_STATE/candidate/host && -s $SD_STATE/candidate/official.list && -s $SD_STATE/candidate/upstreams ]] &&
        sd_validate_bundle "$SD_STATE/candidate" 1stream >/dev/null 2>&1
}

sd_managed_config_matches() {
    local expected actual
    [[ -f $SD_CONFIG && -r $SD_STATE/active/config.sha256 ]] || return 1
    IFS= read -r expected < "$SD_STATE/active/config.sha256"
    actual=$(sha256sum < "$SD_CONFIG") || return 1
    [[ ${actual%% *} == "$expected" ]]
}

sd_manager_status() {
    local mode running=false pending=false
    printf '\n========== SmartDNS 管理 ==========\n'
    SD_STATUS_OWNER=''
    SD_STATUS_RUNNING=''
    sd_system_status
    mode=$(sd_selected_mode)
    systemctl is-active --quiet "$SD_SERVICE" 2>/dev/null && running=true
    if [[ $SD_STATUS_OWNER == external ]]; then
        mode=other
        running=false
        [[ $SD_STATUS_RUNNING != yes ]] || running=true
    fi
    if [[ -f $SD_CONFIG ]] && ! sd_managed_config_matches; then mode=other; fi
    if [[ $SD_STATUS_RUNNING == unknown ]]; then printf '目前配置（服务状态无法确认）：'
    elif [[ $running == true ]]; then printf '目前配置：'; else printf '已选配置（服务未运行）：'; fi
    case $mode in normal) printf '普通 DNS\n' ;; 1stream) printf '1stream 分流\n' ;; *) printf '其他配置\n' ;; esac
    if sd_candidate_ready; then
        [[ $(sd_bundle_hash "$SD_STATE/candidate") == "$(sd_bundle_hash "$SD_STATE/active")" ]] || pending=true
        printf '1stream：已配置'
        if [[ $mode != 1stream || $running != true ]]; then printf '，未启用'; fi
        if [[ $pending == true ]]; then printf '，有待套用变更'; fi
        printf '\n'
    elif [[ -e $SD_STATE/candidate ]]; then
        printf '1stream：已保存，但候选配置校验异常；请检查或重新初始化。\n'
    else
        printf '1stream：未配置\n'
    fi
    [[ ! -f $SD_STATE/pending ]] || printf '异常：存在未完成事务，必须先恢复。\n'
}

sd_new_work() {
    local source=''
    sd_clear_work
    install -d -m 700 "$SD_STATE" || return 1
    SD_WORK=$(mktemp -d "$SD_STATE/.candidate.XXXXXX") || return 1
    if [[ -d $SD_STATE/candidate ]]; then source=$SD_STATE/candidate
    elif [[ -d $SD_STATE/active ]]; then source=$SD_STATE/active; fi
    if [[ -n $source ]]; then cp -a -- "$source/." "$SD_WORK/" || return 1; fi
    # 原始上游只来自生命周期模块确认的首次备份，不能沿用外部编辑值。
    if [[ -f $SD_STATE/original/upstreams ]]; then
        cp -- "$SD_STATE/original/upstreams" "$SD_WORK/upstreams" || return 1
    fi
    [[ -f $SD_WORK/custom.conf ]] || : > "$SD_WORK/custom.conf"
}

sd_clear_work() {
    if [[ -n $SD_WORK && $SD_WORK == "$SD_STATE"/.candidate.* && -d $SD_WORK && ! -L $SD_WORK ]]; then
        rm -rf -- "$SD_WORK"
    fi
    SD_WORK=''
}

sd_save_candidate() {
    local source=$1 target link file
    [[ -s $source/host && -s $source/official.list && -s $source/upstreams ]] || return 1
    install -d -m 700 "$SD_STATE/bundles" || return 1
    target=$(mktemp -d "$SD_STATE/bundles/version.XXXXXX") || return 1
    cp -a -- "$source/." "$target/" || return 1
    sha256sum < "$target/official.list" | cut -d ' ' -f 1 > "$target/rules.sha256" || return 1
    sd_bundle_hash "$target" > "$target/bundle.sha256" || return 1
    date -u '+%Y-%m-%dT%H:%M:%SZ' > "$target/saved-at" || return 1
    for file in "$target"/*; do [[ ! -f $file ]] || chmod 600 "$file" || return 1; done
    # 发布一个链接，而不是逐文件更新，确保候选的地址/规则/自定义始终一致。
    [[ ! -e $SD_STATE/candidate || -L $SD_STATE/candidate ]] || {
        printf '候选目录类型异常，已保留原数据，未发布。\n' >&2; return 1;
    }
    link=$SD_STATE/.candidate-link.$$
    ln -s -- "bundles/${target##*/}" "$link" || return 1
    mv -Tf -- "$link" "$SD_STATE/candidate" || return 1
    printf '候选配置已保存（接入地址仅保存在本机）。\n'
}

sd_print_changes() {
    local candidate=$1 file label any=false
    printf '本次将一起套用的候选变更：\n'
    for file in host official.list custom.conf; do
        case $file in host) label='1stream 接入地址（已遮蔽）' ;; official.list) label='官方分流规则' ;; custom.conf) label='本地自定义规则' ;; esac
        if ! cmp -s -- "$candidate/$file" "$SD_STATE/active/$file"; then
            printf '  - %s\n' "$label"; any=true
        fi
    done
    [[ $any != false ]] || printf '  - 候选内容与已选版本一致\n'
    if [[ -s $candidate/rules.sha256 ]]; then
        printf '官方规则 SHA-256：'; cat -- "$candidate/rules.sha256"
    fi
}

sd_offer_apply() {
    if [[ $(sd_selected_mode) == 1stream ]] && systemctl is-active --quiet "$SD_SERVICE"; then
        sd_print_changes "$SD_STATE/candidate"
        if sd_yes '现在套用全部候选变更'; then
            sd_apply 1stream "$SD_STATE/candidate" yes || return 1
            printf '变更已套用；应用缓存及既有连接可能延后反映结果。\n'
        else
            printf '已保存，暂未套用；继续使用原有效版本。\n'
        fi
    else
        printf '已保存但未启用；当前模式、启停及系统 DNS 保持不变。\n'
    fi
}

sd_read_host() {
    local host
    printf '请输入面板提供的 1stream 接入地址，只输入主机名（不含 https:// 和路径）；空行取消。\n'
    # 输入地址不回显，错误也不带原输入，减少终端记录泄露。
    IFS= read -r -s -p '1stream 接入地址：' host || { printf '\n'; return 1; }
    printf '\n'
    [[ -n $host ]] || { printf '已取消。\n'; return 1; }
    sd_valid_host "$host" || { printf '主机名格式无效，未保存。\n' >&2; return 1; }
    printf '%s\n' "$host" > "$SD_WORK/host"
}

sd_initialize() {
    if [[ ! -f $SD_STATE/managed ]]; then sd_install || return 1; fi
    sd_new_work || return 1
    printf '正在下载并核对官方分流规则……\n'
    sd_download_rules "$SD_WORK/official.list" || { sd_clear_work; return 1; }
    sd_read_host || { sd_clear_work; return 1; }
    sd_test_candidate "$SD_WORK" 1stream || { printf '初始化测试未通过，保留原配置。\n'; sd_clear_work; return 1; }
    sd_save_candidate "$SD_WORK" || { sd_clear_work; return 1; }
    sd_clear_work
    printf '1stream 初始化完成。\n'
    if sd_yes '是否切换为 1stream 分流并套用候选配置'; then
        sd_switch_mode 1stream || { printf '初始化资料已保存，但切换失败；请检查后重试。\n'; return 1; }
    fi
    return 0
}

sd_change_host() {
    sd_candidate_ready || { printf '请先初始化 1stream。\n'; return 1; }
    sd_new_work || return 1
    sd_read_host || { sd_clear_work; return 1; }
    sd_test_candidate "$SD_WORK" 1stream || { printf '新接入测试失败，保留旧配置。\n'; sd_clear_work; return 1; }
    sd_save_candidate "$SD_WORK" || { sd_clear_work; return 1; }
    sd_clear_work
    sd_offer_apply
}

sd_edit_custom() {
    sd_candidate_ready || { printf '请先初始化 1stream。\n'; return 1; }
    command -v nano >/dev/null 2>&1 || { printf '缺少 nano；请先运行 apt install nano，未修改配置。\n'; return 1; }
    sd_new_work || return 1
    printf '只允许 nameserver /域名/normal 或 nameserver /域名/onestream，以及 # 注释和空行。\n'
    printf '同域名的自定义规则覆盖官方规则；子域按更具体的规则匹配。其他 SmartDNS 指令均禁止。\n'
    while true; do
        nano -- "$SD_WORK/custom.conf" || { printf '编辑取消，未保存。\n'; sd_clear_work; return 1; }
        if cmp -s -- "$SD_WORK/custom.conf" "$SD_STATE/candidate/custom.conf"; then
            printf '自定义内容没有变化。\n'; sd_clear_work; return 0
        fi
        if sd_test_candidate "$SD_WORK" 1stream; then break; fi
        printf '完整候选配置验证失败，现行配置未改变。\n'
        sd_yes '返回 nano 修改' || { sd_clear_work; return 1; }
    done
    sd_save_candidate "$SD_WORK" || { sd_clear_work; return 1; }
    sd_clear_work
    sd_offer_apply
}

sd_update_rules() {
    local before after old_count new_count
    sd_candidate_ready || { printf '请先初始化 1stream。\n'; return 1; }
    sd_new_work || return 1
    before=$(sha256sum < "$SD_WORK/official.list") || return 1
    old_count=$(grep -c '^nameserver ' "$SD_WORK/official.list")
    sd_download_rules "$SD_WORK/official.list" || { sd_clear_work; return 1; }
    after=$(sha256sum < "$SD_WORK/official.list") || return 1
    if [[ $before == "$after" ]]; then
        printf '官方规则已是最新，未重新加载。SHA-256：%s\n' "${after%% *}"
        sd_clear_work; return 0
    fi
    new_count=$(grep -c '^nameserver ' "$SD_WORK/official.list")
    sd_test_candidate "$SD_WORK" 1stream || { printf '新规则验证失败，保留旧版本。\n'; sd_clear_work; return 1; }
    sd_save_candidate "$SD_WORK" || { sd_clear_work; return 1; }
    printf '官方规则更新：%s → %s 条；SHA-256：%s\n' "$old_count" "$new_count" "${after%% *}"
    printf '规则变化不代表供应商新增实际解锁能力。\n'
    sd_clear_work
    sd_offer_apply
}

sd_switch_mode() {
    local mode=$1 source start=yes
    [[ -f $SD_STATE/managed ]] || { printf '请先安装 SmartDNS。\n'; return 1; }
    case $mode in
        normal) source=$SD_STATE/active ;;
        1stream)
            sd_candidate_ready || { printf '1stream 未配置，请先初始化。\n'; return 1; }
            source=$SD_STATE/candidate
            sd_print_changes "$source"
            ;;
        *) return 1 ;;
    esac
    if ! systemctl is-active --quiet "$SD_SERVICE"; then
        if ! sd_yes 'SmartDNS 已停止，是否同时启动并接入系统 DNS'; then start=no; fi
    fi
    sd_apply "$mode" "$source" "$start" || return 1
    if [[ $start == no ]]; then
        printf '已保存配置选择；服务保持停止，系统 DNS 和自启未改变。\n'
    else
        printf '模式已套用；SOGA／应用缓存及既有连接可能延后反映结果。\n'
    fi
}

sd_test_saved() {
    sd_candidate_ready || { printf '请先初始化 1stream。\n'; return 1; }
    printf '测试最新已保存候选版本；不替换现行服务，也不测试账号或播放解锁。\n'
    sd_test_candidate "$SD_STATE/candidate" 1stream
}

sd_stream_menu() {
    local choice
    while true; do
        printf '\n1stream 管理\n1. 初始化\n2. 测试\n3. 修改接入地址\n4. 编辑本地自定义配置（nano）\n5. 更新官方规则\n0. 返回\n'
        IFS= read -r -p '请选择：' choice || return 0
        case $choice in
            1) sd_initialize || printf '初始化未完成。\n' ;;
            2) sd_test_saved || printf '测试未通过。\n' ;;
            3) sd_change_host || printf '修改未完成。\n' ;;
            4) sd_edit_custom || printf '编辑未保存。\n' ;;
            5) sd_update_rules || printf '更新未完成。\n' ;;
            0) return 0 ;;
            *) printf '输入错误。\n' ;;
        esac
        [[ ! -f $SD_STATE/pending ]] || { sd_recover || return 1; }
    done
}

sd_modes_menu() {
    local choice status=''
    sd_candidate_ready || status='（未配置）'
    printf '\n切换 DNS 模式\n1. 普通 DNS\n2. 1stream 分流%s\n0. 返回\n' "$status"
    IFS= read -r -p '请选择：' choice || return 0
    case $choice in 1) sd_switch_mode normal ;; 2) sd_switch_mode 1stream ;; 0) return 0 ;; *) printf '输入错误。\n' ;; esac
}

sd_manager_cleanup() {
    local status=$?
    trap - EXIT HUP INT TERM
    if [[ -f $SD_STATE/pending ]]; then
        sd_recover || { printf '恢复未完成；请保留 %s 并重新运行恢复。\n' "$SD_STATE" >&2; status=1; }
    fi
    sd_clear_work
    exit "$status"
}

sd_manager_main() {
    local choice
    umask 077
    [[ $# == 0 || ( $# == 1 && $1 == --recover ) ]] || {
        printf '用法：bash scripts/manage-smartdns.sh\n' >&2; return 1;
    }
    [[ $EUID == 0 ]] || { printf '请使用 root 运行；不会自动提权。\n' >&2; return 1; }
    sd_system_paths
    command -v flock >/dev/null || { printf '缺少 flock（util-linux）。\n'; return 1; }
    exec 9> "$SD_LOCK" || return 1
    if [[ ${1:-} == --recover ]]; then
        flock -w 180 9 || return 1
        sd_recover; return
    fi
    flock -n 9 || { printf '另一个 SmartDNS 管理操作正在进行。\n'; return 1; }
    sd_system_preflight || return 1
    trap sd_manager_cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    sd_recover || return 1
    sd_manager_menu
}

sd_manager_menu() {
    local choice
    printf '本工具不修改或重启 SOGA；无法完整扫描应用自身 DNS 设置。\n'
    printf '直接指定本机 SmartDNS 的应用，可能在本服务停止后无法解析。\n'
    while true; do
        sd_manager_status
        printf '\n1. 安装 SmartDNS\n2. 启动／重启 SmartDNS\n3. 停止 SmartDNS\n4. 卸载 SmartDNS\n5. 切换 DNS 模式\n6. 1stream 管理\n7. NF 管理（尚未提供）\n0. 返回\n'
        IFS= read -r -p '请选择：' choice || return 0
        case $choice in
            1) sd_install || printf '安装未完成。\n' ;;
            2) sd_start || printf '启动未完成。\n' ;;
            3) sd_stop || printf '停止未完成。\n' ;;
            4) sd_uninstall || printf '卸载未完成。\n' ;;
            5) sd_modes_menu || printf '模式切换未完成。\n' ;;
            6) sd_stream_menu || printf '1stream 操作未完成。\n' ;;
            7) printf 'NF 尚未提供，不生成配置，也不发起 DNS 请求。\n' ;;
            0) return 0 ;;
            *) printf '输入错误。\n' ;;
        esac
        [[ ! -f $SD_STATE/pending ]] || { sd_recover || return 1; }
    done
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then sd_manager_main "$@"; fi
