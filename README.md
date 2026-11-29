# Oracle Çekirdek Bankacılık Veritabanı

Oracle üzerinde, bir bankanın çekirdek sisteminde karşılaşılan veritabanı sorunlarını çözen portföy projesi: çift taraflı muhasebe kaydı, eşzamanlı havale, performans, denetim izi, gün sonu ve şüpheli işlem tespiti.

Tüm veriler sentetiktir; gerçek kişi ya da banka verisi içermez.

**In English:** [summary](#english-summary)

**Hacim:** 1M müşteri, 1,5M hesap, 9,6M işlem, 19,1M muhasebe satırı (24 ay). Tamamı Oracle Free'nin 2 CPU, 2 GB RAM ve 12 GB veri sınırı içinde.

## Öne çıkan sonuçlar

| Konu | Sorun | Çözüm | Ölçülen sonuç |
|---|---|---|---|
| Eşzamanlı havale | Aynı anda gelen havalelerde para kaybı ve deadlock | `FOR UPDATE` ile kilitler her zaman aynı sırayla alınır; `txn_ref` ile aynı işlem iki kez işlenmez, aynı referansla gelen farklı istek reddedilir (idempotency) | 1.000 paralel havale: kilitsiz −179,21 TL fark, sırasız kilitte 4 deadlock, `TRANSFER_PKG`'de **0,00 TL ve 0 deadlock** ([sonuçlar](benchmarks/02_concurrency.md)) |
| Sıcak iç hesap (26ai) | Her işlemin güncellediği tek satır kuyruk oluşturuyor | Lock-Free Reservations (`RESERVABLE` kolon) | 500 işlem: **10,5 sn → 1,2 sn** |
| Raporlar | 19M satırlık defterde tam tarama | Aylık interval partition, local/global index, eski ayları sıkıştırma, gün sonu özet tablosu | Aylık rapor 490 → 60 ms (okunan blok 117.676 → 5.678); şube özeti **1.459 → 0,8 ms** ([sonuçlar](benchmarks/03_performance.md)) |
| Denetim ve KVKK | Kim neyi gördü ve değiştirdi; personel yalnız kendi şubesini görmeli | Değiştirilemez (immutable) denetim tablosu, VPD, TCKN maskeleme, roller | Aynı sorgu dört rolde dört farklı sonuç ([belge](docs/05_security_audit.md)) |
| Gün sonu faizi | 150 bin hesaplık toplu iş yarıda kesilirse ne olur? | Parçalı `FORALL`, checkpoint, kaldığı yerden devam, kaçırılan günleri tamamlayan gece işi | Günde 150.352 hesap ~3 sn; yarıda kesilen iş mükerrersiz tamamlandı; `FORALL` satır satıra göre 2,2 kat hızlı, 4 kat az redo ([sonuçlar](benchmarks/04_eod_batch.md)) |
| Kart takası | Dış sistemin dosyası ile bankanın kayıtları uyuşuyor mu? | External table, başlık/kapanış kontrol toplamı, `FULL OUTER JOIN` | 3.812 işlemde 33 farkın hepsi bulundu, kontrol toplamı farkı 0,00; bozuk dosyalar reddedildi |
| AML | Bölünmüş yatırma, döngüsel havale, geçiş hesabı, profil dışı işlem | Analitik pencere, recursive `WITH`, `MATCH_RECOGNIZE` | Yerleştirilen 8 senaryonun **8'i yakalandı**, normal günde yanlış pozitif 0 ([sonuçlar](benchmarks/05_aml.md)) |
| Yedek ve geri dönüş | Disk arızası, hatalı toplu iş | ARCHIVELOG, RMAN, Flashback, garantili restore point | Kaybolan veri dosyası 3 sn'de kayıpsız geri geldi; hatalı toplu işten PDB 3,2 sn'de geri sarıldı ([belge](docs/08_backup_recovery.md)) |

Gerçek bir olay da belgelendi: veritabanının Free sürümün 12 GB sınırı yüzünden açılmaması ve kurtarılması ([olay raporu](docs/incident_2026-11-28_ora12954.md)).

Şema: [ER diyagramı](docs/er_diagram.md).

## English summary

A portfolio project on Oracle that solves database problems found in a bank's core system: double-entry bookkeeping, concurrent transfers, performance, audit trail, end-of-day batch jobs, anti-money-laundering (AML) checks, and backup and recovery. All data is synthetic.

**Volume:** 1M customers, 1.5M accounts, 9.6M transactions, 19.1M ledger lines (24 months), all within the limits of Oracle Free (2 CPUs, 2 GB RAM, 12 GB of data).

| Topic | What was done | Measured result |
|---|---|---|
| Concurrent transfers | `FOR UPDATE` locks always taken in the same order; `txn_ref` makes every request idempotent; mistakes are cancelled with offsetting entries, never deleted | 1,000 parallel transfers: without locks a −179.21 TL difference, with unordered locks 4 deadlocks, with `TRANSFER_PKG` **0.00 TL and 0 deadlocks** |
| Hot internal account (26ai) | Lock-Free Reservations (`RESERVABLE` column) | 500 transactions: **10.5 s → 1.2 s** |
| Reporting | Monthly interval partitioning, local/global indexes, compression of old months, end-of-day summary table | Monthly report 490 → 60 ms; branch summary **1,459 → 0.8 ms** |
| Audit and data privacy | Immutable audit table, VPD row-level security (staff see only their own branch), national ID redaction, roles | The same query returns four different results for four roles |
| End-of-day interest | Chunked `FORALL` with checkpoints and restart, nightly scheduler job that also catches up missed days | 150,352 accounts per day in ~3 s; an interrupted run finished with no duplicates; 2.2× faster and 4× less redo than row-by-row |
| Card clearing reconciliation | External table, header/trailer control totals, `FULL OUTER JOIN` | All 33 differences in 3,812 transactions found; corrupt files rejected |
| AML | Analytic window functions, recursive `WITH`, `MATCH_RECOGNIZE` | **8 of 8** planted scenarios detected, 0 false positives on a normal day |
| Backup and recovery | ARCHIVELOG, RMAN, Flashback, guaranteed restore point | A lost datafile restored in 3 s with no data loss; the PDB rewound after a faulty batch job in 3.2 s |

Also included: a demo internet banking site (Flask) where money moves only through `TRANSFER_PKG`, and a real incident report on the database failing to open after hitting the 12 GB limit of Oracle Free (ORA-12954) and how it was recovered.

The main code is Oracle 19c compatible; features that need 26ai are kept in [26ai/](26ai/). Table and column names are in English; comments and documentation are in Turkish. Details: [benchmarks/](benchmarks/), [docs/](docs/).

Developed with an AI coding assistant (Claude), which wrote most of the code. I set the scope, requirements and stages, and we made the design decisions together. Every script was run on this machine; all numbers come from those runs.

## Ortam

| | |
|---|---|
| Veritabanı | Oracle AI Database 26ai Free (23.26.2); ana kod 19c uyumlu |
| Bağlantı | `localhost:1521/FREEPDB1` |
| Şema | `BANKDB` |

## Hızlı başlangıç: siteyi açıp bakmak

Veritabanı aşağıdaki [Kurulum](#kurulum) adımlarıyla bir kez kurulduktan sonra her seferinde yalnız bu adımlar yeterlidir.

1. **Oracle'ı başlat.** Başlat menüsünde PowerShell'e sağ tıkla, "Yönetici olarak çalıştır" seç ve şunu yaz:
   ```powershell
   Start-Service OracleOraDB23Home1TNSListener, OracleServiceFREE
   ```
   Servisler bilgisayar açılınca kendiliğinden başlamaz. Veritabanının açılması bir iki dakika sürebilir.
2. **Proje klasöründe bir terminal aç.** VS Code'da proje açıkken Terminal > New Terminal bu klasörde açılır. Ya da:
   ```powershell
   cd oracle-core-banking    # projenin bulunduğu klasör
   ```
3. **Şifreyi ver.** Uygulama veritabanına `BANKDB_PASSWORD` ortam değişkenindeki şifreyle bağlanır (Kurulum'un 1. adımında belirlenen BANKDB şifresi). Değişken kalıcı olarak tanımlıysa bu adımı atla. Değilse şifreyi yalnız bu terminal için, ekranda görünmeden ver:
   ```powershell
   $env:BANKDB_PASSWORD = [Net.NetworkCredential]::new('', (Read-Host 'BANKDB sifresi' -AsSecureString)).Password
   ```
4. **Yalnız ilk seferde** Python ortamını kur (`.venv` klasörü zaten varsa atla):
   ```powershell
   py -m venv .venv
   .venv\Scripts\pip install -r app\requirements.txt
   ```
5. **Siteyi başlat:**
   ```powershell
   .venv\Scripts\python.exe app\app.py
   ```
   Tarayıcıda http://127.0.0.1:5000 adresini aç. Giriş sayfasında bir demo müşteriye tıkla, sonra "Giriş yap". Neler denenebileceği: [Demo internet şubesi](#demo-internet-şubesi).
6. **Bitirince** terminalde Ctrl+C ile siteyi durdur. Sonra yönetici PowerShell'de, proje klasöründeyken Oracle'ı düzgün kapat:
   ```powershell
   powershell -File 00_setup/stop_oracle.ps1
   ```

Sorun çıkarsa:
- Sayfada "Şu an hizmet veremiyoruz" yazıyorsa Oracle henüz açılmamıştır. Bir dakika bekleyip sayfayı yenile.
- Terminal "BANKDB_PASSWORD ortam değişkeni tanımlı değil" diyorsa 3. adımı yap.

## Kurulum

Komutlar PowerShell'de, proje klasöründe çalıştırılır. Her oturumun başında bir kez:

```powershell
$env:NLS_LANG = 'AMERICAN_AMERICA.AL32UTF8'
```

Bu ayar yapılmazsa sqlplus UTF-8 dosyaları Windows'un varsayılan karakter kümesiyle (`WE8MSWIN1252`) okur. Türkçe harfler veritabanına bozuk yazılır (`ı` → `Ä±`), üstelik sqlplus çıktısında doğru göründüğü için fark edilmez. Bu projede bir kez yaşandı; bozulan paketler yeniden derlendi, veri yeniden üretildi.

Betiklerdeki dosya yolları (`C:\app\berka\...`) bu makinenin Oracle kurulumuna aittir; başka bir makinede değiştirilmelidir. Demo şifreleri `BANKDB_PASSWORD` ve `BANK_DEMO_PASSWORD` ortam değişkenlerinden okunur, hiçbir dosyaya yazılmaz.

1. Tablespace, kullanıcı ve yetkiler (SYSDBA ile, şifre gizli sorulur). Betik veri ve undo dosyalarına büyüme tavanı da koyar, böylece toplam Free'nin 12 GB sınırını aşamaz:
   ```powershell
   $env:ORACLE_SID='FREE'; sqlplus / as sysdba "@00_setup/01_create_tablespace_user.sql"
   ```
2. Sonraki dosyalar BANKDB ile, bu sırayla çalıştırılır. Komut satırından:
   ```powershell
   sqlplus -S -L "bankdb/$env:BANKDB_PASSWORD@localhost:1521/FREEPDB1" "@01_schema/01_tables.sql"
   ```
   ya da VS Code'daki SQL Developer eklentisinde dosyayı açıp F5 ile.

   | Dosya | Ne yapar |
   |---|---|
   | [01_schema/01_tables.sql](01_schema/01_tables.sql) | Çekirdek 7 tabloyu ve onlara bağlı tabloları siler, yeniden kurar, başlangıç verisini ekler |
   | [02_plsql/01_transfer_pkg.sql](02_plsql/01_transfer_pkg.sql) | `TRANSFER_PKG`: para yatırma, havale ve ters kayıt (iptal) |
   | [03_data/01_generate_data.sql](03_data/01_generate_data.sql) | `GENERATE_DATA` prosedürü; sonra `EXEC generate_data;` (1M müşteri, ~10M işlem) |
   | [tests/01_transfer_test.sql](tests/01_transfer_test.sql) | Test hesapları; başarılı ve reddedilmesi gereken işlemler, aynı referansla farklı istek, ters kayıt |
   | [tests/02_ledger_checks.sql](tests/02_ledger_checks.sql) | Mutabakat: borç = alacak, bakiye = defter |
   | [02_plsql/02_transfer_demo_pkg.sql](02_plsql/02_transfer_demo_pkg.sql) | Bilerek hatalı iki havale (eşzamanlılık testi için) |
   | [26ai/01_lock_free_reservations.sql](26ai/01_lock_free_reservations.sql) | 26ai: RESERVABLE kolonlu sıcak hesap tabloları |
   | [01_schema/02_partitioning.sql](01_schema/02_partitioning.sql) | `TXN` ve `LEDGER_ENTRY`'yi canlıyken aylık partition'a çevirir (`ONLINE`) |
   | [01_schema/03_compress_old_partitions.sql](01_schema/03_compress_old_partitions.sql) | 2 aydan eski partition'ları sıkıştırır (`COMPRESS BASIC`) |
   | [01_schema/04_rebuild_global_indexes.sql](01_schema/04_rebuild_global_indexes.sql) | Sıkıştırmadan sonra şişen global index'leri yeniden kurar |
   | [01_schema/05_branch_daily_summary.sql](01_schema/05_branch_daily_summary.sql) | Gün sonu özet tablosu ve iş kaydı tablosu |
   | [02_plsql/03_eod_pkg.sql](02_plsql/03_eod_pkg.sql) | `EOD_PKG`: günü kapatma, geçmişi doldurma, mutabakat |
   | [02_plsql/04_eod_job_and_backfill.sql](02_plsql/04_eod_job_and_backfill.sql) | Gece çalışan gün sonu işi, geçmiş günlerin özeti, kontroller |
   | [00_setup/03_security_setup.sql](00_setup/03_security_setup.sql) | SYSDBA ile: roller, demo personel, `BANK_CTX`, politika yetkileri (aşağıdaki komut) |
   | [01_schema/06_audit_log.sql](01_schema/06_audit_log.sql) | `AUDIT_LOG`: silinemez, değiştirilemez (immutable) denetim tablosu |
   | [01_schema/07_staff.sql](01_schema/07_staff.sql) | `STAFF`: kullanıcı, rol ve şube eşlemesi |
   | [02_plsql/05_audit_pkg.sql](02_plsql/05_audit_pkg.sql) | `AUDIT_PKG` ve müşteri/hesap denetim tetikleyicileri |
   | [02_plsql/06_security_policies.sql](02_plsql/06_security_policies.sql) | Oturum bilgisi, VPD şube filtresi, TCKN maskeleme, rol yetkileri |
   | [tests/03_role_demo.sql](tests/03_role_demo.sql) | Aynı sorgu dört kullanıcıda: gişe, müdür, denetçi, şema sahibi |
   | [26ai/02_schema_privileges.sql](26ai/02_schema_privileges.sql) | 26ai: denetçiye tek komutla şema düzeyinde okuma yetkisi |
   | [01_schema/08_interest.sql](01_schema/08_interest.sql) | Faiz tarifesi, günlük tahakkuk, ödeme iş listesi, toplu iş checkpoint'i (`BATCH_RUN`) |
   | [02_plsql/07_interest_pkg.sql](02_plsql/07_interest_pkg.sql) | `INTEREST_PKG`: parçalı tahakkuk (kaldığı yerden devam), dönem sonu ödeme ve stopaj |
   | [02_plsql/08_eod_batch_pkg.sql](02_plsql/08_eod_batch_pkg.sql) | `EOD_BATCH_PKG`: gece işinin adımları, kaçırılan günleri tamamlama |
   | [tests/04_accrual_restart_demo.sql](tests/04_accrual_restart_demo.sql) | Tahakkuk yarıda bilerek durdurulur, kaldığı yerden tamamlanır |
   | [02_plsql/09_eod_batch_job.sql](02_plsql/09_eod_batch_job.sql) | Gece işini `run_eod`'a bağlar, faiz döneminin geçmiş günlerini doldurur |
   | [tests/05_row_vs_bulk_benchmark.sql](tests/05_row_vs_bulk_benchmark.sql) | Satır satır, `FORALL` ve tek `INSERT-SELECT` ölçümü |
   | [tests/06_interest_payment_trial.sql](tests/06_interest_payment_trial.sql) | Faiz ödemesi denemesi; sonda `ROLLBACK` |
   | [00_setup/04_clearing_directory.sql](00_setup/04_clearing_directory.sql) | SYSDBA ile: takas dosyası klasörü (`CLEARING_DIR`) |
   | [01_schema/09_clearing.sql](01_schema/09_clearing.sql) | Takas sonuç ve fark tabloları, external table |
   | [02_plsql/10_clearing_pkg.sql](02_plsql/10_clearing_pkg.sql) | `CLEARING_PKG`: takas dosyası üretimi ve mutabakatı |
   | [tests/07_clearing_demo.sql](tests/07_clearing_demo.sql) | Takas mutabakatı demosu: farklar, kontrol toplamı, reddedilen dosyalar |
   | [05_aml/01_aml_schema.sql](05_aml/01_aml_schema.sql) | AML kural parametreleri, uyarı iş listesi, test senaryoları tablosu |
   | [05_aml/02_plant_scenarios.sql](05_aml/02_plant_scenarios.sql) | Şüpheli senaryoları bugünün tarihiyle `TRANSFER_PKG` üzerinden yerleştirir |
   | [05_aml/03_aml_pkg.sql](05_aml/03_aml_pkg.sql) | `AML_PKG`: bölünmüş yatırma, döngüsel havale (recursive `WITH`), geçiş hesabı (`MATCH_RECOGNIZE`), profil dışı işlem |
   | [tests/08_aml_demo.sql](tests/08_aml_demo.sql) | Yerleştirilen ve yakalanan senaryolar, yanlış pozitif, normal gün |

3. Eşzamanlılık testleri (Python 3.15, proje klasöründe):
   ```powershell
   py -3.15 -m venv .venv; .venv\Scripts\pip install oracledb
   .venv\Scripts\python.exe tests\concurrency\run_transfers.py     # 1000 paralel havale
   .venv\Scripts\python.exe tests\concurrency\run_hot_account.py   # sıcak hesap, 26ai
   ```
4. Performans ölçümü. Gerçek çalışma planını okuyabilmek için önce SYSDBA ile izleme yetkileri verilir:
   ```powershell
   $env:ORACLE_SID='FREE'; sqlplus / as sysdba "@00_setup/02_grant_monitoring.sql"
   .venv\Scripts\python.exe tests\perf\run_benchmarks.py --label before        # her adımdan sonra yeni etiketle
   .venv\Scripts\python.exe tests\perf\run_benchmarks.py --compare before eod_summary
   ```

5. Denetim ve güvenlik (Aşama 5). Demo kullanıcıların şifresi `BANK_DEMO_PASSWORD` ortam değişkeninden argüman olarak verilir; dosyalara yazılmaz. Sıra: SYS betiği, sonra BANKDB dosyaları (tabloda yukarıdaki sırayla), sonra demo:
   ```powershell
   $env:ORACLE_SID='FREE'; sqlplus -S -L "/ as sysdba" "@00_setup/03_security_setup.sql" $env:BANK_DEMO_PASSWORD
   sqlplus -S -L /nolog "@tests/03_role_demo.sql" $env:BANK_DEMO_PASSWORD $env:BANKDB_PASSWORD
   ```
   Kısa anlatım ve demo sonuçları: [docs/05_security_audit.md](docs/05_security_audit.md). `26ai/02_schema_privileges.sql` aynı iki ortam değişkeniyle çalışır.

6. Yedek ve geri dönüş (Aşama 8). Arşiv modu veritabanını bir kez kapatıp açar; demolar SYSDBA ve BANKDB kullanır:
   ```powershell
   New-Item -ItemType Directory -Force C:\app\berka\product\26ai\fast_recovery_area
   $env:ORACLE_SID='FREE'; sqlplus -S -L "/ as sysdba" "@06_recovery/01_enable_archivelog.sql"
   $p = (Resolve-Path 06_recovery\02_rman_backup.rman).Path; rman target / "cmdfile='$p'"
   sqlplus -S -L "bankdb/$env:BANKDB_PASSWORD@localhost:1521/FREEPDB1" "@06_recovery/03_flashback_demo.sql"
   powershell -File 06_recovery/04_datafile_restore_demo.ps1     # veri dosyası kaybı -> RESTORE + RECOVER
   powershell -File 06_recovery/05_pdb_restore_point_demo.ps1    # hatalı toplu iş -> PDB'yi geri sarma
   ```
   Ayrıntı ve sonuçlar: [docs/08_backup_recovery.md](docs/08_backup_recovery.md).

## Demo internet şubesi

Veritabanının üstünde çalışan küçük bir web arayüzü ([app/](app/)). "Atik Bank" uydurma bir addır. Müşteri giriş yapar, hesaplarını ve hareketlerini görür, IBAN'a havale gönderir. Havaleyi uygulama değil `TRANSFER_PKG.transfer` yapar. Gönderimden sonra açılan dekontta, veritabanına yazılan borç ve alacak satırları görünür.

![Havale sonrası: hesaplar, işlem sonrası bakiyeli hareketler ve muhasebe satırlarını gösteren dekont](docs/img/web_receipt.png)

| Giriş | Onay ekranı |
|---|---|
| ![Giriş sayfası ve demo müşteriler](docs/img/web_login.png) | ![Havale onay ekranı: tutar, maskeli alıcı adı, IBAN](docs/img/web_confirm.png) |

Önce giriş tabloları ve paketi kurulur (BANKDB ile), sonra uygulama başlatılır:

```powershell
sqlplus -S -L "bankdb/$env:BANKDB_PASSWORD@localhost:1521/FREEPDB1" "@01_schema/10_customer_login.sql"
sqlplus -S -L "bankdb/$env:BANKDB_PASSWORD@localhost:1521/FREEPDB1" "@02_plsql/11_auth_pkg.sql"
.venv\Scripts\pip install -r app\requirements.txt
.venv\Scripts\python.exe app\app.py        # http://127.0.0.1:5000
```

Giriş sayfasında üç demo müşteri listelenir (1074, 2884, 2889; her birinin iki yıllık maaş, kart ve fatura hareketi var). Şifre TCKN'nin son 4 hanesidir; bu yalnız sentetik veriyle gösterim içindir. Deneyebileceklerin:

- **Normal havale:** Önce onay ekranı açılır (tutar, maskeli alıcı adı, IBAN). Onaylayınca bakiye düşer, yeni hareket listede görünür, dekont açılır.
- **Bakiyeden fazla tutar:** Veritabanı havaleyi reddeder. Paketin hata kodu (`ORA-20005`) uygulamada müşteri diline çevrilir; ORA metni ve iç hesap numarası ekrana çıkmaz.
- **Aynı havaleyi ikinci kez onaylama:** Form her gösterildiğinde yeni bir işlem referansı üretir. Dekonttan "geri" ile onay ekranına dönüp yine onaylarsan aynı referans gider ve veritabanı ikinci havaleyi açmaz.
- **Tutar biçimi:** Yalnız Türkçe yazım kabul edilir (`1.250,50`). `12.50` reddedilir; yoksa nokta binlik ayracı sayılıp 1.250 TL okunurdu.
- **Vadeli hesap ve döviz:** Havale yalnız aktif vadesiz hesaptan çıkar. TRY hesaptan USD hesaba havale reddedilir (2884'ün USD hesabı var).
- **Hesap hareketleri:** Her satırda işlem sonrası bakiye var. Analitik `SUM(...) OVER (ORDER BY ...)` ile hesaplanır; bakiye ve hareketler tek SQL'de okunduğu için araya giren bir havale sonucu kaydırmaz. "Daha eski hareketler" `OFFSET` ile değil, son gösterilen satırdan devam ederek gelir (keyset sayfalama). Böylece `(account_id, entry_at)` LOCAL index'inde doğrudan o noktaya gidilir.
- **Oturum:** İşlem yapılmayan 10 dakikanın sonunda oturum kapanır. Son 1 dakikada üst barda uyarı ve "Süreyi uzat" düğmesi çıkar. Sayfalar `Cache-Control: no-store` ile gelir, böylece çıkıştan sonra "geri" tuşu bakiyeyi göstermez. Çerez `HttpOnly` ve `SameSite=Lax`, sayfa başka bir sitenin içinde açılamaz (`X-Frame-Options: DENY`). Üst barda son giriş zamanı görünür.
- **Oracle kapalıyken:** Site Türkçe "Şu an hizmet veremiyoruz" sayfasını açar (bağlantı 3 sn, havuz 5 sn bekler).
- **Art arda 3 yanlış şifre:** Giriş 15 dakika kilitlenir; kilit süresince doğru şifre de kabul edilmez. Sayaç ve kilit uygulamada değil veritabanında (`AUTH_PKG`, [02_plsql/11_auth_pkg.sql](02_plsql/11_auth_pkg.sql)) tutulur ve satır kilidiyle korunur. Bu yüzden paralel istekler ya da uygulamanın yeniden başlatılması sayacı sıfırlamaz. Her deneme `LOGIN_ATTEMPT` tablosuna yazılır. Var olmayan müşteri numarası ile yanlış şifre aynı cevabı alır, böylece dışarıdan hangi numaranın gerçek olduğu anlaşılmaz. Kilidi beklemeden açmak için: `EXEC auth_pkg.unlock(1074); COMMIT;`

Para değerleri Python'a `float` olarak değil `Decimal` olarak gelir (`oracledb.defaults.fetch_decimals = True`).

## Bilgisayarı kapatmadan önce

Windows kapanırken Oracle servisi zaman aşımına uğrayabilir. Önce düzgün kapat:

```powershell
powershell -File 00_setup/stop_oracle.ps1
```

Kapatma sorunlu geçerse ve veritabanı açılmazsa: [olay raporu (ORA-12954, Free 12 GB sınırı)](docs/incident_2026-11-28_ora12954.md).

## Durum

| Aşama | Konu | Durum |
|---|---|---|
| 0 | Ortam kurulumu | Bitti |
| 1 | Şema ve çift taraflı kayıt ([ER diyagramı](docs/er_diagram.md)) | Bitti |
| 2 | Sentetik veri ([ölçüm](benchmarks/01_data_generation.md)) | Bitti |
| 3 | Eşzamanlılık ([sonuçlar](benchmarks/02_concurrency.md)) | Bitti |
| 4 | Performans ve gün sonu özeti ([sonuçlar](benchmarks/03_performance.md)) | Bitti |
| 5 | Denetim ve KVKK: immutable denetim izi, VPD, Data Redaction, roller ([belge](docs/05_security_audit.md)) | Bitti |
| 6 | Gün sonu: faiz tahakkuku ve ödemesi, kaldığı yerden devam, kart takası mutabakatı ([sonuçlar](benchmarks/04_eod_batch.md)) | Bitti |
| 7 | AML: dört kural, yerleştirilen senaryoların hepsi yakalandı, normal günde yanlış pozitif 0 ([sonuçlar](benchmarks/05_aml.md)) | Bitti |
| 8 | Yedek ve geri dönüş: ARCHIVELOG, RMAN, Flashback, veri dosyası kurtarma, PDB'yi geri sarma ([belge](docs/08_backup_recovery.md)) | Bitti |
| 9 | Sunum: README, sonuç tabloları | Bitti |

## Yapay zekâ kullanımı

Bu proje bir yapay zekâ kodlama asistanıyla (Claude) geliştirildi; SQL, PL/SQL ve Python kodunun büyük kısmını asistan yazdı. Kapsamı, gereksinimleri ve aşamaları ben belirledim, tasarım kararlarını birlikte verdik. Her betik bu makinede çalıştırıldı; [benchmarks](benchmarks/) ve [docs](docs/) klasörlerindeki bütün sayılar bu çalıştırmalardan gelir.

## Lisans

[MIT](LICENSE)
