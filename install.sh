#!/bin/bash
# Linux Live Kit → /dev/sda（BIOS/MBR，4G Swap + 根分区 ext4）
# 只删 guest，保留 linux；vmlinuz 从 /run 等处查找；initrd 自己建
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
    echo ">>> 请以 root 运行：sudo bash $0"
    exit 1
fi

DISK=/dev/sda
SWAP_SIZE="4G"
ROOT_PART="${DISK}2"
SWAP_PART="${DISK}1"
TARGET=/mnt/target

KVER=$(uname -r)
echo ">>> 运行内核：$KVER"

# 检查当前 /lib/modules
if [ ! -d "/lib/modules/$KVER" ]; then
    echo ">>> ERROR: /lib/modules/$KVER 不存在，无法继续"
    exit 1
fi

# ========= 0. 查找 vmlinuz（/run 也在搜索范围） =========
echo ">>> [0/9] 查找 vmlinuz..."
VMLINUZ=""

# 优先匹配 $(uname -r)
for d in /boot /run /mnt /live /media; do
    [ -d "$d" ] || continue
    f=$(find "$d" -maxdepth 8 -type f \
        \( -name "vmlinuz-${KVER}" -o -name "vmlinuz-${KVER}*" \) \
        2>/dev/null | head -1)
    if [ -n "$f" ]; then
        VMLINUZ="$f"
        break
    fi
done

# 退而求其次：任意 vmlinuz，检查 /lib/modules 对应版本
if [ -z "$VMLINUZ" ]; then
    echo ">>> 未找到版本匹配的 vmlinuz，尝试任意 vmlinuz..."
    for d in /boot /run /mnt /live /media; do
        [ -d "$d" ] || continue
        for f in $(find "$d" -maxdepth 8 -type f -name "vmlinuz*" -size +2M 2>/dev/null); do
            ver=$(file -b "$f" 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+[a-zA-Z0-9._+-]*' | head -1 || true)
            if [ -n "$ver" ] && [ -d "/lib/modules/$ver" ]; then
                VMLINUZ="$f"
                KVER="$ver"
                echo ">>> 调整 KVER 为 $KVER（匹配 vmlinuz）"
                break 2
            fi
        done
    done
fi

if [ -z "$VMLINUZ" ]; then
    echo ">>> ERROR: 找不到 vmlinuz"
    echo ">>> 手动指定：VMLINUZ=/run/xxx/vmlinuz bash $0"
    exit 1
fi

echo ">>> vmlinuz: $VMLINUZ"
echo ">>> 内核版本：$KVER"
[ -d "/lib/modules/$KVER" ] || { echo ">>> ERROR: /lib/modules/$KVER 不存在"; exit 1; }

# ========= 安全警告 =========
echo "============================================================"
echo ">>> 警告：将完全清除 $DISK！"
echo ">>> Swap: $SWAP_PART (${SWAP_SIZE}), Root: $ROOT_PART (ext4)"
echo ">>> 5 秒后自动开始，Ctrl+C 取消"
echo "============================================================"
sleep 5

# ========= 1. 分区 =========
echo ">>> [1/9] 分区..."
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

# ========= 2. 格式化 =========
echo ">>> [2/9] 格式化..."
mkswap "$SWAP_PART"
mkfs.ext4 -F "$ROOT_PART"
swapon "$SWAP_PART"

# ========= 3. 挂载 =========
echo ">>> [3/9] 挂载..."
mkdir -p "$TARGET"
mount "$ROOT_PART" "$TARGET"

# ========= 4. rsync =========
echo ">>> [4/9] 拷贝系统..."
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
  --exclude=/boot/vmlinuz* \
  --exclude=/boot/initrd* \
  --exclude=/initrd* \
  / "$TARGET/"

mkdir -p "$TARGET"/{dev,proc,sys,run,tmp,mnt,media,boot}
ln -sf /proc/mounts "$TARGET/etc/mtab"

# ========= 5. 复制 vmlinuz =========
echo ">>> [5/9] 复制内核镜像..."
cp -v "$VMLINUZ" "$TARGET/boot/vmlinuz-$KVER"
chmod 644 "$TARGET/boot/vmlinuz-$KVER"

[ -d "$TARGET/lib/modules/$KVER" ] || { echo ">>> ERROR: 目标无 /lib/modules/$KVER"; exit 1; }

# ========= 6. fstab =========
echo ">>> [6/9] 写 fstab..."
ROOT_UUID=$(blkid -s UUID -o value "$ROOT_PART")
SWAP_UUID=$(blkid -s UUID -o value "$SWAP_PART")
if [ -z "$ROOT_UUID" ] || [ -z "$SWAP_UUID" ]; then
    echo ">>> ERROR: 无法获取 UUID"
    exit 1
fi

cat > "$TARGET/etc/fstab" <<EOF
UUID=$ROOT_UUID  /      ext4  defaults,noatime  0 1
UUID=$SWAP_UUID  none   swap  sw                0 0
EOF

# ========= 7. chroot 挂载 =========
echo ">>> [7/9] chroot 挂载..."
for d in dev dev/pts proc sys run; do
    mkdir -p "$TARGET/$d"
    mount --bind "/$d" "$TARGET/$d"
done

# 把 KVER 传给 chroot（通过文件，避免 heredoc 展开问题）
echo "$KVER" > "$TARGET/tmp/.kver-for-install"

# ========= 8. chroot 配置 =========
echo ">>> [8/9] chroot 配置..."
chroot "$TARGET" /bin/bash -s <<'CHROOT_EOF'
set -euo pipefail

KVER=$(cat /tmp/.kver-for-install)
echo ">>> chroot KVER=$KVER"

# ---------- 8.1 删 guest 用户（保留 linux） ----------
if id guest >/dev/null 2>&1; then
    if ! userdel -r guest 2>/dev/null; then
        # chroot 里 /proc 绑的是宿主机 /proc，guest 可能被判定为运行中
        userdel -f guest 2>/dev/null || true
        rm -rf /home/guest
        sed -i '/^guest:/d' /etc/passwd
        sed -i '/^guest:/d' /etc/shadow
        sed -i '/^guest:/d' /etc/group
        sed -i '/^guest:/d' /etc/gshadow 2>/dev/null || true
    fi
    getent group guest >/dev/null 2>&1 && groupdel guest 2>/dev/null || true
    echo ">>> guest removed"
else
    echo ">>> guest not found, skip"
fi

# ---------- 8.2 确保 linux 有 sudo 权限 ----------
if id linux >/dev/null 2>&1; then
    if ! id linux 2>/dev/null | grep -qE '\((sudo|wheel|admin)\)'; then
        if getent group sudo >/dev/null 2>&1; then
            usermod -aG sudo linux
        elif getent group wheel >/dev/null 2>&1; then
            usermod -aG wheel linux
        fi
        echo ">>> linux added to sudo/wheel"
    else
        echo ">>> linux already has admin group"
    fi
else
    echo ">>> WARN: linux 用户不存在，目标系统可能没有可登录用户"
fi

# ---------- 8.3 清理 autologin ----------
rm -f /etc/systemd/system/getty@tty1.service.d/autologin.conf
rm -f /etc/systemd/system/getty@*.service.d/autologin.conf 2>/dev/null || true
rm -f /etc/systemd/system/serial-getty@*.service.d/autologin.conf 2>/dev/null || true
rm -f /etc/systemd/system/autologin@.service 2>/dev/null || true

# 兼容 inittab（部分 Live Kit 用 agetty --autologin guest）
if [ -f /etc/inittab ]; then
    sed -i -E 's/^(.*--autologin[[:space:]]+guest.*)$/#\1/' /etc/inittab || true
fi

# lightdm/gdm/sddm 里的 guest 自动登录
for f in /etc/lightdm/lightdm.conf /etc/lightdm/lightdm.conf.d/*.conf; do
    [ -f "$f" ] && sed -i '/^[[:space:]]*autologin-user[[:space:]]*=[[:space:]]*guest[[:space:]]*$/d' "$f" 2>/dev/null || true
done
echo ">>> autologin cleaned"

# ---------- 8.4 清理 sudoers 里的 guest ----------
if [ -f /etc/sudoers ]; then
    cp -a /etc/sudoers /etc/sudoers.bak.$$
    sed -i '/^[[:space:]]*guest[[:space:]]/d' /etc/sudoers
    if command -v visudo >/dev/null 2>&1; then
        if visudo -cf /etc/sudoers >/dev/null 2>&1; then
            rm -f /etc/sudoers.bak.$$
        else
            mv /etc/sudoers.bak.$$ /etc/sudoers
            echo ">>> sudoers check failed, restored"
        fi
    else
        rm -f /etc/sudoers.bak.$$
    fi
fi
if [ -d /etc/sudoers.d ]; then
    for f in /etc/sudoers.d/*; do
        [ -f "$f" ] || continue
        if grep -q '^[[:space:]]*guest[[:space:]]' "$f" 2>/dev/null; then
            sed -i '/^[[:space:]]*guest[[:space:]]/d' "$f"
            [ -s "$f" ] || rm -f "$f"
        fi
    done
fi
echo ">>> sudoers cleaned"

# ---------- 8.5 清理 initramfs-tools 里的 live hook ----------
# Linux Live Kit 可能往 /etc/initramfs-tools/scripts 注入 overlay/aufs/live 钩子
if [ -d /etc/initramfs-tools/scripts ]; then
    for hook in /etc/initramfs-tools/scripts/*/*; do
        [ -f "$hook" ] || continue
        if grep -qiE 'linux.?live|live.?kit|overlayfs|aufs|union' "$hook" 2>/dev/null; then
            echo ">>> disable live hook: $hook"
            mv "$hook" "${hook}.disabled" 2>/dev/null || true
        fi
    done
fi

# ---------- 8.6 生成 initramfs（自己建，不依赖 Live 的） ----------
if [ -f /etc/initramfs-tools/initramfs.conf ]; then
    sed -i 's/^COMPRESS=.*/COMPRESS=gzip/' /etc/initramfs-tools/initramfs.conf
    sed -i 's/^MODULES=.*/MODULES=most/' /etc/initramfs-tools/initramfs.conf
fi

update-initramfs -c -k "$KVER"
ls -lh /boot/vmlinuz-* /boot/initrd.img-* 2>/dev/null || true

# ---------- 8.7 清理 GRUB live 参数 ----------
if [ -f /etc/default/grub ]; then
    sed -i -E 's/(GRUB_CMDLINE_LINUX_DEFAULT="[^"]*)(overlay|toram|boot=live|live-media=[^ "]*|union=|unionfs)[^ "]*/\1/g' /etc/default/grub
    sed -i -E 's/GRUB_CMDLINE_LINUX_DEFAULT="[[:space:]]*"/GRUB_CMDLINE_LINUX_DEFAULT="quiet"/' /etc/default/grub
fi

# ---------- 8.8 安装 GRUB（BIOS/MBR） ----------
grub-install --target=i386-pc --recheck /dev/sda
grub-mkconfig -o /boot/grub/grub.cfg

rm -f /tmp/.kver-for-install
echo ">>> chroot done"
CHROOT_EOF

# ========= 9. 收尾 =========
echo ">>> [9/9] 收尾..."
swapoff "$SWAP_PART" 2>/dev/null || true
umount -R "$TARGET" 2>/dev/null || true

echo "============================================================"
echo ">>> 完成！系统在 $DISK"
echo ">>> Swap: $SWAP_PART (${SWAP_SIZE})"
echo ">>> Root: $ROOT_PART (ext4)"
echo ">>> 内核: $KVER"
echo ">>> guest 已删，linux 保留并加入 sudo/wheel"
echo ">>> 5 秒后重启"
echo "============================================================"
sleep 5
reboot
