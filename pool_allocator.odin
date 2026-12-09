package pool_allocator

import "core:log"

/*
 A simple, compact allocator for managing a fixed-size memory pool.
 (Possibility to handle a growable pool will be added in the future.)

 Definitely not the fastest around, nor the most efficient, but it is simple,
 predictable, and I guess it should handle most normal use cases well.

 Allocation times are mostly something like O(n) in worst case, depending on the number
 (not size) of existing allocations.
 Freeing is usually between O(1) and O(n).

 By itself, the allocator does not use any system calls and does not have any global state.
 Multiple instances of the allocator can be used at the same time, but accesses to one allocator
 are not thread-safe (using one allocator per thread is fine, though).
 */

/*
 Allocator state.

 There are two kinds of free spaces: free blocks and the pool of unstructured free memory.
 For each block (both allocated and free) there is a descriptor structure.
 Both the blocks and the descriptors are allocated from the same pool; blocks from the top end
 (highest addresses), descriptors from the bottom end.

 ```
 +------------------+     <-- pool_top (highest address of the pool plus one)
 | allocated blocks |
 +------------------+     <-- pool_cork (grows down with every allocation)
 |                  |
 |    FREE SPACE    |
 |                  |
 +------------------+     <-- pool_top + descriptor_count * size_of(Descriptor)
 |   descriptors    |
 +------------------+     <-- pool_bottom (lowest address of the pool)
                              (this is what we usually consider "the address of the pool")
 ```

 The pool_cork value marks the bottom (starting) address of the lowest allocated block
 in the pool. The top of the descriptor area is simply descriptor_count*size_of(Descriptor).
 
 When these two values touch, the pool is full and cannot be used for further allocations.
 
 For simpler accounting, we also keep an independent count of free bytes in the pool.
 */
Allocator :: struct {
	descriptors:     uintptr,    // array of descriptors
	descriptor_count: u64,       // number of descriptors
	pool_bottom:     uintptr,    // lowest address in the pool
	pool_top:        uintptr,    // highest address in the pool
	pool_cork:       uintptr,    // the bottom of the pool area already used for blocks

	/*
	 Number of free bytes in total, i.e. free space in the pool (below cork and above
	 the end of descriptor array) plus all freed blocks. Takes into account the space
	 allocated by descriptor descriptors.
	 */
	free:        u64,
}

/*
 Information about an allocated or freed block that was separated
 from the main pool.
 */
Descriptor :: struct {
	/*
	 Address of the block.
	 */
	block_address: uintptr,

	/*
	 Size of the block in bytes; positive if the block is allocated,
	 negative if it is free.
	 */
	block_size:    i64,
}

init_allocator :: proc (allocator: ^Allocator, pool: uintptr, pool_size: u64) {
	allocator.pool_bottom = pool
	allocator.pool_top = pool + uintptr(pool_size)
	allocator.free = pool_size

	// descriptors will be added from the beginning (aka bottom) of the pool
	allocator.descriptors = allocator.pool_bottom
	allocator.descriptor_count = 0

	// blocks will be added from the end (top) of the pool
	allocator.pool_cork = allocator.pool_top
}

/*
 Allocates a block of memory and returns a pointer to the start.

 Returns null if the request cannot be fulfilled (either the pool is full,
 or fragmentation prevents creating a large enough block).
 Calling alloc() with 0 requested bytes is a safe no-op and returns nil
 (which is also safe to pass to a subsequent free()).
 */
alloc :: proc (allocator: ^Allocator, request: u64) -> rawptr {

	// a surprisingly frequent special case
	if request == 0 {
		log.info("alloc() with 0 is a no-op")
		return nil
	}

	// first, try to find an unused block of the same or similar larger size
	// (prefer blocks of the same size)
	result := _allocate_with_existing_descriptors(allocator, request)
	if result != 0 {
		log.info("allocated", request, "B by reusing block", rawptr(result))
		return rawptr(result)
	}

	// adjust the requested size to the nearest higher multiple of 16 bytes;
	// having too small allocations wastes descriptors and worsens fragmentation
	adjusted_request := (request % 16 == 0) ? request : 16*(1 + request/16)
	assert(adjusted_request >= request)

	result = _allocate_from_pool(allocator, uintptr(adjusted_request))
	if result != 0 {
		log.info("allocated", adjusted_request, "B from pool,", allocator.free, "B free")
	}
	return rawptr(result)
}

/*
 Frees a block previously allocated by alloc() with the same allocator.

 Returns true normally, false if an error occurred.
 On error, no change is done to the allocations, and the error is logged.
 Calling free() with nil is a safe no-op.
 */
free :: proc (allocator: ^Allocator, address: rawptr) -> bool {

	if address == nil {
		log.info("free() with nil is a no-op")
		return true
	}

	if uintptr(address) < allocator.pool_bottom || uintptr(address) > allocator.pool_top {
		log.error("address not from this pool:", rawptr(address))
		return false
	}

	// peruse the descriptors to find where this address belongs
	// (start from the end because most churn happens at the end)
	candidate_block_descriptor: ^Descriptor = nil
	for i := allocator.descriptor_count-1; i32(i)>=0; i = i-1 {
		descriptor := _get_descriptor(allocator, i)

		if uintptr(address) == descriptor.block_address {
			if descriptor.block_size < 0 {
				log.error("double free: addr", address, "size", descriptor.block_size)
				return false
			}

			// update free size by block size, but remember that the descriptor descriptor stays
			allocator.free += u64(descriptor.block_size)

			// mark the block as free
			descriptor.block_size = -descriptor.block_size

			log.info("freed block", address, "size", -descriptor.block_size, allocator.free, "B free")

			// if this was the last allocated block, return it into pool and try if more could be returned
			if i == allocator.descriptor_count - 1 {
				for _try_coalesce_last_block(allocator) { /* pass */ }
			}

			return true
		}
	}

	log.error("address does not match any block:", rawptr(address))
	return false
}

/*
 Returns the size, in bytes, of the area used by descriptors.
 */
_get_descriptors_size :: proc (allocator: ^Allocator) -> u64 {
	return allocator.descriptor_count * size_of(Descriptor)
}

/*
 Returns a pointer to the descriptor with given index.
 Entries are numbered starting from 0 monotonically and never shuffled,
 but their array grows and shrinks from the end as needed.
 */
_get_descriptor :: proc (allocator: ^Allocator, index: u64) -> ^Descriptor {
	assert(index < allocator.descriptor_count)
	descriptor := (^Descriptor)(uintptr(allocator.descriptors) + uintptr(index*size_of(Descriptor)))
	return descriptor
}

/*
 Marks the given unused descriptor as in use, which is equivalent to allocating
 the appropriate block. Adjusts free memory count appropriately.
 Returns the address of the block, like alloc() does.
 */
_allocate_with_existing_descriptor :: proc (allocator: ^Allocator, descriptor: ^Descriptor) -> uintptr {
	assert(descriptor.block_size < 0)
	descriptor.block_size = -descriptor.block_size
	allocator.free -= u64(descriptor.block_size)
	return descriptor.block_address
}

/*
 Attempts to allocate the requested amount of memory (can allocate slightly more)
 by reusing freed blocks.
 Returns the address of the newly allocated block, or 0 if not found.
 */
_allocate_with_existing_descriptors :: proc (allocator: ^Allocator, request: u64) -> uintptr {
	assert(request > 0)

	// in attempt to limit fragmentation,
	// we can accept blocks with similar but higher capacity
	acceptable_min_size := request
	acceptable_max_size := max(16, 3*request/2)

	// peruse the descriptors to find a sufficiently large free block
	// (start from the end because newest descriptors have the largest chance to be freed)
	candidate_block_descriptor: ^Descriptor = nil
	for i in 0..<allocator.descriptor_count {
		descriptor := _get_descriptor(allocator, i)
		if descriptor.block_size < 0 &&
			-descriptor.block_size >= i64(acceptable_min_size) &&
			-descriptor.block_size <= i64(acceptable_max_size) {

			// if the block is exactly the requested size, it is an immediate match
			if -descriptor.block_size == i64(request) {
				return _allocate_with_existing_descriptor(allocator, descriptor)
			}

			// if the size does not match exactly but is reasonable, remember it
			candidate_block_descriptor := descriptor
		}
	}

	// we have not found an exact match, what about a sufficient-enough one?
	if candidate_block_descriptor != nil {
		return _allocate_with_existing_descriptor(allocator, candidate_block_descriptor)
	}

	// no suitable descriptor was found
	return 0
}

/*
 Returns the amount of free space (in bytes) in the pool, e.g. free memory
 that is not currently subdivided into blocks.
 */
_get_free_pool_space :: proc (allocator: ^Allocator) -> uintptr {
	return allocator.pool_cork - allocator.pool_bottom - uintptr(_get_descriptors_size(allocator))
}

/*
 Allocates the requested number of bytes from the pool,
 creating a new block and a new descriptor for it
 (needed memory is the size of the block plus size of the descriptor).
 Returns the address of the block, or 0 if there was not enough space.
 */
_allocate_from_pool :: proc (allocator: ^Allocator, request: uintptr) -> uintptr {
	assert(request > 0)

	// we will need memory both for the new block and for its descriptor descriptor
	total_size_needed := request + size_of(Descriptor)

	// fail early if the free space is simply not enough
	if _get_free_pool_space(allocator) < total_size_needed {
		return 0
	}

	// sanity check:
	// if we hit the bottom of the pool by trying to add an allocator descriptor,
	// we have made a mistake in calculating free space somewhere
	assert(uintptr(allocator.descriptors) + uintptr(_get_descriptors_size(allocator)) < allocator.pool_cork)

	// take the requested amount of space from the pool
	address := allocator.pool_cork - request
	allocator.pool_cork -= request

	// add a new descriptor for the newly allocated block
	descriptor := (^Descriptor)(uintptr(allocator.descriptors) + uintptr(_get_descriptors_size(allocator)))
	allocator.descriptor_count += 1
	descriptor.block_address = address
	descriptor.block_size = i64(request)

	// reduce the free space by the size of the new block,
	// and also by the descriptor describing the new block
	allocator.free -= u64(request)
	allocator.free -= size_of(Descriptor)

	return address
}

/*
 Attempts to return the last block in the list, if free, to the pool.
 Returns true on success, false on failure.
 On success, it is useful to call this again to catch all possible coalescences.
 */
_try_coalesce_last_block :: proc (allocator: ^Allocator) -> bool {

	// special case: no memory allocated, no descriptors
	if allocator.descriptor_count == 0 {
		return false
	}

	descriptor := _get_descriptor(allocator, allocator.descriptor_count - 1)
	if descriptor.block_size < 0 {

		// last descriptor should always match the block that is the last,
		// so it should start right at the cork; if not, there is something seriously wrong
		assert(descriptor.block_address == allocator.pool_cork)
		log.info("freed block", rawptr(descriptor.block_address), "size", -descriptor.block_size, "B, returned to pool")

		// move the cork to reflect the freed block;
		// the free counter stays unchanged because the block is already freed
		allocator.pool_cork += uintptr(-descriptor.block_size)

		// clear the descriptor and invalidate it by reducing the array length
		descriptor.block_size = 0
		descriptor.block_address = 0
		allocator.descriptor_count -= 1

		// we have freed the descriptor so add that to the free memory
		allocator.free += size_of(Descriptor)
		return true
	}
	return false
}

log_allocator_stats :: proc (allocator: ^Allocator) {
	log.info("allocator: pool@", rawptr(allocator.pool_bottom),
		allocator.descriptor_count, "descr,",
		allocator.pool_top - allocator.pool_cork, "B alloc'd,",
		allocator.free, "B free"
	)
}

main :: proc() {
	// pass, this is a library
}
