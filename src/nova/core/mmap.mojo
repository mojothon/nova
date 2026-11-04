"""POSIX memory-mapping bindings (``mmap`` / ``munmap`` / ``msync``).

Nova uses ``mmap`` as a *process-level home* for state that Mojo cannot keep
in a global variable — the fixed-address arenas of ``nova.cache.store`` and
``nova.observability.trace.native``, and the graceful-shutdown flag page of
``nova.graceful``.

Why these three bind the libc symbols **here**, instead of each doing it at
its own call site: Mojo keys an ``external_call`` by *symbol name*, so a
second declaration of ``mmap`` with a different signature is not a link-time
surprise but a compile-time error::

    std/ffi/__init__.mojo: error: existing function with conflicting signature
    std/ffi/__init__.mojo: error: failed to legalize operation
        'pop.external_call' that was explicitly marked illegal

It bites only once both declarations land in the same compilation unit, which
is why it survived for a while: a plain unit importing one arena compiled
fine, and only ``app.run()`` (which reaches ``graceful`` *and* the cache)
tripped over it. One declaration here means the callers cannot drift apart.

Return values are pointers, because that is what ``mmap`` returns. Failure is
``MAP_FAILED``, i.e. ``(void*)-1`` — **not** a null pointer and not zero —
so never test a mapping for truthiness; ask :func:`map_failed`.
"""

from std.ffi import c_int, c_size_t, external_call
from std.memory import Pointer


comptime MMapBytes = Pointer[UInt8, MutUntrackedOrigin]
"""Untracked bytes, returned like the addresses it hands out: no lifetime tracking."""


@always_inline
def ptr_at(address: Int) -> MMapBytes:
    """Rebuild a byte pointer from a raw address.

    Args:
        address: The numeric address; ``0`` gives a null pointer.

    Returns:
        A pointer whose integer value is *address*.
    """
    return MMapBytes(unsafe_from_address=address)


@always_inline
def raw_mmap(
    addr: MMapBytes,
    length: c_size_t,
    prot: c_int,
    flags: c_int,
    fd: c_int,
    offset: Int64,
) -> MMapBytes:
    """Call ``mmap(2)`` — the one and only binding of that symbol.

    Args:
        addr: Requested address, or null to let the kernel choose. Combined
            with ``MAP_FIXED_NOREPLACE`` it must be page-aligned.
        length: Region size in bytes.
        prot: Protection bitmask (the ``PROT_*`` values).
        flags: Mapping behaviour bitmask (the ``MAP_*`` values).
        fd: Backing file descriptor, or ``-1`` for anonymous memory.
        offset: Byte offset into the backing file.

    Returns:
        The mapped address, or ``MAP_FAILED`` — check :func:`map_failed`.
    """
    return external_call["mmap", MMapBytes](
        addr, length, prot, flags, fd, offset
    )


@always_inline
def map_anonymous(addr: Int, length: Int, prot: Int, flags: Int) -> MMapBytes:
    """Map fresh anonymous memory, optionally at a fixed address.

    Nova's arenas want zero-filled private memory at an address chosen at
    compile time, which is exactly this: ``fd = -1``, ``offset = 0``.

    Args:
        addr: Requested address (may be the explicit fixed one), or ``0``.
        length: Region size in bytes.
        prot: Protection bitmask.
        flags: Mapping behaviour bitmask.

    Returns:
        The mapped address, or ``MAP_FAILED`` — check :func:`map_failed`.
    """
    return raw_mmap(
        ptr_at(addr),
        c_size_t(length),
        c_int(prot),
        c_int(flags),
        c_int(-1),
        Int64(0),
    )


@always_inline
def map_failed(mapping: MMapBytes) -> Bool:
    """Tell whether a mapping returned by ``mmap`` is actually a failure.

    ``mmap`` signals failure by returning ``MAP_FAILED`` — ``(void*)-1`` — so
    both "it worked" and "here is your address" share one return type, and a
    null check would say yes to a mapping that does not exist.

    Args:
        mapping: What :func:`raw_mmap` or :func:`map_anonymous` returned.

    Returns:
        True if the mapping failed.
    """
    return Int(mapping) == -1


@always_inline
def raw_munmap(addr: MMapBytes, length: c_size_t) -> c_int:
    """Call ``munmap(2)`` — the one and only binding of that symbol.

    Args:
        addr: The base address returned by ``mmap``.
        length: The mapped size it was created with.

    Returns:
        ``0`` on success, ``-1`` on failure.
    """
    return external_call["munmap", c_int](addr, length)


@always_inline
def raw_msync(addr: MMapBytes, length: c_size_t, flags: c_int) -> c_int:
    """Call ``msync(2)`` — the one and only binding of that symbol.

    Worth keeping around for one reason besides flushing: it reports an
    *unmapped* range as ``ENOMEM`` instead of faulting, which is how the
    arenas tell "the address is not ours" from a plain load.

    Args:
        addr: The base address returned by ``mmap``.
        length: The range to synchronise.
        flags: ``MS_ASYNC`` or ``MS_SYNC``.

    Returns:
        ``0`` on success, ``-1`` on failure.
    """
    return external_call["msync", c_int](addr, length, flags)
