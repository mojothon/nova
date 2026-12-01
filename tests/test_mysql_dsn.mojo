"""Unit tests for ``nova.orm.mysql`` — the DSN parse, offline.

The driver smoke (``test_db_smoke``) needs a real MySQL server and
skips without one; that leaves ``_parse_mysql_url`` — the pure
``user:password@host:port/dbname`` split — with zero witnesses. Every
boundary sits at component position 0: an empty userinfo (``@host``),
an empty host (``user@/db``), an empty username (``:pass@``) and an
empty host before a port (``:3306/db``). A bound flipped at 0 raises
on the empty-component shape or glues two components together.

Line 186 (``last_row_id > 0``) is server-dependent and unreachable
offline; it is whitelisted in the mutation tool, not tested here.
"""

from std.python import PythonObject


from nova.orm.mysql import MySQLDriver, _parse_mysql_url
from nova.testing.check import check


def _get(params: PythonObject, key: String) raises -> String:
    return String(params[PythonObject(key)])


def test_dsn_full_shape() raises:
    var p = _parse_mysql_url("nova:secret@127.0.0.1:13307/nova_db")
    check(_get(p, "host") == "127.0.0.1", "the host splits off")
    check(Int(py=p[PythonObject("port")]) == 13307, "the port splits off")
    check(_get(p, "user") == "nova", "the user splits off")
    check(_get(p, "password") == "secret", "the password splits off")
    check(_get(p, "database") == "nova_db", "the database splits off")
    print("[OK] test_dsn_full_shape")


def test_dsn_defaults_and_omissions() raises:
    # no password, no port
    var p = _parse_mysql_url("nova@127.0.0.1/nova_db")
    check(_get(p, "user") == "nova", "a bare user splits off")
    check(_get(p, "password") == "", "a missing password reads empty")
    check(Int(py=p[PythonObject("port")]) == 3306, "a missing port defaults to 3306")
    # no password but a port
    var q = _parse_mysql_url("nova@127.0.0.1:3307/db")
    check(_get(q, "password") == "", "user@host:port/db has no password")
    check(Int(py=q[PythonObject("port")]) == 3307, "the port still splits")
    print("[OK] test_dsn_defaults_and_omissions")


def test_dsn_empty_components() raises:
    # empty userinfo: the @ sits at position 0
    var a = _parse_mysql_url("@host1/db1")
    check(_get(a, "user") == "", "an empty userinfo reads an empty user")
    check(_get(a, "host") == "host1", "the host after the empty @ splits")
    # empty username: the colon sits at position 0
    var b = _parse_mysql_url(":pw@host2/db2")
    check(_get(b, "user") == "", "an empty username stays empty")
    check(_get(b, "password") == "pw", "the password after the leading colon splits")
    # empty host with a port: the port colon sits at position 0
    var c = _parse_mysql_url("u@:3308/db3")
    check(_get(c, "host") == "", "an empty host stays empty")
    check(Int(py=c[PythonObject("port")]) == 3308, "the port after the empty host splits")
    # empty host without a port
    var d = _parse_mysql_url("u@/db4")
    check(_get(d, "host") == "", "an empty host without a port stays empty")
    check(Int(py=d[PythonObject("port")]) == 3306, "the empty host still gets the default port")
    print("[OK] test_dsn_empty_components")


def test_dsn_rejects() raises:
    var raised = False
    try:
        var _ = _parse_mysql_url("host1/db1")
    except:
        raised = True
    check(raised, "a DSN without @ raises")

    raised = False
    try:
        var _ = _parse_mysql_url("u@host1")
    except:
        raised = True
    check(raised, "a DSN without / raises")
    print("[OK] test_dsn_rejects")


def test_dsn_rejections() raises:
    """A malformed DSN raises with the missing piece named."""
    var err_prefix = ""
    try:
        var _ = MySQLDriver.connect("sqlite:///app.db")
    except e:
        err_prefix = String(e)
    check(
        err_prefix.find("mysql://") != -1,
        "the scheme rejection names the expected prefix: " + err_prefix,
    )

    var err_at = ""
    try:
        var _ = _parse_mysql_url("host-only/db")
    except e:
        err_at = String(e)
    check(
        err_at.find("invalid MySQL URL: missing '@'") != -1,
        "a missing user separator names the piece: " + err_at,
    )

    var err_slash = ""
    try:
        var _ = _parse_mysql_url("user@host-only")
    except e:
        err_slash = String(e)
    check(
        err_slash.find("invalid MySQL URL: missing '/'") != -1,
        "a missing db separator names the piece: " + err_slash,
    )

def main() raises:
    test_dsn_rejections()
    test_dsn_full_shape()
    test_dsn_defaults_and_omissions()
    test_dsn_empty_components()
    test_dsn_rejects()
    print("mysql DSN: all passed")
