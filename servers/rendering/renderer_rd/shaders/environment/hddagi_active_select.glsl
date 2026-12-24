#[compute]

#version 450

#VERSION_DEFINES

#define REGION_SIZE 8
#define MAX_CASCADES 8
#define ACTIVE_PROBE_CAPACITY 16384
#define ACTIVE_SLOT_RETENTION_FRAMES 8u

#define ACTIVE_SLOT_VALID 1u
#define ACTIVE_SLOT_INITIALIZED 2u
#define ACTIVE_SLOT_LOCKED 4u

layout(local_size_x = 64, local_size_y = 1, local_size_z = 1) in;

layout(set = 0, binding = 1, std430) restrict buffer ActiveSelectFlags {
	uint data[];
}
active_select_flags;

layout(set = 0, binding = 2, std140) uniform ActiveSelectCamera {
	vec4 planes[6];
	vec4 points[8];
}
active_select_camera;

layout(set = 0, binding = 3, std430) restrict buffer ActiveSelectKeys {
	uvec4 data[];
}
active_select_keys;

layout(set = 0, binding = 4, std430) restrict buffer ActiveSelectStates {
	uvec4 data[];
}
active_select_states;

layout(set = 0, binding = 5, std430) restrict buffer ActiveSelectCandidates {
	uint data[];
}
active_select_candidates;

layout(set = 0, binding = 6, std430) restrict buffer ActiveSelectCandidateCount {
	uint value;
}
active_select_candidate_count;

layout(set = 0, binding = 7, std430) restrict buffer ActiveSelectNewCandidates {
	uint data[];
}
active_select_new_candidates;

layout(set = 0, binding = 8, std430) restrict buffer ActiveSelectNewCount {
	uint value;
}
active_select_new_count;

layout(set = 0, binding = 9, std430) restrict buffer ActiveSelectSlotMap {
	uint data[];
}
active_select_slot_map;

layout(set = 0, binding = 10, std430) restrict buffer ActiveSelectPositions {
	ivec4 data[];
}
active_select_positions;

layout(set = 0, binding = 11, std430) restrict buffer ActiveSelectJobs {
	uint data[];
}
active_select_jobs;

layout(set = 0, binding = 14, std430) restrict buffer ActiveSelectFreeSlotCount {
	uint value;
}
active_select_free_slot_count;

layout(set = 0, binding = 15, std430) restrict buffer ActiveSelectFreeSlots {
	uint data[];
}
active_select_free_slots;

#ifdef MODE_ACTIVE_SELECT_CLEANUP
layout(rgba16f, set = 0, binding = 16) uniform writeonly image2D active_select_radiance;
#endif

struct ActiveSelectCascadeData {
	vec3 offset;
	float to_cell;
	ivec3 region_world_offset;
	uint pad;
	vec4 pad2;
};

layout(set = 0, binding = 13, std140) uniform ActiveSelectCascades {
	ActiveSelectCascadeData data[MAX_CASCADES];
	vec4 rigid_min;
	vec4 rigid_max;
}
active_select_cascades;

layout(push_constant, std430) uniform Params {
	ivec3 grid_size;
	int max_cascades;
	float ray_bias;
	int cascade;
	int inactive_update_frames;
	int history_size;
	ivec3 world_offset;
	uint sky_flags;
	uint history_mode;
	float history_response;
	uint pad;
	float sky_energy;
	vec3 sky_color_or_orientation;
	float y_mult;
	ivec3 probe_axis_size;
	uint store_ambient_texture;
	vec2 sky_irradiance_border_size;
	int global_frame;
	uint motion_accum;
	uint dense_probe_stride;
	uint dense_rays_per_update;
	uint dense_updates_per_cascade;
	uint dense_history_max_weight;
}
params;

#ifdef MODE_ACTIVE_SELECT_JOBS
shared uint active_select_job_count;
#endif

#ifdef MODE_ACTIVE_SELECT_DENSE_JOBS
shared uint active_select_dense_job_count;
#endif

uint active_select_dense_count() {
	return uint(params.probe_axis_size.x * params.probe_axis_size.y * params.probe_axis_size.z);
}

uvec4 active_select_key(uint global_index) {
	uint dense_count = active_select_dense_count();
	uint cascade = global_index / dense_count;
	uint probe_index = global_index - cascade * dense_count;
	uint axis_x = uint(params.probe_axis_size.x);
	uint axis_y = uint(params.probe_axis_size.y);
	ivec3 local = ivec3(probe_index % axis_x, (probe_index / axis_x) % axis_y, probe_index / (axis_x * axis_y));
	ivec3 world_base = active_select_cascades.data[cascade].region_world_offset * REGION_SIZE / int(params.dense_probe_stride);
	ivec3 world = world_base + local;
	return uvec4(world, cascade);
}

uint active_select_global_index(uvec4 key) {
	uint axis_x = uint(params.probe_axis_size.x);
	uint axis_y = uint(params.probe_axis_size.y);
	ivec3 world_base = active_select_cascades.data[key.w].region_world_offset * REGION_SIZE / int(params.dense_probe_stride);
	ivec3 local_position = ivec3(key.xyz) - world_base;
	uint local = uint(local_position.x) + axis_x * (uint(local_position.y) + axis_y * uint(local_position.z));
	return key.w * active_select_dense_count() + local;
}

bool active_select_key_to_candidate(uvec4 key, out uint global_candidate) {
	ivec3 world_base = active_select_cascades.data[key.w].region_world_offset * REGION_SIZE / int(params.dense_probe_stride);
	ivec3 local_position = ivec3(key.xyz) - world_base;
	ivec3 axis = params.probe_axis_size;
	if (any(lessThan(local_position, ivec3(0))) || any(greaterThanEqual(local_position, axis))) {
		return false;
	}
	global_candidate = key.w * active_select_dense_count() + uint(local_position.x) + uint(axis.x) * (uint(local_position.y) + uint(axis.y) * uint(local_position.z));
	return true;
}

void active_select_write_position(uint slot, uint global_candidate, uvec4 key) {
	uint dense_count = active_select_dense_count();
	uint local_index = global_candidate - key.w * dense_count;
	ivec3 local = ivec3(local_index % uint(params.probe_axis_size.x), (local_index / uint(params.probe_axis_size.x)) % uint(params.probe_axis_size.y), local_index / uint(params.probe_axis_size.x * params.probe_axis_size.y));
	active_select_positions.data[slot] = ivec4(local, int(key.w));
}

void main() {
#ifdef MODE_ACTIVE_SELECT_CLEAR_MAP
	uint map_index = gl_GlobalInvocationID.x;
	if (map_index < uint(params.max_cascades) * active_select_dense_count()) {
		active_select_slot_map.data[map_index] = 0xFFFFFFFFu;
	}
	return;
#endif

#ifdef MODE_ACTIVE_SELECT_REBUILD_MAP
	uint slot = gl_GlobalInvocationID.x;
	if (slot >= ACTIVE_PROBE_CAPACITY) {
		return;
	}
	uvec4 state = active_select_states.data[slot];
	if ((state.w & ACTIVE_SLOT_VALID) == 0u) {
		return;
	}
	uint global_candidate;
	if (active_select_key_to_candidate(active_select_keys.data[slot], global_candidate)) {
		active_select_slot_map.data[global_candidate] = slot;
		active_select_write_position(slot, global_candidate, active_select_keys.data[slot]);
	}
	return;
#endif

#ifdef MODE_ACTIVE_SELECT_MARK
	uint local_index = gl_GlobalInvocationID.x;
	uint dense_count = active_select_dense_count();
	if (local_index >= dense_count) {
		return;
	}
	ivec3 local = ivec3(local_index % uint(params.probe_axis_size.x), (local_index / uint(params.probe_axis_size.x)) % uint(params.probe_axis_size.y), local_index / uint(params.probe_axis_size.x * params.probe_axis_size.y));
	vec3 point = vec3(local * int(params.dense_probe_stride));
	bool inside = true;
	float halo = float(params.dense_probe_stride);
	for (int i = 0; i < 6; i++) {
		vec3 normal = active_select_camera.planes[i].xyz;
		if (dot(normal, point) > active_select_camera.planes[i].w + halo * (abs(normal.x) + abs(normal.y) + abs(normal.z))) {
			inside = false;
			break;
		}
	}
	if (inside) {
		atomicOr(active_select_flags.data[uint(params.cascade) * dense_count + local_index], 1u);
	}
	return;
#endif

#ifdef MODE_ACTIVE_SELECT_COMPACT
	uint candidate_index = gl_GlobalInvocationID.x;
	uint total_candidates = uint(params.max_cascades) * active_select_dense_count();
	if (candidate_index >= total_candidates) {
		return;
	}
	if (active_select_flags.data[candidate_index] != 0u) {
		uint write_index = atomicAdd(active_select_candidate_count.value, 1u);
		active_select_candidates.data[write_index] = candidate_index;
	}
	return;
#endif

#ifdef MODE_ACTIVE_SELECT_MATCH
	uint candidate_list_index = gl_GlobalInvocationID.x;
	if (candidate_list_index >= active_select_candidate_count.value) {
		return;
	}
	uint global_candidate = active_select_candidates.data[candidate_list_index];
	uvec4 key = active_select_key(global_candidate);
	uint slot = active_select_slot_map.data[global_candidate];
	if (slot != 0xFFFFFFFFu && all(equal(active_select_keys.data[slot], key)) && (active_select_states.data[slot].w & ACTIVE_SLOT_VALID) != 0u) {
		active_select_states.data[slot].z = uint(params.global_frame);
		active_select_write_position(slot, global_candidate, key);
		return;
	}
	uint write_index = atomicAdd(active_select_new_count.value, 1u);
	active_select_new_candidates.data[write_index] = global_candidate;
	return;
#endif

#ifdef MODE_ACTIVE_SELECT_CLEANUP
	uint stale_slot = gl_GlobalInvocationID.x;
	if (stale_slot >= ACTIVE_PROBE_CAPACITY) {
		return;
	}
	uvec4 state = active_select_states.data[stale_slot];
	if ((state.w & ACTIVE_SLOT_VALID) != 0u && uint(params.global_frame) - state.z > ACTIVE_SLOT_RETENTION_FRAMES) {
		uint stale_candidate;
		if (active_select_key_to_candidate(active_select_keys.data[stale_slot], stale_candidate)) {
			active_select_slot_map.data[stale_candidate] = 0xFFFFFFFFu;
		}
		active_select_keys.data[stale_slot] = uvec4(0xFFFFFFFFu);
		active_select_states.data[stale_slot] = uvec4(0u);
		uint free_index = atomicAdd(active_select_free_slot_count.value, 1u);
		if (free_index < ACTIVE_PROBE_CAPACITY) {
			active_select_free_slots.data[free_index] = stale_slot;
		}
		ivec2 atlas_base = ivec2(int(stale_slot & 127u) * 16, int(stale_slot >> 7u) * 16);
		for (uint direction_index = 0u; direction_index < 256u; direction_index++) {
			ivec2 direction_bin = ivec2(int(direction_index & 15u), int(direction_index >> 4u));
			imageStore(active_select_radiance, atlas_base + direction_bin, vec4(0.0));
		}
	}
	return;
#endif

#ifdef MODE_ACTIVE_SELECT_ASSIGN
	uint new_candidate_index = gl_GlobalInvocationID.x;
	if (new_candidate_index >= active_select_new_count.value) {
		return;
	}
	uint global_candidate = active_select_new_candidates.data[new_candidate_index];
	uvec4 key = active_select_key(global_candidate);
	uint free_count = atomicAdd(active_select_free_slot_count.value, 0u);
	while (free_count > 0u) {
		uint observed_count = atomicCompSwap(active_select_free_slot_count.value, free_count, free_count - 1u);
		if (observed_count == free_count) {
			break;
		}
		free_count = observed_count;
	}
	if (free_count == 0u) {
		return;
	}
	uint slot = active_select_free_slots.data[free_count - 1u];
	active_select_keys.data[slot] = key;
	active_select_states.data[slot] = uvec4(0u, 0u, uint(params.global_frame), ACTIVE_SLOT_VALID | ACTIVE_SLOT_INITIALIZED);
	active_select_slot_map.data[global_candidate] = slot;
	active_select_write_position(slot, global_candidate, key);
	return;
#endif

#ifdef MODE_ACTIVE_SELECT_JOBS
	for (uint job_index = gl_LocalInvocationIndex; job_index < params.dense_updates_per_cascade; job_index += 64u) {
		active_select_jobs.data[job_index] = 0xFFFFFFFFu;
	}
	barrier();
	if (gl_LocalInvocationIndex == 0u) {
		active_select_job_count = 0u;
	}
	barrier();
	for (uint pass = 0u; pass < 2u; pass++) {
		for (uint step = gl_LocalInvocationIndex; step < ACTIVE_PROBE_CAPACITY; step += 64u) {
			uint slot = step;
			uvec4 state = active_select_states.data[slot];
			bool initialized = (state.w & ACTIVE_SLOT_INITIALIZED) != 0u;
			if ((state.w & ACTIVE_SLOT_VALID) == 0u || initialized != (pass == 0u) || active_select_keys.data[slot].w != params.cascade) {
				continue;
			}
			if (state.x == uint(params.global_frame)) {
				continue;
			}
			uint job_index = atomicAdd(active_select_job_count, 1u);
			if (job_index < params.dense_updates_per_cascade) {
				uint direction_offset = state.y & 255u;
				active_select_states.data[slot].x = uint(params.global_frame);
				active_select_states.data[slot].y = (direction_offset + params.dense_rays_per_update) & 255u;
				active_select_states.data[slot].w = ACTIVE_SLOT_VALID;
				active_select_jobs.data[job_index] = slot | (direction_offset << 16u) | (initialized ? 0x80000000u : 0u);
			}
		}
		barrier();
	}
	return;
#endif

#ifdef MODE_ACTIVE_SELECT_DENSE_JOBS
	for (uint job_index = gl_LocalInvocationIndex; job_index < params.dense_updates_per_cascade; job_index += 64u) {
		active_select_jobs.data[job_index] = 0xFFFFFFFFu;
	}
	barrier();
	if (gl_LocalInvocationIndex == 0u) {
		active_select_dense_job_count = 0u;
	}
	barrier();
	uint dense_count = active_select_dense_count();
	uint start = (uint(params.global_frame) * params.dense_updates_per_cascade) % max(dense_count, 1u);
	for (uint step = gl_LocalInvocationIndex; step < dense_count; step += 64u) {
		uint probe_index = (start + step) % dense_count;
		if (active_select_slot_map.data[uint(params.cascade) * dense_count + probe_index] != 0xFFFFFFFFu) {
			continue;
		}
		uint job_index = atomicAdd(active_select_dense_job_count, 1u);
		if (job_index < params.dense_updates_per_cascade) {
			active_select_jobs.data[job_index] = probe_index;
		}
	}
	return;
#endif
}
