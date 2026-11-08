#!/bin/bash
#
# Maakt een printbaar rapport van een (USB) disk: staat (SMART), grootte,
# partities, gebruik en een overzicht van de root folders per partitie.
# Partities worden alleen read-only gemount, er wordt niets op de disk gewijzigd.
#
# Gebruik:
#   sudo ./disk_report.sh [--test] [--print] [--eject] [/dev/sdX]
#
#   --test    eerst een korte SMART zelftest draaien (~2 minuten)
#   --print   stuur het rapport naar de printer
#   --eject   disk na afloop uitzetten zodat je hem kunt loskoppelen
#   /dev/sdX  disk om te rapporteren (standaard: de enige aangesloten USB disk)
#

set -euo pipefail

# -----------------------------------------------------------------------------------
# Map waar de rapporten worden opgeslagen.
report_dir="${SUDO_USER:+/home/$SUDO_USER}/disk-reports"
# Printer voor --print.
printer="Brother_HL-L2310D"
# Entries die genegeerd worden bij het bepalen of een partitie leeg is.
ignore_entries=("lost+found" "System Volume Information" "\$RECYCLE.BIN" ".Trash-1000")
# -----------------------------------------------------------------------------------

do_test=0
do_print=0
do_eject=0
dev=""
for arg in "$@"; do
  case "$arg" in
    --test) do_test=1 ;;
    --print) do_print=1 ;;
    --eject) do_eject=1 ;;
    /dev/*) dev="$arg" ;;
    *) echo "Onbekend argument: $arg" >&2; exit 1 ;;
  esac
done

if [ "$(id -u)" -ne 0 ]; then
  echo "Start dit script met sudo." >&2
  exit 1
fi
export PATH="$PATH:/usr/sbin:/sbin"

# Kies de enige USB disk als er geen device is opgegeven.
if [ -z "$dev" ]; then
  mapfile -t usb_disks < <(lsblk -dnpo NAME,TRAN,TYPE | awk '$2=="usb" && $3=="disk" {print $1}')
  if [ "${#usb_disks[@]}" -ne 1 ]; then
    echo "Gevonden USB disks: ${usb_disks[*]:-geen}. Geef het device op, bijv. /dev/sda." >&2
    exit 1
  fi
  dev="${usb_disks[0]}"
fi

if [ "$(lsblk -dno TYPE "$dev" 2>/dev/null)" != "disk" ]; then
  echo "$dev is geen disk." >&2
  exit 1
fi

# Weiger systeemdisks.
if lsblk -nro MOUNTPOINTS "$dev" | grep -qxE '/|/boot|/boot/efi|/home|\[SWAP\]'; then
  echo "$dev bevat systeempartities, wordt niet gebruikt." >&2
  exit 1
fi

mnt_base="$(mktemp -d /tmp/disk_report.XXXXXX)"
mounted=()
zfs_pools=()

cleanup() {
  for m in "${mounted[@]}"; do umount "$m" 2>/dev/null || true; done
  for p in "${zfs_pools[@]}"; do zpool export "$p" 2>/dev/null || true; done
  # Alleen lege mappen opruimen, nooit iets op een (nog) gemounte disk.
  find "$mnt_base" -xdev -depth -type d -empty -delete 2>/dev/null || true
}
trap cleanup EXIT

human() { numfmt --to=iec --suffix=B --format="%.1f" "${1:-0}"; }

line() { printf '%*s\n' 78 '' | tr ' ' "${1:--}"; }

is_ignored() {
  local e
  for e in "${ignore_entries[@]}"; do [ "$1" = "$e" ] && return 0; done
  return 1
}

# Overzicht van de root folders van een gemount pad.
report_tree() {
  local path="$1" entries=() name size files
  while IFS= read -r -d '' e; do entries+=("$e"); done \
    < <(find "$path" -mindepth 1 -maxdepth 1 -print0 | sort -z)

  local real=()
  for e in "${entries[@]}"; do is_ignored "$(basename "$e")" || real+=("$e"); done

  if [ "${#real[@]}" -eq 0 ]; then
    echo "  Inhoud     : LEEG"
    return
  fi

  echo "  Inhoud     : NIET LEEG (${#real[@]} items in root)"
  echo
  printf '  %-44s %10s %10s  %s\n' "Naam" "Grootte" "Bestanden" "Gewijzigd"
  printf '  %-44s %10s %10s  %s\n' "----" "-------" "---------" "---------"
  for e in "${real[@]}"; do
    name="$(basename "$e")"
    [ -d "$e" ] && [ ! -L "$e" ] && name="$name/"
    [ "${#name}" -gt 44 ] && name="${name:0:41}..."
    size="$(du -sxb "$e" 2>/dev/null | cut -f1 || true)"
    files="$(find "$e" -xdev -type f 2>/dev/null | wc -l || true)"
    printf '  %-44s %10s %10s  %s\n' "$name" "$(human "$size")" "$files" \
      "$(date -r "$e" +%Y-%m-%d)"
  done
}

report_mount() {
  local path="$1" total used avail pct
  read -r total used avail pct < <(df -B1 --output=size,used,avail,pcent "$path" | tail -1)
  echo "  Gebruik    : $(human "$used") van $(human "$total") ($pct), vrij $(human "$avail")"
  report_tree "$path"
}

# --- Disk info ------------------------------------------------------------------------

model="$(lsblk -dno MODEL "$dev" | xargs)"
serial="$(lsblk -dno SERIAL "$dev" | xargs)"
size_b="$(lsblk -dbno SIZE "$dev")"

# Sommige USB adapters moeten expliciet als SAT aangesproken worden.
smart_opts=()
if ! smartctl -j -i "$dev" 2>/dev/null | jq -e '.smart_support.available // .nvme_smart_health_information_log' >/dev/null; then
  smart_opts=(-d sat)
fi

if [ "$do_test" -eq 1 ]; then
  echo "Korte SMART zelftest gestart, dit duurt een paar minuten..." >&2
  smartctl "${smart_opts[@]}" -t short "$dev" >/dev/null 2>&1 || true
  for _ in $(seq 60); do
    sleep 10
    smartctl "${smart_opts[@]}" -j -c -l selftest "$dev" 2>/dev/null | jq -e '
      (.ata_smart_data.self_test.status.value // 0) >= 240
      or (.nvme_self_test_log.current_self_test_operation.value // 0) != 0' >/dev/null || break
  done
fi

smart_json="$(smartctl "${smart_opts[@]}" -j -x "$dev" 2>/dev/null || true)"

# jq query op de SMART data, lege uitvoer bij null of een fout (false blijft false).
jqs() { jq -r "($1) | values" <<<"$smart_json" 2>/dev/null || true; }

# Waarde van een SMART attribuut op naam (regex), "raw" of genormaliseerde "value".
attr() {
  jq -r --arg re "^($1)\$" --arg f "${2:-raw}" '
    [.ata_smart_attributes.table[]? | select(.name | test($re))
     | if $f == "raw" then .raw.value else .value end][0] // empty' <<<"$smart_json"
}

pos() { [ -n "${1:-}" ] && [ "$1" -gt 0 ]; }

[ -z "$serial" ] && serial="$(jqs '.serial_number')"
[ -z "$model" ] && model="$(jqs '.model_name')"

is_nvme=0
[ -n "$(jqs '.nvme_smart_health_information_log')" ] && is_nvme=1
disk_type="HDD"
{ [ "$is_nvme" -eq 1 ] || [ "$(jqs '.rotation_rate')" = "0" ]; } && disk_type="SSD"
[ "$is_nvme" -eq 1 ] && disk_type="SSD (NVMe)"

smart_passed="$(jqs '.smart_status.passed')"
hours="$(jqs '.power_on_time.hours')"
temp="$(jqs '.temperature.current')"
cycles="$(jqs '.power_cycle_count')"

if [ "$is_nvme" -eq 1 ]; then
  nvme='.nvme_smart_health_information_log'
  crit_warn="$(jqs "$nvme.critical_warning")"
  uncorr="$(jqs "$nvme.media_errors")"
  used_pct="$(jqs "$nvme.percentage_used")"
  life_left="${used_pct:+$((100 - used_pct))}"
  written="$(jqs "$nvme.data_units_written")"
  written="${written:+$((written * 512000))}"
  power_loss="$(jqs "$nvme.unsafe_shutdowns")"
  err_count="$(jqs "$nvme.num_err_log_entries")"
  st_last='.nvme_self_test_log.table[0]?'
  st_hours="$(jqs "$st_last.power_on_hours")"
  st_mask=$((2 ** 62))
else
  realloc="$(attr 'Reallocated_Sector_Ct')"
  pending="$(attr 'Current_Pending_Sector')"
  uncorr="$(attr 'Offline_Uncorrectable')"
  rep_uncorr="$(attr 'Reported_Uncorrect|Uncorrectable_Error_Cnt')"
  if [ -n "$rep_uncorr" ] && [ "$rep_uncorr" -gt "${uncorr:--1}" ]; then
    uncorr="$rep_uncorr"
  fi
  crc="$(attr 'UDMA_CRC_Error_Count|CRC_Error_Count')"
  used_rsvd="$(attr 'Used_Rsvd_Blk_Cnt_Tot|Used_Rsvd_Blk_Cnt_Chip')"
  prog_fail="$(attr 'Program_Fail_Cnt_Total|Program_Fail_Count')"
  erase_fail="$(attr 'Erase_Fail_Count_Total|Erase_Fail_Count')"
  runtime_bad="$(attr 'Runtime_Bad_Block')"
  power_loss="$(attr 'POR_Recovery_Count|Unexpect_Power_Loss_Ct|Unsafe_Shutdown_Count')"
  if [ "$disk_type" = "SSD" ]; then
    life_left="$(attr 'Wear_Leveling_Count|SSD_Life_Left|Media_Wearout_Indicator|Percent_Lifetime_Remain|Remaining_Lifetime_Perc' value)"
  fi
  lbs="$(jqs '.logical_block_size')"
  written="$(attr 'Total_LBAs_Written')"
  if [ -n "$written" ]; then
    written=$((written * ${lbs:-512}))
  elif w="$(attr 'Host_Writes_32MiB')"; [ -n "$w" ]; then
    written=$((w * 32 * 1024 * 1024))
  elif w="$(attr 'Total_Writes_GiB|Host_Writes_GiB')"; [ -n "$w" ]; then
    written=$((w * 1024 * 1024 * 1024))
  fi
  err_count="$(jqs '.ata_smart_error_log.extended.count // .ata_smart_error_log.summary.count')"
  st_last='(.ata_smart_self_test_log.extended.table // .ata_smart_self_test_log.standard.table)[0]?'
  st_hours="$(jqs "$st_last.lifetime_hours")"
  # ATA zelftest log telt uren in 16 bits en loopt na 65535 uur over.
  st_mask=65536
fi
st_name="$(jqs "$st_last.type.string // $st_last.self_test_code.string")"
st_result="$(jqs "$st_last.status.string // $st_last.self_test_result.string")"
st_passed=""
[ -n "$st_result" ] && st_passed="$(jqs "if $st_last.status then $st_last.status.passed else $st_last.self_test_result.value == 0 end")"
st_ago=""
[ -n "$st_hours" ] && [ -n "$hours" ] && st_ago=$(( (hours - st_hours) % st_mask ))

# Beoordeling: bad = niet meer vertrouwen, warn = in de gaten houden.
bad=()
warn=()
[ "$smart_passed" = "false" ] && bad+=("Disk geeft zelf aan dat SMART gefaald is.")
pos "${crit_warn:-}" && bad+=("NVMe kritieke waarschuwing actief (code $crit_warn).")
pos "${pending:-}" && bad+=("$pending sectoren onleesbaar, wachten op vervanging.")
pos "${uncorr:-}" && bad+=("$uncorr onherstelbare leesfouten, er is data verloren gegaan.")
pos "${prog_fail:-}" && bad+=("$prog_fail mislukte schrijfacties in flash geheugen.")
pos "${erase_fail:-}" && bad+=("$erase_fail mislukte wisacties in flash geheugen.")
[ "$st_passed" = "false" ] && bad+=("Laatste zelftest gefaald: $st_result.")
if [ -n "${life_left:-}" ]; then
  if [ "$life_left" -le 10 ]; then
    bad+=("Flash geheugen is versleten, nog $life_left% levensduur over.")
  elif [ "$life_left" -le 30 ]; then
    warn+=("Flash geheugen raakt versleten, nog $life_left% levensduur over.")
  fi
fi
pos "${realloc:-}" && warn+=("$realloc sectoren/blokken vervangen door reserve.")
pos "${used_rsvd:-}" && warn+=("$used_rsvd reserveblokken in gebruik genomen.")
pos "${runtime_bad:-}" && warn+=("$runtime_bad blokken tijdens gebruik defect geraakt.")
pos "${err_count:-}" && warn+=("$err_count fouten in de foutlog van de disk.")
pos "${crc:-}" && warn+=("$crc CRC fouten: probleem met kabel/poort/backplane,"$'\n'"       niet met de disk zelf. Gebruik een andere kabel of poort.")

if [ -z "$smart_passed" ] && [ "$is_nvme" -eq 0 ]; then
  verdict="ONBEKEND (SMART niet leesbaar via USB adapter)"
elif [ "${#bad[@]}" -gt 0 ]; then
  verdict="SLECHT - niet meer gebruiken voor belangrijke data"
elif [ "${#warn[@]}" -gt 0 ]; then
  verdict="LET OP - zie opmerkingen"
else
  verdict="GOED"
fi

# --- Rapport --------------------------------------------------------------------------

mkdir -p "$report_dir"
report="$report_dir/$(date +%Y%m%d-%H%M)_${serial:-onbekend}.txt"

# Uitvoer naar scherm en rapport, zonder subshell zodat cleanup de mounts kent.
exec 3>&1 > >(tee "$report")
tee_pid=$!

{
  line "="
  echo "  DISK RAPPORT                                      $(date '+%Y-%m-%d %H:%M')"
  line "="
  echo "  Model      : ${model:-onbekend}"
  echo "  Serienummer: ${serial:-onbekend}"
  echo "  Grootte    : $(human "$size_b") ($(numfmt --to=si --suffix=B "$size_b"))"
  echo
  echo "  Type       : $disk_type"
  echo
  echo "  STAAT      : $verdict"
  for m in "${bad[@]}"; do echo "   [!] $m"; done
  for m in "${warn[@]}"; do echo "   [-] $m"; done
  echo
  echo "  Draaiuren  : ${hours:--}${hours:+ uur (~$((hours / 24 / 365)) jaar)}"
  echo "  Aan/uit    : ${cycles:--}${power_loss:+   (waarvan $power_loss keer stroom weggevallen)}"
  echo "  Temperatuur: ${temp:--}${temp:+ C}"
  if [ -n "${life_left:-}" ]; then
    echo "  Levensduur : nog $life_left% over"
  fi
  if [ -n "${written:-}" ]; then
    echo "  Geschreven : $(numfmt --to=si --suffix=B --format='%.1f' "$written") totaal"
  fi
  if [ "$is_nvme" -eq 0 ]; then
    echo "  Sectoren   : vervangen ${realloc:--}  onleesbaar ${pending:--}  onherstelbaar ${uncorr:--}"
    [ "$disk_type" = "SSD" ] && \
      echo "  Flash      : reserve gebruikt ${used_rsvd:--}  schrijf/wis fouten ${prog_fail:--}/${erase_fail:--}"
    echo "  Verbinding : ${crc:--} CRC fouten"
  else
    echo "  Mediafouten: ${uncorr:--}"
  fi
  echo "  Foutlog    : ${err_count:--} fouten"
  if [ -n "$st_result" ]; then
    echo "  Zelftest   : ${st_name:-laatste}: $st_result${st_ago:+ ($st_ago uur geleden)}"
  else
    echo "  Zelftest   : nooit gedraaid"
  fi

  mapfile -t parts < <(lsblk -lnpo NAME,TYPE "$dev" | awk '$2=="part" {print $1}')
  if [ "${#parts[@]}" -eq 0 ]; then
    parts=("$dev")
  fi

  for part in "${parts[@]}"; do
    fstype="$(lsblk -dno FSTYPE "$part" | xargs)"
    label="$(lsblk -dno LABEL "$part" | xargs)"
    psize="$(lsblk -dbno SIZE "$part")"

    # Kleine partities zonder filesystem (bijv. ZFS/Windows reserved) overslaan.
    if [ -z "$fstype" ] && [ "$psize" -lt $((1024 * 1024 * 1024)) ]; then
      continue
    fi

    echo
    line
    echo "  Partitie   : $(basename "$part")  ${fstype:-geen filesystem}  $(human "$psize")${label:+  label: $label}"
    line

    case "$fstype" in
      "")
        echo "  Inhoud     : LEEG (geen filesystem)"
        ;;
      zfs_member)
        if ! command -v zpool >/dev/null; then
          echo "  Inhoud     : ONBEKEND - ZFS pool '$label', zfsutils niet geinstalleerd"
          continue
        fi
        zpool import -f -N -o readonly=on -R "$mnt_base/$label" "$label"
        zfs_pools+=("$label")
        echo "  Datasets   :"
        zfs list -H -r -o name,used,avail -t filesystem "$label" | \
          awk '{printf "    %-48s %10s used %10s vrij\n", $1, $2, $3}'
        zfs mount -a
        report_tree "$(zfs get -H -o value mountpoint "$label")"
        ;;
      crypto_LUKS)
        echo "  Inhoud     : ONBEKEND - versleuteld (LUKS)"
        ;;
      LVM2_member)
        echo "  Inhoud     : ONBEKEND - LVM volume group"
        ;;
      swap)
        echo "  Inhoud     : swap partitie"
        ;;
      *)
        existing="$(findmnt -nro TARGET -S "$part" | head -1 || true)"
        if [ -n "$existing" ]; then
          report_mount "$existing"
          continue
        fi
        mp="$mnt_base/$(basename "$part")"
        mkdir -p "$mp"
        opts="ro"
        [ "$fstype" = "ext4" ] || [ "$fstype" = "ext3" ] && opts="ro,noload"
        [ "$fstype" = "xfs" ] && opts="ro,norecovery"
        [ "$fstype" = "ntfs" ] && fstype="ntfs-3g"
        if mount -t "$fstype" -o "$opts" "$part" "$mp" 2>/dev/null; then
          mounted+=("$mp")
          report_mount "$mp"
        else
          echo "  Inhoud     : ONBEKEND - mounten mislukt"
        fi
        ;;
    esac
  done

  echo
  line "="
}

exec >&3 3>&-
wait "$tee_pid"

[ -n "${SUDO_USER:-}" ] && chown -R "$SUDO_USER:" "$report_dir"
echo
echo "Rapport opgeslagen: $report"

if [ "$do_print" -eq 1 ]; then
  lp -d "$printer" -o cpi=12 -o lpi=7 -o page-left=36 "$report"
fi

if [ "$do_eject" -eq 1 ]; then
  cleanup
  trap - EXIT
  sync
  udisksctl power-off -b "$dev" --no-user-interaction
  echo "Disk is uitgezet en kan worden losgekoppeld."
fi
