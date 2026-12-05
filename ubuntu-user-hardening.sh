#!/usr/bin/env bash
#
# ubuntu-user-hardening.sh
# Interactive user audit + password policy + root lockdown for Ubuntu 22.04 / 24.04.
#
#   1. Lists all users (admin vs standard) and all groups
#   2. Enforces a strong password policy (12+ chars, complexity, aging,
#      history, failed-login lockout)
#   3. Lets you promote/demote admins and add/remove accounts
#   4. Disables direct root login (console, su, SSH) and forces sudo,
#      with sudo hardening (logging, timeouts, pty)
#
# Run as root:  sudo bash ubuntu-user-hardening.sh
# Every file it changes is backed up first.

set -uo pipefail

ADMIN_GROUP="sudo"
BACKUP_DIR="/root/hardening-backup-$(date +%Y%m%d-%H%M%S)"
MIN_UID=1000
MAX_UID=60000

# ---------- helpers ----------------------------------------------------------
if [[ -t 1 ]]; then
  R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; B=$'\e[34m'; N=$'\e[0m'
else
  R=""; G=""; Y=""; B=""; N=""
fi
info()   { echo "${B}[*]${N} $*"; }
ok()     { echo "${G}[+]${N} $*"; }
warn()   { echo "${Y}[!]${N} $*"; }
err()    { echo "${R}[x]${N} $*" >&2; }
header() { echo; echo "${B}=== $* ===${N}"; }

confirm() {
  local a
  read -r -p "$1 [y/N]: " a
  [[ $a =~ ^[Yy]([Ee][Ss])?$ ]]
}

backup() {
  [[ -e $1 ]] || return 0
  mkdir -p "$BACKUP_DIR"
  cp -a "$1" "$BACKUP_DIR/$(echo "$1" | tr '/' '_')"
}

# set "key = value" style (pwquality.conf, faillock.conf)
set_kv_eq() {
  local file=$1 key=$2 val=$3
  touch "$file"
  sed -i -E "/^[[:space:]]*${key}[[:space:]]*=/d" "$file"
  echo "${key} = ${val}" >> "$file"
}

# set "KEY value" style (login.defs)
set_login_defs() {
  local key=$1 val=$2
  sed -i -E "/^[[:space:]]*${key}[[:space:]]+/d" /etc/login.defs
  echo "${key} ${val}" >> /etc/login.defs
}

apt_install() {
  DEBIAN_FRONTEND=noninteractive apt-get install -y "$@" >/dev/null 2>&1
}

user_exists()  { getent passwd "$1" >/dev/null; }
# Ubuntu: 'sudo' is the admin group; older releases also honour a legacy 'admin' group
ADMIN_GROUPS=("$ADMIN_GROUP")
getent group admin >/dev/null 2>&1 && ADMIN_GROUPS+=("admin")

is_admin() {
  local g
  for g in "${ADMIN_GROUPS[@]}"; do
    id -nG "$1" 2>/dev/null | tr ' ' '\n' | grep -qx "$g" && return 0
  done
  return 1
}
has_usable_pw(){ [[ $(passwd -S "$1" 2>/dev/null | awk '{print $2}') == "P" ]]; }

human_users() {
  getent passwd | awk -F: -v min=$MIN_UID -v max=$MAX_UID '$3>=min && $3<max {print $1}' | sort
}

is_human() {
  local uid
  uid=$(getent passwd "$1" | cut -d: -f3) || return 1
  [[ -n $uid && $uid -ge $MIN_UID && $uid -lt $MAX_UID ]]
}

admin_members() {
  local g
  for g in "${ADMIN_GROUPS[@]}"; do
    getent group "$g" | cut -d: -f4 | tr ',' '\n'
  done | sed '/^$/d' | sort -u
}

admin_count() { admin_members | wc -l; }

# ---------- pre-flight -------------------------------------------------------
if [[ $EUID -ne 0 ]]; then
  err "This script must be run as root (try: sudo bash $0)"
  exit 1
fi

UBUNTU_VER=""
if [[ -r /etc/os-release ]]; then
  . /etc/os-release
  UBUNTU_VER=${VERSION_ID:-}
  if [[ ${ID:-} != "ubuntu" ]]; then
    warn "This script targets Ubuntu; detected: ${PRETTY_NAME:-unknown}."
    confirm "Continue anyway?" || exit 1
  elif [[ $UBUNTU_VER != "22.04" && $UBUNTU_VER != "24.04" ]]; then
    warn "Tested design targets Ubuntu 22.04/24.04; detected: ${PRETTY_NAME:-unknown}."
    warn "(pam_faillock lockout needs libpam-modules >= 1.4, i.e. 22.04+.)"
    confirm "Continue anyway?" || exit 1
  fi
fi

# 22.04 -> SHA512 is the stock hash; 24.04+ -> yescrypt
if [[ $UBUNTU_VER == "22.04" ]]; then ENC_METHOD="SHA512"; else ENC_METHOD="YESCRYPT"; fi

# ---------- 1. display users and groups -------------------------------------
list_users() {
  header "Users"
  printf "%-20s %-7s %-10s %-14s %-24s %s\n" USER UID ROLE PW-STATUS HOME SHELL
  printf '%0.s-' {1..95}; echo
  local name uid home shell role st
  while IFS=: read -r name _ uid _ _ home shell; do
    if [[ $uid -eq 0 || ( $uid -ge $MIN_UID && $uid -lt $MAX_UID ) ]]; then
      if   [[ $uid -eq 0 ]];  then role="ROOT"
      elif is_admin "$name";  then role="ADMIN"
      else                         role="standard"
      fi
      case $(passwd -S "$name" 2>/dev/null | awk '{print $2}') in
        P)  st="active"      ;;
        L)  st="LOCKED"      ;;
        NP) st="NO PASSWORD" ;;
        *)  st="unknown"     ;;
      esac
      printf "%-20s %-7s %-10s %-14s %-24s %s\n" "$name" "$uid" "$role" "$st" "$home" "$shell"
    fi
  done < <(getent passwd | sort -t: -k3 -n)
  echo
  info "Members of '$ADMIN_GROUP' (sudo-capable admins): $(admin_members | paste -sd, - )"
}

list_groups() {
  header "Groups"
  printf "%-26s %-8s %s\n" GROUP GID "MEMBERS  (name* = has this as primary group)"
  printf '%0.s-' {1..90}; echo
  awk -F: '
    NR==FNR { p[$4] = p[$4] (p[$4] != "" ? "," : "") $1 "*"; next }
    {
      m = $4
      if (p[$3] != "") m = m (m != "" ? "," : "") p[$3]
      printf "%-26s %-8s %s\n", $1, $3, (m == "" ? "-" : m)
    }' <(getent passwd) <(getent group | sort -t: -k3 -n)
}

list_users
list_groups

# ---------- 2. password policy ----------------------------------------------
apply_password_policy() {
  header "Password policy"

  info "Installing libpam-pwquality..."
  if ! apt_install libpam-pwquality; then
    err "Could not install libpam-pwquality (no network?). Skipping password policy."
    return 1
  fi

  # --- pwquality: length + complexity
  backup /etc/security/pwquality.conf
  set_kv_eq /etc/security/pwquality.conf minlen      12
  set_kv_eq /etc/security/pwquality.conf dcredit     -1   # >=1 digit
  set_kv_eq /etc/security/pwquality.conf ucredit     -1   # >=1 uppercase
  set_kv_eq /etc/security/pwquality.conf lcredit     -1   # >=1 lowercase
  set_kv_eq /etc/security/pwquality.conf ocredit     -1   # >=1 symbol
  set_kv_eq /etc/security/pwquality.conf difok       4    # >=4 chars differ from old pw
  set_kv_eq /etc/security/pwquality.conf maxrepeat   3    # no 'aaaa'
  set_kv_eq /etc/security/pwquality.conf usercheck   1    # can't contain username
  set_kv_eq /etc/security/pwquality.conf gecoscheck  1    # can't contain real name
  set_kv_eq /etc/security/pwquality.conf dictcheck   1    # no dictionary words
  set_kv_eq /etc/security/pwquality.conf enforcing   1
  set_kv_eq /etc/security/pwquality.conf retry       3
  ok "pwquality.conf: min 12 chars, upper+lower+digit+symbol required"

  # --- login.defs: aging + hashing
  backup /etc/login.defs
  set_login_defs PASS_MAX_DAYS  90
  set_login_defs PASS_MIN_DAYS  1
  set_login_defs PASS_WARN_AGE  14
  set_login_defs ENCRYPT_METHOD "$ENC_METHOD"
  set_login_defs LOGIN_RETRIES  5
  set_login_defs LOGIN_TIMEOUT  60
  set_login_defs UMASK          027
  ok "login.defs: expire 90d, min age 1d, warn 14d, ${ENC_METHOD} hashing, UMASK 027"

  # --- failed-login lockout (pam_faillock) -- optional because it edits PAM
  echo
  info "Account lockout: lock an account for 15 min after 5 failed logins."
  warn "This changes PAM auth. KEEP A SECOND ROOT/SUDO SESSION OPEN while testing."
  if confirm "Enable failed-login lockout?"; then
    if find /lib /usr/lib -name pam_faillock.so -print -quit 2>/dev/null | grep -q .; then
      backup /etc/security/faillock.conf
      set_kv_eq /etc/security/faillock.conf deny          5
      set_kv_eq /etc/security/faillock.conf fail_interval 900
      set_kv_eq /etc/security/faillock.conf unlock_time   900
      set_kv_eq /etc/security/faillock.conf audit         ""
      sed -i -E 's/^audit = $/audit/' /etc/security/faillock.conf

      cat > /usr/share/pam-configs/faillock <<'EOF'
Name: Enforce failed login attempt counter
Default: no
Priority: 0
Auth-Type: Primary
Auth:
	[default=die] pam_faillock.so authfail
Auth-Initial:
	[default=die] pam_faillock.so authfail
EOF
      cat > /usr/share/pam-configs/faillock_notify <<'EOF'
Name: Notify on failed login attempts
Default: no
Priority: 1024
Auth-Type: Primary
Auth:
	requisite pam_faillock.so preauth
EOF
      cat > /usr/share/pam-configs/faillock_reset <<'EOF'
Name: Reset failed login attempts counter
Default: no
Priority: 0
Auth-Type: Additional
Auth:
	required pam_faillock.so authsucc
EOF
      backup /etc/pam.d/common-auth
      pam-auth-update --package --enable faillock faillock_notify faillock_reset
      if grep -q pam_faillock /etc/pam.d/common-auth; then
        ok "pam_faillock enabled (5 attempts -> 15 min lock). Unlock with: faillock --user NAME --reset"
      else
        warn "pam_faillock did not appear in common-auth; check /etc/pam.d/common-auth"
      fi
    else
      warn "pam_faillock.so not found; skipping lockout."
    fi
  fi

  # --- common-password edits (must come AFTER any pam-auth-update call,
  #     because pam-auth-update regenerates the common-* files)
  backup /etc/pam.d/common-password
  # make the quality rules apply to root-set passwords too
  if grep -Eq '^password.*pam_pwquality\.so' /etc/pam.d/common-password \
     && ! grep -Eq 'pam_pwquality\.so.*enforce_for_root' /etc/pam.d/common-password; then
    sed -i -E '/^password.*pam_pwquality\.so/ s/$/ enforce_for_root/' /etc/pam.d/common-password
  fi
  # remember last 5 passwords (no reuse)
  if grep -Eq '^password.*pam_unix\.so' /etc/pam.d/common-password \
     && ! grep -Eq 'pam_unix\.so.*remember=' /etc/pam.d/common-password; then
    sed -i -E '/^password.*pam_unix\.so/ s/$/ remember=5/' /etc/pam.d/common-password
  fi
  touch /etc/security/opasswd && chmod 600 /etc/security/opasswd
  ok "common-password: policy enforced for root too, last 5 passwords remembered"
  warn "Re-running 'pam-auth-update' later will revert those two common-password edits."

  # --- existing accounts
  echo
  if confirm "Apply password aging (90d max / 1d min / 14d warn) to existing users?"; then
    local u
    for u in $(human_users); do
      chage -M 90 -m 1 -W 14 "$u" && info "aging applied to $u"
    done
  fi
}

# ---------- 2b. reset all passwords -----------------------------------------
RESET_PW='CyberPatriot26'

make_hash() {
  if command -v openssl >/dev/null 2>&1; then
    printf '%s' "$1" | openssl passwd -6 -stdin
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c 'import crypt,sys; print(crypt.crypt(sys.argv[1], crypt.mksalt(crypt.METHOD_SHA512)))' "$1"
  else
    return 1
  fi
}

reset_passwords() {
  header "Reset all user passwords"
  echo "Every non-root account's password can be set to: $RESET_PW"
  warn "That string has no symbol, so it does NOT meet the new policy and is a"
  warn "shared, known password. The hash is written directly (bypassing PAM checks)."
  warn "Locked accounts are skipped so they are not accidentally re-enabled."

  if confirm "Reset ALL user passwords to '$RESET_PW'?"; then
    local hash u
    if ! hash=$(make_hash "$RESET_PW") || [[ -z $hash ]]; then
      err "Neither openssl nor python3 available to hash the password; skipping."
    else
      for u in $(human_users); do
        if [[ $(passwd -S "$u" 2>/dev/null | awk '{print $2}') == "L" ]]; then
          warn "skipped $u (account is locked)"
          continue
        fi
        if [[ $u == "${SUDO_USER:-}" ]] && ! confirm "Also reset YOUR OWN password ($u)?"; then
          info "skipped $u (you)"
          continue
        fi
        if usermod -p "$hash" "$u"; then
          command -v faillock >/dev/null 2>&1 && faillock --user "$u" --reset >/dev/null 2>&1
          ok "password reset for $u"
        else
          err "failed to reset $u"
        fi
      done
    fi
  fi

  echo
  info "Existing/new passwords are not re-checked against the policy until they change."
  if confirm "Force every non-root user to choose a NEW (policy-compliant) password at next login?"; then
    local u
    for u in $(human_users); do
      chage -d 0 "$u" && info "$u must change password at next login"
    done
    [[ -n ${SUDO_USER:-} ]] && warn "That includes ${SUDO_USER} (you) -- you'll be prompted next time you log in."
  fi
}

apply_password_policy
reset_passwords

# ---------- 3. account management -------------------------------------------
pick_user() {
  local prompt=$1 name
  read -r -p "$prompt" name
  if [[ -z $name ]] || ! user_exists "$name"; then
    err "No such user: '$name'"; return 1
  fi
  if ! is_human "$name"; then
    err "'$name' is root or a system account; refusing."; return 1
  fi
  REPLY_USER=$name
}

promote_user() {
  pick_user "Username to MAKE ADMIN: " || return
  local u=$REPLY_USER
  if is_admin "$u"; then warn "$u is already an admin."; return; fi
  usermod -aG "$ADMIN_GROUP" "$u" && ok "$u added to '$ADMIN_GROUP' (admin)."
}

demote_user() {
  pick_user "Admin to MAKE STANDARD USER: " || return
  local u=$REPLY_USER
  if ! is_admin "$u"; then warn "$u is not an admin."; return; fi
  if [[ $(admin_count) -le 1 ]]; then
    err "$u is the last admin; demoting would leave no one able to use sudo."
    return
  fi
  if [[ $u == "${SUDO_USER:-}" ]]; then
    warn "You are demoting the account you are currently using."
    confirm "Really continue?" || return
  fi
  local g
  for g in "${ADMIN_GROUPS[@]}"; do
    id -nG "$u" | tr ' ' '\n' | grep -qx "$g" && gpasswd -d "$u" "$g" >/dev/null && ok "$u removed from '$g'."
  done
}

add_user() {
  local name
  read -r -p "New username (lowercase letters, digits, - _): " name
  if [[ ! $name =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
    err "Invalid username."; return
  fi
  if user_exists "$name"; then err "'$name' already exists."; return; fi
  info "Creating $name (you'll be asked for a password that meets the policy)..."
  if adduser --gecos "" "$name"; then
    ok "User $name created."
    if confirm "Make $name an ADMIN (sudo)?"; then
      usermod -aG "$ADMIN_GROUP" "$name" && ok "$name is now an admin."
    fi
    chage -M 90 -m 1 -W 14 "$name"
  else
    err "adduser failed."
  fi
}

remove_user() {
  pick_user "Username to REMOVE: " || return
  local u=$REPLY_USER c
  if [[ $u == "${SUDO_USER:-}" || $u == "$(logname 2>/dev/null || true)" ]]; then
    err "Refusing to remove the account you're logged in with."; return
  fi
  if is_admin "$u" && [[ $(admin_count) -le 1 ]]; then
    err "$u is the last admin; refusing to remove."; return
  fi
  read -r -p "Type the username again to confirm deletion: " c
  [[ $c == "$u" ]] || { warn "Names did not match; cancelled."; return; }

  local flag=""
  confirm "Also delete $u's home directory and mail spool?" && flag="-r"

  if pgrep -u "$u" >/dev/null 2>&1; then
    warn "$u has running processes."
    confirm "Kill them?" || { warn "Cancelled."; return; }
    pkill -KILL -u "$u"; sleep 1
  fi
  if userdel $flag "$u"; then ok "User $u removed."; else err "userdel failed."; fi
}

manage_users() {
  header "Account management"
  while true; do
    echo
    echo "  1) Make a standard user an ADMIN"
    echo "  2) Make an admin a STANDARD user"
    echo "  3) ADD an account"
    echo "  4) REMOVE an account"
    echo "  5) Show users again"
    echo "  6) Done"
    local choice
    read -r -p "Choose [1-6]: " choice
    case $choice in
      1) promote_user ;;
      2) demote_user  ;;
      3) add_user     ;;
      4) remove_user  ;;
      5) list_users   ;;
      6) break        ;;
      *) warn "Please enter 1-6." ;;
    esac
  done
}

manage_users

# ---------- 3b. group membership management ----------------------------------
group_exists() { getent group "$1" >/dev/null 2>&1; }
in_group()     { id -nG "$2" 2>/dev/null | tr ' ' '\n' | grep -qx "$1"; }   # in_group GROUP USER

is_admin_group() {
  local g
  for g in "${ADMIN_GROUPS[@]}"; do [[ $1 == "$g" ]] && return 0; done
  return 1
}

# groups that grant powerful access -- ask for extra confirmation
SENSITIVE_GROUPS=" root shadow disk adm sudo admin wheel docker lxd lxc libvirt kvm staff sys systemd-journal "

add_member_to_group() {
  local g u
  read -r -p "Group to add a member to: " g
  if ! group_exists "$g"; then err "No such group: '$g'"; return; fi
  read -r -p "User to add to '$g': " u
  if ! user_exists "$u"; then err "No such user: '$u'"; return; fi
  if in_group "$g" "$u"; then warn "$u is already in '$g'."; return; fi
  if [[ $SENSITIVE_GROUPS == *" $g "* ]]; then
    warn "'$g' is a privileged group."
    is_admin_group "$g" && warn "Membership gives $u administrator (sudo) rights."
    confirm "Really add $u to '$g'?" || return
  fi
  if gpasswd -a "$u" "$g" >/dev/null; then ok "$u added to '$g'."; else err "Failed to add $u to '$g'."; fi
}

remove_member_from_group() {
  local g u members og still=0
  read -r -p "Group to remove a member from: " g
  if ! group_exists "$g"; then err "No such group: '$g'"; return; fi
  members=$(getent group "$g" | cut -d: -f4)
  echo "  Current members of '$g': ${members:-<none>}"
  read -r -p "User to remove from '$g': " u
  if ! user_exists "$u"; then err "No such user: '$u'"; return; fi
  if [[ $(id -g "$u") == "$(getent group "$g" | cut -d: -f3)" ]]; then
    err "'$g' is $u's PRIMARY group; it can't be removed here (change it with: usermod -g <other-group> $u)."
    return
  fi
  if ! in_group "$g" "$u"; then warn "$u is not a member of '$g'."; return; fi

  if is_admin_group "$g"; then
    for og in "${ADMIN_GROUPS[@]}"; do
      [[ $og != "$g" ]] && in_group "$og" "$u" && still=1
    done
    if [[ $still -eq 0 && $(admin_count) -le 1 ]]; then
      err "$u is the last admin; removing them would leave no one able to use sudo."
      return
    fi
    if [[ $u == "${SUDO_USER:-}" ]]; then
      warn "You are removing your own admin rights."
      confirm "Really continue?" || return
    fi
  fi
  if gpasswd -d "$u" "$g" >/dev/null; then ok "$u removed from '$g'."; else err "Failed to remove $u from '$g'."; fi
}

manage_groups() {
  header "Group membership management"
  list_groups
  while true; do
    echo
    echo "  1) ADD a member to a group"
    echo "  2) REMOVE a member from a group"
    echo "  3) Show all groups and members again"
    echo "  4) Done"
    local choice
    read -r -p "Choose [1-4]: " choice
    case $choice in
      1) add_member_to_group ;;
      2) remove_member_from_group ;;
      3) list_groups ;;
      4) break ;;
      *) warn "Please enter 1-4." ;;
    esac
  done
}

manage_groups

# ---------- 4. disable root login, force sudo -------------------------------
lock_down_root() {
  header "Root lockdown (sudo only)"

  # safety: someone else must be able to sudo before root is disabled
  local good=0 a
  for a in $(admin_members); do
    [[ $a == root ]] && continue
    if has_usable_pw "$a"; then good=1; break; fi
  done
  if [[ $good -eq 0 ]]; then
    err "No non-root admin with a working password exists."
    err "Locking root now would lock you out. Add/promote an admin first."
    return 1
  fi

  command -v sudo >/dev/null || { info "Installing sudo..."; apt_install sudo || { err "sudo install failed"; return 1; }; }

  if [[ $(passwd -S root 2>/dev/null | awk '{print $2}') == "L" ]]; then
    info "root is already locked (Ubuntu default); will re-apply the rest."
  fi
  warn "This will:"
  echo "   - lock root's password (no direct console/TTY login as root)"
  echo "   - restrict 'su' to members of '$ADMIN_GROUP'"
  echo "   - harden sudo (pty, logging to /var/log/sudo.log, 5 min timeout)"
  confirm "Proceed?" || { warn "Skipped root lockdown."; return 0; }

  # --- sudo hardening drop-in (validated before install)
  local tmp
  tmp=$(mktemp)
  cat > "$tmp" <<'EOF'
# Managed by ubuntu-user-hardening.sh
Defaults        use_pty
Defaults        logfile="/var/log/sudo.log"
Defaults        log_year
Defaults        timestamp_timeout=5
Defaults        passwd_tries=3
Defaults        passwd_timeout=1
Defaults        !visiblepw
Defaults        env_reset
Defaults        secure_path="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
EOF
  if visudo -cf "$tmp" >/dev/null; then
    backup /etc/sudoers.d/99-hardening
    install -m 0440 -o root -g root "$tmp" /etc/sudoers.d/99-hardening
    cat > /etc/logrotate.d/sudo-log <<'EOF'
/var/log/sudo.log {
    monthly
    rotate 12
    compress
    missingok
    notifempty
    create 0600 root root
}
EOF
    ok "sudo hardened (log: /var/log/sudo.log)"
  else
    err "Generated sudoers snippet failed validation; not installed."
  fi
  rm -f "$tmp"

  # make sure the admin group actually has sudo rights
  if ! grep -Rqs -E "^%${ADMIN_GROUP}[[:space:]]+ALL" /etc/sudoers /etc/sudoers.d; then
    warn "No '%${ADMIN_GROUP}' rule found in sudoers; adding one."
    echo "%${ADMIN_GROUP} ALL=(ALL:ALL) ALL" > /etc/sudoers.d/10-admin-group
    chmod 0440 /etc/sudoers.d/10-admin-group
    visudo -cf /etc/sudoers.d/10-admin-group >/dev/null || rm -f /etc/sudoers.d/10-admin-group
  fi

  # warn about passwordless sudo
  if grep -RIn "NOPASSWD" /etc/sudoers /etc/sudoers.d 2>/dev/null | grep -v '^\S*:[0-9]*:\s*#' | grep -q .; then
    warn "NOPASSWD sudo rules exist (admins can sudo without a password):"
    grep -RIn "NOPASSWD" /etc/sudoers /etc/sudoers.d 2>/dev/null | grep -v ':\s*#' | sed 's/^/     /'
  fi

  # --- su restricted to admin group
  backup /etc/pam.d/su
  if ! grep -Eq '^[[:space:]]*auth[[:space:]]+required[[:space:]]+pam_wheel\.so' /etc/pam.d/su; then
    if grep -Eq '^#[[:space:]]*auth[[:space:]]+required[[:space:]]+pam_wheel\.so' /etc/pam.d/su; then
      sed -i -E "s/^#[[:space:]]*auth[[:space:]]+required[[:space:]]+pam_wheel\.so.*/auth       required   pam_wheel.so group=${ADMIN_GROUP}/" /etc/pam.d/su
    else
      sed -i "/^@include common-auth/i auth       required   pam_wheel.so group=${ADMIN_GROUP}" /etc/pam.d/su
    fi
  fi
  ok "su restricted to '${ADMIN_GROUP}' group"

  # --- lock root password
  if passwd -l root >/dev/null 2>&1; then
    ok "root password locked -- use 'sudo' (or 'sudo -i' for a root shell)"
  else
    err "Failed to lock root password."
  fi
}

lock_down_root

# ---------- 5. SSH access ---------------------------------------------------
# Ubuntu 24.04+ starts sshd through ssh.socket; 22.04 uses ssh.service directly
ssh_enable_and_reload() {
  if systemctl is-enabled ssh.socket >/dev/null 2>&1; then
    systemctl restart ssh.socket 2>/dev/null
    systemctl try-restart ssh.service 2>/dev/null
  else
    systemctl enable ssh >/dev/null 2>&1
    systemctl reload ssh 2>/dev/null || systemctl restart ssh
  fi
}

configure_ssh() {
  header "SSH access"
  if [[ ! -x /usr/sbin/sshd ]]; then
    info "OpenSSH server is not installed; nothing to configure."
    return 0
  fi

  local choice mode u
  local allow=()
  while true; do
    echo "  1) Disable SSH entirely (stop + disable the service)"
    echo "  2) Allow EVERY user to log in over SSH"
    echo "  3) Choose per user"
    echo "  4) Skip (leave SSH as it is)"
    read -r -p "Choose [1-4]: " choice
    case $choice in
      1) mode=disable; break ;;
      2) mode=all;     break ;;
      3) mode=select;  break ;;
      4) warn "Skipping SSH."; return 0 ;;
      *) warn "Please enter 1-4." ;;
    esac
  done

  if [[ $mode == select ]]; then
    for u in $(human_users); do
      confirm "Allow SSH access for '$u'?" && allow+=("$u")
    done
    if [[ ${#allow[@]} -eq 0 ]]; then
      warn "No users selected -- nobody could log in, so SSH will be disabled instead."
      mode=disable
    fi
  fi

  # don't cut off the session you're using
  if [[ -n ${SSH_CONNECTION:-} && $mode != all ]]; then
    local me=${SUDO_USER:-$(logname 2>/dev/null || true)}
    if [[ $mode == disable ]] || ! printf '%s\n' "${allow[@]}" | grep -qx "$me"; then
      warn "You appear to be connected over SSH as '$me' and this would cut you off."
      confirm "Continue anyway?" || { warn "SSH left unchanged."; return 0; }
    fi
  fi

  local conf=/etc/ssh/sshd_config.d/00-hardening.conf
  mkdir -p /etc/ssh/sshd_config.d /run/sshd
  backup "$conf"
  {
    echo "# Managed by ubuntu-user-hardening.sh (00- => read first; first value wins)"
    echo "PermitRootLogin no"
    echo "PermitEmptyPasswords no"
    echo "MaxAuthTries 4"
    echo "MaxSessions 4"
    echo "LoginGraceTime 30"
    echo "X11Forwarding no"
    echo "AllowAgentForwarding no"
    echo "AllowTcpForwarding no"
    echo "HostbasedAuthentication no"
    echo "IgnoreRhosts yes"
    echo "PermitUserEnvironment no"
    echo "LogLevel VERBOSE"
    echo "ClientAliveInterval 300"
    echo "ClientAliveCountMax 2"
    [[ $mode == select ]] && echo "AllowUsers ${allow[*]}"
  } > "$conf"

  if ! sshd -t 2>/dev/null; then
    err "sshd config test failed; reverting SSH config."
    rm -f "$conf"
    return 1
  fi
  ok "SSH hardening written to $conf"

  # flag leftover keys that bypass passwords
  local home
  for u in $(human_users); do
    home=$(getent passwd "$u" | cut -d: -f6)
    if [[ -s $home/.ssh/authorized_keys ]]; then
      warn "$u has authorized SSH keys ($home/.ssh/authorized_keys) -- review them."
    fi
  done

  case $mode in
    disable)
      systemctl disable --now ssh.service >/dev/null 2>&1
      systemctl disable --now ssh.socket  >/dev/null 2>&1
      ok "SSH service stopped and disabled."
      ;;
    all)
      ssh_enable_and_reload
      ok "SSH enabled for all users (root login still denied)."
      ;;
    select)
      ssh_enable_and_reload
      ok "SSH enabled ONLY for: ${allow[*]}"
      ;;
  esac
}

configure_ssh

# ---------- summary ---------------------------------------------------------
header "Final state"
list_users
list_groups

echo
ok "Done. Backups of every changed file: $BACKUP_DIR"
cat <<EOF

${Y}Before closing this session:${N}
  1. Open a SECOND terminal and test:  su - <admin>  ->  sudo whoami   (should print: root)
  2. Passwords were set to the shared temporary value; users should change them at next login.
  3. Test that 'su -' as a normal user and a direct root login are refused.
  4. If you enabled lockout, unlock an account with:  faillock --user NAME --reset
  5. NOTE: root has no password (Ubuntu default). GRUB > Advanced options > recovery mode
     normally still offers a root shell; otherwise use a live USB.
  6. If SSH is enabled, test a login from another machine/terminal before closing this one.
  7. sudo activity is logged to /var/log/sudo.log and the journal.
EOF
