#!/bin/bash
# ============================================================
# 通用版 OpenSSH 升级安装脚本（同一份脚本适配 EL5/6/7/8/9 与 UOS20）
#
# 设计要点：
#   1) 从 openssh-server RPM 文件名推导目标代际（.el5/.el6/.el7/.el8/.el9
#      或 uos20），检查架构、UOS 20 专用性以及 glibc 符号版本是否满足 RPM
#      要求，防止装错版本包；衍生发行版（Rocky/Alma/Oracle/openEuler/Anolis/
#      Amazon Linux 等）只要 glibc 与架构兼容即可安装。
#   2) 安装前备份 /etc/ssh/sshd_config 与 /etc/pam.d/sshd；先把 sshd_config
#      移走，让 RPM 安装一份全新的默认配置，避免 rpm 的 %postun 自动重启
#      读到带已废弃指令的旧配置而启动失败。
#   3) 清理与新版 OpenSSH 冲突的可选旧子包（askpass/keycat/cavs/debuginfo/
#      help/server-sysvinit），避免依赖或文件冲突。
#   4) 仅使用 rpm 本地事务安装，不调用 yum/dnf 联网，无外网环境可用。
#   5) 安装完成后恢复原 sshd_config / sshd 的 PAM 配置，再执行与
#      openssh-deb-repack 一致的安全算法与登录策略校正：
#        - 删除旧 KexAlgorithms / GSSAPIKexAlgorithms / HostKeyAlgorithms 行
#        - PermitRootLogin yes、UsePAM yes、HostKeyAlgorithms +ssh-rsa
#        - 清理旧版配置中已被 OpenSSH 10 移除的指令（如 Protocol 等）
#        - 重建 sshd_config.d/99-elssh-defaults.conf（只补缺失项，不覆盖
#          用户显式配置）
#   6) 修复旧 10.6p1 sshd-keygen unit 的相对路径问题（幂等）。
#   7) sshd -t 校验通过后才重启服务；支持 systemd、SysVinit（EL5/6），
#      在无 systemd 的容器/chroot 环境下直接启动 sshd 做验证。
#   8) 不使用 mapfile / 关联数组等 bash 4 特性，兼容 EL5 的 bash 3.2。
# ============================================================

# ---------- 非交互执行 ----------
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export LANG="${LANG:-C}"
umask 022

BASE_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$BASE_DIR" || exit 1

fail() {
    echo "ERROR: $*" >&2
    exit 1
}

# 删除配置文件中的某个活动指令（大小写不敏感，支持 "Key value" 与 "Key=value"）
remove_directive() {
    _file="$1"
    _key="$2"
    [ -f "$_file" ] || return 0
    awk -v k="$_key" '
        {
            line = $0
            sub(/^[ \t]+/, "", line)
            split(line, a, /[ \t=]+/)
            key = tolower(a[1])
            if (key != tolower(k)) print $0
        }
    ' "$_file" > "${_file}.tmp.$$" && cat "${_file}.tmp.$$" > "$_file"
    rm -f "${_file}.tmp.$$"
}

# 版本比较：$1 >= $2 返回 0
version_ge() {
    awk -v a="$1" -v b="$2" 'BEGIN{
        split(a, x, "[.]")
        split(b, y, "[.]")
        for (i = 1; i <= 3; i++) {
            if ((x[i] + 0) > (y[i] + 0)) exit 0
            if ((x[i] + 0) < (y[i] + 0)) exit 1
        }
        exit 0
    }'
}

TMPFIX=$(mktemp -d 2>/dev/null || mktemp -d -t sshfix.XXXXXX) || fail "无法创建临时目录"

SSHD_CONF="/etc/ssh/sshd_config"
PAM_SSHD="/etc/pam.d/sshd"
HAD_SSHD_CONF=0
INSTALL_COMPLETED=0

cleanup() {
    rm -rf "$TMPFIX" 2>/dev/null || true
    # 安装事务尚未完成且原 sshd_config 已被移走时，恢复原配置
    if [ "$INSTALL_COMPLETED" != "1" ] && [ "$HAD_SSHD_CONF" = "1" ] && [ ! -f "$SSHD_CONF" ] && [ -f "${SSHD_CONF}.before" ]; then
        cp -a "${SSHD_CONF}.before" "$SSHD_CONF" 2>/dev/null || true
    fi
}
trap cleanup EXIT

# ---------- 0) 收集 RPM 并推导目标发行版 ----------
SERVER_RPM=""
CLIENT_RPM=""
CORE_RPM=""
for f in ./openssh-*.rpm; do
    [ -f "$f" ] || continue
    case "$(basename "$f")" in
        openssh-server-*)  SERVER_RPM="$f" ;;
        openssh-clients-*) CLIENT_RPM="$f" ;;
        openssh-[0-9]*)    CORE_RPM="$f" ;;
    esac
done

[ -n "$SERVER_RPM" ] || fail "当前目录未找到 openssh-server-*.rpm"
[ -n "$CLIENT_RPM" ] || fail "当前目录未找到 openssh-clients-*.rpm"
[ -n "$CORE_RPM" ]   || fail "当前目录未找到 openssh-<version>*.rpm 主包"

SERVER_NAME=$(basename "$SERVER_RPM")
PKG_FLAVOR="el"
PKG_EL=""
case "$SERVER_NAME" in
    *uos20*.el8.*) PKG_FLAVOR="uos20"; PKG_EL="8" ;;
    *.el5.*)       PKG_EL="5" ;;
    *.el6.*)       PKG_EL="6" ;;
    *.el7.*)       PKG_EL="7" ;;
    *.el8.*)       PKG_EL="8" ;;
    *.el9.*)       PKG_EL="9" ;;
    *) fail "无法从 $SERVER_NAME 推导目标发行版（需含 .el5/.el6/.el7/.el8/.el9，UOS 20 需含 uos20）" ;;
esac

PKG_ARCH=""
case "$SERVER_NAME" in
    *.x86_64.rpm)  PKG_ARCH="x86_64" ;;
    *.i686.rpm)    PKG_ARCH="i686" ;;
    *.aarch64.rpm) PKG_ARCH="aarch64" ;;
    *) fail "无法从 $SERVER_NAME 推导目标架构" ;;
esac

HOST_ARCH=$(uname -m 2>/dev/null || echo unknown)
case "$PKG_ARCH" in
    x86_64)
        [ "$HOST_ARCH" = "x86_64" ] || fail "本包集为 x86_64 专用，当前架构为 ${HOST_ARCH}" ;;
    aarch64)
        [ "$HOST_ARCH" = "aarch64" ] || fail "本包集为 aarch64 专用，当前架构为 ${HOST_ARCH}" ;;
    i686)
        case "$HOST_ARCH" in
            i386|i486|i586|i686) ;;
            *) fail "本包集为 i686 专用，当前架构为 ${HOST_ARCH}" ;;
        esac ;;
esac

command -v rpm >/dev/null 2>&1 || fail "未找到 rpm 命令，当前系统不是 RPM 系发行版"

# 读取系统信息（兼容没有 /etc/os-release 的 EL5/EL6）
OS_PRETTY=""
ID_VALUE=""
ID_LIKE_VALUE=""
NAME_VALUE=""
PRETTY_NAME_VALUE=""
VERSION_ID_VALUE=""
if [ -f /etc/os-release ]; then
    . /etc/os-release 2>/dev/null || true
    ID_VALUE="${ID:-}"
    ID_LIKE_VALUE="${ID_LIKE:-}"
    NAME_VALUE="${NAME:-}"
    PRETTY_NAME_VALUE="${PRETTY_NAME:-}"
    VERSION_ID_VALUE="${VERSION_ID:-}"
    OS_PRETTY="${PRETTY_NAME:-${NAME:-}}"
fi
if [ -z "$OS_PRETTY" ] && [ -f /etc/redhat-release ]; then
    OS_PRETTY=$(cat /etc/redhat-release 2>/dev/null)
fi
[ -n "$OS_PRETTY" ] || OS_PRETTY=$(uname -s 2>/dev/null || echo unknown)

# UOS 20 检测
IS_UOS=0
if [ -f /etc/uos-release ]; then
    IS_UOS=1
fi
case " ${ID_VALUE} ${ID_LIKE_VALUE} ${NAME_VALUE} ${PRETTY_NAME_VALUE} " in
    *[Uu][Oo][Ss]*|*UnionTech*|*UNIONTECH*) IS_UOS=1 ;;
esac

if [ "$IS_UOS" = "1" ]; then
    case "${VERSION_ID_VALUE}" in
        ""|20*|V20*|v20*) ;;
        *) fail "当前 UOS 版本为 ${VERSION_ID_VALUE}，本仓库仅提供 UOS 20 的 rpm-uos20 包集" ;;
    esac
    if [ "$PKG_FLAVOR" != "uos20" ]; then
        fail "当前系统为 UOS 20，请使用 rpm-uos20-* 包集（当前为 ${SERVER_NAME}）"
    fi
else
    if [ "$PKG_FLAVOR" = "uos20" ]; then
        echo "============================================================" >&2
        echo "ERROR: 本包集为 UOS 20 专用（含内核 dup2 补丁）" >&2
        echo "       当前系统为: ${OS_PRETTY}" >&2
        echo "============================================================" >&2
        exit 1
    fi
fi

# 包管理器健全性检查：避免在 dpkg 系统（如 UOS 桌面版）上用 rpm 误装
if command -v dpkg >/dev/null 2>&1 && [ -d /var/lib/dpkg ] && ! command -v yum >/dev/null 2>&1 && ! command -v dnf >/dev/null 2>&1; then
    fail "当前系统使用 dpkg 且未找到 yum/dnf，不是 RPM 系发行版，不适合安装本包集"
fi

# 从 RPM 依赖中解析所需的最高 GLIBC 符号版本，与宿主 glibc 对比
MAX_GLIBC=$(rpm -qpR "$SERVER_RPM" 2>/dev/null | sed -n 's/.*GLIBC_\([0-9][0-9.]*\).*/\1/p' | awk '
    function cmp(a, b,   x, y, i) {
        split(a, x, "[.]"); split(b, y, "[.]")
        for (i = 1; i <= 3; i++) {
            if ((x[i] + 0) > (y[i] + 0)) return 1
            if ((x[i] + 0) < (y[i] + 0)) return -1
        }
        return 0
    }
    { if (best == "" || cmp($0, best) > 0) best = $0 }
    END { print best }
')
case "$PKG_EL" in
    5) FALLBACK_GLIBC="2.5" ;;
    6) FALLBACK_GLIBC="2.12" ;;
    7) FALLBACK_GLIBC="2.17" ;;
    8) FALLBACK_GLIBC="2.28" ;;
    9) FALLBACK_GLIBC="2.34" ;;
    *) FALLBACK_GLIBC="2.28" ;;
esac
[ -n "$MAX_GLIBC" ] || MAX_GLIBC="$FALLBACK_GLIBC"

HOST_GLIBC=$(getconf GNU_LIBC_VERSION 2>/dev/null | awk '{print $2}')
if [ -z "$HOST_GLIBC" ]; then
    HOST_GLIBC=$(rpm -q --qf '%{VERSION}' glibc 2>/dev/null || true)
fi
if [ -z "$HOST_GLIBC" ]; then
    HOST_GLIBC=$(ldd --version 2>&1 | head -1 | sed -n 's/.*[^0-9]\([0-9][0-9]*\.[0-9][0-9.]*\).*/\1/p')
fi
[ -n "$HOST_GLIBC" ] || fail "无法检测当前系统的 glibc 版本"
if ! version_ge "$HOST_GLIBC" "$MAX_GLIBC"; then
    echo "============================================================" >&2
    echo "ERROR: 当前系统 glibc ${HOST_GLIBC} 低于 RPM 所需的 GLIBC_${MAX_GLIBC}" >&2
    echo "       本包集面向 EL${PKG_EL} 代际，不适用于当前系统: ${OS_PRETTY}" >&2
    echo "============================================================" >&2
    exit 1
fi

# 读取 RPM 头里的版本号，校验三个包一致
SRV_VR=$(rpm -qp --qf '%{VERSION}-%{RELEASE}' "$SERVER_RPM" 2>/dev/null)
CLIENT_VR=$(rpm -qp --qf '%{VERSION}-%{RELEASE}' "$CLIENT_RPM" 2>/dev/null)
CORE_VR=$(rpm -qp --qf '%{VERSION}-%{RELEASE}' "$CORE_RPM" 2>/dev/null)
[ -n "$SRV_VR" ] || fail "无法读取 $SERVER_RPM 的版本信息"
[ "$CLIENT_VR" = "$SRV_VR" ] || fail "openssh-clients 版本(${CLIENT_VR})与 openssh-server(${SRV_VR})不一致"
[ "$CORE_VR" = "$SRV_VR" ] || fail "openssh 主包版本(${CORE_VR})与 openssh-server(${SRV_VR})不一致"

OLD_VER=""
if rpm -q openssh-server >/dev/null 2>&1; then
    OLD_VER=$(rpm -q --qf '%{VERSION}-%{RELEASE}' openssh-server 2>/dev/null || true)
fi

PKG_DIR_NAME=$(basename "$BASE_DIR")
PKG_LABEL="EL${PKG_EL}"
[ "$PKG_FLAVOR" = "uos20" ] && PKG_LABEL="UOS20(EL${PKG_EL} 基础)"
echo "${PKG_DIR_NAME} | ${OS_PRETTY} | $(hostname 2>/dev/null || uname -n) | $(date '+%F %T')"
echo ""
echo "[1/9] 系统与包集版本匹配：${PKG_LABEL} ${PKG_ARCH}，glibc ${HOST_GLIBC} >= ${MAX_GLIBC}"

# ---------- 1) 备份配置 ----------
if [ -f "$SSHD_CONF" ]; then
    cp -a "$SSHD_CONF" "${SSHD_CONF}.before" || fail "备份 ${SSHD_CONF} 失败"
    HAD_SSHD_CONF=1
fi
if [ -f "$PAM_SSHD" ]; then
    cp -a "$PAM_SSHD" "${PAM_SSHD}.before" || fail "备份 ${PAM_SSHD} 失败"
fi
if [ "$HAD_SSHD_CONF" = "1" ]; then
    echo "[2/9] 配置备份完成：${SSHD_CONF}.before、${PAM_SSHD}.before"
else
    echo "[2/9] 未发现旧 ${SSHD_CONF}（全新安装），已备份 /etc/pam.d/sshd"
fi

# 把旧 sshd_config 移走：RPM 会铺一份全新的默认配置，rpm 的 %postun
# 自动重启时就不会读到可能已被新版移除的旧指令；安装后再恢复旧配置。
if [ "$HAD_SSHD_CONF" = "1" ]; then
    rm -f "$SSHD_CONF" || fail "移除旧的 ${SSHD_CONF} 失败"
fi

# ---------- 2) 清理冲突/旧可选子包 ----------
REMOVED_PKGS=""
for oldpkg in openssh-askpass openssh-askpass-gnome openssh-keycat openssh-cavs openssh-debuginfo openssh-help openssh-server-sysvinit; do
    if rpm -q "$oldpkg" >/dev/null 2>&1; then
        echo "  清理旧可选子包: ${oldpkg}"
        if rpm -e --nodeps "$oldpkg" >/dev/null 2>&1; then
            REMOVED_PKGS="${REMOVED_PKGS}${oldpkg} "
        else
            echo "WARN: 无法移除 ${oldpkg}，继续尝试安装" >&2
        fi
    fi
done
if [ -n "$REMOVED_PKGS" ]; then
    echo "[3/9] 已移除外来/冲突子包：${REMOVED_PKGS}"
else
    echo "[3/9] 旧可选子包：无"
fi

# ---------- 3) 清理 systemd mask（若存在） ----------
MASK_REMOVED=0
for u in sshd.service sshd.socket; do
    if [ -L "/etc/systemd/system/$u" ] && [ "$(readlink "/etc/systemd/system/$u" 2>/dev/null)" = "/dev/null" ]; then
        rm -f "/etc/systemd/system/$u"
        MASK_REMOVED=1
    fi
done
if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload 2>/dev/null || true
fi
if [ "$MASK_REMOVED" = "1" ]; then
    echo "[4/9] 残留状态：已移除 systemd mask"
else
    echo "[4/9] 残留状态：无 mask"
fi

# ---------- 4) 安装 RPM（纯本地，不联网） ----------
echo "[5/9] 安装 rpm 包：${CORE_VR}（3 个包）"
set -- "$CORE_RPM" "$CLIENT_RPM" "$SERVER_RPM"
RPM_OUT=$(rpm -Uvh --replacepkgs --replacefiles "$@" 2>&1)
RPM_RC=$?
printf '%s\n' "$RPM_OUT"
if [ "$RPM_RC" -ne 0 ]; then
    # 部分最小化系统（如 EL9 最小容器/云镜像）没有 chkconfig/initscripts/
    # systemd-units，但包本身已带 systemd unit；若缺失依赖仅有这些旧式兼容项，
    # 则忽略后重试（systemd 环境本就不会缺，容器内可直接启动 sshd）。
    MISSING_COUNT=$(printf '%s\n' "$RPM_OUT" | grep -c ' is needed by ' || true)
    LEGACY_COUNT=$(printf '%s\n' "$RPM_OUT" | grep ' is needed by ' | grep -cE '^[[:space:]]*(initscripts|chkconfig|systemd-units)([[:space:]]|$)' || true)
    if [ "${MISSING_COUNT:-0}" -gt 0 ] && [ "$MISSING_COUNT" = "$LEGACY_COUNT" ]; then
        echo "WARN: 仅缺少旧式兼容依赖 initscripts/chkconfig/systemd-units，忽略后重试" >&2
        RPM_OUT2=$(rpm -Uvh --replacepkgs --replacefiles --nodeps "$@" 2>&1)
        RPM_RC2=$?
        printf '%s\n' "$RPM_OUT2"
        [ "$RPM_RC2" -ne 0 ] && echo "WARN: rpm 返回非零，校验实际安装版本..." >&2
    else
        echo "WARN: rpm 返回非零，校验实际安装版本..." >&2
    fi
fi
# 确认目标版本确实已经装上（容忍 %post 偶发非零返回）
NEW_VER=$(rpm -q --qf '%{VERSION}-%{RELEASE}' openssh-server 2>/dev/null || true)
NEW_VER_CORE=$(rpm -q --qf '%{VERSION}-%{RELEASE}' openssh 2>/dev/null || true)
NEW_VER_CLIENT=$(rpm -q --qf '%{VERSION}-%{RELEASE}' openssh-clients 2>/dev/null || true)
if [ "$NEW_VER" != "$SRV_VR" ] || [ "$NEW_VER_CORE" != "$CORE_VR" ] || [ "$NEW_VER_CLIENT" != "$CLIENT_VR" ]; then
    fail "RPM 安装失败：当前 openssh-server=${NEW_VER:-未安装}，期望 ${SRV_VR}（配置备份：${SSHD_CONF}.before）"
fi
INSTALL_COMPLETED=1
echo "[6/9] 版本校验通过：${OLD_VER:-未安装} -> ${NEW_VER}"

# ---------- 5) 恢复旧配置 ----------
if [ "$HAD_SSHD_CONF" = "1" ]; then
    cp -a "${SSHD_CONF}.before" "$SSHD_CONF" || fail "恢复 ${SSHD_CONF} 失败"
fi
if [ -f "${PAM_SSHD}.before" ]; then
    cp -a "${PAM_SSHD}.before" "$PAM_SSHD" || fail "恢复 ${PAM_SSHD} 失败"
fi
if [ "$HAD_SSHD_CONF" = "1" ]; then
    echo "[7/9] 已恢复升级前的 sshd_config 与 /etc/pam.d/sshd"
else
    echo "[7/9] 全新安装，保留 RPM 默认 sshd_config"
fi

# ---------- 6) 配置校正（幂等） ----------
# 6a) 清理旧算法协商行与 OpenSSH 10 已移除的旧指令
for opt in KexAlgorithms GSSAPIKexAlgorithms HostKeyAlgorithms \
           Protocol ServerKeyBits KeyRegenerationInterval \
           RSAAuthentication RhostsRSAAuthentication UseLogin \
           UsePrivilegeSeparation ShowPatchLevel PAMAuthenticationViaKbdInt; do
    remove_directive "$SSHD_CONF" "$opt"
done

# 6b) 确保 Include sshd_config.d（新版 RPM 会创建该目录）
if [ -d /etc/ssh/sshd_config.d ]; then
    if ! grep -qiE '^[[:space:]]*Include[[:space:]].*/etc/ssh/sshd_config\.d/' "$SSHD_CONF" 2>/dev/null; then
        sed -i '1i\Include /etc/ssh/sshd_config.d/*.conf' "$SSHD_CONF" || fail "写入 Include 指令失败"
    fi
fi

# 6c) 写入强制登录策略（放在第一个 Match 之前，保证属于全局配置）
remove_directive "$SSHD_CONF" PermitRootLogin
remove_directive "$SSHD_CONF" UsePAM
remove_directive "$SSHD_CONF" HostKeyAlgorithms

printf 'PermitRootLogin yes\nUsePAM yes\nHostKeyAlgorithms +ssh-rsa\n' > "$TMPFIX/forced.block"
awk -v bf="$TMPFIX/forced.block" '
    BEGIN {
        blk = ""
        while ((getline l < bf) > 0) blk = blk l "\n"
        close(bf)
        done = 0
    }
    {
        line = $0
        sub(/^[ \t]+/, "", line)
        if (!done && tolower(line) ~ /^match([ \t=]|$)/) {
            printf "%s", blk
            done = 1
        }
        print $0
    }
    END {
        if (!done) printf "%s", blk
    }
' "$SSHD_CONF" > "$TMPFIX/sshd_config.new" || fail "写入登录策略失败"
cat "$TMPFIX/sshd_config.new" > "$SSHD_CONF" || fail "写入登录策略失败"

# 6d) 重建 rpm 的 99-elssh-defaults.conf：仅补充旧配置里缺失的默认项，
#     不覆盖用户显式配置（PasswordAuthentication 等由用户配置优先）
if [ -d /etc/ssh/sshd_config.d ]; then
    dropin="/etc/ssh/sshd_config.d/99-elssh-defaults.conf"
    rm -f "$dropin"
    for pair in "PermitRootLogin:yes" "PasswordAuthentication:yes" "UsePAM:yes"; do
        key=${pair%:*}
        val=${pair#*:}
        if ! grep -qiE "^[[:space:]]*${key}([[:space:]]+|=)" "$SSHD_CONF" /etc/ssh/sshd_config.d/*.conf 2>/dev/null; then
            echo "${key} ${val}" >> "$dropin"
        fi
    done
    if [ -f "$dropin" ]; then
        chmod 0600 "$dropin"
    fi
fi

# 6e) 修复旧 10.6p1 sshd-keygen.service 的相对路径问题（幂等）
for unit in /usr/lib/systemd/system/sshd-keygen.service \
            /lib/systemd/system/sshd-keygen.service \
            /usr/lib/systemd/system/sshd-keygen@.service; do
    if [ -f "$unit" ]; then
        sed -i 's|^ExecStart=ssh-keygen -A|ExecStart=/usr/bin/ssh-keygen -A|' "$unit" 2>/dev/null || true
    fi
done

# 6f) 生成缺失的主机密钥，然后校验 sshd 配置；遇到旧配置中未知指令时
#     自动定位并删除对应指令后重试（覆盖各代旧 sshd_config 的差异）
if [ -x /usr/bin/ssh-keygen ]; then
    /usr/bin/ssh-keygen -A >/dev/null 2>&1 || true
fi
SSHD_BIN="/usr/sbin/sshd"
[ -x "$SSHD_BIN" ] || fail "未找到 /usr/sbin/sshd"
SSHD_TEST_RC=1
SSHD_ERR=""
FIX_ITER=0
while [ "$FIX_ITER" -lt 30 ]; do
    FIX_ITER=$((FIX_ITER + 1))
    SSHD_ERR=$("$SSHD_BIN" -t 2>&1)
    SSHD_TEST_RC=$?
    [ "$SSHD_TEST_RC" -eq 0 ] && break
    BAD_OPT=$(printf '%s\n' "$SSHD_ERR" | sed -n 's/.*Bad configuration option:[[:space:]]*\([A-Za-z0-9_]*\).*/\1/p' | head -1)
    [ -n "$BAD_OPT" ] || break
    BAD_FILE=$(printf '%s\n' "$SSHD_ERR" | head -1 | sed -n 's/^\([^[:space:]]*\)[[:space:]:].*/\1/p' | sed 's/:$//')
    case "$BAD_FILE" in
        /etc/ssh/*) [ -f "$BAD_FILE" ] || BAD_FILE="$SSHD_CONF" ;;
        *) BAD_FILE="$SSHD_CONF" ;;
    esac
    echo "  清理旧配置中不兼容指令: ${BAD_OPT} (${BAD_FILE})"
    remove_directive "$BAD_FILE" "$BAD_OPT"
done

if [ "$SSHD_TEST_RC" -ne 0 ]; then
    echo "$SSHD_ERR" >&2
    fail "sshd -t 校验失败（配置备份：${SSHD_CONF}.before）"
fi

# 6g) 清理 ssh 客户端配置中可能被新版移除的旧指令，避免 SSH 客户端无法启动
if command -v ssh >/dev/null 2>&1 && [ -f /etc/ssh/ssh_config ]; then
    CL_TEST_RC=1
    CL_ERR=""
    CL_ITER=0
    while [ "$CL_ITER" -lt 20 ]; do
        CL_ITER=$((CL_ITER + 1))
        CL_ERR=$(ssh -G -F /etc/ssh/ssh_config localhost 2>&1 >/dev/null)
        CL_TEST_RC=$?
        [ "$CL_TEST_RC" -eq 0 ] && break
        BAD_OPT=$(printf '%s\n' "$CL_ERR" | sed -n 's/.*Bad configuration option:[[:space:]]*\([A-Za-z0-9_]*\).*/\1/p' | head -1)
        [ -n "$BAD_OPT" ] || break
        BAD_FILE=$(printf '%s\n' "$CL_ERR" | head -1 | sed -n 's/^\([^[:space:]]*\)[[:space:]:].*/\1/p' | sed 's/:$//')
        case "$BAD_FILE" in
            /etc/ssh/*) [ -f "$BAD_FILE" ] || BAD_FILE="/etc/ssh/ssh_config" ;;
            *) BAD_FILE="/etc/ssh/ssh_config" ;;
        esac
        echo "  清理 ssh 客户端旧配置项: ${BAD_OPT} (${BAD_FILE})"
        remove_directive "$BAD_FILE" "$BAD_OPT"
    done
    if [ "$CL_TEST_RC" -ne 0 ]; then
        echo "WARN: ssh 客户端配置校验未通过: ${CL_ERR}" >&2
    fi
fi

echo "[8/9] 配置校正完成，sshd -t 通过"

# ---------- 7) 重启服务并验收 ----------
if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload 2>/dev/null || true
    systemctl enable sshd >/dev/null 2>&1 || true
    if ! systemctl restart sshd; then
        systemctl status sshd --no-pager -l 2>&1 | tail -20 >&2 || true
        fail "systemctl restart sshd 失败（配置备份：${SSHD_CONF}.before）"
    fi
    sleep 1
    SSH_ACTIVE=$(systemctl is-active sshd 2>/dev/null || true)
    SSH_ENABLED=$(systemctl is-enabled sshd 2>/dev/null || true)
    if [ "$SSH_ACTIVE" != "active" ]; then
        fail "sshd 未处于 active 状态 (${SSH_ACTIVE:-unknown})（配置备份：${SSHD_CONF}.before）"
    fi
    SERVICE_STATE="${SSH_ACTIVE}${SSH_ENABLED:+, $SSH_ENABLED}"
elif [ "$PKG_EL" -le 6 ]; then
    if command -v chkconfig >/dev/null 2>&1; then
        chkconfig sshd on >/dev/null 2>&1 || true
    fi
    SSHD_STARTED=0
    if command -v service >/dev/null 2>&1; then
        if service sshd restart; then
            SSHD_STARTED=1
        fi
    fi
    if [ "$SSHD_STARTED" != "1" ] && [ -x /etc/rc.d/init.d/sshd ]; then
        if /etc/rc.d/init.d/sshd restart; then
            SSHD_STARTED=1
        fi
    fi
    if [ "$SSHD_STARTED" != "1" ]; then
        # 最小容器/chroot 可能缺少 initscripts，SysV 脚本无法运行，直接启动 sshd 验证
        echo "WARN: SysV 服务脚本无法启动 sshd，尝试直接启动 sshd 验证" >&2
        if [ -f /var/run/sshd.pid ]; then
            OLD_PID=$(cat /var/run/sshd.pid 2>/dev/null || true)
            if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
                kill "$OLD_PID" 2>/dev/null || true
                sleep 1
            fi
        fi
        "$SSHD_BIN" || fail "直接启动 sshd 失败（配置备份：${SSHD_CONF}.before）"
    fi
    sleep 1
    if [ -f /var/run/sshd.pid ] && kill -0 "$(cat /var/run/sshd.pid 2>/dev/null)" 2>/dev/null; then
        :
    elif ps -ef 2>/dev/null | grep '[s]shd' >/dev/null 2>&1; then
        :
    else
        fail "sshd 重启后未找到进程（配置备份：${SSHD_CONF}.before）"
    fi
    SERVICE_STATE="active (SysV)"
else
    # systemd 代际但当前环境没有运行 systemd（容器/chroot 测试环境）
    echo "  检测到 systemd 未运行（容器/chroot 环境），直接启动 sshd 验证配置"
    if [ -f /var/run/sshd.pid ]; then
        OLD_PID=$(cat /var/run/sshd.pid 2>/dev/null || true)
        if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
            kill "$OLD_PID" 2>/dev/null || true
            sleep 1
        fi
    fi
    "$SSHD_BIN" || fail "直接启动 sshd 失败（配置备份：${SSHD_CONF}.before）"
    sleep 1
    if [ -f /var/run/sshd.pid ] && kill -0 "$(cat /var/run/sshd.pid 2>/dev/null)" 2>/dev/null; then
        :
    elif ps -ef 2>/dev/null | grep '[s]shd' >/dev/null 2>&1; then
        :
    else
        fail "sshd 启动后未找到进程（配置备份：${SSHD_CONF}.before）"
    fi
    SERVICE_STATE="active (direct, systemd 未运行)"
fi

echo "[9/9] sshd -t 通过，服务 ${SERVICE_STATE}"
echo ""
echo "sshd: $("$SSHD_BIN" -V 2>&1 | head -1)"
echo "ssh:  $(ssh -V 2>&1 | head -1)"
echo "升级完成"
