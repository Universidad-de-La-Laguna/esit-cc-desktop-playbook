
#!/usr/bin/env bash

# ==========================================================
# Script: ScriptInstalaCheddar.sh
# Despliegue remoto Cheddar 3.3
# Ubuntu 24.04 - SSH + SCP
# Autor: Javier García Bethencourt
# ==========================================================

set -u

PARALELO=6
SSH_TIMEOUT=6
BASE_DIR="$(cd "$(dirname "$0")" && pwd)"

ARCHIVE="$BASE_DIR/resources/Cheddar-3.3-Linux-bin.tar.gz"
PACKAGE_URL="https://10.6.9.231/ftp/packages/Cheddar-3.3.1-Linux-bin.tar.gz"

echo "Descargando Cheddar desde el repositorio interno..."

mkdir -p "$BASE_DIR/resources"

if ! curl -k -f -L --remove-on-error \
    "$PACKAGE_URL" \
    -o "$ARCHIVE"; then

    echo "ERROR: No se pudo descargar Cheddar."
    exit 1
fi

if ! tar -tzf "$ARCHIVE" >/dev/null 2>&1; then
    echo "ERROR: El archivo descargado no es un TAR.GZ valido."
    rm -f "$ARCHIVE"
    exit 1
fi

echo "Descarga completada correctamente."

LOG_DIR="$BASE_DIR/logs-cheddar"
mkdir -p "$LOG_DIR"

if [[ $# -eq 0 ]]; then
    echo "Uso: $0 equipo1 equipo2 ..."
    exit 1
fi

if [[ ! -f "$ARCHIVE" ]]; then
    echo "ERROR: No se encuentra el archivo:"
    echo "$ARCHIVE"
    echo
    echo "Descarga Cheddar-3.3-Linux-bin.tar.gz"
    echo "y colocalo junto a este script."
    exit 1
fi

EQUIPOS=("$@")
TOTAL=${#EQUIPOS[@]}

RUN_DIR=$(mktemp -d "$LOG_DIR/cheddar-XXXXXX")

OK=0
ERROR=0
declare -a FALLIDOS=()

echo
echo "=========================================="
echo " DESPLIEGUE CHEDDAR 3.3"
echo "=========================================="
echo
echo "Archivo: $ARCHIVE"
echo "Equipos: $TOTAL"
echo "Paralelismo: $PARALELO"
echo

printf ' - %s\n' "${EQUIPOS[@]}"

echo
read -r -p "¿Deseas continuar? (Y/N): " RESP

if [[ ! "$RESP" =~ ^[Yy]$ ]]; then
    echo "Operacion cancelada."
    exit 0
fi

# ==========================================================
# INSTALACION REMOTA
# ==========================================================

instalar_cheddar() {

    local HOST="$1"
    local REMOTE_ARCHIVE="/tmp/Cheddar-3.3-Linux-bin.tar.gz"

    echo "Copiando Cheddar a $HOST..."

    scp \
        -q \
        -o BatchMode=yes \
        -o ConnectTimeout="$SSH_TIMEOUT" \
        "$ARCHIVE" "$HOST:$REMOTE_ARCHIVE" || return 1

    ssh \
        -o BatchMode=yes \
        -o ConnectTimeout="$SSH_TIMEOUT" \
        "$HOST" \
        "sudo -n bash -s -- '$REMOTE_ARCHIVE'" <<'REMOTE'

set -euo pipefail

ARCHIVE="$1"
DEST="/opt/cheddar-3.3"

echo "Comprobando Ubuntu..."

source /etc/os-release

if [[ "$ID" != "ubuntu" || "$VERSION_ID" != "24.04" ]]; then
    echo "ERROR: Se requiere Ubuntu 24.04"
    exit 1
fi

echo "Instalando Cheddar en $DEST..."

mkdir -p "$DEST"

tar -xzf "$ARCHIVE" \
    --strip-components=1 \
    -C "$DEST"

if [[ ! -f "$DEST/cheddar" ]]; then
    echo "ERROR: No se encuentra el ejecutable cheddar"
    exit 1
fi

if [[ ! -f "$DEST/cheddar.bash" ]]; then
    echo "ERROR: No se encuentra cheddar.bash"
    exit 1
fi

chmod -R a+rX "$DEST"

# Lanzador global

cat > /usr/local/bin/cheddar <<'LAUNCHER'
#!/usr/bin/env bash

cd /opt/cheddar-3.3
source ./cheddar.bash
exec ./cheddar "$@"
LAUNCHER

chmod 755 /usr/local/bin/cheddar

# Entrada en el menu de aplicaciones

cat > /usr/share/applications/cheddar.desktop <<'DESKTOP'
[Desktop Entry]
Version=1.0
Type=Application
Name=Cheddar 3.3
Comment=Real-time scheduling analysis tool
Exec=/usr/local/bin/cheddar
Icon=application-x-executable
Terminal=false
Categories=Education;Science;Development;
DESKTOP

chmod 644 /usr/share/applications/cheddar.desktop

# Comprobar dependencias

echo "Comprobando bibliotecas..."

if ldd "$DEST/cheddar" 2>/dev/null | grep -q "not found"; then
    echo "ERROR: Faltan bibliotecas:"
    ldd "$DEST/cheddar" | grep "not found"
    exit 1
fi

echo "Dependencias dinamicas comprobadas."

rm -f "$ARCHIVE"

echo "CHEDDAR INSTALADO CORRECTAMENTE."

REMOTE
}

# ==========================================================
# EJECUCION POR LOTES
# ==========================================================

for ((i=0; i<TOTAL; i+=PARALELO)); do

    PIDS=()
    HOSTS=()

    FIN=$((i + PARALELO))
    (( FIN > TOTAL )) && FIN=$TOTAL

    echo
    echo "Procesando equipos $((i+1)) - $FIN de $TOTAL"
    echo

    for ((j=i; j<FIN; j++)); do

        HOST="${EQUIPOS[$j]}"

        echo "Lanzando: $HOST"

        instalar_cheddar "$HOST" \
            > "$RUN_DIR/$HOST.log" 2>&1 &

        PIDS+=("$!")
        HOSTS+=("$HOST")

    done

    for j in "${!PIDS[@]}"; do

        HOST="${HOSTS[$j]}"

        if wait "${PIDS[$j]}"; then
            echo "[OK]    $HOST"
            ((OK++))
        else
            echo "[ERROR] $HOST"
            ((ERROR++))
            FALLIDOS+=("$HOST")
        fi

    done

done

# ==========================================================
# INFORME FINAL
# ==========================================================

echo
echo "=========================================="
echo " INFORME FINAL"
echo "=========================================="
echo
echo "Equipos procesados: $TOTAL"
echo "Correctos:          $OK"
echo "Fallidos:           $ERROR"
echo
echo "Registros: $RUN_DIR"

if (( ERROR > 0 )); then

    echo
    echo "EQUIPOS CON ERRORES:"

    for HOST in "${FALLIDOS[@]}"; do
        echo
        echo "----- $HOST -----"
        cat "$RUN_DIR/$HOST.log"
    done

fi

echo
echo "Proceso terminado."

(( ERROR == 0 ))
