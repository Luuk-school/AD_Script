#!/usr/bin/env bash

set -Eeuo pipefail

# ============================================================
# Fontys Sem4 - Netwerk Startup
# Combineert Active Directory Domain Join en Wazuh Agent setup.
# ============================================================

echo Starting sript
apt-get update
apt-get upgrade -y

# Vaste omgeving
readonly DOMAIN="secure.localnet"
readonly REALM="${DOMAIN^^}"
readonly WAZUH_MANAGER="192.168.100.3"
readonly WAZUH_AGENT_VERSION="4.14.10-1"
readonly WAZUH_CONFIG="/var/ossec/etc/ossec.conf"
readonly WAZUH_KEYRING="/usr/share/keyrings/wazuh.gpg"
readonly WAZUH_REPO="/etc/apt/sources.list.d/wazuh.list"
readonly LOG_FILE="/var/log/sem4_network_startup.log"

CURRENT_STEP="start"
DOMAIN_WAS_ALREADY_JOINED=false
DOMAIN_JOINED_BY_SCRIPT=false
WAZUH_AGENT_WAS_ALREADY_INSTALLED=false
KRB5_UPDATED=""
SUDOERS_TMP=""
KEY_DOWNLOAD_TMP=""
KEY_DEARMOR_TMP=""
REPO_TMP=""

cleanup() {
    [[ -n "$KRB5_UPDATED" ]] && rm -f "$KRB5_UPDATED" || true
    [[ -n "$SUDOERS_TMP" ]] && rm -f "$SUDOERS_TMP" || true
    [[ -n "$KEY_DOWNLOAD_TMP" ]] && rm -f "$KEY_DOWNLOAD_TMP" || true
    [[ -n "$KEY_DEARMOR_TMP" ]] && rm -f "$KEY_DEARMOR_TMP" || true
    [[ -n "$REPO_TMP" ]] && rm -f "$REPO_TMP" || true
    return 0
}

report_error() {
    local status="$1"
    trap - ERR
    echo
    echo "[FOUT] Het script is gestopt tijdens: ${CURRENT_STEP}. (exitcode ${status})" >&2
    echo "Controleer de melding hierboven en het logbestand: ${LOG_FILE}" >&2
    exit "$status"
}

fail() {
    echo "[FOUT] ${CURRENT_STEP}: $*" >&2
    echo "Controleer de melding hierboven en het logbestand: ${LOG_FILE}" >&2
    exit 1
}

trap cleanup EXIT
trap 'report_error "$?"' ERR

# ============================================================
# STRIDE - toegepaste beveiligingsmaatregelen
# S - Spoofing: domain join vereist een AD-account en Kerberos-authenticatie.
#     De Wazuh-agent gebruikt het vast ingestelde manageradres.
# T - Tampering: Wazuh-pakketten komen via HTTPS uit de GPG-ondertekende
#     repository. Configuraties worden gecontroleerd voordat services starten.
# R - Repudiation: uitvoer wordt gelogd met datum/tijd; wachtwoorden worden
#     niet opgeslagen of bewust naar het logbestand geschreven.
# I - Information Disclosure: het logbestand is alleen leesbaar voor root.
#     AD-wachtwoorden worden interactief ingevoerd en niet in het script gezet.
# D - Denial of Service: bestaande domain- en agentinstallaties worden niet
#     opnieuw geïnstalleerd. Bij fouten stopt het script met een duidelijke melding.
# E - Elevation of Privilege: het script vereist root; sudo-rechten worden
#     alleen aan GG_IT toegekend en met visudo gecontroleerd.
# ============================================================

if [[ "$EUID" -ne 0 ]]; then
    echo "Voer dit script uit met sudo, bijvoorbeeld: sudo bash $0" >&2
    exit 1
fi

if ! command -v apt-get >/dev/null 2>&1; then
    echo "Dit script vereist een Debian-based systeem met apt-get." >&2
    exit 1
fi

# Maak een afgeschermd logbestand. Er wordt geen shell-tracing gebruikt,
# zodat ingevoerde wachtwoorden niet door set -x in logs terechtkomen.
umask 077
touch "$LOG_FILE"
chmod 0600 "$LOG_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1

# Elke logregel krijgt een tijdstempel.
log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

is_domain_joined() {
    command -v realm >/dev/null 2>&1 || return 1
    realm list --name-only 2>/dev/null \
        | tr '[:upper:]' '[:lower:]' \
        | grep -Fxq "$DOMAIN"
}

is_wazuh_agent_installed() {
    dpkg-query -W -f='${Status}\n' wazuh-agent 2>/dev/null \
        | grep -qx 'install ok installed'
}

log "=============================================="
log " Ubuntu Active Directory + Wazuh Startup"
log " Active Directory: ${DOMAIN}"
log " Wazuh Manager:    ${WAZUH_MANAGER}"
log "=============================================="
log "STRIDE-maatregelen zijn opgenomen in dit script."

# ------------------------------------------------------------
# 1. Active Directory: alleen joinen wanneer nodig
# ------------------------------------------------------------
CURRENT_STEP="Active Directory controleren"

if is_domain_joined; then
    DOMAIN_WAS_ALREADY_JOINED=true
    log "[OK] Deze machine is al lid van ${DOMAIN}. Domain join wordt overgeslagen."
else
    log "[INFO] De domain-koppeling met ${DOMAIN} is nog niet aangetoond."
    log "[1/2] Benodigde Active Directory-pakketten installeren..."

    CURRENT_STEP="Active Directory-pakketten installeren"
    apt-get update
    apt-get install -y \
        realmd \
        sssd \
        sssd-ad \
        sssd-tools \
        libnss-sss \
        libpam-sss \
        adcli \
        samba-common-bin \
        krb5-user \
        dnsutils \
        sudo

    # Als realmd pas zojuist is geïnstalleerd, controleer dan opnieuw.
    # Zo wordt een bestaande koppeling alsnog herkend en niet opnieuw gejoined.
    if is_domain_joined; then
        DOMAIN_WAS_ALREADY_JOINED=true
        log "[OK] Na controle blijkt deze machine al lid van ${DOMAIN}. Domain join wordt overgeslagen."
    else
        CURRENT_STEP="AD-account invoeren"
        AD_USER=""
        while [[ -z "$AD_USER" ]]; do
            read -r -p "AD-account voor de domain join: " AD_USER
            if [[ -z "$AD_USER" ]]; then
                echo "Het AD-account mag niet leeg zijn."
            fi
        done

        log "Domain: ${DOMAIN}"
        log "Kerberos realm: ${REALM}"
        log "AD-account: ${AD_USER}"
        log "Het wachtwoord wordt straks interactief door realm gevraagd."

        CURRENT_STEP="tijdzone instellen"
        log "Tijdzone instellen op Europe/Amsterdam..."
        timedatectl set-timezone Europe/Amsterdam

        CURRENT_STEP="NTP-synchronisatie inschakelen"
        if timedatectl set-ntp true; then
            log "[OK] Automatische NTP-synchronisatie ingeschakeld."
        else
            fail "Automatische NTP-synchronisatie kon niet worden ingeschakeld."
        fi

        # Kerberos configureren met backup van de bestaande configuratie.
        CURRENT_STEP="Kerberos configureren"
        KRB5_CONFIG="/etc/krb5.conf"
        log "Kerberos configureren..."

        if [[ -f "$KRB5_CONFIG" ]]; then
            BACKUP="${KRB5_CONFIG}.bak.$(date +%Y%m%d%H%M%S)"
            cp -a "$KRB5_CONFIG" "$BACKUP"
            log "Backup gemaakt: ${BACKUP}"
        else
            touch "$KRB5_CONFIG"
            chmod 0644 "$KRB5_CONFIG"
        fi

        KRB5_UPDATED="$(mktemp)"
        awk -v realm="$REALM" -v domain="$DOMAIN" '
            function add_libdefaults() {
                if (!lib_default_realm) {
                    print "    default_realm = " realm
                    lib_default_realm = 1
                }
                if (!lib_dns_lookup_realm) {
                    print "    dns_lookup_realm = false"
                    lib_dns_lookup_realm = 1
                }
                if (!lib_dns_lookup_kdc) {
                    print "    dns_lookup_kdc = true"
                    lib_dns_lookup_kdc = 1
                }
                if (!lib_rdns) {
                    print "    rdns = false"
                    lib_rdns = 1
                }
                if (!lib_ticket_lifetime) {
                    print "    ticket_lifetime = 24h"
                    lib_ticket_lifetime = 1
                }
                if (!lib_forwardable) {
                    print "    forwardable = true"
                    lib_forwardable = 1
                }
            }
            function add_domain_realm() {
                if (!domain_realm_short) {
                    print "    ." domain " = " realm
                    domain_realm_short = 1
                }
                if (!domain_realm_full) {
                    print "    " domain " = " realm
                    domain_realm_full = 1
                }
            }
            BEGIN { section = "" }
            {
                lower = tolower($0)
                if (lower ~ /^[[:space:]]*\[[^]]+\][[:space:]]*$/) {
                    if (section == "libdefaults") add_libdefaults()
                    if (section == "domain_realm") add_domain_realm()
                    section = lower
                    sub(/^[[:space:]]*\[/, "", section)
                    sub(/\][[:space:]]*$/, "", section)
                    print
                    next
                }

                if (section == "libdefaults" && lower !~ /^[[:space:]]*#/) {
                    if (lower ~ /^[[:space:]]*default_realm[[:space:]]*=/) {
                        print "    default_realm = " realm
                        lib_default_realm = 1
                        next
                    }
                    if (lower ~ /^[[:space:]]*dns_lookup_realm[[:space:]]*=/) {
                        print "    dns_lookup_realm = false"
                        lib_dns_lookup_realm = 1
                        next
                    }
                    if (lower ~ /^[[:space:]]*dns_lookup_kdc[[:space:]]*=/) {
                        print "    dns_lookup_kdc = true"
                        lib_dns_lookup_kdc = 1
                        next
                    }
                    if (lower ~ /^[[:space:]]*rdns[[:space:]]*=/) {
                        print "    rdns = false"
                        lib_rdns = 1
                        next
                    }
                    if (lower ~ /^[[:space:]]*ticket_lifetime[[:space:]]*=/) {
                        print "    ticket_lifetime = 24h"
                        lib_ticket_lifetime = 1
                        next
                    }
                    if (lower ~ /^[[:space:]]*forwardable[[:space:]]*=/) {
                        print "    forwardable = true"
                        lib_forwardable = 1
                        next
                    }
                }

                if (section == "domain_realm" && lower !~ /^[[:space:]]*#/) {
                    if (lower ~ "^[[:space:]]*\\." tolower(domain) "[[:space:]]*=") {
                        print "    ." domain " = " realm
                        domain_realm_short = 1
                        next
                    }
                    if (lower ~ "^[[:space:]]*" tolower(domain) "[[:space:]]*=") {
                        print "    " domain " = " realm
                        domain_realm_full = 1
                        next
                    }
                }

                print
            }
            END {
                if (section == "libdefaults") add_libdefaults()
                if (section == "domain_realm") add_domain_realm()
                if (!lib_default_realm && !lib_dns_lookup_realm &&
                    !lib_dns_lookup_kdc && !lib_rdns &&
                    !lib_ticket_lifetime && !lib_forwardable) {
                    print "[libdefaults]"
                    add_libdefaults()
                }
                if (!domain_realm_short && !domain_realm_full) {
                    print "[domain_realm]"
                    add_domain_realm()
                }
            }
        ' "$KRB5_CONFIG" > "$KRB5_UPDATED"

        install -m 0644 "$KRB5_UPDATED" "$KRB5_CONFIG"
        rm -f "$KRB5_UPDATED"
        KRB5_UPDATED=""
        log "[OK] Kerberos-configuratie gecontroleerd en bijgewerkt."

        CURRENT_STEP="Active Directory ontdekken"
        log "Active Directory controleren..."
        if ! realm discover "$DOMAIN"; then
            echo
            echo "[FOUT] Active Directory ${DOMAIN} is niet gevonden."
            echo "Controleer of DNS naar de Active Directory DNS-server verwijst."
            if command -v resolvectl >/dev/null 2>&1; then
                resolvectl status || true
            fi
            exit 1
        fi
        log "[OK] Active Directory gevonden."

        CURRENT_STEP="domain join"
        echo
        echo "De machine wordt toegevoegd aan ${DOMAIN}."
        echo "Voer het wachtwoord in wanneer realm daarom vraagt."
        realm join --verbose --user="$AD_USER" "$DOMAIN"

        CURRENT_STEP="PAM en SSSD configureren"
        log "PAM en SSSD configureren..."
        pam-auth-update --enable mkhomedir
        systemctl enable --now sssd
        systemctl restart sssd

        CURRENT_STEP="sudo-rechten voor GG_IT configureren"
        AD_GROUP="GG_IT@${DOMAIN}"
        SUDOERS_FILE="/etc/sudoers.d/gg_it"
        log "Controleren of AD-groep ${AD_GROUP} bestaat..."

        if ! getent group "$AD_GROUP" >/dev/null; then
            fail "AD-groep ${AD_GROUP} is niet gevonden. Er is geen sudoers-regel aangemaakt."
        fi

        SUDOERS_TMP="$(mktemp)"
        printf '%%%s@%s ALL=(ALL:ALL) ALL\n' "GG_IT" "$DOMAIN" > "$SUDOERS_TMP"
        chmod 0440 "$SUDOERS_TMP"

        if ! visudo -cf "$SUDOERS_TMP"; then
            fail "Ongeldige sudoers-configuratie voor GG_IT."
        fi

        install -m 0440 "$SUDOERS_TMP" "$SUDOERS_FILE"
        rm -f "$SUDOERS_TMP"
        SUDOERS_TMP=""
        log "[OK] Sudo-rechten toegekend aan ${AD_GROUP}."

        CURRENT_STEP="Active Directory join controleren"
        if ! is_domain_joined; then
            fail "De domain join is uitgevoerd, maar ${DOMAIN} wordt niet teruggevonden in realm list."
        fi

        DOMAIN_JOINED_BY_SCRIPT=true
        log "[OK] Linux-server is gekoppeld aan ${DOMAIN}."

        if id "$AD_USER" >/dev/null 2>&1; then
            log "[OK] AD-gebruiker ${AD_USER} is gevonden."
        else
            log "[WAARSCHUWING] Domain join is gelukt, maar gebruiker ${AD_USER} is niet gevonden via id."
        fi
    fi
fi

# Controleer altijd dat AD gereed is voordat Wazuh wordt behandeld.
CURRENT_STEP="Active Directory eindcontrole"
if ! is_domain_joined; then
    fail "De Linux-server is niet gekoppeld aan ${DOMAIN}. Wazuh wordt niet geïnstalleerd."
fi
log "[OK] Active Directory-koppeling met ${DOMAIN} is bevestigd."

# ------------------------------------------------------------
# 2. Wazuh Agent: installeren of bestaande installatie controleren
# ------------------------------------------------------------
CURRENT_STEP="Wazuh Agent controleren"

if is_wazuh_agent_installed; then
    WAZUH_AGENT_WAS_ALREADY_INSTALLED=true
    log "[OK] Wazuh Agent is al geïnstalleerd. De installatie wordt overgeslagen."
else
    log "[INFO] Wazuh Agent is nog niet geïnstalleerd. Installatie wordt gestart."

    CURRENT_STEP="Wazuh-afhankelijkheden installeren"
    log "[1/6] Benodigde pakketten installeren..."
    apt-get update
    apt-get install -y curl gnupg apt-transport-https ca-certificates

    CURRENT_STEP="Wazuh signing key installeren"
    log "[2/6] Wazuh signing key installeren..."
    KEY_DOWNLOAD_TMP="$(mktemp)"
    KEY_DEARMOR_TMP="$(mktemp)"
    curl -fsSL https://packages.wazuh.com/key/GPG-KEY-WAZUH -o "$KEY_DOWNLOAD_TMP"
    gpg --dearmor --yes -o "$KEY_DEARMOR_TMP" "$KEY_DOWNLOAD_TMP"
    chmod 0644 "$KEY_DEARMOR_TMP"
    install -D -m 0644 "$KEY_DEARMOR_TMP" "$WAZUH_KEYRING"

    CURRENT_STEP="Wazuh repository toevoegen"
    log "[3/6] Wazuh repository toevoegen..."
    REPO_TMP="$(mktemp)"
    printf '%s\n' \
        "deb [signed-by=${WAZUH_KEYRING}] https://packages.wazuh.com/4.x/apt/ stable main" \
        > "$REPO_TMP"
    install -m 0644 "$REPO_TMP" "$WAZUH_REPO"

    CURRENT_STEP="Wazuh Agent installeren"
    log "[4/6] Wazuh Agent versie ${WAZUH_AGENT_VERSION} installeren..."
    apt-get update
    apt-get install -y "wazuh-agent=${WAZUH_AGENT_VERSION}"
fi

CURRENT_STEP="Wazuh Manager configureren"
log "[5/6] Wazuh Manager-configuratie controleren..."

if [[ ! -f "$WAZUH_CONFIG" ]]; then
    fail "Wazuh-configuratiebestand niet gevonden: ${WAZUH_CONFIG}"
fi

if grep -q 'MANAGER_IP' "$WAZUH_CONFIG"; then
    echo
    echo "=================================="
    echo " CONFIGURATIEFOUT GEVONDEN"
    echo "=================================="
    echo "De Wazuh-configuratie bevat nog de standaardwaarde MANAGER_IP."
    echo "De agent kan daardoor niet verbinden met de juiste manager."
    echo "Het manageradres wordt ingesteld op: ${WAZUH_MANAGER}"
    echo
    read -r -p "Wil je deze aanpassing uitvoeren? (j/n): " RESPONSE

    case "$RESPONSE" in
        j|J|ja|JA|y|Y|yes|YES)
            BACKUP="${WAZUH_CONFIG}.bak.$(date +%Y%m%d%H%M%S)"
            cp -a "$WAZUH_CONFIG" "$BACKUP"
            sed -i "s/MANAGER_IP/${WAZUH_MANAGER}/g" "$WAZUH_CONFIG"
            log "[OK] Manageradres aangepast. Backup gemaakt: ${BACKUP}"
            ;;
        *)
            fail "Configuratie niet aangepast. Wazuh-installatie afgebroken."
            ;;
    esac
else
    log "Geen MANAGER_IP-placeholder gevonden."
    if ! grep -Fq "<address>${WAZUH_MANAGER}</address>" "$WAZUH_CONFIG"; then
        fail "Het ingestelde manageradres ${WAZUH_MANAGER} is niet gevonden in ${WAZUH_CONFIG}."
    fi
    log "[OK] Manageradres is al correct ingesteld."
fi

CURRENT_STEP="Wazuh-configuratie testen"
if ! grep -Fq "<address>${WAZUH_MANAGER}</address>" "$WAZUH_CONFIG"; then
    fail "Manageradres kon niet correct worden ingesteld."
fi
if grep -q 'MANAGER_IP' "$WAZUH_CONFIG"; then
    fail "Er staat nog een MANAGER_IP-placeholder in de Wazuh-configuratie."
fi

if [[ ! -x /var/ossec/bin/wazuh-agentd ]]; then
    fail "Wazuh-agentd is niet gevonden of niet uitvoerbaar."
fi
/var/ossec/bin/wazuh-agentd -t
log "[OK] Wazuh-configuratie is geldig."

CURRENT_STEP="Wazuh Agent inschakelen"
log "[6/6] Wazuh Agent inschakelen..."
systemctl daemon-reload
systemctl enable wazuh-agent
systemctl restart wazuh-agent

CURRENT_STEP="Wazuh Agent controleren"
if ! systemctl is-active --quiet wazuh-agent; then
    systemctl --no-pager status wazuh-agent || true
    fail "Wazuh Agent is niet actief na het starten."
fi

# Voorkom ongewenste automatische upgrades, zoals in het oorspronkelijke script.
apt-mark hold wazuh-agent
log "[OK] Wazuh Agent is actief en staat op hold tegen ongewenste upgrades."
systemctl --no-pager status wazuh-agent

# ------------------------------------------------------------
# 3. Eindresultaat en STRIDE-overzicht
# ------------------------------------------------------------
CURRENT_STEP="eindcontrole"

echo
echo "=================================================="
echo " STARTUP SCRIPT AFGEROND"
echo "=================================================="
echo "Active Directory: ${DOMAIN}"
echo "Wazuh Manager:    ${WAZUH_MANAGER}"
echo

if [[ "$DOMAIN_WAS_ALREADY_JOINED" == true && "$WAZUH_AGENT_WAS_ALREADY_INSTALLED" == true ]]; then
    echo "[OK] Beide onderdelen waren al aanwezig:"
    echo "     De Linux-server was al lid van ${DOMAIN}."
    echo "     De Wazuh Agent was al geïnstalleerd."
    echo "     Beide onderdelen zijn gecontroleerd."
elif [[ "$DOMAIN_JOINED_BY_SCRIPT" == true && "$WAZUH_AGENT_WAS_ALREADY_INSTALLED" == true ]]; then
    echo "[OK] Domain join is uitgevoerd; de Wazuh Agent was al geïnstalleerd en is gecontroleerd."
elif [[ "$DOMAIN_WAS_ALREADY_JOINED" == true ]]; then
    echo "[OK] Bestaande domain-koppeling is behouden; Wazuh Agent is geïnstalleerd en gecontroleerd."
else
    echo "[OK] Linux-server is aan het domain toegevoegd en de Wazuh Agent is gecontroleerd."
fi

echo "Logbestand: ${LOG_FILE}"
echo "=================================================="
