"""
Eşzamanlı havale testi.

Aynı 1000 havaleyi (10 hesap arasında, 20 paralel bağlantıdan) üç sürümle
gönderir ve sonuçları karşılaştırır:

  no_lock    TRANSFER_DEMO_PKG.transfer_no_lock         kilitsiz   -> para kaybolur
  unordered  TRANSFER_DEMO_PKG.transfer_unordered_lock  sırasız    -> deadlock
  safe       TRANSFER_PKG.transfer                      sıralı     -> doğru

Havaleler yalnız test hesapları arasında olduğundan toplam bakiye
değişmemelidir. Doğru sürümde fark 0,00 TL olmalıdır.

Çalıştırma (proje klasöründe):
  .venv\\Scripts\\python.exe tests\\concurrency\\run_transfers.py
  .venv\\Scripts\\python.exe tests\\concurrency\\run_transfers.py --modes safe --transfers 5000

Bağlantı şifresi BANKDB_PASSWORD ortam değişkeninden okunur.
"""

import argparse
import os
import queue
import random
import threading
import time
from datetime import datetime
from decimal import Decimal

import oracledb

oracledb.defaults.fetch_decimals = True   # NUMBER -> Decimal (float değil)

DSN = "localhost:1521/FREEPDB1"
USER = "bankdb"

MODES = {
    "no_lock":   ("NL", "transfer_demo_pkg.transfer_no_lock",        "Kilitsiz"),
    "unordered": ("UL", "transfer_demo_pkg.transfer_unordered_lock", "Sırasız kilit"),
    "safe":      ("SF", "transfer_pkg.transfer",                     "Sıralı kilit (TRANSFER_PKG)"),
}

DEMO_BANK_CODE = "99998"      # üretilen veriden (99999) ayrı
DEMO_OPENING = Decimal("10000.00")
ERR_DEADLOCK = 60
ERR_FUNDS = 20005


def connect():
    return oracledb.connect(user=USER, password=os.environ["BANKDB_PASSWORD"], dsn=DSN)


def tckn(first9: str) -> str:
    d = [int(c) for c in first9]
    d10 = (7 * (d[0] + d[2] + d[4] + d[6] + d[8]) - (d[1] + d[3] + d[5] + d[7])) % 10
    d11 = (sum(d) + d10) % 10
    return f"{first9}{d10}{d11}"


def iban(account_no: int) -> str:
    bban = f"{DEMO_BANK_CODE}0{account_no:016d}"
    check = 98 - int(bban + "292700") % 97     # T=29, R=27, 00
    return f"TR{check:02d}{bban}"


def setup_accounts(conn, count: int) -> list[int]:
    """Test müşterisini ve hesaplarını yoksa açar; her hesaba açılış yatırımı yapar."""
    cur = conn.cursor()
    national_id = tckn("999999990")
    cur.execute("""
        INSERT INTO customer (national_id, first_name, last_name, birth_date, branch_id)
        SELECT :nid, 'Test', 'Eşzamanlılık', DATE '1990-01-01', (SELECT MIN(branch_id) FROM branch)
          FROM dual
         WHERE NOT EXISTS (SELECT 1 FROM customer WHERE national_id = :nid)""", nid=national_id)

    ids = []
    for k in range(1, count + 1):
        cur.execute("""
            INSERT INTO account (iban, customer_id, branch_id, currency_code, account_type)
            SELECT :iban, c.customer_id, c.branch_id, 'TRY', 'C'
              FROM customer c
             WHERE c.national_id = :nid
               AND NOT EXISTS (SELECT 1 FROM account WHERE iban = :iban)""",
                    iban=iban(k), nid=national_id)
        cur.execute("SELECT account_id FROM account WHERE iban = :iban", iban=iban(k))
        account_id = cur.fetchone()[0]
        txn_id = cur.var(int)
        cur.callproc("transfer_pkg.deposit", [f"DEMO-OPEN-{k:02d}", account_id, DEMO_OPENING],
                     keyword_parameters={"p_txn_id": txn_id})   # ikinci çalıştırmada tekrar işlenmez
        ids.append(int(account_id))
    conn.commit()
    return ids


def in_list(ids: list[int]) -> tuple[str, dict]:
    """IN (...) için isimli bağlama değişkenleri: ':b0,:b1,...' ve değerleri"""
    return ",".join(f":b{i}" for i in range(len(ids))), {f"b{i}": v for i, v in enumerate(ids)}


def balances(conn, ids: list[int]) -> tuple[Decimal, Decimal, int]:
    """(ACCOUNT.balance toplamı, defter toplamı, defterle uyuşmayan hesap sayısı)"""
    cur = conn.cursor()
    binds, params = in_list(ids)
    cur.execute(f"""
        SELECT NVL(SUM(a.balance), 0), NVL(SUM(l.bal), 0),
               COUNT(CASE WHEN a.balance <> NVL(l.bal, 0) THEN 1 END)
          FROM account a
          LEFT JOIN (SELECT account_id, SUM(CASE dc_flag WHEN 'C' THEN amount ELSE -amount END) bal
                       FROM ledger_entry
                      WHERE account_id IN ({binds})
                      GROUP BY account_id) l ON l.account_id = a.account_id
         WHERE a.account_id IN ({binds})""", params)
    return cur.fetchone()


def repair_from_ledger(conn, ids: list[int]) -> None:
    """Mutabakat düzeltmesi: bakiyeyi defterden yeniden hesaplar (defter asıl kayıttır)."""
    binds, params = in_list(ids)
    conn.cursor().execute(f"""
        UPDATE account a
           SET balance = (SELECT NVL(SUM(CASE dc_flag WHEN 'C' THEN amount ELSE -amount END), 0)
                            FROM ledger_entry l WHERE l.account_id = a.account_id)
         WHERE a.account_id IN ({binds})""", params)
    conn.commit()


def make_transfers(ids: list[int], count: int, seed: int) -> list[tuple[int, int, Decimal]]:
    rnd = random.Random(seed)
    result = []
    for _ in range(count):
        src, dst = rnd.sample(ids, 2)
        result.append((src, dst, Decimal(rnd.randint(100, 10000)) / 100))   # 1,00 - 100,00 TL
    return result


def run_mode(mode: str, transfers, threads: int, run_id: str) -> dict:
    code, proc, _ = MODES[mode]
    tasks = queue.Queue()
    for i, t in enumerate(transfers):
        tasks.put((i, *t))

    stats = {"ok": 0, "funds": 0, "deadlock": 0, "other": 0, "errors": []}
    lock = threading.Lock()

    def worker():
        conn = connect()
        cur = conn.cursor()
        txn_id = cur.var(int)
        local = {"ok": 0, "funds": 0, "deadlock": 0, "other": 0, "errors": []}
        while True:
            try:
                i, src, dst, amount = tasks.get_nowait()
            except queue.Empty:
                break
            ref = f"DEMO-{code}-{run_id}-{i:04d}"
            try:
                if mode == "safe":
                    cur.callproc(proc, [ref, src, dst, amount], keyword_parameters={"p_txn_id": txn_id})
                else:
                    cur.callproc(proc, [ref, src, dst, amount])
                conn.commit()
                local["ok"] += 1
            except oracledb.DatabaseError as e:
                conn.rollback()
                err = e.args[0].code
                if err == ERR_DEADLOCK:
                    local["deadlock"] += 1
                elif err == ERR_FUNDS:
                    local["funds"] += 1
                else:
                    local["other"] += 1
                    local["errors"].append(str(e.args[0].message).splitlines()[0])
        conn.close()
        with lock:
            for k in ("ok", "funds", "deadlock", "other"):
                stats[k] += local[k]
            stats["errors"].extend(local["errors"])

    started = time.perf_counter()
    pool = [threading.Thread(target=worker) for _ in range(threads)]
    for t in pool:
        t.start()
    for t in pool:
        t.join()
    stats["seconds"] = time.perf_counter() - started
    return stats


def money(x: Decimal) -> str:
    s = f"{x:,.2f}"
    return s.replace(",", "_").replace(".", ",").replace("_", ".")


def main():
    parser = argparse.ArgumentParser(description="Eşzamanlı havale testi")
    parser.add_argument("--modes", nargs="+", choices=list(MODES), default=list(MODES))
    parser.add_argument("--transfers", type=int, default=1000)
    parser.add_argument("--threads", type=int, default=20)
    parser.add_argument("--accounts", type=int, default=50)
    parser.add_argument("--seed", type=int, default=42)
    args = parser.parse_args()

    run_id = datetime.now().strftime("%y%m%d%H%M%S")
    conn = connect()
    ids = setup_accounts(conn, args.accounts)
    transfers = make_transfers(ids, args.transfers, args.seed)
    print(f"{args.transfers} havale, {args.accounts} hesap, {args.threads} paralel bağlantı\n")

    rows = []
    for mode in args.modes:
        before, ledger_before, bad = balances(conn, ids)
        if bad:
            repair_from_ledger(conn, ids)
            before, ledger_before, bad = balances(conn, ids)

        stats = run_mode(mode, transfers, args.threads, run_id)
        after, ledger_after, bad = balances(conn, ids)
        diff = after - before
        rows.append((MODES[mode][2], stats, before, after, diff, bad))

        if bad:
            repair_from_ledger(conn, ids)   # sonraki sürüm temiz başlasın

    header = f"{'Sürüm':<30}{'Başarılı':>9}{'Yetersiz':>9}{'Deadlock':>9}{'Diğer':>7}{'Süre':>8}   {'Toplam bakiye farkı':>20}{'Defterle uyuşmayan':>20}"
    print(header)
    print("-" * len(header))
    for name, s, before, after, diff, bad in rows:
        print(f"{name:<30}{s['ok']:>9}{s['funds']:>9}{s['deadlock']:>9}{s['other']:>7}"
              f"{s['seconds']:>7.1f}s   {money(diff) + ' TL':>20}{str(bad) + ' hesap':>20}")
    print()
    for name, s, *_ in rows:
        for msg in sorted(set(s["errors"]))[:3]:
            print(f"[{name}] {msg}")

    conn.close()


if __name__ == "__main__":
    main()
