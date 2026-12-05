#!/usr/bin/env bash
#
# system-audit-cleanup.sh   (Debian 12 / Ubuntu 22.04+ / other apt-based systems)
#
# Interactive audit + cleanup:
#   1. Unwanted files & software across all users: hacking tools, games,
#      photos, videos, audio, torrents/installers, stray executables.
#      NOTHING is removed without asking. Default action is QUARANTINE
#      (moved to /root/quarantine-<time>/, restorable), deletion is optional.
#   2. Firewall: optionally detect/remove other firewalls, then configure UFW.
#   3. Updates for everything still installed (apt, snap, flatpak); reports
#      anything that is out of date but cannot be updated from the terminal.
#   4. Malware checks (ClamAV, rkhunter, chkrootkit + persistence checks),
#      report, then asks what to do.
#
# Run as root:  sudo bash system-audit-cleanup.sh
# A full text report is saved to /root/audit-report-<time>.txt

set -uo pipefail

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

TS=$(date +%Y%m%d-%H%M%S)
REPORT="/root/audit-report-${TS}.txt"
QUARANTINE="/root/quarantine-${TS}"
CLAM_LOG="/root/clamscan-${TS}.log"
RKH_LOG="/root/rkhunter-${TS}.log"

declare -A NOTE=()      # path -> note shown during review (e.g. virus name)

# ---------- helpers ----------------------------------------------------------
if [[ -t 1 ]]; then
  R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; B=$'\e[34m'; N=$'\e[0m'
else
  R=""; G=""; Y=""; B=""; N=""
fi

rpt()    { printf '%s\n' "$*" >> "$REPORT"; }
info()   { echo "${B}[*]${N} $*";  rpt "[*] $*"; }
ok()     { echo "${G}[+]${N} $*";  rpt "[+] $*"; }
warn()   { echo "${Y}[!]${N} $*";  rpt "[!] $*"; }
err()    { echo "${R}[x]${N} $*" >&2; rpt "[x] $*"; }
header() { echo; echo "${B}=== $* ===${N}"; rpt ""; rpt "=== $* ==="; }

confirm() {
  local a
  read -r -p "$1 [y/N]: " a
  [[ $a =~ ^[Yy]([Ee][Ss])?$ ]]
}

apt_install() {
  apt-get install -y --no-install-recommends "$@" >/dev/null 2>&1
}

pkg_installed() {
  [[ $(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null) == "installed" ]]
}

# ---------- pre-flight -------------------------------------------------------
if [[ $EUID -ne 0 ]]; then
  err "Run as root (try: sudo bash $0)"; exit 1
fi
if ! command -v apt-get >/dev/null 2>&1 || ! command -v dpkg-query >/dev/null 2>&1; then
  echo "This script supports apt-based systems (Debian/Ubuntu) only." >&2; exit 1
fi
( umask 077; : > "$REPORT" )
install -d -m 700 "$QUARANTINE"
info "Report: $REPORT"
info "Quarantine folder: $QUARANTINE"

# ---------- file actions -----------------------------------------------------
is_safe_path() {
  local p=$1
  [[ $p == /* ]] || return 1
  case $p in
    /|/bin|/boot|/dev|/etc|/home|/lib|/lib64|/opt|/proc|/root|/run|/sbin|/srv|/sys|/tmp|/usr|/var|/mnt|/media|/usr/bin|/usr/local|/usr/local/bin|/var/tmp|/dev/shm|/var/www)
      return 1 ;;
  esac
  [[ -e $p || -L $p ]]
}

act_quarantine() {
  local p=$1 dest
  if ! is_safe_path "$p"; then warn "Refusing unsafe/missing path: $p"; return 1; fi
  dest="${QUARANTINE}${p}"
  mkdir -p "$(dirname "$dest")"
  if mv -- "$p" "$dest"; then
    [[ -f $dest ]] && chmod a-x "$dest"
    ok "quarantined: $p"
    rpt "    -> moved to $dest"
  else
    err "could not quarantine: $p"
  fi
}

act_delete() {
  local p=$1
  if ! is_safe_path "$p"; then warn "Refusing unsafe/missing path: $p"; return 1; fi
  if rm -rf -- "$p"; then ok "deleted: $p"; rpt "    -> deleted $p"; else err "could not delete: $p"; fi
}

describe_path() {
  local p=$1 owner size mtime
  owner=$(stat -c '%U' -- "$p" 2>/dev/null || echo '?')
  size=$(du -sh -- "$p" 2>/dev/null | cut -f1)
  mtime=$(stat -c '%y' -- "$p" 2>/dev/null | cut -d. -f1)
  printf '  %-12s %-7s %s  %s%s\n' "$owner" "${size:-?}" "${mtime:-?}" "$p" "${NOTE[$p]:+   [${NOTE[$p]}]}"
}

# review_items "Title" ARRAY_NAME   -- prompts for quarantine / delete / skip
review_items() {
  local title=$1
  local -n _items=$2
  local n=${#_items[@]} choice p a all_q=0 yes
  if [[ $n -eq 0 ]]; then ok "$title: nothing found"; return 0; fi
  header "$title -- $n item(s)"
  { echo "Found:"; printf '    %s\n' "${_items[@]}"; } >> "$REPORT"
  while true; do
    echo
    echo "  l) list all   1) review one by one   2) quarantine ALL   3) delete ALL   4) skip"
    read -r -p "Choose: " choice
    case $choice in
      l|L)
        printf '  %-12s %-7s %-19s %s\n' OWNER SIZE MODIFIED PATH
        for p in "${_items[@]}"; do describe_path "$p"; done ;;
      1)
        for p in "${_items[@]}"; do
          [[ -e $p || -L $p ]] || continue
          describe_path "$p"
          if [[ $all_q -eq 1 ]]; then act_quarantine "$p"; continue; fi
          read -r -p "    [q]uarantine  [d]elete  [s]kip  [A] quarantine all remaining  [x] stop: " a
          case $a in
            q) act_quarantine "$p" ;;
            d) act_delete "$p" ;;
            A) all_q=1; act_quarantine "$p" ;;
            x) break ;;
            *) rpt "    skipped: $p" ;;
          esac
        done
        return 0 ;;
      2)
        confirm "Quarantine all $n items?" || continue
        for p in "${_items[@]}"; do act_quarantine "$p"; done
        return 0 ;;
      3)
        read -r -p "Type YES to PERMANENTLY delete all $n items: " yes
        [[ $yes == "YES" ]] || { warn "Not confirmed."; continue; }
        for p in "${_items[@]}"; do act_delete "$p"; done
        return 0 ;;
      4) rpt "    category skipped: $title"; return 0 ;;
      *) warn "Please choose l, 1, 2, 3 or 4." ;;
    esac
  done
}

# review_packages "Title" ARRAY_NAME  -- prompts to purge packages
review_packages() {
  local title=$1
  local -n _pk=$2
  local n=${#_pk[@]} p a all_r=0 summary
  local to_remove=()
  if [[ $n -eq 0 ]]; then ok "$title: nothing found"; return 0; fi
  header "$title -- $n package(s)"
  printf '    %s\n' "${_pk[@]}" >> "$REPORT"
  for p in "${_pk[@]}"; do
    summary=$(dpkg-query -W -f='${binary:Summary}' "$p" 2>/dev/null)
    echo "  * $p  --  ${summary:-no description}"
    if [[ $all_r -eq 1 ]]; then to_remove+=("$p"); continue; fi
    read -r -p "    [r]emove  [s]kip  [A] remove all remaining  [x] stop: " a
    case $a in
      r) to_remove+=("$p") ;;
      A) all_r=1; to_remove+=("$p") ;;
      x) break ;;
      *) rpt "    kept: $p" ;;
    esac
  done
  if [[ ${#to_remove[@]} -gt 0 ]]; then
    info "Purging: ${to_remove[*]}"
    if apt-get purge -y "${to_remove[@]}"; then
      ok "Removed: ${to_remove[*]}"
    else
      err "apt-get purge reported errors."
    fi
  fi
}

# ---------- MODULE 1: unwanted files & software -----------------------------
TOOL_PKGS=(nmap zenmap ncat netcat netcat-traditional netcat-openbsd john john-data johnny
  hydra hydra-gtk aircrack-ng wifite reaver pixiewps bully kismet wireshark wireshark-qt
  wireshark-common tshark ettercap-common ettercap-graphical ettercap-text-only dsniff
  driftnet nikto sqlmap hashcat hashcat-data medusa ophcrack ophcrack-cli crunch cewl
  metasploit-framework burpsuite zaproxy masscan hping3 netdiscover macchanger proxychains
  proxychains4 fcrackzip pdfcrack rarcrack wpscan nbtscan onesixtyone enum4linux smbmap
  crackmapexec responder yersinia sslstrip beef-xss recon-ng theharvester set mdk3 mdk4
  cowpatty fern-wifi-cracker thc-ipv6 ncrack patator)

INSECURE_PKGS=(telnetd inetutils-telnetd rsh-server rsh-redone-server talkd nis tftpd
  tftpd-hpa atftpd xinetd openbsd-inetd inetutils-inetd vsftpd proftpd-basic pure-ftpd ftpd)

GAME_NAME_REGEX='^(gnome-(mines|sudoku|mahjongg|chess|taquin|tetravex|robots|nibbles|klotski|2048)|gnome-games.*|kde-games.*|aisleriot|quadrapassel|iagno|lightsoff|five-or-more|four-in-a-row|hitori|tali|swell-foo|kpat|kmines|kmahjongg|ksudoku|kolf|kreversi|supertux.*|frozen-bubble|0ad.*|wesnoth.*|minetest.*|freeciv.*|openttd.*|extremetuxracer|neverball|neverputt|pingus|xmoto|warzone2100.*|hedgewars.*|armagetronad.*|bzflag.*|chromium-bsu|steam.*|lutris|retroarch.*|dosbox.*|scummvm.*|gnuchess|xboard|pychess|gweled|atomix|blinken|bomber|granatier|kapman|katomic|kblocks|kbounce|kbreakout|ksnake|kspaceduel|openarena|xonotic|teeworlds|sauerbraten|tuxtype|tuxmath|gbrainy|pysolfc|xscreensaver-gl-extra)$'

TOOL_TOKENS='mimikatz|linpeas|winpeas|linenum|linux-exploit-suggester|pspy|lazagne|john|johnny|hashcat|hydra|nmap|zenmap|ncat|netcat|sqlmap|nikto|metasploit|msfconsole|msfvenom|aircrack|airodump|aireplay|wifite|reaver|ettercap|dsniff|responder|crackmapexec|bloodhound|sharphound|cobaltstrike|chisel|ligolo|masscan|medusa|ophcrack|rainbowcrack|rockyou|keylogger|backdoor|rootkit|webshell|reverse[-_]?shell|revshell|c99|r57|weevely|searchsploit|burpsuite|setoolkit|shellter'

GAME_TOKENS='steam|minecraft|lutris|retroarch|dosbox|scummvm|roblox|fortnite|valorant|epicgames|openttd|wesnoth|supertux|0ad|stardew|terraria|csgo|counter-strike|leagueoflegends|battle\.net'

PRUNE_PATTERNS=("*/.cache" "*/.mozilla" "*/.thunderbird" "*/snap" "*/.var/app" "*/node_modules"
  "*/.local/share/icons" "*/.config/google-chrome" "*/.config/chromium"
  "/root/quarantine-*" "/root/audit-report-*")
PRUNE_ARGS=()
build_prune() {
  PRUNE_ARGS=( '(' )
  local first=1 p
  for p in "${PRUNE_PATTERNS[@]}"; do
    [[ $first -eq 0 ]] && PRUNE_ARGS+=( -o )
    PRUNE_ARGS+=( -path "$p" ); first=0
  done
  PRUNE_ARGS+=( ')' -prune -o )
}

EXPR=()
build_name_expr() {
  EXPR=( '(' )
  local first=1 e
  for e in "$@"; do
    [[ $first -eq 0 ]] && EXPR+=( -o )
    EXPR+=( -iname "*.${e}" ); first=0
  done
  EXPR+=( ')' )
}

# regex over full path, matching only on the file's basename as a whole "word"
name_filter() {  # $1 = token alternation ; reads NUL-separated paths on stdin
  grep -zEi -- "/([^/]*[^a-z/])?(${1})([^a-z/][^/]*)?\$"
}

scan_packages() {
  header "Installed software: hacking tools, games, insecure services"
  local -A installed=()
  local name p
  while read -r name; do installed["$name"]=1; done < <(
    dpkg-query -W -f='${db:Status-Status}\t${Package}\n' | awk -F'\t' '$1=="installed"{print $2}')

  local HACK=() GAMES=() INSEC=()
  local -A seen=()
  for p in "${TOOL_PKGS[@]}";   do [[ -n ${installed[$p]:-} ]] && HACK+=("$p"); done
  for p in "${INSECURE_PKGS[@]}"; do [[ -n ${installed[$p]:-} ]] && INSEC+=("$p"); done
  while read -r name; do
    [[ -n $name && -z ${seen[$name]:-} ]] && { seen[$name]=1; GAMES+=("$name"); }
  done < <(
    { for name in "${!installed[@]}"; do echo "$name"; done | grep -E "$GAME_NAME_REGEX"
      dpkg-query -W -f='${db:Status-Status}\t${Package}\t${Section}\n' \
        | awk -F'\t' '$1=="installed" && $3 ~ /(^|\/)games$/ {print $2}'
    } | sort -u)

  review_packages "Hacking / security-testing tools" HACK
  review_packages "Games" GAMES
  review_packages "Insecure or legacy network services (may be needed -- check first!)" INSEC

  # snap / flatpak
  local SNAPS=() FLATS=()
  local app_regex="steam|minecraft|lutris|heroic|retroarch|dosbox|scummvm|supertux|0ad|wesnoth|openttd|nmap|john|hashcat|wireshark|metasploit|zaproxy|burp|sqlmap|aircrack|ettercap|hydra|nikto"
  if command -v snap >/dev/null 2>&1; then
    mapfile -t SNAPS < <(snap list 2>/dev/null | awk 'NR>1{print $1}' | grep -Ei "$app_regex")
  fi
  if command -v flatpak >/dev/null 2>&1; then
    mapfile -t FLATS < <(flatpak list --app --columns=application 2>/dev/null | grep -Ei "$app_regex")
  fi
  if [[ ${#SNAPS[@]} -gt 0 ]]; then
    header "Snap packages that look like games/hacking tools"
    for p in "${SNAPS[@]}"; do
      echo "  * $p"
      confirm "    Remove snap '$p'?" && snap remove --purge "$p" && ok "removed snap $p"
    done
  fi
  if [[ ${#FLATS[@]} -gt 0 ]]; then
    header "Flatpak apps that look like games/hacking tools"
    for p in "${FLATS[@]}"; do
      echo "  * $p"
      confirm "    Remove flatpak '$p'?" && flatpak uninstall -y "$p" && ok "removed flatpak $p"
    done
  fi

  if confirm "Run 'apt autoremove --purge' to clean up leftover dependencies?"; then
    apt-get autoremove --purge -y
  fi
}

scan_files() {
  header "Scanning all users' files (this can take a few minutes)"
  local media_dirs=() all_dirs=() d
  for d in /home /root /tmp /var/tmp /dev/shm /srv /mnt /media /var/www; do
    [[ -d $d ]] && media_dirs+=("$d")
  done
  all_dirs=("${media_dirs[@]}")
  for d in /opt /usr/local; do [[ -d $d ]] && all_dirs+=("$d"); done
  build_prune

  local IMAGES=() VIDEOS=() AUDIO=() TOOLFILES=() GAMEFILES=() GAMEDIRS=() MISC=() TMPEXEC=() SUIDFILES=()

  info "Searching for images..."
  build_name_expr jpg jpeg png gif bmp tif tiff webp heic heif raw cr2 nef arw dng
  mapfile -d '' -t IMAGES < <(find "${media_dirs[@]}" -xdev "${PRUNE_ARGS[@]}" -type f "${EXPR[@]}" -size +30k -print0 2>/dev/null)

  info "Searching for videos..."
  build_name_expr mp4 mkv avi mov wmv flv webm mpg mpeg m4v 3gp ogv vob
  mapfile -d '' -t VIDEOS < <(find "${media_dirs[@]}" -xdev "${PRUNE_ARGS[@]}" -type f "${EXPR[@]}" -size +100k -print0 2>/dev/null)

  info "Searching for audio..."
  build_name_expr mp3 flac wav ogg aac m4a wma opus aiff
  mapfile -d '' -t AUDIO < <(find "${media_dirs[@]}" -xdev "${PRUNE_ARGS[@]}" -type f "${EXPR[@]}" -size +50k -print0 2>/dev/null)

  info "Searching for torrents / Windows installers..."
  build_name_expr torrent exe msi bat scr
  mapfile -d '' -t MISC < <(find "${media_dirs[@]}" -xdev "${PRUNE_ARGS[@]}" -type f "${EXPR[@]}" -print0 2>/dev/null)

  info "Searching for hacking-tool file names..."
  mapfile -d '' -t TOOLFILES < <(find "${all_dirs[@]}" -xdev "${PRUNE_ARGS[@]}" -type f -print0 2>/dev/null | name_filter "$TOOL_TOKENS")

  info "Searching for game files and game folders..."
  mapfile -d '' -t GAMEFILES < <(find "${all_dirs[@]}" -xdev "${PRUNE_ARGS[@]}" -type f -print0 2>/dev/null | name_filter "$GAME_TOKENS")
  mapfile -d '' -t GAMEDIRS < <(find /home /root -maxdepth 6 -xdev -type d \( -name .steam -o -name Steam -o -name .minecraft -o -name .wine -o -name .PlayOnLinux -o -name .factorio -o -name Terraria -o -path '*/.config/unity3d' \) -print0 2>/dev/null)

  info "Searching for executables in temp dirs and SUID/SGID files in user areas..."
  mapfile -d '' -t TMPEXEC < <(find /tmp /var/tmp /dev/shm -xdev -type f -perm /111 -print0 2>/dev/null)
  mapfile -d '' -t SUIDFILES < <(find /home /tmp /var/tmp /dev/shm -xdev -type f -perm /6000 -print0 2>/dev/null)

  echo
  info "Summary: images=${#IMAGES[@]} videos=${#VIDEOS[@]} audio=${#AUDIO[@]} installers/torrents=${#MISC[@]} tool-named=${#TOOLFILES[@]} game-files=${#GAMEFILES[@]} game-folders=${#GAMEDIRS[@]} tmp-executables=${#TMPEXEC[@]} suid-in-user-areas=${#SUIDFILES[@]}"
  warn "Photos/videos/documents may be legitimate business data -- review before removing."

  review_items "Possible hacking tools (by file name)"        TOOLFILES
  review_items "SUID/SGID files in user or temp areas"         SUIDFILES
  review_items "Executables in /tmp, /var/tmp, /dev/shm"       TMPEXEC
  review_items "Game files"                                    GAMEFILES
  review_items "Game folders (Steam, Minecraft, Wine, ...)"    GAMEDIRS
  review_items "Torrents / Windows installers"                 MISC
  review_items "Videos"                                        VIDEOS
  review_items "Images / photos"                               IMAGES
  review_items "Audio files"                                   AUDIO
}

module_files() { scan_packages; scan_files; }

# ---------- MODULE 2: firewall / UFW ----------------------------------------
flush_raw_rules() {
  local t
  for t in iptables ip6tables; do
    command -v "$t" >/dev/null 2>&1 || continue
    "$t" -P INPUT ACCEPT; "$t" -P FORWARD ACCEPT; "$t" -P OUTPUT ACCEPT
    "$t" -F; "$t" -X
    "$t" -t nat -F 2>/dev/null; "$t" -t mangle -F 2>/dev/null
  done
}

check_other_firewalls() {
  header "Existing firewalls"
  local fw_pkgs=(firewalld shorewall shorewall6 shorewall-core ferm iptables-persistent netfilter-persistent arno-iptables-firewall fwbuilder)
  local found=() p svc
  for p in "${fw_pkgs[@]}"; do pkg_installed "$p" && found+=("$p"); done

  for svc in firewalld nftables shorewall ferm netfilter-persistent; do
    systemctl is-active --quiet "$svc" 2>/dev/null && info "service active: $svc"
  done
  if command -v iptables >/dev/null 2>&1; then
    info "iptables rules currently loaded: $(iptables -S 2>/dev/null | wc -l) lines"
  fi
  if command -v nft >/dev/null 2>&1; then
    info "nftables rules currently loaded: $(nft list ruleset 2>/dev/null | wc -l) lines"
  fi

  if [[ ${#found[@]} -eq 0 ]]; then
    ok "No other firewall packages installed."
  else
    for p in "${found[@]}"; do
      warn "Other firewall package installed: $p"
      if confirm "    Uninstall $p?"; then
        systemctl disable --now "$p" >/dev/null 2>&1
        apt-get purge -y "$p" && ok "removed $p"
      fi
    done
  fi

  if [[ -x /usr/sbin/csf && -x /etc/csf/uninstall.sh ]]; then
    warn "ConfigServer Firewall (csf) detected."
    confirm "    Run its uninstaller?" && /etc/csf/uninstall.sh
  fi

  if systemctl is-active --quiet nftables 2>/dev/null; then
    warn "nftables.service is active and would load its own ruleset at boot."
    confirm "    Stop and disable nftables.service (UFW will manage the rules)?" \
      && systemctl disable --now nftables && ok "nftables.service disabled"
  fi
}

setup_ufw() {
  header "UFW configuration"
  if ! command -v ufw >/dev/null 2>&1; then
    info "Installing ufw..."
    apt_install ufw || { err "Could not install ufw (no network?)"; return 1; }
  fi

  local nrules
  nrules=$(ufw status numbered 2>/dev/null | grep -c '^\[' || true)
  if [[ ${nrules:-0} -gt 0 ]]; then
    warn "UFW already has $nrules rule(s)."
    if confirm "    Reset UFW to a clean slate (old rules are backed up by ufw)?"; then
      ufw --force reset >/dev/null && ok "UFW reset"
    fi
  fi

  if [[ $(iptables -S 2>/dev/null | grep -vc -e '^-P' -e 'ufw') -gt 0 ]]; then
    warn "Non-UFW iptables rules are loaded."
    if confirm "    Flush all raw iptables/ip6tables rules first (UFW rebuilds its own)?"; then
      flush_raw_rules && ok "raw rules flushed"
    fi
  fi

  [[ -f /etc/default/ufw ]] && sed -i 's/^IPV6=.*/IPV6=yes/' /etc/default/ufw
  ufw default deny incoming  >/dev/null
  ufw default allow outgoing >/dev/null
  ufw default deny routed    >/dev/null
  ufw logging medium         >/dev/null
  ok "Defaults: deny incoming, allow outgoing, deny routed, logging medium"

  # never cut off the SSH session we're running in
  if [[ -n ${SSH_CONNECTION:-} ]]; then
    local sport
    sport=$(awk '{print $4}' <<<"$SSH_CONNECTION")
    ufw limit "${sport}/tcp" comment 'current SSH session' >/dev/null
    ok "Allowed (rate-limited) SSH port ${sport}/tcp because you're connected over SSH"
  fi

  # review listening services
  header "Services listening on the network"
  local rows=() row proto local_addr proc addr port pname key
  local -A seen=()
  mapfile -t rows < <(ss -H -tulnp 2>/dev/null)
  for row in "${rows[@]}"; do
    read -r proto _ _ _ local_addr _ proc <<<"$row"
    addr=${local_addr%:*}; port=${local_addr##*:}
    case $addr in 127.*|"[::1]"|*%lo) continue ;; esac
    [[ $port =~ ^[0-9]+$ ]] || continue
    key="$proto/$port"
    [[ -n ${seen[$key]:-} ]] && continue
    seen[$key]=1
    pname=$(sed -n 's/.*(("\([^"]*\)".*/\1/p' <<<"$proc")
    if [[ $pname == "sshd" ]]; then
      if confirm "  Allow SSH (${key}) with rate limiting?"; then
        ufw limit "${port}/tcp" >/dev/null && ok "allowed SSH ${port}/tcp (rate limited)"
      fi
    else
      if confirm "  Allow incoming ${key}  (process: ${pname:-unknown})?"; then
        ufw allow "${port}/${proto}" >/dev/null && ok "allowed ${key}"
      else
        info "left closed: ${key} (${pname:-unknown})"
      fi
    fi
  done

  local extra tok
  read -r -p "Any additional ports to allow (e.g. 443/tcp 8080/tcp), blank for none: " extra
  for tok in $extra; do
    if [[ $tok =~ ^[0-9]{1,5}(/(tcp|udp))?$ ]]; then
      ufw allow "$tok" >/dev/null && ok "allowed $tok"
    else
      warn "ignored invalid entry: $tok"
    fi
  done

  ufw --force enable >/dev/null && ok "UFW enabled"
  systemctl enable ufw >/dev/null 2>&1
  echo; ufw status verbose | tee -a "$REPORT"
}

module_firewall() {
  if confirm "Check for other firewalls already installed (and optionally uninstall them)?"; then
    check_other_firewalls
  else
    info "Skipping check for other firewalls."
  fi
  setup_ufw
}

# ---------- MODULE 3: updates ------------------------------------------------
list_upgradable() { apt list --upgradable 2>/dev/null | grep -F 'upgradable'; }

module_updates() {
  header "Application updates"
  info "Refreshing package lists..."
  if ! apt-get update -qq; then
    err "apt update failed (network/repository problem). Cannot check apt packages."
    rpt "    apt update failed; update status unknown."
  else
    local upg=()
    mapfile -t upg < <(list_upgradable)
    if [[ ${#upg[@]} -eq 0 ]]; then
      ok "All apt packages are up to date."
    else
      info "${#upg[@]} apt package(s) can be upgraded:"
      printf '    %s\n' "${upg[@]}" | tee -a "$REPORT"
      if confirm "Upgrade all of them now?"; then
        apt-get -y -o Dpkg::Options::=--force-confold upgrade
        mapfile -t upg < <(list_upgradable)
        if [[ ${#upg[@]} -gt 0 ]]; then
          warn "${#upg[@]} package(s) were held back (usually new dependencies)."
          confirm "    Try 'full-upgrade' (may install/remove packages to resolve this)?" \
            && apt-get -y -o Dpkg::Options::=--force-confold full-upgrade
        fi
      fi
      mapfile -t upg < <(list_upgradable)
      if [[ ${#upg[@]} -gt 0 ]]; then
        warn "NOT up to date (could not be updated automatically):"
        printf '    %s\n' "${upg[@]}" | tee -a "$REPORT"
        local holds
        holds=$(apt-mark showhold 2>/dev/null)
        [[ -n $holds ]] && warn "Packages on manual hold (apt-mark hold): $(echo "$holds" | paste -sd, -)"
      else
        ok "All apt packages now up to date."
      fi
    fi
  fi

  if command -v snap >/dev/null 2>&1; then
    local out
    out=$(snap refresh --list 2>&1)
    if grep -qi 'up to date\|no matching' <<<"$out" || [[ -z $out ]]; then
      ok "Snaps are up to date."
    else
      info "Snap updates available:"; echo "$out" | tee -a "$REPORT"
      confirm "Refresh snaps now?" && snap refresh
    fi
  fi

  if command -v flatpak >/dev/null 2>&1; then
    local fl
    fl=$(flatpak remote-ls --updates 2>/dev/null)
    if [[ -z $fl ]]; then
      ok "Flatpaks are up to date."
    else
      info "Flatpak updates available:"; echo "$fl" | tee -a "$REPORT"
      confirm "Update flatpaks now?" && flatpak update -y
    fi
  fi

  if ! pkg_installed unattended-upgrades; then
    if confirm "Install and enable automatic security updates (unattended-upgrades)?"; then
      apt_install unattended-upgrades && dpkg-reconfigure -f noninteractive unattended-upgrades \
        && ok "unattended-upgrades enabled"
    fi
  fi

  # software we cannot update from here
  header "Software NOT managed by apt/snap/flatpak (cannot be updated here)"
  local manual=() f
  for f in /opt/* /usr/local/bin/*; do
    [[ -e $f ]] || continue
    dpkg -S "$f" >/dev/null 2>&1 && continue
    manual+=("$f")
  done
  while IFS= read -r -d '' f; do manual+=("$f"); done < <(find /home /opt /usr/local -xdev -type f -iname '*.AppImage' -print0 2>/dev/null)
  if [[ ${#manual[@]} -eq 0 ]]; then
    ok "None found."
  else
    warn "These were installed manually. Their versions were NOT checked (they are not executed"
    warn "by this script for safety). Check each vendor's site for the latest version:"
    printf '    %s\n' "${manual[@]}" | tee -a "$REPORT"
  fi

  if [[ -f /var/run/reboot-required ]]; then
    warn "A reboot is required to finish applying updates."
    [[ -f /var/run/reboot-required.pkgs ]] && sed 's/^/    /' /var/run/reboot-required.pkgs | tee -a "$REPORT"
    REBOOT_NEEDED=1
  fi
}

# ---------- MODULE 4: malware ------------------------------------------------
quick_checks() {
  header "Persistence / integrity checks"
  local u pid exe line
  local uid0=() nopw=() hits=()

  mapfile -t uid0 < <(awk -F: '$3==0 && $1!="root"{print $1}' /etc/passwd)
  for u in "${uid0[@]}"; do
    warn "Extra account with UID 0 (full root power): $u"
    confirm "    Lock account $u?" && usermod -L -s /usr/sbin/nologin "$u" && ok "locked $u"
  done
  [[ ${#uid0[@]} -eq 0 ]] && ok "No extra UID-0 accounts."

  mapfile -t nopw < <(awk -F: '($2==""){print $1}' /etc/shadow)
  for u in "${nopw[@]}"; do
    warn "Account with EMPTY password: $u"
    confirm "    Lock password for $u?" && passwd -l "$u" >/dev/null && ok "locked $u"
  done
  [[ ${#nopw[@]} -eq 0 ]] && ok "No accounts with empty passwords."

  local found_proc=0
  for exe in /proc/[0-9]*/exe; do
    line=$(readlink "$exe" 2>/dev/null) || continue
    pid=${exe#/proc/}; pid=${pid%/exe}
    [[ $pid == "$$" ]] && continue
    case $line in
      *"(deleted)"*|/tmp/*|/var/tmp/*|/dev/shm/*)
        found_proc=1
        warn "Process $pid runs from a suspicious location: $line  (user: $(ps -o user= -p "$pid" 2>/dev/null))"
        confirm "    Kill process $pid?" && kill -9 "$pid" && ok "killed $pid"
        ;;
    esac
  done
  [[ $found_proc -eq 0 ]] && ok "No processes running from deleted files or temp directories."

  mapfile -t hits < <(grep -rEIn '(curl|wget)[^#]*\|[[:space:]]*(ba)?sh|/dev/tcp/|nc[[:space:]]+-[a-z]*e[[:space:]]|base64[[:space:]]+(-d|--decode)|bash[[:space:]]+-i' \
    /etc/cron* /var/spool/cron /etc/rc.local /etc/profile /etc/profile.d /etc/systemd/system \
    /root/.bashrc /root/.profile /home/*/.bashrc /home/*/.profile 2>/dev/null)
  if [[ ${#hits[@]} -gt 0 ]]; then
    warn "Suspicious-looking lines in cron/startup files (review manually):"
    printf '    %s\n' "${hits[@]}" | tee -a "$REPORT"
  else
    ok "No obviously suspicious cron/startup entries."
  fi

  local keys=()
  mapfile -t keys < <(ls /root/.ssh/authorized_keys /home/*/.ssh/authorized_keys 2>/dev/null)
  if [[ ${#keys[@]} -gt 0 ]]; then
    info "authorized_keys files present (make sure every key is known):"
    printf '    %s\n' "${keys[@]}" | tee -a "$REPORT"
  fi

  if confirm "Verify installed package files with debsums (finds modified system binaries; slow)?"; then
    pkg_installed debsums || apt_install debsums
    local mod=()
    mapfile -t mod < <(debsums -s 2>&1)
    if [[ ${#mod[@]} -gt 0 ]]; then
      warn "Modified/missing package files:"
      printf '    %s\n' "${mod[@]}" | tee -a "$REPORT"
      warn "Reinstall the owning package with: apt-get install --reinstall <package>"
    else
      ok "All checked package files match their checksums."
    fi
  fi
}

module_malware() {
  header "Malware scan"
  info "Installing scanners (clamav, rkhunter, chkrootkit)..."
  apt_install clamav clamav-freshclam rkhunter chkrootkit \
    || warn "Some scanners failed to install (network?). Will use what is available."

  if command -v freshclam >/dev/null 2>&1; then
    info "Updating ClamAV signatures..."
    systemctl stop clamav-freshclam >/dev/null 2>&1
    freshclam --quiet || warn "freshclam failed; using existing signatures if any."
    systemctl start clamav-freshclam >/dev/null 2>&1
  fi

  local INFECTED=()
  if command -v clamscan >/dev/null 2>&1; then
    local scope targets=() choice
    echo "  Scan scope:"
    echo "    1) Quick  -- /home /root /tmp /var/tmp /dev/shm /var/www /srv /opt /usr/local /mnt /media"
    echo "    2) Full   -- entire filesystem (slow)"
    echo "    3) Custom path"
    read -r -p "Choose [1-3]: " choice
    case $choice in
      2) targets=(/) ;;
      3) read -r -p "Path to scan: " scope; [[ -d $scope ]] && targets=("$scope") ;;
      *) for scope in /home /root /tmp /var/tmp /dev/shm /var/www /srv /opt /usr/local /mnt /media; do
           [[ -d $scope ]] && targets+=("$scope"); done ;;
    esac
    if [[ ${#targets[@]} -gt 0 ]]; then
      info "Running ClamAV on: ${targets[*]}  (log: $CLAM_LOG)"
      clamscan -r -i --exclude-dir='^/sys' --exclude-dir='^/proc' --exclude-dir='^/dev/(?!shm)' \
        --exclude-dir='^/run' --exclude-dir="^${QUARANTINE}" "${targets[@]}" 2>&1 | tee "$CLAM_LOG"
      local line rest p sig
      while IFS= read -r line; do
        rest=${line% FOUND}; p=${rest%: *}; sig=${rest##*: }
        INFECTED+=("$p"); NOTE["$p"]="$sig"
      done < <(grep ' FOUND$' "$CLAM_LOG")
      rpt "ClamAV infected files: ${#INFECTED[@]}"
    fi
  else
    warn "ClamAV not available; skipping virus scan."
  fi

  if command -v rkhunter >/dev/null 2>&1; then
    info "Running rkhunter (rootkit scan)..."
    rkhunter --update --nocolors >/dev/null 2>&1
    rkhunter --check --sk --nocolors --rwo --logfile "$RKH_LOG" 2>&1 | tee -a "$REPORT"
    info "rkhunter log: $RKH_LOG  (warnings on stock Debian/Ubuntu are often false positives; verify before acting)"
  fi

  if command -v chkrootkit >/dev/null 2>&1; then
    info "Running chkrootkit..."
    local ck
    ck=$(chkrootkit -q 2>&1)
    if [[ -n $ck ]]; then
      warn "chkrootkit output:"; echo "$ck" | tee -a "$REPORT"
    else
      ok "chkrootkit reported nothing."
    fi
  fi

  quick_checks

  header "Malware scan results"
  if [[ ${#INFECTED[@]} -gt 0 ]]; then
    err "ClamAV found ${#INFECTED[@]} infected file(s)."
    review_items "Infected files" INFECTED
  else
    ok "ClamAV found no infected files in the scanned locations."
  fi
  warn "No scanner catches everything. If you see rootkit warnings, unknown UID-0 users or"
  warn "modified system binaries, treat the machine as possibly compromised and investigate/rebuild."
}

# ---------- main menu --------------------------------------------------------
REBOOT_NEEDED=0

while true; do
  echo
  echo "${B}=========== System audit & cleanup ===========${N}"
  echo "  1) Unwanted software & files (hacking tools, games, media, ...)"
  echo "  2) Firewall: check other firewalls + configure UFW"
  echo "  3) Update installed applications"
  echo "  4) Malware / rootkit scan"
  echo "  5) Run ALL of the above, in order"
  echo "  6) Quit"
  read -r -p "Choose [1-6]: " m
  case $m in
    1) module_files ;;
    2) module_firewall ;;
    3) module_updates ;;
    4) module_malware ;;
    5) module_files; module_firewall; module_updates; module_malware ;;
    6) break ;;
    *) warn "Please enter 1-6." ;;
  esac
done

header "Done"
ok "Report saved: $REPORT"
[[ -n $(ls -A "$QUARANTINE" 2>/dev/null) ]] && info "Quarantined items: $QUARANTINE (restore with mv, or delete when sure)"
if [[ $REBOOT_NEEDED -eq 1 || -f /var/run/reboot-required ]]; then
  warn "A reboot is required."
  confirm "Reboot now?" && reboot
fi
