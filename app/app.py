"""
Liman Bank — demo internet şubesi

Bu projenin veritabanının üstünde çalışan küçük bir web arayüzü. "Liman Bank"
uydurma bir addır; müşteriler ve hesaplar sentetiktir.

Para transferini uygulama yapmaz: TRANSFER_PKG.transfer çağrılır. Kilit sırası,
bakiye kontrolü, çift taraflı kayıt ve idempotency veritabanında kalır;
arayüz yalnız sonucu gösterir.

Çalıştırma (proje klasöründe):
    .venv\\Scripts\\pip install -r app\\requirements.txt
    .venv\\Scripts\\python.exe app\\app.py
    -> http://127.0.0.1:5000

Bağlantı: BANKDB, şifre BANKDB_PASSWORD ortam değişkeninden (dosyaya yazılmaz).

Demo girişi: müşteri numarası + TCKN'nin son 4 hanesi. Bu yalnız sentetik
veriyle gösterim içindir; gerçek bir bankada müşteri şifresi ayrı, tuzlu
özet (salted hash) olarak tutulur ve TCKN'den türetilmez.
"""

import os
import re
import time
import uuid
from datetime import datetime
from decimal import Decimal

import oracledb
from flask import Flask, jsonify, redirect, render_template, request, session, url_for

# Para float ile taşınmaz: NUMBER kolonları Python'a Decimal olarak gelir
# (varsayılanda float gelir; 0,1 + 0,2 gibi toplamlar kuruş kaydırabilir)
oracledb.defaults.fetch_decimals = True

app = Flask(__name__)
# Oturum çerezi imzası: her başlatmada rastgele (depoda sır yok; yeniden
# başlatınca oturumlar düşer, demo için sorun değil)
app.secret_key = os.urandom(32)
app.config.update(
    SESSION_COOKIE_HTTPONLY=True,     # çereze JavaScript erişemez
    SESSION_COOKIE_SAMESITE="Lax",    # başka siteden gelen POST'a çerez eklenmez
)

BANK_NAME = "Liman Bank"
DSN = os.environ.get("BANKDB_DSN", "localhost:1521/FREEPDB1")
# Hareket geçmişi zengin (maaş, kart, fatura) üç sentetik müşteri
DEMO_CUSTOMERS = (1074, 2884, 2889)
IDLE_SECONDS = 600        # işlem yapılmayan 10 dakikanın sonunda oturum kapanır
PAGE_SIZE = 15            # hesap hareketlerinde bir seferde gösterilen satır

_pool = None


def pool():
    global _pool
    if _pool is None:
        # Veritabanı kapalıysa istek sonsuza kadar beklemesin: bağlantı 3 sn,
        # havuzdan bağlantı alma 5 sn içinde olmazsa hata sayfası açılır
        _pool = oracledb.create_pool(
            user="bankdb", password=os.environ["BANKDB_PASSWORD"], dsn=DSN,
            min=1, max=4, increment=1, tcp_connect_timeout=3,
            getmode=oracledb.POOL_GETMODE_TIMEDWAIT, wait_timeout=5000)
    return _pool


def rows(cur):
    names = [d[0].lower() for d in cur.description]
    return [dict(zip(names, r)) for r in cur.fetchall()]


# ---------------------------------------------------------------
# Biçimlendirme (Türkçe: 1.234,56)
# ---------------------------------------------------------------

@app.template_filter("money")
def money(value):
    s = f"{Decimal(value):,.2f}"
    return s.replace(",", "X").replace(".", ",").replace("X", ".")


@app.template_filter("iban")
def iban_groups(value):
    v = (value or "").strip()
    return " ".join(v[i:i + 4] for i in range(0, len(v), 4))


@app.template_filter("dt")
def dt(value):
    return value.strftime("%d.%m.%Y %H:%M") if value else ""


@app.template_filter("mask")
def mask_name(full_name):
    # Alıcı adı bankalardaki gibi kısmen gizlenir: "Can Öztürk" -> "Ca* Öz****"
    return " ".join(p[:2] + "*" * max(len(p) - 2, 0) for p in (full_name or "").split())


ACCOUNT_TYPES = {"C": "Vadesiz hesap", "S": "Vadeli hesap"}
TXN_TYPES = {
    "DEPOSIT": "Para yatırma", "WITHDRAW": "Para çekme", "TRANSFER": "Havale", "SALARY": "Maaş",
    "CARD": "Kart harcaması", "BILL": "Fatura", "FEE": "Ücret", "INTEREST": "Faiz", "REVERSAL": "İptal",
}
app.jinja_env.globals.update(ACCOUNT_TYPES=ACCOUNT_TYPES, TXN_TYPES=TXN_TYPES,
                             BANK_NAME=BANK_NAME, IDLE_SECONDS=IDLE_SECONDS)


# Tutar yalnız Türkçe yazımla kabul edilir: 1250 / 1250,5 / 1.250,50.
# "12.50" gibi noktalı ondalık reddedilir; yoksa nokta binlik ayracı sayılıp
# 1.250 TL olarak okunurdu.
AMOUNT_RE = re.compile(r"(\d{1,3}(\.\d{3})+|\d+)(,\d{1,2})?")


def parse_amount(text):
    text = (text or "").strip()
    if not AMOUNT_RE.fullmatch(text):
        return None
    amount = Decimal(text.replace(".", "").replace(",", "."))
    return amount if amount > 0 else None


# TRANSFER_PKG hata kodları -> müşteriye gösterilen metin. Paketin kendi
# mesajı (iç hesap no, durum kodu) ekrana çıkmaz; ayrıntı uygulama loguna gider.
ORA_MESSAGES = {
    20001: "Tutar geçersiz.",
    20002: "Hesap bulunamadı.",
    20003: "Hesap işleme kapalı. Lütfen şubenizle görüşün.",
    20004: "Gönderen ve alıcı hesabın para birimi farklı.",
    20005: "Hesabınızın bakiyesi bu tutar için yeterli değil.",
    20006: "Gönderen ve alıcı hesap aynı olamaz.",
    20010: "Bu form daha önce farklı bilgilerle gönderildi. Lütfen formu yeniden doldurun.",
}


def ora_message(exc):
    err = exc.args[0] if exc.args else None
    code = getattr(err, "code", None)
    if code in ORA_MESSAGES:
        return ORA_MESSAGES[code]
    app.logger.error("Havale hatası: %s", exc)
    return "İşleminiz şu an gerçekleştirilemedi. Lütfen daha sonra tekrar deneyin."


# ---------------------------------------------------------------
# Veri erişimi
# ---------------------------------------------------------------

def customer_accounts(cur, customer_id):
    cur.execute("""
        SELECT a.account_id, a.iban, a.account_type, a.currency_code, a.balance, a.status, b.branch_name
          FROM account a JOIN branch b ON b.branch_id = a.branch_id
         WHERE a.customer_id = :c AND a.status <> 'C'
         ORDER BY a.account_type, a.account_id""", c=customer_id)
    return rows(cur)


def can_send(account):
    # Havale yalnız aktif vadesiz hesaptan çıkar (vadeli hesaptan çıkış vadeyi bozar)
    return account["account_type"] == "C" and account["status"] == "A"


def statement(cur, account_id, before=None):
    """Hesap hareketleri, en yeniden geriye, PAGE_SIZE satırlık sayfalar.

    Sayfalama OFFSET ile değil, son gösterilen satırdan devam ederek yapılır
    (keyset): (account_id, entry_at) LOCAL index'inde doğrudan o noktaya
    gidilir, 100. sayfa da 1. sayfa kadar hızlıdır.

    Her satırdan sonraki bakiye analitik SUM ile hesaplanır: güncel bakiyeden,
    o satırdan daha yeni hareketlerin toplamı çıkarılır. Bakiye ve hareketler
    tek SQL'de okunduğu için (Oracle'da sorgu düzeyinde okuma tutarlılığı)
    araya giren bir havale hesabı kaydırmaz.
    """
    older = newer = ""
    binds = {"a": account_id, "n": PAGE_SIZE + 1}
    if before:
        binds.update(bt=before[0], be=before[1])
        older = "AND (le.entry_at < :bt OR (le.entry_at = :bt AND le.entry_id < :be))"
        newer = """- NVL((SELECT SUM(CASE n.dc_flag WHEN 'C' THEN n.amount ELSE -n.amount END)
                          FROM ledger_entry n
                         WHERE n.account_id = a.account_id
                           AND (n.entry_at > :bt OR (n.entry_at = :bt AND n.entry_id >= :be))), 0)"""
    cur.execute(f"""
        WITH acc AS (
            SELECT a.balance {newer} AS start_balance
              FROM account a WHERE a.account_id = :a),
        page AS (
            SELECT le.entry_at, le.entry_id, le.dc_flag, le.amount, t.txn_type, t.description, t.txn_ref
              FROM ledger_entry le JOIN txn t ON t.txn_id = le.txn_id
             WHERE le.account_id = :a {older}
             ORDER BY le.entry_at DESC, le.entry_id DESC
             FETCH FIRST :n ROWS ONLY)
        SELECT p.*,
               acc.start_balance
                 - NVL(SUM(CASE p.dc_flag WHEN 'C' THEN p.amount ELSE -p.amount END)
                       OVER (ORDER BY p.entry_at DESC, p.entry_id DESC
                             ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0) AS balance_after
          FROM page p CROSS JOIN acc
         ORDER BY p.entry_at DESC, p.entry_id DESC""", binds)
    moves = rows(cur)
    more = len(moves) > PAGE_SIZE
    moves = moves[:PAGE_SIZE]
    cursor = None
    if more:
        last = moves[-1]
        cursor = f"{last['entry_at']:%Y%m%d%H%M%S%f}-{last['entry_id']}"
    return moves, cursor


def parse_cursor(text):
    m = re.fullmatch(r"(\d{20})-(\d{1,18})", text or "")
    if not m:
        return None
    return datetime.strptime(m.group(1), "%Y%m%d%H%M%S%f"), int(m.group(2))


def receipt(cur, txn_ref):
    """İşlem başlığı + muhasebe satırları (borç/alacak) + karşı taraf adları."""
    cur.execute("""
        SELECT txn_id, txn_ref, txn_type, amount, currency_code, description, created_at
          FROM txn WHERE txn_ref = :r""", r=txn_ref)
    head = rows(cur)
    if not head:
        return None
    head = head[0]
    cur.execute("""
        SELECT le.entry_id, le.dc_flag, le.amount, le.account_id, a.iban, c.first_name || ' ' || c.last_name AS owner
          FROM ledger_entry le
          LEFT JOIN account a  ON a.account_id = le.account_id
          LEFT JOIN customer c ON c.customer_id = a.customer_id
         WHERE le.txn_id = :t
         ORDER BY le.dc_flag DESC, le.entry_id""", t=head["txn_id"])
    head["lines"] = rows(cur)
    return head


# ---------------------------------------------------------------
# Oturum ve güvenlik başlıkları
# ---------------------------------------------------------------

def logged_in():
    return session.get("customer_id")


@app.before_request
def idle_timeout():
    """İşlem yapılmayan 10 dakikanın sonunda oturum kapanır (bankalardaki gibi).
    Alıcı adı sorgusu (IBAN yazarken) işlem sayılmaz; sayfadaki geri sayım ile
    sunucudaki süre aynı kalır."""
    if request.endpoint in (None, "static") or not logged_in():
        return None
    now = time.time()
    if now - session.get("seen", now) > IDLE_SECONDS:
        session.clear()
        session["notice"] = "Güvenliğiniz için oturumunuz kapatıldı (10 dakika işlem yapılmadı). Lütfen yeniden giriş yapın."
        if request.endpoint == "recipient":
            return jsonify(name=None, expired=True), 401
        return redirect(url_for("login"))
    if request.endpoint != "recipient":
        session["seen"] = now
    return None


@app.after_request
def security_headers(resp):
    if request.endpoint != "static":
        # Çıkıştan sonra "geri" tuşu bakiyeyi önbellekten göstermesin
        resp.headers["Cache-Control"] = "no-store"
    resp.headers["X-Frame-Options"] = "DENY"            # sayfa başka sitenin içinde açılamaz
    resp.headers["X-Content-Type-Options"] = "nosniff"
    resp.headers["Referrer-Policy"] = "same-origin"
    return resp


@app.errorhandler(oracledb.Error)
def database_down(exc):
    app.logger.error("Veritabanı hatası: %s", exc)
    return render_template("error.html"), 503


@app.errorhandler(500)
def server_error(exc):
    return render_template("error.html"), 500


# ---------------------------------------------------------------
# Sayfalar
# ---------------------------------------------------------------

@app.route("/", methods=["GET", "POST"])
def login():
    if logged_in():
        return redirect(url_for("home"))
    error = None
    no = ""
    with pool().acquire() as conn, conn.cursor() as cur:
        if request.method == "POST":
            no = request.form.get("customer_no", "").strip()[:20]
            pin = request.form.get("pin", "").strip()[:10]
            # Önceki başarılı giriş (sayfada "Son giriş" olarak gösterilir);
            # verify_login başarılı girişte bu alanı günceller, o yüzden önce okunur
            previous = None
            # isdigit() "²" gibi karakterleri de rakam sayar, int() onlarda hata verir
            if re.fullmatch(r"[0-9]{1,10}", no):
                cur.execute("SELECT last_login_at FROM customer_login WHERE customer_id = :c", c=int(no))
                r = cur.fetchone()
                previous = r[0] if r else None
            # Şifre kontrolü, yanlış deneme sayacı ve kilit veritabanında (AUTH_PKG);
            # her deneme LOGIN_ATTEMPT'e yazılır, o yüzden sonuç ne olursa olsun COMMIT
            result = cur.callfunc("auth_pkg.verify_login", str, [no, pin, request.remote_addr])
            conn.commit()
            if result == "OK":
                cur.execute("SELECT customer_id, first_name, last_name FROM customer WHERE customer_id = :c",
                            c=int(no))
                found = cur.fetchone()
                session.clear()      # oturum sabitleme (session fixation) önlemi
                session["customer_id"] = int(found[0])
                session["name"] = f"{found[1]} {found[2]}"
                session["last_login"] = dt(previous)
                session["seen"] = time.time()
                return redirect(url_for("home"))
            if result == "LOCKED":
                error = "Art arda 3 kez yanlış şifre girildi. Giriş 15 dakika kapalı."
            else:
                error = "Müşteri numarası ya da şifre hatalı."
        cur.execute(f"""
            SELECT customer_id, first_name || ' ' || last_name AS name, SUBSTR(national_id, -4) AS pin
              FROM customer WHERE customer_id IN ({",".join(str(c) for c in DEMO_CUSTOMERS)})
             ORDER BY customer_id""")
        demo = rows(cur)
    return render_template("login.html", error=error, notice=session.pop("notice", None),
                           demo=demo, customer_no=no)


@app.route("/logout", methods=["POST"])
def logout():
    session.clear()
    session["notice"] = "Güvenli çıkış yaptınız."
    return redirect(url_for("login"))


@app.route("/keepalive", methods=["POST"])
def keepalive():
    """Sayfadaki "Süreyi uzat" düğmesi: idle_timeout süreyi zaten yeniledi."""
    if not logged_in():
        return jsonify(ok=False), 401
    return jsonify(ok=True)


@app.route("/home")
def home():
    if not logged_in():
        return redirect(url_for("login"))
    with pool().acquire() as conn, conn.cursor() as cur:
        accounts = customer_accounts(cur, session["customer_id"])
        selected = request.args.get("account", type=int)
        if selected not in {a["account_id"] for a in accounts}:
            selected = accounts[0]["account_id"] if accounts else None
        before = parse_cursor(request.args.get("before"))
        moves, cursor = statement(cur, selected, before) if selected else ([], None)
        done = None
        ref = request.args.get("ref")
        if ref and ref in session.get("my_refs", []):
            done = receipt(cur, ref)
        # Deneme kolaylığı: diğer demo müşterilerin vadesiz TRY hesapları
        others = [c for c in DEMO_CUSTOMERS if c != session["customer_id"]]
        cur.execute(f"""
            SELECT a.iban, c.first_name || ' ' || c.last_name AS name
              FROM account a JOIN customer c ON c.customer_id = a.customer_id
             WHERE a.customer_id IN ({",".join(str(c) for c in others)})
               AND a.account_type = 'C' AND a.currency_code = 'TRY' AND a.status = 'A'
             ORDER BY a.customer_id""")
        targets = rows(cur)
    # Her form gösteriminde yeni bir işlem referansı (idempotency anahtarı).
    # Aynı referans iki kez gelirse TRANSFER_PKG ikinci işlemi açmaz.
    form_ref = "WEB-" + uuid.uuid4().hex[:24].upper()
    session["issued_refs"] = (session.get("issued_refs", []) + [form_ref])[-20:]
    form = session.pop("form", {})
    senders = [a for a in accounts if can_send(a)]
    return render_template("home.html", accounts=accounts, selected=selected, moves=moves, cursor=cursor,
                           older_page=before is not None, done=done, form_ref=form_ref, targets=targets,
                           senders=senders, repeated=request.args.get("repeated"),
                           error=session.pop("error", None), form=form)


@app.route("/moves")
def more_moves():
    """"Daha eski hareketler" düğmesi (JavaScript): sonraki sayfanın satırları
    listeye eklenir. JavaScript yoksa bağlantı /home?before=... açar."""
    if not logged_in():
        return jsonify(expired=True), 401
    before = parse_cursor(request.args.get("before"))
    account_id = request.args.get("account", type=int)
    with pool().acquire() as conn, conn.cursor() as cur:
        mine = {a["account_id"] for a in customer_accounts(cur, session["customer_id"])}
        if account_id not in mine or not before:
            return jsonify(html="", next=None), 400
        moves, cursor = statement(cur, account_id, before)
    return jsonify(html=render_template("_move_rows.html", moves=moves, done=None),
                   next=cursor)


def _fail(message, back_account, form):
    session["error"] = message
    session["form"] = form
    return redirect(url_for("home", account=back_account))


@app.route("/transfer", methods=["POST"])
def transfer():
    """1. adım: formu denetle, onay ekranına geç (para henüz hareket etmez)."""
    if not logged_in():
        return redirect(url_for("login"))
    f = request.form
    ref = f.get("ref", "")
    from_id = f.get("from_account", type=int)
    # Formda TR sabit, kutuya yalnız 24 rakam yazılır; yapıştırılan "TR..." de kabul
    to_iban = "TR" + re.sub(r"^TR", "", re.sub(r"\s+", "", f.get("to_iban", "")).upper())
    description = (f.get("description", "").strip() or "Havale")[:200]
    form = {"to_iban": f.get("to_iban", ""), "amount": f.get("amount", ""),
            "description": f.get("description", ""), "from_account": from_id}

    # Referans bu oturumda üretilmiş olmalı (başka sayfadan sahte form gönderilemesin)
    if ref not in session.get("issued_refs", []):
        return _fail("Form süresi doldu, lütfen tekrar deneyin.", from_id, form)
    amount = parse_amount(f.get("amount"))
    if amount is None:
        return _fail("Tutarı 1.250,50 biçiminde yazın: kuruş için virgül, binlik için nokta.", from_id, form)
    if not re.fullmatch(r"TR\d{24}", to_iban):
        return _fail("IBAN'ın TR'den sonraki 24 rakamını yazın.", from_id, form)

    with pool().acquire() as conn, conn.cursor() as cur:
        mine = {a["account_id"]: a for a in customer_accounts(cur, session["customer_id"])}
        sender = mine.get(from_id)
        # Gönderen hesap bu müşterinin mi? (yetki uygulamada da denetlenir)
        if not sender or not can_send(sender):
            return _fail("Bu hesaptan havale yapılamaz.", from_id, form)
        cur.execute("""
            SELECT a.account_id, a.currency_code, a.status, c.first_name || ' ' || c.last_name
              FROM account a JOIN customer c ON c.customer_id = a.customer_id
             WHERE a.iban = :i""", i=to_iban)
        target = cur.fetchone()
    if not target:
        return _fail("Bu IBAN'a ait hesap bulunamadı.", from_id, form)
    if target[0] == from_id:
        return _fail(ORA_MESSAGES[20006], from_id, form)
    if target[2] != "A":
        return _fail("Alıcı hesap işleme kapalı.", from_id, form)
    if target[1] != sender["currency_code"]:
        return _fail(ORA_MESSAGES[20004], from_id, form)

    session["pending"] = {
        "ref": ref, "from_id": from_id, "from_iban": sender["iban"], "to_id": int(target[0]),
        "to_iban": to_iban, "to_name": mask_name(target[3]), "amount": str(amount),
        "currency": sender["currency_code"], "description": description, "form": form,
    }
    return redirect(url_for("confirm"))


@app.route("/transfer/confirm", methods=["GET", "POST"])
def confirm():
    """2. adım: müşteri özeti görüp onaylar; havale bu adımda yapılır."""
    if not logged_in():
        return redirect(url_for("login"))
    p = session.get("pending")
    if request.method == "GET":
        if not p:
            return redirect(url_for("home"))
        return render_template("confirm.html", p=p, amount=Decimal(p["amount"]))

    if request.form.get("action") == "cancel":
        session.pop("pending", None)
        if p:
            session["form"] = p["form"]
        return redirect(url_for("home", account=p["from_id"] if p else None))
    if not p or request.form.get("ref") != p["ref"]:
        return redirect(url_for("home"))

    with pool().acquire() as conn, conn.cursor() as cur:
        cur.execute("SELECT COUNT(*) FROM txn WHERE txn_ref = :r", r=p["ref"])
        already = cur.fetchone()[0] > 0
        txn_id = cur.var(int)
        try:
            cur.callproc("transfer_pkg.transfer",
                         [p["ref"], p["from_id"], p["to_id"], Decimal(p["amount"]), "INTERNET",
                          p["description"], txn_id])
            conn.commit()
        except oracledb.DatabaseError as exc:
            conn.rollback()
            session.pop("pending", None)
            return _fail(ora_message(exc), p["from_id"], p["form"])

    # Onay bekleyen işlem silinmez: müşteri "geri" ile onay ekranına dönüp yine
    # onaylarsa aynı referans gider ve veritabanı ikinci havaleyi açmaz
    session["my_refs"] = (session.get("my_refs", []) + [p["ref"]])[-20:]
    return redirect(url_for("home", account=p["from_id"], ref=p["ref"], repeated=1 if already else None))


@app.route("/recipient")
def recipient():
    """IBAN yazılınca alıcı adını (kısmen gizli) gösterir."""
    if not logged_in():
        return jsonify(name=None, expired=True), 401
    iban = re.sub(r"\s+", "", request.args.get("iban", "")).upper()
    if not re.fullmatch(r"TR\d{24}", iban):
        return jsonify(name=None)
    with pool().acquire() as conn, conn.cursor() as cur:
        cur.execute("""
            SELECT c.first_name || ' ' || c.last_name, a.currency_code
              FROM account a JOIN customer c ON c.customer_id = a.customer_id
             WHERE a.iban = :i AND a.status = 'A'""", i=iban)
        r = cur.fetchone()
    return jsonify(name=mask_name(r[0]), currency=r[1]) if r else jsonify(name=None)


if __name__ == "__main__":
    if not os.environ.get("BANKDB_PASSWORD"):
        raise SystemExit("BANKDB_PASSWORD ortam değişkeni tanımlı değil.")
    # Havuz ilk istekte açılır: veritabanı kapalıyken de site açılır ve
    # "hizmet kullanılamıyor" sayfasını gösterir
    app.run(host="127.0.0.1", port=5000, debug=False)
