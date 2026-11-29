# =====================================================================
# Aşama 8: hatalı toplu işi geri almak — garantili restore point + FLASHBACK PLUGGABLE DATABASE
# PowerShell'den çalıştırılır (SYSDBA + BANKDB):
#   powershell -File 06_recovery/05_pdb_restore_point_demo.ps1
# Ön koşul: 01_enable_archivelog.sql (ARCHIVELOG + FRA), 02_rman_backup.rman (önce yedek!)
#
# Senaryo: gece işinden önce restore point alınır. Hatalı bir toplu iş tüm
# vadeli hesapların bakiyesini %10 artırır ve COMMIT eder (150 bin satır).
# Flashback Table burada zayıf kalır: hata birden çok tabloya yayılmış
# olabilir ve tablolar arası tutarlılık gerekir. Bunun yerine bütün PDB
# restore point anına geri sarılır. Yedekten geri yüklemeye (saatler)
# göre çok hızlıdır: yalnız değişen blokların eski halleri (flashback
# logları) geri yazılır.
#
# Bedeli: restore point'ten sonraki HER şey geri gider (doğru işlemler de).
# Bu yüzden üretimde yalnız toplu iş / sürüm yükseltme gibi kontrollü
# pencerelerde, kimse çalışmıyorken kullanılır. PDB kapatılıp açılır
# (OPEN RESETLOGS): diğer PDB'ler ve CDB çalışmaya devam eder.
#
# GUARANTEE FLASHBACK DATABASE: FLASHBACK ON olmasa da bu ana dönüş garanti
# edilir; gereken flashback logları FRA'da tutulur. Restore point
# kaldırılmazsa loglar birikir ve FRA dolar: demonun sonunda DROP edilir.
# =====================================================================

$ErrorActionPreference = 'Stop'
$env:NLS_LANG   = 'AMERICAN_AMERICA.AL32UTF8'
$env:ORACLE_SID = 'FREE'
if (-not $env:BANKDB_PASSWORD) { throw 'BANKDB_PASSWORD ortam değişkeni tanımlı değil.' }

$tmp = Join-Path $env:TEMP 'pdb_rp_demo'
New-Item -ItemType Directory -Force $tmp | Out-Null

function Invoke-DemoSql([string]$Connect, [string]$Sql) {
    $f = Join-Path $tmp ('s' + [guid]::NewGuid().ToString('N') + '.sql')
    [IO.File]::WriteAllText($f, "`nSET FEEDBACK OFF PAGESIZE 50 LINESIZE 200 HEADING ON`nCOLUMN toplam FORMAT 999G999G999G990D00`n$Sql`nEXIT", (New-Object Text.UTF8Encoding $false))
    $out = & sqlplus -S -L $Connect "@$f"
    Remove-Item $f
    $out | Where-Object { $_.Trim() -ne '' } | ForEach-Object { "   $_" }
}
function Invoke-BankSql([string]$Sql) {
    Invoke-DemoSql "bankdb/$($env:BANKDB_PASSWORD)@localhost:1521/FREEPDB1" $Sql
}

# Vadeli hesap toplamı ve defterle uyuşmayan hesap sayısı (tests/02_ledger_checks.sql kuralı)
$check = @"
SELECT SUM(balance) AS toplam, COUNT(*) AS hesap FROM account WHERE account_type = 'S';
SELECT COUNT(*) AS defterle_uyusmayan
  FROM account a
 WHERE a.account_type = 'S'
   AND a.balance <> NVL((SELECT SUM(CASE le.dc_flag WHEN 'C' THEN le.amount ELSE -le.amount END)
                           FROM ledger_entry le WHERE le.account_id = a.account_id), 0);
"@

Write-Output '== 1) Başlangıç durumu'
Invoke-BankSql $check

Write-Output '== 2) Garantili restore point (yalnız FREEPDB1)'
Invoke-DemoSql '/ as sysdba' @"
ALTER SESSION SET CONTAINER = FREEPDB1;
CREATE RESTORE POINT before_bad_batch GUARANTEE FLASHBACK DATABASE;
SELECT name, guarantee_flashback_database AS garanti, TO_CHAR(time, 'HH24:MI:SS') AS saat FROM v`$restore_point;
"@

Write-Output '== 3) Hatalı toplu iş: vadeli bakiyeler %10 artırılıp COMMIT ediliyor'
Invoke-BankSql @"
UPDATE account SET balance = ROUND(balance * 1.10, 2) WHERE account_type = 'S';
COMMIT;
$check
"@

Write-Output '== 4) FREEPDB1 restore point anına geri sarılıyor'
$sw = [System.Diagnostics.Stopwatch]::StartNew()
Invoke-DemoSql '/ as sysdba' @"
ALTER PLUGGABLE DATABASE freepdb1 CLOSE IMMEDIATE;
FLASHBACK PLUGGABLE DATABASE freepdb1 TO RESTORE POINT before_bad_batch;
ALTER PLUGGABLE DATABASE freepdb1 OPEN RESETLOGS;
SELECT name, open_mode FROM v`$pdbs WHERE name = 'FREEPDB1';
"@
$sw.Stop()
Write-Output ("   kapatma + geri sarma + açma: {0:N1} sn" -f $sw.Elapsed.TotalSeconds)

Write-Output '== 5) Sonuç: toplam başlangıçtakiyle aynı, defterle uyuşmayan 0 olmalı'
Invoke-BankSql $check

Write-Output '== Temizlik: restore point kaldırılıyor (flashback logları serbest kalsın)'
Invoke-DemoSql '/ as sysdba' @"
ALTER SESSION SET CONTAINER = FREEPDB1;
DROP RESTORE POINT before_bad_batch;
SELECT COUNT(*) AS kalan_restore_point FROM v`$restore_point;
"@
Remove-Item -Recurse -Force $tmp
Write-Output '== Bitti'
