#!/bin/bash
# =============================================================================
#  telepito.sh - Ipari adatgyűjtő (Edge / IoT) csomópont telepítője
#  Cég: vallalat.helyi
#  Platform: PC (x86_64, Debian) és Raspberry Pi (ARM64, Raspberry Pi OS)
#
#  Teljes telepítés:      sudo bash telepito.sh --jelszo=SajatJelszo1
#  Csak ellenőrzés:       sudo bash telepito.sh --ellenorzes
#  Wifi beállító menü:    sudo bash telepito.sh --wifi
#  Hang/LED kipróbálása:  sudo bash telepito.sh --teszt-jelzes ok
#                         sudo bash telepito.sh --teszt-jelzes hiba
# =============================================================================

set -u                    # hiba, ha egy változó nincs megadva (elgépelés ellen véd)

# ----------------------------- ÁLLANDÓK --------------------------------------
NAPLO="/var/log/ipari_telepites.log"                    # tiszta végső összegzés
RESZLETES="/var/log/ipari_telepites_reszletes.log"      # az apt és társai kimenete
JELSZOFAJL="/root/ipari_jelszavak.txt"                  # csak a root olvashatja
MEGOSZTAS="/srv/ipari"                                  # Samba megosztás helye
IPARI_USER="ipari"                                      # MQTT, adatbázis, Node-RED
ADATBAZIS="ipari_adatok"
GPIO_ZOLD=17                                            # külső zöld LED (11-es láb)
GPIO_PIROS=27                                           # külső piros LED (13-as láb)
SUDO_IDEIGLENES="/etc/sudoers.d/ipari-telepito"         # csak a Node-RED telepítéséig
NODERED_ALAP="https://github.com/node-red/linux-installers/releases/latest"
NODERED_URL="$NODERED_ALAP/download/install-update-nodered-deb"

ZOLD='\033[1;32m'; PIROS='\033[1;31m'; SARGA='\033[1;33m'; KEK='\033[1;36m'; ALAP='\033[0m'

HIBAK=0                   # a sikertelen elemek száma
EREDMENYEK=()             # az összegzés sorai (ezek kerülnek a naplóba)
JELSZO=""
MOD="telepites"
JELZES_TIPUS="ok"
WIFI_SSID=""; WIFI_JELSZO=""

# ------------------------- KIÍRÓ SEGÉDFÜGGVÉNYEK -----------------------------
cim()    { echo -e "\n${KEK}=== $* ===${ALAP}"; }
info()   { echo -e "  $*"; }
figyel() { echo -e "  ${SARGA}! $*${ALAP}"; }

# Eredmény rögzítése: eredmeny ok|hiba "szöveg"
eredmeny() {
    if [ "$1" = "ok" ]; then
        echo -e "  ${ZOLD}✔${ALAP} $2"
        EREDMENYEK+=("[ OK ]   $2")
    else
        echo -e "  ${PIROS}✘${ALAP} $2"
        EREDMENYEK+=("[HIBA]   $2")
        HIBAK=$((HIBAK + 1))
    fi
}

# Parancs futtatása úgy, hogy a kimenete a részletes naplóba kerüljön
futtat() {
    local leiras="$1"; shift
    echo "--- $(date '+%F %T') $leiras" >> "$RESZLETES"
    if "$@" >> "$RESZLETES" 2>&1; then
        info "kész: $leiras"
        return 0
    fi
    eredmeny hiba "$leiras (részletek: $RESZLETES)"
    return 1
}

# Mint a "futtat", de hálózati megszakadás ellen legfeljebb 3-szor próbálja
futtat_ujra() {
    local leiras="$1" proba; shift
    for proba in 1 2 3; do
        echo "--- $(date '+%F %T') $leiras ($proba. próba)" >> "$RESZLETES"
        if "$@" >> "$RESZLETES" 2>&1; then
            info "kész: $leiras ($proba. próba)"
            return 0
        fi
        if [ "$proba" -lt 3 ]; then
            figyel "$leiras: nem sikerült, újrapróbálom 20 mp múlva"
            sleep 20
        fi
    done
    eredmeny hiba "$leiras (részletek: $RESZLETES)"
    return 1
}

# A korábbi napló megőrzése dátumozott néven, hogy az új futás ne írja felül
regi_naplo_megorzese() {
    [ -s "$1" ] || return 0
    mv "$1" "${1%.log}_$(date -r "$1" '+%F_%H%M%S').log"
}

# Biztonsági másolat egy beállításfájlról módosítás előtt (cp -a: a tulajdonos,
# a jogosultság és az időbélyeg is megmarad)
beallitas_mentese() {
    [ -e "$1" ] || return 0
    futtat "biztonsági másolat: $1" cp -a "$1" "$1.mentes_$(date '+%F_%H%M%S')"
}

sugo() { sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; }

# -------------------------- PLATFORM FELISMERÉSE -----------------------------
platform_felismeres() {
    ARCH=$(uname -m)
    MODELL=""
    # Raspberry Pi-n ebben a fájlban van a típus; PC-n a fájl nem létezik
    if [ -r /proc/device-tree/model ]; then
        MODELL=$(tr -d '\0' < /proc/device-tree/model)
    fi
    if [[ "$MODELL" == *"Raspberry Pi"* ]]; then
        PLATFORM="Raspberry Pi"
    else
        PLATFORM="PC"
        MODELL=$(cat /sys/class/dmi/id/product_name 2>/dev/null || echo "ismeretlen")
    fi
    OS_NEV=$(. /etc/os-release && echo "$PRETTY_NAME")
}

# Az a normál (nem root) felhasználó, akinek a nevében a Node-RED futni fog
felhasznalo_keresese() {
    FELH="${SUDO_USER:-}"
    if [ -z "$FELH" ] || [ "$FELH" = "root" ]; then
        FELH=$(awk -F: '$3 >= 1000 && $3 < 60000 {print $1; exit}' /etc/passwd)
    fi
    if [ -z "$FELH" ]; then
        echo "HIBA: nincs normál felhasználó a rendszeren (adduser NEV)."
        exit 1
    fi
    FELH_HOME=$(getent passwd "$FELH" | cut -d: -f6)
}

# Elsődleges hálózati kártya: vezetékes, lehetőleg amelyikben van kábel
interfesz_keresese() {
    IFACE=""
    local ut nev
    for ut in /sys/class/net/eth* /sys/class/net/end* /sys/class/net/en*; do
        [ -e "$ut/address" ] || continue
        nev=$(basename "$ut")
        [ -z "$IFACE" ] && IFACE="$nev"
        if [ "$(cat "$ut/carrier" 2>/dev/null)" = "1" ]; then IFACE="$nev"; break; fi
    done
    # Ha nincs vezetékes kártya, az alapértelmezett útvonal kártyája kell
    [ -z "$IFACE" ] && IFACE=$(ip route show default 2>/dev/null | awk '{print $5; exit}')
    MAC=$(cat "/sys/class/net/${IFACE:-nincs}/address" 2>/dev/null || echo "")
}

# ------------------------------- JELSZÓ --------------------------------------
jelszo_beallitas() {
    # Ha nem adtak meg jelszót: a korábban mentettet használjuk, vagy újat készítünk
    if [ -z "$JELSZO" ] && [ -r "$JELSZOFAJL" ]; then
        JELSZO=$(awk -F': ' '/^Jelszó/ {print $2}' "$JELSZOFAJL")
    fi
    if [ -z "$JELSZO" ]; then
        JELSZO=$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')
    fi
    # A jelszó hosszának és karaktereinek külön ellenőrzése
    local minta='^[A-Za-z0-9._!#&@-]+$'
    if [ "${#JELSZO}" -lt 8 ]; then
        echo "HIBA: a jelszó túl rövid (${#JELSZO} karakter), legalább 8 kell."
        exit 1
    fi
    if ! [[ "$JELSZO" =~ $minta ]]; then
        echo "HIBA: tiltott karakter a jelszóban. Használható: a-z A-Z 0-9 . _ - ! # & @"
        exit 1
    fi
    ( umask 077
      printf 'MQTT, MariaDB, Node-RED felhasználó: %s\nSamba felhasználó: %s\nJelszó: %s\n' \
          "$IPARI_USER" "$FELH" "$JELSZO" > "$JELSZOFAJL" )
}

# ------------------------------ HOSZTNÉV -------------------------------------
hosztnev_beallitas() {
    cim "Hosztnév beállítása a MAC-cím alapján"
    if [ -z "$MAC" ]; then
        eredmeny hiba "Nem található hálózati kártya, a hosztnév nem változott"
        return
    fi
    local uj regi
    regi=$(hostname)
    uj="pi-node-$(echo "$MAC" | tr -d ':' | tail -c 3 | tr 'A-Z' 'a-z')"

    # Először a hosts fájl, hogy a sudo ne panaszkodjon ismeretlen névre.
    # Előbb egy ideiglenes fájlba készül, és csak eltérés esetén írjuk át.
    local uj_hosts; uj_hosts=$(mktemp)
    if grep -q '^127\.0\.1\.1' /etc/hosts; then
        sed "s/^127\.0\.1\.1.*/127.0.1.1\t${uj}.vallalat.helyi ${uj}/" /etc/hosts > "$uj_hosts"
    else
        cat /etc/hosts > "$uj_hosts"
        printf '127.0.1.1\t%s.vallalat.helyi %s\n' "$uj" "$uj" >> "$uj_hosts"
    fi
    if ! cmp -s "$uj_hosts" /etc/hosts; then
        beallitas_mentese /etc/hosts
        cat "$uj_hosts" > /etc/hosts
    fi
    rm -f "$uj_hosts"
    futtat "hosztnév átállítása ($regi -> $uj)" hostnamectl set-hostname "$uj"

    # Az új Raspberry Pi OS-ben a cloud-init újraindításkor visszaírhatná a régi
    # nevet. Az első indulás után már nincs rá szükség, ezért kikapcsoljuk.
    [ -d /etc/cloud ] && touch /etc/cloud/cloud-init.disabled
    info "kártya: $IFACE   MAC: $MAC   új név: $uj"
}

# ------------------------------ CSOMAGOK -------------------------------------
# Csomagtelepítés legfeljebb 3 próbával (ha megszakad a letöltés)
apt_telepit() {
    local leiras="$1"; shift
    futtat_ujra "$leiras" apt-get -y -o DPkg::Lock::Timeout=300 \
        -o Dpkg::Options::=--force-confold install "$@"
}

csomagok_telepitese() {
    cim "Csomagok telepítése (ez több percig is tarthat)"
    export DEBIAN_FRONTEND=noninteractive    # az apt ne kérdezzen semmit
    export NEEDRESTART_MODE=a

    # Az "Error-Mode=any" nélkül az apt letöltési hibánál is sikert jelezne
    futtat_ujra "csomaglista frissítése" apt-get -o DPkg::Lock::Timeout=300 \
        -o APT::Update::Error-Mode=any update
    apt_telepit "hibakereső és segédeszközök" \
        sudo curl wget git nano htop tmux tree jq lsof ncdu rsync net-tools \
        bind9-dnsutils nmap tcpdump iperf3 python3 alsa-utils ufw
    apt_telepit "openssh-server" openssh-server
    apt_telepit "mosquitto (MQTT)" mosquitto mosquitto-clients
    apt_telepit "apache2 és PHP" apache2 php libapache2-mod-php php-mysql
    apt_telepit "mariadb-server" mariadb-server
    futtat "mariadb indítása" systemctl enable --now mariadb

    # A phpMyAdmin telepítője kérdezne: a válaszokat előre megadjuk
    debconf-set-selections <<EOF
phpmyadmin phpmyadmin/reconfigure-webserver multiselect apache2
phpmyadmin phpmyadmin/dbconfig-install boolean true
phpmyadmin phpmyadmin/mysql/app-pass password $JELSZO
phpmyadmin phpmyadmin/app-password-confirm password $JELSZO
EOF
    apt_telepit "phpmyadmin" phpmyadmin
    apt_telepit "samba" samba
    # Szabadon választott szolgáltatás: Cockpit (webes szerverfelügyelet).
    # Az ajánlott csomagok nélkül, hogy ne nyúljon a hálózatkezeléshez.
    apt_telepit "cockpit (választott szolgáltatás)" --no-install-recommends cockpit
}

# ------------------------------ NODE-RED -------------------------------------
# A hivatalos telepítő futtatása. Akkor sikeres, ha a parancs is a helyén van.
nodered_telepito_futtatasa() {
    sudo -u "$FELH" -H env USER="$FELH" bash -c 'cd ~ && bash "$@"' _ "$@" < /dev/null
    local kod=$?
    hash -r                        # a bash keresse meg újra a parancsokat
    [ "$kod" -eq 0 ] && command -v node-red > /dev/null
}

# A telepítés idejére adott sudo jogok visszavonása
sudo_jog_visszavonasa() {
    rm -f "$SUDO_IDEIGLENES"
    if [ "${SUDO_CSOPORT_UJ:-0}" -eq 1 ]; then
        futtat "$FELH kivétele a sudo csoportból" gpasswd -d "$FELH" sudo
        SUDO_CSOPORT_UJ=0
    fi
}

# Dashboard telepítése a normál felhasználó .node-red mappájába. Saját
# gyorsítótár kell: a közösben root tulajdonú fájlok lehetnek (EACCES)
nodered_dashboard() {
    sudo -u "$FELH" -H bash -c '
        mkdir -p ~/.node-red && cd ~/.node-red || exit 1
        gyt=$(mktemp -d)
        npm install --cache "$gyt" --no-audit --no-fund @flowfuse/node-red-dashboard
        kod=$?; rm -rf "$gyt"; exit "$kod"'
}

nodered_telepitese() {
    cim "Node-RED telepítése ($PLATFORM)"
    local telepito=/tmp/nodered-telepito.sh
    local kapcsolok=(--confirm-install --no-init)

    # PLATFORMKÜLÖNBSÉG: Pi-n a GPIO-kezelő csomópontok is kellenek, PC-n nem
    if [ "$PLATFORM" = "Raspberry Pi" ]; then
        kapcsolok+=(--confirm-pi)
    else
        kapcsolok+=(--skip-pi)
    fi

    futtat_ujra "Node-RED telepítő letöltése" curl -fsSL -o "$telepito" "$NODERED_URL" || return
    chmod 644 "$telepito"

    # A hivatalos telepítőt NORMÁL felhasználóként kell futtatni, különben a
    # Node-RED rootként futna. A telepítő megköveteli a sudo csoporttagságot, és
    # jelszó nélküli sudo jog is kell neki. Mindkettőt csak a telepítés idejére
    # adjuk meg, utána visszavonjuk (megszakítás esetén a trap gondoskodik róla).
    SUDO_CSOPORT_UJ=0
    trap sudo_jog_visszavonasa EXIT
    if ! id -nG "$FELH" | grep -qw sudo; then
        SUDO_CSOPORT_UJ=1          # eddig nem volt tag, a végén kivesszük
        usermod -aG sudo "$FELH"
    fi
    ( umask 227; echo "$FELH ALL=(ALL) NOPASSWD: ALL" > "$SUDO_IDEIGLENES" )
    info "Node.js és Node-RED telepítése, Pi 3-on ez 10-20 perc is lehet..."
    futtat_ujra "Node-RED telepítése $FELH felhasználóként" \
        nodered_telepito_futtatasa "$telepito" "${kapcsolok[@]}"
    sudo_jog_visszavonasa

    if ! command -v node-red > /dev/null; then
        eredmeny hiba "A node-red parancs nem található a telepítés után"
        return
    fi
    futtat_ujra "Node-RED dashboard telepítése" nodered_dashboard
    futtat "Node-RED jelszavas védelme" nodered_jelszo
    futtat "Node-RED indítása" systemctl enable nodered
    futtat "Node-RED újraindítása" systemctl restart nodered
}

# Bejelentkezés beállítása a Node-RED szerkesztőhöz (settings.js -> adminAuth)
nodered_jelszo() {
    local gyoker beall="$FELH_HOME/.node-red/settings.js"
    gyoker="$(npm root -g)/node-red"
    [ -f "$beall" ] || cp "$gyoker/settings.js" "$beall" || return 1
    GYOKER="$gyoker" BEALL="$beall" NEV="$IPARI_USER" JSZ="$JELSZO" node -e '
        const fs = require("fs"), e = process.env;
        const bcrypt = require(require.resolve("bcryptjs", {paths: [e.GYOKER]}));
        const sor = "    adminAuth: " + JSON.stringify({type: "credentials", users: [
            {username: e.NEV, password: bcrypt.hashSync(e.JSZ, 8), permissions: "*"}]})
            + ", // ipari_telepito";
        let t = fs.readFileSync(e.BEALL, "utf8").split("\n")
                  .filter(s => !s.includes("// ipari_telepito"));
        const i = t.findIndex(s => /^module\.exports\s*=\s*\{/.test(s));
        if (i < 0) { console.error("module.exports nem található"); process.exit(1); }
        t.splice(i + 1, 0, sor);
        fs.writeFileSync(e.BEALL, t.join("\n"));' || return 1
    chown "$FELH": "$beall"
    chmod 600 "$beall"
}

# ---------------------- SZOLGÁLTATÁSOK BEÁLLÍTÁSA ----------------------------
szolgaltatasok_beallitasa() {
    cim "Szolgáltatások beállítása"

    # --- MQTT: csak jelszóval lehet csatlakozni ---
    futtat "MQTT felhasználó létrehozása" \
        mosquitto_passwd -b -c /etc/mosquitto/ipari_jelszo "$IPARI_USER" "$JELSZO"
    chown root:mosquitto /etc/mosquitto/ipari_jelszo
    chmod 640 /etc/mosquitto/ipari_jelszo
    cat > /etc/mosquitto/conf.d/ipari.conf <<EOF
listener 1883
allow_anonymous false
password_file /etc/mosquitto/ipari_jelszo
EOF

    # --- Adatbázis és mérési tábla ---
    futtat "adatbázis létrehozása" mariadb -e "
        CREATE DATABASE IF NOT EXISTS $ADATBAZIS CHARACTER SET utf8mb4;
        CREATE TABLE IF NOT EXISTS $ADATBAZIS.meresek (
            id INT AUTO_INCREMENT PRIMARY KEY,
            ido TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
            szenzor VARCHAR(50) NOT NULL,
            ertek DOUBLE NOT NULL);
        CREATE USER IF NOT EXISTS '$IPARI_USER'@'localhost' IDENTIFIED BY '$JELSZO';
        ALTER USER '$IPARI_USER'@'localhost' IDENTIFIED BY '$JELSZO';
        GRANT ALL PRIVILEGES ON $ADATBAZIS.* TO '$IPARI_USER'@'localhost';"

    # --- Samba megosztás a konfigurációknak és naplóknak ---
    mkdir -p "$MEGOSZTAS/naplok" "$MEGOSZTAS/konfig"
    chown -R "$FELH": "$MEGOSZTAS"
    if ! grep -q '^\[ipari\]' /etc/samba/smb.conf; then
        beallitas_mentese /etc/samba/smb.conf
        cat >> /etc/samba/smb.conf <<EOF

[ipari]
   comment = Ipari konfiguraciok es naplok
   path = $MEGOSZTAS
   valid users = $FELH
   read only = no
   browseable = yes
EOF
    fi
    futtat "Samba felhasználó ($FELH)" samba_felhasznalo

    # --- Indítás most és minden rendszerindításkor ---
    local sz
    for sz in ssh mosquitto apache2 mariadb smbd cockpit.socket; do
        futtat "$sz engedélyezése" systemctl enable "$sz"
        futtat "$sz újraindítása"  systemctl restart "$sz"
    done
}

samba_felhasznalo() { printf '%s\n%s\n' "$JELSZO" "$JELSZO" | smbpasswd -a -s "$FELH"; }

# ------------------------------- TŰZFAL --------------------------------------
tuzfal_beallitas() {
    cim "Tűzfal (ufw) beállítása"
    local szabaly
    futtat "régi szabályok törlése" ufw --force reset
    futtat "bejövő forgalom tiltása" ufw default deny incoming
    futtat "kimenő forgalom engedélyezése" ufw default allow outgoing
    # A MariaDB (3306) szándékosan NINCS köztük: azt csak helyben használjuk.
    # Az SSH az első, hogy bekapcsoláskor ne zárjuk ki magunkat.
    for szabaly in "22/tcp SSH" "80/tcp Apache-phpMyAdmin" "1880/tcp Node-RED" \
                   "1883/tcp MQTT" "9090/tcp Cockpit" "139/tcp Samba" \
                   "445/tcp Samba" "137/udp Samba" "138/udp Samba"; do
        futtat "port engedélyezése: $szabaly" \
            ufw allow "${szabaly%% *}" comment "${szabaly#* }"
    done
    # Ha a Wifi AP már be van állítva, annak a szabályai is kellenek
    if command -v nmcli > /dev/null && nmcli -t -f NAME con show 2>/dev/null | grep -qx ipari-ap; then
        ap_tuzfal engedelyez
    fi
    futtat "tűzfal bekapcsolása" ufw --force enable
}

# -------------------------------- WIFI ---------------------------------------
wifi_kartya() {
    WLAN=""
    local ut
    for ut in /sys/class/net/*/wireless; do
        [ -e "$ut" ] && { WLAN=$(basename "$(dirname "$ut")"); break; }
    done
    if [ -z "$WLAN" ]; then
        echo "Ezen a gépen nincs wifi kártya (virtuális gépen ez normális)."
        return 1
    fi
    if ! command -v nmcli > /dev/null; then
        echo "Hiányzik a NetworkManager. Telepítés: apt install network-manager"
        return 1
    fi
    # Pi-n az országkód megadásáig a wifi le van tiltva
    if command -v raspi-config > /dev/null; then
        raspi-config nonint do_wifi_country HU > /dev/null 2>&1
    fi
    command -v rfkill > /dev/null && rfkill unblock wifi
    nmcli radio wifi on
}

# AP módban a csatlakozó eszközöknek DHCP és DNS is kell a Pi-től
ap_tuzfal() {
    local torles=()
    [ "$1" = "torol" ] && torles=(--force delete)
    command -v ufw > /dev/null || return 0
    ufw "${torles[@]}" allow in on "${WLAN:-wlan0}" to any port 67 proto udp >> "$RESZLETES" 2>&1
    ufw "${torles[@]}" allow in on "${WLAN:-wlan0}" to any port 53 >> "$RESZLETES" 2>&1
    if [ "$1" = "torol" ]; then
        ufw --force route delete allow in on "${WLAN:-wlan0}" out on "$IFACE" >> "$RESZLETES" 2>&1
    else
        ufw route allow in on "${WLAN:-wlan0}" out on "$IFACE" >> "$RESZLETES" 2>&1
    fi
    return 0
}

wifi_torles() {
    if nmcli -t -f NAME con show | grep -qx ipari-ap; then ap_tuzfal torol; fi
    nmcli con delete ipari-ap     > /dev/null 2>&1
    nmcli con delete ipari-kliens > /dev/null 2>&1
    return 0
}

wifi_adatok_ellenorzese() {
    if [ -z "$WIFI_SSID" ] || [ "${#WIFI_JELSZO}" -lt 8 ]; then
        echo "HIBA: kell hálózatnév és legalább 8 karakteres jelszó."
        return 1
    fi
}

wifi_kliens() {
    wifi_adatok_ellenorzese && wifi_kartya || return 1
    wifi_torles
    nmcli con add type wifi ifname "$WLAN" con-name ipari-kliens autoconnect yes \
        ssid "$WIFI_SSID" wifi-sec.key-mgmt wpa-psk wifi-sec.psk "$WIFI_JELSZO" \
        && nmcli con up ipari-kliens
}

wifi_ap() {
    wifi_adatok_ellenorzese && wifi_kartya || return 1
    # A "shared" módhoz (DHCP + DNS) a NetworkManagernek dnsmasq kell
    command -v dnsmasq > /dev/null || apt-get install -y dnsmasq-base >> "$RESZLETES" 2>&1
    wifi_torles
    nmcli con add type wifi ifname "$WLAN" con-name ipari-ap autoconnect yes \
        ssid "$WIFI_SSID" 802-11-wireless.mode ap 802-11-wireless.band bg \
        ipv4.method shared ipv6.method disabled \
        wifi-sec.key-mgmt wpa-psk wifi-sec.proto rsn wifi-sec.pairwise ccmp \
        wifi-sec.psk "$WIFI_JELSZO" || return 1
    ap_tuzfal engedelyez
    nmcli con up ipari-ap
}

wifi_menu() {
    local v
    echo "1) Kliens mód (csatlakozás meglévő wifihez)"
    echo "2) AP mód (a Pi saját wifi hálózatot ad)"
    echo "3) Wifi kikapcsolása"
    echo "4) Állapot"
    read -r -p "Választás [1-4]: " v
    case "$v" in
        1|2) read -r -p "Hálózat neve (SSID): " WIFI_SSID
             read -r -s -p "Jelszó (min. 8 karakter): " WIFI_JELSZO; echo
             if [ "$v" = "1" ]; then wifi_kliens; else wifi_ap; fi ;;
        3)   wifi_ki ;;
        4)   wifi_kartya && nmcli device status && ip -br addr show "$WLAN" ;;
        *)   echo "Nincs ilyen menüpont."; return 1 ;;
    esac
}

wifi_ki() { wifi_kartya && wifi_torles && nmcli radio wifi off && echo "Wifi kikapcsolva."; }

# ----------------------------- ELLENŐRZÉS ------------------------------------
# Várakozás, amíg egy weboldal válaszol: webre_var URL MÁSODPERC
webre_var() {
    local vege=$((SECONDS + $2))
    while [ "$SECONDS" -lt "$vege" ]; do
        curl -fsSL -m 5 -o /dev/null "$1" 2>/dev/null && return 0
        sleep 3
    done
    return 1
}

# Üzenet küldése és visszaolvasása az MQTT szerveren keresztül
mqtt_proba() {
    local ki
    ki=$(mktemp)
    mosquitto_sub -h localhost -u "$IPARI_USER" -P "$JELSZO" -t ipari/proba \
        -C 1 -W 8 > "$ki" 2>/dev/null &
    local pid=$!
    sleep 2
    mosquitto_pub -h localhost -u "$IPARI_USER" -P "$JELSZO" -t ipari/proba -m "szia" 2>/dev/null
    wait "$pid"
    local kapott; kapott=$(cat "$ki"); rm -f "$ki"
    [ "$kapott" = "szia" ]
}

homerseklet() {
    local nyers
    nyers=$(cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null) || return 1
    awk -v t="$nyers" 'BEGIN {printf "%.1f", t / 1000}'
}

ellenorzes() {
    cim "Ellenőrzés"
    local par szolg nev
    # Először megvárjuk a leglassabban induló szolgáltatást
    info "várakozás a Node-RED felületére (Pi-n akár 1-2 perc)..."
    if webre_var http://localhost:1880/ 180; then
        eredmeny ok "Node-RED felülete elérhető (1880)"
    else
        eredmeny hiba "Node-RED felülete nem érhető el (1880)"
    fi

    for par in "ssh:openssh-server" "mosquitto:mosquitto (MQTT)" "nodered:node-red" \
               "apache2:apache2" "mariadb:mariadb-server" "smbd:samba" \
               "cockpit.socket:cockpit"; do
        szolg="${par%%:*}"; nev="${par#*:}"
        if systemctl is-active --quiet "$szolg"; then
            eredmeny ok "$nev fut"
        else
            eredmeny hiba "$nev NEM fut (systemctl status $szolg)"
        fi
    done

    if webre_var http://localhost/phpmyadmin/ 15; then
        eredmeny ok "phpMyAdmin weboldala elérhető"
    else
        eredmeny hiba "phpMyAdmin weboldala nem érhető el"
    fi
    if mqtt_proba; then
        eredmeny ok "MQTT próbaüzenet megérkezett"
    else
        eredmeny hiba "MQTT próbaüzenet nem érkezett meg"
    fi
    if mariadb -u "$IPARI_USER" -p"$JELSZO" "$ADATBAZIS" \
        -e "INSERT INTO meresek (szenzor, ertek) VALUES ('telepito_proba', 1);" 2>/dev/null; then
        eredmeny ok "Adatbázisba írás működik"
    else
        eredmeny hiba "Adatbázisba írás nem működik"
    fi
    if LC_ALL=C ufw status 2>/dev/null | grep -q "Status: active"; then
        eredmeny ok "Tűzfal (ufw) aktív"
    else
        eredmeny hiba "Tűzfal (ufw) nem aktív"
    fi
    if [[ "$(hostname)" =~ ^pi-node-[0-9a-f]{2}$ ]]; then
        eredmeny ok "Hosztnév: $(hostname)"
    else
        eredmeny hiba "Hosztnév nem pi-node-XX formátumú: $(hostname)"
    fi

    if [ "$PLATFORM" = "Raspberry Pi" ]; then
        local fok
        if fok=$(homerseklet); then
            if awk -v f="$fok" 'BEGIN {exit !(f < 80)}'; then
                eredmeny ok "CPU hőmérséklet: $fok °C"
            else
                eredmeny hiba "CPU hőmérséklet túl magas: $fok °C"
            fi
        else
            eredmeny hiba "CPU hőmérséklet nem olvasható"
        fi
        if [ "$ARCH" = "aarch64" ]; then
            eredmeny ok "Architektúra: $ARCH (64 bites)"
        else
            eredmeny hiba "Architektúra: $ARCH (a feladat 64 bites rendszert kér)"
        fi
    fi
}

# ------------------------------- NAPLÓ ---------------------------------------
naplo_iras() {
    regi_naplo_megorzese "$NAPLO"
    {
        echo "IPARI TELEPÍTÉS - ÖSSZEGZÉS"
        echo "Dátum:         $(date '+%Y-%m-%d %H:%M:%S')"
        echo "Platform:      $PLATFORM"
        echo "Modell:        $MODELL"
        echo "Architektúra:  $ARCH"
        echo "Rendszer:      $OS_NEV"
        echo "Kernel:        $(uname -r)"
        echo "Hosztnév:      $(hostname)"
        echo "Hálózat:       ${IFACE:-nincs}  MAC: ${MAC:-nincs}"
        echo "IP-cím:        $(hostname -I 2>/dev/null)"
        echo "Memória:       $(LC_ALL=C free -h | awk '/^Mem:/ {print $3 " / " $2}')"
        echo "Lemez (/):     $(df -h / | awk 'NR==2 {print $3 " / " $2 " (" $5 ")"}')"
        [ "$PLATFORM" = "Raspberry Pi" ] && echo "CPU hőfok:     $(homerseklet || echo '?') °C"
        echo
        echo "ELLENŐRZÉS"
        printf '%s\n' "${EREDMENYEK[@]}"
        echo
        echo "TŰZFAL"
        LC_ALL=C ufw status verbose 2>/dev/null
        echo
        if [ "$HIBAK" -eq 0 ]; then
            echo "VÉGEREDMÉNY: SIKERES, nincs hiba"
        else
            echo "VÉGEREDMÉNY: HIBÁS, sikertelen elemek száma: $HIBAK"
        fi
    } > "$NAPLO"
    chmod 644 "$NAPLO"
    # Másolat a Samba megosztásba, hogy a hálózatról is elérhető legyen
    [ -d "$MEGOSZTAS/naplok" ] && cp "$NAPLO" "$MEGOSZTAS/naplok/"
    return 0
}

# ------------------------------ VISSZAJELZÉS ---------------------------------
# Dallam készítése (WAV fájl) a Python beépített moduljaival
dallam_keszites() {
    python3 - "$1" "$2" <<'EOF'
import math, struct, sys, wave
tipus, fajl = sys.argv[1], sys.argv[2]
if tipus == "ok":      # vidám, emelkedő dallam (hang frekvenciája Hz, hossza mp)
    hangok = [(523, .18), (659, .18), (784, .18), (1047, .40), (784, .18), (1047, .60)]
else:                  # mély, ereszkedő hibajelzés
    hangok = [(392, .35), (311, .35), (196, .80)] * 2
RATE = 48000
adat = bytearray()
for frek, hossz in hangok:
    n = int(RATE * hossz)
    for i in range(n):
        halkulas = min(1, i / 400, (n - i) / 2000)      # ne pattogjon a hang
        m = int(20000 * halkulas * math.sin(2 * math.pi * frek * i / RATE))
        adat += struct.pack("<hh", m, m)
    adat += bytes(4 * int(RATE * .03))
with wave.open(fajl, "wb") as w:
    w.setnchannels(2); w.setsampwidth(2); w.setframerate(RATE)
    w.writeframes(bytes(adat))
EOF
}

hang_lejatszas() {
    local wav="/tmp/ipari_$1.wav" kartya vezerlo siker=1
    dallam_keszites "$1" "$wav" || return 1
    chmod 644 "$wav"
    # Minden hangkártyán lejátsszuk: Pi-n a jack és a HDMI külön kártya
    while read -r kartya; do
        for vezerlo in Master PCM Headphone Speaker; do
            amixer -q -c "$kartya" sset "$vezerlo" 85% unmute 2>/dev/null
        done
        if timeout 15 aplay -q -D "sysdefault:CARD=$kartya" "$wav" 2>/dev/null \
            || timeout 15 aplay -q -D "plughw:CARD=$kartya" "$wav" 2>/dev/null; then
            info "hang lejátszva: $kartya"
            siker=0
        fi
    done < <(LC_ALL=C aplay -l 2>/dev/null | awk '/^card/ {print $3}' | sort -u)
    # Asztali környezetnél a hangkártyát a felhasználó hangszervere foglalhatja
    if [ "$siker" -ne 0 ]; then
        sudo -u "$FELH" env XDG_RUNTIME_DIR="/run/user/$(id -u "$FELH")" \
            timeout 15 aplay -q "$wav" 2>/dev/null && siker=0
    fi
    return "$siker"
}

# Beépített LED villogtatása: led_villog NÉV RÉGI_NÉV BE_MS KI_MS
led_villog() {
    local n ut=""
    for n in "$1" "$2"; do
        [ -e "/sys/class/leds/$n/trigger" ] && { ut="/sys/class/leds/$n"; break; }
    done
    [ -z "$ut" ] && return 1
    modprobe ledtrig-timer 2>/dev/null
    { echo timer > "$ut/trigger" && echo "$3" > "$ut/delay_on" &&
        echo "$4" > "$ut/delay_off"; } 2>/dev/null
}

led_jelzes() {
    [ "$PLATFORM" = "Raspberry Pi" ] || return 0
    # 1) A Pi saját LED-jei: ezekhez nem kell semmilyen alkatrész
    if [ "$1" = "ok" ]; then
        led_villog ACT led0 1000 1000 && info "beépített zöld LED: lassú villogás = SIKERES"
    else
        led_villog ACT led0 100 100 && info "beépített zöld LED: gyors villogás = HIBA"
        led_villog PWR led1 100 100 && info "beépített piros LED: gyors villogás = HIBA"
    fi
    # 2) Külső LED-ek a GPIO lábakon (ha vannak bekötve)
    if command -v pinctrl > /dev/null; then
        if [ "$1" = "ok" ]; then
            pinctrl set "$GPIO_ZOLD" op dh; pinctrl set "$GPIO_PIROS" op dl
        else
            pinctrl set "$GPIO_ZOLD" op dl; pinctrl set "$GPIO_PIROS" op dh
        fi
        info "GPIO: zöld LED = $GPIO_ZOLD, piros LED = $GPIO_PIROS"
    fi
}

# IoT visszajelzés: az eredmény MQTT üzenetként is megjelenik (megőrzött üzenet)
mqtt_jelzes() {
    [ -n "$JELSZO" ] || return 0
    mosquitto_pub -h localhost -u "$IPARI_USER" -P "$JELSZO" -r \
        -t "ipari/$(hostname)/telepites" \
        -m "{\"eredmeny\":\"$1\",\"hibak\":$HIBAK,\"platform\":\"$PLATFORM\"}" 2>/dev/null \
        && info "MQTT üzenet elküldve: ipari/$(hostname)/telepites"
}

visszajelzes() {
    cim "Visszajelzés a technikusnak: $1"
    led_jelzes "$1"
    mqtt_jelzes "$1"
    hang_lejatszas "$1" || figyel "nem sikerült hangot lejátszani (nincs hangkártya?)"
    return 0
}

osszegzes() {
    naplo_iras
    cim "Összegzés"
    info "Platform: $PLATFORM ($MODELL, $ARCH)"
    info "Napló:    $NAPLO"
    info "Jelszó:   $JELSZOFAJL"
    if [ "$HIBAK" -eq 0 ]; then
        echo -e "\n${ZOLD}✔ A TELEPÍTÉS HIBÁTLAN${ALAP}"
        visszajelzes ok
    else
        echo -e "\n${PIROS}✘ SIKERTELEN ELEMEK SZÁMA: $HIBAK${ALAP}"
        visszajelzes hiba
    fi
}

# ------------------------------ FŐPROGRAM ------------------------------------
while [ $# -gt 0 ]; do
    case "$1" in
        --jelszo=*)     JELSZO="${1#*=}" ;;
        --ellenorzes)   MOD="ellenorzes" ;;
        --wifi)         MOD="wifi_menu" ;;
        --wifi-kliens)  MOD="wifi_kliens"; WIFI_SSID="${2:-}"; WIFI_JELSZO="${3:-}"
                        shift $(( $# > 2 ? 2 : $# - 1 )) ;;
        --wifi-ap)      MOD="wifi_ap"; WIFI_SSID="${2:-}"; WIFI_JELSZO="${3:-}"
                        shift $(( $# > 2 ? 2 : $# - 1 )) ;;
        --wifi-ki)      MOD="wifi_ki" ;;
        --teszt-jelzes) MOD="jelzes"; JELZES_TIPUS="${2:-ok}"; [ $# -gt 1 ] && shift ;;
        -h|--help)      sugo; exit 0 ;;
        *)              echo "Ismeretlen kapcsoló: $1"; sugo; exit 1 ;;
    esac
    shift
done

if [ "$(id -u)" -ne 0 ]; then
    echo "Root jog kell hozzá:  sudo bash telepito.sh"
    exit 1
fi

export PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"
platform_felismeres
felhasznalo_keresese
interfesz_keresese

case "$MOD" in
    telepites)
        regi_naplo_megorzese "$RESZLETES"
        : > "$RESZLETES"; chmod 600 "$RESZLETES"
        cim "Ipari csomópont telepítése"
        info "Platform: $PLATFORM ($MODELL, $ARCH), rendszer: $OS_NEV"
        info "Felhasználó: $FELH"
        jelszo_beallitas
        hosztnev_beallitas
        csomagok_telepitese
        nodered_telepitese
        szolgaltatasok_beallitasa
        tuzfal_beallitas
        ellenorzes
        osszegzes ;;
    ellenorzes)
        if [ ! -r "$JELSZOFAJL" ]; then
            echo "Előbb futtasd le a telepítést:  sudo bash telepito.sh"
            exit 1
        fi
        JELSZO=""
        jelszo_beallitas
        ellenorzes
        osszegzes ;;
    jelzes)
        [ -r "$JELSZOFAJL" ] && jelszo_beallitas
        case "$JELZES_TIPUS" in
            ok|hiba) visszajelzes "$JELZES_TIPUS" ;;
            *) echo "Használat: --teszt-jelzes ok | hiba"; exit 1 ;;
        esac ;;
    wifi_menu|wifi_kliens|wifi_ap|wifi_ki)
        "$MOD"; exit $? ;;
esac

[ "$HIBAK" -eq 0 ]        # kilépési kód: 0 = siker, 1 = hiba
