// Opt-in owned Vulkan handles, result errors and lifecycle helpers.
// Explicit close methods release resources; parent objects must outlive their children.
module ergonomic

import antono2.vulkan as vk

// VulkanError preserves the VkResult and the operation which returned it.
// Callers can match it with `if err is ergonomic.VulkanError`.
pub struct VulkanError {
	Error
pub:
	result    vk.Result
	operation string
}

// msg implements IError without losing the original VkResult value.
pub fn (err VulkanError) msg() string {
	return '${err.operation}: ${err.result} (${int(err.result)})'
}

// is_error reports whether a VkResult is a Vulkan failure code. Positive
// statuses such as timeout and incomplete are not failures.
pub fn is_error(result vk.Result) bool {
	return int(result) < 0
}

// check converts only Vulkan failure codes to typed V errors and
// preserves success and positive status codes for the caller to inspect.
pub fn check(result vk.Result, operation string) !vk.Result {
	if is_error(result) {
		return VulkanError{
			result:    result
			operation: operation
		}
	}
	return result
}

// require_success accepts only VK_SUCCESS. It is useful for operations whose
// contract does not expose a meaningful positive status to the caller.
pub fn require_success(result vk.Result, operation string) ! {
	if result != .success {
		return VulkanError{
			result:    result
			operation: operation
		}
	}
}

// OwnedInstance owns a VkInstance. It does not destroy itself implicitly; call
// destroy before its storage goes out of scope.
@[nocopy]
pub struct OwnedInstance {
	api_version u32            = vk.api_version_1_0
	allocator   &HostAllocator = unsafe { nil }
pub mut:
	handle vk.Instance
}

// new_instance initializes Volk and creates an instance with the default allocator.
pub fn new_instance(create_info &vk.InstanceCreateInfo) !&OwnedInstance {
	return new_instance_with_allocator(create_info, unsafe { nil })
}

// new_instance_with_allocator retains the callbacks for matching destruction.
// The callback functions and pUserData must remain valid until destroy().
pub fn new_instance_with_allocator(create_info &vk.InstanceCreateInfo, allocator &vk.AllocationCallbacks) !&OwnedInstance {
	require_success(vk.initialize_loader(), 'volkInitialize')!
	mut handle := vk.Instance(unsafe { nil })
	host_allocator := new_host_allocator(allocator) or { unsafe { nil } }
	require_success(vk.create_instance(create_info, allocator_ptr(host_allocator), &handle),
		'vkCreateInstance')!
	vk.load_instance_commands(handle)
	return &OwnedInstance{
		api_version: if isnil(create_info.pApplicationInfo) {
			vk.api_version_1_0
		} else {
			create_info.pApplicationInfo.apiVersion
		}
		allocator:   host_allocator
		handle:      handle
	}
}

// destroy destroys an instance created by new_instance.

pub fn (mut instance OwnedInstance) destroy() {
	if isnil(instance.handle) {
		return
	}
	vk.destroy_instance(instance.handle, allocator_ptr(instance.allocator))
	instance.handle = vk.Instance(unsafe { nil })
}

// PhysicalDevice pairs a Vulkan handle with its core property snapshot.
pub struct PhysicalDevice {
pub:
	handle     vk.PhysicalDevice
	properties vk.PhysicalDeviceProperties
}

// name returns an owned V string copied from VkPhysicalDeviceProperties.
pub fn (device PhysicalDevice) name() string {
	return unsafe { cstring_to_vstring(&device.properties.deviceName[0]) }
}

// memory_properties returns an owned snapshot of the physical device's core
// memory heaps and types.
pub fn (device PhysicalDevice) memory_properties() vk.PhysicalDeviceMemoryProperties {
	mut properties := vk.PhysicalDeviceMemoryProperties{}
	vk.get_physical_device_memory_properties(device.handle, mut properties)
	return properties
}

// select_memory_type returns the first memory type which is both present in
// allowed_type_bits and contains every required property flag.
pub fn select_memory_type(properties vk.PhysicalDeviceMemoryProperties, allowed_type_bits u32, required_properties vk.MemoryPropertyFlags) ?u32 {
	for index in 0 .. int(properties.memoryTypeCount) {
		allowed := allowed_type_bits & (u32(1) << u32(index)) != 0
		flags := properties.memoryTypes[index].propertyFlags
		if allowed && flags & required_properties == required_properties {
			return u32(index)
		}
	}
	return none
}

// find_memory_type queries the physical device and returns the first memory
// type allowed by a resource's memoryTypeBits which contains every required
// property flag.
pub fn (device PhysicalDevice) find_memory_type(allowed_type_bits u32, required_properties vk.MemoryPropertyFlags) ?u32 {
	return select_memory_type(device.memory_properties(), allowed_type_bits, required_properties)
}

// QueueFamily pairs a queue-family index with its core property snapshot.
pub struct QueueFamily {
pub:
	index      u32
	properties vk.QueueFamilyProperties
}

// supports reports whether this family has at least one queue and includes all
// required queue capability bits.
pub fn (family QueueFamily) supports(required_flags vk.QueueFlags) bool {
	return family.properties.queueCount > 0
		&& family.properties.queueFlags & required_flags == required_flags
}

// select_queue_family returns the first queue family supporting every required
// flag. An empty flag mask selects the first family with an available queue.
pub fn select_queue_family(families []QueueFamily, required_flags vk.QueueFlags) ?QueueFamily {
	for family in families {
		if family.supports(required_flags) {
			return family
		}
	}
	return none
}

// queue_families returns owned snapshots of the physical device's core queue
// family properties.
pub fn (device PhysicalDevice) queue_families() []QueueFamily {
	mut count := u32(0)
	mut no_properties := unsafe { &vk.QueueFamilyProperties(nil) }
	vk.get_physical_device_queue_family_properties(device.handle, &count, mut no_properties)
	if count == 0 {
		return []QueueFamily{}
	}

	mut properties := []vk.QueueFamilyProperties{len: int(count)}
	vk.get_physical_device_queue_family_properties(device.handle, &count, mut properties[0])
	mut families := []QueueFamily{cap: int(count)}
	for index, property in properties[..int(count)] {
		families << QueueFamily{
			index:      u32(index)
			properties: property
		}
	}
	return families
}

// find_queue_family discovers and selects the first family supporting every
// required queue capability bit.
pub fn (device PhysicalDevice) find_queue_family(required_flags vk.QueueFlags) ?QueueFamily {
	return select_queue_family(device.queue_families(), required_flags)
}

// Queue is a borrowed queue handle owned by its parent OwnedDevice.
pub struct Queue {
	device vk.Device
pub:
	handle       vk.Queue
	family_index u32
	index        u32
}

// OwnedDevice owns a logical VkDevice and exposes all requested queues. queue is
// the selected legacy queue or the first queue in a multi-queue request. It
// does not destroy itself implicitly; call destroy before it leaves scope.
@[nocopy]
pub struct OwnedDevice {
	physical_device PhysicalDevice
	allocator       &HostAllocator = unsafe { nil }
pub mut:
	handle vk.Device
pub:
	queue  Queue
	queues []Queue
}

// new_device creates a logical device with one queue at priority 1.0 from the
// selected family, then loads Volk's device-level commands.
//
// queue_family must have been discovered from this PhysicalDevice.
pub fn (physical_device PhysicalDevice) new_device(queue_family QueueFamily) !&OwnedDevice {
	return physical_device.new_device_with_options(DeviceOptions{
		queue_family: queue_family
	})
}

// destroy destroys a logical device created by new_device. All of its queue
// handles become invalid at the same time.

pub fn (mut device OwnedDevice) destroy() {
	if isnil(device.handle) {
		return
	}
	vk.destroy_device(device.handle, allocator_ptr(device.allocator))
	device.handle = vk.Device(unsafe { nil })
}

// OwnedCommandPool owns a VkCommandPool for the requested queue family. Its
// parent OwnedDevice must outlive the pool.
@[nocopy]
pub struct OwnedCommandPool {
	device    vk.Device
	allocator &HostAllocator = unsafe { nil }
pub mut:
	handle vk.CommandPool
pub:
	queue_family_index u32
	flags              vk.CommandPoolCreateFlags
}

// new_command_pool creates a command pool for the OwnedDevice's queue family.
// It uses the device's host allocation callbacks when configured.
pub fn (device &OwnedDevice) new_command_pool(flags vk.CommandPoolCreateFlags) !&OwnedCommandPool {
	return device.new_command_pool_for_queue(device.queue, flags)
}

// new_command_pool_for_queue creates a command pool for one of this OwnedDevice's
// requested queues. Passing a queue borrowed from another device is rejected.
pub fn (device &OwnedDevice) new_command_pool_for_queue(queue Queue, flags vk.CommandPoolCreateFlags) !&OwnedCommandPool {
	if queue.device != device.handle {
		return error('queue does not belong to this device')
	}
	create_info := vk.CommandPoolCreateInfo{
		flags:            flags
		queueFamilyIndex: queue.family_index
	}
	mut handle := vk.CommandPool(unsafe { nil })
	require_success(vk.create_command_pool(device.handle, &create_info,
		allocator_ptr(device.allocator), &handle), 'vkCreateCommandPool')!
	return &OwnedCommandPool{
		device:             device.handle
		allocator:          device.allocator
		handle:             handle
		queue_family_index: queue.family_index
		flags:              flags
	}
}

// reset resets the pool and every command buffer allocated from it.
pub fn (pool &OwnedCommandPool) reset(flags vk.CommandPoolResetFlags) ! {
	require_success(vk.reset_command_pool(pool.device, pool.handle, flags), 'vkResetCommandPool')!
}

// PrimaryCommandBuffer is allocated from one OwnedCommandPool and retains the exact
// device and pool handles required to free it. Its raw handle remains public
// for recording and submission commands.
@[nocopy]
pub struct PrimaryCommandBuffer {
	device       vk.Device
	command_pool vk.CommandPool
pub mut:
	handle vk.CommandBuffer
}

// allocate_primary allocates count primary command buffers from the pool.
pub fn (pool &OwnedCommandPool) allocate_primary(count u32) ![]&PrimaryCommandBuffer {
	if count == 0 {
		return error('command buffer count must be greater than zero')
	}

	allocate_info := vk.CommandBufferAllocateInfo{
		commandPool:        pool.handle
		level:              .primary
		commandBufferCount: count
	}
	mut handles := unsafe { []vk.CommandBuffer{len: int(count)} }
	require_success(vk.allocate_command_buffers(pool.device, &allocate_info, unsafe { &handles[0] }),
		'vkAllocateCommandBuffers')!

	mut buffers := []&PrimaryCommandBuffer{cap: int(count)}
	for handle in handles {
		buffers << &PrimaryCommandBuffer{
			device:       pool.device
			command_pool: pool.handle
			handle:       handle
		}
	}
	return buffers
}

// free returns this command buffer to the pool which allocated it and clears
// its handle. Repeated calls are harmless, but it must not be called after
// destroying the parent pool.
pub fn (mut buffer PrimaryCommandBuffer) free() {
	if isnil(buffer.handle) {
		return
	}
	vk.free_command_buffers(buffer.device, buffer.command_pool, 1, &buffer.handle)
	buffer.handle = vk.CommandBuffer(unsafe { nil })
}

// reset returns this command buffer to its initial state. Its pool must have
// been created with VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT.
pub fn (buffer &PrimaryCommandBuffer) reset(flags vk.CommandBufferResetFlags) ! {
	require_success(vk.reset_command_buffer(buffer.handle, flags), 'vkResetCommandBuffer')!
}

// begin starts recording this primary command buffer. Inheritance information
// is intentionally null because it is only meaningful for secondary buffers.
pub fn (buffer &PrimaryCommandBuffer) begin(flags vk.CommandBufferUsageFlags) ! {
	begin_info := vk.CommandBufferBeginInfo{
		flags:            flags
		pInheritanceInfo: unsafe { nil }
	}
	require_success(vk.begin_command_buffer(buffer.handle, &begin_info), 'vkBeginCommandBuffer')!
}

// end finishes recording this command buffer.
pub fn (buffer &PrimaryCommandBuffer) end() ! {
	require_success(vk.end_command_buffer(buffer.handle), 'vkEndCommandBuffer')!
}

// destroy destroys the command pool and implicitly frees every command buffer
// still allocated from it. Those wrappers must not be used afterwards.

pub fn (mut pool OwnedCommandPool) destroy() {
	if isnil(pool.handle) {
		return
	}
	vk.destroy_command_pool(pool.device, pool.handle, allocator_ptr(pool.allocator))
	pool.handle = vk.CommandPool(unsafe { nil })
}

// OwnedBuffer owns a VkBuffer and its bound VkDeviceMemory allocation. Both
// raw handles remain public for commands and interoperability. Destroy the
// buffer before destroying its parent OwnedDevice.
@[nocopy]
pub struct OwnedBuffer {
	device    vk.Device
	allocator &HostAllocator = unsafe { nil }
pub mut:
	handle vk.Buffer
	memory vk.DeviceMemory
pub:
	size              vk.DeviceSize
	allocation_size   vk.DeviceSize
	memory_type_index u32
	memory_properties vk.MemoryPropertyFlags
}

// new_buffer creates an exclusive-sharing buffer, selects a compatible memory
// type containing every required property, allocates memory and binds it at
// offset zero.
pub fn (device &OwnedDevice) new_buffer(size vk.DeviceSize, usage vk.BufferUsageFlags, required_memory_properties vk.MemoryPropertyFlags) !&OwnedBuffer {
	if size == 0 {
		return error('buffer size must be greater than zero')
	}

	create_info := vk.BufferCreateInfo{
		size:        size
		usage:       usage
		sharingMode: .exclusive
	}
	mut handle := vk.Buffer(unsafe { nil })
	require_success(vk.create_buffer(device.handle, &create_info, allocator_ptr(device.allocator),
		&handle), 'vkCreateBuffer')!

	mut requirements := vk.MemoryRequirements{}
	vk.get_buffer_memory_requirements(device.handle, handle, mut requirements)
	physical_memory := device.physical_device.memory_properties()
	memory_type_index := select_memory_type(physical_memory, requirements.memoryTypeBits,
		required_memory_properties) or {
		vk.destroy_buffer(device.handle, handle, allocator_ptr(device.allocator))
		return error('no compatible memory type for buffer')
	}

	allocate_info := vk.MemoryAllocateInfo{
		allocationSize:  requirements.size
		memoryTypeIndex: memory_type_index
	}
	mut memory := vk.DeviceMemory(unsafe { nil })
	require_success(vk.allocate_memory(device.handle, &allocate_info,
		allocator_ptr(device.allocator), &memory), 'vkAllocateMemory') or {
		vk.destroy_buffer(device.handle, handle, allocator_ptr(device.allocator))
		return err
	}

	require_success(vk.bind_buffer_memory(device.handle, handle, memory, 0), 'vkBindBufferMemory') or {
		vk.destroy_buffer(device.handle, handle, allocator_ptr(device.allocator))
		vk.free_memory(device.handle, memory, allocator_ptr(device.allocator))
		return err
	}

	return &OwnedBuffer{
		device:            device.handle
		allocator:         device.allocator
		handle:            handle
		memory:            memory
		size:              size
		allocation_size:   requirements.size
		memory_type_index: memory_type_index
		memory_properties: physical_memory.memoryTypes[memory_type_index].propertyFlags
	}
}

// destroy first destroys the buffer, then frees its bound memory. Repeated
// calls are harmless while the parent OwnedDevice remains alive.
pub fn (mut buffer OwnedBuffer) destroy() {
	if !isnil(buffer.handle) {
		vk.destroy_buffer(buffer.device, buffer.handle, allocator_ptr(buffer.allocator))
		buffer.handle = vk.Buffer(unsafe { nil })
	}
	if !isnil(buffer.memory) {
		vk.free_memory(buffer.device, buffer.memory, allocator_ptr(buffer.allocator))
		buffer.memory = vk.DeviceMemory(unsafe { nil })
	}
}

// OwnedImage owns a two-dimensional VkImage and its bound VkDeviceMemory.
// The constructors select the sample count. Images have one array layer.
@[nocopy]
pub struct OwnedImage {
	device    vk.Device
	allocator &HostAllocator = unsafe { nil }
pub mut:
	handle vk.Image
	memory vk.DeviceMemory
pub:
	format            vk.Format
	extent            vk.Extent3D
	mip_levels        u32 = 1
	tiling            vk.ImageTiling
	usage             vk.ImageUsageFlags
	allocation_size   vk.DeviceSize
	memory_type_index u32
}

// new_image_2d creates an exclusive-sharing 2D image, chooses memory satisfying
// all required properties, allocates it and binds it at offset zero.
pub fn (device &OwnedDevice) new_image_2d(width u32, height u32, format vk.Format, tiling vk.ImageTiling,
	usage vk.ImageUsageFlags, required_memory_properties vk.MemoryPropertyFlags) !&OwnedImage {
	return device.new_image_2d_mips(width, height, 1, format, tiling, usage,
		required_memory_properties)
}

// new_image_2d_mips creates an image with a complete or partial mip chain.
pub fn (device &OwnedDevice) new_image_2d_mips(width u32, height u32, mip_levels u32,
	format vk.Format, tiling vk.ImageTiling, usage vk.ImageUsageFlags,
	required_memory_properties vk.MemoryPropertyFlags) !&OwnedImage {
	if width == 0 || height == 0 {
		return error('image width and height must be greater than zero')
	}
	if mip_levels == 0 || mip_levels > max_image_mip_levels(width, height) {
		return error('image mip level count exceeds extent')
	}
	if usage == 0 {
		return error('image usage must not be empty')
	}
	extent := vk.Extent3D{
		width:  width
		height: height
		depth:  1
	}
	create_info := vk.ImageCreateInfo{
		imageType:     ._2d
		format:        format
		extent:        extent
		mipLevels:     mip_levels
		arrayLayers:   1
		samples:       ._1
		tiling:        tiling
		usage:         usage
		sharingMode:   .exclusive
		initialLayout: .undefined
	}
	return device.new_owned_image(&create_info, required_memory_properties)
}

fn (device &OwnedDevice) new_owned_image(create_info &vk.ImageCreateInfo,
	required_memory_properties vk.MemoryPropertyFlags) !&OwnedImage {
	mut handle := vk.Image(unsafe { nil })
	require_success(vk.create_image(device.handle, create_info, allocator_ptr(device.allocator),
		&handle), 'vkCreateImage')!

	mut requirements := vk.MemoryRequirements{}
	vk.get_image_memory_requirements(device.handle, handle, mut requirements)
	memory_type_index := device.physical_device.find_memory_type(requirements.memoryTypeBits,
		required_memory_properties) or {
		vk.destroy_image(device.handle, handle, allocator_ptr(device.allocator))
		return error('no compatible memory type for image')
	}
	allocate_info := vk.MemoryAllocateInfo{
		allocationSize:  requirements.size
		memoryTypeIndex: memory_type_index
	}
	mut memory := vk.DeviceMemory(unsafe { nil })
	require_success(vk.allocate_memory(device.handle, &allocate_info,
		allocator_ptr(device.allocator), &memory), 'vkAllocateMemory') or {
		vk.destroy_image(device.handle, handle, allocator_ptr(device.allocator))
		return err
	}
	require_success(vk.bind_image_memory(device.handle, handle, memory, 0), 'vkBindImageMemory') or {
		vk.destroy_image(device.handle, handle, allocator_ptr(device.allocator))
		vk.free_memory(device.handle, memory, allocator_ptr(device.allocator))
		return err
	}

	return &OwnedImage{
		device:            device.handle
		allocator:         device.allocator
		handle:            handle
		memory:            memory
		format:            create_info.format
		extent:            create_info.extent
		mip_levels:        create_info.mipLevels
		tiling:            create_info.tiling
		usage:             create_info.usage
		allocation_size:   requirements.size
		memory_type_index: memory_type_index
	}
}

fn max_image_mip_levels(width u32, height u32) u32 {
	mut largest := if width > height { width } else { height }
	mut levels := u32(0)
	for largest > 0 {
		levels++
		largest >>= 1
	}
	return levels
}

// destroy first destroys the image, then frees its bound memory. Repeated
// calls are harmless while the parent OwnedDevice remains alive.
pub fn (mut image OwnedImage) destroy() {
	if !isnil(image.handle) {
		vk.destroy_image(image.device, image.handle, allocator_ptr(image.allocator))
		image.handle = vk.Image(unsafe { nil })
	}
	if !isnil(image.memory) {
		vk.free_memory(image.device, image.memory, allocator_ptr(image.allocator))
		image.memory = vk.DeviceMemory(unsafe { nil })
	}
}

fn image_subresource_range(aspect_mask vk.ImageAspectFlags, base_mip_level u32, level_count u32) vk.ImageSubresourceRange {
	return vk.ImageSubresourceRange{
		aspectMask:     aspect_mask
		baseMipLevel:   base_mip_level
		levelCount:     level_count
		baseArrayLayer: 0
		layerCount:     1
	}
}

fn image_usage_supports_view(usage vk.ImageUsageFlags) bool {
	compatible_usage := u32(vk.ImageUsageFlagBits.sampled) | u32(vk.ImageUsageFlagBits.storage) | u32(vk.ImageUsageFlagBits.color_attachment) | u32(vk.ImageUsageFlagBits.depth_stencil_attachment) | u32(vk.ImageUsageFlagBits.input_attachment) | u32(vk.ImageUsageFlagBits.transient_attachment) | u32(vk.ImageUsageFlagBits.fragment_shading_rate_attachment) | u32(vk.ImageUsageFlagBits.fragment_density_map_bit_ext) | u32(vk.ImageUsageFlagBits.video_decode_dst) | u32(vk.ImageUsageFlagBits.video_decode_dpb) | u32(vk.ImageUsageFlagBits.video_encode_src) | u32(vk.ImageUsageFlagBits.video_encode_dpb) | u32(vk.ImageUsageFlagBits.sample_weight_bit_qcom) | u32(vk.ImageUsageFlagBits.sample_block_match_bit_qcom) | u32(vk.ImageUsageFlagBits.video_encode_quantization_delta_map) | u32(vk.ImageUsageFlagBits.video_encode_emphasis_map)
	return usage & compatible_usage != 0
}

// OwnedImageView owns a two-dimensional view of one OwnedImage. The view must
// be destroyed before its image and parent OwnedDevice.
@[nocopy]
pub struct OwnedImageView {
	device    vk.Device
	allocator &HostAllocator = unsafe { nil }
pub mut:
	handle vk.ImageView
pub:
	image             vk.Image
	format            vk.Format
	view_type         vk.ImageViewType
	subresource_range vk.ImageSubresourceRange
}

// new_view creates an identity-swizzled 2D view over every mip level.
pub fn (image &OwnedImage) new_view(aspect_mask vk.ImageAspectFlags) !&OwnedImageView {
	return image.new_view_mips(aspect_mask, 0, image.mip_levels)
}

// new_view_mips creates a view over a validated contiguous mip range.
pub fn (image &OwnedImage) new_view_mips(aspect_mask vk.ImageAspectFlags, base_mip_level u32,
	level_count u32) !&OwnedImageView {
	if aspect_mask == 0 {
		return error('image view aspect mask must not be empty')
	}
	if level_count == 0 || base_mip_level >= image.mip_levels
		|| level_count > image.mip_levels - base_mip_level {
		return error('image view mip range exceeds image')
	}
	if !image_usage_supports_view(image.usage) {
		return error('image usage does not support image views')
	}
	subresource_range := image_subresource_range(aspect_mask, base_mip_level, level_count)
	create_info := vk.ImageViewCreateInfo{
		image:            image.handle
		viewType:         ._2d
		format:           image.format
		components:       vk.ComponentMapping{
			r: .identity
			g: .identity
			b: .identity
			a: .identity
		}
		subresourceRange: subresource_range
	}
	mut handle := vk.ImageView(unsafe { nil })
	require_success(vk.create_image_view(image.device, &create_info,
		allocator_ptr(image.allocator), &handle), 'vkCreateImageView')!
	return &OwnedImageView{
		device:            image.device
		allocator:         image.allocator
		handle:            handle
		image:             image.handle
		format:            image.format
		view_type:         ._2d
		subresource_range: subresource_range
	}
}

// destroy releases the view and clears its handle. Repeated calls are harmless
// while the parent OwnedDevice remains alive.
pub fn (mut view OwnedImageView) destroy() {
	if isnil(view.handle) {
		return
	}
	vk.destroy_image_view(view.device, view.handle, allocator_ptr(view.allocator))
	view.handle = vk.ImageView(unsafe { nil })
}

// ImageLayoutTransition describes one synchronization-1 image barrier. Stage
// masks, access masks, layouts, dependency flags and aspects all remain
// explicit. Queue-family ownership transfers are intentionally out of scope.
pub struct ImageLayoutTransition {
pub:
	old_layout       vk.ImageLayout
	new_layout       vk.ImageLayout
	src_stage_mask   vk.PipelineStageFlags
	dst_stage_mask   vk.PipelineStageFlags
	src_access_mask  vk.AccessFlags
	dst_access_mask  vk.AccessFlags
	dependency_flags vk.DependencyFlags
	aspect_mask      vk.ImageAspectFlags
	base_mip_level   u32
	level_count      u32 // zero selects all levels from base_mip_level
}

// image_memory_barrier builds the raw barrier used by transition_image_layout.
// It covers the selected mip levels and the image's single array layer.
pub fn (transition ImageLayoutTransition) image_memory_barrier(image &OwnedImage) vk.ImageMemoryBarrier {
	level_count := if transition.level_count == 0 {
		image.mip_levels - transition.base_mip_level
	} else {
		transition.level_count
	}
	return vk.ImageMemoryBarrier{
		srcAccessMask:       transition.src_access_mask
		dstAccessMask:       transition.dst_access_mask
		oldLayout:           transition.old_layout
		newLayout:           transition.new_layout
		srcQueueFamilyIndex: vk.queue_family_ignored
		dstQueueFamilyIndex: vk.queue_family_ignored
		image:               image.handle
		subresourceRange:    image_subresource_range(transition.aspect_mask,
			transition.base_mip_level, level_count)
	}
}

// transition_image_layout records one vkCmdPipelineBarrier for an OwnedImage.
// The command buffer must be recording. This helper does not track image state
// or perform queue-family ownership transfer.
pub fn (buffer &PrimaryCommandBuffer) transition_image_layout(image &OwnedImage, transition ImageLayoutTransition) ! {
	if transition.aspect_mask == 0 {
		return error('image transition aspect mask must not be empty')
	}
	if transition.base_mip_level >= image.mip_levels || (transition.level_count > 0
		&& transition.level_count > image.mip_levels - transition.base_mip_level) {
		return error('image transition mip range exceeds image')
	}
	barrier := transition.image_memory_barrier(image)
	vk.cmd_pipeline_barrier(buffer.handle, transition.src_stage_mask, transition.dst_stage_mask,
		transition.dependency_flags, 0, unsafe { nil }, 0, unsafe { nil }, 1, &barrier)
}

// OwnedFence owns a VkFence created by one OwnedDevice. Its parent must outlive
// it. The raw handle remains public for queue submission.
@[nocopy]
pub struct OwnedFence {
	device    vk.Device
	allocator &HostAllocator = unsafe { nil }
pub mut:
	handle vk.Fence
}

// new_fence creates a fence, optionally in the signaled state.
pub fn (device &OwnedDevice) new_fence(signaled bool) !&OwnedFence {
	flags := if signaled { u32(vk.FenceCreateFlagBits.signaled) } else { vk.FenceCreateFlags(0) }
	create_info := vk.FenceCreateInfo{
		flags: flags
	}
	mut handle := vk.Fence(unsafe { nil })
	require_success(vk.create_fence(device.handle, &create_info, allocator_ptr(device.allocator),
		&handle), 'vkCreateFence')!
	return &OwnedFence{
		device:    device.handle
		allocator: device.allocator
		handle:    handle
	}
}

// status returns VK_SUCCESS when signaled and VK_NOT_READY otherwise.
pub fn (fence &OwnedFence) status() !vk.Result {
	return check(vk.get_fence_status(fence.device, fence.handle), 'vkGetFenceStatus')
}

// is_signaled reports the current fence state.
pub fn (fence &OwnedFence) is_signaled() !bool {
	return fence.status()! == .success
}

// wait blocks for at most timeout nanoseconds and returns VK_SUCCESS or
// VK_TIMEOUT so callers can distinguish completion from expiration.
pub fn (fence &OwnedFence) wait(timeout u64) !vk.Result {
	return check(vk.wait_for_fences(fence.device, 1, &fence.handle, vk.Bool32(1), timeout),
		'vkWaitForFences')
}

// reset returns the fence to the unsignaled state.
pub fn (fence &OwnedFence) reset() ! {
	require_success(vk.reset_fences(fence.device, 1, &fence.handle), 'vkResetFences')!
}

// destroy releases the fence and clears its handle. Repeated calls are
// harmless, but the parent OwnedDevice must still be alive.
pub fn (mut fence OwnedFence) destroy() {
	if isnil(fence.handle) {
		return
	}
	vk.destroy_fence(fence.device, fence.handle, allocator_ptr(fence.allocator))
	fence.handle = vk.Fence(unsafe { nil })
}

// OwnedSemaphore owns a binary VkSemaphore created by one OwnedDevice. Its raw
// handle remains public for submission and presentation structures.
@[nocopy]
pub struct OwnedSemaphore {
	device    vk.Device
	allocator &HostAllocator = unsafe { nil }
pub mut:
	handle vk.Semaphore
}

// new_semaphore creates a core binary semaphore.
pub fn (device &OwnedDevice) new_semaphore() !&OwnedSemaphore {
	create_info := vk.SemaphoreCreateInfo{}
	mut handle := vk.Semaphore(unsafe { nil })
	require_success(vk.create_semaphore(device.handle, &create_info,
		allocator_ptr(device.allocator), &handle), 'vkCreateSemaphore')!
	return &OwnedSemaphore{
		device:    device.handle
		allocator: device.allocator
		handle:    handle
	}
}

// destroy releases the semaphore and clears its handle. Repeated calls are
// harmless, but the parent OwnedDevice must still be alive.
pub fn (mut semaphore OwnedSemaphore) destroy() {
	if isnil(semaphore.handle) {
		return
	}
	vk.destroy_semaphore(semaphore.device, semaphore.handle, allocator_ptr(semaphore.allocator))
	semaphore.handle = vk.Semaphore(unsafe { nil })
}

// SubmitOptions describes the synchronization attached to one queue
// submission. Each wait semaphore must have a stage mask at the same index.
// An absent fence passes VK_NULL_HANDLE to Vulkan.
pub struct SubmitOptions {
pub:
	wait_semaphores   []vk.Semaphore
	wait_stage_masks  []vk.PipelineStageFlags
	signal_semaphores []vk.Semaphore
	fence             vk.Fence
}

// SubmitHandleOptions describes synchronization using raw Vulkan handles.
// The slices are borrowed only for the duration of submit_handles and are not
// copied, making repeated submissions allocation-free when callers reuse them.
pub struct SubmitHandleOptions {
pub:
	wait_semaphores   []vk.Semaphore
	wait_stage_masks  []vk.PipelineStageFlags
	signal_semaphores []vk.Semaphore
	fence             vk.Fence
}

// submit_handles submits caller-owned raw handle slices without allocating.
// Keep every supplied slice alive until this call returns.
pub fn (queue Queue) submit_handles(command_buffers []vk.CommandBuffer,
	options &SubmitHandleOptions) !vk.Result {
	if command_buffers.len == 0 {
		return error('queue submission requires at least one command buffer')
	}
	if options.wait_semaphores.len != options.wait_stage_masks.len {
		return error('wait semaphore count must match wait stage mask count')
	}

	submit_info := vk.SubmitInfo{
		waitSemaphoreCount:   u32(options.wait_semaphores.len)
		pWaitSemaphores:      options.wait_semaphores.data
		pWaitDstStageMask:    options.wait_stage_masks.data
		commandBufferCount:   u32(command_buffers.len)
		pCommandBuffers:      command_buffers.data
		signalSemaphoreCount: u32(options.signal_semaphores.len)
		pSignalSemaphores:    options.signal_semaphores.data
	}
	return check(vk.queue_submit(queue.handle, 1, &submit_info, options.fence), 'vkQueueSubmit')
}

// submit submits one non-empty batch of primary command buffers. It owns the
// temporary raw-handle arrays for the duration of vkQueueSubmit and preserves
// both typed Vulkan failures and non-negative result statuses.
pub fn (queue Queue) submit(command_buffers []&PrimaryCommandBuffer, options &SubmitOptions) !vk.Result {
	if command_buffers.len == 0 {
		return error('queue submission requires at least one command buffer')
	}
	if options.wait_semaphores.len != options.wait_stage_masks.len {
		return error('wait semaphore count must match wait stage mask count')
	}

	mut command_handles := []vk.CommandBuffer{cap: command_buffers.len}
	for command_buffer in command_buffers {
		command_handles << command_buffer.handle
	}
	submit_info := vk.SubmitInfo{
		waitSemaphoreCount:   u32(options.wait_semaphores.len)
		pWaitSemaphores:      options.wait_semaphores.data
		pWaitDstStageMask:    options.wait_stage_masks.data
		commandBufferCount:   u32(command_handles.len)
		pCommandBuffers:      command_handles.data
		signalSemaphoreCount: u32(options.signal_semaphores.len)
		pSignalSemaphores:    options.signal_semaphores.data
	}
	return check(vk.queue_submit(queue.handle, 1, &submit_info, options.fence), 'vkQueueSubmit')
}

// physical_devices performs Vulkan's count/fill enumeration pattern and
// retries when the available device set changes and VK_INCOMPLETE is returned.
pub fn (instance &OwnedInstance) physical_devices() ![]PhysicalDevice {
	for {
		mut count := u32(0)
		require_success(vk.enumerate_physical_devices(instance.handle, &count, unsafe {
			nil
		}), 'vkEnumeratePhysicalDevices(count)')!
		if count == 0 {
			return []PhysicalDevice{}
		}

		mut handles := unsafe { []vk.PhysicalDevice{len: int(count)} }
		result := vk.enumerate_physical_devices(instance.handle, &count, unsafe { &handles[0] })
		if result == .incomplete {
			continue
		}
		require_success(result, 'vkEnumeratePhysicalDevices(values)')!

		mut devices := []PhysicalDevice{cap: int(count)}
		for index in 0 .. int(count) {
			handle := handles[index]
			mut properties := vk.PhysicalDeviceProperties{}
			vk.get_physical_device_properties(handle, mut properties)
			devices << PhysicalDevice{
				handle:     handle
				properties: properties
			}
		}
		return devices
	}
	return []PhysicalDevice{}
}
