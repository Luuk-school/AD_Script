#!/bin/bash

set -euo pipefail

DOMAIN=""
AD_USER=""
CURRENT_STEP="start"
KRB5_UPDATED=""
SUDOERS_TMP=""

cleanup() {
    if [[ -n "$KRB5_UPDATED" ]]; then
        rm -f "$KRB5_UPDATED"
    fi
    if [[ -n "$SUDOERS_TMP" ]]; then
        rm -f "$SUDOERS_TMP"
    fi
}

report_error() {
    local status=$?
    echo "FOUT tijdens stap: $CURRENT_STEP (exitcode $status)." >&2
    exit "$status"
}

trap cleanup EXIT
trap report_error ERR

echo "===================================="
echo " Ubuntu Active Directory Domain Join"
echo " VERGEET NIET DOMAIN IS MET HOOFDLETTERS"
echo "===================================="

# Controleren of het script als root draait
if [[ $EUID -ne 0 ]]; then
    echo "Voer dit script uit met sudo."
    exit 1
fi

# 1. Domain input
echo ""
while [[ -z "$DOMAIN" ]]; do
    read -r -p "Active Directory domain: " DOMAIN
    DOMAIN="${DOMAIN,,}"

    if [[ -z "$DOMAIN" ]]; then
        echo "FOUT: Domain mag niet leeg zijn."
    fi
done

# Kerberos realm automatisch in hoofdletters
REALM="${DOMAIN^^}"

# 2. AD account input
echo ""
while [[ -z "$AD_USER" ]]; do
    read -r -p "AD account: " AD_USER

    if [[ -z "$AD_USER" ]]; then
        echo "FOUT: AD account mag niet leeg zijn."
    fi
done

echo ""
echo "Configuratie:"
echo "Domain: $DOMAIN"
echo "Kerberos realm: $REALM"
echo "AD account: $AD_USER"


# Pakketten installeren
echo ""
echo "[1/6] APT packages installeren..."
CURRENT_STEP="APT-pakketten installeren"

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

# Controleren of de machine al lid is
ALREADY_JOINED=false
if realm list | grep -qiF "$DOMAIN"; then
    echo ""
    echo "Deze machine is al gekoppeld aan $DOMAIN. Join wordt overgeslagen."
    ALREADY_JOINED=true
fi

# 3. Tijdzone configureren
echo ""
echo "[2/6] Tijdzone configureren..."
CURRENT_STEP="tijdzone instellen"

timedatectl set-timezone Europe/Amsterdam

echo "Tijdzone ingesteld op Europe/Amsterdam."

CURRENT_STEP="NTP-synchronisatie inschakelen"
if timedatectl set-ntp true; then
    echo "Automatische NTP-synchronisatie ingeschakeld."
else
    echo "FOUT: Automatische NTP-synchronisatie kon niet worden ingeschakeld."
    exit 1
fi

# 4. Kerberos configureren
echo ""
echo "[3/6] Kerberos configureren..."
CURRENT_STEP="Kerberos configureren"

KRB5_CONFIG="/etc/krb5.conf"

if [[ -f "$KRB5_CONFIG" ]]; then
    BACKUP="$KRB5_CONFIG.bak.$(date +%Y%m%d%H%M%S)"
    cp -a "$KRB5_CONFIG" "$BACKUP"
    echo "Backup gemaakt: $BACKUP"
else
    touch "$KRB5_CONFIG"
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
    if (!lib_default_realm && !lib_dns_lookup_realm && !lib_dns_lookup_kdc &&
        !lib_rdns && !lib_ticket_lifetime && !lib_forwardable) {
        print "[libdefaults]"
        add_libdefaults()
    }
    if (!domain_realm_short && !domain_realm_full) {
        print "[domain_realm]"
        add_domain_realm()
    }
}' "$KRB5_CONFIG" > "$KRB5_UPDATED"

install -m 0644 "$KRB5_UPDATED" "$KRB5_CONFIG"
rm -f "$KRB5_UPDATED"
KRB5_UPDATED=""

echo "Kerberos configuratie gecontroleerd en ontbrekende instellingen toegevoegd."

# 5. AD discovery
echo ""
echo "[4/6] Active Directory controleren..."
CURRENT_STEP="Active Directory controleren"

if [[ "$ALREADY_JOINED" == false ]] && ! realm discover "$DOMAIN"; then
    echo ""
    echo "FOUT: Active Directory niet gevonden."
    echo "Controleer of DNS naar de AD DNS-server verwijst."
    resolvectl status || true
    exit 1
fi

echo "Active Directory gevonden!"

# Domain join
echo ""
echo "[5/6] Machine toevoegen aan $DOMAIN..."
echo "Voer het wachtwoord in wanneer daarom gevraagd wordt."
CURRENT_STEP="domain join"

if [[ "$ALREADY_JOINED" == false ]]; then
    realm join --verbose --user="$AD_USER" "$DOMAIN"
fi

# Home directories automatisch aanmaken
echo ""
echo "[6/6] PAM en SSSD configureren..."
CURRENT_STEP="PAM en SSSD configureren"

pam-auth-update --enable mkhomedir

systemctl enable --now sssd
systemctl restart sssd

# Sudo-rechten voor de AD-groep
CURRENT_STEP="sudo-rechten voor GG_IT configureren"
AD_GROUP="GG_IT@$DOMAIN"
SUDOERS_FILE="/etc/sudoers.d/gg_it"

if ! getent group "$AD_GROUP" >/dev/null; then
    echo "FOUT: AD-groep $AD_GROUP is niet gevonden."
    echo "Geen sudoers-regel aangemaakt."
    exit 1
fi

SUDOERS_TMP="$(mktemp)"
printf '%%%s@%s ALL=(ALL:ALL) ALL\n' "GG_IT" "$DOMAIN" > "$SUDOERS_TMP"
chmod 0440 "$SUDOERS_TMP"

if ! visudo -cf "$SUDOERS_TMP"; then
    echo "FOUT: Ongeldige sudoers-configuratie voor GG_IT."
    exit 1
fi

install -m 0440 "$SUDOERS_TMP" "$SUDOERS_FILE"
SUDOERS_TMP=""
echo "Sudo-rechten toegekend aan GG_IT@$DOMAIN."

# Controleren
echo ""
echo "===================================="
echo " Controle Active Directory koppeling"
echo "===================================="

realm list

echo ""
echo "Gebruiker controleren:"

if id "$AD_USER"; then
    echo ""
    echo "SUCCESS: Ubuntu is gekoppeld aan $DOMAIN!"
else
    echo ""
    echo "WAARSCHUWING: Domain join gelukt, maar gebruiker niet gevonden."
fi

echo ""
echo "Tijdzone:"
timedatectl | grep -E "Local time|Time zone"

echo ""
echo "Installatie afgerond."
