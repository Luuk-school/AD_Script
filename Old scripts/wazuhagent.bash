#!/bin/bash

set -euo pipefail

# Wazuh configuratie
WAZUH_MANAGER="192.168.100.3"
WAZUH_AGENT_VERSION="4.14.10-1"
WAZUH_CONFIG="/var/ossec/etc/ossec.conf"

echo "=================================="
echo " Wazuh Agent installatie"
echo "=================================="

# Controleer rootrechten
if [[ "$EUID" -ne 0 ]]; then
    echo "Voer dit script uit met sudo."
    exit 1
fi

# Controleer of APT beschikbaar is
if ! command -v apt-get &> /dev/null; then
    echo "Dit script vereist een Debian-based systeem."
    exit 1
fi

echo "[1/6] Benodigde pakketten installeren..."
apt-get update
apt-get install -y curl gnupg apt-transport-https

echo "[2/6] Wazuh signing key installeren..."
curl -fsSL https://packages.wazuh.com/key/GPG-KEY-WAZUH \
    | gpg --dearmor --yes -o /usr/share/keyrings/wazuh.gpg

chmod 644 /usr/share/keyrings/wazuh.gpg

echo "[3/6] Wazuh repository toevoegen..."
echo "deb [signed-by=/usr/share/keyrings/wazuh.gpg] https://packages.wazuh.com/4.x/apt/ stable main" \
    > /etc/apt/sources.list.d/wazuh.list

apt-get update

echo "[4/6] Wazuh Agent installeren..."
apt-get install -y "wazuh-agent=${WAZUH_AGENT_VERSION}"

echo "[5/6] Wazuh Manager configureren..."

if [[ ! -f "$WAZUH_CONFIG" ]]; then
    echo "FOUT: Wazuh configuratiebestand niet gevonden."
    exit 1
fi

if grep -q "MANAGER_IP" "$WAZUH_CONFIG"; then

    echo ""
    echo "=================================="
    echo " CONFIGURATIEFOUT GEVONDEN"
    echo "=================================="
    echo "De Wazuh configuratie bevat nog de standaardwaarde MANAGER_IP."
    echo "Hierdoor kan de Wazuh Agent geen verbinding maken met de manager."
    echo ""
    echo "Dit probleem is eerder vastgesteld tijdens het testen op de DVWA."
    echo ""
    echo "Het script kan dit automatisch oplossen."
    echo "Het manageradres wordt ingesteld op: ${WAZUH_MANAGER}"
    echo ""
    echo "Hiervoor wordt de volgende aanpassing uitgevoerd:"
    echo "MANAGER_IP vervangen door ${WAZUH_MANAGER}"
    echo ""

    read -r -p "Wil je deze aanpassing uitvoeren? (j/n): " RESPONSE

    case "$RESPONSE" in
        j|J|ja|JA|y|Y|yes|YES)
            sed -i "s/MANAGER_IP/${WAZUH_MANAGER}/g" "$WAZUH_CONFIG"
            echo "Manageradres succesvol aangepast."
            ;;
        *)
            echo "Configuratie niet aangepast. Installatie afgebroken."
            exit 1
            ;;
    esac

else
    echo "Geen MANAGER_IP placeholder gevonden."

    if ! grep -q "<address>${WAZUH_MANAGER}</address>" "$WAZUH_CONFIG"; then
        echo "FOUT: Het ingestelde manageradres is niet gevonden."
        echo "Controleer de configuratie: $WAZUH_CONFIG"
        exit 1
    fi

    echo "Manageradres is al correct ingesteld."
fi

# Controleer of het juiste manageradres aanwezig is
if ! grep -q "<address>${WAZUH_MANAGER}</address>" "$WAZUH_CONFIG"; then
    echo "FOUT: Manageradres kon niet correct worden ingesteld."
    exit 1
fi

# Test Wazuh configuratie
/var/ossec/bin/wazuh-agentd -t

echo "[6/6] Wazuh Agent inschakelen..."
systemctl daemon-reload
systemctl enable wazuh-agent
systemctl restart wazuh-agent

# Voorkom ongewenste automatische upgrades
apt-mark hold wazuh-agent

echo ""
echo "=================================="
echo " Installatie afgerond!"
echo "=================================="

systemctl --no-pager status wazuh-agent