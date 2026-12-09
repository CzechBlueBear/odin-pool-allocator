package pool_allocator

import "core:testing"

TESTING_POOL_SIZE :: 65536
TESTING_POOL: [TESTING_POOL_SIZE]u8 = {}

/*
 Test the initialization and simplest possible allocations of 16 byte blocks.
 */
@(test)
test1 :: proc(t: ^testing.T) {
	allocator: Allocator

    init_allocator(&allocator, uintptr(&TESTING_POOL), TESTING_POOL_SIZE)

    testing.expect(t, allocator.free == TESTING_POOL_SIZE)
    testing.expect(t, allocator.descriptor_count == 0)

    // three consecutive allocations
    // they should be nicely ordered in the pool one after another

    first_16 := alloc(&allocator, 16)
    testing.expect_value(t, first_16, rawptr(uintptr(&TESTING_POOL) + TESTING_POOL_SIZE - 16))
    testing.expect_value(t, allocator.free, TESTING_POOL_SIZE - 16 - size_of(Descriptor))

    second_16 := alloc(&allocator, 16)
    testing.expect_value(t, second_16, rawptr(uintptr(&TESTING_POOL) + TESTING_POOL_SIZE - 32))
    testing.expect_value(t, allocator.free, TESTING_POOL_SIZE - 32 - 2*size_of(Descriptor))

    third_16 := alloc(&allocator, 16)
    testing.expect_value(t, third_16, rawptr(uintptr(&TESTING_POOL) + TESTING_POOL_SIZE - 48))
    testing.expect_value(t, allocator.free, TESTING_POOL_SIZE - 48 - 3*size_of(Descriptor))

    // try freeing the middle one
    // free memory should increase by 16 but not more because the block is freed
    // but its descriptor entry still stands

    ok := free(&allocator, second_16)
    testing.expect(t, ok)
    testing.expect_value(t, allocator.free, TESTING_POOL_SIZE - 32 - 3*size_of(Descriptor))

    // next allocation of the same size should be satisfied using the same entry
    // so the free space should return to the same value and the block should have the same address

    second_16_again := alloc(&allocator, 16)
    testing.expect_value(t, second_16_again, second_16)
    testing.expect_value(t, allocator.free, TESTING_POOL_SIZE - 48 - 3*size_of(Descriptor))

    log_allocator_stats(&allocator)

    // deallocate the two last allocations
    // the allocator is (should be) smart enough to be able to return the last allocated block
    // to the pool, remove the appropriate descriptor entry, *and* detect that the previous block
    // also became eligible for returning; so there should be only 1 descriptor entry remaining,
    // and a block of 16 bytes allocated.

    ok = free(&allocator, second_16_again)
    testing.expect(t, ok)
    ok = free(&allocator, third_16)
    testing.expect(t, ok)
    testing.expect_value(t, allocator.free, TESTING_POOL_SIZE - 16 - size_of(Descriptor))

    // free the last item, checking if something stupid does not happen
    ok = free(&allocator, first_16)
    testing.expect(t, ok)
    testing.expect_value(t, allocator.free, TESTING_POOL_SIZE)
    testing.expect_value(t, allocator.descriptor_count, 0)

    log_allocator_stats(&allocator)
}

TESTING_POOL_2: [TESTING_POOL_SIZE]u8 = {}

/*
 Test slightly more complex allocations.
 */
@(test)
test2 :: proc(t: ^testing.T) {
    allocator: Allocator

    init_allocator(&allocator, uintptr(&TESTING_POOL_2), TESTING_POOL_SIZE)

    // request 17 bytes; the allocator should allocate a block of 32 bytes
    // (from the pool) and 1 descriptor for it
    first_block := alloc(&allocator, 17)
    testing.expect(t, first_block != nil)
    testing.expect_value(t, allocator.free, TESTING_POOL_SIZE - 32 - size_of(Descriptor))

    // request 323 bytes; the allocator should allocate a block of 336 bytes
    // (from the pool) and another descriptor from it
    second_block := alloc(&allocator, 323)
    testing.expect(t, second_block != nil)
    testing.expect_value(t, allocator.free, TESTING_POOL_SIZE - 336 - 32 - 2*size_of(Descriptor))

    // a jumbo-sized (relatively) allocation
    third_block := alloc(&allocator, 20000)
    testing.expect(t, second_block != nil)
    testing.expect_value(t, allocator.free, TESTING_POOL_SIZE - 20000 - 336 - 32 - 3*size_of(Descriptor))
    testing.expect_value(t, allocator.descriptor_count, 3)

    log_allocator_stats(&allocator)
}

TESTING_POOL_3: [TESTING_POOL_SIZE]u8 = {}

/*
 Test many small allocations.
 */
@(test)
test3 :: proc(t: ^testing.T) {
    allocator: Allocator

    init_allocator(&allocator, uintptr(&TESTING_POOL_3), TESTING_POOL_SIZE)

    blocks: [256]rawptr
    for i in 0..<len(blocks) {
        blocks[i] = alloc(&allocator, u64(i))
    }

    log_allocator_stats(&allocator)

    for i in 0..<len(blocks) {
        if i & 0x1 == 0 {
            free(&allocator, blocks[i])
        }
    }

    log_allocator_stats(&allocator)
}
