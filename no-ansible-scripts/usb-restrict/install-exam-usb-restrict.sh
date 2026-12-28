#!/bin/bash -p

# Instalador autónomo Ubuntu 24.04; no utiliza PAM ni desktop-setup.
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l
umask 077

CONF=/etc/exam-usb-restrict
RUN=/run/exam-usb-restrict
CTRL=/usr/local/sbin/exam-usb-restrict
GUARD=exam-usb-guard.service
CHECK=exam-usb-restrict.service
TIMER=exam-usb-restrict.timer

[[ $EUID -eq 0 ]] || { echo 'Ejecutar como root' >&2; exit 1; }
. /etc/os-release
[[ $ID == ubuntu && $VERSION_ID == 24.04 && -d /run/systemd/system ]] ||
    { echo 'Se requiere Ubuntu 24.04 con systemd' >&2; exit 1; }

install -d -m 0700 "$CONF" "$RUN"
exec 8>"$RUN/install.lock"
flock -w 60 8
if [[ ! -f $CONF/managed ]]; then
    # No modificar una instalación USBGuard previa ni la versión anterior con PAM.
    if [[ $(dpkg-query -W -f='${db:Status-Status}' usbguard 2>/dev/null || :) == installed ||
          -e /etc/systemd/system/usbguard.service || -L /etc/systemd/system/usbguard.service ||
          -e /etc/systemd/system/usbguard-dbus.service || -L /etc/systemd/system/usbguard-dbus.service ||
          -e /etc/usb-restrict/.managed ]] ||
          systemctl is-active --quiet usbguard.service; then
        echo 'USBGuard preexistente: revisar y migrar antes de instalar' >&2
        exit 1
    fi
    touch "$CONF/managed"
fi
touch "$RUN/installing"
ok=0
cleanup() {
    local rc=$?
    if (( ! ok )); then
        touch "$CONF/disabled"
        systemctl disable --now "$TIMER" >/dev/null 2>&1 || :
        systemctl stop "$GUARD" >/dev/null 2>&1 || :
        logger -t exam-usb-restrict 'Instalación fallida; restricción deshabilitada' || :
    fi
    rm -f "$RUN/installing"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
if [[ -f /etc/systemd/system/$TIMER ]]; then
    systemctl stop "$TIMER" "$CHECK" "$GUARD"
fi

# Evitar que apt active automáticamente el demonio estándar.
systemctl mask usbguard.service usbguard-dbus.service
if [[ $(dpkg-query -W -f='${db:Status-Status}' usbguard 2>/dev/null || :) != installed ]]; then
    apt-get update
    apt-get -y -o Dpkg::Options::=--force-confold install usbguard
fi
install -d -m 0700 "$CONF/rules.d" /var/log/exam-usb-restrict
[[ -z $(find "$CONF/rules.d" -mindepth 1 -maxdepth 1 -print -quit) ]] ||
    { echo 'rules.d debe estar vacío' >&2; exit 1; }
# Mantener la lista existente en posteriores instalaciones.
if [[ ! -e $CONF/restricted_users.conf ]]; then
    printf '# Una cuenta local por línea\nsoexam12\n' > "$CONF/restricted_users.conf"
fi
chown root:root "$CONF/restricted_users.conf"
chmod 0600 "$CONF/restricted_users.conf"
cat > "$CONF/rules.conf" <<'RULES'
allow with-interface match-all { 03:*:* 09:00:* }
block
RULES
cat > "$CONF/daemon.conf" <<'DAEMON'
RuleFile=/etc/exam-usb-restrict/rules.conf
RuleFolder=/etc/exam-usb-restrict/rules.d
ImplicitPolicyTarget=block
PresentDevicePolicy=apply-policy
PresentControllerPolicy=keep
InsertedDevicePolicy=apply-policy
AuthorizedDefault=none
RestoreControllerDeviceState=true
IPCAllowedUsers=root
AuditBackend=FileAudit
AuditFilePath=/var/log/exam-usb-restrict/usbguard.log
HidePII=true
DAEMON
chmod 0600 "$CONF/rules.conf" "$CONF/daemon.conf"

# Controlador autónomo. Se ejecuta como root únicamente desde systemd o SSH.
tmp=$(mktemp /usr/local/sbin/.exam-usb-restrict.XXXXXX)
cat > "$tmp" <<'CONTROLLER'
#!/bin/bash -p
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
umask 077
CONF=/etc/exam-usb-restrict
RUN=/run/exam-usb-restrict
GUARD=exam-usb-guard.service
TIMER=exam-usb-restrict.timer
USERS=$CONF/restricted_users.conf
log() { logger -t exam-usb-restrict -- "$*" || :; }
lc() { timeout 2s loginctl "$@"; }
state() {
    local old=
    [[ ! -r $RUN/state ]] || read -r old < "$RUN/state" || :
    if [[ $old != "$*" ]]; then
        printf '%s\n' "$*" > "$RUN/state"
        log "$*"
    fi
}

# Devuelve el nombre restringido solo si coincide con la sesión activa real.
restricted() {
    [[ ! -e $CONF/disabled && ! -e $RUN/installing && -r $USERS ]] || return 0
    local seats sid data k v name= uid= remote= active= class= type= seat= status= localuid
    seats=$(lc list-seats --no-legend --no-pager) || return 0
    [[ $(awk 'NF {print $1}' <<<"$seats") == seat0 ]] || return 0
    sid=$(lc show-seat seat0 -p ActiveSession --value) || return 0
    [[ $sid =~ ^[[:alnum:]_:-]+$ ]] || return 0
    data=$(lc show-session "$sid" -p Name -p User -p Remote -p Active -p Class -p Type -p Seat -p State) || return 0
    while IFS='=' read -r k v; do
        case $k in
            Name) name=$v;; User) uid=$v;; Remote) remote=$v;;
            Active) active=$v;; Class) class=$v;; Type) type=$v;;
            Seat) seat=$v;; State) status=$v;;
        esac
    done <<< "$data"
    [[ $remote == no && $active == yes && $class == user && $seat == seat0 &&
       $status == active && $uid =~ ^[0-9]+$ && $name =~ ^[a-zA-Z_][a-zA-Z0-9_.-]*[$]?$ ]] || return 0
    case $type in wayland|x11|tty) ;; *) return 0;; esac
    localuid=$(awk -F: -v u="$name" '$1==u && $3~/^[0-9]+$/ && $3!=0 {print $3; exit}' /etc/passwd) || return 0
    [[ -n $localuid && $localuid == "$uid" ]] || return 0
    awk -v u="$name" '
        {sub(/#.*/, ""); gsub(/^[[:space:]]+|[[:space:]]+$/, "")}
        $0==u {found=1}
        END {exit !found}
    ' "$USERS" || return 0
    [[ $(lc show-seat seat0 -p ActiveSession --value) == "$sid" ]] || return 0
    printf '%s\n' "$name"
}

# Evitar desconectar red USB o discos USB en uso. Se prioriza disponibilidad.
critical_usb() {
    local p path disk mounts
    for p in /sys/class/net/*; do
        [[ -e $p/device ]] || continue
        path=$(readlink -f "$p/device") || return 0
        if [[ $path =~ /usb[0-9]+/ ]]; then printf '%s\n' "red USB: ${p##*/}"; return 0; fi
    done
    for p in /sys/class/block/*; do
        [[ -e $p ]] || continue
        path=$(readlink -f "$p") || return 0
        [[ $path =~ /usb[0-9]+/ ]] || continue
        if compgen -G "$p/holders/*" >/dev/null; then
            printf '%s\n' "disco USB con dependencias: ${p##*/}"; return 0
        fi
        [[ ! -e $p/partition ]] || continue
        disk=/dev/${p##*/}
        mounts=$(lsblk -nrpo MOUNTPOINT "$disk" 2>/dev/null) || return 0
        if grep -q '[^[:space:]]' <<<"$mounts"; then
            printf '%s\n' "disco USB en uso: $disk"; return 0
        fi
    done
    return 1
}

# ExecStopPost llama directamente a esta función sin flock: evita un interbloqueo.
restore() {
    [[ -e $RUN/engaged || ${1:-} == force ]] || return 0
    local pass p value failed
    for pass in 1 2 3; do
        failed=0
        for p in /sys/bus/usb/devices/usb*/authorized_default; do
            [[ -e $p ]] || continue
            printf '1\n' > "$p" || { [[ ! -e $p ]] || failed=1; }
        done
        for p in /sys/bus/usb/devices/*/authorized; do
            [[ -e $p && ${p%/authorized} != *:* ]] || continue
            if ! read -r value < "$p"; then [[ ! -e $p ]] || failed=1; continue; fi
            [[ $value == 0 ]] || continue
            printf '1\n' > "$p" || { [[ ! -e $p ]] || failed=1; }
        done
        (( pass == 3 )) || sleep 0.2
    done
    if (( failed )); then log 'Error de recuperación USB; se reintentará'; return 1; fi
    rm -f "$RUN/engaged"
    log 'USB restaurado'
}
stop_guard() {
    local current
    systemctl stop "$GUARD" || return 1
    current=$(systemctl show "$GUARD" -p ActiveState --value) || return 1
    case $current in inactive|failed) restore "${1:-}";; *) return 1;; esac
}
reconcile() {
    local target= why attempt ready=0
    if systemctl is-active --quiet "$TIMER"; then target=$(restricted) || target=; fi
    if [[ -z $target ]]; then
        if [[ -e $RUN/engaged ]] || systemctl is-active --quiet "$GUARD"; then stop_guard || return 1; fi
        state 'USB permitido'
        return 0
    fi
    if systemctl is-active --quiet "$GUARD"; then state "USB restringido: $target"; return 0; fi
    if why=$(critical_usb); then
        stop_guard || return 1
        state "USB permitido por seguridad: ${why:-USB crítico no verificable}"
        return 0
    fi
    [[ $(restricted) == "$target" ]] || return 0
    if ! systemctl start "$GUARD"; then stop_guard; return 1; fi
    for attempt in 1 2 3; do
        if timeout 2s usbguard list-devices >/dev/null 2>&1; then ready=1; break; fi
        sleep 0.2
    done
    if (( ! ready )); then log 'USBGuard no responde'; stop_guard; return 1; fi
    if [[ $(restricted) != "$target" ]]; then stop_guard; state 'USB permitido'; else state "USB restringido: $target"; fi
}
set_users() {
    local tmp
    tmp=$(mktemp "$CONF/.users.XXXXXX")
    if ! awk '
        {sub(/\r$/, ""); sub(/#.*/, ""); gsub(/^[[:space:]]+|[[:space:]]+$/, "")}
        NF {
            if ($0 !~ /^[A-Za-z_][A-Za-z0-9_.-]*[$]?$/ || $0=="root") {bad=1; next}
            if (!seen[$0]++) print
        }
        END {exit bad}
    ' > "$tmp"; then rm -f "$tmp"; echo 'Lista inválida; se conserva la anterior' >&2; return 1; fi
    mv -fT "$tmp" "$USERS"
    reconcile
}
main() {
    [[ $EUID -eq 0 ]] || exit 1
    install -d -m 0700 "$RUN"
    if [[ ${1:-} == --restore ]]; then restore; return; fi
    exec 9>"$RUN/controller.lock"
    flock -w 25 9
    case ${1:---check} in
        --check) reconcile;;
        --users) set_users;;
        --disable)
            touch "$CONF/disabled"
            systemctl disable --now "$TIMER" || log 'No se pudo detener el timer'
            stop_guard force
            state 'USB permitido: deshabilitado';;
        --enable)
            rm -f "$CONF/disabled"
            systemctl enable --now "$TIMER"
            reconcile;;
        --status)
            cat "$RUN/state" 2>/dev/null || :
            systemctl is-active "$TIMER" || :
            printf 'Usuario objetivo actual: %s\n' "$(restricted)"
            [[ ! -e $CONF/disabled ]] || echo 'Deshabilitado persistentemente';;
        *) echo "Uso: $0 --check|--users|--enable|--disable|--status" >&2; exit 2;;
    esac
}
[[ ${BASH_SOURCE[0]} != "$0" ]] || main "$@"
CONTROLLER
bash -n "$tmp"
chmod 0755 "$tmp"
chown root:root "$tmp"
mv -fT "$tmp" "$CTRL"

cat > "/etc/systemd/system/$GUARD" <<'UNIT'
[Unit]
Description=USBGuard temporal de cuentas de examen
After=systemd-udevd.service systemd-logind.service
PartOf=exam-usb-restrict.timer
ConditionPathExists=!/etc/exam-usb-restrict/disabled
ConditionPathExists=!/run/exam-usb-restrict/installing

[Service]
Type=forking
PIDFile=/run/usbguard.pid
ExecStartPre=/usr/bin/install -d -m 0700 /run/exam-usb-restrict
ExecStartPre=/usr/bin/touch /run/exam-usb-restrict/engaged
ExecStart=/usr/sbin/usbguard-daemon -f -s -c /etc/exam-usb-restrict/daemon.conf
ExecStopPost=/usr/local/sbin/exam-usb-restrict --restore
Restart=no
TimeoutStartSec=10s
TimeoutStopSec=10s
KillMode=control-group
UMask=0077
UNIT
cat > "/etc/systemd/system/$CHECK" <<'UNIT'
[Unit]
Description=Comprobar sesión activa y aplicar restricción USB
After=systemd-logind.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/exam-usb-restrict --check
TimeoutStartSec=90s
UMask=0077
UNIT
cat > "/etc/systemd/system/$TIMER" <<'UNIT'
[Unit]
Description=Comprobar el usuario local activo cada segundo

[Timer]
OnBootSec=2s
OnUnitInactiveSec=1s
AccuracySec=100ms
Unit=exam-usb-restrict.service

[Install]
WantedBy=timers.target
UNIT
chmod 0644 "/etc/systemd/system/$GUARD" "/etc/systemd/system/$CHECK" "/etc/systemd/system/$TIMER"
systemd-analyze verify "/etc/systemd/system/$GUARD" "/etc/systemd/system/$CHECK" "/etc/systemd/system/$TIMER"
systemctl daemon-reload
rm -f "$RUN/installing"
if [[ ! -e $CONF/disabled ]]; then
    systemctl enable --now "$TIMER"
    systemctl start --no-block "$CHECK"
else
    echo "Se conserva la deshabilitación. Reactivar con $CTRL --enable"
fi
ok=1
echo "Instalado. Lista: $CONF/restricted_users.conf"
