#!/bin/bash
# ============================================================
# 通用版 OpenSSH 升级安装脚本
# 同一份脚本同时适配：
#   - DEB 包集：Ubuntu 18.04/20.04/22.04/24.04（amd64 / arm64）
#   - RPM 包集：EL5/EL6/EL7/EL8/EL9 与 UOS 20（x86_64 / i686 / aarch64）
# 自动根据当前目录内的包文件识别格式，无需手工区分。
#
# 统一设计要点：
#   1) 安装前做系统/架构/版本校验：
#      - DEB：从 openssh-server_*.deb 文件名推导 Ubuntu 目标版本，核对
#        /etc/os-release 与 dpkg 架构；
#      - RPM：从 openssh-server-*.rpm 文件名推导 EL 代际与 UOS 20，核对
#        架构、glibc 符号版本以及三个 RPM 的版本一致性。
#   2) 备份 /etc/ssh/sshd_config 与 /etc/pam.d/sshd 到 *.before。DEB 安装前
#      先清理旧配置中不被新版识别的指令（apt postinst 会用新版 sshd 校验），
#      RPM 安装前先把旧 sshd_config 移走，避免 rpm 的 %postun 自动重启时
#      读到带已废弃指令的旧配置而启动失败。
#   3) 包管理器相关准备：
#      - DEB：兼容旧 dpkg 的 --no-rename 修补（xz 重打包）、hold 状态处理；
#      - RPM：清理冲突/旧可选子包；纯本地 RPM 事务，不联网。
#   4) 安装完成后恢复旧配置，再执行统一的 SSH 安全算法与登录策略校正：
#        - 清理旧 KexAlgorithms / HostKeyAlgorithms / GSSAPI* / 已移除指令
#        - 全局写入 PermitRootLogin yes、UsePAM yes、HostKeyAlgorithms +ssh-rsa
#        - 重建 /etc/ssh/sshd_config.d/99-openssh-repack-defaults.conf
#          （只补缺失默认项，不覆盖用户显式配置）
#        - 修复 sshd-keygen unit 的相对路径问题（幂等）
#        - sshd -t 循环清理旧配置中的不兼容指令，并清理 ssh 客户端旧指令
#   5) 支持 systemd、SysVinit（EL5/6）；无 systemd 的容器/chroot 环境直接
#      启动 sshd 做验证。
#   6) 兼容 EL5 的 bash 3.2，不使用 mapfile / 关联数组等 bash 4 特性。
# ============================================================

# ---------- 非交互执行 ----------
export DEBIAN_FRONTEND=noninteractive
export UCF_FORCE_CONFFOLD=1
# needrestart 安全默认：仅列出待重启项、不自动重启服务，避免生产 Docker 宿主机
# 在 apt 安装后因 needrestart 自动重启 docker/containerd 等业务服务而中断
export NEEDRESTART_MODE="${NEEDRESTART_MODE:-l}"
export APT_LISTCHANGES_FRONTEND=none
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export LANG="${LANG:-C}"
umask 022

BASE_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$BASE_DIR" || exit 1

fail() {
    echo "ERROR: $*" >&2
    exit 1
}

SSHD_CONF="/etc/ssh/sshd_config"
PAM_SSHD="/etc/pam.d/sshd"
SSHD_BIN="/usr/sbin/sshd"

FORMAT=""
SERVICE_NAME=""
OS_PRETTY=""
HAD_SSHD_CONF=0
INSTALL_COMPLETED=0
CONFIG_TOUCHED=0
WAS_HOLD=0

TMPFIX=$(mktemp -d 2>/dev/null || mktemp -d -t sshfix.XXXXXX) || fail "无法创建临时目录"

cleanup() {
    rm -rf "$TMPFIX" 2>/dev/null || true
    if [ "${WAS_HOLD:-0}" = "1" ] && command -v apt-mark >/dev/null 2>&1; then
        apt-mark hold openssh-server >/dev/null 2>&1 || true
    fi
    # 安装事务尚未完成且已改动/移走原 sshd_config 时，恢复原配置
    if [ "${INSTALL_COMPLETED:-0}" != "1" ] && [ "${CONFIG_TOUCHED:-0}" = "1" ] && \
       [ "${HAD_SSHD_CONF:-0}" = "1" ] && [ -f "${SSHD_CONF}.before" ]; then
        if [ ! -f "$SSHD_CONF" ] || [ "$FORMAT" = "deb" ]; then
            cp -a "${SSHD_CONF}.before" "$SSHD_CONF" 2>/dev/null || true
        fi
    fi
}
trap cleanup EXIT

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

# ---------- 0) 识别包格式并做系统/架构/版本检查 ----------
detect_format() {
    if ls ./openssh-server_*.deb >/dev/null 2>&1; then
        FORMAT="deb"
        SERVICE_NAME="ssh"
    elif ls ./openssh-server-*.rpm >/dev/null 2>&1; then
        FORMAT="rpm"
        SERVICE_NAME="sshd"
    else
        fail "当前目录未找到 openssh-server_*.deb 或 openssh-server-*.rpm"
    fi
}

deb_precheck() {
    SERVER_DEB=$(ls ./openssh-server_*.deb 2>/dev/null | head -1)
    CLIENT_DEB=$(ls ./openssh-client_*.deb 2>/dev/null | head -1)
    [ -n "$SERVER_DEB" ] || fail "当前目录未找到 openssh-server_*.deb"
    [ -n "$CLIENT_DEB" ] || fail "当前目录未找到 openssh-client_*.deb"
    DEB_COUNT=$(ls -1 ./*.deb 2>/dev/null | wc -l | tr -d ' ')
    [ "${DEB_COUNT:-0}" -gt 0 ] || fail "当前目录没有 deb 包"

    [ -f /etc/os-release ] || fail "无法读取 /etc/os-release"
    . /etc/os-release

    EXPECT_OS=""
    case "$SERVER_DEB" in
        *~bionic*) EXPECT_OS="18.04" ;;
        *~focal*)  EXPECT_OS="20.04" ;;
        *~jammy*)  EXPECT_OS="22.04" ;;
        *~noble*)  EXPECT_OS="24.04" ;;
        *) fail "无法从 $SERVER_DEB 推导目标发行版（需含 ~bionic/~focal/~jammy/~noble）" ;;
    esac
    if [ "${ID:-}" != "ubuntu" ] || [ "${VERSION_ID:-}" != "$EXPECT_OS" ]; then
        echo "============================================================" >&2
        echo "ERROR: 本包集为 Ubuntu ${EXPECT_OS} 专用" >&2
        echo "       当前系统为: ${PRETTY_NAME:-unknown}" >&2
        echo "============================================================" >&2
        exit 1
    fi

    PKG_VER=$(dpkg-deb -f "$SERVER_DEB" Version 2>/dev/null || true)
    [ -n "$PKG_VER" ] || fail "无法读取 $SERVER_DEB 的版本信息"
    PKG_ARCH=$(dpkg-deb -f "$SERVER_DEB" Architecture 2>/dev/null || true)
    HOST_ARCH=$(dpkg --print-architecture 2>/dev/null || uname -m)
    if [ -n "$PKG_ARCH" ] && [ "$HOST_ARCH" != "$PKG_ARCH" ]; then
        fail "本包集为 ${PKG_ARCH} 专用，当前架构为 ${HOST_ARCH}"
    fi

    EXPECT_VER="$PKG_VER"
    OLD_VER=$(dpkg-query -W -f='${Version}' openssh-server 2>/dev/null || true)
    OS_PRETTY="${PRETTY_NAME:-${NAME:-Ubuntu ${VERSION_ID:-}}}"
}

rpm_precheck() {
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

    PKG_LABEL="EL${PKG_EL}"
    [ "$PKG_FLAVOR" = "uos20" ] && PKG_LABEL="UOS20(EL${PKG_EL} 基础)"
}

detect_format
if [ "$FORMAT" = "deb" ]; then
    deb_precheck
else
    rpm_precheck
fi

PKG_DIR_NAME=$(basename "$BASE_DIR")
echo "${PKG_DIR_NAME} | ${OS_PRETTY} | $(hostname 2>/dev/null || uname -n) | $(date '+%F %T')"
echo ""
if [ "$FORMAT" = "deb" ]; then
    echo "[1/9] 系统与包集版本匹配：Ubuntu ${VERSION_ID} ${PKG_ARCH}"
else
    echo "[1/9] 系统与包集版本匹配：${PKG_LABEL} ${PKG_ARCH}，glibc ${HOST_GLIBC} >= ${MAX_GLIBC}"
fi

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
    echo "[2/9] 未发现旧 ${SSHD_CONF}（全新安装），已备份 ${PAM_SSHD}.before"
fi

# 清理新版 OpenSSH 不再支持或已移除的活动配置行（幂等，.before 保留原始配置）
clean_sshd_config_unsupported() {
    for conf in "$SSHD_CONF" /etc/ssh/sshd_config.d/*.conf; do
        [ -f "$conf" ] || continue
        for opt in KexAlgorithms HostKeyAlgorithms \
                   GSSAPIAuthentication GSSAPICleanupCredentials GSSAPIDelegateCredentials \
                   GSSAPIStrictAcceptorCheck GSSAPIKeyExchange GSSAPIKexAlgorithms \
                   Protocol ServerKeyBits KeyRegenerationInterval RSAAuthentication \
                   RhostsRSAAuthentication UseLogin UsePrivilegeSeparation \
                   ShowPatchLevel PAMAuthenticationViaKbdInt; do
            remove_directive "$conf" "$opt"
        done
    done
}

# 安装前准备配置：
#   DEB：apt postinst 会用新版 sshd 校验配置，先清理不支持的行避免告警/失败；
#   RPM：移走旧配置，让 RPM 安装一份全新的默认 sshd_config，安装后再恢复。
prepare_before_install() {
    if [ "$FORMAT" = "deb" ]; then
        clean_sshd_config_unsupported
        CONFIG_TOUCHED=1
    else
        if [ "$HAD_SSHD_CONF" = "1" ]; then
            rm -f "$SSHD_CONF" || fail "移除旧的 ${SSHD_CONF} 失败"
            CONFIG_TOUCHED=1
        fi
    fi
}

# ---------- 2) 包相关准备 ----------
deb_prepare_packages() {
    # 2a) 验证 deb 控制信息可读（不可读=压缩格式与此 dpkg 不兼容）
    if ! dpkg-deb -e "$SERVER_DEB" "$TMPFIX/ctrl" 2>/dev/null; then
        fail "无法读取 $SERVER_DEB 的控制信息（压缩格式与当前 dpkg 不兼容）。请在对应的 Ubuntu 版本环境中用: dpkg-deb -b -Zxz <解包目录> <输出.deb> 重新打包。"
    fi

    NEED_SED=0
    NEED_REPACK=0
    # 2b) --no-rename 支持性检测
    if ! dpkg-divert --help 2>&1 | grep -q -e '--no-rename'; then
        if grep -q -e '--no-rename' "$TMPFIX/ctrl/preinst" 2>/dev/null; then
            NEED_SED=1
            NEED_REPACK=1
        fi
    fi

    if [ "$NEED_REPACK" = "1" ]; then
        rm -rf "$TMPFIX/ctrl" "$TMPFIX/pkg"
        dpkg-deb -R "$SERVER_DEB" "$TMPFIX/pkg" || fail "dpkg-deb -R 提取失败"
        if [ "$NEED_SED" = "1" ]; then
            sed -i 's/--no-rename //; s/ --no-rename//' "$TMPFIX/pkg/DEBIAN/preinst" "$TMPFIX/pkg/DEBIAN/postinst" 2>/dev/null
            if grep -q -e '--no-rename' "$TMPFIX/pkg/DEBIAN/preinst" "$TMPFIX/pkg/DEBIAN/postinst" 2>/dev/null; then
                fail "--no-rename 删除后校验失败"
            fi
        fi
        sh -n "$TMPFIX/pkg/DEBIAN/preinst" 2>/dev/null || fail "preinst 语法校验失败"
        dpkg-deb -b -Zxz --root-owner-group "$TMPFIX/pkg" "$TMPFIX/fixed.deb" >/dev/null || fail "dpkg-deb -b 重建失败"
        [ -f "${SERVER_DEB}.orig" ] || cp -a "$SERVER_DEB" "${SERVER_DEB}.orig"
        mv -f "$TMPFIX/fixed.deb" "$SERVER_DEB"
        echo "[3/9] deb 已修补（删除 --no-rename，xz 重打包）"
    else
        echo "[3/9] deb 无需修补"
    fi
}

rpm_prepare_packages() {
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
}

prepare_before_install
if [ "$FORMAT" = "deb" ]; then
    deb_prepare_packages
else
    rpm_prepare_packages
fi

# ---------- 4) hold 状态处理（DEB 退出时自动恢复） ----------
if [ "$FORMAT" = "deb" ]; then
    if apt-mark showhold 2>/dev/null | grep -qx 'openssh-server'; then
        WAS_HOLD=1
        apt-mark unhold openssh-server >/dev/null 2>&1
        echo "[4/9] hold 状态：已临时解除"
    else
        echo "[4/9] hold 状态：无"
    fi
else
    echo "[4/9] hold 状态：无"
fi

# ---------- 5) 清理 systemd mask ----------
MASK_REMOVED=0
for u in "${SERVICE_NAME}.service" "${SERVICE_NAME}.socket"; do
    if [ -L "/etc/systemd/system/$u" ] && [ "$(readlink "/etc/systemd/system/$u" 2>/dev/null)" = "/dev/null" ]; then
        rm -f "/etc/systemd/system/$u"
        MASK_REMOVED=1
    fi
done
if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload 2>/dev/null || true
fi
if [ "$MASK_REMOVED" = "1" ]; then
    echo "[5/9] 残留状态：已移除 systemd mask"
else
    echo "[5/9] 残留状态：无"
fi

# ---------- 6) 安装包（仅本地离线） ----------
if [ "$FORMAT" = "deb" ]; then
    echo "[6/9] 安装 ${DEB_COUNT} 个 deb"
    echo "--- apt 输出 ---"
    # 警告：不要用 apt-get -f install 兜底（依赖冲突时会卸载旧包导致 SSH 失联）
    apt-get install -y \
        -o Dpkg::Options::="--force-confdef" \
        -o Dpkg::Options::="--force-confold" \
        -o Dpkg::Options::="--force-overwrite" \
        ./*.deb \
        || echo "WARN: apt-get 返回非零（postinst 重启偶发），继续校验"
    echo "--- apt 输出结束 ---"
    dpkg --configure --pending 2>&1 || true
    NEW_VER=$(dpkg-query -W -f='${Version}' openssh-server 2>/dev/null || true)
    NEW_CLIENT_VER=$(dpkg-query -W -f='${Version}' openssh-client 2>/dev/null || true)
    echo "[6/9] 安装完成"
    if [ "$NEW_VER" != "$EXPECT_VER" ] || [ "$NEW_CLIENT_VER" != "$EXPECT_VER" ]; then
        echo "[7/9] 版本校验失败：当前 openssh-server=${NEW_VER:-未安装}、openssh-client=${NEW_CLIENT_VER:-未安装}，期望 ${EXPECT_VER}，未升级" >&2
        echo "配置备份：${SSHD_CONF}.before" >&2
        exit 1
    fi
    echo "[7/9] 版本：${OLD_VER:-未安装} -> ${NEW_VER}"
else
    echo "[6/9] 安装 rpm 包：${CORE_VR}（3 个包）"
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
    echo "[6/9] 安装完成"
    echo "[7/9] 版本：${OLD_VER:-未安装} -> ${NEW_VER}"
fi

# ---------- 7) 恢复旧配置 ----------
if [ "$HAD_SSHD_CONF" = "1" ]; then
    cp -a "${SSHD_CONF}.before" "$SSHD_CONF" || fail "恢复 ${SSHD_CONF} 失败"
fi
if [ -f "${PAM_SSHD}.before" ]; then
    cp -a "${PAM_SSHD}.before" "$PAM_SSHD" || fail "恢复 ${PAM_SSHD} 失败"
fi
INSTALL_COMPLETED=1

# ---------- 8) 统一配置校正（幂等） ----------
# 8a) 清理旧算法协商行与 OpenSSH 10 已移除/新版不再编译的指令（含 GSSAPI*）
clean_sshd_config_unsupported

# 8b) 确保 Include sshd_config.d（新版 RPM/DEB 会创建该目录）
if [ -d /etc/ssh/sshd_config.d ]; then
    if ! grep -qiE '^[[:space:]]*Include[[:space:]].*/etc/ssh/sshd_config\.d/' "$SSHD_CONF" 2>/dev/null; then
        sed -i '1i\Include /etc/ssh/sshd_config.d/*.conf' "$SSHD_CONF" || fail "写入 Include 指令失败"
    fi
fi

# 8c) 写入强制登录策略（放在第一个 Match 之前，保证属于全局配置）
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

# 8d) 重建 sshd_config.d 默认项：仅补充旧配置里缺失的默认项，
#     不覆盖用户显式配置（PasswordAuthentication 等由用户配置优先）
if [ -d /etc/ssh/sshd_config.d ]; then
    dropin="/etc/ssh/sshd_config.d/99-openssh-repack-defaults.conf"
    rm -f "$dropin" "/etc/ssh/sshd_config.d/99-elssh-defaults.conf"
    for pair in "PermitRootLogin:yes" "PasswordAuthentication:yes" "UsePAM:yes"; do
        key=${pair%:*}
        val=${pair#*:}
        defined=0
        if grep -qiE "^[[:space:]]*${key}([[:space:]]+|=)" "$SSHD_CONF" 2>/dev/null; then
            defined=1
        fi
        if [ "$defined" = "0" ]; then
            for f in /etc/ssh/sshd_config.d/*.conf; do
                [ -f "$f" ] || continue
                if grep -qiE "^[[:space:]]*${key}([[:space:]]+|=)" "$f" 2>/dev/null; then
                    defined=1
                    break
                fi
            done
        fi
        if [ "$defined" = "0" ]; then
            echo "${key} ${val}" >> "$dropin"
        fi
    done
    if [ -f "$dropin" ]; then
        chmod 0600 "$dropin"
    fi
fi

# 8e) 修复旧 10.6p1 sshd-keygen.service 的相对路径问题（幂等）
for unit in /usr/lib/systemd/system/sshd-keygen.service \
            /lib/systemd/system/sshd-keygen.service \
            /usr/lib/systemd/system/sshd-keygen@.service; do
    if [ -f "$unit" ]; then
        sed -i 's|^ExecStart=ssh-keygen -A|ExecStart=/usr/bin/ssh-keygen -A|' "$unit" 2>/dev/null || true
    fi
done

# 8f) 生成缺失的主机密钥，然后校验 sshd 配置；遇到旧配置中不兼容指令/
#     新版不再支持的选项时，自动定位并删除对应指令后重试
ensure_host_keys() {
    if command -v ssh-keygen >/dev/null 2>&1; then
        ssh-keygen -A >/dev/null 2>&1 || true
    elif [ -x /usr/bin/ssh-keygen ]; then
        /usr/bin/ssh-keygen -A >/dev/null 2>&1 || true
    fi
}
ensure_host_keys

# 容器/chroot 环境下 /run/sshd 可能尚未由 tmpfiles 创建，sshd -t 也需要该目录
mkdir -p /run/sshd 2>/dev/null || true
chmod 0755 /run/sshd 2>/dev/null || true

[ -x "$SSHD_BIN" ] || fail "未找到 /usr/sbin/sshd"
SSHD_TEST_RC=1
SSHD_ERR=""
FIX_ITER=0
LAST_SIG=""
while [ "$FIX_ITER" -lt 40 ]; do
    FIX_ITER=$((FIX_ITER + 1))
    SSHD_ERR=$("$SSHD_BIN" -t 2>&1)
    SSHD_TEST_RC=$?
    ISSUE_COUNT=$(printf '%s\n' "$SSHD_ERR" | grep -cE 'Bad configuration option:|Unsupported option[[:space:]]' || true)
    if [ "$SSHD_TEST_RC" -eq 0 ] && [ "${ISSUE_COUNT:-0}" -eq 0 ]; then
        break
    fi
    ISSUE_LINE=$(printf '%s\n' "$SSHD_ERR" | grep -E 'Bad configuration option:|Unsupported option[[:space:]]' | head -1)
    [ -n "$ISSUE_LINE" ] || break
    BAD_OPT=$(printf '%s\n' "$ISSUE_LINE" | sed -n \
        -e 's/.*Bad configuration option:[[:space:]]*\([A-Za-z0-9_]*\).*/\1/p' \
        -e 's/.*Unsupported option[[:space:]]*\([A-Za-z0-9_]*\).*/\1/p' | head -1)
    [ -n "$BAD_OPT" ] || break
    BAD_FILE=$(printf '%s\n' "$ISSUE_LINE" | sed -n 's/^\([^ :]*\)[ :].*/\1/p')
    case "$BAD_FILE" in
        /etc/ssh/*) [ -f "$BAD_FILE" ] || BAD_FILE="$SSHD_CONF" ;;
        *) BAD_FILE="$SSHD_CONF" ;;
    esac
    SIG="${BAD_OPT}|${BAD_FILE}"
    if [ "$SIG" = "$LAST_SIG" ]; then
        echo "WARN: 无法自动清理重复告警: ${BAD_OPT} (${BAD_FILE})" >&2
        break
    fi
    LAST_SIG="$SIG"
    echo "  清理旧配置中不兼容指令: ${BAD_OPT} (${BAD_FILE})"
    remove_directive "$BAD_FILE" "$BAD_OPT"
done

if [ "$SSHD_TEST_RC" -ne 0 ]; then
    echo "$SSHD_ERR" >&2
    fail "sshd -t 校验失败（配置备份：${SSHD_CONF}.before）"
fi
if [ -n "$SSHD_ERR" ]; then
    echo "WARN: sshd -t 仍有提示: ${SSHD_ERR}" >&2
fi

# 8g) 清理 ssh 客户端配置中可能被新版移除的旧指令，避免 SSH 客户端无法启动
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

echo "[8/9] 配置恢复，算法配置与登录策略校正完成，sshd -t 通过"

# ---------- 9) 重启服务并验收 ----------
stop_existing_sshd() {
    for pidfile in /run/sshd.pid /var/run/sshd.pid; do
        [ -f "$pidfile" ] || continue
        oldpid=$(cat "$pidfile" 2>/dev/null || true)
        if [ -n "$oldpid" ] && kill -0 "$oldpid" 2>/dev/null; then
            kill "$oldpid" 2>/dev/null || true
            sleep 1
            if kill -0 "$oldpid" 2>/dev/null; then
                kill -9 "$oldpid" 2>/dev/null || true
            fi
        fi
    done
}

sshd_is_running() {
    for pidfile in /run/sshd.pid /var/run/sshd.pid; do
        if [ -f "$pidfile" ]; then
            pid=$(cat "$pidfile" 2>/dev/null || true)
            if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
                return 0
            fi
        fi
    done
    if ps -ef 2>/dev/null | grep '[s]shd' >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload 2>/dev/null || true
    systemctl enable "$SERVICE_NAME" >/dev/null 2>&1 || true
    if ! systemctl restart "$SERVICE_NAME"; then
        systemctl status "$SERVICE_NAME" --no-pager -l 2>&1 | tail -20 >&2 || true
        fail "systemctl restart ${SERVICE_NAME} 失败（配置备份：${SSHD_CONF}.before）"
    fi
    sleep 1
    SSH_ACTIVE=$(systemctl is-active "$SERVICE_NAME" 2>/dev/null || true)
    SSH_ENABLED=$(systemctl is-enabled "$SERVICE_NAME" 2>/dev/null || true)
    if [ "$SSH_ACTIVE" != "active" ]; then
        fail "sshd 未处于 active 状态 (${SSH_ACTIVE:-unknown})（配置备份：${SSHD_CONF}.before）"
    fi
    SERVICE_STATE="${SSH_ACTIVE}${SSH_ENABLED:+, $SSH_ENABLED}"
else
    if [ "$FORMAT" = "rpm" ] && [ "${PKG_EL:-0}" -le 6 ] && command -v chkconfig >/dev/null 2>&1; then
        chkconfig "$SERVICE_NAME" on >/dev/null 2>&1 || true
    fi
    SSHD_STARTED=0
    if command -v service >/dev/null 2>&1; then
        if service "$SERVICE_NAME" restart >/dev/null 2>&1; then
            SSHD_STARTED=1
        fi
    fi
    if [ "$SSHD_STARTED" != "1" ]; then
        for init in "/etc/rc.d/init.d/${SERVICE_NAME}" "/etc/init.d/${SERVICE_NAME}"; do
            if [ -x "$init" ] && "$init" restart >/dev/null 2>&1; then
                SSHD_STARTED=1
                break
            fi
        done
    fi
    if [ "$SSHD_STARTED" = "1" ]; then
        sleep 1
        if ! sshd_is_running; then
            echo "WARN: 服务脚本返回成功但未找到 sshd 进程，尝试直接启动 sshd 验证" >&2
            SSHD_STARTED=0
        fi
    fi
    if [ "$SSHD_STARTED" != "1" ]; then
        # 最小容器/chroot 可能缺少 initscripts/systemd，直接启动 sshd 验证
        echo "WARN: 非 systemd 环境服务脚本无法启动 sshd，尝试直接启动 sshd 验证" >&2
        stop_existing_sshd
        mkdir -p /run/sshd 2>/dev/null || true
        "$SSHD_BIN" || fail "直接启动 sshd 失败（配置备份：${SSHD_CONF}.before）"
    fi
    sleep 1
    if ! sshd_is_running; then
        fail "sshd 重启后未找到进程（配置备份：${SSHD_CONF}.before）"
    fi
    if [ "$SSHD_STARTED" = "1" ]; then
        SERVICE_STATE="active (SysV)"
    else
        SERVICE_STATE="active (direct, systemd 未运行)"
    fi
fi

echo "[9/9] sshd -t 通过，服务 ${SERVICE_STATE}"
echo ""
echo "sshd: $("$SSHD_BIN" -V 2>&1 | head -1)"
echo "ssh:  $(ssh -V 2>&1 | head -1)"
echo "升级完成"
