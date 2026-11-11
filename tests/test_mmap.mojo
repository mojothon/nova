"""``core/mmap`` — the POSIX memory-mapping bindings, previously
compile-only.

The module exists so ``mmap`` has exactly one declaration; its
observable contract is the pointer protocol around the syscall:
MAP_FAILED is ``(void*)-1`` (not null), fresh anonymous pages are
zero-filled, writes survive reads, and ``munmap``/``msync`` report
their failures instead of hiding them (``msync`` on an unmapped
range is how the arenas probe "is this address ours").
"""

from nova.core.mmap import (
    map_anonymous,
    map_failed,
    ptr_at,
    raw_msync,
    raw_munmap,
    MMapBytes,
)
from nova.testing.check import check


comptime _PROT_RW = 3  # PROT_READ | PROT_WRITE
comptime _MAP_PRIVATE_ANON = 34  # MAP_PRIVATE | MAP_ANONYMOUS
comptime _MS_SYNC = 4
comptime _PAGE = 4096


def case_anonymous_pages_are_zero_filled_and_writable() raises:
    var m = map_anonymous(0, _PAGE, _PROT_RW, _MAP_PRIVATE_ANON)
    check(not map_failed(m), "a fresh anonymous page maps successfully")

    var zeroes = True
    for i in range(_PAGE):
        if Int(m.unsafe_offset(i).unsafe_load()) != 0:
            zeroes = False
    check(zeroes, "fresh anonymous memory reads as zero")

    m.unsafe_offset(0).unsafe_write(copy=(UInt8(7)))
    m.unsafe_offset(_PAGE - 1).unsafe_write(copy=(UInt8(9)))
    check(Int(m.unsafe_offset(0).unsafe_load()) == 7, "a byte lands at the start")
    check(
        Int(m.unsafe_offset(_PAGE - 1).unsafe_load()) == 9,
        "a byte lands on the last page byte",
    )

    check(raw_munmap(m, _PAGE) == 0, "unmapping a live region succeeds")


def case_map_failed_is_minus_one_not_null() raises:
    """``MAP_FAILED`` is ``(void*)-1``; a null address is *not* a failure."""
    check(map_failed(ptr_at(-1)), "-1 is the failure sentinel")
    check(not map_failed(ptr_at(0)), "null is a valid (unmapped) address, not a failure")

    var bad = map_anonymous(0, 0, _PROT_RW, _MAP_PRIVATE_ANON)
    check(map_failed(bad), "a zero-length mapping fails with EINVAL")

    var live = map_anonymous(0, _PAGE, _PROT_RW, _MAP_PRIVATE_ANON)
    check(not map_failed(live), "a real mapping is not the sentinel")
    _ = raw_munmap(live, _PAGE)


def case_munmap_reports_errors() raises:
    """``munmap`` is idempotent for a valid range (the kernel treats a
    repeat as a no-op) but reports an unaligned address as -1."""
    var m = map_anonymous(0, _PAGE, _PROT_RW, _MAP_PRIVATE_ANON)
    check(not map_failed(m), "mapping for the double-unmap probe")
    check(raw_munmap(m, _PAGE) == 0, "first unmap succeeds")
    check(raw_munmap(m, _PAGE) == 0, "unmapping a valid range again is a no-op")
    check(
        raw_munmap(ptr_at(2048), _PAGE) == -1,
        "an unaligned address reports -1",
    )


def case_msync_reports_unmapped_range() raises:
    """``msync`` is the arenas' "is this address ours" probe: a live
    range syncs to 0, an unmapped range reports -1 (ENOMEM)."""
    var m = map_anonymous(0, _PAGE, _PROT_RW, _MAP_PRIVATE_ANON)
    var not_failed = not map_failed(m)
    check(not_failed, "mapping for the msync probe")
    m.unsafe_offset(0).unsafe_write(copy=(UInt8(1)))
    check(raw_msync(m, _PAGE, _MS_SYNC) == 0, "syncing a live range returns 0")
    check(raw_munmap(m, _PAGE) == 0, "release the synced region")
    check(
        raw_msync(m, _PAGE, _MS_SYNC) == -1,
        "syncing the unmapped range reports -1",
    )


def case_mappings_are_independent() raises:
    var a = map_anonymous(0, _PAGE, _PROT_RW, _MAP_PRIVATE_ANON)
    var b = map_anonymous(0, _PAGE, _PROT_RW, _MAP_PRIVATE_ANON)
    var both = not map_failed(a) and not map_failed(b)
    check(both, "two mappings at once")
    a.unsafe_offset(0).unsafe_write(copy=(UInt8(11)))
    b.unsafe_offset(0).unsafe_write(copy=(UInt8(22)))
    check(Int(a.unsafe_offset(0).unsafe_load()) == 11, "the first keeps its byte")
    check(Int(b.unsafe_offset(0).unsafe_load()) == 22, "the second keeps its own")
    check(Int(a) != Int(b), "the kernel handed out distinct addresses")
    _ = raw_munmap(a, _PAGE)
    _ = raw_munmap(b, _PAGE)


def main() raises:
    case_anonymous_pages_are_zero_filled_and_writable()
    case_map_failed_is_minus_one_not_null()
    case_munmap_reports_errors()
    case_msync_reports_unmapped_range()
    case_mappings_are_independent()
    print("all mmap cases passed")
