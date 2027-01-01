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
            jq|curl|unzip|whiptail|python3) pkg=$tool ;;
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
        rm -f -- "$work/release.json" "$work/arc.zip" "$work/arc.img" "$work/log" "$work/pvesm.err" "$work/disk-options"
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
    disk_problem=$(tr_msg 'Impossibile verificare il dispositivo.' 'Unable to verify this device.')
    [[ -b $disk && $(lsblk -dnro TYPE "$disk") == disk ]] || return 1
    nodes=$(lsblk -nrpo NAME "$disk") || return 1
    [[ -n $nodes ]] || return 1
    # Check usage before signatures so system disks get the relevant reason.
    while read -r node; do
        [[ -b $node ]] || return 1
        if [[ $refs == *"$node"* ]]; then
            disk_problem=$(tr_msg 'In uso da una VM o un container:' 'Used by a VM or container:')" $node"
            return 1
        fi
        if [[ $swaps == *"$node"* ]]; then
            disk_problem=$(tr_msg 'In uso come swap:' 'Used as swap:')" $node"
            return 1
        fi
        local mounts
        mounts=$(lsblk -dnro MOUNTPOINTS "$node") || return 1
        if [[ -n $mounts ]]; then
            disk_problem=$(tr_msg 'Partizione montata:' 'Mounted device:')" $node ($mounts)"
            return 1
        fi
        if compgen -G "/sys/class/block/${node##*/}/holders/*" >/dev/null; then
            disk_problem=$(tr_msg 'In uso da altri volumi (LVM/RAID):' 'Used by other volumes (LVM/RAID):')" $node"
            return 1
        fi
        for alias in /dev/disk/by-*/*; do
            if [[ $alias -ef $node && $refs == *"$alias"* ]]; then
                disk_problem=$(tr_msg 'In uso da una VM o un container:' 'Used by a VM or container:')" $node"
                return 1
            fi
        done
    done <<< "$nodes"
    while read -r node; do
        fs=$(lsblk -dnro FSTYPE "$node") || return 1
        if [[ -n $fs && $fs != linux_raid_member ]]; then
            disk_problem=$(tr_msg 'Filesystem presente:' 'Existing filesystem:')" $fs ($node)"
            return 1
        fi
    done <<< "$nodes"
    disk_problem=''
    return 0
}
# Keep unavailable disks visible without making them selectable. Whiptail's
# checklist cannot disable individual rows; use the standard Python curses UI
# for this screen only. Its result goes to stdout, its display to /dev/tty.
disk_picker() {
    python3 - "$work/disk-options" "$lang" <<'PY'
import os
import sys
import textwrap

language = sys.argv[2]
def message(it, en):
    return it if language == 'it' else en

def clean(value):
    return ''.join(char if char.isprintable() else ' ' for char in value)

def read_options(path):
    with open(path, 'rb') as source:
        raw = source.read()
    if not raw:
        return []
    values = raw.decode('utf-8', errors='replace').split('\0')
    if values.pop() != '' or len(values) % 4:
        raise ValueError('Invalid disk inventory')
    rows = []
    for offset in range(0, len(values), 4):
        key, description, reason, available = values[offset:offset+4]
        if available not in ('0', '1') or not key:
            raise ValueError('Invalid disk inventory')
        rows.append((key, clean(description), clean(reason), available == '1'))
    return rows

def toggle_selection(rows, selected, index):
    if not rows or not rows[index][3]:
        return 'unavailable'
    key = rows[index][0]
    if key in selected:
        selected.remove(key)
    elif len(selected) >= 5:
        return 'limit'
    else:
        selected.add(key)
    return 'ok'

def selected_keys(rows, selected):
    return [row[0] for row in rows if row[3] and row[0] in selected][:5]

def main():
    import curses
    rows = read_options(sys.argv[1])
    output = os.dup(sys.stdout.fileno())
    terminal = os.open('/dev/tty', os.O_RDWR)
    os.dup2(terminal, 0)
    os.dup2(terminal, 1)
    os.close(terminal)

    def screen(stdscr):
        curses.curs_set(0)
        stdscr.keypad(True)
        available_color = 0
        if curses.has_colors():
            curses.start_color()
            try:
                curses.use_default_colors()
                curses.init_pair(1, curses.COLOR_GREEN, -1)
                available_color = curses.color_pair(1)
            except curses.error:
                pass
        selected = set()
        cursor = next((i for i, row in enumerate(rows) if row[3]), 0)
        first = 0
        notice = ''

        def put(win, y, x, text, width, attr=0):
            try:
                win.addnstr(y, x, text, max(0, width), attr)
            except curses.error:
                pass

        while True:
            stdscr.erase()
            height, width = stdscr.getmaxyx()
            if height < 14 or width < 50:
                put(stdscr, 0, 0, message('Allarga la finestra. Esc: indietro.', 'Enlarge the terminal. Esc: back.'), width-1)
                stdscr.refresh()
                if stdscr.getch() in (27, ord('q'), ord('Q')):
                    return None
                continue
            h, w = min(height-2, max(16, 10+3*len(rows))), min(width-2, 100)
            win = curses.newwin(h, w, (height-h)//2, (width-w)//2)
            win.box()
            put(win, 0, 3, ' Ausilio 0.4 | '+message('Dischi fisici', 'Physical disks')+' ', w-6, curses.A_BOLD)
            count = sum(row[3] for row in rows)
            put(win, 2, 3, message('Rilevati', 'Detected')+f': {len(rows)} | '+message('Disponibili', 'Available')+f': {count} | '+message('Selezionati', 'Selected')+f': {len(selected)}/5', w-6)
            visible = max(1, (h-8)//3)
            if cursor < first:
                first = cursor
            elif cursor >= first+visible:
                first = cursor-visible+1
            for position, row in enumerate(rows[first:first+visible], first):
                key, description, reason, available = row
                y = 4+(position-first)*3
                marker = '[x]' if key in selected and available else '[ ]' if available else '[-]'
                attr = curses.A_NORMAL if available else curses.A_DIM
                if position == cursor:
                    attr |= curses.A_REVERSE
                put(win, y, 3, marker+' '+description, w-6, attr)
                status = message('Disponibile', 'Available') if available else message('Non disponibile', 'Unavailable')+' - '+reason
                for line_number, line in enumerate(textwrap.wrap(status, max(1, w-10))[:2]):
                    put(win, y+1+line_number, 7, line, w-10, available_color if available else curses.A_DIM)
            if not rows:
                put(win, 4, 3, message('Nessun disco rilevato.', 'No disks detected.'), w-6)
            if not notice and count == 0:
                status = message('Nessun disco selezionabile. Esc: indietro.', 'No selectable disks. Esc: back.')
            else:
                status = notice or message('Spazio: seleziona | Invio: continua | Esc: indietro', 'Space: select | Enter: continue | Esc: back')
            put(win, h-3, 3, status, w-6)
            if len(rows) > visible:
                put(win, h-2, 3, f'{first+1}-{min(first+visible,len(rows))} / {len(rows)}', w-6, curses.A_DIM)
            stdscr.refresh()
            win.refresh()
            pressed = stdscr.getch()
            notice = ''
            if pressed in (27, ord('q'), ord('Q')):
                return None
            if rows and pressed in (curses.KEY_UP, ord('k')):
                cursor = max(0, cursor-1)
            elif rows and pressed in (curses.KEY_DOWN, ord('j')):
                cursor = min(len(rows)-1, cursor+1)
            elif rows and pressed == curses.KEY_NPAGE:
                cursor = min(len(rows)-1, cursor+visible)
            elif rows and pressed == curses.KEY_PPAGE:
                cursor = max(0, cursor-visible)
            elif pressed == ord(' '):
                outcome = toggle_selection(rows, selected, cursor)
                if outcome == 'unavailable':
                    notice = message('Disco non selezionabile.', 'This disk cannot be selected.')
                elif outcome == 'limit':
                    notice = message('Massimo 5 dischi. SATA0 è riservata ad ARC.', 'Maximum 5 disks. SATA0 is reserved for ARC.')
            elif pressed in (10, 13, curses.KEY_ENTER):
                keys = selected_keys(rows, selected)
                if keys:
                    return keys
                notice = message('Seleziona almeno un disco disponibile.', 'Select at least one available disk.')

    try:
        result = curses.wrapper(screen)
        if result is None:
            return 1
        os.write(output, ('\n'.join(result)+'\n').encode('utf-8'))
        return 0
    finally:
        os.close(output)

if __name__ == '__main__':
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(1)
    except Exception as error:
        print(message('Selettore dischi non disponibile:', 'Disk selector unavailable:'), error, file=sys.stderr)
        sys.exit(2)
PY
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
        require_tools python3
        inventory
        declare -A disk_links=() eligible_disks=()
        for link in /dev/disk/by-id/{wwn-,ata-,scsi-,nvme-,virtio-}*; do
            [[ -b $link && $link != *-part[0-9]* ]] || continue
            disk=$(readlink -f "$link") || continue
            [[ -z ${disk_links[$disk]:-} ]] || continue
            disk_links[$disk]=${link##*/}
        done
        : > "$work/disk-options"
        for block in /sys/class/block/*; do
            disk=/dev/${block##*/}
            [[ -b $disk && $(lsblk -dnro TYPE "$disk") == disk ]] || continue
            description="$disk $(lsblk -dno SIZE,MODEL "$disk")"
            key=${disk_links[$disk]:-${disk##*/}}
            available=0
            if safe_disk "$disk"; then
                if [[ -n ${disk_links[$disk]:-} ]]; then
                    available=1
                    eligible_disks[$key]=1
                else
                    disk_problem=$(tr_msg 'Identificatore stabile del disco non disponibile.' 'No stable disk identifier available.')
                fi
            fi
            printf '%s\0%s\0%s\0%s\0' "$key" "$description" "$disk_problem" "$available" >> "$work/disk-options"
        done
        reply=$(disk_picker)
        case $? in 0) ;; 1) continue ;; *) fail "$(tr_msg 'Errore nel selettore dischi.' 'Disk selector failed.')" ;; esac
        [[ -n $reply ]] || continue
        mapfile -t disks <<< "$reply"
        if (( ${#disks[@]} > 5 )); then
            ui --msgbox "$(tr_msg 'Massimo 5 dischi. SATA0 è riservata ad ARC.' 'Maximum 5 disks. SATA0 is reserved for ARC.')" 9 70
            continue
        fi
        details=''
        for i in "${!disks[@]}"; do
            [[ -n ${eligible_disks[${disks[i]}]:-} ]] || fail "$unsafe"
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
