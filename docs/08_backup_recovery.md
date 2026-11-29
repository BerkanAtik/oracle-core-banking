# Yedek ve geri dönüş

Oracle 26ai Free (2 CPU, 2 GB RAM), veri dosyaları ~10 GB. Ölçümler 2026-11-29 tarihlidir. Betikler: [06_recovery/](../06_recovery/), ham çıktılar: [benchmarks/results/recovery_*.txt](../benchmarks/results/).

## Hangi hataya hangi araç

| Ne oldu | Araç | Ne kadar sürdü | Ne kaybolur |
|---|---|---:|---|
| "Bu hesap birkaç dakika önce ne durumdaydı?" | Flashback Query (`AS OF`, `VERSIONS BETWEEN`) | anlık | hiçbir şey; yalnız okuma |
| Bir tabloda yanlış `DELETE`/`UPDATE` + COMMIT | Flashback Table | < 1 sn | yalnız o tablodaki sonraki değişiklikler |
| Tablo yanlışlıkla `DROP` edildi | Flashback Drop (recycle bin) | < 1 sn | hiçbir şey |
| Birçok tabloya yayılan hatalı toplu iş | Restore point + `FLASHBACK PLUGGABLE DATABASE` | 3,2 sn | restore point'ten sonraki her şey |
| Disk arızası, veri dosyası kayboldu | RMAN `RESTORE` + `RECOVER` | 3,1 sn (20 MB dosya) | hiçbir şey (arşiv modunda) |

İlk üçü undo ya da geri dönüşüm kutusuyla çalışır; yedeğe ihtiyaç duymaz. Son ikisi kurtarma alanındaki (FRA) flashback loglarını, yedekleri ve arşivleri kullanır.

## 1. Arşiv modu ve kurtarma alanı

[06_recovery/01_enable_archivelog.sql](../06_recovery/01_enable_archivelog.sql) (SYSDBA). Veritabanı `NOARCHIVELOG` modundaydı; kurtarma alanı tanımlı değildi.

- **NOARCHIVELOG:** Dolan redo log dosyasının üzerine yazılır. Yedekten dönülebilir, ama yedekten sonraki her işlem kaybolur. Yedek de ancak veritabanı kapalıyken alınabilir.
- **ARCHIVELOG:** Her dolan redo log önce arşivlenir. Yedek ve arşivlerle son COMMIT'e kadar dönülür. Yedek, veritabanı açıkken alınır. Bankalarda üretim veritabanları bu moddadır.

Arşiv modu yalnız `MOUNT` durumunda değiştirilebildiği için veritabanı bir kez kapatılıp açıldı. Kurtarma alanı için `db_recovery_file_dest = C:\app\...\fast_recovery_area` ve `db_recovery_file_dest_size = 40G` ayarlandı.

Free'nin 12 GB sınırı yalnız veri dosyalarına uygulanır, kurtarma alanı bu sınıra sayılmaz (bkz. [olay raporu](incident_2026-11-28_ora12954.md)). Kurtarma alanının boyutu ise bir kotadır: dolarsa arşivleme durur ve veritabanı yeni işlemleri bekletir (ORA-00257). Gereksiz yedekleri silmek bu yüzden yedekleme işinin bir parçasıdır.

## 2. RMAN ile çevrimiçi tam yedek

[06_recovery/02_rman_backup.rman](../06_recovery/02_rman_backup.rman):

```
CONFIGURE RETENTION POLICY TO REDUNDANCY 1;
CONFIGURE CONTROLFILE AUTOBACKUP ON;
CONFIGURE DEVICE TYPE DISK BACKUP TYPE TO COMPRESSED BACKUPSET;   -- BASIC: ek lisans yok
BACKUP DATABASE PLUS ARCHIVELOG;
RESTORE DATABASE VALIDATE;      -- yedek gerçekten geri yüklenebilir mi (dosyalara dokunmadan)
DELETE NOPROMPT OBSOLETE;
```

| | Değer |
|---|---:|
| Yedek süresi (CDB + PDB$SEED + FREEPDB1, veritabanı açıkken) | ~2 dk 15 sn |
| Yedeğin denetimi (`RESTORE DATABASE VALIDATE`) | ~2 dk 35 sn |
| Kurtarma alanında kaplanan yer (sıkıştırılmış yedek + arşivler) | 1,39 GB |
| `REPORT NEED BACKUP` | boş (yedeği eksik dosya yok) |

~10 GB'lık veri dosyaları 1,4 GB'a indi. Bunun iki nedeni var: RMAN hiç kullanılmamış blokları yedeğe almaz, ve eski partition'lar zaten sıkıştırılmıştı.

Yedekle ilgili üç ayar:

- **`REDUNDANCY 1`:** Her dosyanın en son yedeği tutulur. Üretimde genelde `RECOVERY WINDOW OF 7 DAYS` kullanılır: "son 7 günün herhangi bir anına dönebilmeliyim".
- **Kontrol dosyası otomatik yedeği:** Kontrol dosyası yedeklerin nerede olduğunu bilir. Otomatik yedek açık olmazsa, kontrol dosyası kaybolduğunda yedeklerin yeri de bilinmez.
- **`RESTORE ... VALIDATE`:** Yedek alınmış olması geri yüklenebileceği anlamına gelmez. Denetim, yedek parçalarını okuyup bozuk blok olup olmadığına bakar.

**RMAN komut satırı tuzağı:** `rman target / @06_recovery/02_rman_backup.rman` çalışmaz. RMAN rakamla başlayan yolu sayı sanır (`RMAN-01009: found "integer"`). Yol tek tırnak içinde verilir: `rman target / "cmdfile='C:\...\02_rman_backup.rman'"`.

## 3. Flashback Query, Table, Drop

[06_recovery/03_flashback_demo.sql](../06_recovery/03_flashback_demo.sql), çıktı: [recovery_03_flashback.txt](../benchmarks/results/recovery_03_flashback.txt).

**Flashback Query:** A hesabından B'ye 1.000 ve 250 TL gönderildi, sonra 1.250 TL geri gönderildi. Her adımdan sonra SCN (*system change number*, veritabanının işlem saati) alındı.

| Sorgu | A hesabının bakiyesi |
|---|---:|
| `AS OF SCN` işlemlerden önce | 43.435,91 |
| `AS OF SCN` 1.000 TL sonrası | 42.435,91 |
| `AS OF SCN` 250 TL sonrası | 42.185,91 |
| Şimdi (iade sonrası) | 43.435,91 |

`VERSIONS BETWEEN SCN` aynı satırın üç güncellemesini (`U`) ayrı ayrı gösterdi.

Sınır: Flashback Query yalnız undo'da o anın bilgisi duruyorsa çalışır. Burada undo tablespace 1,5 GB ve `undo_retention` 900 sn; daha eski bir an için ORA-01555 alınır. "Bu hesap dün 14:00'te ne durumdaydı?" sorusunun kalıcı cevabı bu projede defterdir: bakiye − o andan sonraki `LEDGER_ENTRY` hareketleri. Faiz tahakkuku da aynı formülü kullanır, demo da aynı sonucu verdi. Yıllar geriye sürüm geçmişi gerekirse Flashback Data Archive (Flashback Time Travel) kullanılır.

**Flashback Table:** Faiz tarifesi (`INTEREST_RATE`, 3 satır) `WHERE`'siz `DELETE` ile silindi ve COMMIT edildi; artık `ROLLBACK` işe yaramaz. `FLASHBACK TABLE interest_rate TO SCN ...` ile 3 satır geri geldi; güvenlik kopyasıyla `MINUS` farkı 0. Tablonun `ROW MOVEMENT` izni geçici olarak açıldı, çünkü geri yazılan satırların rowid'i değişebilir. Demo sonunda izin kapatıldı.

**Flashback Drop:** `DROP TABLE` edilen tablo geri dönüşüm kutusuna gider (`BIN$...` adıyla) ve `FLASHBACK TABLE ... TO BEFORE DROP` ile geri gelir: 30 satırın 30'u geri geldi. `DROP ... PURGE` ise kutuyu atlar ve tabloyu kalıcı siler.

## 4. Disk arızası: veri dosyası kaybı

[06_recovery/04_datafile_restore_demo.ps1](../06_recovery/04_datafile_restore_demo.ps1), çıktı: [recovery_04_datafile_restore.txt](../benchmarks/results/recovery_04_datafile_restore.txt). Gerçek veriye dokunmamak için ayrı, 20 MB'lık bir tablespace (`RECOVERY_DEMO`) kullanıldı; demo sonunda kaldırıldı.

1. 1.000 satır yazıldı, ardından tablespace'in RMAN yedeği alındı.
2. Yedekten **sonra** 500 satır daha yazıldı. Bu satırlar yalnız redo ve arşivde var.
3. Veri dosyası `OFFLINE` yapıldı ve diskten silindi.
4. Okuma denemesi hata verdi: `ORA-00376: file 19 cannot be read at this time`.
5. `RESTORE DATAFILE` ile dosya yedekten geri kondu, `RECOVER DATAFILE` ile arşivler uygulandı, dosya `ONLINE` yapıldı. Toplam 3,1 sn.
6. 1.500 satırın hepsi yerinde: yedekten sonraki 500 satır da arşivlerden geri geldi.

Arşiv modu olmasaydı 5. adımda yalnız `RESTORE` yapılabilirdi; 500 satır kaybolurdu.

**RPO ve RTO:**

- **RPO (*recovery point objective*):** Kabul edilebilir veri kaybı. Burada 0, çünkü kayıp yalnız bir dosyaydı ve arşivler ile güncel redo duruyordu. Tüm sunucu kaybolsaydı RPO, arşivlerin en son başka bir yere kopyalandığı ana kadar olurdu. Bu yüzden bankalar arşivleri anında ikinci bir merkeze gönderir (Data Guard).
- **RTO (*recovery time objective*):** Hizmete dönüş süresi. 20 MB'lık dosya için 3 sn. ~10 GB'lık bütün veritabanı için, yedek denetiminin süresine bakılarak birkaç dakika beklenir.

## 5. Hatalı toplu iş: restore point ve PDB'yi geri sarma

[06_recovery/05_pdb_restore_point_demo.ps1](../06_recovery/05_pdb_restore_point_demo.ps1), çıktı: [recovery_05_pdb_restore_point.txt](../benchmarks/results/recovery_05_pdb_restore_point.txt).

| Adım | Vadeli hesap toplamı | Defterle uyuşmayan hesap |
|---|---:|---:|
| Başlangıç | 18.927.400.800,00 | 0 |
| `CREATE RESTORE POINT before_bad_batch GUARANTEE FLASHBACK DATABASE` | | |
| Hatalı iş: 150.352 bakiye %10 artırıldı ve COMMIT edildi | 20.820.140.880,00 | 150.352 |
| `FLASHBACK PLUGGABLE DATABASE freepdb1 TO RESTORE POINT ...` + `OPEN RESETLOGS` (3,2 sn) | 18.927.400.800,00 | 0 |

Hata birden çok tabloya yayılmışsa Flashback Table yetmez, çünkü tablolar arası tutarlılık gerekir. Yedekten geri yükleme ise saatler sürebilir. PDB'yi geri sarmak yalnız değişen blokların eski hallerini geri yazar. Yalnız FREEPDB1 kapanıp açıldı; CDB ve diğer PDB'ler çalışmaya devam etti.

Bedeli: restore point'ten sonraki **her şey** geri gider, doğru işlemler de. Bu yüzden yalnız gece işi, sürüm yükseltme gibi kontrollü pencerelerde, kimse çalışmıyorken kullanılır.

Garantili restore point (`GUARANTEE`), `FLASHBACK ON` kapalıyken de o ana dönüşü garanti eder; gereken loglar kurtarma alanında tutulur. Restore point kaldırılmazsa bu loglar birikir ve kurtarma alanı dolar; demo sonunda `DROP RESTORE POINT` yapıldı.

Geri sarmadan sonraki kontroller:

- Gece işi hâlâ etkin.
- INVALID nesne yok.
- Restore point'ten önce yazılan AML uyarıları yerinde.
- [tests/02_ledger_checks.sql](../tests/02_ledger_checks.sql) 4/4 temiz.

`OPEN RESETLOGS` yeni bir kayıt dönemi (*incarnation*) başlattığı için hemen ardından yeni bir tam yedek alındı.

## Bakım notları

- Kurtarma alanının doluluğu: `SELECT space_limit, space_used FROM v$recovery_file_dest;`
- Her büyük yüklemeden sonra (örneğin veri üreticinin yeniden çalıştırılması, ~4 GB redo) yedek alınıp `DELETE OBSOLETE` çalıştırılmalı. Aksi halde arşivler birikir.
- Arşiv modundan çıkmak gerekirse: `SHUTDOWN IMMEDIATE`, `STARTUP MOUNT`, `ALTER DATABASE NOARCHIVELOG`, `ALTER DATABASE OPEN`.
