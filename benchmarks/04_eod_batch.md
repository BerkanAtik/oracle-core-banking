# Gün sonu toplu işleri: faiz tahakkuku, faiz ödemesi, kart takası

Oracle 26ai Free (2 CPU, 2 GB RAM), ~1,5M hesap; bunların 150.352'si faiz alan vadeli hesap. Ölçümler 2026-11-28 ve 2026-11-29 tarihlidir.

## Gece işinin akışı

`EOD_CLOSE_DAY_JOB` (DBMS_SCHEDULER) her gece 00:30'da (Europe/Istanbul) [EOD_BATCH_PKG.run_eod](../02_plsql/08_eod_batch_pkg.sql)'u çağırır. Her gün için sırası:

1. **Faiz tahakkuku:** [INTEREST_PKG.accrue_day](../02_plsql/07_interest_pkg.sql). Her vadeli hesabın gün sonu bakiyesine o günkü faiz yazılır.
2. **Faiz ödemesi:** Dönem sonuysa (Ocak, Nisan, Temmuz, Ekim'in son günü) `pay_interest` çalışır: brüt faizden stopaj kesilir, net tutar hesaba geçer.
3. **Gün kapatma:** [EOD_PKG.close_day](../02_plsql/03_eod_pkg.sql). Şube gün sonu özeti hazırlanır, mutabakat yapılır.

**Kaçırılan günler:** Bilgisayar gece kapalıysa job o gece çalışmaz. `run_eod` bu yüzden yalnız dünü değil, son kapanan günden düne kadar kapanmamış her günü sırayla işler. Her adım idempotent olduğu için tamamlanmış adım hızlıca atlanır. Bir gün hata verirse döngü durur: muhasebede gün sırası önemli olduğu için sonraki günler işlenmez.

Tasarım: [01_schema/08_interest.sql](../01_schema/08_interest.sql) (tarife, tahakkuk, ödeme iş listesi ve checkpoint tabloları), [02_plsql/09_eod_batch_job.sql](../02_plsql/09_eod_batch_job.sql) (job eylemi ve geriye dönük doldurma).

## 1. Faiz tahakkuku: parçalı işleme ve kaldığı yerden devam

Hesaplar 10.000'lik parçalara bölünür. Her parça şu adımlardan geçer: `BULK COLLECT` ile okunur, `FORALL` ile yazılır, checkpoint güncellenir (`BATCH_RUN.last_key`), sonra COMMIT edilir. Parça ve checkpoint aynı COMMIT'le kalıcı olur. İş yarıda kesilirse yeniden çağırmak yeter: tamamlanan parçalar tekrar yapılmaz.

**Parça sınırları satır sayısına göre belirlenir, sabit id aralığına göre değil.** Vadeli hesaplar id'lerin son üçte birinde toplanıyor (*data skew*). Sabit genişlikte id aralığı kullanılsaydı parçaların çoğu boş, kalanları da çok büyük olurdu. Sınırlar `ROW_NUMBER` ile tek sorguda bulunur.

Yeniden başlatma denemesi: [tests/04_accrual_restart_demo.sql](../tests/04_accrual_restart_demo.sql). Paket, test için 5. parçadan sonra bilerek hata verdiriyor (*fault injection*).

| Adım | Sonuç |
|---|---|
| 1. çağrı | 5 parça işlendi, iş FAILED oldu. 50.000 satır kalıcı, hata metni `BATCH_RUN`'da |
| 2. çağrı | 6. parçadan devam etti, OK: 16 parça, 150.352 satır, `restarts = 1` |
| Kontrol | Yazılan satır = beklenen satır, mükerrer 0. GL 780 borç = GL 381 alacak = 18.043.685,33 TL |
| 3. çağrı | "Zaten tamam", hiçbir şey yazılmadı |

Geriye dönük doldurma: 2–27 Kasım için 26 gün 1 dk 17 sn sürdü (~3 sn/gün, günde 150.352 satır). Fark 0.

**Gerçek bir kesinti (2026-11-29):** Bilgisayar Oracle kapatılmadan uykuya girdi ve yeniden başladı. Job o gece 00:30:48'de çalışmış ve 3 saniyede bitmişti; kesinti 00:33'te geldi. Oracle açılırken kendi kendini onardı (*crash recovery*: 16 blok, hatasız). Sonraki kontrolün sonuçları:

- 28 Kasım tahakkuku OK: 16 parça, 150.352 satır, her hesaba bir kez.
- INVALID nesne ve UNUSABLE index yok.
- Borç ve alacağı tutmayan işlem sayısı 0.

## 2. Üç yöntem: satır satır, BULK/FORALL, tek INSERT-SELECT

Bir günün tahakkuku (150.352 satır) üç ayrı yöntemle yazıldı. Ölçüm ayrı bir tabloya yapıldı, gerçek veriye dokunulmadı. Değerler 3 turun medyanıdır. Betik: [tests/05_row_vs_bulk_benchmark.sql](../tests/05_row_vs_bulk_benchmark.sql), ham çıktı: [results/row_vs_bulk.txt](results/row_vs_bulk.txt).

| Yöntem | Süre (ms) | Logical read | Redo (MB) | SQL çalıştırma sayısı |
|---|---:|---:|---:|---:|
| Yalnız okuma (yazmadan) | 1.220 | 13.364 | 0 | 3 |
| Satır satır (`FOR` döngüsünde `INSERT`) | 3.720 | 961.315 | 85,3 | 150.359 |
| `BULK COLLECT` + `FORALL` (paketteki yöntem) | 1.690 | 486.147 | 19,8 | 23 |
| Tek `INSERT ... SELECT` | 1.770 | 636.454 | 19,8 | 30 |

Üç yöntem de aynı sonucu verdi: 150.352 satır, toplam 18.043.685,33 TL.

**Neden 150 bin çalıştırmaya karşı 23?** Satır satır yöntem her satır için PL/SQL'den SQL motoruna ayrı bir `INSERT` gönderir. Her gönderim bir *context switch*'tir (PL/SQL ve SQL motorları arasında geçiş). `FORALL` ise bir parçanın 10.000 satırını tek çağrıda bağlar (*bulk binding*): 16 parça, birkaç sorguyla birlikte toplam 23 çalıştırma eder.

**Neden 4 kat redo?** Tek satırlık `INSERT`, her satır ve her index için ayrı değişiklik kaydı üretir. Dizi halinde yapılan `INSERT`'te (*array DML*) ise aynı bloğa düşen satırların değişiklikleri tek kayıtta birleşir. Undo için de aynısı geçerli: blok başına bir undo kaydı yazılır, satır başına değil.

**Logical read nereden geliyor?** Yalnız okuma 13 bin blok okuyor; yazma eklenince 500 bin–960 bin oluyor. Fark, satırın kendisinden çok onun etrafındaki işlerden gelir:

- Her satırda birincil anahtar index'inin (`accrual_date, account_id`) yaprak bloğu güncellenir.
- Her satırda yabancı anahtar için `ACCOUNT` birincil anahtar index'inde arama yapılır.
- Satır satır yöntem her çalıştırmada bu blokları baştan ister. Dizi işleminde aynı blok, bir sonraki satır için elde tutulur.

Bu yüzden satır başına maliyet satır satır yöntemde ~6,4, `FORALL`'da ~3,2 blok çıkıyor. Tek `INSERT-SELECT`'in `FORALL`'dan biraz yüksek çıkmasının (636 bin) planla ilgili nedeni ayrıca incelenmedi.

**Çalıştırma sayısı 6.500 kat farklıyken süre neden yalnız 2,2 kat farklı?**

- Okuma kısmı (~1,2 sn, gün sonu bakiyesinin hesaplanması) üç yöntemde ortak. Yalnız yazma kısmına bakılırsa fark 5,3 kat: 2.500 ms'ye karşı 470 ms.
- PL/SQL derleyicisi `FOR` döngüsündeki okumayı zaten 100'erli gruplar halinde yapıyor (`PLSQL_OPTIMIZE_LEVEL` 2 ve üstü): satır satır yöntem de okurken satırları tek tek almıyor.
- Kod sunucunun içinde çalışıyor, ağ gidiş-dönüşü yok. Context switch'in tanesi mikrosaniyeler düzeyinde.

Uygulama sunucusundan satır satır gönderilen bir yükte her satıra bir de ağ gidiş-dönüşü eklenir. Orada fark katlarca büyür.

**Tek INSERT-SELECT neredeyse aynı hızdayken pakette neden FORALL var?** Hız için değil, işletme için:

- **Kaldığı yerden devam:** Tek ifade ya tamamen biter ya hiç bitmez. Yarıda kesilirse 150 bin satırın hepsi geri alınır ve iş baştan başlar. Parçalı işte en fazla bir parça kaybolur.
- **Sınırlı undo:** Tek büyük işlem bütün undo'yu sonuna kadar tutar. Bu veritabanında undo tavanı 1,5 GB (bkz. [docs/incident_2026-11-28_ora12954.md](../docs/incident_2026-11-28_ora12954.md)). Parçalı işte undo, her COMMIT'te serbest kalır.
- **Parça başına denetim:** Tarifesi bulunamayan bir hesap işi durdurur, hesap sessizce faizsiz kalmaz.
- **İlerleme izleme:** İlerleme başka bir oturumdan izlenebilir (`BATCH_RUN.chunks_done`).
- **Uzun okuma riski yok:** Açık bir cursor üzerinden okurken arada COMMIT yapılmaz (*fetch across commit*). Her parça kendi kısa sorgusunu çalıştırır, böylece ORA-01555 "snapshot too old" riski doğmaz.

## 3. Faiz ödemesi denemesi (dry run)

Gerçek ödeme günü 31 Ocak 2027. Sentetik veride o gün henüz gelmediği için 1–28 Kasım dönemi deneme modunda ödendi: `pay_interest(..., p_commit => FALSE)`. Paket bu modda hiç COMMIT yapmaz. Kontroller aynı işlemin içinden yapıldı, sonda ROLLBACK ile her şey geri alındı.

Betik: [tests/06_interest_payment_trial.sql](../tests/06_interest_payment_trial.sql), çıktı: [results/interest_payment_trial.txt](results/interest_payment_trial.txt).

| | Değer |
|---|---:|
| Ödenen hesap | 150.352 |
| Brüt faiz | 505.223.191,02 TL |
| Stopaj (GL 360) | 75.783.536,74 TL |
| Net (müşteri hesaplarına) | 429.439.654,28 TL |
| Kuruş farkı düzeltmesi | −1,78 TL |
| Ödeme sonrası GL 381 (tahakkuk hesabı) | 0,00 |
| Süre | 15,4 sn |
| Redo / undo | 638 MB / 219 MB |

Her ödeme üç bacaklı tek bir işlemdir: borç GL 381 (brüt) = alacak müşteri hesabı (net) + alacak GL 360 (stopaj). Dört kontrolün dördü de 0 çıktı:

- Dengesiz işlem yok.
- Her hesapta brüt = net + stopaj.
- Müşteri bacağı = iş listesindeki net tutar.
- Hiçbir hesaba iki kez ödeme yapılmadı.

ROLLBACK sonrası GL bakiyeleri, iş listesi, `BATCH_RUN` ve hesap bakiyeleri başlangıç değerlerine döndü.

**Kuruş farkı:** GL'ye her gün o günün toplamı yuvarlanarak yazılıyor (toplam 505.223.189,24). Müşteriye ise dönem toplamı her hesap için ayrı yuvarlanarak ödeniyor (toplam 505.223.191,02). Aradaki 1,78 TL'nin 381 hesabında asılı kalmaması için tek bir düzeltme kaydı atılır.

**Gerçek ödemede:** Tahakkuk gibi parça başına COMMIT edilir. Ödeme iş listesi (`INTEREST_PAYMENT`) tutarları başta bir kez sabitler; `txn_id` boş olan satır ödenmemiş demektir. `txn_ref = 'INT-<dönem>-<hesap>'` benzersiz olduğu için bir hesaba aynı dönem iki kez ödenemez. Denemedeki 219 MB undo tek işlemin toplamıdır; parçalı çalışmada her parça bunun ~1/16'sını tutar.

## 4. Kart takası mutabakatı

Kart şeması (*card network*) bankaya her gün bir takas dosyası (*clearing file*) gönderir: "dün şu kart işlemleri gerçekleşti, şu kadar ödeyeceksin". Banka bu dosyayı kendi kayıtlarıyla karşılaştırır. Farklar operasyon ekibinin iş listesine düşer.

Sentetik veride EFT kaydı yok; mutabakat bu yüzden kart işlemleri üzerinden yapıldı. Son kart günü 2026-10-28, o gün 3.812 işlem var.

Dosyalar:

| Dosya | İçerik |
|---|---|
| [01_schema/09_clearing.sql](../01_schema/09_clearing.sql) | `CLEARING_RUN`, `CLEARING_DIFF`, external table `CARD_CLEARING_EXT` |
| [02_plsql/10_clearing_pkg.sql](../02_plsql/10_clearing_pkg.sql) | `CLEARING_PKG` paketi |
| [tests/07_clearing_demo.sql](../tests/07_clearing_demo.sql) | Demo |
| [00_setup/04_clearing_directory.sql](../00_setup/04_clearing_directory.sql) | Oracle DIRECTORY tanımı (SYS ile) |

Demo çıktısı: [results/clearing_demo.txt](results/clearing_demo.txt).

**Dosya biçimi:** Tek bir başlık satırı (`H;iş günü;sıra no`), detay satırları (`D;network_ref;auth_ref;tarih;tutar;para birimi;işyeri;MCC`) ve tek bir kapanış satırı (`T;satır sayısı;toplam tutar`). Kapanış satırındaki kontrol toplamı (*control total*), dosyanın eksiksiz indiğini gösterir.

**Akış:**

1. `simulate_network_file` o günün CARD işlemlerinden dosyayı yazar (UTL_FILE). Dosyaya bilerek ve deterministik farklar ekler.
2. `reconcile` dosyayı external table ile okur. Dosya adı her gün farklı olduğu için tablo değiştirilmez; adı sorgu sırasında `EXTERNAL MODIFY (LOCATION (...))` ile verilir. Bu söz dizimi 19c'de de çalışır.
3. Önce başlık ve kapanış satırları denetlenir. Tutmazsa dosya REJECTED olur ve fark üretilmez. Yarım inmiş bir dosyayla mutabakat yapmak yüzlerce sahte fark üretirdi.
4. Banka tarafı `value_date = gün` koşuluyla okunur (tek partition). `FULL OUTER JOIN` ile tek sorguda dört fark türü bulunur.
5. Sonuç tek COMMIT'le yazılır. Aynı dosya yeniden işlenirse eski sonuç yenisiyle değişir. Ancak operasyon bir farkı işlemeye başlamışsa yeniden çalıştırma reddedilir; ekibin notları silinmez.

| Fark türü | Örnek neden | Adet | Banka − dosya etkisi (TL) |
|---|---|---:|---:|
| `MISSING_IN_FILE`: bankada var, dosyada yok | Sunulmamış provizyon | 14 | +131.299,01 |
| `AMOUNT_MISMATCH`: tutar farklı | Bahşiş, kur farkı | 8 | −5.032,32 |
| `DUPLICATE_IN_FILE`: dosyada iki kez | Şemanın tekrar gönderimi | 3 | −33.311,09 |
| `MISSING_IN_BANK`: dosyada var, bankada yok | Offline işlem | 8 | −2.346,58 |
| **Toplam** | | **33** | **+90.609,02** |

**Kontroller:**

- **Fark adetleri:** Bulunan farklar, simülasyonun eklediği adetlerle her türde birebir aynı. Paketten bağımsız `MINUS` sorgusu da aynı sonucu verdi.
- **Sayı dengesi:** Eşleşen 3.790 + dosyada olmayan 14 + tutarı farklı 8 = bankadaki 3.812 işlem.
- **Kontrol toplamı:** Banka toplamı − dosya toplamı = 34.827.542,08 − 34.736.933,06 = 90.609,02. Bu, farkların etkilerinin toplamına eşit; aradaki fark 0,00.
- **GL 336:** Kart takas hesabının o günkü alacak toplamı (34.827.542,08), bankanın CARD toplamına eşit.
- **Yeniden çalıştırma:** İkinci `reconcile` aynı sonucu verdi; tabloda yine tek run kaldı.
- **Bozuk dosyalar:** Kapanış satırındaki sayısı 1 fazla olan dosya ORA-20305 ile, başlık tarihi yanlış olan dosya ORA-20304 ile REJECTED oldu. İkisinde de fark satırı yazılmadı.
