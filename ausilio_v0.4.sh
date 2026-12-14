#!/usr/bin/env bash
# Ausilio 0.4 | gianlucaf81/ausilio | Proxmox VE
# bash ausilio_v0.4.sh [it|en] [--preview]
set -uo pipefail
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
title='Ausilio 0.4 | Arc Loader'
lang=''
preview=0
for arg in "$@"; do
    case "$arg" in
        it|en) lang=$arg ;;
        --preview) preview=1 ;;
        *) echo "Usage / Uso: bash $0 [it|en] [--preview]" >&2; exit 2 ;;
    esac
done
if [[ -z $lang ]]; then
    if command -v whiptail >/dev/null; then
        lang=$(whiptail --title "$title" --cancel-button 'Esci / Exit' \
            --menu 'Lingua / Language' 11 56 2 it Italiano en English 3>&1 1>&2 2>&3) || exit 0
    else
        read -rp 'Lingua / Language [it/en] ' lang || exit 0
    fi
fi
[[ $lang == it || $lang == en ]] || exit 2
tr_msg() {
    if [[ $lang == it ]]; then printf '%s' "$1"; else printf '%s' "$2"; fi
}
work=''
fail() {
    printf '\n%s\n' "$1" >&2
    exit 1
}
(( EUID == 0 )) || fail "$(tr_msg 'Eseguire come root.' 'Run as root.')"
for cmd in qm pvesh pvesm nproc awk grep readlink; do
    command -v "$cmd" >/dev/null || fail "$(tr_msg 'Comando mancante' 'Missing command'): $cmd"
done
ui() {
    whiptail --title "$title" --cancel-button "$(tr_msg Annulla Cancel)" \
        --yes-button "$(tr_msg Sì Yes)" --no-button No "$@"
}
# Resolve optional host packages only for the selected operation.
require_tools() {
    local tool pkg answer
    local -a missing=() packages=()
    for tool in "$@"; do
        command -v "$tool" >/dev/null && continue
        case "$tool" in
            jq|curl|unzip|whiptail) pkg=$tool ;;
            lspci) pkg=pciutils ;;
            lsblk|swapon) pkg=util-linux ;;
            *) fail "$(tr_msg 'Comando mancante' 'Missing command'): $tool" ;;
        esac
        missing+=("$tool")
        [[ " ${packages[*]} " == *" $pkg "* ]] || packages+=("$pkg")
    done
    (( ${#missing[@]} )) || return 0
    if (( preview )) || ! command -v apt-get >/dev/null; then
        fail "$(tr_msg 'Pacchetti necessari' 'Required packages'): ${packages[*]}"
    fi
    local prompt
    prompt="$(tr_msg 'Installare questi pacchetti sul nodo Proxmox?' 'Install these packages on the Proxmox host?') ${packages[*]}"
    if command -v whiptail >/dev/null; then
        ui --defaultno --yesno "$prompt" 10 72 || exit 0
    else
        read -rp "$prompt $(tr_msg '[s/N]' '[y/N]') " answer || exit 0
        [[ $lang == it && $answer == [sS] || $lang == en && $answer == [yY] ]] || exit 0
    fi
    apt-get update || printf '%s\n' "$(tr_msg 'Aggiornamento indici fallito. Provo con quelli disponibili.' 'Index update failed. Trying available indexes.')" >&2
    apt-get install -y --no-remove "${packages[@]}" || fail "$(tr_msg 'Installazione fallita' 'Installation failed'): ${packages[*]}"
    for tool in "${missing[@]}"; do
        command -v "$tool" >/dev/null || fail "$(tr_msg 'Comando ancora mancante' 'Command still missing'): $tool"
    done
}
require_tools whiptail
ask() {
    reply=$(ui "$@" 3>&1 1>&2 2>&3)
    case $? in 0) ;; 1|255) exit 0 ;; *) fail "$(tr_msg 'Errore interfaccia' 'Dialog error')" ;; esac
}
invalid=$(tr_msg 'Valore non valido o risorsa non disponibile.' 'Invalid value or resource unavailable.')
unsafe=$(tr_msg 'Dispositivo in uso o impossibile verificarlo.' 'Device in use or unable to verify it.')
next=$(pvesh get /cluster/nextid) || fail "$invalid"
ask --inputbox 'VM ID' 8 64 "$next"
vmid=$reply
[[ $vmid =~ ^[1-9][0-9]{2,8}$ ]] || fail "$invalid"
check_id() { pvesh get /cluster/nextid --vmid "$vmid" >/dev/null || fail "$invalid"; }
check_id
ask --inputbox "$(tr_msg 'Nome VM' 'VM name')" 8 64
name=$reply
[[ $name =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || fail "$invalid"
ask --inputbox 'RAM (MiB)' 8 64 4096
ram=$reply
[[ $ram =~ ^[1-9][0-9]{3,8}$ ]] && (( ram >= 1024 )) || fail "$invalid"
ask --inputbox "$(tr_msg 'Core CPU' 'CPU cores')" 8 64 2
cores=$reply
[[ $cores =~ ^[1-9][0-9]{0,2}$ ]] && (( cores <= $(nproc) )) || fail "$invalid"
opts=()
for b in /sys/class/net/*/bridge; do
    [[ -d $b ]] || continue
    dev=$(basename "$(dirname "$b")")
    opts+=("$dev" 'Linux bridge')
done
(( ${#opts[@]} )) || fail "$invalid"
ask --menu "$(tr_msg 'Ponte di rete' 'Network bridge')" 16 70 7 "${opts[@]}"
bridge=$reply
opts=()
require_tools mktemp
work=$(mktemp -d /var/tmp/ausilio.XXXXXXXXXX) || fail "$invalid"
cleanup() {
    if [[ $work == /var/tmp/ausilio.?????????? && -d $work ]]; then
        rm -f -- "$work/release.json" "$work/arc.zip" "$work/arc.img" "$work/log" "$work/pvesm.err"
        rmdir -- "$work"
    fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

# Keep diagnostics separate from the storage table, without probing twice.
if ! stores=$(LC_ALL=C pvesm status --content images 2>"$work/pvesm.err"); then
    cat "$work/pvesm.err" >&2
    fail "$(tr_msg 'Lettura degli storage fallita.' 'Failed to read storage status.')"
fi
while read -r id type status rest; do
    [[ $status == active ]] && opts+=("$id" "$type")
done <<< "$stores"
if (( ! ${#opts[@]} )); then
    cat "$work/pvesm.err" >&2
    fail "$(tr_msg 'Nessuno storage attivo per i dischi VM.' 'No active storage for VM disks.')"
fi
ask --menu "$(tr_msg 'Storage per ARC ed EFI' 'Storage for ARC and EFI')" 16 72 7 "${opts[@]}"
storage=$reply

# Require a dedicated device. Reject mounted devices, holders, host signatures
# and direct references in cluster guest configurations. DSM RAID is allowed.
inventory() {
    [[ -d /etc/pve/nodes ]] || fail "$unsafe"
    shopt -s nullglob
    local files=(/etc/pve/nodes/*/{qemu-server,lxc}/*.conf)
    shopt -u nullglob
    refs=''
    if (( ${#files[@]} )); then
        refs=$(awk '/\/dev\/|hostpci|mapping=/{print}' "${files[@]}") || fail "$unsafe"
    fi
    swaps=$(swapon --noheadings --raw --show=NAME) || fail "$unsafe"
}
safe_disk() {
    local disk=$1 nodes node fs alias
    [[ -b $disk && $(lsblk -dnro TYPE "$disk") == disk ]] || return 1
    nodes=$(lsblk -nrpo NAME "$disk") || return 1
    [[ -n $nodes ]] || return 1
    while read -r node; do
        [[ -b $node && $refs != *"$node"* && $swaps != *"$node"* ]] || return 1
        local mounts
        mounts=$(lsblk -dnro MOUNTPOINTS "$node") || return 1
        [[ -z $mounts ]] || return 1
        compgen -G "/sys/class/block/${node##*/}/holders/*" >/dev/null && return 1
        fs=$(lsblk -dnro FSTYPE "$node") || return 1
        [[ -z $fs || $fs == linux_raid_member ]] || return 1
        for alias in /dev/disk/by-*/*; do
            if [[ $alias -ef $node && $refs == *"$alias"* ]]; then return 1; fi
        done
    done <<< "$nodes"
    return 0
}
pci_disks() {
    local addr=$1 path group block disk found=0
    path=/sys/bus/pci/devices/$addr
    local short=${addr#0000:}
    [[ -d $path/iommu_group && $refs != *"${short%.*}"* ]] || return 1
    for group in "$path"/iommu_group/devices/*; do
        [[ ${group##*/} == "$addr" ]] || return 1
    done
    for block in /sys/class/block/*; do
        [[ ! -e $block/partition && $(readlink -f "$block") == *"/$addr/"* ]] || continue
        disk=/dev/${block##*/}
        safe_disk "$disk" || return 1
        lsblk -dnro NAME,SIZE,MODEL,SERIAL "$disk" || return 1
        found=1
    done
    (( found ))
}
while :; do
    ask --menu "$(tr_msg 'Dispositivi dati' 'Data devices')" 13 74 3 \
        NONE "$(tr_msg 'Nessuno' 'None')" DISKS "$(tr_msg 'Dischi fisici' 'Physical disks')" \
        PCI "$(tr_msg 'Controller SATA/SAS/RAID dedicato' 'Dedicated SATA/SAS/RAID controller')"
    mode=$reply
    args=()
    disks=()
    details=$(tr_msg 'Dispositivi aggiuntivi: Nessuno' 'Additional devices: None')
    opts=()
    if [[ $mode != NONE ]]; then
        require_tools lsblk swapon
    fi
    if [[ $mode == DISKS ]]; then
        inventory
        declare -A seen=()
        for link in /dev/disk/by-id/{wwn-,ata-,scsi-,nvme-}*; do
            [[ -b $link && $link != *-part[0-9]* ]] || continue
            disk=$(readlink -f "$link") || continue
            [[ -z ${seen[$disk]:-} ]] && safe_disk "$disk" || continue
            seen[$disk]=1
            opts+=("${link##*/}" "$(lsblk -dnro NAME,SIZE,MODEL "$disk")" OFF)
        done
        if (( ! ${#opts[@]} )); then
            ui --msgbox "$(tr_msg 'Nessun disco libero idoneo. I dischi di sistema o in uso sono esclusi.' 'No eligible disk. System disks and disks in use are excluded.')" 9 72
            continue
        fi
        ask --separate-output --checklist "$(tr_msg 'Seleziona da 1 a 5 dischi' 'Select 1 to 5 disks')" 19 78 9 "${opts[@]}"
        [[ -n $reply ]] || continue
        mapfile -t disks <<< "$reply"
        if (( ${#disks[@]} > 5 )); then
            ui --msgbox "$(tr_msg 'Massimo 5 dischi. SATA0 è riservata ad ARC.' 'Maximum 5 disks. SATA0 is reserved for ARC.')" 9 70
            continue
        fi
        details=''
        for i in "${!disks[@]}"; do
            link=/dev/disk/by-id/${disks[i]}
            args+=("--sata$((i+1))" "$link,backup=0")
            details+="SATA$((i+1)) ${disks[i]}"$'\n'
        done
    elif [[ $mode == PCI ]]; then
        require_tools lspci
        inventory
        for path in /sys/bus/pci/devices/*; do
            [[ $(<"$path/class") =~ ^0x01(04|06|07) ]] || continue
            addr=${path##*/}
            pci_disks "$addr" >/dev/null || continue
            opts+=("$addr" "$(lspci -s "$addr")")
        done
        if (( ! ${#opts[@]} )); then
            ui --msgbox "$(tr_msg 'Nessun controller disponibile con dischi idonei e gruppo IOMMU esclusivo.' 'No available controller with eligible disks and a dedicated IOMMU group.')" 9 72
            continue
        fi
        ask --menu "$(tr_msg 'Controller con gruppo IOMMU esclusivo' 'Controller in a dedicated IOMMU group')" 17 78 7 "${opts[@]}"
        pci=$reply
        signature=$(pci_disks "$pci") || fail "$unsafe"
        details="PCI $pci"$'\n'"$signature"
        args+=(--hostpci0 "$pci")
    fi
    break
done

summary="VM $vmid · $name
RAM $ram MiB · CPU host · $cores $(tr_msg core cores)
Bridge $bridge · Storage $storage
OVMF · Q35 · SATA0 ARC
$details"
if [[ $mode != NONE ]]; then
    summary+=$'\n'"$(tr_msg 'Verifica uso esclusivo e backup. DSM può cancellare i dati! I dischi fisici sono esclusi dal backup VM.' 'Verify exclusive use and backups. DSM can erase data! Physical disks are excluded from VM backups.')"
fi
if (( preview )); then
    printf '%s\n%s\n' "$(tr_msg 'Anteprima · Nessuna modifica' 'Preview · No changes')" "$summary"
    exit 0
fi
ui --defaultno --yesno "$summary

$(tr_msg 'Scaricare ARC e creare la VM?' 'Download ARC and create the VM?')" 22 78 || exit 0

require_tools curl jq unzip sha256sum
fetch() { curl -q --proto '=https' --proto-redir '=https' -fsSL --retry 2 --connect-timeout 20 --max-time 1800 -o "$2" "$1"; }
verify_devices() {
    [[ $mode != NONE ]] || return 0
    inventory
    for id in "${disks[@]}"; do
        disk=$(readlink -f "/dev/disk/by-id/$id") || fail "$unsafe"
        safe_disk "$disk" || fail "$unsafe"
    done
    if [[ $mode == PCI ]]; then
        current=$(pci_disks "$pci") || fail "$unsafe"
        [[ $current == "$signature" ]] || fail "$unsafe"
    fi
}
# Only gauge updates go to fd 3. Preserve command errors for the user.
step() { printf 'XXX\n%s\n%s\nXXX\n' "$1" "$(tr_msg "$2" "$3")" >&3 || exit 1; }
install_vm() {
    step 5 'Ricerca della versione ARC' 'Looking up ARC release'
    download_error=$(tr_msg 'Download o verifica ARC falliti.' 'ARC download or verification failed.')
    fetch https://api.github.com/repos/AuxXxilium/arc/releases/latest "$work/release.json" || fail "$download_error"
    asset=$(jq -ce '[.assets[] | select(.name | startswith("arc-") and endswith(".img.zip"))]
        | select(length == 1) | .[0]' "$work/release.json") ||
        fail "$(tr_msg 'Archivio ARC IMG assente o ambiguo.' 'Missing or ambiguous ARC IMG archive.')"
    url=$(jq -er '.browser_download_url' <<< "$asset") || fail "$download_error"
    hash=$(jq -er '.digest' <<< "$asset") || fail "$download_error"
    [[ $url == https://github.com/AuxXxilium/arc/releases/download/* && $hash =~ ^sha256:[0-9a-f]{64}$ ]] || fail "$download_error"
    step 15 'Download di ARC' 'Downloading ARC'
    fetch "$url" "$work/arc.zip" || fail "$download_error"
    step 45 'Verifica SHA-256 ed estrazione' 'Checking SHA-256 and extracting'
    printf '%s  %s\n' "${hash#sha256:}" "$work/arc.zip" | sha256sum -c - || fail "$download_error"
    unzip -p "$work/arc.zip" arc.img > "$work/arc.img" || fail "$download_error"
    [[ -s $work/arc.img ]] || fail "$download_error"
    step 60 'Creazione della VM' 'Creating VM'
    check_id
    verify_devices
    err=$(tr_msg 'Creazione VM fallita.' 'VM creation failed.')
    qm create "$vmid" --name "$name" --ostype l26 --memory "$ram" --cores "$cores" --cpu host \
        --net0 "virtio,bridge=$bridge" --bios ovmf --machine q35 --onboot 0 \
        --agent enabled=1 --serial0 socket || fail "$err"
    err=$(tr_msg 'VM incompleta. Verifica' 'Incomplete VM. Check')" qm config $vmid"
    qm set "$vmid" --efidisk0 "$storage:0,efitype=4m,pre-enrolled-keys=0" || fail "$err"
    step 75 'Importazione di ARC' 'Importing ARC'
    qm disk import "$vmid" "$work/arc.img" "$storage" || fail "$err"
    volume=$(qm config "$vmid" | awk '/^unused[0-9]+: / {split($2,a,","); print a[1]}') || fail "$err"
    [[ $volume == "$storage:"?* && $volume != *$'\n'* ]] || fail "$err"
    step 90 'Configurazione dei dischi' 'Configuring disks'
    qm set "$vmid" --sata0 "$volume" || fail "$err"
    verify_devices
    qm set "$vmid" --boot 'order=sata0' "${args[@]}" || fail "$err"
    step 100 'Completato' 'Completed'
}
install_vm 3>&1 >"$work/log" 2>&1 | ui --gauge "ARC · VM $vmid" 9 70 0
status=("${PIPESTATUS[@]}")
if (( status[0] || status[1] )); then
    tail -n 15 "$work/log" >&2
    fail "$(tr_msg 'Operazione interrotta. Verifica lo stato della VM' 'Operation interrupted. Check the state of VM') $vmid"
fi
tag=$(jq -r '.tag_name' "$work/release.json")
ui --msgbox "$(tr_msg 'VM creata e lasciata spenta. Controlla la configurazione prima di avviarla.' 'VM created and left stopped. Review the configuration before starting it.')

VM $vmid · $name · ARC $tag" 11 74
