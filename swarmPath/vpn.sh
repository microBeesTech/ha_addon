#!/bin/bash
set -u

API_URL="https://backend.swarmpath.microbees.com/provisioning/ovpn"

# Tutto quello che ci identifica va in /data perché /data è persistente nell'add-on
IDENTITY_DIR="/data"
mkdir -p "$IDENTITY_DIR"

CSR_FILE="$IDENTITY_DIR/device.csr"
KEY_FILE="$IDENTITY_DIR/device.key"
OVPN_FILE="$IDENTITY_DIR/client.ovpn"

# Colori per log leggibili
RED="\033[1;31m"
YELLOW="\033[1;33m"
GREEN="\033[1;32m"
CYAN="\033[1;36m"
RESET="\033[0m"

# --- Funzione per ottenere MAC address host o custom ---
get_host_mac() {
    # Se l'utente ha passato MAC_ADDRESS come env (dall'addon config), usiamo quello
    if [ -n "${MAC_ADDRESS:-}" ]; then
        echo "$MAC_ADDRESS"
        return
    fi

    # Proviamo l'interfaccia usata per uscire su Internet
    IFACE=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
    if [ -n "$IFACE" ] && [ -e "/sys/class/net/$IFACE/address" ]; then
        MAC=$(cat "/sys/class/net/$IFACE/address" 2>/dev/null)
        if echo "$MAC" | grep -Eq '^[0-9a-fA-F]{2}(:[0-9a-fA-F]{2}){5}$' && [ "$MAC" != "00:00:00:00:00:00" ]; then
            echo "$MAC"
            return
        fi
    fi

    # Fallback interfacce note
    for CAND in eno1 eno0 enp1s0 enp2s0 eth0 eth1 wlan0 wlan1; do
        if [ -e "/sys/class/net/$CAND/address" ]; then
            MAC=$(cat "/sys/class/net/$CAND/address" 2>/dev/null)
            if echo "$MAC" | grep -Eq '^[0-9a-fA-F]{2}(:[0-9a-fA-F]{2}){5}$' && [ "$MAC" != "00:00:00:00:00:00" ]; then
                echo "$MAC"
                return
            fi
        fi
    done

    echo ""
}

# --- Genera CSR solo se NON esiste già ---
generate_csr_once() {
    # Caso 1: esistono già sia CSR che KEY -> li teniamo, NON rigeneriamo
    if [ -f "$CSR_FILE" ] && [ -s "$CSR_FILE" ] && [ -f "$KEY_FILE" ] && [ -s "$KEY_FILE" ]; then
        # Silenzioso: non stampiamo nulla
        return 0
    fi

    # Caso 2: stato incoerente (esiste solo uno dei due file)
    if { [ -f "$CSR_FILE" ] && [ -s "$CSR_FILE" ]; } && { [ ! -f "$KEY_FILE" ] || [ ! -s "$KEY_FILE" ]; }; then
        echo -e "${RED}Esiste $CSR_FILE ma manca/è vuoto $KEY_FILE in $IDENTITY_DIR.${RESET}"
        echo -e "${RED}Per sicurezza NON rigenero automaticamente.${RESET}"
        exit 1
    fi
    if { [ -f "$KEY_FILE" ] && [ -s "$KEY_FILE" ]; } && { [ ! -f "$CSR_FILE" ] || [ ! -s "$CSR_FILE" ]; }; then
        echo -e "${RED}Esiste $KEY_FILE ma manca/è vuoto $CSR_FILE in $IDENTITY_DIR.${RESET}"
        echo -e "${RED}Per sicurezza NON rigenero automaticamente.${RESET}"
        exit 1
    fi

    # Chiave RSA 2048 + CSR col CN = MAC
    # >>> QUI silenziamo completamente openssl (niente +++++ in output)
    openssl req -new -newkey rsa:2048 -nodes \
        -keyout "$KEY_FILE" -out "$CSR_FILE" \
        -subj "/CN=$MAC" >/dev/null 2>&1
    chmod 600 "$KEY_FILE"
}

# --- Invia richiesta certificato / profilo ovpn ---
post_cert_request() {
    local CSR_ESCAPED
    CSR_ESCAPED=$(awk '{printf "%s\\n", $0}' "$CSR_FILE")

    local DATA
    DATA=$(cat <<EOF
{
    "csr": "$CSR_ESCAPED",
    "macAddress": "$MAC"
}
EOF
)

    local RESPONSE BODY STATUS
    if ! RESPONSE=$(curl -sS --connect-timeout 10 --max-time 150 -w "\n%{http_code}" -X POST \
        -H "Content-Type: application/json" \
        -d "$DATA" "$API_URL"); then
        return 1
    fi

    BODY=$(echo "$RESPONSE" | head -n -1)
    STATUS=$(echo "$RESPONSE" | tail -n 1)

    echo "HTTP Status: $STATUS"

    case "$STATUS" in
        200)
            if save_profile "$BODY"; then
                echo -e "${GREEN}Config ricevuta${RESET}"
                return 0
            else
                echo -e "${YELLOW}Profilo ricevuto non valido per la chiave VPN locale.${RESET}"
                return 1
            fi
            ;;
        400|404)
            echo -e "${RED}Errore permanente. Interrompo.${RESET}"
            return 2
            ;;
        401|403|500|*)
            echo -e "${YELLOW}Errore temporaneo.${RESET}"
            return 1
            ;;
    esac
}

# --- Tempi (secondi; sovrascrivibili da env per i test) ---
MAX_RETRY="${MAX_RETRY:-10}"
RETRY_DELAY="${RETRY_DELAY:-300}"
# Ogni quanto controllare la scadenza dei certificati (default 6 ore). Si rinnova anche se
# un certificato scade prima del controllo successivo, cosi' non si resta mai senza VPN.
CERT_CHECK_INTERVAL="${CERT_CHECK_INTERVAL:-21600}"
# Ogni quanto controllare se il tunnel e' collegato (default 5 minuti)
TUNNEL_CHECK_INTERVAL="${TUNNEL_CHECK_INTERVAL:-300}"
# Dopo quanto tempo continuo senza collegamento si richiede comunque un nuovo profilo (default 30 minuti)
TUNNEL_DOWN_LIMIT="${TUNNEL_DOWN_LIMIT:-1800}"

# --- Connessione VPN ---
OVPN_PID=""
# Interfaccia di gestione di OpenVPN su socket Unix: raggiungibile solo dentro il container
MGMT_SOCK="/tmp/swarmpath-openvpn.sock"

start_vpn() {
    # >>> QUI silenziamo OpenVPN:
    # --verb 0 = massima quiete
    # >/dev/null 2>&1 = niente output a console
    # In background (non piu' exec) per poter controllare periodicamente certificati e collegamento.
    rm -f "$MGMT_SOCK"
    openvpn --config "$OVPN_FILE" --key "$KEY_FILE" --verb 0 --management "$MGMT_SOCK" unix >/dev/null 2>&1 &
    OVPN_PID=$!
}

# Ritorna 0 se OpenVPN dichiara il tunnel collegato (stato CONNECTED)
tunnel_connected() {
    [ -S "$MGMT_SOCK" ] || return 1
    printf 'state\n' | socat -t 2 - "UNIX-CONNECT:$MGMT_SOCK" 2>/dev/null | grep -q ',CONNECTED,'
}

stop_vpn() {
    if [ -n "$OVPN_PID" ] && kill -0 "$OVPN_PID" 2>/dev/null; then
        kill "$OVPN_PID" 2>/dev/null
        wait "$OVPN_PID" 2>/dev/null
    fi
    OVPN_PID=""
}

# sleep interrompibile: i segnali (stop dell'add-on) vengono gestiti subito, non a fine sleep
pause() {
    sleep "$1" &
    wait $!
}

# --- Scadenza certificati nel profilo ovpn ---
# Estrae il contenuto del blocco inline <tag>...</tag> dal profilo
extract_block() {
    awk -v tag="$1" '
        $0 ~ "<\\/" tag ">" { inside=0 }
        inside { print }
        $0 ~ "<" tag ">" { inside=1 }
    ' "${2:-$OVPN_FILE}"
}

save_profile() {
    local CANDIDATE CERT_PUBLIC_KEY LOCAL_PUBLIC_KEY
    CANDIDATE=$(mktemp "$OVPN_FILE.XXXXXX") || return 1
    if printf '%s\n' "$1" > "$CANDIDATE" &&
        ! grep -Eiq '^[[:space:]]*(<key>|(--)?key[[:space:]])' "$CANDIDATE" &&
        [ -n "$(extract_block ca "$CANDIDATE")" ] &&
        grep -qx '</ca>' "$CANDIDATE" &&
        grep -qx '</cert>' "$CANDIDATE" &&
        [ -n "$(extract_block tls-crypt-v2 "$CANDIDATE")" ] &&
        grep -qx '</tls-crypt-v2>' "$CANDIDATE" &&
        CERT_PUBLIC_KEY=$(extract_block cert "$CANDIDATE" | openssl x509 -noout -pubkey) &&
        LOCAL_PUBLIC_KEY=$(openssl pkey -in "$KEY_FILE" -pubout) &&
        [ "$CERT_PUBLIC_KEY" = "$LOCAL_PUBLIC_KEY" ] &&
        mv -f "$CANDIDATE" "$OVPN_FILE"; then
        return 0
    fi
    rm -f "$CANDIDATE"
    return 1
}

# Ritorna 0 se un certificato del profilo (cert o ca) e' scaduto, scade prima del
# prossimo controllo o non e' leggibile; 1 se e' tutto valido.
profile_expired() {
    local TAG PEM
    if [ ! -s "$OVPN_FILE" ]; then
        echo -e "${YELLOW}Profilo $OVPN_FILE assente o vuoto.${RESET}"
        return 0
    fi
    for TAG in cert ca; do
        PEM=$(extract_block "$TAG")
        if [ -z "$PEM" ]; then
            echo -e "${YELLOW}Blocco <$TAG> non trovato nel profilo.${RESET}"
            return 0
        fi
        if block_has_expired_cert "$PEM"; then
            echo -e "${YELLOW}Un certificato in <$TAG> e' scaduto, sta per scadere o non e' valido.${RESET}"
            return 0
        fi
    done
    return 1
}

# Un blocco puo' contenere una catena (es. CA + intermedio): openssl x509 legge solo
# il primo certificato, quindi li controlliamo uno per uno.
# Ritorna 0 se almeno uno e' scaduto o illeggibile (o se non ce n'e' nessuno).
block_has_expired_cert() {
    local LINE CERT="" COUNT=0
    while IFS= read -r LINE; do
        CERT+="$LINE"$'\n'
        if [ "$LINE" = "-----END CERTIFICATE-----" ]; then
            COUNT=$((COUNT+1))
            # -checkend N: esito non zero se il certificato scade entro N secondi (o non e' leggibile)
            if ! printf '%s' "$CERT" | openssl x509 -noout -checkend "$CERT_CHECK_INTERVAL" >/dev/null 2>&1; then
                return 0
            fi
            CERT=""
        fi
    done <<< "$1"
    [ "$COUNT" -eq 0 ]
}

# --- MAIN ---
MAC=$(get_host_mac)
if [ -z "$MAC" ]; then
    echo -e "${RED}Impossibile recuperare MAC address${RESET}"
    exit 1
fi
echo -e "${CYAN}MAC rilevato:${RESET} $MAC"

generate_csr_once

# Richiede il profilo con gli stessi tentativi di sempre (10 x 5 minuti).
# Ritorna 0 se il profilo e' arrivato, 2 per errore permanente (400/404), 1 a tentativi esauriti.
# Il profilo su disco viene sostituito solo in caso di successo.
request_profile() {
    local RETRY=0 CODE
    while [ $RETRY -lt $MAX_RETRY ]; do
        post_cert_request
        CODE=$?
        if [ $CODE -eq 0 ]; then
            return 0
        fi
        if [ $CODE -eq 2 ]; then
            echo -e "${RED}Errore permanente dal provisioning.${RESET}"
            return 2
        fi

        RETRY=$((RETRY+1))
        if [ $RETRY -lt $MAX_RETRY ]; then
            echo -e "${YELLOW}Tentativo fallito. Attendo 5 minuti prima di riprovare...${RESET}"
            pause "$RETRY_DELAY"
        fi
    done

    echo -e "${RED}Tentativi esauriti dopo $MAX_RETRY iterazioni.${RESET}"
    return 1
}

# Rinnovo durante il funzionamento: se il provisioning non risponde, si riparte col profilo
# attuale e si riprova al controllo successivo (l'add-on non si ferma).
renew_profile() {
    echo -e "${CYAN}Richiedo un nuovo certificato ($1).${RESET}"
    stop_vpn
    if request_profile; then
        echo -e "${GREEN}Nuovo profilo ricevuto.${RESET}"
    else
        echo -e "${YELLOW}Rinnovo non riuscito: riavvio la VPN col profilo attuale e riprovo piu' tardi.${RESET}"
    fi
    start_vpn
    DOWN_SINCE=$SECONDS
    LAST_CERT_CHECK=$SECONDS
}

# Allo stop dell'add-on chiudiamo anche openvpn (non e' piu' in exec)
trap 'stop_vpn; kill $(jobs -p) 2>/dev/null; exit 0' TERM INT

# All'avvio, come prima: senza profilo l'add-on si ferma
if ! request_profile; then
    echo -e "${RED}Impossibile ottenere il profilo. Esco.${RESET}"
    exit 1
fi
start_vpn
DOWN_SINCE=$SECONDS      # da quando il tunnel non risulta collegato
LAST_CERT_CHECK=$SECONDS

while true; do
    sleep "$TUNNEL_CHECK_INTERVAL" &
    SLEEP_PID=$!
    wait -n "$OVPN_PID" "$SLEEP_PID"

    # openvpn terminato da solo: usciamo come prima (con exec l'add-on si fermava)
    if ! kill -0 "$OVPN_PID" 2>/dev/null; then
        kill "$SLEEP_PID" 2>/dev/null
        wait "$OVPN_PID"
        STATUS=$?
        echo -e "${RED}OpenVPN terminato (exit $STATUS).${RESET}"
        exit "$STATUS"
    fi

    if tunnel_connected; then
        DOWN_SINCE=$SECONDS
    elif [ $((SECONDS - DOWN_SINCE)) -ge "$TUNNEL_DOWN_LIMIT" ]; then
        renew_profile "tunnel non collegato da almeno $TUNNEL_DOWN_LIMIT secondi"
        continue
    fi

    if [ $((SECONDS - LAST_CERT_CHECK)) -ge "$CERT_CHECK_INTERVAL" ]; then
        LAST_CERT_CHECK=$SECONDS
        if profile_expired; then
            renew_profile "certificato scaduto o in scadenza"
        fi
    fi
done
