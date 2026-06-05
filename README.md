# Zabbix + TimescaleDB + Grafana Kurulum Otomasyonu

Tek bir bash betiğiyle Ubuntu üzerine **Zabbix Server**, **PostgreSQL + TimescaleDB** ve **Grafana** kurulumunu uçtan uca otomatikleştiren üretim odaklı kurulum scripti.

---

## Özellikler

- **Tam otomasyon** — Apache, PostgreSQL, TimescaleDB, Zabbix ve Grafana kurulumu tek komutla tamamlanır
- **Ubuntu sürüm tespiti** — `noble`, `jammy` gibi codename'ler otomatik algılanır; Zabbix repo buna göre seçilir (7.4 → 7.0 fallback)
- **TimescaleDB sürüm kilitleme** — Zabbix'in desteklediği maksimum sürüm `2.26.x` olduğundan hem `timescaledb-2-postgresql` hem de `timescaledb-2-loader` paketi birlikte sabitlenir; `apt-mark hold` ile gelecekteki `apt upgrade` işlemlerinde uyumsuz sürüme geçiş engellenir
- **PostgreSQL nesne sahipliği devri** — Şema `postgres` süper kullanıcısıyla yüklendiğinden tablolar, sequence'lar, view'lar, fonksiyonlar ve schema'nın `OWNER`'ı PL/pgSQL döngüsüyle `zabbix` kullanıcısına devredilir; böylece Zabbix upgrade ve otomatik indeksleme işlemlerinde yetki hatası oluşmaz
- **APT kilitlenme koruması** — `fuser` ve `pgrep` ile arka planda çalışan paket işlemleri beklenerek `dpkg lock` hatası önlenir
- **Önbellek optimizasyonu** — `zabbix_server.conf` dosyasına üretim için önerilmiş cache değerleri (CacheSize 256M, HistoryCache 128M vb.) otomatik yazılır; önceki yazımlar silinerek çift kayıt oluşması engellenir
- **Konfigürasyon güvenliği** — Düz metin şifre içeren `zabbix_server.conf` dosyası `chmod 640` + `chown root:zabbix` ile kısıtlanır
- **Idempotent davranış** — Veritabanı şeması zaten varsa tekrar yüklenmez; Grafana kuruluysa adım atlanır; `zabbix-release.deb` mevcutsa tekrar indirilmez
- **Zaman dilimi** — Sistem saati `Europe/Istanbul` olarak ayarlanır
- **Renkli çıktı ve hata yönetimi** — Her adım renkli etiketle izlenir; hata anında Zabbix log dosyasının son 10 satırı otomatik ekrana basılır

---

## Gereksinimler

| Gereksinim | Detay |
|---|---|
| İşletim Sistemi | Ubuntu 22.04 LTS (Jammy) veya Ubuntu 24.04 LTS (Noble) |
| Kullanıcı | `sudo` yetkisine sahip kullanıcı |
| İnternet | Kurulum sırasında dış erişim zorunludur |
| RAM | Minimum 2 GB (önbellek ayarları için 4 GB+ önerilir) |
| Disk | Minimum 10 GB boş alan |

---

## Kurulum

```bash
# 1. Script'i indirin veya sunucuya kopyalayın
# 2. Çalıştırma izni verin
chmod +x zabbix_install.sh

# 3. Root yetkisiyle çalıştırın
sudo ./zabbix_install.sh
```

Script çalışırken sizden yalnızca iki şey ister:

1. PostgreSQL `zabbix` kullanıcısı için bir şifre
2. Kurulumu başlatmak için onay (`e`)

Geri kalan her şey otomatik olarak gerçekleşir.

---

## Kurulum Adımları

```
[ADIM 1]  Şifre ve onay alınması
[ADIM 2]  Zaman dilimi → Europe/Istanbul
[ADIM 3]  Ubuntu sürümü ve codename tespiti
[ADIM 4]  Temel paketler (wget, curl, gnupg2...)
[ADIM 5]  Apache + PostgreSQL + PHP kurulumu
[ADIM 6]  TimescaleDB 2.26.x kurulumu (sürüm kilitli)
[ADIM 7]  Zabbix DB kullanıcısı, veritabanı ve TimescaleDB uzantısı
[ADIM 8]  Zabbix paketleri + SQL şema yüklemesi + nesne sahipliği devri
[ADIM 9]  zabbix_server.conf optimizasyonu + servis başlatma
[ADIM 10] Grafana kurulumu
```

---

## Kurulum Sonrası Erişim

Kurulum tamamlandığında terminal çıktısında sunucu IP'niz otomatik gösterilir:

| Servis | Adres | Varsayılan Giriş |
|---|---|---|
| Zabbix Web Arayüzü | `http://<SUNUCU_IP>/zabbix` | Admin / zabbix |
| Grafana | `http://<SUNUCU_IP>:3000` | admin / admin |

> **Not:** İlk girişte Zabbix web kurulum sihirbazı açılır. Veritabanı ayarları olarak `Host: 127.0.0.1`, `User: zabbix`, kurulum sırasında belirlediğiniz şifreyi girin.

---

## Önbellek Ayarları

Script, `zabbix_server.conf` dosyasına aşağıdaki üretim değerlerini otomatik yazar. Sunucunuzun RAM kapasitesine göre bu değerleri kurulum sonrası düzenleyebilirsiniz:

| Parametre | Değer | Açıklama |
|---|---|---|
| `CacheSize` | 256M | Host ve item konfigürasyon önbelleği |
| `HistoryCacheSize` | 128M | Geçmiş veri yazma tamponu |
| `HistoryIndexCacheSize` | 64M | Geçmiş veri indeks önbelleği |
| `TrendCacheSize` | 64M | Trend verisi önbelleği |
| `ValueCacheSize` | 128M | Item değer önbelleği |

```bash
# Ayarları düzenlemek için
sudo nano /etc/zabbix/zabbix_server.conf

# Değişiklik sonrası servisi yeniden başlatın
sudo systemctl restart zabbix-server
```

---

## Servis Yönetimi

```bash
# Servis durumlarını kontrol edin
sudo systemctl status zabbix-server
sudo systemctl status zabbix-agent
sudo systemctl status postgresql
sudo systemctl status grafana-server
sudo systemctl status apache2

# Servisleri yeniden başlatın
sudo systemctl restart zabbix-server
sudo systemctl restart zabbix-agent

# Logları takip edin
sudo tail -f /var/log/zabbix/zabbix_server.log
sudo journalctl -u zabbix-server -f
```

---

## Öneriler

### Güvenlik Duvarı (UFW)

Script UFW paketini kurar fakat kuralları sizin tanımlamanız önerilir:

```bash
sudo ufw allow 22/tcp      # SSH
sudo ufw allow 80/tcp      # Zabbix Web
sudo ufw allow 443/tcp     # HTTPS (sertifika eklenirse)
sudo ufw allow 3000/tcp    # Grafana
sudo ufw allow 10050/tcp   # Zabbix Agent (pasif)
sudo ufw allow 10051/tcp   # Zabbix Trapper
sudo ufw enable
```

### HTTPS (SSL)

Üretim ortamlarında Grafana ve Zabbix arayüzü için SSL sertifikası eklenmesi şiddetle önerilir:

```bash
sudo apt install certbot python3-certbot-apache
sudo certbot --apache -d zabbix.sizin-alan-adiniz.com
```

### TimescaleDB Sürüm Takibi

Zabbix yeni sürümlerinde TimescaleDB desteğini yükseltebilir. Güncel maksimum uyumlu sürümü Zabbix'in resmi dökümantasyonundan kontrol edin:
`https://www.zabbix.com/documentation/current/en/manual/installation/requirements`

Uyumlu sürüm arttığında scriptteki şu iki satırı güncelleyin:

```bash
TSDB_MAX_MAJOR=2
TSDB_MAX_MINOR=26   # ← Bu değeri güncelleyin
```

### Grafana — Zabbix Eklentisi

Grafana kurulduktan sonra Zabbix datasource eklentisini yükleyerek Zabbix verilerini Grafana panolarında görselleştirebilirsiniz:

```bash
sudo grafana-cli plugins install alexanderzobnin-zabbix-app
sudo systemctl restart grafana-server
```

### Periyodik Yedekleme

```bash
# Zabbix veritabanını yedekleyin
sudo -u postgres pg_dump zabbix | gzip > /backup/zabbix_$(date +%F).sql.gz
```

---

## Sorun Giderme

**Zabbix Server başlamıyorsa:**
```bash
sudo tail -n 30 /var/log/zabbix/zabbix_server.log
sudo journalctl -xeu zabbix-server
```

**TimescaleDB sürüm uyuşmazlığı:**
```bash
# Kurulu sürümleri kontrol edin
dpkg -l | grep timescaledb

# Hold durumunu kontrol edin
apt-mark showhold
```

**Veritabanı bağlantı hatası:**
```bash
# zabbix kullanıcısıyla bağlantıyı test edin
psql -h 127.0.0.1 -U zabbix -d zabbix -c "\dt"

# Tablo sahipliklerini doğrulayın
sudo -u postgres psql -d zabbix -c "\dt" | head -20
```

---

## Bileşen Sürümleri

| Bileşen | Sürüm |
|---|---|
| Zabbix Server | 7.4 (7.0 fallback) |
| PostgreSQL | Ubuntu depolarındaki güncel sürüm |
| TimescaleDB | Maks. 2.26.x (kilitli) |
| Grafana | Grafana Labs stable |
| PHP | 8.3 (Ubuntu 24.04) |
| Apache | 2.4 |

---

## Lisans

Bu script kişisel ve kurumsal kullanım için serbesttir. Olduğu gibi (`as-is`) sunulmaktadır; üretim ortamına almadan önce test ortamında doğrulamanız önerilir.
