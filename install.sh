#!/bin/bash
# Linux Live Kit -> /dev/sda (BIOS/MBR, 4G Swap + root ext4)
# Search entire filesystem for vmlinuz; remove guest, keep linux; build initrd
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
    echo ">>> Please run as root: sudo bash $0"
    exit 1
fi

DISK=/dev/sda
SWAP_SIZE="4G"
ROOT_PART="${DISK}2"
SWAP_PART="${DISK}1"
TARGET=/mnt/target

ORIG_KVER=$(uname -r)
KVER="${KVER:-$ORIG_KVER}"
echo ">>> Running kernel: $ORIG_KVER"

# Check current /lib/modules
if [ ! -d "/lib/modules/$ORIG_KVER" ]; then
    echo ">>> ERROR: /lib/modules/$ORIG_KVER not found, cannot continue"
    exit 1
fi

# ========= 0. Search entire filesystem for vmlinuz =========
VMLINUZ="${VMLINUZ:-}"

get_kernel_ver() {
    local f="$1"
    local real_f ver=""
    real_f=$(readlink -f "$f" 2>/dev/null || echo "$f")
    [ -f "$real_f" ] || return 1

    local sz
    sz=$(stat -Lc%s "$real_f" 2>/dev/null || wc -c < "$real_f" 2>/dev/null || echo 0)
    sz=${sz//[^0-9]/}
    [ -n "$sz" ] && [ "$sz" -ge 1048576 ] || return 1

    # 1) Extract from filename
    ver=$(basename "$f" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+[a-zA-Z0-9._+-]*' | head -1 || true)

    # 2) Extract from file command output
    if [ -z "$ver" ] && command -v file >/dev/null 2>&1; then
        ver=$(file -b "$real_f" 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+[a-zA-Z0-9._+-]*' | head -1 || true)
    fi

    # 3) Extract from strings ("Linux version x.y.z...")
    if [ -z "$ver" ] && command -v strings >/dev/null 2>&1; then
        ver=$(strings -a "$real_f" 2>/dev/null \
            | grep -m1 -E 'Linux version [0-9]+\.[0-9]+\.[0-9]+' \
            | awk '{print $3}' \
            | grep -oE '^[0-9]+\.[0-9]+\.[0-9]+[a-zA-Z0-9._+-]*' || true)
    fi

    echo "${ver:-unknown}"
}

if [ -z "$VMLINUZ" ]; then
    echo ">>> [0/9] Searching entire filesystem for vmlinuz..."

    CANDIDATES=()
    while IFS= read -r f; do
        [ -n "$f" ] && CANDIDATES+=("$f")
    done < <(
        find / \
            \( -path /proc -o -path /sys -o -path /dev -o -path "$TARGET" -o -path /mnt/target -o -path /lost+found \) -prune -o \
            \( -type f -o -type l \) \( -iname "vmlinuz*" -o -iname "bzImage*" -o -iname "kernel.img*" \) -print 2>/dev/null || true
    )

    BEST_MATCH=""
    BEST_VER=""
    FALLBACK_MATCH=""
    FALLBACK_VER=""

    for f in "${CANDIDATES[@]}"; do
        [ -e "$f" ] || continue
        real_f=$(readlink -f "$f" 2>/dev/null || echo "$f")
        sz=$(stat -Lc%s "$real_f" 2>/dev/null || wc -c < "$real_f" 2>/dev/null || echo 0)
        sz=${sz//[^0-9]/}
        [ -n "$sz" ] && [ "$sz" -ge 1048576 ] || continue

        ver=$(get_kernel_ver "$f" 2>/dev/null || echo "unknown")

        # Priority 1: matches running kernel
        if [ "$ver" = "$ORIG_KVER" ] || [[ "$(basename "$f")" == "vmlinuz-${ORIG_KVER}"* ]]; then
            if [ -d "/lib/modules/$ORIG_KVER" ]; then
                BEST_MATCH="$f"
                BEST_VER="$ORIG_KVER"
                break
            fi
        fi

        # Priority 2: extracted version has corresponding /lib/modules
        if [ "$ver" != "unknown" ] && [ -n "$ver" ] && [ -d "/lib/modules/$ver" ]; then
            if [ -z "$BEST_MATCH" ]; then
                BEST_MATCH="$f"
                BEST_VER="$ver"
            fi
            continue
        fi

        # Priority 3: fallback candidate
        if [ -z "$FALLBACK_MATCH" ]; then
            FALLBACK_MATCH="$f"
            FALLBACK_VER="$ver"
        fi
    done

    # If nothing found on mounted root, try ro-mounting other non-target block devices
    if [ -z "$BEST_MATCH" ] && [ -z "$FALLBACK_MATCH" ]; then
        echo ">>> Not found on root fs, scanning other block devices (excluding $DISK)..."
        mkdir -p /run/vmlinuz_search
        while read -r dev fstype; do
            [ -n "$dev" ] || continue
            case "$dev" in
                "$DISK"|"$DISK"*|/dev/loop*|/dev/ram*) continue ;;
            esac

            mnt="/run/vmlinuz_search/$(basename "$dev")"
            mkdir -p "$mnt"
            if mount -o ro "$dev" "$mnt" 2>/dev/null; then
                while IFS= read -r f; do
                    [ -e "$f" ] || continue
                    real_f=$(readlink -f "$f" 2>/dev/null || echo "$f")
                    sz=$(stat -Lc%s "$real_f" 2>/dev/null || wc -c < "$real_f" 2>/dev/null || echo 0)
                    sz=${sz//[^0-9]/}
                    [ -n "$sz" ] && [ "$sz" -ge 1048576 ] || continue
                    ver=$(get_kernel_ver "$f" 2>/dev/null || echo "unknown")

                    if [ "$ver" = "$ORIG_KVER" ] || [[ "$(basename "$f")" == "vmlinuz-${ORIG_KVER}"* ]]; then
                        BEST_MATCH="$f"; BEST_VER="$ORIG_KVER"; break
                    elif [ "$ver" != "unknown" ] && [ -n "$ver" ] && [ -d "/lib/modules/$ver" ]; then
                        BEST_MATCH="$f"; BEST_VER="$ver"; break
                    elif [ -z "$FALLBACK_MATCH" ]; then
                        FALLBACK_MATCH="$f"; FALLBACK_VER="$ver"
                    fi
                done < <(
                    find "$mnt" -maxdepth 6 \( -type f -o -type l \) \
                        \( -iname "vmlinuz*" -o -iname "bzImage*" -o -iname "kernel.img*" \) \
                        -print 2>/dev/null || true
                )
                if [ -z "$BEST_MATCH" ] && [ -z "$FALLBACK_MATCH" ]; then
                    umount "$mnt" 2>/dev/null || true
                fi
                [ -n "$BEST_MATCH" ] && break
            fi
        done < <(lsblk -pnro NAME,FSTYPE 2>/dev/null | awk '$2 ~ /^(ext[234]|xfs|btrfs|vfat|iso9660|f2fs)$/ {print $1, $2}' || true)
    fi

    if [ -z "$BEST_MATCH" ] && [ -n "$FALLBACK_MATCH" ]; then
        echo ">>> WARN: No exact match with /lib/modules, using fallback: $FALLBACK_MATCH"
        BEST_MATCH="$FALLBACK_MATCH"
        if [ "$FALLBACK_VER" != "unknown" ] && [ -n "$FALLBACK_VER" ]; then
            BEST_VER="$FALLBACK_VER"
        else
            BEST_VER="$ORIG_KVER"
        fi
    fi

    if [ -z "$BEST_MATCH" ]; then
        echo ">>> ERROR: vmlinuz not found anywhere"
        echo ">>> Specify manually: VMLINUZ=/path/to/vmlinuz bash $0"
        exit 1
    fi

    VMLINUZ="$BEST_MATCH"
    KVER="$BEST_VER"

    # If found on temporary ro mount, copy locally and unmount
    if [[ "$VMLINUZ" == /run/vmlinuz_search/* ]]; then
        cp -Lf "$VMLINUZ" /run/vmlinuz-local
        VMLINUZ=/run/vmlinuz-local
        umount -R /run/vmlinuz_search 2>/dev/null || true
        rm -rf /run/vmlinuz_search 2>/dev/null || true
    fi
else
    if [ ! -e "$VMLINUZ" ]; then
        echo ">>> ERROR: Specified VMLINUZ does not exist: $VMLINUZ"
        exit 1
    fi
    ver=$(get_kernel_ver "$VMLINUZ" 2>/dev/null || echo "unknown")
    if [ "$ver" != "unknown" ] && [ -d "/lib/modules/$ver" ]; then
        KVER="$ver"
    fi
fi

echo ">>> vmlinuz: $VMLINUZ"
echo ">>> Kernel version: $KVER"
[ -d "/lib/modules/$KVER" ] || { echo ">>> ERROR: /lib/modules/$KVER not found"; exit 1; }

# ========= Safety warning =========
echo "============================================================"
echo ">>> WARNING: Will completely wipe $DISK!"
echo ">>> Swap: $SWAP_PART (${SWAP_SIZE}), Root: $ROOT_PART (ext4)"
echo ">>> Starting in 5 seconds, Ctrl+C to cancel"
echo "============================================================"
sleep 5

# ========= 1. Partition =========
echo ">>> [1/9] Partitioning..."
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

# ========= 2. Format =========
echo ">>> [2/9] Formatting..."
mkswap "$SWAP_PART"
mkfs.ext4 -F "$ROOT_PART"
swapon "$SWAP_PART"

# ========= 3. Mount =========
echo ">>> [3/9] Mounting..."
mkdir -p "$TARGET"
mount "$ROOT_PART" "$TARGET"

# ========= 4. rsync =========
echo ">>> [4/9] Copying system..."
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

# ========= 5. Copy vmlinuz =========
echo ">>> [5/9] Copying kernel image..."
cp -v "$VMLINUZ" "$TARGET/boot/vmlinuz-$KVER"
chmod 644 "$TARGET/boot/vmlinuz-$KVER"

[ -d "$TARGET/lib/modules/$KVER" ] || { echo ">>> ERROR: Target missing /lib/modules/$KVER"; exit 1; }

# ========= 6. fstab =========
echo ">>> [6/9] Writing fstab..."
ROOT_UUID=$(blkid -s UUID -o value "$ROOT_PART")
SWAP_UUID=$(blkid -s UUID -o value "$SWAP_PART")
if [ -z "$ROOT_UUID" ] || [ -z "$SWAP_UUID" ]; then
    echo ">>> ERROR: Cannot get UUID"
    exit 1
fi

cat > "$TARGET/etc/fstab" <<EOF
UUID=$ROOT_UUID  /      ext4  defaults,noatime  0 1
UUID=$SWAP_UUID  none   swap  sw                0 0
EOF

# ========= 7. chroot mounts =========
echo ">>> [7/9] Mounting for chroot..."
for d in dev dev/pts proc sys run; do
    mkdir -p "$TARGET/$d"
    mount --bind "/$d" "$TARGET/$d"
done

echo "$KVER" > "$TARGET/tmp/.kver-for-install"

# ========= 8. chroot config =========
echo ">>> [8/9] Configuring in chroot..."
chroot "$TARGET" /bin/bash -s <<'CHROOT_EOF'
set -euo pipefail

KVER=$(cat /tmp/.kver-for-install)
echo ">>> chroot KVER=$KVER"

# 8.1 Remove guest user, keep linux
if id guest >/dev/null 2>&1; then
    if ! userdel -r guest 2>/dev/null; then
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

# 8.2 Ensure linux has sudo privileges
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
    echo ">>> WARN: linux user does not exist"
fi

# 8.3 Clean autologin
rm -f /etc/systemd/system/getty@tty1.service.d/autologin.conf
rm -f /etc/systemd/system/getty@*.service.d/autologin.conf 2>/dev/null || true
rm -f /etc/systemd/system/serial-getty@*.service.d/autologin.conf 2>/dev/null || true
rm -f /etc/systemd/system/autologin@.service 2>/dev/null || true

if [ -f /etc/inittab ]; then
    sed -i -E 's/^(.*--autologin[[:space:]]+guest.*)$/#\1/' /etc/inittab || true
fi

for f in /etc/lightdm/lightdm.conf /etc/lightdm/lightdm.conf.d/*.conf; do
    [ -f "$f" ] && sed -i '/^[[:space:]]*autologin-user[[:space:]]*=[[:space:]]*guest[[:space:]]*$/d' "$f" 2>/dev/null || true
done
echo ">>> autologin cleaned"

# 8.4 Clean guest from sudoers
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

# 8.5 Disable live initramfs hooks
if [ -d /etc/initramfs-tools/scripts ]; then
    for hook in /etc/initramfs-tools/scripts/*/*; do
        [ -f "$hook" ] || continue
        if grep -qiE 'linux.?live|live.?kit|overlayfs|aufs|union' "$hook" 2>/dev/null; then
            echo ">>> disable live hook: $hook"
            mv "$hook" "${hook}.disabled" 2>/dev/null || true
        fi
    done
fi

# 8.6 Build initramfs
if [ -f /etc/initramfs-tools/initramfs.conf ]; then
    sed -i 's/^COMPRESS=.*/COMPRESS=gzip/' /etc/initramfs-tools/initramfs.conf
    sed -i 's/^MODULES=.*/MODULES=most/' /etc/initramfs-tools/initramfs.conf
fi

update-initramfs -c -k "$KVER"
ls -lh /boot/vmlinuz-* /boot/initrd.img-* 2>/dev/null || true

# 8.7 Clean GRUB live params
if [ -f /etc/default/grub ]; then
    sed -i -E 's/(GRUB_CMDLINE_LINUX_DEFAULT="[^"]*)(overlay|toram|boot=live|live-media=[^ "]*|union=|unionfs)[^ "]*/\1/g' /etc/default/grub
    sed -i -E 's/GRUB_CMDLINE_LINUX_DEFAULT="[[:space:]]*"/GRUB_CMDLINE_LINUX_DEFAULT="quiet"/' /etc/default/grub
fi

# 8.8 Install GRUB (BIOS/MBR)
grub-install --target=i386-pc --recheck /dev/sda
grub-mkconfig -o /boot/grub/grub.cfg

rm -f /tmp/.kver-for-install
echo ">>> chroot done"
CHROOT_EOF

# ========= 9. Finish =========
echo ">>> [9/9] Finishing..."
swapoff "$SWAP_PART" 2>/dev/null || true
umount -R "$TARGET" 2>/dev/null || true

echo "============================================================"
echo ">>> Done! System installed on $DISK"
echo ">>> Swap: $SWAP_PART (${SWAP_SIZE})"
echo ">>> Root: $ROOT_PART (ext4)"
echo ">>> Kernel: $KVER"
echo ">>> guest removed, linux kept with sudo/wheel"
echo ">>> Rebooting in 5 seconds"
echo "============================================================"
sleep 5
reboot
