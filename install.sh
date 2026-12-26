#!/bin/bash
# 纯自动：将当前 Live 系统克隆到 /dev/sda（BIOS/MBR，4G Swap + 根分区）
# 需以 root 运行（sudo bash 本脚本）
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
    echo ">>> 请以 root 运行：sudo bash $0"
    exit 1
fi

# ========= 可调参数 =========
DISK=/dev/sda
SWAP_SIZE="4G"
ROOT_PART="${DISK}2"
SWAP_PART="${DISK}1"
TARGET=/mnt/target

# ========= 安全警告 =========
echo "============================================================"
echo ">>> 警告：将完全清除 $DISK 上的所有数据！"
echo ">>> 目标布局：$SWAP_PART (Swap ${SWAP_SIZE}) + $ROOT_PART (根分区 ext4)"
echo ">>> 5 秒后自动开始，按 Ctrl+C 取消..."
echo "============================================================"
sleep 5

# ========= 1. 分区（MBR + 4G Swap + 剩余空间根分区） =========
echo ">>> [1/8] 分区 $DISK ..."
umount -R "$TARGET" 2>/dev/null || true
swapoff "$SWAP_PART" 2>/dev/null || true

fdisk "$DISK" <<EOF
o
n
p
1

+${SWAP_SIZE}
t
1
82
n
p
2


a
2
w
EOF

partprobe "$DISK" 2>/dev/null || true
sleep 2
fdisk -l "$DISK"

# ========= 2. 格式化 =========
echo ">>> [2/8] 格式化分区..."
mkswap "$SWAP_PART"
mkfs.ext4 -F "$ROOT_PART"
swapon "$SWAP_PART"

# ========= 3. 挂载根分区 =========
echo ">>> [3/8] 挂载根分区..."
mkdir -p "$TARGET"
mount "$ROOT_PART" "$TARGET"

# ========= 4. rsync 拷贝系统 =========
echo ">>> [4/8] 拷贝系统文件（可能需要几分钟）..."
rsync -aAXH --numeric-ids \
  --exclude=/dev/* \
  --exclude=/proc/* \
  --exclude=/sys/* \
  --exclude=/tmp/* \
  --exclude=/run/* \
  --exclude=/mnt/* \
  --exclude=/media/* \
  --exclude=/lost+found \
  --exclude=/etc/mtab \
  --exclude=/var/cache/apt/* \
  --exclude=/var/cache/dnf/* \
  / "$TARGET/"

mkdir -p "$TARGET"/{dev,proc,sys,run,tmp,mnt,media,boot}
ln -sf /proc/mounts "$TARGET/etc/mtab"

# ========= 5. 写入 fstab =========
echo ">>> [5/8] 写入 fstab..."
ROOT_UUID=$(blkid -s UUID -o value "$ROOT_PART")
SWAP_UUID=$(blkid -s UUID -o value "$SWAP_PART")

if [ -z "$ROOT_UUID" ] || [ -z "$SWAP_UUID" ]; then
    echo ">>> ERROR: 无法获取分区 UUID"
    exit 1
fi

cat > "$TARGET/etc/fstab" <<EOF
# <file system> <mount point> <type> <options> <dump> <pass>
UUID=$ROOT_UUID  /      ext4  defaults,noatime  0 1
UUID=$SWAP_UUID  none   swap  sw                0 0
EOF
cat "$TARGET/etc/fstab"

# ========= 6. 挂载 chroot 环境 =========
echo ">>> [6/8] 准备 chroot 环境..."
for d in dev dev/pts proc sys run; do
    mkdir -p "$TARGET/$d"
    mount --bind "/$d" "$TARGET/$d"
done

# ========= 7. chroot 内部配置 =========
echo ">>> [7/8] chroot 中删除 guest、生成 initramfs、安装 GRUB..."

chroot "$TARGET" /bin/bash -s <<'CHROOT_EOF'
set -euo pipefail

# ---------- 7.1 删除 guest 用户（Live 系统自动登录用） ----------
# 注意：chroot 中 /proc 绑定的是宿主机 /proc，guest 可能正在运行，
# 因此 userdel 可能因进程检查失败，需要 -f 或手动清理数据库。
if id guest >/dev/null 2>&1; then
    if ! userdel -r guest 2>/dev/null; then
        # 强制删除（忽略进程检查）
        userdel -f guest 2>/dev/null || true
        rm -rf /home/guest
        # 手动清理用户/组数据库，防止残留
        sed -i '/^guest:/d' /etc/passwd
        sed -i '/^guest:/d' /etc/shadow
        sed -i '/^guest:/d' /etc/group
        sed -i '/^guest:/d' /etc/gshadow 2>/dev/null || true
    fi
    # 确保 guest 组也被删除
    getent group guest >/dev/null 2>&1 && groupdel guest 2>/dev/null || true
    echo ">>> guest user removed."
else
    echo ">>> guest user not found, skip."
fi

# ---------- 7.2 清理 autologin 配置 ----------
# 删除所有 getty 的 autologin drop-in（tty1、串口等）
rm -f /etc/systemd/system/getty@tty1.service.d/autologin.conf
rm -f /etc/systemd/system/getty@*.service.d/autologin.conf 2>/dev/null || true
rm -f /etc/systemd/system/serial-getty@*.service.d/autologin.conf 2>/dev/null || true
rm -f /etc/systemd/system/autologin@.service 2>/dev/null || true

# 如果 lightdm/gdm 配置了 guest 自动登录，也一并清理
if [ -f /etc/lightdm/lightdm.conf ]; then
    sed -i '/^[[:space:]]*autologin-user[[:space:]]*=[[:space:]]*guest[[:space:]]*$/d' /etc/lightdm/lightdm.conf || true
fi
echo ">>> autologin config cleaned."

# ---------- 7.3 清理 sudoers 中的 guest ----------
if [ -f /etc/sudoers ]; then
    cp -a /etc/sudoers /etc/sudoers.bak.$$
    sed -i '/^[[:space:]]*guest[[:space:]]/d' /etc/sudoers
    if command -v visudo >/dev/null 2>&1; then
        if visudo -cf /etc/sudoers >/dev/null 2>&1; then
            rm -f /etc/sudoers.bak.$$
            echo ">>> sudoers cleaned."
        else
            mv /etc/sudoers.bak.$$ /etc/sudoers
            echo ">>> sudoers check failed, restored."
        fi
    else
        rm -f /etc/sudoers.bak.$$
        echo ">>> visudo not found, sudoers edited without check."
    fi
fi

# 清理 /etc/sudoers.d/ 下含 guest 的行/文件
if [ -d /etc/sudoers.d ]; then
    for f in /etc/sudoers.d/*; do
        [ -f "$f" ] || continue
        if grep -q '^[[:space:]]*guest[[:space:]]' "$f" 2>/dev/null; then
            sed -i '/^[[:space:]]*guest[[:space:]]/d' "$f"
            [ -s "$f" ] || rm -f "$f"
        fi
    done
    echo ">>> sudoers.d cleaned."
fi

# ---------- 7.4 生成 initramfs（gzip，最稳妥） ----------
# 强制 gzip，所有内核都支持 CONFIG_RD_GZIP=y，避免 zstd 等格式不兼容
if [ -f /etc/initramfs-tools/initramfs.conf ]; then
    sed -i 's/^COMPRESS=.*/COMPRESS=gzip/' /etc/initramfs-tools/initramfs.conf
    sed -i 's/^MODULES=.*/MODULES=most/' /etc/initramfs-tools/initramfs.conf
fi

# 遍历 /boot 下所有内核，逐个生成 initramfs（跳过无 modules 的内核）
for vmlinuz in /boot/vmlinuz-*; do
    [ -e "$vmlinuz" ] || continue
    ver=${vmlinuz#/boot/vmlinuz-}
    if [ -d "/lib/modules/$ver" ]; then
        echo ">>> update-initramfs for $ver"
        update-initramfs -c -k "$ver" || update-initramfs -u -k "$ver" || {
            echo ">>> WARN: initramfs failed for $ver, retry with gzip"
            sed -i 's/^COMPRESS=.*/COMPRESS=gzip/' /etc/initramfs-tools/initramfs.conf
            update-initramfs -c -k "$ver"
        }
    else
        echo ">>> skip $ver (no /lib/modules/$ver)"
    fi
done

ls -lh /boot/vmlinuz-* /boot/initrd.img-* 2>/dev/null || true

# ---------- 7.5 清理 GRUB 命令行中的 live 参数 ----------
if [ -f /etc/default/grub ]; then
    sed -i -E 's/(GRUB_CMDLINE_LINUX_DEFAULT="[^"]*)(overlay|toram|boot=live|live-media=[^ "]*)([^"]*)"/\1\3"/g' /etc/default/grub
    sed -i -E 's/GRUB_CMDLINE_LINUX_DEFAULT="[[:space:]]*"/GRUB_CMDLINE_LINUX_DEFAULT="quiet"/' /etc/default/grub
fi

# ---------- 7.6 安装 GRUB 到 MBR（BIOS 模式） ----------
grub-install --target=i386-pc --recheck /dev/sda
grub-mkconfig -o /boot/grub/grub.cfg

echo ">>> chroot configuration done."
CHROOT_EOF

# ========= 8. 收尾 =========
echo ">>> [8/8] 清理并准备重启..."
swapoff "$SWAP_PART" 2>/dev/null || true
umount -R "$TARGET" 2>/dev/null || true

echo ""
echo "============================================================"
echo ">>> 安装完成！"
echo ">>> 系统已克隆到 $DISK，Swap 位于 $SWAP_PART (${SWAP_SIZE})"
echo ">>> guest 用户、autologin、sudoers 均已清理"
echo ">>> 5 秒后自动重启..."
echo "============================================================"
sleep 5
reboot
