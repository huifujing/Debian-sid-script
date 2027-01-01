#!/bin/bash
set -Eeuo pipefail
export LC_ALL=C
main(){
umask 077
err(){ echo "Error: $*" >&2; exit 1; }
mode=install
if (( $# )); then
 [[ $# == 1 && ( $1 == --check || $1 == --recover ) ]] || err 'Usage: bash dd-sid-ipv6.sh [--check|--recover]'
 mode=${1#--}
fi
[[ $EUID == 0 ]] || err 'Root required'
for c in ip lsblk findmnt curl gzip cpio sha256sum grub-reboot grub-script-check grub-mkrelpath grub-editenv reboot cmp; do
 command -v "$c" >/dev/null || err "Missing command: $c"
done
cfg=/boot/grub/grub.cfg
[[ -s $cfg && ! -e /etc/default/grub.d/zz-debi.cfg ]] || err 'Check GRUB and remove obsolete installer overrides first'
grep -q 'source .*custom.cfg' "$cfg" && grep -q next_entry "$cfg" || err 'GRUB requires custom.cfg and one-shot boot support'
custom=/boot/grub/custom.cfg
dir=/boot/sid-once
recover_previous(){
 local state backup present=no
 state=$(grub-editenv - list)
 if grep -E '^next_entry=.' <<<"$state" | grep -vx 'next_entry=sid-once' >/dev/null; then
  err 'Another one-shot boot is pending. No changes made.'
 fi
 if [[ -e $custom || -L $custom || -e $dir || -L $dir ]]; then
  present=yes
 [[ ! -L $dir/linux && ! -L $dir/initrd.gz && -f $custom && ! -L $custom && -d $dir && ! -L $dir && -f $dir/linux && -f $dir/initrd.gz ]] || err 'Incomplete installer files. Inspect /boot manually'
 [[ $(wc -l <"$custom") == 5 ]] &&
 grep -Fxq "menuentry 'Debian sid installer' --id sid-once {" "$custom" &&
 grep -Eq '^    search --no-floppy --fs-uuid --set=root [a-fA-F0-9-]+$' "$custom" &&
 grep -Eq '^    linux (/boot)?/sid-once/linux auto=true priority=critical interface=auto BOOTIF=01-[a-f0-9-]+$' "$custom" &&
 grep -Eq '^    initrd (/boot)?/sid-once/initrd.gz$' "$custom" &&
 grep -Fxq '}' "$custom" || err 'Unrecognized custom.cfg. Leaving files untouched'
 fi
 if grep -qx 'next_entry=sid-once' <<<"$state"; then
  grub-editenv - unset next_entry
  state=$(grub-editenv - list)
  if grep -q '^next_entry=.' <<<"$state"; then err 'Could not clear the previous boot entry'; fi
  echo 'Cleared previous sid-once boot request.'
 fi
 if [[ $present == no ]]; then return 0; fi
 backup=$(mktemp -d /boot/sid-backup.XXXXXX)
 mv "$custom" "$backup/"
 if ! mv "$dir" "$backup/"; then
  mv "$backup/custom.cfg" "$custom"
  err 'Backup failed. Installation stopped.'
 fi
 echo "Previous installer backed up to $backup"
}
if [[ $mode != check ]]; then
 recover_previous
 if [[ $mode == recover ]]; then echo 'Recovery complete. No reboot requested.'; exit 0; fi
fi
wait_for_apt(){
 local n file name busy
 for ((n=0;n<120;n++)); do
  busy=no
  for file in /proc/[0-9]*/comm; do
   read -r name 2>/dev/null <"$file" || continue
   case "$name" in apt|apt-get|dpkg|dpkg-deb) busy=yes; break;; esac
  done
  [[ $busy == yes ]] || return 0
  if (( n % 6 == 0 )); then echo "Waiting for $name to finish..."; fi
  sleep 5
 done
 err 'Package manager still busy after 10 minutes. No reboot requested.'
}
[[ ! -e $custom && ! -L $custom ]] || err 'Refusing to overwrite custom.cfg'
env_before=$(grub-editenv - list)
if grep -q '^next_entry=.' <<<"$env_before"; then err 'Pending one-shot boot detected'; fi
case $(uname -m) in x86_64) architecture=amd64;; aarch64) architecture=arm64;; *) err 'Supported architectures: amd64/arm64';; esac
root=$(findmnt -no SOURCE /)
[[ $(lsblk -dno TYPE "$root") == part ]] || err 'Root must be a direct partition'
disk=/dev/$(lsblk -dno PKNAME "$root")
[[ $disk =~ ^/dev/(sd[a-z]+|vd[a-z]+|xvd[a-z]+|nvme[0-9]+n[0-9]+)$ ]] || err 'Unsupported root disk'
[[ $root =~ ^${disk}p?[0-9]+$ ]] || err 'Unexpected root partition name'
root_uuid=$(findmnt -no UUID /)
[[ $root_uuid =~ ^[a-fA-F0-9-]+$ ]] || err 'Missing root UUID'
swap_disk= swap_uuid=
inventory=$(lsblk -dnpo NAME,TYPE)
found=no
while read -r dev kind; do
 [[ $kind == disk ]] || continue
 if [[ $dev == "$disk" ]]; then found=yes; continue; fi
 if [[ $(lsblk -dno FSTYPE "$dev") == iso9660 ]]; then
  echo "Ignoring ISO media: $dev"
  continue
 fi
 [[ -z $swap_disk && $dev =~ ^/dev/sd[a-z]+$ ]] || err "Unexpected disk: $dev"
 layout=$(lsblk -nrpo NAME,TYPE,FSTYPE "$dev")
 [[ $(awk 'END{print NR}' <<<"$layout") == 2 &&
    $(awk 'NR==1{print NF,$1,$2}' <<<"$layout") == "2 $dev disk" &&
    $(awk 'NR==2{print $1,$2,$3}' <<<"$layout") == "${dev}1 part swap" ]] ||
  err "Extra disk is not a single swap partition: $dev"
 swap_disk=$dev
 swap_uuid=$(lsblk -dno UUID "${dev}1")
 [[ $swap_uuid =~ ^[a-fA-F0-9-]{36}$ && -e /sys/class/block/${dev##*/}/device/delete ]] ||
  err "Cannot safely isolate swap disk: $dev"
 echo "Preserving swap disk $dev (installer only: temporarily detach; no automatic activation)"
done <<<"$inventory"
[[ $found == yes ]] || err 'Root disk not found'
echo "Root partition: $root | Installation disk: $disk"
[[ $(findmnt -no FSTYPE -T /boot) == ext4 ]] || err 'Required: ext4 /boot'
uuid=$(findmnt -no UUID -T /boot)
[[ $uuid =~ ^[a-fA-F0-9-]+$ ]] || err 'Missing boot UUID'
route_field(){ awk -v key="$1" '{for(i=1;i<NF;i++) if($i==key) print $(i+1)}'; }
r4=$(ip -4 route show default)
r6=$(ip -6 route show default)
iface=$(printf '%s\n' "$r4" "$r6" | route_field dev | sort -u)
[[ $iface =~ ^[a-zA-Z0-9_-]+$ && -e /sys/class/net/$iface/device ]] || err 'A single default interface with a device is required'
mac=$(cat "/sys/class/net/$iface/address")
[[ $mac =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]] || err 'Invalid MAC address'
v4=$(ip -o -4 addr show dev "$iface" scope global | awk '{print $4}')
global6=$(ip -o -6 addr show dev "$iface" scope global)
gw4=$(route_field via <<<"$r4")
[[ -n $v4 && -n $gw4 ]] || err 'Installation requires IPv4 and a gateway'
# Address fields come from iproute2. Reject multiple addresses or routes.
ipv4_number(){
 local part value=0
 [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
 for part in ${1//./ }; do
  (( 10#$part <= 255 )) || return 1
  value=$(( (value << 8) | 10#$part ))
 done
 echo "$value"
}
prefix=${v4##*/}
[[ $v4 == */* && $prefix =~ ^([0-9]|[12][0-9]|3[0-2])$ ]] || err 'Expected one IPv4 prefix'
addr=$(ipv4_number "${v4%/*}") || err 'Expected one IPv4 address'
gateway=$(ipv4_number "$gw4") || err 'Expected one IPv4 gateway'
(( gateway != addr && gateway > 0 && gateway < 0xe0000000 )) || err 'Invalid IPv4 gateway'
v6=
gw6=
ra_only=yes
if ! awk 'NF && $0 !~ /[[:space:]]proto ra([[:space:]]|$)/ {exit 1}' <<<"$r6"; then ra_only=no; fi
if [[ -n $global6 || -n $r6 ]]; then
 printf 'IPv6 addresses on %s:\n%s\nDefault routes:\n%s\n' "$iface" "${global6:-none}" "${r6:-none}"
 v6=$(awk '!/temporary|deprecated|tentative|dadfailed/ && NF && !seen[$4]++ {print $4}' <<<"$global6")
 if [[ -z $v6 ]]; then
  [[ $ra_only == yes && -n $r6 && -z $global6 ]] || err 'No stable IPv6 address. Check address flags and routing before installing.'
  echo 'RA only. No static IPv6 address will be written.'
 else
  while read -r addr6; do
   [[ $addr6 =~ ^[[:xdigit:]:]+/([0-9]|[1-9][0-9]|1[01][0-9]|12[0-8])$ ]] || err 'Unexpected IPv6 prefix'
  done <<<"$v6"
  gw6=$(route_field via <<<"$r6" | sort -u)
  if [[ $gw6 == *$'\n'* ]]; then
   selected=$(ip -6 route get 2606:4700:4700::1111 2>/dev/null) || err 'Cannot resolve preferred IPv6 route'
   via=$(route_field via <<<"$selected")
   [[ -n $via && $(route_field dev <<<"$selected") == "$iface" ]] && grep -Fxq "$via" <<<"$gw6" || err 'IPv6 route does not match default gateways'
   gw6=$via
  fi
  [[ $gw6 =~ ^[[:xdigit:]:]+$ && $gw6 == *:* ]] || err 'Global IPv6 present but no usable default gateway. Check ip -6 route show default.'
 fi
fi
bits=$(( (0xffffffff << (32-prefix)) & 0xffffffff ))
printf -v mask '%d.%d.%d.%d' "$((bits>>24))" "$((bits>>16&255))" "$((bits>>8&255))" "$((bits&255))"
special=0
if (( prefix >= 31 || ((addr ^ gateway) & bits) != 0 )); then special=1; fi
if [[ $special == 1 ]]; then
 echo "Routed IPv4: $v4 via $gw4 on $iface"
 ip -4 route get 1.1.1.1 from "${v4%/*}" | grep -F "via $gw4 dev $iface" >/dev/null || err 'Source route does not match default gateway'
fi
dns=$(awk '/^nameserver / && $2 ~ /^[0-9.]+$/ && $2 !~ /^127\./ {print $2;exit}' /etc/resolv.conf)
dns=${dns:-1.1.1.1}
echo "Debian sid | ERASE TARGET $disk | $iface $mac | $v4 via $gw4 | IPv6 ${v6:-RA} $gw6 | DNS $dns"
suite=sid
ntp=time.cloudflare.com
ssh_port=122
mirror_protocol=http
mirror_host=deb.debian.org
mirror_directory=/debian
mirror_proxy=
password_hash='$5$bvf6qpkFZ7KLOFrr$ztpdLRhznACEkZxaiBZvNY1QbDnOtWRqO5egLeTmnE8'
timezone=UTC
efi=false
[[ ! -d /sys/firmware/efi ]] || efi=true
esp=512
filesystem=ext4
kernel=linux-image-$architecture
apt_contrib=false apt_non_free=false apt_src=true apt_services='' non_free_firmware_available=true apt_non_free_firmware=true
upgrade=none force_efi_extra_removable=true kernel_params=''
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cd "$work"
save_preseed(){ cat >>preseed.cfg; }
save_preseed <<EOF
# Localization

d-i debian-installer/language string en
d-i debian-installer/country string US
d-i debian-installer/locale string en_US.UTF-8
d-i keyboard-configuration/xkb-keymap select us

# Network configuration
d-i netcfg/choose_interface select auto
d-i netcfg/disable_autoconfig boolean true
d-i netcfg/get_ipaddress string ${v4%/*}
d-i netcfg/get_netmask string $mask
d-i netcfg/get_gateway string $gw4
d-i netcfg/get_nameservers string $dns
d-i netcfg/confirm_static boolean true
d-i netcfg/get_hostname string debian
d-i netcfg/get_domain string
d-i netcfg/hostname string debian
d-i partman/early_command string sh /guard.sh || { sync; reboot -f; exit 1; }
d-i hw-detect/load_firmware boolean true

# Mirror settings

d-i mirror/country string manual
d-i mirror/protocol string $mirror_protocol
d-i mirror/$mirror_protocol/hostname string $mirror_host
d-i mirror/$mirror_protocol/directory string $mirror_directory
d-i mirror/$mirror_protocol/proxy string $mirror_proxy
d-i mirror/suite string $suite
d-i mirror/udeb/suite string stable

# Account setup

EOF

save_preseed << 'EOF'
d-i passwd/root-login boolean true
d-i passwd/make-user boolean false
EOF

echo "d-i passwd/root-password-crypted password $password_hash" | save_preseed

save_preseed << EOF

# Clock and time zone setup

d-i time/zone string $timezone
d-i clock-setup/utc boolean true
d-i clock-setup/ntp boolean true
d-i clock-setup/ntp-server string $ntp

# Partitioning

d-i partman-auto/method string regular
EOF
    echo "d-i partman-auto/disk string $disk" | save_preseed
save_preseed << 'EOF'
d-i partman-partitioning/choose_label string gpt
d-i partman-partitioning/default_label string gpt
EOF

echo "d-i partman/default_filesystem string $filesystem" | save_preseed

[ -z "$efi" ] && {
    efi=false
    [ -d /sys/firmware/efi ] && efi=true
}

save_preseed << 'EOF'
d-i partman-auto/expert_recipe string \
    naive :: \
EOF

if [ "$efi" = true ]; then
    save_preseed << EOF
        $esp $esp $esp free \\
EOF
    save_preseed << 'EOF'
            $iflabel{ gpt } \
            $reusemethod{ } \
            method{ efi } \
            format{ } \
        . \
EOF
else
    save_preseed << 'EOF'
        1 1 1 free \
            $iflabel{ gpt } \
            $reusemethod{ } \
            method{ biosgrub } \
        . \
EOF
fi

save_preseed << 'EOF'
        1075 1076 -1 $default_filesystem \
            method{ format } \
            format{ } \
            use_filesystem{ } \
            $default_filesystem{ } \
            mountpoint{ / } \
        .
EOF

if [ "$efi" = true ]; then
    echo 'd-i partman-efi/non_efi_system boolean true' | save_preseed
fi

save_preseed << EOF
d-i partman-auto/choose_recipe select naive
d-i partman-basicfilesystems/no_swap boolean false
d-i partman-partitioning/confirm_write_new_label boolean true
d-i partman/choose_partition select finish
d-i partman/confirm boolean true
d-i partman/confirm_nooverwrite boolean true
d-i partman-lvm/device_remove_lvm boolean true

# Base system installation

d-i base-installer/kernel/image string $kernel

# Apt setup

d-i apt-setup/contrib boolean $apt_contrib
d-i apt-setup/non-free boolean $apt_non_free
d-i apt-setup/enable-source-repositories boolean $apt_src
d-i apt-setup/services-select multiselect $apt_services
EOF

[ "$non_free_firmware_available" = true ] && \
    echo "d-i apt-setup/non-free-firmware boolean $apt_non_free_firmware" | save_preseed

save_preseed << 'EOF'

# Package selection

tasksel tasksel/first multiselect ssh-server
EOF

install="ca-certificates libpam-systemd wget curl screen cron zip unzip tar vnstat nftables dnsutils sudo"

[ -n "$install" ] && echo "d-i pkgsel/include string $install" | save_preseed
[ -n "$upgrade" ]  && echo "d-i pkgsel/upgrade select $upgrade"  | save_preseed

save_preseed << 'EOF'
popularity-contest popularity-contest/participate boolean false

# Boot loader installation

EOF

    echo "d-i grub-installer/bootdev string $disk" | save_preseed
[ "$force_efi_extra_removable" = true ] && \
    echo 'd-i grub-installer/force-efi-extra-removable boolean true' | save_preseed
[ -n "$kernel_params" ] && \
    echo "d-i debian-installer/add-kernel-opts string$kernel_params" | save_preseed

save_preseed << 'EOF'

# Finishing up the installation

d-i finish-install/reboot_in_progress note
EOF
echo 'd-i preseed/late_command string sh /finish.sh || { sleep 3; sh /finish.sh; }' >>preseed.cfg
hook=var/lib/dpkg/info/netcfg.postinst
if [[ $special == 1 ]]; then
 mkdir -p var/lib/dpkg/info
 cat >"$hook" <<EOF
#!/bin/sh
set -e
setup_network() {
 nic=
 for f in /sys/class/net/*/address; do
  if grep -qx '$mac' "\$f"; then nic=\${f%/address}; nic=\${nic##*/}; fi
 done
 test -n "\$nic" || return 1
 ip link set dev "\$nic" up || return 1
 ip -4 addr add "$v4" dev "\$nic" || ip -4 addr show dev "\$nic" | grep -Fq "inet $v4 " || return 1
 ip route add "$gw4/32" dev "\$nic" || ip route show | grep -Fq "$gw4 dev \$nic" || return 1
 ip route add default via "$gw4" dev "\$nic" || ip route show | grep -Fq "default via $gw4 dev \$nic" || return 1
 echo 'nameserver $dns' >/etc/resolv.conf || return 1
 echo debian >/etc/hostname
 hostname debian
}
setup_network || { reboot -f; exit 1; }
EOF
 chmod 755 "$hook"
 sh -n "$hook"
fi
cat >guard.sh <<EOF
set -e
blkid "$root" | grep -Fq ' UUID="$root_uuid"' || exit 1
test "\$(cat /sys/class/block/${disk##*/}/size)" = "$(cat /sys/class/block/${disk##*/}/size)"
swapdisk="$swap_disk"
if [ -n "\$swapdisk" ]; then
 test "\$swapdisk" != "$disk"
 name=\${swapdisk##*/}
 sys=/sys/class/block/\$name
 set -- "\$sys"/"\$name"*/partition
 test "\$#" = 1
 test "\$1" = "\$sys/\${name}1/partition"
 test -f "\$1"
 meta=\$(blkid "\${swapdisk}1")
 echo "\$meta" | grep -Fq ' TYPE="swap"'
 echo "\$meta" | grep -Fq ' UUID="$swap_uuid"'
 if grep -q "^\$swapdisk" /proc/swaps || grep -q "^\$swapdisk" /proc/mounts; then exit 1; fi
 for holder in "\$sys"/holders/* "\$sys"/"\${name}1"/holders/*; do
  test ! -e "\$holder" || exit 1
 done
 test -w "\$sys/device/delete"
 echo 1 >"\$sys/device/delete"
 for n in 1 2 3 4 5; do
  test -e "\$sys" || break
  sleep 1
 done
 test ! -e "\$sys"
fi
disks=\$(list-devices disk)
found=no
for dev in \$disks; do
 if [ "\$dev" = "$disk" ]; then found=yes; continue; fi
 blkid "\$dev" | grep -Fq ' TYPE="iso9660"' || exit 1
done
test "\$found" = yes
nic=
for f in /sys/class/net/*/address; do
 if grep -qx '$mac' "\$f"; then nic=\${f%/address}; nic=\${nic##*/}; fi
done
test -n "\$nic"
ip -4 addr show dev "\$nic" | grep -Fq 'inet $v4 '
ip -4 route show | grep -Fq "default via $gw4 dev \$nic"
for n in 1 2 3; do
 if wget -O /tmp/sid-release http://deb.debian.org/debian/dists/sid/Release && grep -qx 'Codename: sid' /tmp/sid-release; then exit 0; fi
 sleep 3
done
exit 1
EOF
cat >sid.network <<EOF
[Match]
MACAddress=$mac
[Network]
Address=$v4
DNS=$dns
IPv6AcceptRA=yes
LinkLocalAddressing=ipv6
EOF
if [[ $special == 1 ]]; then
 cat >>sid.network <<EOF
[Route]
Destination=$gw4/32
Scope=link
EOF
fi
cat >>sid.network <<EOF
[Route]
Destination=0.0.0.0/0
Gateway=$gw4
GatewayOnLink=yes
EOF
if [[ -n $v6 ]]; then
 while read -r addr6; do
  printf '[Address]\nAddress=%s\n' "$addr6" >>sid.network
 done <<<"$v6"
 cat >>sid.network <<EOF
[Route]
Destination=::/0
Gateway=$gw6
GatewayOnLink=yes
Metric=512
EOF
fi
cat >finish.sh <<'FINISH'
#!/bin/sh
# Run inside Debian Installer with the new system mounted at /target.
set -eu
umask 022
test -s /target/etc/debian_version && test -s /sid.network || {
 echo 'Missing installed Debian system or installer network configuration.' >&2
 exit 1
}
log=/target/var/log/sid-finish.log
mkdir -p /target/var/log
step=start
report() {
 rc=$?
 if [ "$rc" != 0 ]; then
  echo "Failed at $step (exit $rc). See $log" >&3
  echo "Failed at $step (exit $rc)"
 else
  echo "Configuration checks passed. See $log" >&3
 fi
}
exec 3>&2
exec >>"$log" 2>&1
trap report EXIT
set -x
step=network
grep -q '^MACAddress=' /sid.network
grep -q '^Address=' /sid.network
grep -q '^Gateway=' /sid.network
mkdir -p /target/etc/systemd/network /target/etc/network /target/etc/ssh/sshd_config.d
cp /sid.network /target/etc/systemd/network/05-sid.network
chmod 644 /target/etc/systemd/network/05-sid.network
step=ssh-config
test -x /target/usr/sbin/sshd
printf '%s\n' 'Port 122' 'PermitRootLogin yes' 'PasswordAuthentication yes' >/target/etc/ssh/sshd_config.d/00-sid.conf
test -x /target/usr/bin/timeout
step=services
enable_unit() {
 unit=$1
 base=/usr/lib/systemd/system
 test -f "/target$base/$unit" || base=/lib/systemd/system
 test -f "/target$base/$unit" || return 1
 wants=/target/etc/systemd/system/multi-user.target.wants
 mkdir -p "$wants" || return 1
 ln -sf "$base/$unit" "$wants/$unit" || return 1
 test "$(readlink "$wants/$unit")" = "$base/$unit"
}
enable_unit ssh.service
enable_unit systemd-networkd.service
printf 'auto lo\niface lo inet loopback\n' >/target/etc/network/interfaces
if ! chroot /target /usr/bin/timeout -k 5 30 /usr/bin/systemctl --no-reload enable systemd-resolved.service; then
 step=dns-fallback
 dns=$(sed -n 's/^DNS=//p' /sid.network | head -n1)
 test -n "$dns"
 printf 'nameserver %s\n' "$dns" >/target/etc/resolv.conf.sid
 mv -f /target/etc/resolv.conf.sid /target/etc/resolv.conf
fi
step=host-keys
mkdir -p /target/run/sshd
chmod 755 /target/run/sshd
chroot /target /usr/bin/timeout -k 5 120 /usr/bin/ssh-keygen -A
step=sshd-test
chroot /target /usr/bin/timeout -k 5 30 /usr/sbin/sshd -t
chroot /target /usr/bin/timeout -k 5 30 /bin/sh -c '/usr/sbin/sshd -T > /run/sid-sshd-effective'
for key in 'port 122' 'permitrootlogin yes' 'passwordauthentication yes'; do
 grep -Fixq "$key" /target/run/sid-sshd-effective
done
step=root-account
awk -F: '$1=="root" && $2 ~ /^[$]/ {ok=1} END {exit !ok}' /target/etc/shadow
step=complete
sync
FINISH
for s in guard.sh finish.sh; do sh -n "$s"; done
fetch(){
 for delay in 1 2 4 8; do
  if curl --proto '=https' --connect-timeout 12 --max-time 240 -fsSL "$1" -o "$2.part" && [[ -s $2.part ]]; then
   mv "$2.part" "$2"; return
  fi
  sleep "$delay"
 done
 err "Download failed: $1"
}
base=https://deb.debian.org/debian
fetch "$base/dists/sid/Release" Release
grep -qx 'Codename: sid' Release
images=$base/dists/stable/main/installer-$architecture/current/images
rel=netboot/debian-installer/$architecture
fetch "$images/SHA256SUMS" sums
for f in linux initrd.gz; do
 hash=$(awk -v path="./$rel/$f" '$2==path {print $1}' sums)
 [[ $hash =~ ^[0-9a-f]{64}$ ]] || err "No checksum for $f"
 fetch "$images/$rel/$f" "$f"
 echo "$hash  $f" | sha256sum -c -
done
gzip -dc initrd.gz >initrd
members=(preseed.cfg guard.sh finish.sh sid.network)
if [[ $special == 1 ]]; then
 cpio -it <initrd >original-files
 grep -Eq "^(\\./)?var/lib/dpkg/info/netcfg[.]postinst$" original-files || err 'Unknown installer network layout'
 members+=("$hook")
fi
printf '%s\n' "${members[@]}" | cpio -o -H newc -A -F initrd
cpio -it <initrd >files
for f in "${members[@]}"; do grep -Fxq "$f" files; done
gzip -1c initrd >initrd.gz
gzip -t initrd.gz
dir=/boot/sid-once
[[ ! -e $dir ]] || err "$dir already exists"
(( $(df -Pk /boot | awk 'END{print $4}') > $(du -ck linux initrd.gz | awk 'END{print $1}') + 32768 )) || err '/boot has insufficient free space'
if [[ $mode == check ]]; then echo 'Checks passed. Boot settings unchanged.'; exit 0; fi
wait_for_apt
echo "WARNING: Rebooting automatically for a destructive Debian sid installation on $disk."
armed=no
created=no
cleanup(){
 if [[ $armed == yes ]]; then
  if ! grub-editenv - unset next_entry; then echo 'WARNING: Check GRUB before reboot!' >&2; return 1; fi
 fi
 if [[ $created == yes ]]; then
  if cmp -s entry "$custom"; then rm -f "$custom"; fi
  rm -f "$dir/linux" "$dir/initrd.gz"
  rmdir "$dir" || :
 fi
 rm -rf -- "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

mkdir "$dir"
created=yes
cp linux initrd.gz "$dir/"
path=$(grub-mkrelpath "$dir")
[[ $path =~ ^/[a-zA-Z0-9_/-]+$ ]] || err 'Unexpected GRUB path'
cat >entry <<EOF
menuentry 'Debian sid installer' --id sid-once {
    search --no-floppy --fs-uuid --set=root $uuid
    linux $path/linux auto=true priority=critical interface=auto BOOTIF=01-${mac//:/-}
    initrd $path/initrd.gz
}
EOF
grub-script-check entry
cp entry /boot/grub/custom.cfg
cmp linux "$dir/linux"
cmp initrd.gz "$dir/initrd.gz"
wait_for_apt
armed=yes
grub-reboot sid-once
grub-editenv - list | grep -qx 'next_entry=sid-once'
sync
reboot || err 'Reboot refused. Check systemd-inhibit --list before retrying.'
created=no armed=no
}
main "$@"
