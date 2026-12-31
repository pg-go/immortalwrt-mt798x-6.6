#!/usr/bin/env bash
set -euo pipefail

# NX30 Pro (pg-go/immortalwrt-mt798x-6.6, nx30pro-nmbm-build) 定制包拉取脚本
#
# 拉取 configs/nx30pro-nmbm.config 里 =y、但 feeds / 内核树里没有的包：
#   EasyTier：easytier-noweb + luci-app-easytier
#   Momo：sing-box（915 eBPF 测试期钉 reF1nd 版，见下面的 Go/sing-box 块）+ momo + luci-app-momo
#   Aurora：luci-theme-aurora + luci-app-aurora-config（用户常用主题）
#   NetPath：luci-app-netpath（用户自有项目，LuCI 仪表盘）
#   devicemanager：devicemanager + luci-app-devicemanager（已连接设备，原 clientstatus 改名）
# 第三方包钉 tag/commit（2026-12-31 核最新后钉），不盲跟 main；NetPath 例外，
# 本来就跟 main。升版时改各块的钉点并核版本号。
# 注意：NetPath 用 main 分支（1.0.15），不要用 v1.0.16 tag——那个 tag
# 是已放弃的 8080 独立 Web 版（第二 uhttpd 实例），不在主线。
#
# 运行点：workflow 的 "Prepare custom packages" 步，feeds install 之后、
# cp configs/nx30pro-nmbm.config .config 之前。定制包拷进 package/custom/
# 后重建索引并校验，否则 .config 里的 =y 会被 make defconfig 静默剔除。
#
# 注意：connector push 会丢可执行位，workflow 里必须用 `bash scripts/customize.sh`
# 调用，不能直接 `./scripts/customize.sh`。

echo "=== [NX30Pro] Preparing custom packages (EasyTier / Momo / Aurora / NetPath / devicemanager) ==="

PKG_DIR="package/custom"
mkdir -p "$PKG_DIR"

# --- mtwifi：撤掉上游 2026-12-18 安全补丁批（025-042）---
# 背景：padavanonly 711843c0f6 "mtwifi: fix security vulnerabilities" 的
# 18 个补丁导致 5G 无法关联（2026-12-31 实机：iPhone 与其他设备、无加密、
# HE80、关 Momo、关加速均无法加入 915_5G，2.4G 正常；新旧固件 WiFi 包集
# 逐项一致，唯一变量即此批补丁）。撤掉后回到 2026-12-11 实刷验证过的驱动
# 行为。代价：OWE/WPS/SAE 等冷门安全修复一并没了，家用 WPA2 AP 可接受。
# 上游修好关联问题后，再评估是否恢复（恢复时删掉本块即可）。
MTWIFI_PATCH_DIR="package/mtk/drivers/mt_wifi/patches"
MTWIFI_SEC_PATCHES=$(find "$MTWIFI_PATCH_DIR" -maxdepth 1 -name '0*-security-*.patch' | sort)
MTWIFI_SEC_COUNT=$(printf '%s\n' "$MTWIFI_SEC_PATCHES" | grep -c . || true)
if [ "$MTWIFI_SEC_COUNT" -ne 18 ]; then
  echo "::error::mtwifi 安全补丁数量不对（期望 18，实际 $MTWIFI_SEC_COUNT），上游可能已变更，先人工核对再决定是否继续撤"
  exit 1
fi
printf '%s\n' "$MTWIFI_SEC_PATCHES" | while read -r p; do rm -f "$p"; done
if find "$MTWIFI_PATCH_DIR" -maxdepth 1 -name '0*-security-*.patch' | grep -q .; then
  echo "::error::mtwifi 安全补丁没删干净"
  exit 1
fi
echo "✅ 已撤掉 mtwifi 安全补丁 18 个（025-042），5G 关联回归 2026-12-11 验证版驱动"

clone() {  # clone <url> <dir> [branch|tag|commit-sha]
  local url="$1" dir="$2" ref="$3"
  [ -d "$dir" ] && { echo "已存在，跳过: $dir"; return 0; }
  echo "--- git clone $url@$ref -> $dir ---"
  if [[ "$ref" =~ ^[0-9a-f]{40}$ ]]; then
    git clone --depth 1 "$url" "$dir" 2>&1 | tail -3
    ( cd "$dir" && git fetch --depth 1 origin "$ref" 2>&1 | tail -2 && git checkout -q FETCH_HEAD )
    if [ "$(git -C "$dir" rev-parse HEAD)" != "$ref" ]; then
      echo "::error::克隆后 HEAD 不是钉的 commit: $url@$ref"
      return 1
    fi
  elif [ -n "$ref" ]; then
    git clone --depth 1 -b "$ref" "$url" "$dir" 2>&1 | tail -3
  else
    git clone --depth 1 "$url" "$dir" 2>&1 | tail -3
  fi
  if [ -d "$dir" ]; then
    echo "✅ 克隆成功: $dir ($(git -C "$dir" rev-parse --short=10 HEAD))"
    return 0
  fi
  echo "::error::克隆失败: $url"
  return 1
}

# --- Go 工具链：升到 1.27（master 版 lang/golang），供 sing-box 1.14.x 用 ---
# 背景：pg66 这棵树（ImmortalWrt 24.10）的 feed 里 Go 只有 1.23.12，
# sing-box 1.14.x 的 go.mod 要求 Go 1.26（1.14.12 实测 go 1.26.0），直接钉 sing-box 版本会编不过。
# 24.10 的 golang Makefile 引导链只到 Go 1.20（1.4→1.17→1.20），
# 只能编到 Go 1.23，单改版本号没用；所以整套换成 master 的 lang/golang
# （Go 1.27.4，自带 golang-bootstrap 1.24.13 引导链）。
# 做法：sparse 克隆 immortalwrt/packages master（钉提交 0331ea84，
# 2026-12-07），只取 lang/golang，整个替换 feeds/packages/lang/golang；
# 再给新增的两个包（golang1.27、golang-bootstrap）补 feeds install 风格的
# 软链（package/feeds/packages/<包名> -> ../../../feeds/packages/lang/golang/<包名>），
# 尾部 prepare-tmpinfo 会重建索引。原有的 golang 软链指向的新 dummy 包
# （PKG_VERSION=1.27，HOST_BUILD_DEPENDS=golang1.27/host）不用动。
# 注意：以后 master 的 Go 再升级，须改这里的提交号才能跟进。
GO_PIN_SHA="0331ea84299560224a3e171eb01822cdbd481d98"
GO_TMP="$(mktemp -d)/gopkgs"
GO_FEED_DIR="feeds/packages/lang/golang"
echo "--- sparse clone immortalwrt/packages@$GO_PIN_SHA (lang/golang only) ---"
git clone --depth 1 --filter=blob:none --no-checkout https://github.com/immortalwrt/packages.git "$GO_TMP" 2>&1 | tail -2
( cd "$GO_TMP" && git sparse-checkout set lang/golang && git fetch --depth 1 origin "$GO_PIN_SHA" 2>&1 | tail -2 && git checkout FETCH_HEAD 2>&1 | tail -2 )
[ -f "$GO_TMP/lang/golang/golang1.27/Makefile" ] || { echo "::error::sparse 克隆里没有 lang/golang/golang1.27/Makefile（上游改结构了？）"; exit 1; }
grep -qxF "GO_VERSION_MAJOR_MINOR:=1.27" "$GO_TMP/lang/golang/golang1.27/Makefile" || { echo "::error::取到的 Go 不是 1.27"; exit 1; }
grep -qxF "GO_DEFAULT_VERSION:=1.27" "$GO_TMP/lang/golang/golang-values.mk" || { echo "::error::GO_DEFAULT_VERSION 不是 1.27"; exit 1; }
[ -f "$GO_TMP/lang/golang/golang-bootstrap/Makefile" ] || { echo "::error::sparse 克隆里没有 lang/golang/golang-bootstrap/Makefile"; exit 1; }
[ -d "$GO_FEED_DIR" ] || { echo "::error::feed 里找不到 lang/golang（$GO_FEED_DIR 不存在）"; exit 1; }
rm -rf "$GO_FEED_DIR"
cp -a "$GO_TMP/lang/golang" "$GO_FEED_DIR"
rm -rf "$GO_TMP"
echo "✅ Go 工具链已换成 master 版（1.27.4）"
for p in golang1.27 golang-bootstrap; do
  link="package/feeds/packages/$p"
  [ -L "$link" ] && rm -f "$link"
  ln -sf "../../../feeds/packages/lang/golang/$p" "$link"
  [ -L "$link" ] || { echo "::error::软链没建上: $link"; exit 1; }
  echo "✅ 已建软链: $link"
done
[ -L "package/feeds/packages/golang" ] || { echo "::error::package/feeds/packages/golang 软链缺失（feeds install 没装好？）"; exit 1; }

# --- sing-box：915 eBPF 测试钉版 reF1nd v1.15.0-beta.7-reF1nd ---
# 背景：eBPF 入站是 reF1nd/sing-box 的功能（1.15.0 起实验性，编译标签
# with_ebpf），SagerNet 官方版没有。用户 2026-12-31 定先在 915 上测试，
# 所以测试期不再自动跟 SagerNet 最新正式版，改钉 reF1nd 的 testing 版
# v1.15.0-beta.7-reF1nd（2026-12-30 发布，commit
# 846ffdc180a0484e21b827f9b6f2e340eeb931a2；go.mod 要 Go 1.26.11，
# 上面 Go 已升到 1.27.4，够）。Moto/Pig 不受影响，仍自动跟官方正式版。
# 回退办法：把本块换回自动跟版写法（查 SagerNet releases/latest +
# 算 tarball 哈希、失败回退 1.14.12，PKG_SOURCE_URL 改回
# SagerNet、GO_PKG_TAGS 去掉 with_ebpf、GO_PKG_LDFLAGS_X 改回
# constant.Version=$(PKG_VERSION)），并把 config 里
# kmod-sched-bpf 改回 not set（不改也无害，只是多一个模块）。
# 做法不变：直接改 feed 里的 Makefile（feeds/packages/net/sing-box/Makefile），
# 不拷包、不删软链（2026-12-07 教训：拷到 package/custom/sing-box 会断掉
# 相对引用 include ../../lang/golang/golang-package.mk，致 GO_ARCH_DEPENDS
# 为空、defconfig 报 syntax error）。feed 的 sing-box 没有 patches 目录，
# 不用验补丁；reF1nd 源码 module 路径仍是 github.com/sagernet/sing-box，
# GO_PKG 不用改，release/config/config.json 也还在，install 步不受影响。
# 版本号写法：PKG_VERSION 用 apk 安全的 1.15.0_beta7（连字符在 apk
# 版本里是 release 分隔符，1.15.0-beta.7-reF1nd 写进去会被误解析）；
# 源码 tag 写死在 PKG_SOURCE_URL 里，sing-box version 输出靠
# GO_PKG_LDFLAGS_X 的 constant.Version 显示完整
# 1.15.0-beta.7-reF1nd。哈希是 codeload 该 tag tarball 的 sha256，
# 本地两次下载比对一致后写死。
# PKG_BUILD_DIR 必须显式指到 tarball 顶层目录名
# sing-box-1.15.0-beta.7-reF1nd：默认 PKG_BUILD_DIR 按 PKG_VERSION
# 拼成 sing-box-1.15.0_beta7，解包后源码嵌套一层，go 找不到
# go.mod 直接失败（2026-12-31 首编实测）。
# 另：1.15 源码同样用了 //go:linkname，Go 1.23+ 默认会拦，须保留
# GO_PKG_LDFLAGS:=-checklinkname=0 与 badlinkname、tfogo_checklinkname0
# 两个 tag；feed 的 1.12.25 Makefile 里没有这两项，只改版本号会编不过。
# 位置要求（2026-12-10 实测教训）：GO_PKG_LDFLAGS 必须写在文件末尾
# $(eval ...) 行之前，追加到文件末尾构建命令里根本不会出现、链接失败；
# 上游把放它在 GO_PKG_LDFLAGS_X 旁边，照做。
# sed 幂等：原始 feed（tags 无 badlinkname）、已改过的 Makefile
# （tags 有 badlinkname 无 with_ebpf）、本块改完的 Makefile 三种状态
# 都能处理，重复跑不重复加 tag。
SB_MAKEFILE="feeds/packages/net/sing-box/Makefile"
if [ ! -f "$SB_MAKEFILE" ]; then
  echo "::error::feed 里找不到 sing-box（$SB_MAKEFILE 不存在）"
  exit 1
fi
SB_VERSION="1.15.0_beta7"
SB_TAG="v1.15.0-beta.7-reF1nd"
SB_HASH="fbc5a2720ec9dcb5428c1aeff0aced344ac22c374bbe5d05fc4fd704cf9fbfc2"
SB_TAGS="with_acme,with_clash_api,with_dhcp,with_ebpf,with_gvisor,with_quic,with_tailscale,with_utls,with_wireguard,badlinkname,tfogo_checklinkname0"
sed -i -e "s/^PKG_VERSION:=.*/PKG_VERSION:=${SB_VERSION}/" \
       -e "s|^PKG_SOURCE_URL:=.*|PKG_SOURCE_URL:=https://codeload.github.com/reF1nd/sing-box/tar.gz/${SB_TAG}?|" \
       -e "s/^PKG_HASH:=.*/PKG_HASH:=${SB_HASH}/" \
       -e "s|^GO_PKG_LDFLAGS_X:=.*|GO_PKG_LDFLAGS_X:=\$(GO_PKG)/constant.Version=1.15.0-beta.7-reF1nd|" \
       -e "s|^  GO_PKG_TAGS:=with_acme,with_clash_api,with_dhcp,with_gvisor,with_quic,with_tailscale,with_utls,with_wireguard\(,badlinkname,tfogo_checklinkname0\)\{0,1\}$|  GO_PKG_TAGS:=${SB_TAGS}|" \
       "$SB_MAKEFILE"
grep -qxF "PKG_VERSION:=${SB_VERSION}" "$SB_MAKEFILE" || { echo "::error::sing-box 版本号没改上"; exit 1; }
grep -qxF "PKG_SOURCE_URL:=https://codeload.github.com/reF1nd/sing-box/tar.gz/${SB_TAG}?" "$SB_MAKEFILE" || { echo "::error::sing-box 源码 URL 没改上（应为 reF1nd ${SB_TAG}）"; exit 1; }
grep -qxF "PKG_HASH:=${SB_HASH}" "$SB_MAKEFILE" || { echo "::error::sing-box 哈希没改上"; exit 1; }
grep -qxF "GO_PKG_LDFLAGS_X:=\$(GO_PKG)/constant.Version=1.15.0-beta.7-reF1nd" "$SB_MAKEFILE" || { echo "::error::sing-box constant.Version 没改上"; exit 1; }
grep -qxF "  GO_PKG_TAGS:=${SB_TAGS}" "$SB_MAKEFILE" || { echo "::error::sing-box GO_PKG_TAGS 没改上（with_ebpf/linkname tag 缺失）"; exit 1; }
SB_BUILD_DIR='PKG_BUILD_DIR:=$(BUILD_DIR)/$(if $(BUILD_VARIANT),$(PKG_NAME)-$(BUILD_VARIANT)/)sing-box-1.15.0-beta.7-reF1nd'
if grep -q '^PKG_BUILD_DIR:=' "$SB_MAKEFILE"; then
  sed -i "s|^PKG_BUILD_DIR:=.*|${SB_BUILD_DIR}|" "$SB_MAKEFILE"
else
  sed -i "/^PKG_HASH:=/a ${SB_BUILD_DIR}" "$SB_MAKEFILE"
fi
grep -qxF "$SB_BUILD_DIR" "$SB_MAKEFILE" || { echo "::error::sing-box PKG_BUILD_DIR 没改上（tarball 顶层目录对不上）"; exit 1; }
if ! grep -qxF "GO_PKG_LDFLAGS:=-checklinkname=0" "$SB_MAKEFILE"; then
  sed -i '/^GO_PKG_LDFLAGS_X:=/a GO_PKG_LDFLAGS:=-checklinkname=0' "$SB_MAKEFILE"
fi
grep -qxF "GO_PKG_LDFLAGS:=-checklinkname=0" "$SB_MAKEFILE" || { echo "::error::sing-box GO_PKG_LDFLAGS 没加上"; exit 1; }
LD_LINE="$(grep -n '^GO_PKG_LDFLAGS:=-checklinkname=0' "$SB_MAKEFILE" | cut -d: -f1 | head -1)"
EVAL_LINE="$(grep -n '^\$(eval' "$SB_MAKEFILE" | cut -d: -f1 | head -1)"
[ -n "$LD_LINE" ] && [ -n "$EVAL_LINE" ] && [ "$LD_LINE" -lt "$EVAL_LINE" ] || { echo "::error::sing-box GO_PKG_LDFLAGS 位置不对（须在 \$(eval 之前）：ld 行 $LD_LINE，eval 行 $EVAL_LINE"; exit 1; }
echo "✅ sing-box 已钉 reF1nd ${SB_TAG}（带 with_ebpf，feed 版原地改版）"

# --- EasyTier：easytier-noweb（预编译二进制）+ luci-app-easytier ---
# 源：EasyTier/luci-app-easytier（monorepo，拷出子目录；整仓丢进 package/custom
# 会让包名对不上）。本体不用 Rust 源码编译，Makefile 下载预编译二进制
# （easytier-linux-aarch64，v2.7.0）。钉 main 头 commit（2026-12-22，
# version.mk 里 EASYTIER_VERSION=2.7.0；仓库 tag 只到 v2.6.4，不用 tag）。
ET_TMP="$(mktemp -d)/easytier"
if ! clone https://github.com/EasyTier/luci-app-easytier "$ET_TMP" 309d79da3c7672ee7ad68e91def2393e0f19cc28; then
  echo "::error::EasyTier/luci-app-easytier 拉取失败，easytier-noweb / luci-app-easytier 会被 defconfig 剔除"
  exit 1
fi
for p in easytier-noweb luci-app-easytier; do
  if [ ! -f "$ET_TMP/$p/Makefile" ]; then
    echo "::error::$ET_TMP/$p/Makefile 不存在（上游改结构了？）"
    exit 1
  fi
  rm -rf "$PKG_DIR/$p"
  cp -a "$ET_TMP/$p" "$PKG_DIR/"
  echo "✅ 已拷贝: $p"
done
rm -rf "$ET_TMP"

# --- Momo：sing-box 内核（915 eBPF 测试期钉 reF1nd 版，见上面的 Go/sing-box 块）
# + momo 服务 + luci-app-momo 界面 ---
# 源：nikkinikki-org/OpenWrt-momo。包在两个子目录，拷出子目录。钉 main 头
# commit（2026-12-09，momo 2026.10.14 + luci-app-momo 1.2.2，2026-12-10
# 那版固件实编实刷验证过）。
# momo 默认不启用（/etc/config/momo 里 enabled 0），装好后在 LuCI 里开。
MOMO_TMP="$(mktemp -d)/momo"
if ! clone https://github.com/nikkinikki-org/OpenWrt-momo "$MOMO_TMP" 201584dde933e9b1b094bca313719466cd1a3910; then
  echo "::error::nikkinikki-org/OpenWrt-momo 拉取失败，momo / luci-app-momo 会被 defconfig 剔除"
  exit 1
fi
for p in momo luci-app-momo; do
  if [ ! -f "$MOMO_TMP/$p/Makefile" ]; then
    echo "::error::$MOMO_TMP/$p/Makefile 不存在（上游改结构了？）"
    exit 1
  fi
  rm -rf "$PKG_DIR/$p"
  cp -a "$MOMO_TMP/$p" "$PKG_DIR/"
  echo "✅ 已拷贝: $p"
done
rm -rf "$MOMO_TMP"

# --- Aurora 主题 + 设置页 ---
# 源：eamonxg/luci-theme-aurora 与 eamonxg/luci-app-aurora-config（设置页，
# 要求主题 ≥1.2.0）。两个仓库根目录就是包体（Makefile 在根目录），整仓拷
# （去掉 .git）。注意：两仓默认分支是 master，不是 main。钉点：主题钉
# master 头 commit（2026-12-29，v1.4.5；tag 只到 v1.4.0），设置页钉
# tag v1.2.5（与 master 头同一 commit）。
# 主题自带 root/etc/uci-defaults/30_luci-theme-aurora，首次安装自动把
# luci.main.mediaurlbase 设成 /luci-static/aurora，即默认主题就是 Aurora。
for repo in luci-theme-aurora luci-app-aurora-config; do
  case "$repo" in
    luci-theme-aurora) AU_REF="d297158b006d2cbfb5b31dd04c1a67c6fa0667a4" ;;
    luci-app-aurora-config) AU_REF="v1.2.5" ;;
  esac
  AU_TMP="$(mktemp -d)/aurora"
  if ! clone "https://github.com/eamonxg/$repo" "$AU_TMP" "$AU_REF"; then
    echo "::error::eamonxg/$repo 拉取失败，$repo 会被 defconfig 剔除"
    exit 1
  fi
  if [ ! -f "$AU_TMP/Makefile" ]; then
    echo "::error::$AU_TMP/Makefile 不存在（上游改结构了？）"
    exit 1
  fi
  rm -rf "$PKG_DIR/$repo"
  cp -a "$AU_TMP" "$PKG_DIR/$repo"
  rm -rf "$PKG_DIR/$repo/.git"
  echo "✅ 已拷贝: $repo"
  rm -rf "$AU_TMP"
done

# --- NetPath：LuCI 仪表盘 ---
# 源：pg-go/luci-app-netpath（用户自有项目）。包在子目录 luci-app-netpath，
# 拷出子目录。只用 main 分支（1.0.15，LuCI 版）；v1.0.16 tag 是已放弃的
# 8080 独立 Web 版，不要拉。
NP_TMP="$(mktemp -d)/netpath"
if ! clone https://github.com/pg-go/luci-app-netpath "$NP_TMP" main; then
  echo "::error::pg-go/luci-app-netpath 拉取失败，luci-app-netpath 会被 defconfig 剔除"
  exit 1
fi
if [ ! -f "$NP_TMP/luci-app-netpath/Makefile" ]; then
  echo "::error::$NP_TMP/luci-app-netpath/Makefile 不存在（上游改结构了？）"
  exit 1
fi
rm -rf "$PKG_DIR/luci-app-netpath"
cp -a "$NP_TMP/luci-app-netpath" "$PKG_DIR/"
echo "✅ 已拷贝: luci-app-netpath"
rm -rf "$NP_TMP"

# --- devicemanager + luci-app-devicemanager（已连接设备）---
# 源：pg-go/luci-app-devicemanager（用户自有项目，2026-12-25 由 clientstatus
# 全面改名，v2.0.0）。仓库根目录下两个子目录 devicemanager（C 守护进程，
# CONFLICTS clientstatus）与 luci-app-devicemanager（Lua 界面，带 zh-cn 包），
# 拷出子目录，钉 tag v2.0.0。默认启用。915 是 24.10，编出 ipk，
# 包本身与 25.12 的 apk 共用同一份源码，不需要改。
DM_TMP="$(mktemp -d)/devicemanager"
if ! clone https://github.com/pg-go/luci-app-devicemanager "$DM_TMP" v2.0.0; then
  echo "::error::pg-go/luci-app-devicemanager 拉取失败，devicemanager / luci-app-devicemanager 会被 defconfig 剔除"
  exit 1
fi
for p in devicemanager luci-app-devicemanager; do
  if [ ! -f "$DM_TMP/$p/Makefile" ]; then
    echo "::error::$DM_TMP/$p/Makefile 不存在（上游改结构了？）"
    exit 1
  fi
  rm -rf "$PKG_DIR/$p"
  cp -a "$DM_TMP/$p" "$PKG_DIR/"
  echo "✅ 已拷贝: $p"
done
rm -rf "$DM_TMP"

# ---------------------------------------------------------
# 让新包进入索引
#   prepare-tmpinfo 直接扫 package/ 树（scan.mk: find -L package -maxdepth 5），
#   package/custom/<pkg>/Makefile 深度 3，本来就会被扫到，不需要注册 feed。
#   只删 tmp/.packageinfo 是不够的：prepare-tmpinfo 有 scan_unchanged 优化
#   （拿 tmp/info/.scan-*.stamp 比 mtime），stamp 还在且没有更新的 Makefile
#   时它会跳过扫描 —— 结果 .packageinfo 被删了却没人重建，索引反而空了。
#   所以 stamp 也要一起删。
# ---------------------------------------------------------
if [ -n "$(ls -A "$PKG_DIR" 2>/dev/null)" ]; then
  rm -f tmp/.packageinfo tmp/.targetinfo
  rm -f tmp/info/.scan-packageinfo.stamp tmp/info/.scan-targetinfo.stamp
  rm -f tmp/.config-package.in tmp/.config-target.in
  echo ">>> make prepare-tmpinfo（重新扫描 package/ 树）"
  make -s prepare-tmpinfo OPENWRT_BUILD= 2>&1 | tail -5 || true
  echo "=========================================="
  echo "包索引校验（判据：tmp/.packageinfo）"
  echo "=========================================="
  echo "package/custom 内容："
  INDEX_MISS=""
  for d in "$PKG_DIR"/*; do
    [ -d "$d" ] || continue
    n=$(basename "$d")
    if grep -qx "Package: $n" tmp/.packageinfo 2>/dev/null; then
      echo "  ✅ $n"
    else
      echo "  ❌ $n —— tmp/.packageinfo 里查不到"
      INDEX_MISS="$INDEX_MISS $n"
    fi
  done
  echo "------------------------------------------"
  echo "tmp/.packageinfo 包总数: $(grep -c '^Package: ' tmp/.packageinfo 2>/dev/null || echo 0)"
  echo "=========================================="
  # 必装插件（configs/nx30pro-nmbm.config 里是 =y 的那几个）必须进索引，
  # 否则 defconfig 会静默剔除。任一项没进索引，直接报错退出。
  REQUIRED="easytier-noweb luci-app-easytier sing-box golang1.27 momo luci-app-momo luci-theme-aurora luci-app-aurora-config luci-app-netpath devicemanager luci-app-devicemanager"
  HARD_MISS=""
  for r in $REQUIRED; do
    grep -qx "Package: $r" tmp/.packageinfo 2>/dev/null || HARD_MISS="$HARD_MISS $r"
  done
  if [ -n "$HARD_MISS" ]; then
    echo "::error::以下必装插件未进入 tmp/.packageinfo，defconfig 会把 .config 里的 =y 静默剔除:$HARD_MISS"
    echo "  已索引缺失清单:$INDEX_MISS"
    exit 1
  fi
  [ -n "$INDEX_MISS" ] && echo "::warning::部分可选包未进入索引（不影响必装插件）:$INDEX_MISS"
else
  echo "未启用任何第三方插件"
fi
echo "🎉 customize.sh 执行完毕"
