#!/usr/bin/env bash
# Interaktivní instalátor vaha-webapp pro čistou instalaci na Debian 13.
# Spouštěj jako root z adresáře, kam jsi naklonoval tento repozitář:
#
#   git clone https://github.com/UJBenda/vaha-webapp.git /var/www/vaha
#   cd /var/www/vaha
#   ./install.sh          # pokud už jsi přihlášený jako root (časté na
#                          # minimální/netinstall Debianu, kde sudo ani
#                          # nemusí být nainstalované)
#   sudo ./install.sh     # nebo takhle, pokud root nejsi
#
# Skript se ptá na vše potřebné (DB, hostname, SSL) a nastaví: systémové
# balíčky, PostgreSQL (lokální nebo vzdálenou DB), /etc/vaha/vaha.env,
# Apache vhost + SSL, systemd službu vaha.service, cron pro
# sync_cameras.php, Python závislosti pro OCR/QR a MediaMTX (Docker).
#
# Je navržený jako idempotentní, kde to dává smysl (dá se spustit znovu
# po opravě chyby), ale NENÍ to migrační nástroj - na čistou instalaci,
# ne na přenos existujících dat ze starého serveru (na to viz README.md).
#
#   ./install.sh --update
#
# Needs an existing /etc/vaha/vaha.env - bez otázek znovu použije
# všechno stávající nastavení (DB, hostname, IP rozsahy, certifikát,
# ufw stav...) a jen dožene/opraví zbylé kroky (schéma DB, systemd
# jednotky, MediaMTX, oprávnění, cron, ufw pravidla) podle aktuální
# verze tohohle skriptu - užitečné po `git pull`, kdy nechceš znovu
# procházet celé interaktivní menu. Certifikát se v tomhle režimu nikdy
# negeneruje ani nemění, jen se zjistí, co už je na disku, a použije se.

set -euo pipefail

# Na minimálních instalacích (netinstall) bývá PATH jako root ořezaný a
# nemusí obsahovat /usr/sbin, kde bydlí runuser/a2enmod/apache2ctl apod.
export PATH="/usr/sbin:/usr/bin:/sbin:/bin:$PATH"

AUTO_MODE=0
case "${1:-}" in
    --update|--yes|-y) AUTO_MODE=1 ;;
    -h|--help)
        echo "Použití: $0 [--update]"
        echo "  (bez přepínače)  interaktivní instalace/oprava - ptá se na vše"
        echo "  --update         bez otázek znovu použít stávající nastavení z"
        echo "                   /etc/vaha/vaha.env a jen dohnat/opravit zbylé kroky"
        exit 0
        ;;
esac

# ----- Pomocné funkce -----

C_RESET='\033[0m'; C_BOLD='\033[1m'; C_GREEN='\033[32m'; C_YELLOW='\033[33m'; C_RED='\033[31m'

info()  { echo -e "${C_BOLD}==> $*${C_RESET}"; }
ok()    { echo -e "${C_GREEN}✓ $*${C_RESET}"; }
warn()  { echo -e "${C_YELLOW}! $*${C_RESET}"; }
fail()  { echo -e "${C_RED}✗ $*${C_RESET}"; }

ask() {
    # ask "otázka" "výchozí_hodnota" -> echo odpověď
    # V --update režimu (AUTO_MODE=1) se nic nečte ze vstupu - rovnou se
    # vrátí výchozí hodnota (ta u každého volání níž pochází z
    # RECOVERED_* = stávajícího /etc/vaha/vaha.env, viz recover_previous_settings()).
    local prompt="$1" default="${2:-}" answer
    if [ "$AUTO_MODE" -eq 1 ]; then
        echo "$default"
        return
    fi
    if [ -n "$default" ]; then
        read -r -p "$prompt [$default]: " answer
        echo "${answer:-$default}"
    else
        read -r -p "$prompt: " answer
        echo "$answer"
    fi
}

ask_secret() {
    # ask_secret "otázka" -> echo odpověď (skrytý vstup, bez výchozí hodnoty)
    # Nemá výchozí hodnotu, takže v --update režimu nejde zodpovědět
    # automaticky - pokud se sem skript dostane, znamená to, že
    # stávající heslo chybí/nejde znovu použít, což je chyba na
    # zastavení, ne něco, co jde tiše vymyslet za uživatele.
    local prompt="$1" answer
    if [ "$AUTO_MODE" -eq 1 ]; then
        fail "$prompt: v režimu --update není interaktivní vstup možný a stávající hodnotu nemám odkud vzít."
        exit 1
    fi
    read -r -s -p "$prompt: " answer
    echo >&2
    echo "$answer"
}

ask_yn() {
    # ask_yn "otázka" "y|n (default)" -> vrátí 0 (ano) nebo 1 (ne)
    local prompt="$1" default="${2:-y}" answer
    if [ "$AUTO_MODE" -eq 1 ]; then
        case "$default" in [Yy]*) return 0 ;; *) return 1 ;; esac
    fi
    while true; do
        read -r -p "$prompt [${default}]: " answer
        answer="${answer:-$default}"
        case "$answer" in
            [Yy]*) return 0 ;;
            [Nn]*) return 1 ;;
            *) echo "Odpověz y/n." ;;
        esac
    done
}

random_token() {
    openssl rand -hex 24
}

read_env_value() {
    # read_env_value <soubor> <klíč> -> hodnota za "=" na první shodě,
    # bez jakéhokoliv shellového vyhodnocení (bezpečné i pro hesla
    # obsahující $, zpětná lomítka apod.)
    local file="$1" key="$2"
    grep -m1 "^${key}=" "$file" 2>/dev/null | cut -d= -f2- || true
}

if [ "$(id -u)" -ne 0 ]; then
    fail "Spusť jako root - buď rovnou ./install.sh (pokud jsi přihlášený jako root), nebo sudo ./install.sh."
    exit 1
fi

if [ "$AUTO_MODE" -eq 1 ] && [ ! -f /etc/vaha/vaha.env ]; then
    fail "--update vyžaduje existující instalaci (/etc/vaha/vaha.env neexistuje) - pro první instalaci spusť ./install.sh bez přepínače."
    exit 1
fi

APP_DIR_DEFAULT="/var/www/vaha"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo
echo "========================================================"
echo " Instalace vaha-webapp (vážní systém a dohled) - Debian 13"
echo "========================================================"
echo

# ===========================================================
# 0) Detekce předchozí (možná nedokončené) instalace
# ===========================================================

VAHA_ENV_FILE="/etc/vaha/vaha.env"
RECOVERED_DB_HOST="" RECOVERED_DB_PORT="" RECOVERED_DB_NAME="" RECOVERED_DB_USER=""
RECOVERED_DB_PASS="" RECOVERED_ADMIN_PASSWORD="" RECOVERED_FORCE_SAVE_TOKEN=""
RECOVERED_APP_DIR="" RECOVERED_HOSTNAME="" RECOVERED_IP_RANGES=""

recover_previous_settings() {
    info "Načítám nastavení z $VAHA_ENV_FILE..."
    RECOVERED_DB_HOST=$(read_env_value "$VAHA_ENV_FILE" VAHA_DB_HOST)
    RECOVERED_DB_PORT=$(read_env_value "$VAHA_ENV_FILE" VAHA_DB_PORT)
    RECOVERED_DB_NAME=$(read_env_value "$VAHA_ENV_FILE" VAHA_DB_NAME)
    RECOVERED_DB_USER=$(read_env_value "$VAHA_ENV_FILE" VAHA_DB_USER)
    RECOVERED_DB_PASS=$(read_env_value "$VAHA_ENV_FILE" VAHA_DB_PASS)
    RECOVERED_ADMIN_PASSWORD=$(read_env_value "$VAHA_ENV_FILE" VAHA_ADMIN_PASSWORD)
    RECOVERED_FORCE_SAVE_TOKEN=$(read_env_value "$VAHA_ENV_FILE" VAHA_FORCE_SAVE_TOKEN)

    if [ -f /etc/systemd/system/vaha.service ]; then
        RECOVERED_APP_DIR=$(sed -n 's#.*ExecStart=/usr/bin/php \(.*\)/weighing_daemon.php#\1#p' /etc/systemd/system/vaha.service | head -n1 || true)
    fi
    if [ -f /etc/apache2/sites-available/vaha.conf ]; then
        RECOVERED_HOSTNAME=$(grep -m1 "ServerName" /etc/apache2/sites-available/vaha.conf | awk '{print $2}' || true)
        RECOVERED_IP_RANGES=$(grep "Require ip" /etc/apache2/sites-available/vaha.conf | awk '{print $3}' | tr '\n' ' ' | sed 's/ *$//' || true)
    fi
}

backup_previous_install() {
    local backup_dir
    backup_dir="/root/vaha_backup_$(date +%Y%m%d_%H%M%S)"
    info "Zálohuji starou instalaci do $backup_dir..."
    mkdir -p "$backup_dir"
    # /root je čitelný jen pro roota (0700) - pg_dump při lokální DB běží
    # pod uživatelem postgres, takže potřebuje group-write přístup, jinak
    # tam nezapíše (viz "chown root:postgres" vs. výchozí "root:root").
    chown root:postgres "$backup_dir" 2>/dev/null || true
    chmod 770 "$backup_dir"

    if [ -n "$RECOVERED_DB_NAME" ]; then
        if [ -z "$RECOVERED_DB_HOST" ] || [ "$RECOVERED_DB_HOST" = "localhost" ] || [ "$RECOVERED_DB_HOST" = "127.0.0.1" ]; then
            # /root má 0700 - uživatel postgres se do něj nedostane, i kdyby
            # měl na podadresář sebevětší práva (chybí mu execute na /root
            # samotném). Proto dump nejdřív do /tmp (kam postgres zapisovat
            # může) a hotový soubor pak přesune root, který do /root smí.
            local tmp_dump="/tmp/vaha_pgdump_$$.dump"
            if runuser -u postgres -- pg_dump -d "$RECOVERED_DB_NAME" -F c -f "$tmp_dump" 2>/dev/null; then
                mv "$tmp_dump" "$backup_dir/db.dump"
                ok "Databáze zazálohována do $backup_dir/db.dump"
            else
                rm -f "$tmp_dump"
                warn "Zálohu databáze se nepodařilo vytvořit (možná ještě ani neexistuje)."
            fi
        else
            if PGPASSWORD="$RECOVERED_DB_PASS" pg_dump -h "$RECOVERED_DB_HOST" -p "${RECOVERED_DB_PORT:-5432}" -U "$RECOVERED_DB_USER" -d "$RECOVERED_DB_NAME" -F c -f "$backup_dir/db.dump" 2>/dev/null; then
                ok "Databáze zazálohována do $backup_dir/db.dump"
            else
                warn "Zálohu databáze se nepodařilo vytvořit."
            fi
        fi
    fi

    cp "$VAHA_ENV_FILE" "$backup_dir/vaha.env" 2>/dev/null || true
    cp /etc/apache2/sites-available/vaha.conf "$backup_dir/vaha.conf" 2>/dev/null || true
    cp /etc/systemd/system/vaha.service "$backup_dir/vaha.service" 2>/dev/null || true
    if [ -n "$RECOVERED_APP_DIR" ] && [ -d "$RECOVERED_APP_DIR/photos" ]; then
        if tar czf "$backup_dir/photos.tar.gz" -C "$RECOVERED_APP_DIR" photos 2>/dev/null; then
            ok "Fotky zazálohovány do $backup_dir/photos.tar.gz"
        fi
    fi
    ok "Záloha hotová v $backup_dir - tuhle cestu si pro jistotu zapiš."
}

wipe_previous_install() {
    info "Mažu starou instalaci..."
    systemctl stop vaha.service >/dev/null 2>&1 || true
    systemctl disable vaha.service >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/vaha.service
    systemctl daemon-reload >/dev/null 2>&1 || true

    a2dissite vaha.conf >/dev/null 2>&1 || true
    rm -f /etc/apache2/sites-available/vaha.conf
    systemctl restart apache2 >/dev/null 2>&1 || true

    if [ -n "$RECOVERED_DB_NAME" ] && { [ -z "$RECOVERED_DB_HOST" ] || [ "$RECOVERED_DB_HOST" = "localhost" ] || [ "$RECOVERED_DB_HOST" = "127.0.0.1" ]; }; then
        runuser -u postgres -- psql -c "DROP DATABASE IF EXISTS \"$RECOVERED_DB_NAME\";" >/dev/null 2>&1 || true
        if [ -n "$RECOVERED_DB_USER" ]; then
            runuser -u postgres -- psql -c "DROP USER IF EXISTS \"$RECOVERED_DB_USER\";" >/dev/null 2>&1 || true
        fi
    fi

    rm -rf /etc/vaha
    if [ -n "$RECOVERED_APP_DIR" ] && [ -d "$RECOVERED_APP_DIR" ]; then
        rm -rf "$RECOVERED_APP_DIR"
    fi
    ok "Stará instalace smazána."
}

INSTALL_MODE="fresh"

if [ -f "$VAHA_ENV_FILE" ]; then
    recover_previous_settings
    if [ "$AUTO_MODE" -eq 1 ]; then
        INSTALL_MODE="resume"
        info "Režim --update: znovu používám stávající nastavení z $VAHA_ENV_FILE, bez otázek."
        resume_choice="1"
    else
        warn "Nalezena existující instalace ($VAHA_ENV_FILE už existuje) - možná z předchozího přerušeného běhu."
        echo
        echo "Co chceš udělat?"
        echo "  1) Pokračovat/opravit - použít stávající nastavení jako výchozí hodnoty"
        echo "     (Enter = ponechat) a doběhnout/opravit zbylé kroky"
        echo "  2) Začít znovu - nejdřív zazálohovat starou instalaci (DB + soubory +"
        echo "     konfigurace do /root/vaha_backup_*), pak čistá instalace"
        echo "  3) Začít znovu BEZ zálohy - starou instalaci rovnou smazat"
        echo "  4) Zrušit"
        resume_choice=$(ask "Volba" "1")
    fi
    case "$resume_choice" in
        1)
            INSTALL_MODE="resume"
            ok "Nastavení načteno - níže uvidíš stávající hodnoty jako výchozí (stačí Enter)."
            ;;
        2)
            backup_previous_install
            wipe_previous_install
            RECOVERED_DB_HOST="" RECOVERED_DB_PORT="" RECOVERED_DB_NAME="" RECOVERED_DB_USER=""
            RECOVERED_DB_PASS="" RECOVERED_ADMIN_PASSWORD="" RECOVERED_FORCE_SAVE_TOKEN=""
            RECOVERED_APP_DIR="" RECOVERED_HOSTNAME="" RECOVERED_IP_RANGES=""
            ;;
        3)
            if ask_yn "Opravdu smazat starou instalaci BEZ zálohy? Tohle je nevratné." "n"; then
                wipe_previous_install
                RECOVERED_DB_HOST="" RECOVERED_DB_PORT="" RECOVERED_DB_NAME="" RECOVERED_DB_USER=""
                RECOVERED_DB_PASS="" RECOVERED_ADMIN_PASSWORD="" RECOVERED_FORCE_SAVE_TOKEN=""
                RECOVERED_APP_DIR="" RECOVERED_HOSTNAME="" RECOVERED_IP_RANGES=""
            else
                echo "Zrušeno."
                exit 0
            fi
            ;;
        *)
            echo "Zrušeno."
            exit 0
            ;;
    esac
    echo
fi

# ===========================================================
# 1) Interaktivní otázky
# ===========================================================

info "Adresář aplikace"
APP_DIR=$(ask "Kam appku nainstalovat" "${RECOVERED_APP_DIR:-$APP_DIR_DEFAULT}")

info "Databáze"
DB_HOST=$(ask "Hostname/IP PostgreSQL serveru (prázdné = lokální instalace)" "${RECOVERED_DB_HOST:-localhost}")
DB_PORT=$(ask "Port PostgreSQL" "${RECOVERED_DB_PORT:-5432}")
DB_NAME=$(ask "Jméno databáze" "${RECOVERED_DB_NAME:-vaha}")
DB_USER=$(ask "Databázový uživatel appky" "${RECOVERED_DB_USER:-vaha}")

DB_IS_LOCAL=0
if [ "$DB_HOST" = "localhost" ] || [ "$DB_HOST" = "127.0.0.1" ]; then
    DB_IS_LOCAL=1
fi

if [ -n "$RECOVERED_DB_PASS" ] && ask_yn "Ponechat stávající heslo k DB uživateli '$DB_USER'?" "y"; then
    DB_PASS="$RECOVERED_DB_PASS"
elif [ "$DB_IS_LOCAL" -eq 1 ]; then
    info "DB běží lokálně - skript nainstaluje PostgreSQL a sám založí uživatele i databázi."
    if ask_yn "Vygenerovat náhodné heslo pro DB uživatele automaticky?" "y"; then
        DB_PASS=$(random_token)
        echo "Vygenerované heslo pro DB: $DB_PASS"
    else
        DB_PASS=$(ask_secret "Heslo pro DB uživatele '$DB_USER'")
    fi
else
    info "DB je na vzdáleném serveru - předpokládá se, že uživatel a databáze už tam existují"
    info "(tenhle skript na vzdáleném serveru nic nezakládá, jen appku nastaví, aby se tam připojila)."
    DB_PASS=$(ask_secret "Heslo pro DB uživatele '$DB_USER' na $DB_HOST")
fi

# Pro vložení do SQL řetězce (ALTER/CREATE USER ... PASSWORD '...') -
# zdvojení uvozovky je standardní SQL escapování, kdyby heslo obsahovalo '.
DB_PASS_SQL=${DB_PASS//\'/\'\'}

info "Webový server"
HOSTNAME=$(ask "Doménové jméno appky (např. vaha.firma.cz)" "$RECOVERED_HOSTNAME")
if [ -z "$HOSTNAME" ]; then
    fail "Hostname je povinný."
    exit 1
fi

echo
echo "Appka řídí váhu a otevírá kamery - doporučujeme ji nenechávat volně"
echo "přístupnou z celého internetu. Zadej IP rozsahy, odkud má být appka"
echo "dostupná (např. 192.168.1.0/24), oddělené mezerou. Prázdné = bez"
echo "omezení (přístupné odkudkoliv, admin.html je pak chráněný jen heslem)."
ip_ranges_str=$(ask "Povolené IP rozsahy" "$RECOVERED_IP_RANGES")
read -r -a ALLOWED_IP_RANGES <<< "$ip_ranges_str"

USE_HTTPS=1
SSL_MODE=""
SSL_CERT_SRC=""
SSL_KEY_SRC=""
SSL_CERT_PATH=""
SSL_KEY_PATH=""

if [ "$AUTO_MODE" -eq 1 ]; then
    # Uživatel výslovně chtěl "nech i certifikáty" - v --update režimu se
    # certifikát nikdy negeneruje ani neřeší otázkou, jen se zjistí, co
    # už je na disku (self-signed/zkopírovaný na stejném místě, nebo
    # Let's Encrypt pod tímhle hostname), a beze změny znovu použije -
    # viz case "$SSL_MODE" o pár řádků níž (existing = no-op) a sekce 7
    # (Apache vhost), kde SSL_MODE != "letsencrypt" stačí k tomu, aby se
    # certbot znovu nespouštěl.
    if [ -f /etc/ssl/vaha/fullchain.pem ] && [ -f /etc/ssl/vaha/privkey.pem ]; then
        SSL_MODE="existing"
        SSL_CERT_PATH=/etc/ssl/vaha/fullchain.pem
        SSL_KEY_PATH=/etc/ssl/vaha/privkey.pem
    elif [ -f "/etc/letsencrypt/live/$HOSTNAME/fullchain.pem" ]; then
        SSL_MODE="existing"
        SSL_CERT_PATH="/etc/letsencrypt/live/$HOSTNAME/fullchain.pem"
        SSL_KEY_PATH="/etc/letsencrypt/live/$HOSTNAME/privkey.pem"
    else
        USE_HTTPS=0
    fi
    if [ "$USE_HTTPS" -eq 1 ]; then
        ok "HTTPS: ponechávám stávající certifikát ($SSL_CERT_PATH)."
    else
        warn "HTTPS: nenašel jsem žádný existující certifikát, appka poběží jen na HTTP."
    fi
elif ! ask_yn "Nastavit appku na HTTPS (443) - doporučeno, vyžaduje certifikát? Ne = jen HTTP (80)" "y"; then
    USE_HTTPS=0
fi

if [ "$AUTO_MODE" -eq 0 ] && [ "$USE_HTTPS" -eq 1 ]; then
    echo
    echo "Jak získat SSL certifikát?"
    echo "  1) Let's Encrypt (certbot) - vyžaduje, aby doména '$HOSTNAME' už teď"
    echo "     ukazovala na tenhle server a port 80 byl zvenku dostupný"
    echo "     (DNS + prostupy si musí připravit IT admin předem)."
    echo "  2) Vygenerovat vlastní (self-signed) certifikát - prohlížeč bude"
    echo "     hlásit nedůvěryhodné spojení, dokud certifikát ručně nedůvěřuješ."
    echo "  3) Zkopírovat existující certifikát (cesty k souborům zadáš)."
    ssl_choice=$(ask "Volba (1/2/3)" "1")
    case "$ssl_choice" in
        1)
            SSL_MODE="letsencrypt"
            LETSENCRYPT_EMAIL=$(ask "E-mail pro upozornění od Let's Encrypt (expirace apod.)" "")
            ;;
        2) SSL_MODE="selfsigned" ;;
        3)
            SSL_MODE="copy"
            SSL_CERT_SRC=$(ask "Cesta k existujícímu certifikátu (fullchain.pem)" "")
            SSL_KEY_SRC=$(ask "Cesta k existujícímu klíči (privkey.pem)" "")
            if [ -z "$SSL_CERT_SRC" ] || [ -z "$SSL_KEY_SRC" ]; then
                fail "Cesta k certifikátu/klíči nesmí být prázdná."
                exit 1
            fi
            if [ ! -f "$SSL_CERT_SRC" ] || [ ! -f "$SSL_KEY_SRC" ]; then
                fail "Soubor nenalezen - zkontroluj cesty: '$SSL_CERT_SRC', '$SSL_KEY_SRC'."
                exit 1
            fi
            ;;
        *) fail "Neplatná volba."; exit 1 ;;
    esac
fi

info "Administrace"
if [ -n "$RECOVERED_ADMIN_PASSWORD" ] && ask_yn "Ponechat stávající heslo administrace?" "y"; then
    ADMIN_PASSWORD="$RECOVERED_ADMIN_PASSWORD"
else
    ADMIN_PASSWORD=$(ask_secret "Heslo pro přihlášení do administrace (admin.html)")
    if [ -z "$ADMIN_PASSWORD" ]; then
        fail "Heslo administrace nesmí být prázdné."
        exit 1
    fi
fi

if [ -n "$RECOVERED_FORCE_SAVE_TOKEN" ]; then
    FORCE_SAVE_TOKEN="$RECOVERED_FORCE_SAVE_TOKEN"
    ok "Ponechávám stávající token pro tlačítko u váhy (ať nemusíš přenastavovat webhook na Shelly)."
else
    FORCE_SAVE_TOKEN=$(random_token)
fi

echo
if ! ask_yn "Nastavit časovou zónu systému na Europe/Prague?" "y"; then
    SET_TIMEZONE=0
else
    SET_TIMEZONE=1
fi

SETUP_BACKUP_CRON=0
if ask_yn "Nastavit noční automatickou zálohu (DB + appka + konfigurace, do /var/backups/vaha, s rotací podle nastavení v administraci)?" "y"; then
    SETUP_BACKUP_CRON=1
fi

SETUP_UFW=0
if [ "$AUTO_MODE" -eq 1 ]; then
    # Výchozí odpověď na tuhle otázku je "n" (neptej se, jestli ufw
    # zapnout, kdyby ho uživatel neměl) - ale v --update režimu se
    # neptáme vůbec, takže se rozhodneme podle toho, co už běží: pokud
    # má ufw aktivní, dožeň/oprav jeho pravidla (hlavně 8189/udp pro
    # WebRTC - viz incident listopad 2026), jinak ho nezapínej sám od sebe.
    if ufw status 2>/dev/null | grep -q "^Status: active"; then
        SETUP_UFW=1
    fi
elif ask_yn "Nastavit firewall (ufw) - povolit jen SSH/80/443?" "n"; then
    SETUP_UFW=1
fi

echo
info "Shrnutí:"
echo "  Režim:           $( [ "$INSTALL_MODE" = "resume" ] && echo 'oprava/pokračování existující instalace' || echo 'čistá instalace' )"
echo "  Adresář appky:   $APP_DIR"
echo "  Databáze:        $DB_USER@$DB_HOST:$DB_PORT/$DB_NAME $( [ "$DB_IS_LOCAL" -eq 1 ] && echo '(lokální, skript ji založí)' || echo '(vzdálená, musí už existovat)')"
echo "  Hostname:        $HOSTNAME"
if [ "${#ALLOWED_IP_RANGES[@]}" -gt 0 ]; then
    echo "  Povolené IP:     ${ALLOWED_IP_RANGES[*]}"
else
    echo "  Povolené IP:     (bez omezení - přístupné odkudkoliv)"
fi
echo "  HTTPS:           $( [ "$USE_HTTPS" -eq 1 ] && echo "ano ($SSL_MODE)" || echo 'ne (jen port 80)')"
echo "  Časová zóna:     $( [ "$SET_TIMEZONE" -eq 1 ] && echo 'Europe/Prague' || echo 'beze změny')"
echo "  Noční záloha:    $( [ "$SETUP_BACKUP_CRON" -eq 1 ] && echo 'ano (DB + appka + konfigurace, rotace v administraci)' || echo 'ne')"
echo "  Firewall (ufw):  $( [ "$SETUP_UFW" -eq 1 ] && echo 'ano' || echo 'ne')"
echo
if ! ask_yn "Pokračovat s instalací?" "y"; then
    echo "Zrušeno."
    exit 0
fi

# ===========================================================
# 2) Systémové balíčky
# ===========================================================

info "Instaluji systémové balíčky (chvíli to potrvá)..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq

PACKAGES=(apache2 php php-cli php-pgsql php-curl ffmpeg python3 python3-pip python3-venv git curl rsync cron openssl ca-certificates gnupg)
if [ "$DB_IS_LOCAL" -eq 1 ]; then
    PACKAGES+=(postgresql postgresql-contrib)
fi
if [ "$USE_HTTPS" -eq 1 ] && [ "$SSL_MODE" = "letsencrypt" ]; then
    PACKAGES+=(certbot python3-certbot-apache)
fi
if [ "$SETUP_UFW" -eq 1 ]; then
    PACKAGES+=(ufw)
fi

apt-get install -y -qq "${PACKAGES[@]}"
ok "Balíčky nainstalovány."

# Docker - oficiální skript, Debian repo mívá starší verzi
if ! command -v docker &>/dev/null; then
    info "Instaluji Docker (pro MediaMTX)..."
    curl -fsSL https://get.docker.com | sh
    ok "Docker nainstalován."
else
    ok "Docker už je nainstalovaný."
fi
# Instalační skript docker.com by službu měl sám zapnout, ale v praxi se
# stávalo, že po restartu serveru docker (a tím pádem MediaMTX) nenaběhl -
# proto enable/start explicitně, ať je to jisté bez ohledu na chování
# instalačního skriptu nebo už dřív nainstalovanou verzi.
systemctl enable --now docker >/dev/null 2>&1 || warn "Nepodařilo se zapnout/nastartovat službu docker - zkontroluj 'systemctl status docker'."

a2enmod proxy proxy_http proxy_wstunnel rewrite headers >/dev/null
if [ "$USE_HTTPS" -eq 1 ]; then
    a2enmod ssl >/dev/null
fi
systemctl enable --now apache2 >/dev/null
systemctl enable --now cron >/dev/null

if ! php -m | grep -qi sockets; then
    warn "PHP rozšíření 'sockets' nebylo nalezeno - weighing_daemon.php ho potřebuje pro spojení s váhou."
    warn "Na Debianu 13 bývá součástí balíčku php (CLI SAPI) - pokud chybí, zkus 'apt-get install php-sockets' a zkontroluj znovu."
fi

if [ "$SET_TIMEZONE" -eq 1 ]; then
    timedatectl set-timezone Europe/Prague || warn "Nepodařilo se nastavit časovou zónu."
fi

# ===========================================================
# 3) Kopie aplikace do APP_DIR
# ===========================================================

if [ "$SCRIPT_DIR" != "$APP_DIR" ]; then
    info "Kopíruji appku z $SCRIPT_DIR do $APP_DIR..."
    mkdir -p "$APP_DIR"
    rsync -a --exclude '.git' "$SCRIPT_DIR"/ "$APP_DIR"/
else
    ok "Skript už běží přímo v $APP_DIR."
fi

mkdir -p "$APP_DIR/photos"

# ===========================================================
# 4) PostgreSQL
# ===========================================================

info "Databáze..."

if [ "$DB_IS_LOCAL" -eq 1 ]; then
    systemctl enable --now postgresql >/dev/null

    if runuser -u postgres -- psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='$DB_USER'" | grep -q 1; then
        warn "DB uživatel '$DB_USER' už existuje, heslo přenastavím."
        runuser -u postgres -- psql -c "ALTER USER \"$DB_USER\" WITH PASSWORD '$DB_PASS_SQL';" >/dev/null
    else
        runuser -u postgres -- psql -c "CREATE USER \"$DB_USER\" WITH PASSWORD '$DB_PASS_SQL';" >/dev/null
    fi

    if runuser -u postgres -- psql -tAc "SELECT 1 FROM pg_database WHERE datname='$DB_NAME'" | grep -q 1; then
        warn "Databáze '$DB_NAME' už existuje, schéma níže se vytvoří jen pokud tabulky ještě nejsou (IF NOT EXISTS)."
    else
        runuser -u postgres -- psql -c "CREATE DATABASE \"$DB_NAME\" OWNER \"$DB_USER\";" >/dev/null
    fi

    PSQL_RUN=(runuser -u postgres -- psql -d "$DB_NAME")
else
    info "Ověřuji spojení na vzdálenou DB $DB_HOST:$DB_PORT..."
    if ! PGPASSWORD="$DB_PASS" psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" -tAc "SELECT 1" >/dev/null 2>&1; then
        fail "Nepodařilo se připojit na $DB_HOST:$DB_PORT jako $DB_USER/$DB_NAME."
        fail "Zkontroluj, že databáze a uživatel na vzdáleném serveru existují a heslo sedí, pak spusť skript znovu."
        exit 1
    fi
    ok "Spojení na vzdálenou DB funguje."
    PSQL_RUN=(env PGPASSWORD="$DB_PASS" psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME")
fi

info "Zakládám schéma (pokud ještě neexistuje)..."
"${PSQL_RUN[@]}" <<'SQL'
CREATE TABLE IF NOT EXISTS camera_templates (
    id SERIAL PRIMARY KEY,
    brand_name VARCHAR(100) NOT NULL,
    url_template TEXT NOT NULL,
    notes TEXT
);

CREATE TABLE IF NOT EXISTS cameras (
    id SERIAL PRIMARY KEY,
    name VARCHAR(100) NOT NULL,
    template_id INTEGER REFERENCES camera_templates(id),
    ip_address VARCHAR(50) NOT NULL,
    username VARCHAR(100) NOT NULL,
    password VARCHAR(255) NOT NULL,
    is_active BOOLEAN DEFAULT true,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    is_weighing_photo BOOLEAN DEFAULT true,
    show_on_dashboard BOOLEAN DEFAULT false,
    lpr_mode VARCHAR(10) NOT NULL DEFAULT 'off' CHECK (lpr_mode IN ('off','ocr','qr','both')),
    -- Číslo kanálu u kamer visících za NVR (víc kamer sdílí jednu IP, liší
    -- se jen číslem kanálu v RTSP URL) - viz {channel} v šabloně, prázdné
    -- pro kamery připojené přímo bez NVR.
    channel VARCHAR(10) NOT NULL DEFAULT '',
    -- Volba hlavní proud/substream (číslování a význam záleží na výrobci
    -- NVR, proto volný text, ne pevná volba) - viz {substream} v šabloně.
    substream VARCHAR(10) NOT NULL DEFAULT '',
    -- Výřez obrazu pro rozpoznávání SPZ (OCR/QR) - poměrné souřadnice
    -- 0..1 vůči celému snímku, (0,0) = levý horní roh. width/height = 0
    -- znamená "bez výřezu" (zpracovat celý obrázek) - viz Administrace >
    -- Kamery > "Vybrat oblast" a readLicensePlate() ve weighing_lib.php.
    ocr_crop_x REAL NOT NULL DEFAULT 0 CHECK (ocr_crop_x >= 0 AND ocr_crop_x <= 1),
    ocr_crop_y REAL NOT NULL DEFAULT 0 CHECK (ocr_crop_y >= 0 AND ocr_crop_y <= 1),
    ocr_crop_width REAL NOT NULL DEFAULT 0 CHECK (ocr_crop_width >= 0 AND ocr_crop_width <= 1),
    ocr_crop_height REAL NOT NULL DEFAULT 0 CHECK (ocr_crop_height >= 0 AND ocr_crop_height <= 1)
);

-- CREATE TABLE IF NOT EXISTS výše neupraví existující tabulku, pokud už je
-- založená ze starší verze schématu bez téhle sady sloupců (viz incident
-- 24.11. - "column c.channel does not exist" na produkci) - proto se
-- chybějící sloupce přidávají ještě jednou explicitně, ať je repair
-- instalace (install.sh znovu nad existující DB) opravdu dožene.
ALTER TABLE cameras ADD COLUMN IF NOT EXISTS channel VARCHAR(10) NOT NULL DEFAULT '';
ALTER TABLE cameras ADD COLUMN IF NOT EXISTS substream VARCHAR(10) NOT NULL DEFAULT '';
ALTER TABLE cameras ADD COLUMN IF NOT EXISTS ocr_crop_x REAL NOT NULL DEFAULT 0;
ALTER TABLE cameras ADD COLUMN IF NOT EXISTS ocr_crop_y REAL NOT NULL DEFAULT 0;
ALTER TABLE cameras ADD COLUMN IF NOT EXISTS ocr_crop_width REAL NOT NULL DEFAULT 0;
ALTER TABLE cameras ADD COLUMN IF NOT EXISTS ocr_crop_height REAL NOT NULL DEFAULT 0;

CREATE TABLE IF NOT EXISTS weighings (
    id SERIAL PRIMARY KEY,
    weight NUMERIC(10,2) NOT NULL,
    timestamp TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    photo_path VARCHAR(255),
    spz VARCHAR(20),
    is_stabilized BOOLEAN NOT NULL DEFAULT true
);

CREATE TABLE IF NOT EXISTS weighing_photos (
    id SERIAL PRIMARY KEY,
    weighing_id INTEGER REFERENCES weighings(id) ON DELETE CASCADE,
    camera_id INTEGER REFERENCES cameras(id) ON DELETE SET NULL,
    photo_path VARCHAR(255) NOT NULL,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE IF NOT EXISTS weighing_readings (
    id SERIAL PRIMARY KEY,
    weighing_id INTEGER NOT NULL REFERENCES weighings(id) ON DELETE CASCADE,
    reading_time TIMESTAMP NOT NULL,
    weight NUMERIC(10,2) NOT NULL,
    is_stable BOOLEAN NOT NULL DEFAULT false,
    is_button_press BOOLEAN NOT NULL DEFAULT false,
    is_driver_press BOOLEAN NOT NULL DEFAULT false
);
CREATE INDEX IF NOT EXISTS idx_weighing_readings_weighing_id ON weighing_readings(weighing_id);

CREATE TABLE IF NOT EXISTS app_settings (
    setting_key VARCHAR(100) PRIMARY KEY,
    setting_value TEXT,
    description TEXT
);

CREATE TABLE IF NOT EXISTS scales (
    id SERIAL PRIMARY KEY,
    name VARCHAR(100) NOT NULL,
    protocol VARCHAR(30) NOT NULL DEFAULT 'generic_csv',
    ip_address VARCHAR(100) NOT NULL,
    port INTEGER NOT NULL,
    active BOOLEAN NOT NULL DEFAULT false,
    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
);
-- Nejvýš jeden řádek smí mít active = true (weighing_daemon.php sleduje
-- jen jednu váhu najednou - viz loadActiveScale() ve weighing_lib.php).
CREATE UNIQUE INDEX IF NOT EXISTS idx_scales_single_active ON scales (active) WHERE active;
SQL

if [ "$DB_IS_LOCAL" -eq 1 ]; then
    runuser -u postgres -- psql -d "$DB_NAME" -c "GRANT ALL PRIVILEGES ON ALL TABLES IN SCHEMA public TO \"$DB_USER\";" >/dev/null
    runuser -u postgres -- psql -d "$DB_NAME" -c "GRANT ALL PRIVILEGES ON ALL SEQUENCES IN SCHEMA public TO \"$DB_USER\";" >/dev/null
fi
ok "Databáze připravena."

# ===========================================================
# 5) /etc/vaha/vaha.env
# ===========================================================

info "Zapisuji /etc/vaha/vaha.env..."
mkdir -p /etc/vaha
cat > /etc/vaha/vaha.env <<EOF
VAHA_DB_HOST=$DB_HOST
VAHA_DB_PORT=$DB_PORT
VAHA_DB_NAME=$DB_NAME
VAHA_DB_USER=$DB_USER
VAHA_DB_PASS=$DB_PASS
VAHA_ADMIN_PASSWORD=$ADMIN_PASSWORD
VAHA_FORCE_SAVE_TOKEN=$FORCE_SAVE_TOKEN
VAHA_PHOTO_STORAGE_PATH=$APP_DIR/photos/
VAHA_READ_SPZ_SCRIPT=$APP_DIR/read_spz.py
VAHA_READ_QR_SCRIPT=$APP_DIR/read_qr.py
VAHA_LIVE_WEIGHT_FILE=$APP_DIR/live_weight.txt
VAHA_SCALE_RAW_FILE=$APP_DIR/scale_raw.txt
VAHA_FORCE_SAVE_FLAG=$APP_DIR/force_save.flag
VAHA_DRIVER_SAVE_LAST_FILE=$APP_DIR/driver_save_last.txt
VAHA_ZERO_REQUEST_FLAG=$APP_DIR/zero_request.flag
VAHA_ZERO_RESULT_FILE=$APP_DIR/zero_result.json
EOF
chown root:www-data /etc/vaha/vaha.env
chmod 640 /etc/vaha/vaha.env
ok "/etc/vaha/vaha.env zapsán."

# ===========================================================
# 6) SSL certifikát
# ===========================================================
#
# SSL_CERT_PATH/SSL_KEY_PATH se nastavují tady NEBO (v --update režimu)
# už dřív při detekci existujícího certifikátu - proto se tu neinicializují
# znovu na prázdno, jinak by se "existing" větev níž přepsala.

if [ "$USE_HTTPS" -eq 1 ]; then
    case "$SSL_MODE" in
        existing)
            # --update režim - certifikát už byl nalezený a cesty
            # nastavené dřív, tady se nic nemění (viz sekce 5 výše).
            ;;
        selfsigned)
            info "Generuji self-signed certifikát..."
            mkdir -p /etc/ssl/vaha
            # "openssl req -x509" bez explicitních extensions vygeneruje
            # certifikát se BasicConstraints CA:TRUE (jako by šlo o kořenovou
            # CA, ne o běžný serverový/leaf certifikát) a bez SAN - moderní
            # prohlížeče takový certifikát pro TLS server nepřijmou vůbec
            # (ne jen jako "nedůvěryhodný" s možností výjimky, ale jako
            # neplatný), typicky s nepopisnou chybou "NetworkError" u
            # fetch()/XHR požadavků i když se hlavní stránka načte.
            openssl req -x509 -nodes -days 3650 -newkey rsa:2048 \
                -keyout /etc/ssl/vaha/privkey.pem \
                -out /etc/ssl/vaha/fullchain.pem \
                -subj "/CN=$HOSTNAME" \
                -addext "subjectAltName=DNS:$HOSTNAME" \
                -addext "basicConstraints=critical,CA:FALSE" \
                -addext "keyUsage=critical,digitalSignature,keyEncipherment" \
                -addext "extendedKeyUsage=serverAuth" \
                >/dev/null 2>&1
            SSL_CERT_PATH=/etc/ssl/vaha/fullchain.pem
            SSL_KEY_PATH=/etc/ssl/vaha/privkey.pem
            warn "Self-signed certifikát - prohlížeče ho budou hlásit jako nedůvěryhodný, dokud ho ručně nepřidáš mezi výjimky/důvěryhodné kořeny."
            ;;
        copy)
            mkdir -p /etc/ssl/vaha
            cp "$SSL_CERT_SRC" /etc/ssl/vaha/fullchain.pem
            cp "$SSL_KEY_SRC" /etc/ssl/vaha/privkey.pem
            SSL_CERT_PATH=/etc/ssl/vaha/fullchain.pem
            SSL_KEY_PATH=/etc/ssl/vaha/privkey.pem
            ok "Certifikát zkopírován."
            ;;
        letsencrypt)
            # Certbot potřebuje, aby vhost na portu 80 už existoval a odpovídal
            # na doméně, než se o certifikát požádá - nejdřív tedy vytvoříme
            # dočasný HTTP-only vhost, pak zkusíme certbot, teprve pak
            # finální vhost s HTTPS (viz sekce 7 níže).
            ;;
    esac
fi

# ===========================================================
# 7) Apache vhost
# ===========================================================

info "Nastavuji Apache vhost..."

VHOST_FILE="/etc/apache2/sites-available/vaha.conf"

ACCESS_BLOCK="        Require all granted"
if [ "${#ALLOWED_IP_RANGES[@]}" -gt 0 ]; then
    ACCESS_BLOCK="        Require all denied"
    for range in "${ALLOWED_IP_RANGES[@]}"; do
        ACCESS_BLOCK="$ACCESS_BLOCK"$'\n'"        Require ip $range"
    done
fi

write_http_only_vhost() {
    cat > "$VHOST_FILE" <<EOF
<VirtualHost *:80>
    ServerName $HOSTNAME
    DocumentRoot $APP_DIR

    <Directory $APP_DIR>
        AllowOverride All
$ACCESS_BLOCK
    </Directory>

    ProxyRequests Off
    ProxyPreserveHost On
    RewriteEngine On
    RewriteCond %{HTTP:Upgrade} websocket [NC]
    RewriteCond %{HTTP:Connection} upgrade [NC]
    RewriteRule ^/([A-Za-z0-9_-]+)/whep/?\$ ws://127.0.0.1:8889/\$1/whep [P,L]
    ProxyPassMatch ^/([A-Za-z0-9_-]+)/whep\$ http://127.0.0.1:8889/\$1/whep

    ErrorLog \${APACHE_LOG_DIR}/vaha-error.log
    CustomLog \${APACHE_LOG_DIR}/vaha-access.log combined
</VirtualHost>
EOF
}

write_https_vhost() {
    cat > "$VHOST_FILE" <<EOF
<VirtualHost *:80>
    ServerName $HOSTNAME
    Redirect permanent / https://$HOSTNAME/
</VirtualHost>

<VirtualHost *:443>
    ServerName $HOSTNAME
    DocumentRoot $APP_DIR

    SSLEngine on
    SSLCertificateFile $SSL_CERT_PATH
    SSLCertificateKeyFile $SSL_KEY_PATH

    <Directory $APP_DIR>
        AllowOverride All
$ACCESS_BLOCK
    </Directory>

    ProxyRequests Off
    ProxyPreserveHost On
    RewriteEngine On
    RewriteCond %{HTTP:Upgrade} websocket [NC]
    RewriteCond %{HTTP:Connection} upgrade [NC]
    RewriteRule ^/([A-Za-z0-9_-]+)/whep/?\$ ws://127.0.0.1:8889/\$1/whep [P,L]
    ProxyPassMatch ^/([A-Za-z0-9_-]+)/whep\$ http://127.0.0.1:8889/\$1/whep

    ErrorLog \${APACHE_LOG_DIR}/vaha-error.log
    CustomLog \${APACHE_LOG_DIR}/vaha-access.log combined
</VirtualHost>
EOF
}

a2dissite 000-default >/dev/null 2>&1 || true

if [ "$USE_HTTPS" -eq 1 ] && [ "$SSL_MODE" = "letsencrypt" ]; then
    write_http_only_vhost
    a2ensite vaha.conf >/dev/null
    systemctl restart apache2

    info "Zkouším získat certifikát přes Let's Encrypt pro $HOSTNAME..."
    info "(vyžaduje funkční DNS záznam na tenhle server a otevřený port 80 zvenku)"
    CERTBOT_EMAIL_ARGS=(--register-unsafely-without-email)
    if [ -n "$LETSENCRYPT_EMAIL" ]; then
        CERTBOT_EMAIL_ARGS=(-m "$LETSENCRYPT_EMAIL")
    fi
    if certbot --apache -d "$HOSTNAME" --non-interactive --agree-tos "${CERTBOT_EMAIL_ARGS[@]}" --redirect; then
        ok "Certifikát od Let's Encrypt získán, certbot upravil vhost sám (auto-renew je nastavený systemd timerem certbot.timer)."
    else
        fail "Certbot selhal - nejspíš DNS/port-forwarding ještě není hotový."
        warn "Appka teď poběží na HTTP (port 80). Až bude DNS/prostup funkční, spusť:"
        warn "  certbot --apache -d $HOSTNAME"
    fi
elif [ "$USE_HTTPS" -eq 1 ]; then
    write_https_vhost
    a2ensite vaha.conf >/dev/null
    systemctl restart apache2
else
    write_http_only_vhost
    a2ensite vaha.conf >/dev/null
    systemctl restart apache2
fi

ok "Apache vhost nastaven."

# ===========================================================
# 8) systemd služba
# ===========================================================

info "Nastavuji vaha.service..."
cat > /etc/systemd/system/vaha.service <<EOF
[Unit]
Description=Služba pro monitorování váhy
After=network.target

[Service]
Type=simple
ExecStart=/usr/bin/php $APP_DIR/weighing_daemon.php
Restart=always
RestartSec=5
User=www-data

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable vaha.service >/dev/null
ok "vaha.service nastavena (spustí se na konci instalace)."

# ===========================================================
# 9) cron pro sync_cameras.php
# ===========================================================

info "Nastavuji cron pro sync_cameras.php..."
CRON_LINE="* * * * * php $APP_DIR/sync_cameras.php >> /var/log/vaha-sync-cameras.log 2>&1"
( crontab -u www-data -l 2>/dev/null | grep -vF "sync_cameras.php" || true; echo "$CRON_LINE" ) | crontab -u www-data -
ok "cron nastaven."

if [ "$SETUP_BACKUP_CRON" -eq 1 ]; then
    info "Nastavuji noční zálohu (DB + appka + konfigurace)..."
    mkdir -p /var/backups/vaha
    # setgid: nově vytvořené podadresáře zdědí skupinu www-data, aby do nich
    # mohl zapisovat jak root (noční cron), tak www-data (tlačítko "Spustit
    # zálohu teď" v administraci - viz run_backup_now v admin_api.php).
    chown root:www-data /var/backups/vaha 2>/dev/null || true
    chmod 2770 /var/backups/vaha

    # pg_dump vždy přes TCP + heslo (stejně jako appka samotná v config.php),
    # nikdy přes "runuser -u postgres" - ten vyžaduje root, a skript musí jít
    # spustit i jako www-data (tlačítko v administraci), ne jen z cronu.
    # DB_HOST_FOR_BACKUP: "localhost" by přes unix socket zkusil peer/ident
    # autentizaci (žádné heslo) jen pro OS uživatele postgres/root - 127.0.0.1
    # vynutí TCP, kde funguje přihlášení jménem/heslem pro kohokoliv (stejně
    # jako se appka sama k lokální DB připojuje).
    DB_HOST_FOR_BACKUP="$DB_HOST"
    if [ "$DB_IS_LOCAL" -eq 1 ]; then
        DB_HOST_FOR_BACKUP="127.0.0.1"
    fi
    # printf %q zajistí, že heslo je ve vygenerovaném skriptu bezpečně
    # escapované, i kdyby obsahovalo uvozovky nebo jiné speciální znaky.
    # Skript čte i config.php (přes vaha.env), takže heslo tu není o nic
    # citlivější než už beztak je - stejné heslo čte www-data i dnes.
    DB_PASS_SHELL_QUOTED=$(printf '%q' "$DB_PASS")
    cat > /usr/local/bin/vaha-backup-full.sh <<EOF
#!/usr/bin/env bash
# Generováno install.sh - noční (nebo ruční, z administrace) záloha DB +
# appky + konfigurace do jednoho adresáře s časovým razítkem. Počet
# uchovaných záloh (rotace) se nastavuje v Administraci > Zálohy
# (app_settings.backup_retention_count), čte se znovu při každém běhu.
set -euo pipefail
STAMP=\$(date +%Y%m%d_%H%M%S)
BACKUP_ROOT="/var/backups/vaha"
BACKUP_DIR="\$BACKUP_ROOT/vaha-backup-\$STAMP"
mkdir -p "\$BACKUP_DIR"
PGPASSWORD=$DB_PASS_SHELL_QUOTED pg_dump -h "$DB_HOST_FOR_BACKUP" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" -F c -f "\$BACKUP_DIR/db.dump"
RETENTION=\$(PGPASSWORD=$DB_PASS_SHELL_QUOTED psql -h "$DB_HOST_FOR_BACKUP" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" -tAc "SELECT setting_value FROM app_settings WHERE setting_key='backup_retention_count'" 2>/dev/null | tr -d '[:space:]' || true)
case "\$RETENTION" in (''|*[!0-9]*) RETENTION=7 ;; esac
tar czf "\$BACKUP_DIR/app.tar.gz" -C "$(dirname "$APP_DIR")" --exclude='.git' "$(basename "$APP_DIR")"
cp /etc/vaha/vaha.env "\$BACKUP_DIR/vaha.env" 2>/dev/null || true
ls -1dt "\$BACKUP_ROOT"/vaha-backup-* 2>/dev/null | tail -n +\$((RETENTION+1)) | xargs -r rm -rf
EOF
    chown root:www-data /usr/local/bin/vaha-backup-full.sh
    chmod 750 /usr/local/bin/vaha-backup-full.sh
    ( crontab -l 2>/dev/null | grep -vF "vaha-backup-full.sh" | grep -vF "vaha-backup-db.sh" || true; echo "15 2 * * * /usr/local/bin/vaha-backup-full.sh" ) | crontab -
    rm -f /usr/local/bin/vaha-backup-db.sh
    ok "Noční záloha nastavena (02:15, /var/backups/vaha, počet uchovaných záloh viz Administrace > Zálohy)."
fi

# ===========================================================
# 10) MediaMTX (Docker)
# ===========================================================

info "Nastavuji MediaMTX (Docker)..."
mkdir -p /opt/mediamtx
# Při repair/pokračování existující instalace znovu použít stávající
# API heslo z vaha.env, ne vygenerovat nové - jinak se accoun v
# mediamtx.yml (přepsaném níže) rozejde s tím, co appka posílá (viz
# incident: "HTTP 401 authentication error" po opakovaném spuštění
# install.sh - mediamtx.yml dostal nové heslo, ale blok o pár řádků
# níž ho do vaha.env nezapsal znovu, protože tam už jedno bylo).
MEDIAMTX_API_USER="vaha_api"
MEDIAMTX_API_PASS=$(read_env_value "$VAHA_ENV_FILE" VAHA_MEDIAMTX_API_PASS)
if [ -z "$MEDIAMTX_API_PASS" ]; then
    MEDIAMTX_API_PASS=$(random_token)
fi

cat > /opt/mediamtx/mediamtx.yml <<EOF
# Základní konfigurace MediaMTX pro vaha-webapp. Cesty (paths) pro
# jednotlivé kamery vytváří/maže automaticky camera_sync.php přes
# Control API (viz mediamtx_client.php) - není potřeba je sem psát ručně.
#
# Pozor: přes Docker nevidí MediaMTX spojení z Apache jako "localhost",
# takže výchozí bezheslová výjimka pro 127.0.0.1 nefunguje - Control API
# proto vyžaduje authInternalUsers (viz authInternalUsers níže) a appka
# se k němu hlásí přes VAHA_MEDIAMTX_API_USER/VAHA_MEDIAMTX_API_PASS.

api: yes
apiAddress: :9997

authMethod: internal
authInternalUsers:
  - user: $MEDIAMTX_API_USER
    pass: $MEDIAMTX_API_PASS
    permissions:
      - action: api
      - action: metrics
      - action: pprof
  - user: any
    permissions:
      - action: publish
      - action: read
      - action: playback

webrtc: yes
webrtcAddress: :8889
# Bez tohohle MediaMTX nabízí klientům jen IP svých lokálních síťových
# rozhraní (kvůli "network_mode: host" v docker-compose.yml) - remote
# prohlížeč přes internet/jinou síť by se pak nikdy nedostal přes NAT
# k samotnému mediovému (UDP/ICE) spojení a WebRTC by "viselo" na
# "deadline exceeded while waiting connection", i když signalizace
# (WHEP) projde v pohodě. $HOSTNAME je veřejně dostupná doména appky,
# kterou appka stejně potřebuje pro HTTPS - funguje jen pokud na ni
# DNS skutečně ukazuje na tenhle server A je navenek propustný UDP
# port 8189 (webrtcAddress výše); jinak uprav ručně na skutečnou
# veřejnou IP/doménu a zkontroluj port forwarding na routeru/firewallu.
webrtcAdditionalHosts:
  - $HOSTNAME

paths:
  all_others:
EOF

cat > /opt/mediamtx/docker-compose.yml <<'EOF'
services:
  mediamtx:
    image: bluenviron/mediamtx:latest
    container_name: mediamtx
    restart: unless-stopped
    network_mode: host
    volumes:
      - ./mediamtx.yml:/mediamtx.yml:ro
EOF

# "up -d" sama o sobě kontejner nerestartuje, pokud už běží a samotný
# docker-compose.yml se nezměnil - změna OBSAHU připojeného
# mediamtx.yml je pro Compose neviditelná (sleduje jen definici
# služby/image, ne obsah souborů, co si do kontejneru jen mountne).
# Bez výslovného restartu by tak kontejner klidně dál běžel se
# STARÝM API heslem načteným při svém posledním skutečném startu, i
# když je na disku už zapsané to správné - viz incident: oprava hesla
# v mediamtx.yml (níž) se na produkci neprojevila, dokud container
# fakticky nerestartoval.
(cd /opt/mediamtx && docker compose up -d && docker compose restart) || warn "Nepodařilo se spustit/restartovat MediaMTX kontejner - zkontroluj 'docker compose logs' v /opt/mediamtx."

# doplnit MediaMTX auth do vaha.env
if ! grep -q "^VAHA_MEDIAMTX_API_USER=" /etc/vaha/vaha.env; then
    cat >> /etc/vaha/vaha.env <<EOF
VAHA_MEDIAMTX_API=http://127.0.0.1:9997
VAHA_MEDIAMTX_API_USER=$MEDIAMTX_API_USER
VAHA_MEDIAMTX_API_PASS=$MEDIAMTX_API_PASS
EOF
fi

warn "MediaMTX config v /opt/mediamtx/mediamtx.yml je rozumný základ (API s autentizací, WebRTC/WHEP zapnuté),"
warn "ale nebyl testovaný proti konkrétní verzi MediaMTX na tomhle stroji - po přidání první kamery"
warn "v administraci zkontroluj 'docker compose logs -f' v /opt/mediamtx, jestli se cesta (path) vytvořila."

# ===========================================================
# 11) Python závislosti (OCR + QR)
# ===========================================================

info "Instaluji Python závislosti pro rozpoznání SPZ..."
# Tesseract (ne EasyOCR/torch) - viz incident listopad 2026: torch na
# tomhle HW buď spadne se SIGILL (CPU bez AVX2), nebo první stažení
# modelu z internetu viselo hodiny. Tesseract je čistě skalární
# C/C++ bez SIMD nároků a natrénovaná data (traineddata) jsou součástí
# balíčku tesseract-ocr - žádné stahování za běhu.
apt-get install -y -qq tesseract-ocr \
    || warn "Instalace tesseract-ocr selhala - zkus ručně: apt-get install tesseract-ocr"
pip3 install --break-system-packages --quiet pytesseract opencv-python-headless "qrcode[pil]" pillow numpy \
    || warn "Instalace Python balíčků selhala - zkus ručně: pip3 install --break-system-packages pytesseract opencv-python-headless qrcode[pil] pillow numpy"
ok "Python závislosti a Tesseract nainstalovány."

# ===========================================================
# 12) Oprávnění
# ===========================================================

info "Nastavuji oprávnění..."
chown -R www-data:www-data "$APP_DIR"
ok "Oprávnění nastavena."

# ===========================================================
# 13) Firewall (volitelné)
# ===========================================================

if [ "$SETUP_UFW" -eq 1 ]; then
    info "Nastavuji ufw..."
    ufw allow OpenSSH >/dev/null
    ufw allow 80/tcp >/dev/null
    if [ "$USE_HTTPS" -eq 1 ]; then
        ufw allow 443/tcp >/dev/null
    fi
    # WebRTC/ICE (mediamtx webrtcAddress výše) - bez tohohle klienti dostanou
    # "deadline exceeded while waiting connection", protože signalizace
    # (přes Apache na 80/443) projde, ale mediové UDP spojení ne. Ověřeno
    # na produkci - snadno se přehlédne, protože appka samotná (HTML/JSON)
    # funguje normálně, jen video nikdy nenaskočí.
    ufw allow 8189/udp >/dev/null
    ufw --force enable >/dev/null
    ok "ufw zapnutý (SSH, 80$( [ "$USE_HTTPS" -eq 1 ] && echo ', 443' ), 8189/udp pro WebRTC)."
fi

# ===========================================================
# 14) Start a ověření
# ===========================================================

info "Spouštím vaha.service..."
systemctl restart vaha.service
sleep 2

echo
echo "========================================================"
echo " Shrnutí instalace"
echo "========================================================"

if systemctl is-active --quiet vaha.service; then
    ok "vaha.service běží."
else
    fail "vaha.service NEBĚŽÍ - zkontroluj: journalctl -u vaha.service -n 50"
fi

if systemctl is-active --quiet apache2; then
    ok "Apache běží."
else
    fail "Apache neběží - zkontroluj: systemctl status apache2 ; apache2ctl configtest"
fi

if docker ps --format '{{.Names}}' | grep -q '^mediamtx$'; then
    ok "MediaMTX kontejner běží."
else
    fail "MediaMTX kontejner neběží - zkontroluj: cd /opt/mediamtx && docker compose logs"
fi

PROTO="http"; [ "$USE_HTTPS" -eq 1 ] && PROTO="https"
echo
echo "Appka by měla být dostupná na: $PROTO://$HOSTNAME/"
echo "Administrace:                  $PROTO://$HOSTNAME/admin.html"
echo
echo "Heslo administrace:   (zadal jsi ho, nikam se neukládá do výpisu)"
echo "Token pro tlačítko u váhy (force_save.php): $FORCE_SAVE_TOKEN"
echo "  - použij ve webhooku: $PROTO://$HOSTNAME/force_save.php?token=$FORCE_SAVE_TOKEN"
echo
echo "Všechny hodnoty jsou uložené v /etc/vaha/vaha.env - uprav tam, pokud"
echo "je potřeba něco změnit, a restartuj 'systemctl restart vaha.service'."
echo
echo "Další kroky:"
echo "  1) V administraci (admin.html) přidej kamery a šablony."
echo "  2) Nastav parametry vážení (Nastavení váhy) podle reálné hardwarové váhy."
echo "  3) weighing_daemon.php se zatím připojuje na pevně nastavenou IP/port"
echo "     váhy - zkontroluj \$scale_ip/\$scale_port na začátku weighing_daemon.php."
echo "  4) Otestuj tlačítko u váhy a/nebo tlačítko 'Vážení řidič' na dashboardu."
echo
