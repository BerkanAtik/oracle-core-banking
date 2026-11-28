# Aşama 5: Denetim ve KVKK

Amaç: personelin yalnız işi için gereken veriyi görmesi (en az yetki ilkesi) ve yapılan her değişikliğin sonradan silinemeyen bir iz bırakması.

## Üç katman

Aynı `CUSTOMER` tablosuna üç ayrı soru sorulur; her biri ayrı mekanizmayla çözülür ve katmanlar birbirinden bağımsızdır.

| Katman | Soru | Mekanizma | Dosya |
|---|---|---|---|
| Yetki (privilege) | Hangi tabloya erişir, ne yapabilir? | Roller, `GRANT READ`, kolon düzeyinde `UPDATE` | `02_plsql/06_security_policies.sql` |
| VPD (satır düzeyi güvenlik) | Tablonun hangi satırlarını görür? | `DBMS_RLS` politikası, `BANK_CTX` oturum bilgisi | `02_plsql/06_security_policies.sql` |
| Redaction (maskeleme) | Gördüğü satırda kolon nasıl görünür? | `DBMS_REDACT`, TCKN'de yalnız son 4 hane | `02_plsql/06_security_policies.sql` |

- **Roller:** `TELLER` (gişe), `BRANCH_MANAGER` (şube müdürü), `AUDITOR` (denetçi). Kullanıcıların hangi rolde ve hangi şubede olduğu `STAFF` tablosundadır.
- **Yetki:** gişeye `READ` verilir, `SELECT` değil; böylece `SELECT ... FOR UPDATE` ile satır kilitleyemez. Müdür yalnız `phone`, `email`, `risk_level` kolonlarını güncelleyebilir.
- **VPD:** oturum açılınca logon trigger, `SEC_CTX_PKG` üzerinden kullanıcının rolünü ve şubesini `BANK_CTX` içine yazar. Kullanıcı kendi şubesini değiştiremez, çünkü context'e yalnız bu paket yazabilir. Oracle her sorguya `branch_id = <oturumun şubesi>` koşulunu kendisi ekler.
- **Redaction:** veri diskte açık durur, yalnız sorgu sonucu maskelenir. Kural oturumunda `TELLER` rolü açık olanlara uygulanır.

## Immutable denetim izi

`AUDIT_LOG` bir `IMMUTABLE TABLE`'dır: kim, ne zaman, hangi satır, hangi kolon, eski değer, yeni değer. `UPDATE` hiçbir zaman, `DELETE` ise saklama süresi (en az 16 gün) dolmadan yapılamaz; hata `ORA-05715`. Bu yasak tablonun sahibi `BANKDB` için de geçerlidir.

**Neden `AUTONOMOUS_TRANSACTION` değil?** Denetim satırı değişiklikle aynı transaction'da yazılır. İşlem geri alınırsa (`ROLLBACK`) denetim satırı da geri alınır, yani hiç gerçekleşmemiş bir işin izi kalmaz. Autonomous olsaydı ana işlem geri alınsa bile kayıt kalır, iz gerçeği yansıtmazdı.

**Bakiye neden denetlenmiyor?** `ACCOUNT.BALANCE` değişimi zaten `LEDGER_ENTRY` defterinde var; ikinci kez yazmak her havaleye iki ek insert demek olurdu. Hesap silinirse son bakiye kaydedilir.

Sentetik veri üretimi sırasında `CUSTOMER` ve `ACCOUNT` tetikleyicileri geçici kapatılır (`03_data/01_generate_data.sql`); yoksa 1 milyon satırlık anlamsız denetim kaydı oluşurdu.

## Demo sonuçları (`tests/03_role_demo.sql`)

| Kullanıcı | Rol | Gördüğü müşteri | Şube | TCKN | Diğer |
|---|---|---|---|---|---|
| `teller_0001` | TELLER | 33.219 | 1 | `*******0962` | `UPDATE` ve `audit_log` okuma reddedilir |
| `teller_0002` | TELLER | 33.242 | 1 (başka şube) | `*******9904` | |
| `mgr_0001` | BRANCH_MANAGER | 33.219 | 1 | açık | Kendi şubesinde 1 satır güncelledi, başka şubede 0 satır |
| `auditor_01` | AUDITOR | 1.000.001 | 30 | açık | Denetim kaydında `MGR_0001`'in `PHONE` değişikliğini eski/yeni değerle görür |

Reddedilen işlemler:

| İşlem | Hata |
|---|---|
| Gişe `UPDATE customer` | `ORA-41900` (26ai; 19c'de `ORA-01031`) |
| Denetçi `DELETE FROM audit_log` | `ORA-41900` |
| Gişe `SELECT ... FROM audit_log` | `ORA-00942` (tabloyu görmez, varlığını da öğrenmez) |
| `BANKDB` ile `UPDATE`/`DELETE audit_log` | `ORA-05715` |

## 19c ile 26ai farkları

| Konu | 19c | 26ai (23ai+) |
|---|---|---|
| Redaction politikası kurma | `EXECUTE ON DBMS_REDACT` yeter | Ayrıca `ADMINISTER REDACTION POLICY` sistem yetkisi gerekir |
| Yetki eksikliği hatası | `ORA-01031: insufficient privileges` | `ORA-41900: missing UPDATE privilege on ...`, eksik yetkiyi adıyla söyler |
| Denetçiye okuma yetkisi | Her tabloya ayrı `GRANT READ`; yeni tabloda yeniden çalıştırılır, biri unutulursa açık kalır | `GRANT READ ANY TABLE ON SCHEMA bankdb TO auditor`: sonradan eklenen tablo da kapsanır, yazma `ORA-41900` |

Ana kod 19c yolunu kullanır; şema yetkisi `26ai/02_schema_privileges.sql` içindedir ve şu an veritabanında etkindir. `IMMUTABLE TABLE` 19c'de 19.11'den itibaren kullanılabilir.

## Bilinen sınırlar

- **Redaction güvenlik sınırı değildir.** Yalnız gösterimi maskeler. `WHERE national_id LIKE '%0962'` gibi ad-hoc sorgularla değer sorgu sonucundan çıkarım yoluyla bulunabilir. Gerçek koruma için VPD ve yetki katmanı, hassas kolonda gerekirse şifreleme (TDE) kullanılır. Maskeleme ile şifreleme farklı şeylerdir: maskeleme gösterimi, şifreleme diskteki veriyi korur.
- **VPD şema sahibine uygulanmaz.** `BANKDB` (gece işi, `TRANSFER_PKG`) filtresiz çalışır; havale başka şubedeki hesaba da gidebilmeli. Bu yüzden `BANKDB` şifresi korunmalı ve personel hesapları şema sahibi yapılmamalıdır.
- **Logon trigger hata verirse context boş kalır.** Bu durumda VPD fonksiyonu `1 = 0` döner ve kullanıcı hiç satır görmez. Sistem kapalı tarafta (fail closed) kalır: şüphede hiçbir şey gösterilmez. Tetikleyici hatayı yutar, çünkü yutmasa hiçbir personel oturum açamazdı.
- **Demo şifreleri tek ortam değişkeninden gelir.** Gerçek sistemde her kullanıcı ayrı kimlik doğrulanır (profil, parola politikası, merkezi dizin).
- `NO DROP UNTIL 0 DAYS IDLE` yalnız betik yeniden çalışabilsin diye seçildi; gerçek bankada tablo uzun süre düşürülemez olmalıdır.
