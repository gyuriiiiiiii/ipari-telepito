#!/bin/bash
# =============================================================================
#  iparibicska.sh - Választható telepítő ipari csomópontokhoz
#  Cég: vallalat.helyi
#  A telepito.sh "kistestvére": itt bejelölhető, hogy mi települjön, és látszik,
#  hogy mi van már fent a gépen. Amit nem jelölsz be, ahhoz nem nyúl.
#
#  Menü:                  sudo bash iparibicska.sh
#  Állapot kiírása:       sudo bash iparibicska.sh --allapot
#  Telepítés menü nélkül: sudo bash iparibicska.sh --telepit=mqtt,nodered
#  Minden hiányzó:        sudo bash iparibicska.sh --hianyzo
#  Törlés menü nélkül:    sudo bash iparibicska.sh --torol=samba,cockpit
#  Törlés adatokkal:      sudo bash iparibicska.sh --torol-mindent=samba
#  Újratelepítés:         sudo bash iparibicska.sh --ujratelepit=nodered
#  Csak ellenőrzés:       sudo bash iparibicska.sh --ellenorzes
#  Wifi beállítása:       sudo bash iparibicska.sh --wifi
#  Saját jelszó megadása: --jelszo='SajatJelszo1' (az első telepítéskor)
# =============================================================================

set -u                    # hiba, ha egy változó nincs megadva (elgépelés ellen véd)

# ----------------------------- ÁLLANDÓK --------------------------------------
NAPLO="/var/log/iparibicska.log"                        # tiszta összegzés
RESZLETES="/var/log/iparibicska_reszletes.log"          # az apt és társai kimenete
JELSZOFAJL="/root/ipari_jelszavak.txt"                  # közös a telepito.sh-val
MEGOSZTAS="/srv/ipari"                                  # Samba megosztás helye
IPARI_USER="ipari"                                      # MQTT, adatbázis, Node-RED
ADATBAZIS="ipari_adatok"
GPIO_ZOLD=17                                            # külső zöld LED (11-es láb)
GPIO_PIROS=27                                           # külső piros LED (13-as láb)
NODERED_URL="https://github.com/node-red/linux-installers/releases/latest/download/install-update-nodered-deb"

ZOLD='\033[1;32m'; PIROS='\033[1;31m'; SARGA='\033[1;33m'; KEK='\033[1;36m'; ALAP='\033[0m'

HIBAK=0
EREDMENYEK=()
TELJES=0                  # 1 = törléskor a beállítások és az adatok is mennek
MEGTART=0                 # 1 = újratelepítés, a Node-RED beállításaihoz nem nyúlunk
MENTES=""                 # a teljes törlés mentésmappája
JELSZO=""
MOD="menu"
LISTA=""
WIFI_SSID=""; WIFI_JELSZO=""

# ------------------------ A VÁLASZTHATÓ ELEMEK -------------------------------
# Új elem felvétele: ide egy sor, és egy-egy ág a "telepit_egyet" és a
# "torlendo_csomagok" függvénybe.
# A sorrend számít: a phpMyAdmin előtt kell az Apache és a MariaDB.
ELEMEK=(eszkozok ssh mqtt nodered apache mariadb phpmyadmin samba cockpit hosztnev tuzfal)
declare -A NEV=(
    [eszkozok]="Hibakereső eszközök"   [ssh]="SSH szerver"
    [mqtt]="Mosquitto (MQTT)"          [nodered]="Node-RED"
    [apache]="Apache és PHP"           [mariadb]="MariaDB adatbázis"
    [phpmyadmin]="phpMyAdmin"          [samba]="Samba megosztás"
    [cockpit]="Cockpit felügyelet"     [hosztnev]="Hosztnév (pi-node-XX)"
    [tuzfal]="Tűzfal (ufw)" )
declare -A CSOMAG=(                    # ebből a csomagból látszik, hogy fent van-e
    [ssh]="openssh-server"  [mqtt]="mosquitto"        [apache]="apache2"
    [mariadb]="mariadb-server" [phpmyadmin]="phpmyadmin" [samba]="samba"
    [cockpit]="cockpit"     [tuzfal]="ufw" )
declare -A SZOLG=(                     # a hozzá tartozó systemd szolgáltatás
    [ssh]="ssh"  [mqtt]="mosquitto"  [nodered]="nodered"  [apache]="apache2"
    [mariadb]="mariadb"  [samba]="smbd"  [cockpit]="cockpit.socket" )
declare -A PORTOK=(                    # a tűzfalon megnyitandó portok
    [ssh]="22/tcp"  [mqtt]="1883/tcp"  [nodered]="1880/tcp"  [apache]="80/tcp"
    [samba]="139/tcp 445/tcp 137/udp 138/udp"  [cockpit]="9090/tcp" )
ESZKOZ_TORLENDO=()      # a törléskor töltjük fel
ESZKOZOK=(curl wget git nano htop tmux tree jq lsof ncdu rsync net-tools
          bind9-dnsutils nmap tcpdump iperf3)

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

sugo() { sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; }

# Biztonsági másolat egy beállításfájlról, a jogosultságok megtartásával
mentes() {
    [ -e "$1" ] && cp -a "$1" "$1.mentes-$(date +%F-%H%M%S)"
    return 0
}

# ------------------- PLATFORM, FELHASZNÁLÓ, HÁLÓZAT --------------------------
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

# ------------------------- MI VAN MÁR TELEPÍTVE? -----------------------------
csomag_fent() { [ "$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null)" = "installed" ]; }

eszkozok_szama() {
    local cs db=0
    for cs in "${ESZKOZOK[@]}"; do csomag_fent "$cs" && db=$((db + 1)); done
    echo "$db"
}

tuzfal_aktiv() { [[ "$(LC_ALL=C ufw status 2>/dev/null)" == *"Status: active"* ]]; }

# Igaz, ha az elem már fent van (vagy be van állítva)
telepitve() {
    case "$1" in
        eszkozok) [ "$(eszkozok_szama)" -eq "${#ESZKOZOK[@]}" ] ;;
        nodered)  command -v node-red > /dev/null ;;
        hosztnev) [ -n "$MAC" ] && [ "$(hostname)" = "$(vart_hosztnev)" ] ;;
        tuzfal)   csomag_fent ufw && tuzfal_aktiv ;;
        *)        csomag_fent "${CSOMAG[$1]}" ;;
    esac
}

vart_hosztnev() { echo "pi-node-$(echo "$MAC" | tr -d ':' | tail -c 3 | tr 'A-Z' 'a-z')"; }

# Rövid szöveg az állapotról, ez látszik a bejelölős listában
allapot() {
    case "$1" in
        eszkozok) local db; db=$(eszkozok_szama)
                  if [ "$db" -eq "${#ESZKOZOK[@]}" ]; then echo "TELEPÍTVE"
                  elif [ "$db" -eq 0 ]; then echo "nincs telepítve"
                  else echo "RÉSZBEN ($db/${#ESZKOZOK[@]})"; fi; return ;;
        hosztnev) if telepitve hosztnev; then echo "BEÁLLÍTVA ($(hostname))"
                  else echo "nincs beállítva ($(hostname))"; fi; return ;;
        tuzfal)   if telepitve tuzfal; then echo "BEKAPCSOLVA"
                  elif csomag_fent ufw; then echo "telepítve, de KIKAPCSOLVA"
                  else echo "nincs telepítve"; fi; return ;;
    esac
    if ! telepitve "$1"; then
        echo "nincs telepítve"
    elif [ -z "${SZOLG[$1]:-}" ]; then
        echo "TELEPÍTVE"
    elif systemctl is-active --quiet "${SZOLG[$1]}"; then
        echo "TELEPÍTVE, fut"
    else
        echo "TELEPÍTVE, de NEM FUT"
    fi
}

allapot_lista() {
    cim "Mi van már telepítve?"
    info "Platform: $PLATFORM ($MODELL, $ARCH), $OS_NEV"
    echo
    local e jel
    for e in "${ELEMEK[@]}"; do
        if telepitve "$e"; then jel="${ZOLD}✔${ALAP}"; else jel="${SARGA}-${ALAP}"; fi
        echo -e "  $jel ${NEV[$e]}: $(allapot "$e")   [$e]"
    done
}

# ------------------------------- JELSZÓ --------------------------------------
# Szükséges-e jelszó a kiválasztott elemekhez?
jelszo_kell() {
    local e
    for e in "$@"; do
        case "$e" in mqtt|nodered|mariadb|phpmyadmin|samba) return 0 ;; esac
    done
    return 1
}

mentett_jelszo() {
    [ -r "$JELSZOFAJL" ] && awk -F': ' '/^Jelszó/ {print $2}' "$JELSZOFAJL"
}

# Ha már van mentett jelszó, azt használjuk, hogy minden szolgáltatásé azonos legyen
jelszo_elokeszites() {
    local regi; regi=$(mentett_jelszo)
    if [ -n "$regi" ]; then
        [ -n "$JELSZO" ] && [ "$JELSZO" != "$regi" ] &&
            figyel "Már van mentett jelszó ($JELSZOFAJL), azt használom a megadott helyett."
        JELSZO="$regi"
    elif [ -z "$JELSZO" ] && [ "$MOD" = "menu" ]; then
        JELSZO=$(whiptail --title "Jelszó" --passwordbox \
            "Közös jelszó az új szolgáltatásokhoz (legalább 8 karakter).\nHa üresen hagyod, a program készít egyet." \
            10 66 3>&1 1>&2 2>&3) || return 1
    fi
    ( jelszo_beallitas ) || return 1     # ellenőrzés és mentés
    JELSZO=$(mentett_jelszo)
}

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

    # Először a hosts fájl, hogy a sudo ne panaszkodjon ismeretlen névre
    if grep -q '^127\.0\.1\.1' /etc/hosts; then
        sed "s/^127\.0\.1\.1.*/127.0.1.1\t${uj}.vallalat.helyi ${uj}/" /etc/hosts > /tmp/hosts.uj
        cat /tmp/hosts.uj > /etc/hosts; rm -f /tmp/hosts.uj
    else
        printf '127.0.1.1\t%s.vallalat.helyi %s\n' "$uj" "$uj" >> /etc/hosts
    fi
    futtat "hosztnév átállítása ($regi -> $uj)" hostnamectl set-hostname "$uj"

    # Az új Raspberry Pi OS-ben a cloud-init újraindításkor visszaírhatná a régi
    # nevet. Az első indulás után már nincs rá szükség, ezért kikapcsoljuk.
    [ -d /etc/cloud ] && touch /etc/cloud/cloud-init.disabled
    info "kártya: $IFACE   MAC: $MAC   új név: $uj"
}

# ------------------------------ CSOMAGOK -------------------------------------
# Csomagtelepítés legfeljebb 3 próbával (ha megszakad a letöltés)
apt_telepit() {
    local leiras="$1" proba; shift
    for proba in 1 2 3; do
        echo "--- $(date '+%F %T') $leiras ($proba. próba)" >> "$RESZLETES"
        if apt-get -y -o DPkg::Lock::Timeout=300 \
            -o Dpkg::Options::=--force-confold install "$@" >> "$RESZLETES" 2>&1; then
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

# Ami minden telepítéshez kell: letöltés, sudo, hangjelzés
alapok() {
    export DEBIAN_FRONTEND=noninteractive    # az apt ne kérdezzen semmit
    export NEEDRESTART_MODE=a
    futtat "csomaglista frissítése" apt-get -o DPkg::Lock::Timeout=300 update
    apt_telepit "alapcsomagok" sudo curl python3 alsa-utils
}

indit() {
    futtat "$1 engedélyezése" systemctl enable "$1"
    futtat "$1 újraindítása"  systemctl restart "$1"
}

# ------------------------------ NODE-RED -------------------------------------
nodered_telepitese() {
    cim "Node-RED telepítése ($PLATFORM)"
    local telepito=/tmp/nodered-telepito.sh
    local ideiglenes=/etc/sudoers.d/ipari-telepito
    local kapcsolok=(--confirm-install --no-init)

    # PLATFORMKÜLÖNBSÉG: Pi-n a GPIO-kezelő csomópontok is kellenek, PC-n nem
    if [ "$PLATFORM" = "Raspberry Pi" ]; then
        kapcsolok+=(--confirm-pi)
    else
        kapcsolok+=(--skip-pi)
    fi

    futtat "Node-RED telepítő letöltése" curl -fsSL -o "$telepito" "$NODERED_URL" || return
    chmod 644 "$telepito"

    # A hivatalos telepítőt NORMÁL felhasználóként kell futtatni, különben a
    # Node-RED rootként futna. Ehhez rövid időre jelszó nélküli sudo jog kell,
    # amit a telepítés után azonnal visszavonunk.
    usermod -aG sudo "$FELH"
    echo "$FELH ALL=(ALL) NOPASSWD: ALL" > "$ideiglenes"
    chmod 440 "$ideiglenes"
    trap 'rm -f /etc/sudoers.d/ipari-telepito' EXIT
    info "Node.js és Node-RED telepítése, Pi 3-on ez 10-20 perc is lehet..."
    futtat "Node-RED telepítése $FELH felhasználóként" \
        sudo -u "$FELH" -H env USER="$FELH" bash -c 'cd ~ && bash "$@"' _ \
        "$telepito" "${kapcsolok[@]}" < /dev/null
    rm -f "$ideiglenes"

    if ! command -v node-red > /dev/null; then
        eredmeny hiba "A node-red parancs nem található a telepítés után"
        return
    fi
    # Saját gyorsítótár kell: a közösben root tulajdonú fájlok lehetnek (EACCES)
    futtat "Node-RED dashboard telepítése" \
        sudo -u "$FELH" -H bash -c 'mkdir -p ~/.node-red && cd ~/.node-red && gyt=$(mktemp -d) && npm install --cache "$gyt" --no-audit --no-fund @flowfuse/node-red-dashboard && rm -rf "$gyt"'
    [ "$MEGTART" -eq 1 ] || futtat "Node-RED jelszavas védelme" nodered_jelszo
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

# ------------------------- EGYES SZOLGÁLTATÁSOK ------------------------------
mqtt_telepitese() {
    apt_telepit "mosquitto (MQTT)" mosquitto mosquitto-clients || return
    # Ha más már beállította az 1883-as portot, nem írjuk felül a munkáját
    local masik
    masik=$(grep -lsE '^[[:space:]]*(listener|port)[[:space:]]+1883' \
        /etc/mosquitto/mosquitto.conf /etc/mosquitto/conf.d/*.conf | grep -v '/ipari.conf$')
    if [ -n "$masik" ]; then
        figyel "Az MQTT már be van állítva itt: $masik - változatlanul hagyom."
    else
        futtat "MQTT felhasználó létrehozása" \
            mosquitto_passwd -b -c /etc/mosquitto/ipari_jelszo "$IPARI_USER" "$JELSZO"
        chown root:mosquitto /etc/mosquitto/ipari_jelszo
        chmod 640 /etc/mosquitto/ipari_jelszo
        printf 'listener 1883\nallow_anonymous false\npassword_file /etc/mosquitto/ipari_jelszo\n' \
            > /etc/mosquitto/conf.d/ipari.conf
    fi
    indit mosquitto
}

mariadb_telepitese() {
    apt_telepit "mariadb-server" mariadb-server || return
    indit mariadb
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
}

phpmyadmin_telepitese() {
    # A phpMyAdmin telepítője kérdezne: a válaszokat előre megadjuk
    debconf-set-selections <<VEGE
phpmyadmin phpmyadmin/reconfigure-webserver multiselect apache2
phpmyadmin phpmyadmin/dbconfig-install boolean true
phpmyadmin phpmyadmin/mysql/app-pass password $JELSZO
phpmyadmin phpmyadmin/app-password-confirm password $JELSZO
VEGE
    apt_telepit "phpmyadmin" phpmyadmin && futtat "apache2 újraindítása" systemctl restart apache2
}

samba_telepitese() {
    apt_telepit "samba" samba || return
    mkdir -p "$MEGOSZTAS/naplok" "$MEGOSZTAS/konfig"
    chown -R "$FELH": "$MEGOSZTAS"
    if ! grep -q '^\[ipari\]' /etc/samba/smb.conf; then
        mentes /etc/samba/smb.conf
        cat >> /etc/samba/smb.conf <<VEGE

[ipari]
   comment = Ipari konfiguraciok es naplok
   path = $MEGOSZTAS
   valid users = $FELH
   read only = no
   browseable = yes
VEGE
    fi
    futtat "Samba felhasználó ($FELH)" samba_felhasznalo
    indit smbd
}

samba_felhasznalo() { printf '%s\n%s\n' "$JELSZO" "$JELSZO" | smbpasswd -a -s "$FELH"; }

# ------------------------------- TŰZFAL --------------------------------------
portnyitas() {
    local port
    for port in ${PORTOK[$1]:-}; do
        futtat "port engedélyezése: $port (${NEV[$1]})" ufw allow "$port" comment "${NEV[$1]}"
    done
}

# Csak a ténylegesen telepített szolgáltatások portjai nyílnak meg.
# A meglévő szabályokat nem törli, mert más munkája is lehet köztük.
tuzfal_beallitas() {
    apt_telepit "ufw" ufw || return
    futtat "bejövő forgalom tiltása" ufw default deny incoming
    futtat "kimenő forgalom engedélyezése" ufw default allow outgoing
    local e
    for e in "${ELEMEK[@]}"; do
        [ -n "${PORTOK[$e]:-}" ] && telepitve "$e" && portnyitas "$e"
    done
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

# ------------------------- A KIVÁLASZTOTTAK TELEPÍTÉSE -----------------------
telepit_egyet() {
    cim "${NEV[$1]}"
    case "$1" in
        eszkozok)   apt_telepit "hibakereső eszközök" "${ESZKOZOK[@]}" ;;
        ssh)        apt_telepit "openssh-server" openssh-server && indit ssh ;;
        mqtt)       mqtt_telepitese ;;
        nodered)    nodered_telepitese ;;
        apache)     apt_telepit "apache2 és PHP" apache2 php libapache2-mod-php php-mysql && indit apache2 ;;
        mariadb)    mariadb_telepitese ;;
        phpmyadmin) phpmyadmin_telepitese ;;
        samba)      samba_telepitese ;;
        cockpit)    apt_telepit "cockpit" --no-install-recommends cockpit && indit cockpit.socket ;;
        hosztnev)   mentes /etc/hosts; hosztnev_beallitas ;;
        tuzfal)     tuzfal_beallitas ;;
    esac
}

# telepites elem1 elem2 ...
telepites() {
    local -A kell=()
    local e sor=()
    for e in "$@"; do
        [ -n "${NEV[$e]:-}" ] || { echo "Ismeretlen elem: $e (lehet: ${ELEMEK[*]})"; return 1; }
        kell[$e]=1
    done
    # A phpMyAdmin nem működik webszerver és adatbázis nélkül
    if [ -n "${kell[phpmyadmin]:-}" ]; then
        for e in apache mariadb; do
            if [ -z "${kell[$e]:-}" ] && ! telepitve "$e"; then
                figyel "A phpMyAdminhoz ez is kell, hozzáveszem: ${NEV[$e]}"
                kell[$e]=1
            fi
        done
    fi
    for e in "${ELEMEK[@]}"; do [ -n "${kell[$e]:-}" ] && sor+=("$e"); done
    [ "${#sor[@]}" -gt 0 ] || { echo "Nincs mit telepíteni."; return 0; }

    if jelszo_kell "${sor[@]}"; then
        jelszo_elokeszites || { echo "Telepítés megszakítva."; return 1; }
    fi
    HIBAK=0; EREDMENYEK=()
    : > "$RESZLETES"; chmod 600 "$RESZLETES"
    cim "Telepítés: ${sor[*]}"
    alapok
    for e in "${sor[@]}"; do telepit_egyet "$e"; done

    # Ha a tűzfal már régebben be volt kapcsolva, az új szolgáltatások portja is kell
    if [ -z "${kell[tuzfal]:-}" ] && tuzfal_aktiv; then
        cim "Portok megnyitása a tűzfalon"
        for e in "${sor[@]}"; do telepitve "$e" && portnyitas "$e"; done
    fi
    ellenorzes
    osszegzes
}

hianyzok() {
    local e
    for e in "${ELEMEK[@]}"; do telepitve "$e" || echo "$e"; done
}

# --------------------------------- TÖRLÉS ------------------------------------
# Két módja van:
#  - csak a program: a beállítások és az adatok a helyükön maradnak
#  - mindent (TELJES=1): ezek is eltűnnek a helyükről, de előbb a
#    /root/bicska-mentes/<dátum> mappába kerülnek, így visszahozhatók

# Mely csomagok tartoznak az elemhez? Csak a ténylegesen telepítetteket adja vissza.
torlendo_csomagok() {
    local cs lista=()
    case "$1" in
        # A curl és a git marad: az ellenőrzéshez és a szkript frissítéséhez kell
        eszkozok)   for cs in "${ESZKOZOK[@]}"; do
                        case "$cs" in curl|git) ;; *) lista+=("$cs") ;; esac
                    done ;;
        ssh)        lista=(openssh-server) ;;
        mqtt)       lista=(mosquitto mosquitto-clients) ;;
        apache)     lista=(apache2) ;;
        mariadb)    lista=(mariadb-server) ;;
        phpmyadmin) lista=(phpmyadmin) ;;
        samba)      lista=(samba) ;;
        cockpit)    lista=(cockpit cockpit-ws cockpit-system cockpit-bridge) ;;
    esac
    for cs in "${lista[@]}"; do csomag_fent "$cs" && echo "$cs"; done
    # Teljes törlésnél az Apache PHP modulja is megy, különben az
    # újratelepített Apache nem kapcsolná be, és a PHP oldalak nem futnának
    [ "$1" = "apache" ] && [ "$TELJES" -eq 1 ] && php_csomagok
    return 0
}

php_csomagok() {
    dpkg-query -W -f='${db:Status-Status} ${Package}\n' \
        php 'php[0-9]*.[0-9]' 'libapache2-mod-php*' 2>/dev/null | awk '$1 == "installed" {print $2}'
}

# Áthelyezés, illetve másolás a mentésmappába, az eredeti útvonal megtartásával
mentesbe_mozgat() {
    local ut
    for ut in "$@"; do
        [ -e "$ut" ] || continue
        mkdir -p "$MENTES$(dirname "$ut")" && mv "$ut" "$MENTES$ut" || return 1
        info "áthelyezve a mentésbe: $ut"
    done
}
mentesbe_masol() {
    local ut
    for ut in "$@"; do
        [ -e "$ut" ] || continue
        mkdir -p "$MENTES$(dirname "$ut")" && cp -a "$ut" "$MENTES$ut" || return 1
        info "másolat a mentésben: $ut"
    done
}

# A smb.conf közös fájl: csak a saját [ipari] részünket vesszük ki belőle
samba_beallitas_torlese() {
    smbpasswd -x "$FELH" >> "$RESZLETES" 2>&1
    [ -e /etc/samba/smb.conf ] || return 0
    awk '/^\[/ {ki = ($0 ~ /^\[ipari\]/)} !ki' "$MENTES/etc/samba/smb.conf" > /etc/samba/smb.conf
}

# Teljes törlésnél: adatok és beállítások mentése, a csomag eltávolítása ELŐTT.
# Ha a mentés nem sikerül, az elemet nem töröljük.
adatok_mentese() {
    case "$1" in
        ssh)        mentesbe_masol /etc/ssh ;;
        mqtt)       mentesbe_mozgat /etc/mosquitto /var/lib/mosquitto /var/log/mosquitto ;;
        nodered)    mentesbe_mozgat "$FELH_HOME/.node-red" ;;
        apache)     mentesbe_masol /etc/apache2 ;;
        mariadb)    mentesbe_masol /etc/mysql && mentesbe_mozgat /var/lib/mysql ;;
        phpmyadmin) mentesbe_masol /etc/phpmyadmin /var/lib/phpmyadmin || return 1
                    printf '%s\n' "phpmyadmin phpmyadmin/dbconfig-remove boolean true" \
                        "phpmyadmin phpmyadmin/purge boolean true" | debconf-set-selections ;;
        samba)      mentesbe_masol /etc/samba && samba_beallitas_torlese &&
                        mentesbe_mozgat "$MEGOSZTAS" ;;
        cockpit)    mentesbe_masol /etc/cockpit ;;
        tuzfal)     mentesbe_masol /etc/ufw ;;
    esac
}

# A MariaDB-ben lévő saját adatbázisok neve, hogy lásd, mi veszne el
adatbazisok() {
    mariadb -Nse 'SHOW DATABASES' 2>/dev/null |
        grep -vxE 'mysql|sys|information_schema|performance_schema' | tr '\n' ' '
}

# Az apt előzetes próbája (-s): mi tűnne el összesen, a függőségekkel együtt?
torles_proba() { LC_ALL=C apt-get -s remove "$@" 2>/dev/null | awk '/^Remv/ {print $2}'; }

# Azok az eszközök, amelyekre más program nem épül. Például a MariaDB-nek kell
# az lsof: ha azt törölnénk, az apt az adatbázis-szervert is levenné.
szabad_eszkozok() {
    local cs mas
    for cs in $(torlendo_csomagok eszkozok); do
        mas=$(torles_proba "$cs" | grep -vxF "$(printf '%s\n' "${ESZKOZOK[@]}")")
        [ -z "$mas" ] && echo "$cs"
    done
}

# Törölhető elemek: ami fent van. A hosztnevet nem lehet törölni, csak átírni.
torolhetok() {
    local e
    for e in "${ELEMEK[@]}"; do
        [ "$e" = "hosztnev" ] && continue
        if [ "$e" = "eszkozok" ]; then
            [ -n "$(torlendo_csomagok eszkozok)" ] && echo "$e"
        elif telepitve "$e"; then
            echo "$e"
        fi
    done
}

# Van-e most élő SSH kapcsolat? Ha igen, az SSH törlésével kizárnánk magunkat.
ssh_kapcsolat() { [ -n "$(ss -Htn state established '( sport = :22 )' 2>/dev/null)" ]; }

# Biztonsági kérdés. Az alapértelmezett válasz mindig a NEM.
# Teljes törlésnél be kell gépelni, hogy TORLES.
megerosites() {
    if [ "$TELJES" -eq 1 ]; then
        local szo
        if [ "$MOD" = "menu" ]; then
            whiptail --title "TELJES TÖRLÉS" --defaultno --scrolltext \
                --yes-button "Tovább" --no-button "Mégse" --yesno "$1" 20 74 || return 1
            szo=$(whiptail --title "TELJES TÖRLÉS" --inputbox \
                "Ha biztos vagy benne, írd be nagybetűkkel: TORLES" 9 60 3>&1 1>&2 2>&3) || return 1
        else
            echo -e "\n$1\n"
            read -r -p "Ha biztos vagy benne, írd be nagybetűkkel, hogy TORLES: " szo
        fi
        [ "$szo" = "TORLES" ]
    elif [ "$MOD" = "menu" ]; then
        whiptail --title "BIZTOSAN TÖRLÖD?" --defaultno --scrolltext \
            --yes-button "Igen, törlöm" --no-button "Nem" --yesno "$1" 20 74
    else
        local v
        echo -e "\n$1\n"
        read -r -p "Biztosan törlöd? Írd be, hogy igen: " v
        [ "$v" = "igen" ]
    fi
}

nodered_torlese() {
    futtat "Node-RED leállítása" systemctl disable --now nodered
    futtat "Node-RED eltávolítása" npm uninstall -g --no-audit --no-fund node-red
    rm -f /lib/systemd/system/nodered.service /usr/bin/node-red-start \
          /usr/bin/node-red-stop /usr/bin/node-red-restart /usr/bin/node-red-log
    systemctl daemon-reload
    hash -r        # a bash felejtse el a törölt parancs helyét
}

mariadb_leallt() {
    local i
    for i in $(seq 20); do pgrep -x mariadbd > /dev/null || return 0; sleep 1; done
    return 1
}

torol_egyet() {
    cim "Törlés: ${NEV[$1]}"
    local port cs csomagok muvelet=remove
    # A port bezárása az elején van, mert a végén már lehet, hogy nincs ufw
    if tuzfal_aktiv; then
        for port in ${PORTOK[$1]:-}; do
            futtat "port bezárása: $port" ufw delete allow "$port"
        done
    fi
    if [ "$TELJES" -eq 1 ]; then
        muvelet=purge
        # Leállítjuk, hogy mentés közben ne írjon a fájljaiba
        [ -n "${SZOLG[$1]:-}" ] && systemctl stop "${SZOLG[$1]}" >> "$RESZLETES" 2>&1
        [ "$1" = "mariadb" ] && ! mariadb_leallt && {
            eredmeny hiba "${NEV[$1]}: nem állt le, ezért nem törlöm"; return; }
        if ! adatok_mentese "$1"; then
            eredmeny hiba "${NEV[$1]}: a mentés nem sikerült, ezért nem törlöm (ami már átkerült: $MENTES)"
            [ -n "${SZOLG[$1]:-}" ] && systemctl start "${SZOLG[$1]}" >> "$RESZLETES" 2>&1
            return
        fi
    fi
    case "$1" in
        nodered) nodered_torlese ;;
        tuzfal)  futtat "tűzfal kikapcsolása" ufw --force disable
                 [ "$TELJES" -eq 1 ] && futtat "ufw eltávolítása" apt-get -y purge ufw ;;
        *)  [ -n "${SZOLG[$1]:-}" ] &&
                futtat "${SZOLG[$1]} leállítása" systemctl disable --now "${SZOLG[$1]}"
            if [ "$1" = "eszkozok" ]; then csomagok=("${ESZKOZ_TORLENDO[@]}")
            else mapfile -t csomagok < <(torlendo_csomagok "$1"); fi
            [ "${#csomagok[@]}" -gt 0 ] &&
                futtat "csomagok eltávolítása" apt-get -y -o DPkg::Lock::Timeout=300 \
                    "$muvelet" "${csomagok[@]}" ;;
    esac
    if [ "$1" = "tuzfal" ]; then
        if tuzfal_aktiv; then eredmeny hiba "${NEV[$1]}: még mindig aktív"
        else eredmeny ok "${NEV[$1]}: kikapcsolva"; fi
    elif [ "$1" = "eszkozok" ]; then
        for cs in "${ESZKOZ_TORLENDO[@]}"; do
            csomag_fent "$cs" && { eredmeny hiba "$cs: még mindig telepítve van"; return; }
        done
        eredmeny ok "${NEV[$1]}: ${#ESZKOZ_TORLENDO[@]} csomag eltávolítva"
    elif [[ " $(torolhetok | tr '\n' ' ') " == *" $1 "* ]]; then
        eredmeny hiba "${NEV[$1]}: még mindig telepítve van"
    else
        eredmeny ok "${NEV[$1]}: eltávolítva"
    fi
}

# torles elem1 elem2 ...
torles() {
    local -A kell=()
    local e sor=() csomagok=() mind szoveg
    for e in "$@"; do
        [ -n "${NEV[$e]:-}" ] || { echo "Ismeretlen elem: $e (lehet: ${ELEMEK[*]})"; return 1; }
        if [[ " $(torolhetok | tr '\n' ' ') " != *" $e "* ]]; then
            figyel "${NEV[$e]}: nincs telepítve vagy nem törölhető, kihagyom."
        elif [ "$e" = "ssh" ] && ssh_kapcsolat; then
            figyel "Az SSH-t nem törlöm, mert most is van élő SSH kapcsolat. Ezt a gép előtt ülve tedd."
        else
            kell[$e]=1
        fi
    done
    # Webszerver vagy adatbázis nélkül a phpMyAdmin sem működne
    if [ -n "${kell[apache]:-}${kell[mariadb]:-}" ] && telepitve phpmyadmin; then
        kell[phpmyadmin]=1
    fi
    ESZKOZ_TORLENDO=()
    if [ -n "${kell[eszkozok]:-}" ]; then
        info "Megnézem, mely eszközökre épül más program..."
        mapfile -t ESZKOZ_TORLENDO < <(szabad_eszkozok)
        [ "${#ESZKOZ_TORLENDO[@]}" -gt 0 ] || unset 'kell[eszkozok]'
    fi
    for e in "${ELEMEK[@]}"; do [ -n "${kell[$e]:-}" ] && sor+=("$e"); done
    [ "${#sor[@]}" -gt 0 ] || { echo "Nincs mit törölni."; return 0; }

    szoveg="Ezeket fogom törölni:\n"
    for e in "${sor[@]}"; do
        if [ "$e" = "tuzfal" ] && [ "$TELJES" -eq 1 ]; then
            szoveg+="  - ${NEV[$e]}: kikapcsolom és eltávolítom, a gép védelem nélkül marad\n"
        elif [ "$e" = "tuzfal" ]; then szoveg+="  - ${NEV[$e]}: csak KIKAPCSOLOM, a gép védelem nélkül marad\n"
        else szoveg+="  - ${NEV[$e]}\n"; fi
        if [ "$e" = "eszkozok" ]; then csomagok+=("${ESZKOZ_TORLENDO[@]}")
        else mapfile -t -O "${#csomagok[@]}" csomagok < <(torlendo_csomagok "$e"); fi
    done
    if [ "${#csomagok[@]}" -gt 0 ]; then
        mind=$(torles_proba "${csomagok[@]}" | tr '\n' ' ')
        # Ha a törlés egy be nem jelölt szolgáltatást is magával vinne, megállunk
        for e in "${!CSOMAG[@]}"; do
            if [ -z "${kell[$e]:-}" ] && [[ " $mind" == *" ${CSOMAG[$e]} "* ]]; then
                echo "Nem töröltem semmit: ez magával vinné ezt is: ${NEV[$e]}."
                echo "Ha azt is törölni akarod, jelöld be mindkettőt."
                return 1
            fi
        done
        szoveg+="\nEltávolított csomagok:\n$mind\n"
    fi
    if [ "$TELJES" -eq 1 ]; then
        MENTES="/root/bicska-mentes/$(date +%F-%H%M%S)"
        [ -n "${kell[mariadb]:-}" ] &&
            szoveg+="\nMINDEN adatbázis eltűnik, nem csak a tiéd: $(adatbazisok)\n"
        szoveg+="\nA BEÁLLÍTÁSOK ÉS AZ ADATOK IS TÖRLŐDNEK!\nMentés ide készül: $MENTES"
    else
        szoveg+="\nA beállítások és az adatok a gépen maradnak."
    fi
    megerosites "$szoveg" || { echo "Nem töröltem semmit."; return 0; }

    HIBAK=0; EREDMENYEK=()
    : > "$RESZLETES"; chmod 600 "$RESZLETES"
    export DEBIAN_FRONTEND=noninteractive
    # Fordított sorrend: előbb a phpMyAdmin, csak utána az Apache és a MariaDB
    local i
    if [ "$TELJES" -eq 1 ]; then
        mkdir -p "$MENTES" && chmod 700 /root/bicska-mentes "$MENTES" ||
            { echo "Nem tudtam mentésmappát készíteni, nem töröltem semmit."; return 1; }
        [ -e "$JELSZOFAJL" ] && cp -a "$JELSZOFAJL" "$MENTES/"
    fi
    for ((i = ${#sor[@]} - 1; i >= 0; i--)); do torol_egyet "${sor[$i]}"; done
    if [ "$TELJES" -eq 1 ]; then
        # A közös jelszófájl csak akkor mehet, ha már senki nem használja
        local hasznalja=0
        for e in mqtt nodered mariadb phpmyadmin samba; do telepitve "$e" && hasznalja=1; done
        [ "$hasznalja" -eq 0 ] && rm -f "$JELSZOFAJL"
    fi
    naplo_iras
    cim "Törlés vége"
    info "Napló: $NAPLO"
    [ "$TELJES" -eq 1 ] && info "Mentés: $MENTES ($(du -sh "$MENTES" | cut -f1))"
    if [ "$HIBAK" -eq 0 ]; then echo -e "${ZOLD}✔ A TÖRLÉS SIKERES${ALAP}"
    else echo -e "${PIROS}✘ SIKERTELEN ELEMEK SZÁMA: $HIBAK${ALAP}"; fi
}

# ----------------------------- ÚJRATELEPÍTÉS ---------------------------------
# A programfájlokat cseréli le. A meglévő beállítások és adatok maradnak, a
# hiányzó gyári beállításfájlokat viszont pótolja (--force-confmiss).
ujra_csomagok() {
    local cs lista=()
    case "$1" in
        eszkozok) lista=("${ESZKOZOK[@]}") ;;
        ssh)      lista=(openssh-server openssh-sftp-server) ;;
        apache)   mapfile -t lista < <(php_csomagok); lista+=(apache2 apache2-bin apache2-data) ;;
        mariadb)  lista=(mariadb-server mariadb-server-core mariadb-client) ;;
        samba)    lista=(samba samba-common samba-common-bin samba-libs) ;;
        tuzfal)   lista=(ufw) ;;
        *)        mapfile -t lista < <(torlendo_csomagok "$1") ;;
    esac
    for cs in "${lista[@]}"; do csomag_fent "$cs" && echo "$cs"; done
}

ujratelepit_egyet() {
    cim "Újratelepítés: ${NEV[$1]}"
    local csomagok
    if [ "$1" = "nodered" ]; then
        MEGTART=1; nodered_telepitese; MEGTART=0
        return
    fi
    mapfile -t csomagok < <(ujra_csomagok "$1")
    apt_telepit "${NEV[$1]} újratelepítése" --reinstall \
        -o Dpkg::Options::=--force-confmiss "${csomagok[@]}" || return
    [ -n "${SZOLG[$1]:-}" ] && indit "${SZOLG[$1]}"
    [ "$1" = "phpmyadmin" ] && futtat "apache2 újraindítása" systemctl restart apache2
    [ "$1" = "tuzfal" ] && futtat "tűzfal bekapcsolása" ufw --force enable
}

# Újratelepíthető elemek: minden, ami fent van (a hosztnév nem program)
ujratelepithetok() {
    local e
    for e in "${ELEMEK[@]}"; do [ "$e" != "hosztnev" ] && telepitve "$e" && echo "$e"; done
}

# ujratelepites elem1 elem2 ...
ujratelepites() {
    local -A kell=()
    local e sor=()
    for e in "$@"; do
        [ -n "${NEV[$e]:-}" ] || { echo "Ismeretlen elem: $e (lehet: ${ELEMEK[*]})"; return 1; }
        if [ "$e" != "hosztnev" ] && telepitve "$e"; then kell[$e]=1
        else figyel "${NEV[$e]}: nincs telepítve vagy nem telepíthető újra, kihagyom."; fi
    done
    for e in "${ELEMEK[@]}"; do [ -n "${kell[$e]:-}" ] && sor+=("$e"); done
    [ "${#sor[@]}" -gt 0 ] || { echo "Nincs mit újratelepíteni."; return 0; }
    HIBAK=0; EREDMENYEK=()
    : > "$RESZLETES"; chmod 600 "$RESZLETES"
    alapok
    for e in "${sor[@]}"; do ujratelepit_egyet "$e"; done
    ellenorzes
    osszegzes
}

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
    mosquitto_sub -h localhost -u "$IPARI_USER" -P "$JELSZO" -t ipari/proba -C 1 -W 8 > "$ki" 2>/dev/null &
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

# Csak azt ellenőrzi, ami telepítve van
ellenorzes() {
    cim "Ellenőrzés"
    [ -n "$JELSZO" ] || JELSZO=$(mentett_jelszo)
    local e fok
    for e in "${ELEMEK[@]}"; do
        if ! telepitve "$e"; then
            info "- ${NEV[$e]}: $(allapot "$e"), kihagyva"
            continue
        fi
        if [ -z "${SZOLG[$e]:-}" ] || systemctl is-active --quiet "${SZOLG[$e]}"; then
            eredmeny ok "${NEV[$e]}: $(allapot "$e")"
        else
            eredmeny hiba "${NEV[$e]} NEM fut (systemctl status ${SZOLG[$e]})"
            continue
        fi
        case "$e" in
            nodered)
                info "várakozás a Node-RED felületére (Pi-n akár 1-2 perc)..."
                if webre_var http://localhost:1880/ 180; then eredmeny ok "Node-RED felülete elérhető (1880)"
                else eredmeny hiba "Node-RED felülete nem érhető el (1880)"; fi ;;
            phpmyadmin)
                if webre_var http://localhost/phpmyadmin/ 15; then eredmeny ok "phpMyAdmin weboldala elérhető"
                else eredmeny hiba "phpMyAdmin weboldala nem érhető el"; fi ;;
            mqtt)
                # Csak akkor próbálható, ha a jelszavas beállítás a miénk
                if [ -n "$JELSZO" ] && [ -e /etc/mosquitto/conf.d/ipari.conf ]; then
                    if mqtt_proba; then eredmeny ok "MQTT próbaüzenet megérkezett"
                    else eredmeny hiba "MQTT próbaüzenet nem érkezett meg"; fi
                fi ;;
            mariadb)
                if [ -n "$JELSZO" ] && [ -d "/var/lib/mysql/$ADATBAZIS" ]; then
                    if mariadb -u "$IPARI_USER" -p"$JELSZO" "$ADATBAZIS" \
                        -e "INSERT INTO meresek (szenzor, ertek) VALUES ('bicska_proba', 1);" 2>/dev/null
                    then eredmeny ok "Adatbázisba írás működik"
                    else eredmeny hiba "Adatbázisba írás nem működik"; fi
                fi ;;
        esac
    done
    if [ "$PLATFORM" = "Raspberry Pi" ]; then
        if fok=$(homerseklet); then eredmeny ok "CPU hőmérséklet: $fok °C"
        else eredmeny hiba "CPU hőmérséklet nem olvasható"; fi
    fi
}

# ------------------------------- NAPLÓ ---------------------------------------
naplo_iras() {
    {
        echo "IPARIBICSKA - ÖSSZEGZÉS"
        echo "Dátum:         $(date '+%Y-%m-%d %H:%M:%S')"
        echo "Platform:      $PLATFORM"
        echo "Modell:        $MODELL"
        echo "Architektúra:  $ARCH"
        echo "Rendszer:      $OS_NEV"
        echo "Hosztnév:      $(hostname)"
        echo "IP-cím:        $(hostname -I 2>/dev/null)"
        echo
        echo "ÁLLAPOT"
        local e
        for e in "${ELEMEK[@]}"; do echo "${NEV[$e]}: $(allapot "$e")"; done
        echo
        echo "ELLENŐRZÉS"
        [ "${#EREDMENYEK[@]}" -gt 0 ] && printf '%s\n' "${EREDMENYEK[@]}"
        echo
        if [ "$HIBAK" -eq 0 ]; then echo "VÉGEREDMÉNY: SIKERES, nincs hiba"
        else echo "VÉGEREDMÉNY: HIBÁS, sikertelen elemek száma: $HIBAK"; fi
    } > "$NAPLO"
    chmod 644 "$NAPLO"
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
    { echo timer > "$ut/trigger" && echo "$3" > "$ut/delay_on" && echo "$4" > "$ut/delay_off"; } 2>/dev/null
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
    info "Napló:  $NAPLO"
    [ -r "$JELSZOFAJL" ] && info "Jelszó: $JELSZOFAJL"
    if [ "$HIBAK" -eq 0 ]; then
        echo -e "\n${ZOLD}✔ MINDEN RENDBEN${ALAP}"
        visszajelzes ok
    else
        echo -e "\n${PIROS}✘ SIKERTELEN ELEMEK SZÁMA: $HIBAK${ALAP}"
        visszajelzes hiba
    fi
}

# -------------------------------- MENÜ ---------------------------------------
var_enter() { echo; read -r -p "Nyomj Entert a menühöz... " _; }

# Bejelölős lista. Csak a hiányzó elemek jelölhetők be, a telepítettek a
# lista fölött látszanak.
valaszto() {
    local e sorok=() megvan="" valasztas db
    clear
    echo "Telepített elemek keresése..."
    for e in "${ELEMEK[@]}"; do
        if telepitve "$e"; then megvan+="${megvan:+, }${NEV[$e]}"
        else sorok+=("$e" "${NEV[$e]}: $(allapot "$e")" OFF); fi
    done
    db=$((${#sorok[@]} / 3))
    if [ "$db" -eq 0 ]; then
        whiptail --title "Mit telepítsek?" --msgbox "Már minden elem telepítve van ezen a gépen." 8 60
        return 0
    fi
    valasztas=$(whiptail --title "Mit telepítsek?" --separate-output \
        --ok-button "Telepítés" --cancel-button "Vissza" --checklist \
        "Szóköz: bejelölés   Tab: gombok   Enter: indítás\nMÁR TELEPÍTVE: ${megvan:-semmi}" \
        $((db + 12)) 76 "$db" "${sorok[@]}" 3>&1 1>&2 2>&3) || return 0
    if [ -z "$valasztas" ]; then
        whiptail --msgbox "Semmit nem jelöltél be. A szóköz billentyűvel tudsz jelölni." 8 64
        return 0
    fi
    # shellcheck disable=SC2086   # itt szándékosan szavakra bontjuk a listát
    clear; telepites $valasztas; var_enter
}

torles_valaszto() {
    local e sorok=() valasztas db mod
    clear
    echo "Telepített elemek keresése..."
    for e in $(torolhetok); do sorok+=("$e" "${NEV[$e]}: $(allapot "$e")" OFF); done
    db=$((${#sorok[@]} / 3))
    if [ "$db" -eq 0 ]; then
        whiptail --title "Mit töröljek?" --msgbox "Nincs törölhető elem." 8 50
        return 0
    fi
    valasztas=$(whiptail --title "Mit TÖRÖLJEK?" --separate-output \
        --ok-button "Törlés" --cancel-button "Vissza" --checklist \
        "Szóköz: bejelölés   Tab: gombok   Enter: tovább\nTörlés előtt még rákérdezek." \
        $((db + 10)) 76 "$db" "${sorok[@]}" 3>&1 1>&2 2>&3) || return 0
    if [ -z "$valasztas" ]; then
        whiptail --msgbox "Semmit nem jelöltél be. A szóköz billentyűvel tudsz jelölni." 8 64
        return 0
    fi
    # shellcheck disable=SC2086
    mod=$(whiptail --title "Hogyan töröljem?" --ok-button "Tovább" --cancel-button "Mégse" --menu \
        "A beállításokkal és az adatokkal mi legyen?" 11 74 2 \
        1 "Maradjanak meg, csak a programot töröld" \
        2 "Azokat is töröld (mentés készül róluk)" 3>&1 1>&2 2>&3) || return 0
    [ "$mod" = "2" ] && TELJES=1
    # shellcheck disable=SC2086
    clear; torles $valasztas; TELJES=0; var_enter
}

ujra_valaszto() {
    local e sorok=() valasztas db
    clear
    echo "Telepített elemek keresése..."
    for e in $(ujratelepithetok); do sorok+=("$e" "${NEV[$e]}: $(allapot "$e")" OFF); done
    db=$((${#sorok[@]} / 3))
    if [ "$db" -eq 0 ]; then
        whiptail --title "Mit telepítsek újra?" --msgbox "Még semmi nincs telepítve." 8 50
        return 0
    fi
    valasztas=$(whiptail --title "Mit telepítsek újra?" --separate-output \
        --ok-button "Újratelepítés" --cancel-button "Vissza" --checklist \
        "Szóköz: bejelölés   Tab: gombok   Enter: indítás\nA beállítások és az adatok megmaradnak." \
        $((db + 10)) 76 "$db" "${sorok[@]}" 3>&1 1>&2 2>&3) || return 0
    if [ -z "$valasztas" ]; then
        whiptail --msgbox "Semmit nem jelöltél be. A szóköz billentyűvel tudsz jelölni." 8 64
        return 0
    fi
    # shellcheck disable=SC2086
    clear; ujratelepites $valasztas; var_enter
}

menu() {
    local v
    if ! command -v whiptail > /dev/null; then
        echo "A menühöz szükséges whiptail telepítése..."
        apt-get install -y whiptail >> "$RESZLETES" 2>&1 ||
            { echo "Nem sikerült. Használd így: --telepit=mqtt,nodered"; return 1; }
    fi
    while true; do
        v=$(whiptail --title "Iparibicska - $PLATFORM ($(hostname))" \
            --ok-button "Kiválaszt" --cancel-button "Kilépés" --menu \
            "Mit szeretnél csinálni?" 18 66 8 \
            1 "Telepítés: elemek bejelölése" \
            2 "Minden hiányzó elem telepítése" \
            3 "Mi van már telepítve?" \
            4 "Működés ellenőrzése" \
            5 "Wifi beállítása (kliens / AP)" \
            6 "Hang és LED kipróbálása" \
            7 "Szolgáltatások törlése" \
            8 "Újratelepítés (a beállítások megmaradnak)" 3>&1 1>&2 2>&3) || { clear; return 0; }
        case "$v" in
            1) valaszto ;;
            2) if whiptail --yesno --yes-button "Igen" --no-button "Nem" \
                    "Telepítsem az összes hiányzó elemet?\nEz a hosztnevet és a tűzfalat is beállítja." 9 60; then
                   local h; mapfile -t h < <(hianyzok)
                   clear; telepites "${h[@]}"; var_enter
               fi ;;
            3) clear; allapot_lista; var_enter ;;
            4) clear; HIBAK=0; EREDMENYEK=(); ellenorzes; osszegzes; var_enter ;;
            5) clear; wifi_menu; var_enter ;;
            6) clear; [ -n "$JELSZO" ] || JELSZO=$(mentett_jelszo)
               visszajelzes ok; sleep 1; visszajelzes hiba; var_enter ;;
            7) torles_valaszto ;;
            8) ujra_valaszto ;;
        esac
    done
}

# ------------------------------ FŐPROGRAM ------------------------------------
while [ $# -gt 0 ]; do
    case "$1" in
        --jelszo=*)   JELSZO="${1#*=}" ;;
        --telepit=*)  MOD="telepit"; LISTA="${1#*=}" ;;
        --torol-mindent=*) MOD="torol"; TELJES=1; LISTA="${1#*=}" ;;
        --ujratelepit=*)   MOD="ujra"; LISTA="${1#*=}" ;;
        --torol=*)    MOD="torol"; LISTA="${1#*=}" ;;
        --hianyzo)    MOD="hianyzo" ;;
        --allapot)    MOD="allapot" ;;
        --ellenorzes) MOD="ellenorzes" ;;
        --wifi)       MOD="wifi" ;;
        -h|--help)    sugo; exit 0 ;;
        *)            echo "Ismeretlen kapcsoló: $1"; sugo; exit 1 ;;
    esac
    shift
done

if [ "$(id -u)" -ne 0 ]; then
    echo "Root jog kell hozzá:  sudo bash iparibicska.sh"
    exit 1
fi

export PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"
touch "$RESZLETES"; chmod 600 "$RESZLETES"
platform_felismeres
felhasznalo_keresese
interfesz_keresese

# shellcheck disable=SC2046,SC2086   # a listákat szándékosan bontjuk szavakra
case "$MOD" in
    menu)       menu; exit $? ;;
    telepit)    telepites ${LISTA//,/ } || exit 1 ;;
    ujra)       ujratelepites ${LISTA//,/ } || exit 1 ;;
    torol)      torles ${LISTA//,/ } || exit 1 ;;
    hianyzo)    telepites $(hianyzok) || exit 1 ;;
    allapot)    allapot_lista ;;
    ellenorzes) ellenorzes; osszegzes ;;
    wifi)       wifi_menu; exit $? ;;
esac

[ "$HIBAK" -eq 0 ]        # kilépési kód: 0 = siker, 1 = hiba
