
#!/usr/bin/env bash

# ==========================================================
# Script: ScriptInstalaQt6.sh
# Descripcion: Instalacion remota de Qt6 en Ubuntu 24.04
# Metodo: SSH + ejecucion paralela
# Autor: Javier García Bethencourt
# ==========================================================

set -u

PARALELO=6
SSH_TIMEOUT=6

if [[ $# -eq 0 ]]; then
    echo "Uso: $0 equipo1 equipo2 equipo3 ..."
    echo "Ejemplo: $0 p106-00 p106-11 p106-12"
    exit 1
fi

EQUIPOS=("$@")
TOTAL=${#EQUIPOS[@]}

TEMP_DIR=$(mktemp -d)
declare -a PIDS=()
declare -a HOSTS=()

OK=0
ERROR=0

# ----------------------------------------------------------
# Confirmacion
# ----------------------------------------------------------

echo
echo "=================================================="
echo " INSTALACION ENTORNO DE DESARROLLO QT6"
echo "=================================================="
echo
echo "Equipos seleccionados: $TOTAL"
printf '  - %s\n' "${EQUIPOS[@]}"
echo
echo "Instalaciones simultaneas: $PARALELO"
echo

read -r -p "¿Deseas continuar? (Y/N): " RESPUESTA

if [[ ! "$RESPUESTA" =~ ^[Yy]$ ]]; then
    echo "Operacion cancelada."
    rm -rf "$TEMP_DIR"
    exit 0
fi

# ----------------------------------------------------------
# Funcion de instalacion remota
# ----------------------------------------------------------

instalar_qt6() {

    local HOST="$1"

    ssh \
        -o BatchMode=yes \
        -o ConnectTimeout="$SSH_TIMEOUT" \
        -o ServerAliveInterval=10 \
        "$HOST" 'bash -s' <<'REMOTE'

set -e

echo "Comprobando sistema operativo..."

if [[ ! -f /etc/os-release ]]; then
    echo "ERROR: No se encuentra /etc/os-release"
    exit 1
fi

source /etc/os-release

if [[ "$ID" != "ubuntu" || "$VERSION_ID" != "24.04" ]]; then
    echo "ERROR: Se requiere Ubuntu 24.04."
    echo "Sistema detectado: $PRETTY_NAME"
    exit 1
fi

echo "Sistema detectado: $PRETTY_NAME"

# Comprobar privilegios sudo
if ! sudo -n true 2>/dev/null; then
    echo "ERROR: El usuario SSH necesita permisos sudo sin contraseña."
    exit 1
fi

echo "Actualizando repositorios..."

sudo -n apt-get update

echo "Instalando entorno Qt6..."

export DEBIAN_FRONTEND=noninteractive

sudo -n apt-get install -y \
    build-essential \
    cmake \
    ninja-build \
    gdb \
    git \
    qtcreator \
    qt6-base-dev \
    qt6-base-dev-tools \
    qt6-tools-dev \
    qt6-tools-dev-tools \
    qt6-declarative-dev \
    qt6-declarative-dev-tools

echo "Comprobando instalacion..."

if command -v qtcreator >/dev/null 2>&1; then
    echo "Qt Creator: $(command -v qtcreator)"
else
    echo "ERROR: Qt Creator no encontrado."
    exit 1
fi

echo "INSTALACION FINALIZADA CORRECTAMENTE."

REMOTE
}

# ----------------------------------------------------------
# Ejecucion por lotes
# ----------------------------------------------------------

echo
echo "Iniciando instalaciones..."
echo

for ((i=0; i<TOTAL; i+=PARALELO)); do

    PIDS=()
    HOSTS=()

    FIN=$((i + PARALELO))
    (( FIN > TOTAL )) && FIN=$TOTAL

    echo "Procesando equipos $((i+1)) - $FIN de $TOTAL"

    for ((j=i; j<FIN; j++)); do

        HOST="${EQUIPOS[$j]}"
        LOG="$TEMP_DIR/$HOST.log"

        echo "  Lanzando: $HOST"

        instalar_qt6 "$HOST" > "$LOG" 2>&1 &
        
        PIDS+=("$!")
        HOSTS+=("$HOST")

    done

    # Esperar a que termine el lote completo

    for j in "${!PIDS[@]}"; do

        HOST="${HOSTS[$j]}"

        if wait "${PIDS[$j]}"; then
            echo "[OK]    $HOST"
            ((OK++))
        else
            echo "[ERROR] $HOST"
            ((ERROR++))
        fi

    done

    echo

done

# ----------------------------------------------------------
# Informe final
# ----------------------------------------------------------

echo
echo "=================================================="
echo " INFORME FINAL"
echo "=================================================="
echo
echo "Equipos procesados: $TOTAL"
echo "Correctos:          $OK"
echo "Fallidos:           $ERROR"
echo

if (( ERROR > 0 )); then

    echo "Equipos con errores:"
    echo

    for HOST in "${EQUIPOS[@]}"; do
        if grep -q "ERROR" "$TEMP_DIR/$HOST.log" 2>/dev/null; then
            echo "----- $HOST -----"
            cat "$TEMP_DIR/$HOST.log"
            echo
        fi
    done

    echo "Consulta los registros para revisar los errores."
fi

rm -rf "$TEMP_DIR"

echo "Proceso terminado."
echo

if (( ERROR > 0 )); then
    exit 1
fi

exit 0
