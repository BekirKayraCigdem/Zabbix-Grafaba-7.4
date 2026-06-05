#!/bin/bash

# Boru hatlarındaki hataları yakalamak için güvenlik önlemi
set -o pipefail
export DEBIAN_FRONTEND=noninteractive

# Renk Tanımlamaları
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# Gelişmiş Hata Yönetimi Fonksiyonu
error_exit() {
    echo -e "\n${RED}[HATA] $1 gerçekleştirilemedi.${NC}" >&2
    if [ -f /var/log/zabbix/zabbix_server.log ]; then
        echo -e "${YELLOW}--- Zabbix Server Gerçek Hata Günlüğü (Son 10 Satır) ---${NC}"
        tail -n 10 /var/log/zabbix/zabbix_server.log
    fi
    exit 1
}

# Kök Kullanıcı Kontrolü
if [ "$EUID" -ne 0 ]; then
   error_exit "Lütfen bu betiği root yetkisiyle (sudo ile) çalıştırın."
fi

# APT Kilidini Bekleme Fonksiyonu
wait_for_apt_lock() {
    echo -e "${BLUE}APT paket yönetim sistemi kilidi kontrol ediliyor...${NC}"
    while fuser /var/lib/dpkg/lock-frontend /var/lib/apt/lists/lock /var/lib/dpkg/lock >/dev/null 2>&1 || pgrep -x "apt" >/dev/null || pgrep -x "apt-get" >/dev/null || pgrep -x "dpkg" >/dev/null; do
        echo -e "${YELLOW}[BİLGİ] Arka planda başka bir paket işlemi çalışıyor. Kilitlerin açılması bekleniyor (10 saniye)...${NC}"
        sleep 10
    done
    echo -e "${GREEN}APT kilidi temiz. İşleme devam ediliyor.${NC}"
}

clear
echo -e "${BLUE}========================================================================="
echo -e "   Zabbix (PostgreSQL + TimescaleDB) & Grafana Kurulum Otomasyonu        "
echo -e "=========================================================================${NC}"

# ---------------------------------------------------------------------
# ADIM 1: Kullanıcıdan Bilgi Alınması
# ---------------------------------------------------------------------
echo -e "${YELLOW}[ADIM 1] Yapılandırma Bilgilerinin Alınması${NC}"
while [ -z "$DB_PASS" ]; do
    read -sp "PostgreSQL 'zabbix' kullanıcısı için bir şifre belirleyin: " DB_PASS
    echo
done

read -p "Kurulum doğrulaması başlatılsın mı? (e/h): " CONFIRM
if [[ ! "$CONFIRM" =~ ^[Ee]$ ]]; then
    echo -e "${RED}Kurulum kullanıcı tarafından iptal edildi.${NC}"
    exit 0
fi

# ---------------------------------------------------------------------
# ADIM 2: Zaman Dilimi Ayarı
# ---------------------------------------------------------------------
echo -e "${YELLOW}[ADIM 2] Zaman dilimi 'Europe/Istanbul' olarak ayarlanıyor...${NC}"
timedatectl set-timezone Europe/Istanbul || error_exit "Zaman dilimi ayarlanamadı."

# ---------------------------------------------------------------------
# ADIM 3: İşletim Sistemi ve Sürüm Tespiti
# ---------------------------------------------------------------------
echo -e "${YELLOW}[ADIM 3] Ubuntu sürümü tespit ediliyor...${NC}"
if [ -f /etc/os-release ]; then
    . /etc/os-release
    if [ "$ID" != "ubuntu" ]; then
        error_exit "Bu betik yalnızca Ubuntu dağıtımları için tasarlanmıştır."
    fi
    UBUNTU_VER=$VERSION_ID
    UBUNTU_CODENAME=$VERSION_CODENAME
    echo -e "${GREEN}Tespit Edilen Sürüm: Ubuntu $UBUNTU_VER ($UBUNTU_CODENAME)${NC}"
else
    error_exit "İşletim sistemi bilgisi okunamadı."
fi

# ---------------------------------------------------------------------
# ADIM 4: Sistem Güncellemesi
# ---------------------------------------------------------------------
echo -e "${YELLOW}[ADIM 4] Sistem paket kontrolleri yapılıyor...${NC}"
wait_for_apt_lock
apt-get update -y
apt-get install -y wget curl gnupg2 software-properties-common lsb-release ufw locales || error_exit "Temel paketler kurulamadı."

# ---------------------------------------------------------------------
# ADIM 5: Web Server ve PostgreSQL Kurulumu
# ---------------------------------------------------------------------
echo -e "${YELLOW}[ADIM 5] Apache, PostgreSQL ve PHP bileşenleri kontrol ediliyor...${NC}"
wait_for_apt_lock
apt-get install -y apache2 postgresql postgresql-contrib php php-pgsql libapache2-mod-php || error_exit "Alt bileşenler kurulamadı."

systemctl enable postgresql --now
systemctl start postgresql

PG_VERSION=$(psql --version | awk '{print $3}' | cut -d. -f1)
echo -e "${GREEN}PostgreSQL Sürümü: $PG_VERSION${NC}"

# ---------------------------------------------------------------------
# ADIM 6: TimescaleDB Kurulumu
# Zabbix'in desteklediği maksimum sürüm: 2.26.x
# ÖNEMLİ: Hem timescaledb-2-postgresql hem de timescaledb-2-loader
# paketleri birlikte sabitlenmezse loader uyumsuz sürüme geçip
# "has no installation script for version X" hatasına yol açar.
# ---------------------------------------------------------------------
echo -e "${YELLOW}[ADIM 6] TimescaleDB entegrasyonu doğrulanıyor...${NC}"
if [ ! -f /etc/apt/sources.list.d/timescale_timescaledb.list ]; then
    curl -s https://packagecloud.io/install/repositories/timescale/timescaledb/script.deb.sh | bash || error_exit "TimescaleDB deposu eklenemedi."
fi

wait_for_apt_lock
apt-get update -y

TSDB_PKG="timescaledb-2-postgresql-$PG_VERSION"
TSDB_LOADER_PKG="timescaledb-2-loader-postgresql-$PG_VERSION"
TSDB_MAX_MAJOR=2
TSDB_MAX_MINOR=26

# Sürüm uyumluluk kontrol fonksiyonu
# 0=uyumlu, 1=uyumsuz
is_tsdb_compatible() {
    local ver
    ver=$(echo "$1" | grep -oP '^\d+\.\d+\.\d+')
    [ -z "$ver" ] && return 1
    local major minor
    major=$(echo "$ver" | cut -d. -f1)
    minor=$(echo "$ver" | cut -d. -f2)
    if [ "$major" -lt "$TSDB_MAX_MAJOR" ]; then
        return 0
    elif [ "$major" -eq "$TSDB_MAX_MAJOR" ] && [ "$minor" -le "$TSDB_MAX_MINOR" ]; then
        return 0
    else
        return 1
    fi
}

echo -e "${BLUE}Zabbix uyumlu TimescaleDB sürümü aranıyor (maks: ${TSDB_MAX_MAJOR}.${TSDB_MAX_MINOR}.x)...${NC}"

# Ana paket için uyumlu en yüksek sürümü bul
TSDB_VERSION=""
while IFS= read -r candidate; do
    if is_tsdb_compatible "$candidate"; then
        TSDB_VERSION="$candidate"
    fi
done < <(apt-cache madison "$TSDB_PKG" 2>/dev/null \
    | awk '{print $3}' \
    | sort -V)

if [ -z "$TSDB_VERSION" ]; then
    echo -e "${RED}[HATA] Repoda Zabbix uyumlu TimescaleDB sürümü bulunamadı.${NC}"
    echo -e "${RED}Gereksinim: major=${TSDB_MAX_MAJOR}, minor<=${TSDB_MAX_MINOR}${NC}"
    echo -e "${YELLOW}Mevcut repodaki sürümler:${NC}"
    apt-cache madison "$TSDB_PKG" 2>/dev/null | awk '{print "  " $3}' | head -10
    error_exit "Uyumlu TimescaleDB sürümü bulunamadı"
fi

# Loader paketi için de aynı minor sürüme karşılık gelen en yüksek uyumlu sürümü bul
TSDB_LOADER_VERSION=""
while IFS= read -r candidate; do
    if is_tsdb_compatible "$candidate"; then
        TSDB_LOADER_VERSION="$candidate"
    fi
done < <(apt-cache madison "$TSDB_LOADER_PKG" 2>/dev/null \
    | awk '{print $3}' \
    | sort -V)

echo -e "${GREEN}Ana paket sürümü  : $TSDB_VERSION${NC}"
echo -e "${GREEN}Loader sürümü     : ${TSDB_LOADER_VERSION:-otomatik}${NC}"

# Her iki paketi birlikte sabit sürümle kur
# Loader sürümü de belirtilmezse apt bağımlılık olarak uyumsuz sürümü çeker
if [ -n "$TSDB_LOADER_VERSION" ]; then
    apt-get install -y \
        "${TSDB_PKG}=${TSDB_VERSION}" \
        "${TSDB_LOADER_PKG}=${TSDB_LOADER_VERSION}" \
        || error_exit "TimescaleDB uyumlu sürüm kurulamadı."
    apt-mark hold "$TSDB_PKG" "$TSDB_LOADER_PKG"
    echo -e "${GREEN}TimescaleDB $TSDB_VERSION + loader $TSDB_LOADER_VERSION kuruldu ve sürümleri sabitlendi.${NC}"
else
    # Loader için uyumlu sürüm bulunamazsa sadece ana paketi kur ve uyar
    echo -e "${YELLOW}[UYARI] Loader için uyumlu sürüm bulunamadı, yalnızca ana paket sabitleniyor...${NC}"
    apt-get install -y "${TSDB_PKG}=${TSDB_VERSION}" \
        || error_exit "TimescaleDB uyumlu sürüm kurulamadı."
    apt-mark hold "$TSDB_PKG"
    echo -e "${GREEN}TimescaleDB $TSDB_VERSION kuruldu ve sabitlendi.${NC}"
fi

PG_CONF="/etc/postgresql/$PG_VERSION/main/postgresql.conf"
if ! grep -q "shared_preload_libraries = 'timescaledb'" "$PG_CONF"; then
    echo "shared_preload_libraries = 'timescaledb'" >> "$PG_CONF"
fi
systemctl restart postgresql || error_exit "TimescaleDB sonrası veritabanı başlatılamadı."

# ---------------------------------------------------------------------
# ADIM 7: Veritabanı ve Roller
# ---------------------------------------------------------------------
echo -e "${YELLOW}[ADIM 7] Zabbix veritabanı rolleri senkronize ediliyor...${NC}"
sudo -u postgres psql -c "CREATE USER zabbix WITH PASSWORD '$DB_PASS';" 2>/dev/null || sudo -u postgres psql -c "ALTER USER zabbix WITH PASSWORD '$DB_PASS';"
sudo -u postgres psql -c "CREATE DATABASE zabbix OWNER zabbix;" 2>/dev/null || true
sudo -u postgres psql -d zabbix -c "CREATE EXTENSION IF NOT EXISTS timescaledb CASCADE;" || error_exit "TimescaleDB uzantısı eklenemedi."

# ---------------------------------------------------------------------
# ADIM 8: Zabbix Paketleri ve Şema Yüklemesi
# ---------------------------------------------------------------------
echo -e "${YELLOW}[ADIM 8] Zabbix paketleri kontrol ediliyor...${NC}"
REPO_DIR_URL="https://repo.zabbix.com/zabbix/7.4/ubuntu/pool/main/z/zabbix-release/"
DEB_FILE=$(curl -s "$REPO_DIR_URL" | grep -oP "zabbix-release_7.4-\d+\+ubuntu${UBUNTU_VER}_all.deb" | head -n 1)

if [ -z "$DEB_FILE" ]; then
    REPO_DIR_URL="https://repo.zabbix.com/zabbix/7.0/ubuntu/pool/main/z/zabbix-release/"
    DEB_FILE=$(curl -s "$REPO_DIR_URL" | grep -oP "zabbix-release_7.0-\d+\+ubuntu${UBUNTU_VER}_all.deb" | head -n 1)
fi

if [ ! -f zabbix-release.deb ]; then
    wget "$REPO_DIR_URL${DEB_FILE}" -O zabbix-release.deb || error_exit "Repo indirilemedi."
    dpkg -i zabbix-release.deb || error_exit "Repo kurulamadı."
fi

wait_for_apt_lock
apt-get update -y
apt-get install -y zabbix-server-pgsql zabbix-frontend-php zabbix-apache-conf zabbix-sql-scripts zabbix-agent || error_exit "Zabbix bileşenleri yüklenemedi."

DB_EXISTS=$(sudo -u postgres psql -d zabbix -t -c "SELECT count(*) FROM information_schema.tables WHERE table_schema='public';" 2>/dev/null | tr -d '[:space:]')
DB_EXISTS=${DB_EXISTS:-0}

if [ "$DB_EXISTS" -eq 0 ]; then
    echo -e "${BLUE}Zabbix SQL şemaları içeri aktarılıyor...${NC}"
    zcat /usr/share/zabbix-sql-scripts/postgresql/server.sql.gz | sudo -u postgres psql -d zabbix || error_exit "Ana şema yüklenemedi."
    cat /usr/share/zabbix-sql-scripts/postgresql/timescaledb/schema.sql | sudo -u postgres psql -d zabbix || error_exit "Timescale şeması yüklenemedi."
else
    echo -e "${GREEN}Veritabanı şeması zaten hazır durumda.${NC}"
fi

# Şema postgres kullanıcısıyla yüklendiği için tüm nesneler postgres'e aittir.
# GRANT yalnızca erişim izni verir; sahiplik (OWNER) değişmez.
# Zabbix Server upgrade sırasında veya otomatik indeksleme yaparken
# kendi tablolarının mutlak sahibi olmasını gerektirir.
# Bu yüzden tüm nesnelerin sahipliği zabbix kullanıcısına devredilir.
echo -e "${BLUE}Tüm veritabanı nesnelerinin sahipliği zabbix kullanıcısına devrediliyor...${NC}"

# Veritabanının kendisi
sudo -u postgres psql -c "ALTER DATABASE zabbix OWNER TO zabbix;" || error_exit "Veritabanı sahipliği değiştirilemedi."

# Tüm nesnelerin sahipliğini tek PL/pgSQL bloğunda zabbix'e aktar.
# Fonksiyon döngüsünde EXCEPTION bloğu kullanılır: TimescaleDB bazı iç
# fonksiyonlarını (ör. detach_chunk) pg_proc'a kaydeder fakat imzaları
# bozuk/eksik olabilir. Bu fonksiyonlar atlanır, hata fırlatılmaz.
sudo -u postgres psql -d zabbix -c "
DO \$\$
DECLARE
    r RECORD;
BEGIN
    -- Tablolar
    FOR r IN SELECT tablename FROM pg_tables WHERE schemaname = 'public' LOOP
        EXECUTE 'ALTER TABLE public.' || quote_ident(r.tablename) || ' OWNER TO zabbix';
    END LOOP;

    -- Sequence'lar
    FOR r IN SELECT sequencename FROM pg_sequences WHERE schemaname = 'public' LOOP
        EXECUTE 'ALTER SEQUENCE public.' || quote_ident(r.sequencename) || ' OWNER TO zabbix';
    END LOOP;

    -- View'lar
    FOR r IN SELECT viewname FROM pg_views WHERE schemaname = 'public' LOOP
        EXECUTE 'ALTER VIEW public.' || quote_ident(r.viewname) || ' OWNER TO zabbix';
    END LOOP;

    -- Fonksiyonlar: yalnızca sahibi postgres olan, public schema'daki
    -- gerçek fonksiyonları hedefle. Bulunamayan veya imzası bozuk
    -- olanlar EXCEPTION ile sessizce atlanır.
    FOR r IN
        SELECT p.oid::regprocedure::text AS func
        FROM pg_proc p
        JOIN pg_namespace n ON n.oid = p.pronamespace
        JOIN pg_roles rol ON rol.oid = p.proowner
        WHERE n.nspname = 'public'
          AND rol.rolname = 'postgres'
          AND p.prokind IN ('f', 'p')
    LOOP
        BEGIN
            EXECUTE 'ALTER FUNCTION ' || r.func || ' OWNER TO zabbix';
        EXCEPTION WHEN OTHERS THEN
            RAISE NOTICE 'Fonksiyon atlandı (uyumsuz imza): %', r.func;
        END;
    END LOOP;
END
\$\$;
" || error_exit "Nesne sahiplikleri değiştirilemedi."

# Schema sahipliği
sudo -u postgres psql -d zabbix -c "ALTER SCHEMA public OWNER TO zabbix;" || error_exit "Schema sahipliği değiştirilemedi."

# Gelecekte oluşturulacak nesneler için varsayılan sahiplik
sudo -u postgres psql -d zabbix -c "ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO zabbix;"
sudo -u postgres psql -d zabbix -c "ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO zabbix;"
sudo -u postgres psql -d zabbix -c "ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO zabbix;"

echo -e "${GREEN}Tüm nesne sahiplikleri başarıyla zabbix kullanıcısına devredildi.${NC}"

# ---------------------------------------------------------------------
# ADIM 9: Konfigürasyon Temizliği, Önbellek Ayarları ve Canlı Servis Takibi
# ---------------------------------------------------------------------
echo -e "${YELLOW}[ADIM 9] Yapılandırma dosyaları optimize ediliyor...${NC}"
ZBX_CONF="/etc/zabbix/zabbix_server.conf"

if [ -f "$ZBX_CONF" ]; then
    sed -i 's/^DBHost=/# DBHost=/g' "$ZBX_CONF"
    sed -i 's/^DBPassword=/# DBPassword=/g' "$ZBX_CONF"
    sed -i 's/^CacheSize=/# CacheSize=/g' "$ZBX_CONF"
    sed -i 's/^HistoryCacheSize=/# HistoryCacheSize=/g' "$ZBX_CONF"
    sed -i 's/^HistoryIndexCacheSize=/# HistoryIndexCacheSize=/g' "$ZBX_CONF"
    sed -i 's/^TrendCacheSize=/# TrendCacheSize=/g' "$ZBX_CONF"
    sed -i 's/^ValueCacheSize=/# ValueCacheSize=/g' "$ZBX_CONF"
    sed -i '/# --- CUSTOM MONITORING OVERRIDES ---/,/# --- END CUSTOM OVERRIDES ---/d' "$ZBX_CONF"

    cat << EOF >> "$ZBX_CONF"

# --- CUSTOM MONITORING OVERRIDES ---
DBHost=127.0.0.1
DBPassword=$DB_PASS
CacheSize=256M
HistoryCacheSize=128M
HistoryIndexCacheSize=64M
TrendCacheSize=64M
ValueCacheSize=128M
# --- END CUSTOM OVERRIDES ---
EOF

    # Şifre içeren konfigürasyon dosyasının izinlerini kısıtla
    chown root:zabbix "$ZBX_CONF"
    chmod 640 "$ZBX_CONF"
    echo -e "${GREEN}Konfigürasyon dosyası izinleri güvence altına alındı (640).${NC}"
else
    error_exit "Zabbix konfigürasyon dosyası bulunamadı."
fi

echo -e "${BLUE}Sistem servisleri tazelemeye alınıyor...${NC}"
systemctl daemon-reload

echo -e "${YELLOW}>> Apache Web Server yeniden başlatılıyor...${NC}"
systemctl restart apache2 || error_exit "Apache web sunucusu başlatılamadı."

echo -e "${YELLOW}>> Zabbix Agent servisi yeniden başlatılıyor...${NC}"
systemctl restart zabbix-agent || error_exit "Zabbix Agent başlatılamadı."

echo -e "${YELLOW}>> Zabbix Server ana motoru yeniden başlatılıyor (RAM yüklemesi yapılıyor)...${NC}"
systemctl restart zabbix-server || error_exit "Zabbix Server başlatılamadı."

systemctl enable zabbix-server zabbix-agent apache2
echo -e "${GREEN}Tüm servisler başarıyla ayağa kalktı.${NC}"

# ---------------------------------------------------------------------
# ADIM 10: Grafana Kurulumu
# ---------------------------------------------------------------------
if ! command -v grafana-server &> /dev/null; then
    echo -e "${YELLOW}[ADIM 10] Grafana kuruluyor...${NC}"
    mkdir -p /etc/apt/keyrings/
    wget -q -O - https://apt.grafana.com/gpg.key | gpg --dearmor | tee /etc/apt/keyrings/grafana.gpg > /dev/null
    echo "deb [signed-by=/etc/apt/keyrings/grafana.gpg] https://apt.grafana.com stable main" | tee /etc/apt/sources.list.d/grafana.list
    wait_for_apt_lock
    apt-get update -y
    apt-get install -y grafana || error_exit "Grafana kurulamadı."
    systemctl start grafana-server && systemctl enable grafana-server
else
    echo -e "${GREEN}[BİLGİ] Grafana zaten sistemde yüklü, adım geçildi.${NC}"
fi

rm -f zabbix-release.deb

# ---------------------------------------------------------------------
# SONUÇ BİLGİLENDİRMESİ
# ---------------------------------------------------------------------
echo -e "\n${GREEN}========================================================================="
echo -e "         Tebrikler! Kurulum Sorunsuz Şekilde Tamamlandı.                 "
echo -e "=========================================================================${NC}"
SERVER_IP=$(hostname -I | awk '{print $1}')
echo -e "${BLUE}Zabbix Arayüzü:${NC}     http://$SERVER_IP/zabbix"
echo -e "${BLUE}Grafana Arayüzü:${NC}    http://$SERVER_IP:3000"
echo -e "${BLUE}Veritabanı Türü:${NC}    PostgreSQL"
echo -e "${BLUE}Veritabanı Host:${NC}    127.0.0.1"
echo -e "${GREEN}=========================================================================${NC}"
