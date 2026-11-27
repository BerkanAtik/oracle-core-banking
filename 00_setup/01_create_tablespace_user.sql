-- Aşama 0: tablespace, BANKDB kullanıcısı ve yetkiler
-- SYSDBA ile çalıştırılır (yalnız kurulum için):
--   $env:ORACLE_SID='FREE'; sqlplus / as sysdba "@00_setup/01_create_tablespace_user.sql"
-- Şifre ekranda görünmeden sorulur; dosyaya yazılmaz.

WHENEVER SQLERROR EXIT FAILURE
SET VERIFY OFF

-- CDB kökünden proje PDB'sine geç
ALTER SESSION SET CONTAINER = FREEPDB1;

-- Projenin verisi sistem dosyalarından ayrı bir alanda durur.
-- 10G sınırı: Free sürüm 12 GB kullanıcı verisine izin verir.
CREATE TABLESPACE bankdb_data
  DATAFILE 'C:\APP\BERKA\PRODUCT\26AI\ORADATA\FREE\FREEPDB1\BANKDB_DATA01.DBF'
  SIZE 500M
  AUTOEXTEND ON NEXT 256M MAXSIZE 10G;

ACCEPT pw CHAR PROMPT 'BANKDB sifresi: ' HIDE

CREATE USER bankdb IDENTIFIED BY "&pw"
  DEFAULT TABLESPACE bankdb_data
  QUOTA UNLIMITED ON bankdb_data;

UNDEFINE pw

-- En az yetki ilkesi: DBA rolü verilmez, yalnız projede gerekenler
GRANT CREATE SESSION, CREATE TABLE, CREATE SEQUENCE, CREATE VIEW,
      CREATE PROCEDURE, CREATE TRIGGER, CREATE JOB
TO bankdb;

PROMPT Kurulum tamam: BANKDB hazir.
EXIT
