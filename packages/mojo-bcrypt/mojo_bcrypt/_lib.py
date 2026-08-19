"""Load the pre-built mojo-bcrypt shared library."""

from __future__ import annotations

import ctypes
import os

_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
_LIB = os.environ.get("MOJO_BCRYPT_LIB") or os.path.join(
    _ROOT, "libmojo-bcrypt.so"
)

I = ctypes.c_int64
_SIGNATURES = {
    "mbc_kdf": ([I, I, I, I, I, I, I], I),
}

_LIBRARY: ctypes.CDLL | None = None


def lib() -> ctypes.CDLL:
    global _LIBRARY
    if _LIBRARY is None:
        _LIBRARY = ctypes.CDLL(_LIB)
        for name, (argtypes, restype) in _SIGNATURES.items():
            function = getattr(_LIBRARY, name)
            function.argtypes = argtypes
            function.restype = restype
    return _LIBRARY
