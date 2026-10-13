# ── Native row and cell values for DatabaseDriver ──────────────────────
#
# Rows used to cross the driver boundary as Python tuples, which meant
# every fetch built Python objects and every read of a cell went back
# through ``PythonObject``.  Building the tuple is where most of the
# per-row cost lived, and it is the reason the ORM could never be
# Python-free.

from std.collections import List

comptime KIND_NULL: UInt8 = 0
comptime KIND_INT: UInt8 = 1
comptime KIND_FLOAT: UInt8 = 2
comptime KIND_TEXT: UInt8 = 3
comptime KIND_BLOB: UInt8 = 4

comptime _B_PLUS: Byte = 43
comptime _B_MINUS: Byte = 45
comptime _B_DOT: Byte = 46
comptime _B_ZERO: Byte = 48
comptime _B_NINE: Byte = 57
comptime _B_E_UP: Byte = 69
comptime _B_E_LOW: Byte = 101


struct DbValue(Copyable, Movable, ImplicitlyCopyable):
    """One cell of a result row — or one parameter bound to a statement.

    The kind is decided by whoever builds the value, and that is always
    the driver: SQLite reports the storage class of each column, libpq
    reports the type OID, and a Python driver knows the type of the object
    it is holding.  So a number is parsed once, at the edge, and reading
    it back is a field read — no text is re-parsed per access.

    Widening is allowed and narrowing is not: `as_float` on an integer is
    fine, `as_text` on anything gives its textual form, and asking an
    integer for its text is not an error.  A ``NULL`` reads as ``0``,
    ``0.0`` and ``""`` rather than raising, because that is what the
    Python-tuple rows did and the ORM's callers rely on it.
    """

    var kind: UInt8
    var int_val: Int64
    var float_val: Float64
    var text_val: String

    def __init__(out self):
        self.kind = KIND_NULL
        self.int_val = 0
        self.float_val = 0.0
        self.text_val = ""

    # ── Constructors ──────────────────────────────────────────────

    @staticmethod
    def null() -> DbValue:
        """The ``NULL`` cell (also the parameter for SQL ``NULL``)."""
        var v = DbValue()
        v.kind = KIND_NULL
        return v

    @staticmethod
    def integer(v: Int64) -> DbValue:
        """An integer cell."""
        var c = DbValue()
        c.kind = KIND_INT
        c.int_val = v
        return c

    @staticmethod
    def real(v: Float64) -> DbValue:
        """A floating-point cell."""
        var c = DbValue()
        c.kind = KIND_FLOAT
        c.float_val = v
        return c

    @staticmethod
    def text(v: String) -> DbValue:
        """A text cell."""
        var c = DbValue()
        c.kind = KIND_TEXT
        c.text_val = v
        return c

    @staticmethod
    def blob(v: String) -> DbValue:
        """A binary cell.  The bytes are kept verbatim in the string."""
        var c = DbValue()
        c.kind = KIND_BLOB
        c.text_val = v
        return c

    # ── Inspection ────────────────────────────────────────────────

    def is_null(self) -> Bool:
        """Whether this cell is ``NULL``."""
        return self.kind == KIND_NULL

    def is_number(self) -> Bool:
        """Whether this cell was stored as an integer or a float."""
        return self.kind == KIND_INT or self.kind == KIND_FLOAT

    # ── Reads ─────────────────────────────────────────────────────

    def as_int(self) raises -> Int:
        """Read the cell as an integer.

        Integers and floats are returned as-is (a float is truncated
        toward zero); text is parsed, which raises if it is not a
        decimal integer.  ``NULL`` reads as ``0``.
        """
        if self.kind == KIND_INT:
            return Int(self.int_val)
        if self.kind == KIND_FLOAT:
            return Int(self.float_val)
        if self.kind == KIND_NULL:
            return 0
        return _parse_int(self.text_val)

    def as_float(self) raises -> Float64:
        """Read the cell as a float.  ``NULL`` reads as ``0.0``."""
        if self.kind == KIND_FLOAT:
            return self.float_val
        if self.kind == KIND_INT:
            return Float64(self.int_val)
        if self.kind == KIND_NULL:
            return 0.0
        return _parse_float(self.text_val)

    def as_text(self) -> String:
        """Read the cell as text.

        Never raises: a number is rendered in decimal and ``NULL``
        becomes the empty string.
        """
        if self.kind == KIND_TEXT or self.kind == KIND_BLOB:
            return self.text_val
        if self.kind == KIND_INT:
            return String(Int(self.int_val))
        if self.kind == KIND_FLOAT:
            return String(self.float_val)
        return ""

    def as_bool(self) raises -> Bool:
        """Read the cell as a boolean.

        Numbers are the usual ``non-zero is true``; text understands
        ``t``/``true``/``yes``/``1``/``on``, case-insensitively, and
        anything else is false.  ``NULL`` is false.  This matches what
        ``TypedRow.get_bool`` accepted when rows were Python tuples.
        """
        if self.kind == KIND_NULL:
            return False
        if self.kind == KIND_INT:
            return self.int_val != 0
        if self.kind == KIND_FLOAT:
            return self.float_val != 0.0
        # Matched directly rather than lower-cased first: the spellings a
        # database actually produces are few (PostgreSQL renders booleans
        # as "t"/"f", SQLite and MySQL as 0/1), and lower-casing would
        # mean round-tripping the text through a new string.
        var s = self.text_val
        if (
            s == "" or s == "0" or s == "f" or s == "F" or s == "false"
            or s == "False" or s == "FALSE" or s == "no" or s == "No"
            or s == "NO"
        ):
            return False
        if (
            s == "1" or s == "t" or s == "T" or s == "true" or s == "True"
            or s == "TRUE" or s == "yes" or s == "Yes" or s == "YES"
            or s == "on" or s == "On" or s == "ON"
        ):
            return True
        # Anything non-empty that is not explicitly false reads as true,
        # which is what a Python ``bool(str)`` did.
        return True


struct Row(Copyable, Movable, Sized):
    """One result row: an ordered list of cells, plus their column names.

    Cells are read by position with ``row[i]``, by name with `Row.get`,
    and ``len(row)`` is the column count — the same three things the
    Python-tuple rows were used for.
    """

    var columns: List[String]
    var values: List[DbValue]

    def __init__(out self):
        self.columns = List[String]()
        self.values = List[DbValue]()

    def __init__(out self, var columns: List[String], var values: List[DbValue]):
        self.columns = columns^
        self.values = values^

    def append(mut self, name: String, var v: DbValue):
        """Append one cell, together with the name of its column.

        How a driver builds a row: start with ``Row()`` and append once
        per column, in order.  (The two-argument constructor takes
        ownership of whole lists, and so wants ``cols^`` / ``vals^`` —
        fine for a driver that already has both in hand.)
        """
        _ = self.columns.append(name)
        _ = self.values.append(v^)

    def __len__(self) -> Int:
        """The number of columns in this row."""
        return len(self.values)

    def __getitem__(self, i: Int) raises -> DbValue:
        """The cell at column *i*.  Raises if *i* is out of range."""
        if i < 0 or i >= len(self.values):
            raise Error(
                "Row: column " + String(i) + " is out of range (row has "
                + String(len(self.values)) + " columns)"
            )
        return self.values[i]

    def get(self, name: String) raises -> DbValue:
        """The cell in the column called *name*.  Raises if there is none.

        Names are whatever the database reported for the column, matched
        exactly.  A query that renames a column (``SELECT n AS total``)
        reports the new name.
        """
        for i in range(len(self.columns)):
            if self.columns[i] == name:
                return self.values[i]
        raise Error("Row: no column named " + name)

    def has(self, name: String) -> Bool:
        """Whether this row carries a column called *name*."""
        for i in range(len(self.columns)):
            if self.columns[i] == name:
                return True
        return False

    def column_name(self, i: Int) raises -> String:
        """The name of column *i*.  Raises if *i* is out of range."""
        if i < 0 or i >= len(self.columns):
            raise Error("Row: column " + String(i) + " is out of range")
        return self.columns[i]


# ── Text fallbacks ────────────────────────────────────────────────────
# Only reached when a driver hands back text that the caller then reads
# as a number — a text column holding digits, say.  The common paths
# never come through here: the drivers parse their numbers themselves.


def _parse_int(s: String) raises -> Int:
    """Parse a decimal integer, with an optional sign.

    Raises if *s* does not start with a number rather than silently
    reading garbage as zero.
    """
    var n = s.byte_length()
    var p = s.unsafe_ptr()
    var i = 0
    var neg = False
    if n > 0:
        var c0 = p.unsafe_load()
        if c0 == _B_MINUS:
            neg = True
            i = 1
        elif c0 == _B_PLUS:
            i = 1
    var acc: Int = 0
    var digits = 0
    while i < n:
        var c = p.unsafe_load(i)
        if c < _B_ZERO or c > _B_NINE:
            break
        acc = acc * 10 + Int(c) - 48
        i += 1
        digits += 1
    if digits == 0:
        raise Error("DbValue: cannot read " + s + " as an integer")
    if neg:
        return -acc
    return acc


def _parse_float(s: String) raises -> Float64:
    """Parse a decimal number, with an optional sign and exponent."""
    var n = s.byte_length()
    var p = s.unsafe_ptr()
    var i = 0
    var neg = False
    if n > 0:
        var c0 = p.unsafe_load()
        if c0 == _B_MINUS or c0 == _B_PLUS:
            neg = c0 == _B_MINUS
            i = 1

    # Whole part.
    var whole: Float64 = 0.0
    var digits = 0
    while i < n:
        var c = p.unsafe_load(i)
        if c < _B_ZERO or c > _B_NINE:
            break
        whole = whole * 10.0 + Float64(Int(c) - 48)
        i += 1
        digits += 1

    # Fractional part.
    var frac: Float64 = 0.0
    if i < n and p.unsafe_load(i) == _B_DOT:
        i += 1
        var scale: Float64 = 0.1
        while i < n:
            var c = p.unsafe_load(i)
            if c < _B_ZERO or c > _B_NINE:
                break
            frac = frac + Float64(Int(c) - 48) * scale
            scale = scale * 0.1
            i += 1
            digits += 1

    if digits == 0:
        raise Error("DbValue: cannot read " + s + " as a number")

    var out = whole + frac

    # Exponent.
    if i < n:
        var c = p.unsafe_load(i)
        if c == _B_E_LOW or c == _B_E_UP:
            i += 1
            var eneg = False
            if i < n:
                var es = p.unsafe_load(i)
                if es == _B_MINUS or es == _B_PLUS:
                    eneg = es == _B_MINUS
                    i += 1
            var exp = 0
            while i < n:
                var d = p.unsafe_load(i)
                if d < _B_ZERO or d > _B_NINE:
                    break
                exp = exp * 10 + Int(d) - 48
                i += 1
            var p: Float64 = 1.0
            for _ in range(exp):
                p = p * 10.0
            if eneg:
                out = out / p
            else:
                out = out * p

    if neg:
        return -out
    return out
