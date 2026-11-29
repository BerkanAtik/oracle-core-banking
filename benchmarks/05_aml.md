# AML: şüpheli işlem tespiti

Oracle 26ai Free (2 CPU, 2 GB RAM), ~1,5M hesap, ~19M defter satırı. Ölçümler 2026-11-29 tarihlidir.

AML (*anti-money laundering*) kara para aklamayı önleme demektir. Banka işlemleri kurallarla tarar; şüpheli bulduğu hareketi uyum ekibine uyarı (*alert*) olarak verir. Ekip inceler: gerçekten şüpheliyse şüpheli işlem bildirimi (Türkiye'de MASAK'a) yapılır, değilse uyarı kapatılır. Burada yalnız tespit tarafı var; bildirim süreci kapsam dışı.

**Eşikler örnektir.** Tutar ve süre sınırları sentetik veride kuralları göstermek için seçildi. Gerçek mevzuat (MASAK) sınırı olduğu iddiasını taşımazlar. Değerler [AML_RULE](../05_aml/01_aml_schema.sql) tablosundadır; kod değişmeden ayarlanabilir.

## Dosyalar

| Dosya | İçerik |
|---|---|
| [05_aml/01_aml_schema.sql](../05_aml/01_aml_schema.sql) | `AML_RULE` (parametreler), `AML_ALERT` (uyarı iş listesi), `AML_SCENARIO` (test cevap anahtarı) |
| [05_aml/02_plant_scenarios.sql](../05_aml/02_plant_scenarios.sql) | Senaryoları bugünün tarihiyle `TRANSFER_PKG` üzerinden yerleştirir |
| [05_aml/03_aml_pkg.sql](../05_aml/03_aml_pkg.sql) | `AML_PKG.run_rules(tarih)`: dört kural |
| [tests/08_aml_demo.sql](../tests/08_aml_demo.sql) | Demo, çıktısı [results/aml_demo.txt](results/aml_demo.txt) |

## Veriye yerleştirilen senaryolar

Geçmiş günler kapalı olduğu için (gün sonu özeti, faiz tahakkuku) hiçbir geçmiş kayıt değiştirilmedi. 37 işlem bugünün tarihiyle, yalnız `TRANSFER_PKG.deposit` ve `transfer` çağrılarıyla yazıldı; böylece defter ve bakiyeler tutarlı kaldı. Sabit `txn_ref` değerleri (`AML-S1A-D1` gibi) sayesinde betik ikinci çalıştırmada yeni işlem açmaz.

Hesaplar deterministik seçilir (`ORA_HASH` ile örneklem, `AML_SCENARIO`'ya kayıt). Yalnız vadesiz, TRY, aktif hesaplar kullanıldı; vadeli hesaplar faiz hesabını etkilerdi. Halka ve yardımcı hesaplar son 12 ayda hiç hareketi olmayan "uyuyan" hesaplardır: uyuyan hesapta ani büyük hareket zaten klasik bir uyarı işaretidir ve bu hesaplar profil kuralına (geçmişi yok) takılmaz. Her hesap tek senaryoda kullanıldı.

| Senaryo | Hesap | Ne yapıldı |
|---|---|---|
| S1 bölünmüş yatırma | 1298291 | 5 yatırma (71.000–74.900), toplam 365.400 |
| | 1002294 | 4 yatırma (68.500–73.000), toplam 280.500 |
| | 622626 (tuzak) | 2 yatırma (74.000 + 73.000), toplam eşiğin üstünde ama yalnız 2 adet |
| S2 döngüsel havale | 985861 > 445318 > 916044 > 1024870 > 985861 | 300.000, 297.000, 294.000, 291.000 |
| | 358072 > 1173586 > 944541 > 358072 | 250.000, 245.000, 240.000 |
| S3 geçiş hesabı | 742977 | 200.000 girer, 6 hesaba 31.000 çıkar (%93) |
| | 542853 | 180.000 girer, 5 hesaba 33.000 çıkar (%91,7) |
| S4 profil dışı | 293340 | 54 çıkış, ortalama 6.438; tek havale 120.000 |
| | 65733 | 57 çıkış, ortalama 4.776; tek havale 90.000 |

Kaynak ve alıcı hesapları dahil toplam 29 hesap [AML_SCENARIO](../05_aml/01_aml_schema.sql)'dadır.

## Kurallar

Parametre sütunu: [AML_RULE](../05_aml/01_aml_schema.sql) başlangıç değerleri.

| Kural | Ne arar | Neden şüpheli | SQL tekniği | Parametreler |
|---|---|---|---|---|
| `STRUCTURING` | Eşiğin hemen altında (eşiğin %90'ı ile eşik arası), 24 saat içinde en az 3 nakit yatırma; toplam eşiği aşıyor | Bildirim eşiğine takılmamak için büyük para parçalanıyor (*structuring, smurfing*) | Analitik pencere: `COUNT/SUM/MIN/FIRST_VALUE OVER (... RANGE BETWEEN INTERVAL PRECEDING AND CURRENT ROW)` | eşik 75.000, bant %90, 24 saat, en az 3 |
| `CIRCULAR` | A'dan B, C üzerinden tekrar A'ya dönen havale zinciri (3–5 adım, 72 saat); her adım öncekinin %80–100'ü | Paranın gerçek bir amacı yok; kaynağı karmaşıklaştırmak için dolaştırılıyor (*layering*) | Recursive `WITH`, yol kontrolü, `NUMTODSINTERVAL` ile pencere | en az 10.000 TL, %80, 3–5 adım |
| `PASS_THROUGH` | Büyük bir havale girer, 24 saat içinde en az 5 farklı hesaba çıkar; çıkışlar girişin en az %90'ı | Hesap para saklamıyor, yalnız aktarıyor (*mule account*) | `MATCH_RECOGNIZE`: `PATTERN (big_in (out \| small_in)*)` | giriş en az 100.000, 5 alıcı, %90 |
| `PROFILE` | Son 12 ayın çıkış ortalamasının 10 katından, ortalama + 5 standart sapmadan ve 50.000 TL'den büyük tek işlem | Müşterinin alışılmış davranışından çok sapıyor | `AVG/STDDEV` ile geçmiş profili; yalnız aday hesaplar için | 10 kat, 5 sigma, 12 ay, en az 12 geçmiş çıkış |

**Teknik notlar (mülakatta anlatılabilir):**

- **`RANGE` ile `ROWS` farkı:** Pencere satır sayısıyla değil zamanla tanımlı ("son 24 saat"). `ROWS` olsaydı "son 5 satır" olurdu, aralarındaki süreye bakılmazdı.
- **Recursive `WITH`:** Zincir zaman sırasındaki ilk havaleden başlar; her adımda alıcının sonraki havalesi eklenir. Ekleme koşulları: önceki havaleden sonra olmak, ilk havaleden en çok 72 saat sonra olmak, tutarın öncekinin %80–100'ü olması, alıcının zincirde daha önce geçmemiş olması. Tek istisna zincirin başladığı hesaptır: halka kapanır ve zincir orada biter. Yol kontrolü (`INSTR`) `CYCLE` yan tümcesine tercih edildi, çünkü `CYCLE` kapanış adımını da döngü sayıp atardı; burada kapanan halkanın kendisi aranan sonuç. Uzunluk sınırı zinciri durdurur. Halka ilk havaleden başladığı için aynı halka bir kez bulunur.
- **`MATCH_RECOGNIZE`:** Satırlar üzerinde düzenli ifade gibi çalışır. `big_in` büyük girişi, `out` çıkışı (büyük girişten en çok 24 saat sonra), `small_in` arada gelen küçük girişleri (örüntüyü bozmasın diye) tanımlar. `ALL ROWS PER MATCH` ve `CLASSIFIER()` ile eşleşen satırlar dönüp aşağıda sayılır: `MATCH_RECOGNIZE` içinde `COUNT(DISTINCT)` kullanılamadığı için farklı alıcı sayısı dış sorguda hesaplanır.
- **Profil kuralında maliyet:** Önce o günkü büyük işlemler bulunur (birkaç satır), geçmiş yalnız bu hesaplar için `(account_id, entry_at)` index'iyle okunur. 19M satırlık defter taranmaz.
- **Zaman eşitliği:** Zaman damgası çözünürlüğü sınırlı; peş peşe yazılan farklı işlemler aynı `entry_at` değerini alabiliyor (senaryo işlemlerinde 12 ortak damga var). Sıralamalar `(entry_at, txn_id)` ikilisiyle yapılır. İlk denemede 3 hesaplık halka bu yüzden bulunamadı: `entry_at > önceki` koşulu eşit zamanlı adımı eledi.

## Uyarı tablosu ve yeniden çalıştırma

Tüm kurallar bulguyu `MERGE` ile `AML_ALERT`'e yazar. İş anahtarı `(kural, iş günü, hesap, alert_key)`; `alert_key` tetikleyen işlemin ya da halkanın ilk havalesinin numarasıdır.

- **Mükerrer yok:** Aynı gün için `run_rules` tekrar çalışırsa uyarı sayısı değişmez.
- **OPEN uyarı tazelenir:** Bu çalıştırmada hâlâ bulunan güncellenir; artık bulunmayan (parametre değişmiş olabilir) silinir.
- **Ekibin işi korunur:** Durumu `OPEN` olmayan (`CLOSED_FALSE_POSITIVE`, `REPORTED`) uyarıya hiçbir yeniden çalıştırma dokunmaz. Bu, `CLEARING_PKG`'deki "operasyonun notları silinmesin" ilkesiyle aynıdır.

Demo 7. adımda bunu sınar: STRUCTURING en az 5, PASS_THROUGH en az 6 alıcı yapıldı. Ekibin `REPORTED` yaptığı 4 yatırmalı uyarı kaldı; `OPEN` olan 5 alıcılı mule uyarısı silindi. Eşikler geri döndü, kurallar yeniden çalıştı: silinen uyarı yeniden üretildi, `REPORTED` olan olduğu gibi kaldı.

## Sonuçlar: senaryo günü (2026-11-29)

| Kural | Yerleştirilen | Yakalanan | Kaçan | Tuzak alarmı | Yanlış pozitif | Çapraz uyarı | Süre (ms) |
|---|---:|---:|---:|---:|---:|---:|---:|
| `STRUCTURING` | 2 | 2 | 0 | 0 (1 tuzak) | 0 | 0 | 5 |
| `CIRCULAR` | 2 | 2 | 0 | | 0 | 0 | 4 |
| `PASS_THROUGH` | 2 | 2 | 0 | | 0 | 0 | 20 |
| `PROFILE` | 2 | 2 | 0 | | 0 | 0 | 4 |
| **Toplam** | **8** | **8** | **0** | **0** | **0** | **0** | **33** |

Yakalama oranı (*recall*) %100. Tuzak hesap (622626: iki yatırma, toplam 147.000) yakalanmadı: toplamı eşiği aşıyor ama kural en az 3 yatırma istiyor. Çapraz uyarı yok: bir senaryonun hesabı başka kurala takılmadı. Süreler yeniden çalıştırmadandır (`MERGE` yalnız eşleşenleri günceller); ilk yazma çalıştırması dört kuralda toplam ~160 ms sürdü.

**Yeniden çalıştırma:** İkinci çalıştırmada AML işlemi 37'de, uyarı 8'de kaldı; yeni işlem ve yeni uyarı yok.

**Defter bütünlüğü:** Senaryolardan sonra [tests/02_ledger_checks.sql](../tests/02_ledger_checks.sql) 4/4 temiz: dengesiz işlem yok, hesap ve iç hesap bakiyeleri defterle uyuşuyor, her para biriminde borç = alacak.

## Sonuçlar: normal günler (senaryosuz)

| Gün | Kural | Aday sayısı | Uyarı |
|---|---|---:|---:|
| 2025-07-01 (en çok eşik altı yatırma olan gün) | `STRUCTURING` | 124 yatırma | 0 |
| 2026-10-15 (havale, kart, fatura yoğun) | `CIRCULAR` | 725 havale | 0 |
| 2026-10-15 | `PASS_THROUGH` | 0 | 0 |
| 2026-10-15 | `PROFILE` | 0 | 0 |

Yanlış pozitif: 8 kural-gün kombinasyonunun hepsinde 0. Dört kural bir günde 0,1–0,35 sn sürdü (2026-10-15: 120 ms; 2025-07-01: 350 ms).

**Bu sonucun sınırı (dürüst okuma):** Sentetik veride doğal tek havale en çok 19.250 TL, kart en çok 19.250 TL. `PASS_THROUGH` (100.000) ve `PROFILE` (50.000) alt sınırları bu yüzden doğal günde 0 aday buluyor; sıfır yanlış pozitif kısmen veriden geliyor, kuralın zekâsından değil. Gerçek bir bankada büyük havale doğal olarak çok olur ve yanlış pozitif asıl sorun olurdu. Sınanabilen iki kural:

- **STRUCTURING:** 2024–2025 boyunca eşik bandına düşen bütün 5.944 nakit yatırma tek sorguyla tarandı (1,3 sn): 24 saatte en çok 1 yatırma yapan hesap var, 3 ve üstü yok. Doğal veride her hesap bir kez yatırma yapıyor.
- **CIRCULAR:** 725 aday havale (en az 10.000 TL) içinde halka yok. Alt sınır bilerek düşük tutuldu ki kural gerçekten çalışsın.

## Karşılaşılan sorun: plan değişimi

`PASS_THROUGH` ilk günlerde hızlıydı (birkaç ms). Demo'yu başka tarihlerle tekrarlayınca bir çalıştırma 2 dakikadan uzun sürdü; oturum "Allocate UGA memory" bekliyordu. `V$SQL`'de aynı sorgunun 6 alt imleci (*child cursor*) vardı; bind değerleri değişince optimizer sorguyu yeniden değerlendirmiş (*reoptimization*) ve alt imleç 2 üç çalıştırmada 165 sn, 46M logical read harcamıştı. Plan, ikinci defter bacağını `LEDGER_ACCOUNT_IX (account_id, entry_at)` üzerinde `INDEX SKIP SCAN` ile okuyordu: hesap sayısı 1,5M olduğundan her ayrı hesap için index dalına bakıyor.

**Çözüm:** İşlem-defter birleşimlerine ipucu (*hint*) eklendi: `LEADING(t l o) USE_NL(l o) INDEX(l ledger_txn_ix) INDEX(o ledger_txn_ix)`; yani `TXN` `value_date` ile taranır, deftere `txn_id` index'iyle girilir. Dört kurala da uygulandı. 7 farklı gün x 4 tekrarla 32 çalıştırmada her sorgu tek alt imleçte kaldı, yeniden değerlendirme olmadı; çalıştırma başına ortalama 24–42 ms (farklı günler dahil).

**Ders:** Partition'lı büyük tabloda tarih aralığı + bind değişkeni, optimizer'ı yanıltabiliyor; planı kararlı tutmak gereken günlük işlerde ipucu ya da SQL plan baseline düşünülmeli.

## Gece işine bağlanması

Kurallar şu an elle çalıştırılıyor: `EXEC aml_pkg.run_rules(DATE '2026-11-29');`. Gerçek bir bankada bu, gece zincirinin ([EOD_BATCH_PKG.run_eod](../02_plsql/08_eod_batch_pkg.sql)) dördüncü adımıdır: faiz tahakkuku, dönem sonu ödeme ve gün kapatmadan sonra, kapanan gün için `run_rules(gün)` çağrılır. Bağlanacak yer `run_eod`'daki gün döngüsüdür; adım idempotent olduğu için kaçırılan günlerde de aynı döngüyle tamamlanır.

Bu projede bağlanmadı. Demo veritabanı sürekli açık durmadığı için gece işinin çalışması sınanamazdı. Ayrıca kurulum sırasında `EOD_BATCH_PKG`, `AML_PKG`'den önce derleniyor; doğrudan çağrı bu sırayı bozardı. Paket kuruluysa çalıştıran dinamik bir çağrı (`EXECUTE IMMEDIATE 'BEGIN aml_pkg.run_rules(:d); END;' USING gün`) bu sorunu çözer.

## Bilinen sınırlar

- **Ardışık günlerde yinelenen örüntü:** Aynı örüntü iki ayrı günde tamamlanırsa (ör. dağıtım geceyi aşarsa) iki ayrı günde iki uyarı çıkabilir; ekip birini kapatır.
- **Aynı halkanın tekrarı:** Aynı hesap dizisini izleyen ayrı havale kümeleri ayrı halka sayılır (anahtar: ilk havale).
- **Yeni gün:** Senaryo işlemleri bugünün tarihiyle yazıldı; EOD işi 00:30'da 2026-11-29'u kapattığında bu hareketler o günün özetine girer. Defter dengeli olduğu için mutabakat bozulmaz.
