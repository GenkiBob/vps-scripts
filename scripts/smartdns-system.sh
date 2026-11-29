#!/usr/bin/env bash
# SmartDNS 管理器的系统适配与持久事务。仅由 manage-smartdns.sh 调用。
# source 本文件不会更改系统；所有外部安装的文件保留在原位置。

sd_fail() { printf '错误：%s\n' "$*" >&2; return 1; }
sd_yes() { local answer; IFS= read -r -p "$1 [y/N]：" answer || return 1; [[ $answer == y || $answer == Y ]]; }
sd_service_active() { systemctl is-active --quiet "$SD_SERVICE"; }
sd_service_enabled() { systemctl is-enabled --quiet "$SD_SERVICE"; }

sd_system_paths() {
    SD_UNIT_DIR=${SD_UNIT_DIR:-/etc/systemd/system}
    SD_NM_DROPIN=${SD_NM_DROPIN:-/etc/NetworkManager/conf.d/90-vps-smartdns-manager.conf}
    SD_NSS=${SD_NSS:-/etc/nsswitch.conf}
    SD_DNS_FILE=${SD_DNS_FILE:-/etc/vps-smartdns-manager-resolv.conf}
    SD_SOURCE_DIR=${SD_SOURCE_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)}
}

sd_system_preflight() {
    local dependency ID architecture
    sd_system_paths
    [[ $EUID == 0 ]] || { sd_fail '请使用 root 运行；本工具不自动提权。'; return 1; }
    [[ $(uname -s) == Linux && -d /run/systemd/system ]] || { sd_fail '仅支持运行 systemd 的 Linux 主机。'; return 1; }
    [[ -r /etc/os-release ]] || return 1
    # shellcheck disable=SC1091
    . /etc/os-release
    [[ $ID == debian || $ID == ubuntu ]] || { sd_fail '当前仅支持 Debian/Ubuntu。'; return 1; }
    for dependency in python3 dig curl dpkg dpkg-deb sha256sum systemctl systemd-run flock ss ip pgrep install timeout readlink stat cmp findmnt; do
        command -v "$dependency" >/dev/null || { sd_fail "缺少 $dependency；请先安装依赖：apt install dnsutils curl python3 ca-certificates iproute2 util-linux"; return 1; }
    done
    architecture=$(dpkg --print-architecture) || return 1
    [[ $architecture == amd64 || $architecture == arm64 ]] || { sd_fail '仅提供 amd64/arm64 的已校验安装包。'; return 1; }
}

# 不接受环回、未指定、多播、带 scope 的地址，亦排除本机接口地址。
sd_valid_upstream() {
    python3 - "$1" <<'PY'
import ipaddress,json,subprocess,sys
try:
    a=ipaddress.ip_address(sys.argv[1])
    if getattr(a,'ipv4_mapped',None): a=a.ipv4_mapped
    if a.is_loopback or a.is_unspecified or a.is_multicast or a.is_link_local or '%' in sys.argv[1]: raise ValueError()
    for link in json.loads(subprocess.check_output(['ip','-j','address','show'],stderr=subprocess.DEVNULL)):
        for item in link.get('addr_info',[]):
            if a == ipaddress.ip_address(item['local']): raise ValueError()
except (ValueError,KeyError,OSError,subprocess.CalledProcessError):
    sys.exit(1)
PY
}

sd_upstream_query() {
    local address=$1 transport=${2:-udp} reply
    local -a options=()
    [[ $transport != tcp ]] || options+=(+tcp)
    reply=$(dig @"$address" example.com A +time=3 +tries=1 +noall +comments +answer "${options[@]}" 2>/dev/null) || return 1
    [[ $reply == *'status: NOERROR,'* ]] && awk '$4 == "A" {found=1} END {exit !found}' <<< "$reply"
}

sd_check_upstreams() {
    local file=$1 address any=false
    [[ -s $file ]] || return 1
    while IFS= read -r address; do
        sd_valid_upstream "$address" || { sd_fail '原上游包含不安全或本机地址。'; return 1; }
        if sd_upstream_query "$address" && sd_upstream_query "$address" tcp; then any=true; fi
    done < "$file"
    [[ $any == true ]] || { sd_fail '保存的原 DNS 上游均未通过 UDP/TCP 解析测试；原环境保持不变。'; return 1; }
}

sd_snapshot_path() {
    local directory=$1 name=$2 path=$3
    if [[ -e $path || -L $path ]]; then
        cp -a --no-dereference -- "$path" "$directory/$name" || return 1
    else
        : > "$directory/$name.missing" || return 1
    fi
}

sd_restore_path() {
    local directory=$1 name=$2 path=$3 temp="${3}.vps-smartdns-restore.$$"
    if [[ -f $directory/$name.missing ]]; then
        [[ ! -d $path || -L $path ]] || return 1
        rm -f -- "$path"
    elif [[ -e $directory/$name || -L $directory/$name ]]; then
        [[ ! -e $temp && ! -L $temp ]] || return 1
        cp -a --no-dereference -- "$directory/$name" "$temp" || return 1
        mv -Tf -- "$temp" "$path" || { rm -f -- "$temp"; return 1; }
    else
        sd_fail '恢复快照不完整；停止以避免覆盖。'
    fi
}

sd_path_same() {
    local left=$1 right=$2
    if [[ -L $left || -L $right ]]; then
        [[ -L $left && -L $right && $(readlink -- "$left") == "$(readlink -- "$right")" ]]
    else
        [[ -f $left && -f $right ]] && cmp -s -- "$left" "$right"
    fi
}

sd_snapshot_services() {
    local directory=$1 service state
    : > "$directory/services" || return 1
    for service in "$SD_SERVICE" smartdns.service vps-smartdns.service systemd-resolved.service NetworkManager.service; do
        state=$(systemctl show "$service" -p LoadState --value 2>/dev/null) || state=not-found
        [[ $state != not-found && -n $state ]] || continue
        printf '%s|%s|%s\n' "$service" "$(systemctl is-active "$service" 2>/dev/null || :)" "$(systemctl is-enabled "$service" 2>/dev/null || :)" >> "$directory/services" || return 1
    done
}

sd_detect_dns() {
    local destination=$1 target='' line address manager=static
    [[ -f $SD_RESOLV ]] || { sd_fail '系统 resolv.conf 不存在、不可读或不是普通文件链接。'; return 1; }
    if findmnt -rn -M "$SD_RESOLV" >/dev/null 2>&1; then sd_fail 'resolv.conf 是独立挂载点；请先由容器/宿主管理器配置 DNS。'; return 1; fi
    if [[ -L $SD_RESOLV ]]; then
        target=$(readlink -f -- "$SD_RESOLV") || return 1
        case $target in
            /run/systemd/resolve/stub-resolv.conf|/run/systemd/resolve/resolv.conf) manager=resolved ;;
            /run/NetworkManager/resolv.conf|/run/NetworkManager/no-stub-resolv.conf) manager=networkmanager ;;
            /run/resolvconf/resolv.conf) manager=resolvconf ;;
            *) sd_fail '无法识别 resolv.conf 的符号链接管理方式；未更改系统。'; return 1 ;;
        esac
    elif systemctl is-active --quiet NetworkManager.service; then
        manager=networkmanager
    elif systemctl is-active --quiet systemd-resolved.service; then
        manager=resolved
    elif pgrep -x dhclient >/dev/null 2>&1 || pgrep -x dhcpcd >/dev/null 2>&1 ||
        grep -Eq '^[[:space:]]*iface[[:space:]]+[^[:space:]]+[[:space:]]+inet6?[[:space:]]+dhcp' /etc/network/interfaces /etc/network/interfaces.d/* 2>/dev/null; then
        sd_fail '发现直接维护静态 resolv.conf 的 DHCP 客户端；不能可靠接管，请先配置受支持的 DNS 管理器。'; return 1
    elif grep -Eqi 'generated|managed by|do not edit' "$SD_RESOLV" && ! grep -q '^# Managed by vps-scripts configure-smartdns$' "$SD_RESOLV"; then
        sd_fail 'resolv.conf 标记为自动生成，但无法识别其管理器。'; return 1
    fi
    printf '%s\n' "$manager" > "$destination/manager" || return 1
    awk '$1 == "nameserver" {print $2}' "$SD_RESOLV" > "$destination/upstreams.raw" || return 1
    case $manager in
        resolved)
            systemctl is-active --quiet systemd-resolved.service || { sd_fail 'resolved 链接存在，但服务未运行。'; return 1; }
            [[ -r /run/systemd/resolve/resolv.conf ]] || return 1
            awk '$1 == "nameserver" {print $2}' /run/systemd/resolve/resolv.conf >> "$destination/upstreams.raw" || return 1
            ;;
        networkmanager)
            command -v nmcli >/dev/null || { sd_fail 'NetworkManager 环境需要 nmcli。'; return 1; }
            nmcli -g IP4.DNS,IP6.DNS device show >> "$destination/upstreams.raw" 2>/dev/null || return 1
            ;;
        resolvconf)
            command -v resolvconf >/dev/null || { sd_fail '缺少原 resolvconf 管理命令。'; return 1; }
            resolvconf -l > "$destination/resolvconf-records" 2>/dev/null || { sd_fail '仅支持能导出记录的 Debian resolvconf。'; return 1; }
            awk '$1 == "nameserver" {print $2}' "$destination/resolvconf-records" >> "$destination/upstreams.raw" || return 1
            ;;
    esac
    # 旧菜单保存的是接管前原始 DNS，而不是其首选或服务回环入口。
    if [[ -f /var/lib/vps-smartdns/managed && -f /var/lib/vps-smartdns/original-resolv.conf ]]; then
        awk '$1 == "nameserver" {print $2}' /var/lib/vps-smartdns/original-resolv.conf >> "$destination/upstreams.raw" || return 1
    fi
    : > "$destination/upstreams" || return 1
    while IFS= read -r address; do
        if sd_valid_upstream "$address" && ! grep -Fxq -- "$address" "$destination/upstreams"; then
            printf '%s\n' "$address" >> "$destination/upstreams" || return 1
        fi
    done < "$destination/upstreams.raw"
    rm -f -- "$destination/upstreams.raw"
    if [[ ! -s $destination/upstreams ]] || ! sd_check_upstreams "$destination/upstreams"; then
        printf '无法可靠取得可用的真实原 DNS；未修改系统 DNS。请补充原提供商的实际上游（不是本机入口）。\n'
        IFS= read -r -p '原 DNS IPv4/IPv6 地址，多个以空格分隔；留空取消：' line || return 1
        [[ -n $line ]] || return 1
        : > "$destination/upstreams" || return 1
        local -a supplied=()
        read -r -a supplied <<< "$line"
        for address in "${supplied[@]}"; do
            sd_valid_upstream "$address" || { sd_fail '补充的上游无效；未更改系统。'; return 1; }
            printf '%s\n' "$address" >> "$destination/upstreams" || return 1
        done
        sd_check_upstreams "$destination/upstreams" || return 1
    fi
}

sd_detect_external() {
    local directory=$1 service load present=false file command
    : > "$directory/external-services" || return 1
    [[ ! -f /var/lib/vps-smartdns/pending ]] || { sd_fail '旧版 SmartDNS 尚有未完成事务，请先用原入口恢复再接管。'; return 1; }
    for service in smartdns.service vps-smartdns.service; do
        load=$(systemctl show "$service" -p LoadState --value 2>/dev/null) || load=not-found
        if [[ -n $load && $load != not-found ]]; then
            [[ $load == loaded ]] || { sd_fail '第三方 SmartDNS 单元无法正常加载；请先人工修复。'; return 1; }
            present=true
            command=$(systemctl show "$service" -p ExecStart --value 2>/dev/null) || return 1
            if ! python3 - "$command" <<'PY'
import re,sys
s=sys.argv[1]
if not re.search(r'path=(?:/[^ ;]+/)?(?:smartdns|run-smartdns)(?:\s|;)',s): raise SystemExit(1)
for path in re.findall(r'(?:^|\s)-c(?:\s+|=)?([^ ;]+)',s):
    if path not in ('/etc/smartdns/smartdns.conf','/etc/smartdns.conf','/etc/vps-smartdns.conf'): raise SystemExit(1)
PY
            then sd_fail '第三方 SmartDNS 使用非标准启动命令或配置路径，请先人工备份并处理其管理方式。'; return 1; fi
            printf '%s|%s|%s\n' "$service" "$(systemctl is-active "$service" 2>/dev/null || :)" "$(systemctl is-enabled "$service" 2>/dev/null || :)" >> "$directory/external-services" || return 1
            systemctl cat "$service" > "$directory/$service.txt" 2>/dev/null || return 1
        fi
    done
    for file in /etc/smartdns /etc/smartdns.conf /etc/vps-smartdns.conf; do
        if [[ -e $file || -L $file ]]; then
            present=true
            cp -a --no-dereference -- "$file" "$directory/$(basename -- "$file")" || return 1
            cp -aL -- "$file" "$directory/effective-$(basename -- "$file")" || { sd_fail '第三方配置的有效内容无法完整备份。'; return 1; }
        fi
    done
    if [[ $present == true ]]; then
        # 标准目录之外的配置引用无法由此有限备份证明完整，变更前拒绝接管。
        if ! python3 - "$directory" <<'PY'
from pathlib import Path
import os,shlex,sys
root=Path(sys.argv[1])
allowed=Path('/etc/smartdns').resolve()
for item in root.glob('effective-*'):
    files=item.rglob('*') if item.is_dir() else [item]
    for p in files:
        if not p.is_file(): continue
        for line in p.read_text(errors='replace').splitlines():
            try: words=shlex.split(line,comments=True)
            except ValueError: raise SystemExit(1)
            if not words: continue
            references=[]
            if words[0] == 'conf-file':
                if len(words) != 2: raise SystemExit(1)
                references.append(words[1])
            if words[0] == 'domain-set':
                for i,w in enumerate(words[1:],1):
                    if w == '-file':
                        if i+1 >= len(words): raise SystemExit(1)
                        references.append(words[i+1])
                    elif w.startswith('-file='): references.append(w.split('=',1)[1])
            for ref in references:
                path=Path(ref)
                if not path.is_absolute() or os.path.commonpath([str(path.resolve()),str(allowed)]) != str(allowed): raise SystemExit(1)
PY
        then sd_fail '第三方配置引用标准目录之外的文件；请先人工备份并处理，未停止服务。'; return 1; fi
    fi
    if command -v smartdns >/dev/null 2>&1; then present=true; fi
    if [[ $present == true ]]; then
        printf '检测到其他 SmartDNS 配置；备份已准备，第三方文件将保留。\n'
        printf '接管将停用已识别的 SmartDNS 服务。直接指定本机 DNS 的应用可能受影响；无法完整扫描所有应用。\n'
        sd_yes '确认接管已识别的 SmartDNS 配置' || return 1
        # 没有受识别单元的独立进程不能被本工具安全停止。
        if [[ ! -s $directory/external-services ]] && pgrep -x smartdns >/dev/null 2>&1; then
            sd_fail 'SmartDNS 由未知方式运行；请先自行处理其服务管理方式。'; return 1
        fi
    fi
}

sd_port_available() {
    # ss 在 -lnut 输出中 Local Address 是第 5 列；仅本机绑定冲突才拒绝。
    local output
    output=$(ss -H -lnut) || return 1
    if awk '$5 ~ /^(127\.0\.0\.1|0\.0\.0\.0|\*|\[::\]|::):53$/ {found=1} END {exit !found}' <<< "$output"; then
        sd_fail '本机回环 53 端口存在冲突；没有停止未知服务。'; return 1
    fi
}

sd_save_original() {
    local stage
    [[ ! -d $SD_STATE/original ]] || return 0
    install -d -m 700 "$SD_STATE" || return 1
    stage=$(mktemp -d "$SD_STATE/.original.XXXXXX") || return 1
    if ! sd_detect_dns "$stage" || ! sd_detect_external "$stage" ||
        ! sd_snapshot_path "$stage" resolv "$SD_RESOLV" ||
        ! sd_snapshot_path "$stage" nss "$SD_NSS" ||
        ! sd_snapshot_path "$stage" nm "$SD_NM_DROPIN" ||
        ! sd_snapshot_services "$stage" ||
        ! cp -L -- "$SD_RESOLV" "$stage/resolv-content"; then
        rm -rf -- "$stage"; return 1
    fi
    if [[ -f $SD_NSS ]] && ! cp -L -- "$SD_NSS" "$stage/nss-content"; then rm -rf -- "$stage"; return 1; fi
    # 同名 drop-in 属于外部配置时绝不覆盖。
    if [[ ! -f $stage/nm.missing ]]; then
        sd_fail '专用 NetworkManager 配置路径已存在，不能确认归属。'
        rm -rf -- "$stage"; return 1
    fi
    mv -- "$stage" "$SD_STATE/original"
}

sd_nm_managed_content() { printf '# Managed by vps-smartdns-manager\n[main]\nrc-manager=unmanaged\n'; }

sd_prepare_managers() {
    local temp nss_source
    if systemctl is-active --quiet NetworkManager.service; then
        install -d -m 755 "$(dirname -- "$SD_NM_DROPIN")" || return 1
        if [[ -e $SD_NM_DROPIN ]] && ! cmp -s "$SD_NM_DROPIN" <(sd_nm_managed_content); then
            sd_fail 'NetworkManager 专用配置被外部修改；拒绝覆盖。'; return 1
        fi
        sd_nm_managed_content > "$SD_NM_DROPIN" || return 1
        chmod 644 "$SD_NM_DROPIN" || return 1
        systemctl reload NetworkManager.service || return 1
    fi
    if [[ -f $SD_NSS ]]; then
        if ! sd_path_same "$SD_NSS" "$SD_STATE/original/nss" &&
            { [[ ! -f $SD_STATE/nss-managed ]] || ! cmp -s "$SD_NSS" "$SD_STATE/nss-managed"; }; then
            sd_fail 'nsswitch.conf 与原记录不同；无法安全修改系统解析链。'; return 1
        fi
        nss_source="$SD_STATE/original/nss-content"
        [[ -f $nss_source ]] || nss_source="$SD_STATE/original/nss"
        temp=$(mktemp "${SD_NSS}.smartdns.XXXXXX") || return 1
        # 每次从原始内容生成，避免重试/回滚后因空白变化误判外部修改。
        if ! python3 - "$nss_source" "$temp" <<'PY'
import re,sys
text=open(sys.argv[1]).read()
found=False
def change(m):
    global found
    found=True
    value,mark,comment=m.group(2).partition('#')
    value=re.sub(r'(?<!\S)resolve(?:\s+\[[^\]]*\])?(?=\s|$)', '', value)
    if not re.search(r'(?<!\S)dns(?=\s|$)',value): value += ' dns'
    return m.group(1)+value+(' #'+comment if mark else '')
text=re.sub(r'^(hosts:\s*)([^\n]*)',change,text,flags=re.M)
if not found: raise SystemExit(1)
open(sys.argv[2],'w').write(text)
PY
        then rm -f -- "$temp"; return 1; fi
        if ! chmod --reference="$SD_NSS" "$temp" || ! chown --reference="$SD_NSS" "$temp"; then rm -f -- "$temp"; return 1; fi
        cp -p -- "$temp" "$SD_STATE/nss-managed" || { rm -f -- "$temp"; return 1; }
        mv -Tf -- "$temp" "$SD_NSS" || return 1
    fi
}

sd_write_resolver() {
    local target=$1 local_mode=$2 temp
    temp=$(mktemp "${target}.new.XXXXXX") || return 1
    {
        printf '# Managed by vps-smartdns-manager\n'
        if [[ $local_mode == local ]]; then printf 'nameserver 127.0.0.1\n'; else
            awk '{print "nameserver " $0}' "$SD_STATE/original/upstreams"
        fi
        awk '$1 != "nameserver" && $1 != "options" && $0 !~ /^# Managed by /' "$SD_STATE/original/resolv-content"
        awk '$1 == "options" {printf "options"; for(i=2;i<=NF;i++) if($i!="rotate") printf " %s",$i; print ""}' "$SD_STATE/original/resolv-content"
    } > "$temp" || { rm -f -- "$temp"; return 1; }
    if ! chmod 644 "$temp" || ! mv -Tf -- "$temp" "$target"; then rm -f -- "$temp"; return 1; fi
}

sd_system_query() {
    local expected=${1:-any} result
    result=$(dig example.com A +time=3 +tries=1 +noall +comments +answer +stats 2>/dev/null) || return 1
    [[ $result == *'status: NOERROR,'* ]] || return 1
    awk '$4 == "A" {found=1} END {exit !found}' <<< "$result" || return 1
    [[ $expected != local || $result == *'SERVER: 127.0.0.1#53'* ]]
}

sd_attach_dns() {
    local temp="${SD_RESOLV}.vps-smartdns-link.$$"
    sd_prepare_managers || return 1
    sd_write_resolver "$SD_DNS_FILE" local || return 1
    [[ ! -e $temp && ! -L $temp ]] || return 1
    if ! ln -s -- "$SD_DNS_FILE" "$temp" || ! mv -Tf -- "$temp" "$SD_RESOLV"; then rm -f -- "$temp"; return 1; fi
    sd_system_query local || { sd_fail '系统 DNS 接入后的真实解析失败。'; return 1; }
}

sd_bridge_dns() {
    local temp="${SD_RESOLV}.vps-smartdns-link.$$"
    sd_check_upstreams "$SD_STATE/original/upstreams" || return 1
    sd_prepare_managers || return 1
    sd_write_resolver "$SD_DNS_FILE" original || return 1
    [[ ! -e $temp && ! -L $temp ]] || return 1
    if ! ln -s -- "$SD_DNS_FILE" "$temp" || ! mv -Tf -- "$temp" "$SD_RESOLV"; then rm -f -- "$temp"; return 1; fi
    sd_system_query || { sd_fail '原上游接入系统后的解析失败；不能停止服务。'; return 1; }
}

sd_external_stop() {
    local service active enabled
    while IFS='|' read -r service active enabled; do
        [[ -n $service ]] || continue
        systemctl stop "$service" && systemctl disable "$service" >/dev/null || return 1
    done < "$SD_STATE/original/external-services"
}

sd_restore_service_state() {
    local service=$1 active=$2 enabled=$3
    case $enabled in
        enabled) systemctl enable "$service" >/dev/null || return 1 ;;
        enabled-runtime)
            # 应用时可能创建了 /etc 自启链接，先移除，不能仅另加 /run 链接。
            systemctl disable "$service" >/dev/null || return 1
            systemctl enable --runtime "$service" >/dev/null || return 1 ;;
        disabled) systemctl disable "$service" >/dev/null || return 1 ;;
        masked|masked-runtime|static|indirect|alias|'') : ;;
        *) sd_fail '无法识别原服务自启状态，保留恢复记录。'; return 1 ;;
    esac
    if [[ $active == active || $active == activating ]]; then systemctl start "$service" || return 1
    else systemctl stop "$service" || return 1; fi
}

sd_restore_external() {
    local service active enabled
    while IFS='|' read -r service active enabled; do
        [[ -n $service ]] || continue
        sd_restore_service_state "$service" "$active" "$enabled" || return 1
    done < "$SD_STATE/original/external-services"
}

sd_restore_original_dns() {
    # 调用者已让原上游直接工作并停止本工具；第三方原服务此时可恢复其端口。
    sd_restore_external || return 1
    if [[ -e $SD_NM_DROPIN ]]; then
        cmp -s "$SD_NM_DROPIN" <(sd_nm_managed_content) || { sd_fail 'NetworkManager 专用配置被外部修改，不能安全恢复。'; return 1; }
    fi
    sd_restore_path "$SD_STATE/original" nm "$SD_NM_DROPIN" || return 1
    if systemctl is-active --quiet NetworkManager.service; then systemctl reload NetworkManager.service || return 1; fi
    if [[ -e $SD_NSS || -L $SD_NSS ]]; then
        sd_path_same "$SD_NSS" "$SD_STATE/original/nss" ||
            { [[ -f $SD_STATE/nss-managed ]] && cmp -s "$SD_NSS" "$SD_STATE/nss-managed"; } ||
            { sd_fail 'nsswitch.conf 已被外部修改，拒绝覆盖。'; return 1; }
    fi
    sd_restore_path "$SD_STATE/original" nss "$SD_NSS" || return 1
    sd_restore_path "$SD_STATE/original" resolv "$SD_RESOLV" || return 1
    sd_system_query || { sd_fail '原 DNS 管理方式恢复后解析失败。'; return 1; }
}

sd_begin() {
    local scope=${1:-full} stage file
    [[ $scope == full || $scope == config-only ]] || return 1
    [[ ! -f $SD_STATE/pending ]] || { sd_fail '尚有未恢复事务，不能开始新的修改。'; return 1; }
    stage=$(mktemp -d "$SD_STATE/.transaction.XXXXXX") || return 1
    for file in resolv nss nm dnsfile config active mode; do
        case $file in
            resolv) sd_snapshot_path "$stage" "$file" "$SD_RESOLV" ;;
            nss) sd_snapshot_path "$stage" "$file" "$SD_NSS" ;;
            nm) sd_snapshot_path "$stage" "$file" "$SD_NM_DROPIN" ;;
            dnsfile) sd_snapshot_path "$stage" "$file" "$SD_DNS_FILE" ;;
            config) sd_snapshot_path "$stage" "$file" "$SD_CONFIG" ;;
            active) sd_snapshot_path "$stage" "$file" "$SD_STATE/active" ;;
            mode) sd_snapshot_path "$stage" "$file" "$SD_STATE/mode" ;;
        esac || { rm -rf -- "$stage"; return 1; }
    done
    sd_snapshot_services "$stage" || { rm -rf -- "$stage"; return 1; }
    printf '%s\n' "$scope" > "$stage/scope" || { rm -rf -- "$stage"; return 1; }
    if [[ -d $SD_STATE/transaction ]]; then
        rm -rf -- "$SD_STATE/last-backup" || return 1
        mv -- "$SD_STATE/transaction" "$SD_STATE/last-backup" || return 1
    fi
    mv -- "$stage" "$SD_STATE/transaction" || return 1
    : > "$SD_STATE/pending" || return 1
    # 独立计时恢复继承已安装永久脚本；主进程存活时锁阻止并发回滚。
    systemd-run --quiet --unit="vps-smartdns-manager-rollback-$(date +%s)-$$" --on-active=180s "$SD_LIB/manage-smartdns.sh" --recover || return 1
}

sd_commit() { rm -f -- "$SD_STATE/pending"; }

sd_recover() {
    local directory="$SD_STATE/transaction" service active enabled target_mode
    sd_system_paths
    if [[ -f $SD_STATE/uninstalling ]]; then sd_finish_uninstall; return; fi
    [[ -f $SD_STATE/pending ]] || return 0
    [[ -d $directory && -f $directory/services && -s $SD_STATE/original/upstreams ]] || { sd_fail '未完成事务缺少恢复资料，请人工检查保留的记录。'; return 1; }
    if [[ -f $directory/scope && $(cat "$directory/scope") == config-only ]]; then
        sd_restore_path "$directory" config "$SD_CONFIG" &&
            sd_restore_path "$directory" active "$SD_STATE/active" &&
            sd_restore_path "$directory" mode "$SD_STATE/mode" && sd_commit || return 1
        printf '已恢复上次已选配置；系统 DNS、服务和自启未更改。\n'
        return 0
    fi
    printf '发现未完成操作，正在恢复上一次配置及 DNS/服务状态……\n'
    # 永不在未验证原上游时先关闭当前可用的本地解析器。
    sd_bridge_dns || return 1
    systemctl stop "$SD_SERVICE" || return 1
    sd_external_stop || return 1
    sd_restore_path "$directory" config "$SD_CONFIG" || return 1
    sd_restore_path "$directory" active "$SD_STATE/active" || return 1
    sd_restore_path "$directory" mode "$SD_STATE/mode" || return 1
    while IFS='|' read -r service active enabled; do
        case $service in
            "$SD_SERVICE"|smartdns.service|vps-smartdns.service)
                sd_restore_service_state "$service" "$active" "$enabled" || return 1 ;;
        esac
    done < "$directory/services"
    if sd_service_active; then
        target_mode=$(cat "$SD_STATE/mode") || return 1
        sd_wait_local "$SD_STATE/active" "$target_mode" || { sd_fail '前一服务配置未通过恢复验证，系统暂用原上游，保留事务待重试。'; return 1; }
    fi
    sd_restore_path "$directory" nm "$SD_NM_DROPIN" || return 1
    if systemctl is-active --quiet NetworkManager.service; then systemctl reload NetworkManager.service || return 1; fi
    sd_restore_path "$directory" nss "$SD_NSS" || return 1
    sd_restore_path "$directory" dnsfile "$SD_DNS_FILE" || return 1
    sd_restore_path "$directory" resolv "$SD_RESOLV" || return 1
    sd_system_query || { sd_fail '原状态解析验证未通过；恢复记录仍保留。'; return 1; }
    sd_commit || return 1
    printf '已恢复上一次可用配置及系统 DNS 状态。\n'
}

sd_operation_failed() {
    sd_fail '操作失败，正在回滚。'
    sd_recover || sd_fail '自动回滚未完成；服务和恢复资料已保留，请重新进入管理器恢复。'
    return 1
}

sd_download_binary() {
    local architecture checksum package stage root
    case $(dpkg --print-architecture) in
        amd64) architecture=x86_64; checksum=4cc1b8f9db10110e1212d981cfee7eb89a3c80f5766760e3b5f7541c8da8b546 ;;
        arm64) architecture=aarch64; checksum=2effd18abaa7b8a5e30a66bb087b8429ceb87cf1ee37b06571362cdc17dab229 ;;
        *) return 1 ;;
    esac
    stage=$(mktemp -d "$SD_STATE/.package.XXXXXX") || return 1
    package="smartdns.1.2026.08.05-0921.${architecture}-debian-all.deb"
    if ! curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --connect-timeout 10 --max-time 180 --retry 2 \
        "https://github.com/pymumu/smartdns/releases/download/Release48.4/$package" -o "$stage/package.deb" ||
        ! printf '%s  %s\n' "$checksum" "$stage/package.deb" | sha256sum -c - >/dev/null ||
        ! dpkg-deb -x "$stage/package.deb" "$stage/extracted"; then
        rm -rf -- "$stage"; sd_fail '官方二进制下载或 SHA-256/解包校验失败。'; return 1
    fi
    root="$stage/extracted/usr/local/lib/smartdns"
    [[ -x $root/smartdns && -f $root/lib/libc.so && -f $root/lib/libgcc_s.so.1 ]] || { rm -rf -- "$stage"; return 1; }
    if ! install -d -m 755 "$SD_LIB/lib" ||
        ! install -m 755 "$root/smartdns" "$SD_LIB/smartdns" ||
        ! install -m 755 "$root/lib/libc.so" "$SD_LIB/lib/libc.so" ||
        ! install -m 755 "$root/lib/libgcc_s.so.1" "$SD_LIB/lib/libgcc_s.so.1"; then rm -rf -- "$stage"; return 1; fi
    cat > "$stage/run-smartdns" <<'EOF'
#!/usr/bin/env bash
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd) || exit 1
exec "$root/lib/libc.so" --library-path "$root/lib" "$root/smartdns" "$@"
EOF
    install -m 755 "$stage/run-smartdns" "$SD_BIN" || { rm -rf -- "$stage"; return 1; }
    rm -rf -- "$stage"
}

sd_install_units() {
    local file
    install -d -m 755 "$SD_LIB" || return 1
    for file in manage-smartdns.sh smartdns-config.sh smartdns-system.sh; do
        if [[ ! $SD_SOURCE_DIR/$file -ef $SD_LIB/$file ]]; then
            install -m 755 "$SD_SOURCE_DIR/$file" "$SD_LIB/$file" || return 1
        fi
    done
    cat > "$SD_UNIT_DIR/$SD_SERVICE" <<EOF
[Unit]
Description=VPS SmartDNS manager resolver
After=network-online.target
Wants=network-online.target
[Service]
Type=simple
ExecStart=$SD_BIN -f -c $SD_CONFIG -p /run/vps-smartdns-manager/smartdns.pid
RuntimeDirectory=vps-smartdns-manager
Restart=on-failure
RestartSec=2
UMask=0077
NoNewPrivileges=true
ProtectHome=true
ProtectSystem=strict
PrivateTmp=true
StandardOutput=null
StandardError=null
[Install]
WantedBy=multi-user.target
EOF
    # shellcheck disable=SC2181
    if [[ $? != 0 ]]; then return 1; fi
    cat > "$SD_UNIT_DIR/vps-smartdns-manager-recover.service" <<EOF
[Unit]
Description=Recover interrupted VPS SmartDNS manager operation
After=network-online.target $SD_SERVICE
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=$SD_LIB/manage-smartdns.sh --recover
TimeoutStartSec=360
[Install]
WantedBy=multi-user.target
EOF
    # shellcheck disable=SC2181
    if [[ $? != 0 ]]; then return 1; fi
    systemctl daemon-reload && systemctl enable vps-smartdns-manager-recover.service >/dev/null || return 1
    # 固定组件的摘要用于阻止覆盖/删除被外部替换的文件。
    sha256sum "$SD_BIN" "$SD_LIB/smartdns" "$SD_LIB/lib/libc.so" "$SD_LIB/lib/libgcc_s.so.1" \
        "$SD_LIB/manage-smartdns.sh" "$SD_LIB/smartdns-config.sh" "$SD_LIB/smartdns-system.sh" \
        "$SD_UNIT_DIR/$SD_SERVICE" "$SD_UNIT_DIR/vps-smartdns-manager-recover.service" > "$SD_STATE/components.sha256"
}

sd_managed_ok() {
    [[ -f $SD_STATE/managed && -s $SD_STATE/original/upstreams && -x $SD_BIN ]] || { sd_fail '尚未完整安装本工具管理的 SmartDNS。'; return 1; }
    if { [[ ! -f $SD_STATE/installing ]] || [[ -e $SD_CONFIG || -L $SD_STATE/active || -e $SD_STATE/mode ]]; } &&
        [[ ! -f $SD_CONFIG || ! -f $SD_STATE/active/config.sha256 || ! -f $SD_STATE/active/inputs.sha256 || ! -f $SD_STATE/mode ]]; then
        sd_fail '受管安装缺少活动配置或版本资料，请检查保留的恢复记录。'; return 1
    fi
    if [[ -f $SD_STATE/components.sha256 ]] && ! sha256sum -c "$SD_STATE/components.sha256" >/dev/null 2>&1; then
        sd_fail '安装组件已被外部替换；拒绝覆盖或卸载。'; return 1
    fi
    if [[ -f $SD_CONFIG && -f $SD_STATE/active/config.sha256 ]]; then
        [[ $(sha256sum "$SD_CONFIG" | awk '{print $1}') == "$(cat "$SD_STATE/active/config.sha256")" ]] || { sd_fail '当前配置被外部修改（其他配置）；请保留现场并重新接管，未覆盖。'; return 1; }
        (cd -- "$SD_STATE/active" && sha256sum -c inputs.sha256 >/dev/null 2>&1) || { sd_fail '已应用版本的输入资料被外部修改，拒绝在启动时重新生成。'; return 1; }
        cmp -s "$SD_STATE/active/upstreams" "$SD_STATE/original/upstreams" || { sd_fail '活动上游与首次原 DNS 记录不符。'; return 1; }
        cmp -s "$SD_STATE/active/selected-mode" "$SD_STATE/mode" || { sd_fail '已选模式与活动版本不一致。'; return 1; }
    fi
}

sd_wait_local() {
    local attempt
    for attempt in 1 2 3 4 5; do
        if sd_service_active && sd_probe_local 53 "$1" "$2"; then return 0; fi
        [[ $attempt == 5 ]] && break
        sleep 1
    done
    sd_fail '服务启动后未通过本机 UDP/TCP DNS 验证。'
}

sd_apply() {
    local mode=$1 source=$2 start=${3:-yes} stage pointer scope=full
    [[ $mode == normal || $mode == 1stream ]] || return 1
    [[ $start == yes || $start == no ]] || return 1
    sd_managed_ok || return 1
    cmp -s "$source/upstreams" "$SD_STATE/original/upstreams" || { sd_fail '候选普通上游与首次原 DNS 记录不符，拒绝应用。'; return 1; }
    sd_test_candidate "$source" "$mode" || return 1
    install -d -m 700 "$SD_STATE/versions" || return 1
    stage=$(mktemp -d "$SD_STATE/versions/config.XXXXXX") || return 1
    cp -a -- "$source/." "$stage/" || { rm -rf -- "$stage"; return 1; }
    sd_generate "$stage" "$mode" "$stage/generated.conf" 53 || { rm -rf -- "$stage"; return 1; }
    chmod 600 "$stage/generated.conf" || return 1
    sha256sum "$stage/generated.conf" | awk '{print $1}' > "$stage/config.sha256" || return 1
    printf '%s\n' "$mode" > "$stage/selected-mode" || return 1
    (
        cd -- "$stage" || exit 1
        local file
        : > inputs.sha256 || exit 1
        for file in upstreams host official.list custom.conf selected-mode; do
            if [[ -f $file ]]; then sha256sum "$file" >> inputs.sha256 || exit 1; fi
        done
    ) || return 1
    [[ $start != no ]] || scope=config-only
    sd_begin "$scope" || { [[ ! -f $SD_STATE/pending ]] || sd_recover; return 1; }
    if [[ $start == yes ]]; then
        # 外部解析服务占用相同端口时，先将真实原上游接入并验证，避免停服期间断解析。
        if ! sd_bridge_dns || ! sd_external_stop || { ! sd_service_active && ! sd_port_available; }; then sd_operation_failed; return 1; fi
    elif sd_service_active; then
        sd_fail '服务正在运行，不能仅保存已选模式而不加载。'; sd_operation_failed; return 1
    fi
    pointer="$SD_STATE/.active.$$"
    if ! install -m 600 "$stage/generated.conf" "$SD_CONFIG.new" ||
        ! mv -Tf -- "$SD_CONFIG.new" "$SD_CONFIG" ||
        ! ln -s -- "versions/$(basename -- "$stage")" "$pointer" ||
        ! mv -Tf -- "$pointer" "$SD_STATE/active" ||
        ! cp -- "$stage/selected-mode" "$SD_STATE/mode.new" ||
        ! mv -Tf -- "$SD_STATE/mode.new" "$SD_STATE/mode"; then sd_operation_failed; return 1; fi
    if [[ $start == yes ]]; then
        if ! systemctl restart "$SD_SERVICE" || ! sd_wait_local "$SD_STATE/active" "$mode" ||
            ! sd_service_active || ! sd_attach_dns || ! systemctl enable "$SD_SERVICE" >/dev/null; then
            sd_operation_failed; return 1
        fi
    fi
    sd_commit || return 1
    if [[ $start == yes ]]; then
        printf '配置已加载，系统 DNS 已接入，开机自启已启用。\n'
    else printf '已保存选定配置；服务保持停止，系统 DNS 和自启状态保持不变。\n'; fi
    printf '应用自身的缓存及既有连接可能延后反映变化；本工具不重启 SOGA 或其他应用。\n'
}

sd_install() {
    local stage file
    sd_system_preflight || return 1
    [[ ! -f $SD_STATE/uninstalling ]] || { sd_fail '上次卸载未完成，请先继续卸载或重新进入管理器恢复。'; return 1; }
    # 事务提交成功后清理 installing 前中断：验证完整版本后只补记完成，不重接管。
    if [[ -f $SD_STATE/installing && -f $SD_STATE/managed && ! -f $SD_STATE/pending &&
        -f $SD_CONFIG && -f $SD_STATE/active/config.sha256 && -f $SD_STATE/active/inputs.sha256 && -f $SD_STATE/mode ]]; then
        sd_managed_ok || return 1
        rm -f -- "$SD_STATE/installing" || return 1
        printf '已核实上次安装的完整配置，安装记录已完成；当前服务和 DNS 保持不变。\n'
        return 0
    fi
    if [[ -f $SD_STATE/managed && ! -f $SD_STATE/installing ]]; then
        sd_managed_ok || return 1
        printf 'SmartDNS 已由本工具管理，原 DNS 备份和当前配置保持不变。\n'
        return 0
    fi
    # 初次碰到同名自有路径时不假定归属；安装中断留下的目录有 installing 标志。
    if [[ ! -f $SD_STATE/installing && ( -e $SD_CONFIG || -e $SD_LIB || -e $SD_UNIT_DIR/$SD_SERVICE || -e $SD_DNS_FILE ) ]]; then
        sd_fail '管理器专用路径已有未知文件，拒绝覆盖。'; return 1
    fi
    sd_save_original || return 1
    if ! sd_path_same "$SD_RESOLV" "$SD_STATE/original/resolv" ||
        { [[ ! -f $SD_STATE/original/nss.missing ]] && ! sd_path_same "$SD_NSS" "$SD_STATE/original/nss"; }; then
        sd_fail '系统解析入口与首次恢复记录不同；保留原始记录，请先核对变更后再安装。'; return 1
    fi
    sd_check_upstreams "$SD_STATE/original/upstreams" || return 1
    # 非第三方 SmartDNS 冲突在任何系统配置变化前退出。
    if [[ ! -s $SD_STATE/original/external-services ]]; then sd_port_available || return 1; fi
    : > "$SD_STATE/installing" || return 1
    [[ -x $SD_BIN ]] || sd_download_binary || return 1
    sd_install_units || return 1
    stage=$(mktemp -d "$SD_STATE/.initial.XXXXXX") || return 1
    if ! cp -- "$SD_STATE/original/upstreams" "$stage/upstreams" || ! { : > "$stage/custom.conf"; }; then rm -rf -- "$stage"; return 1; fi
    : > "$SD_STATE/managed" || return 1
    if ! sd_apply normal "$stage" yes; then
        rm -rf -- "$stage"
        # 保留完整安装组件和首次恢复记录供再次安装/恢复，绝不重新覆盖原记录。
        [[ -f $SD_STATE/pending ]] || rm -f -- "$SD_STATE/managed"
        return 1
    fi
    rm -rf -- "$stage"
    rm -f -- "$SD_STATE/installing"
    printf 'SmartDNS 普通模式安装完成；原始恢复资料：%s/original\n' "$SD_STATE"
}

sd_start() {
    local mode
    sd_managed_ok || return 1
    [[ -d $SD_STATE/active && -f $SD_STATE/mode ]] || { sd_fail '缺少已选配置，请重新安装。'; return 1; }
    mode=$(cat "$SD_STATE/mode") || return 1
    printf '启动使用当前已应用/已选配置；候选的待应用修改不会混入。\n'
    sd_apply "$mode" "$SD_STATE/active" yes
}

sd_stop_internal() {
    sd_managed_ok || return 1
    sd_begin || { [[ ! -f $SD_STATE/pending ]] || sd_recover; return 1; }
    # 原管理器可能要使用同一端口：先验证原上游的系统解析，再释放端口并恢复原管理方式。
    if ! sd_bridge_dns || ! systemctl stop "$SD_SERVICE" || ! systemctl disable "$SD_SERVICE" >/dev/null ||
        ! sd_restore_original_dns; then sd_operation_failed; return 1; fi
    sd_commit || return 1
}

sd_stop() {
    sd_managed_ok || return 1
    printf '将恢复原系统 DNS，再停止 SmartDNS 并取消自启。直接指定本机 SmartDNS 的应用可能无法解析；无法完整扫描所有应用。\n'
    sd_yes '确认停止 SmartDNS' || { printf '已取消。\n'; return 0; }
    sd_stop_internal || return 1
    printf 'SmartDNS 已停止并取消开机自启，原系统 DNS 管理方式已恢复。\n'
}

sd_uninstall() {
    local file
    if [[ -f $SD_STATE/uninstalling ]]; then sd_finish_uninstall; return; fi
    sd_managed_ok || return 1
    printf '将恢复原 DNS 并卸载本工具组件；第三方文件保留。直接指定本机 SmartDNS 的应用可能无法解析。\n'
    sd_yes '确认卸载 SmartDNS 管理器' || { printf '已取消。\n'; return 0; }
    sd_stop_internal || return 1
    # 先备份最后配置，再只移除本工具固定清单；不递归删除第三方或用户文件。
    install -d -m 700 "$SD_STATE/uninstalled-backup" || return 1
    cp -p -- "$SD_CONFIG" "$SD_STATE/uninstalled-backup/config" || return 1
    : > "$SD_STATE/uninstall-files.sha256" || return 1
    while IFS= read -r file; do
        [[ ! -f $file ]] || sha256sum "$file" >> "$SD_STATE/uninstall-files.sha256" || return 1
    done < <(sd_owned_files)
    : > "$SD_STATE/uninstalling" || return 1
    sd_finish_uninstall
}

sd_owned_files() {
    printf '%s\n' "$SD_CONFIG" "$SD_DNS_FILE" "$SD_UNIT_DIR/$SD_SERVICE" "$SD_UNIT_DIR/vps-smartdns-manager-recover.service" \
        "$SD_LIB/run-smartdns" "$SD_LIB/smartdns" "$SD_LIB/lib/libc.so" "$SD_LIB/lib/libgcc_s.so.1" \
        "$SD_LIB/manage-smartdns.sh" "$SD_LIB/smartdns-config.sh" "$SD_LIB/smartdns-system.sh"
}

sd_finish_uninstall() {
    local file checksum actual load
    [[ -f $SD_STATE/uninstalling && -f $SD_STATE/uninstall-files.sha256 ]] || return 1
    sd_service_active && { sd_fail '卸载中断后服务又在运行，停止清理并保留恢复资料。'; return 1; }
    if ! sd_path_same "$SD_RESOLV" "$SD_STATE/original/resolv" || ! sd_system_query; then sd_fail '原系统 DNS 尚未确认可用，不能继续卸载。'; return 1; fi
    while read -r checksum file; do
        [[ -f $file ]] || continue
        actual=$(sha256sum "$file") || return 1
        [[ ${actual%% *} == "$checksum" ]] || { sd_fail '待卸载组件被外部修改，拒绝删除。'; return 1; }
    done < "$SD_STATE/uninstall-files.sha256"
    load=$(systemctl show vps-smartdns-manager-recover.service -p LoadState --value 2>/dev/null) || load=not-found
    # 在恢复 oneshot 自身执行时不可 --now 杀死自己。
    if [[ -n $load && $load != not-found ]]; then systemctl disable vps-smartdns-manager-recover.service >/dev/null || return 1; fi
    # 清理可重入；标记最后移除。只删除固定文件，空目录用 rmdir，未知文件保留。
    while IFS= read -r file; do
        rm -f -- "$file" || return 1
    done < <(sd_owned_files)
    systemctl daemon-reload || return 1
    rm -f -- "$SD_STATE/managed" "$SD_STATE/installing" "$SD_STATE/uninstalling" || return 1
    rmdir -- "$SD_LIB/lib" "$SD_LIB" 2>/dev/null || :
    printf '已卸载本工具组件；原始恢复资料、最后配置及候选数据保留在 %s。\n' "$SD_STATE"
}

sd_system_status() {
    local status reason
    if [[ -f $SD_STATE/uninstalling ]]; then printf '安装/服务：卸载未完成\n'
    elif [[ -f $SD_STATE/installing ]]; then printf '安装/服务：安装未完成\n'
    elif [[ -f $SD_STATE/managed && -x $SD_BIN && -f $SD_UNIT_DIR/$SD_SERVICE ]]; then
        if sd_service_active; then status=运行中; else status=已停止; fi
        printf '安装/服务：%s\n' "$status"
        if systemctl is-failed --quiet "$SD_SERVICE"; then
            reason=$(systemctl show "$SD_SERVICE" -p Result -p ExecMainStatus --value 2>/dev/null | tr '\n' ' ')
            printf '服务异常：%s（详细日志仅在 VPS 本地查看）\n' "$reason"
        fi
    elif [[ -f $SD_STATE/installing || -f $SD_STATE/managed ]]; then printf '安装/服务：安装未完成\n'
    else printf '安装/服务：未安装\n'; fi
    if sd_service_enabled; then printf '开机自启：已启用\n'; else printf '开机自启：未启用\n'; fi
    if [[ -L $SD_RESOLV && $(readlink -- "$SD_RESOLV") == "$SD_DNS_FILE" && -r $SD_DNS_FILE ]]; then
        if awk '$1 == "nameserver" {n++; if($2 != "127.0.0.1") bad=1} END {exit !(n==1 && !bad)}' "$SD_DNS_FILE"; then
            printf '系统 DNS：已接入 SmartDNS\n'
        else printf '系统 DNS：未接入（原上游恢复入口）\n'; fi
    elif [[ -r $SD_RESOLV ]]; then
        if grep -Eq '^nameserver[[:space:]]+127\.0\.0\.1([[:space:]]|$)' "$SD_RESOLV"; then printf '系统 DNS：无法确认（本机入口归属未知）\n'
        else printf '系统 DNS：未接入\n'; fi
    else printf '系统 DNS：无法确认\n'; fi
    [[ ! -f $SD_STATE/pending ]] || printf '异常：存在尚未恢复的事务。\n'
}
