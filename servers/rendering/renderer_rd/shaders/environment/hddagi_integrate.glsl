#[compute]

#version 450

#VERSION_DEFINES

#include "../oct_inc.glsl"
#include "hddagi_radiance_inc.glsl"
#include "hddagi_voxel_metadata_inc.glsl"

#ifndef MOLTENVK_USED
#if defined(has_GL_KHR_shader_subgroup_ballot) && defined(has_GL_KHR_shader_subgroup_arithmetic)

#extension GL_KHR_shader_subgroup_ballot : enable
#extension GL_KHR_shader_subgroup_arithmetic : enable

#define USE_SUBGROUPS
#endif
#endif

#define REGION_SIZE 8

#define CACHE_IS_VALID 0x80000000
#define CACHE_IS_HIT 0x40000000

#define MAX_CASCADES 8

#if defined(MODE_DENSE_SH) || defined(MODE_ACTIVE_WP)
layout(rg32ui, set = 0, binding = 1) uniform restrict readonly uimage3D voxel_cascades;
layout(r8ui, set = 0, binding = 2) uniform restrict readonly uimage3D voxel_region_cascades;
#define HDDAGI_DATA_BINDING 3
#define HDDAGI_PAGE_BINDING 18
#include "hddagi_voxel_pages_inc.glsl"
#endif

#ifdef MODE_DENSE_SH

layout(local_size_x = 4, local_size_y = 1, local_size_z = 1) in;

layout(rgba16f, set = 0, binding = 5) uniform restrict image2DArray dense_sh_data;
layout(set = 0, binding = 6, std430) readonly restrict buffer DenseActiveSlots {
	uint data[];
}
dense_active_slots;
layout(set = 0, binding = 7, std430) readonly restrict buffer DenseJobs {
	uint data[];
}
dense_jobs;

struct DenseCascadeData {
	vec3 offset;
	float to_cell;
	ivec3 region_world_offset;
	uint pad;
	vec4 pad2;
};

layout(set = 0, binding = 13, std140) uniform DenseCascades {
	DenseCascadeData data[MAX_CASCADES];
	vec4 rigid_min;
	vec4 rigid_max;
}
cascades;

#ifdef USE_RADIANCE_OCTMAP_ARRAY
layout(set = 1, binding = 0) uniform texture2DArray dense_sky_irradiance;
#else
layout(set = 1, binding = 0) uniform texture2D dense_sky_irradiance;
#endif
layout(set = 1, binding = 1) uniform sampler dense_sky_sampler;

#define SKY_FLAGS_MODE_COLOR 0x01
#define SKY_FLAGS_MODE_SKY 0x02
#define SKY_FLAGS_ORIENTATION_SIGN 0x04
#define DENSE_SH_COEFFICIENTS 9
#define DENSE_SH_TEXELS 10
shared vec3 dense_shared_samples[4][DENSE_SH_COEFFICIENTS];

#endif

#ifdef MODE_ACTIVE_WP

layout(local_size_x = 64, local_size_y = 1, local_size_z = 1) in;

layout(set = 0, binding = 4, std430) readonly restrict buffer ActiveJobs {
	uint data[];
}
active_jobs;
layout(set = 0, binding = 5, std430) readonly restrict buffer ActivePositions {
	ivec4 data[];
}
active_positions;
layout(rgba16f, set = 0, binding = 6) uniform restrict image2D active_radiance;
layout(r32ui, set = 0, binding = 7) uniform restrict uimage2D active_hit_cache;
layout(r16ui, set = 0, binding = 8) uniform restrict uimage2D active_hit_version;
layout(set = 0, binding = 9) uniform texture2DArray active_dense_sh;
layout(r16ui, set = 0, binding = 10) uniform restrict readonly uimage3D active_region_versions;
layout(set = 0, binding = 11) uniform sampler active_sampler;
layout(rgba16f, set = 0, binding = 12) uniform restrict image2DArray dense_sh_data;

struct ActiveCascadeData {
	vec3 offset;
	float to_cell;
	ivec3 region_world_offset;
	uint pad;
	vec4 pad2;
};
layout(set = 0, binding = 13, std140) uniform ActiveCascades {
	ActiveCascadeData data[MAX_CASCADES];
	vec4 rigid_min;
	vec4 rigid_max;
}
cascades;

#ifdef USE_RADIANCE_OCTMAP_ARRAY
layout(set = 1, binding = 0) uniform texture2DArray active_sky_irradiance;
#else
layout(set = 1, binding = 0) uniform texture2D active_sky_irradiance;
#endif

layout(set = 1, binding = 1) uniform sampler active_sky_sampler;

#define SKY_FLAGS_MODE_COLOR 0x01
#define SKY_FLAGS_MODE_SKY 0x02
#define SKY_FLAGS_ORIENTATION_SIGN 0x04
#define ACTIVE_DIRECTIONAL_SIZE 16
#define DENSE_SH_TEXELS 10
shared vec3 active_sh_samples[64][9];

vec3 active_octahedron_decode(vec2 f) {
	f = f * 2.0 - 1.0;
	vec3 n = vec3(f.x, f.y, 1.0 - abs(f.x) - abs(f.y));
	float t = clamp(-n.z, 0.0, 1.0);
	n.x += n.x >= 0.0 ? -t : t;
	n.y += n.y >= 0.0 ? -t : t;
	return normalize(n);
}

ivec2 active_direction_bin(uint index, uint slot) {
	// Reverse Morton order: every group of 16 covers a stratified 4x4 grid.
	uint code = (index & 255u) ^ ((slot * 17u) & 255u);
	uint x = ((code & 1u) << 3u) | (code & 4u) | ((code & 16u) >> 3u) | ((code & 64u) >> 6u);
	uint y = ((code & 2u) << 2u) | ((code & 8u) >> 1u) | ((code & 32u) >> 4u) | ((code & 128u) >> 7u);
	return ivec2(x, y);
}

vec3 active_dense_sh_radiance(ivec4 position, vec3 direction, ivec3 dense_axis) {
	ivec3 tile = position.xyz;
	ivec2 base = ivec2(tile.x * DENSE_SH_TEXELS, tile.y + tile.z * dense_axis.y);
	float x = direction.x;
	float y = direction.y;
	float z = direction.z;
	float basis[9] = float[9](0.2820947918, 0.4886025119 * y, 0.4886025119 * z, 0.4886025119 * x, 1.0925484306 * x * y, 1.0925484306 * y * z, 0.3153915653 * (3.0 * z * z - 1.0), 1.0925484306 * x * z, 0.5462742153 * (x * x - y * y));
	vec3 result = vec3(0.0);
	for (int i = 0; i < 9; i++) {
		vec3 coefficient = texelFetch(sampler2DArray(active_dense_sh, active_sampler), ivec3(base + ivec2(i, 0), position.w), 0).rgb;
		result += coefficient * basis[i];
	}
	return max(result, vec3(0.0));
}

#endif

#ifdef MODE_CAMERA_VISIBILITY

layout(local_size_x = 4, local_size_y = 4, local_size_z = 4) in;

layout(r8, set = 0, binding = 1) uniform restrict writeonly image2DArray lightprobe_camera_visibility;

#define MAX_CAMERA_PLANES 6
#define MAX_CAMERA_POINTS 8

layout(set = 0, binding = 2, std140) uniform CameraPlanes {
	vec4 planes[MAX_CAMERA_PLANES];
	vec4 points[MAX_CAMERA_POINTS];
}
camera;

#endif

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
	bool store_ambient_texture;

	vec2 sky_irradiance_border_size;
	int global_frame;
	uint motion_accum; // Motion that happened since last update (bit 0 in X, bit 1 in Y, bit 2 in Z).
	uint dense_probe_stride;
	uint dense_rays_per_update;
	uint dense_updates_per_cascade;
	uint dense_history_max_weight;
}
params;

#if defined(MODE_DENSE_SH) || defined(MODE_ACTIVE_WP)
#define HDDAGI_TRACE_PROBES
#include "hddagi_trace_inc.glsl"
#endif

uvec3 hash3(uvec3 x) {
	x = ((x >> 16) ^ x) * 0x45d9f3b;
	x = ((x >> 16) ^ x) * 0x45d9f3b;
	x = (x >> 16) ^ x;
	return x;
}

uint hash(uint x) {
	x = ((x >> 16) ^ x) * 0x45d9f3b;
	x = ((x >> 16) ^ x) * 0x45d9f3b;
	x = (x >> 16) ^ x;
	return x;
}

float dense_uint_to_unit(uint value) {
	return float(value & 0x00FFFFFFu) / 16777216.0;
}

vec3 octahedron_decode(vec2 f) {
	// https://twitter.com/Stubbesaurus/status/937994790553227264
	f = f * 2.0 - 1.0;
	vec3 n = vec3(f.x, f.y, 1.0f - abs(f.x) - abs(f.y));
	float t = clamp(-n.z, 0.0, 1.0);
	n.x += n.x >= 0 ? -t : t;
	n.y += n.y >= 0 ? -t : t;
	return normalize(n);
}

#define FP_BITS 14
#define FP_MAX ((1 << 22) - 1)

uvec3 rgbe_decode_fp(uint p_rgbe, int p_fp_bits) {
	uvec4 rgbe = (uvec4(p_rgbe) >> uvec4(0, 9, 18, 27)) &
			uvec4(0x1FF, 0x1FF, 0x1FF, 0x1F);
	int shift = int(rgbe.a) - 15 - 9 + p_fp_bits;
	if (shift >= 0) {
		rgbe.rgb <<= uint(shift);
	} else {
		rgbe.rgb >>= uint(-shift);
	}
	return rgbe.rgb;
}

void main() {
#ifdef MODE_ACTIVE_WP
	uint raw_job = active_jobs.data[gl_WorkGroupID.x];
	if (raw_job == 0xFFFFFFFFu) {
		return;
	}
	uint slot = raw_job & 0x3FFFu;
	uint direction_offset = (raw_job >> 16u) & 255u;
	bool initialize = (raw_job & 0x80000000u) != 0u;
	ivec4 active_position = active_positions.data[slot];
	int cascade = active_position.w;
	uint slot_x = slot & 127u;
	uint slot_y = slot >> 7u;
	ivec2 atlas_base = ivec2(slot_x * ACTIVE_DIRECTIONAL_SIZE, slot_y * ACTIVE_DIRECTIONAL_SIZE);

	if (initialize && gl_LocalInvocationIndex == 0u) {
		for (uint direction_index = 0u; direction_index < ACTIVE_DIRECTIONAL_SIZE * ACTIVE_DIRECTIONAL_SIZE; direction_index++) {
			ivec2 direction_bin = ivec2(direction_index & (ACTIVE_DIRECTIONAL_SIZE - 1u), direction_index >> 4u);
			vec3 direction = active_octahedron_decode((vec2(direction_bin) + 0.5) / float(ACTIVE_DIRECTIONAL_SIZE));
			ivec3 dense_probe = hddagi_wrap_probe(params.world_offset + active_position.xyz, params.grid_size / int(params.dense_probe_stride) + ivec3(1));
			imageStore(active_radiance, atlas_base + direction_bin, vec4(active_dense_sh_radiance(ivec4(dense_probe, active_position.w), direction, params.grid_size / int(params.dense_probe_stride) + ivec3(1)), 0.0));
			imageStore(active_hit_cache, atlas_base + direction_bin, uvec4(0u));
			imageStore(active_hit_version, atlas_base + direction_bin, uvec4(0u));
		}
	}
	barrier();
	if (gl_LocalInvocationIndex < params.dense_rays_per_update) {
		ivec2 direction_bin = active_direction_bin(direction_offset + gl_LocalInvocationIndex, slot);
		vec3 ray_dir = active_octahedron_decode((vec2(direction_bin) + 0.5) / float(ACTIVE_DIRECTIONAL_SIZE));
		ray_dir.y *= params.y_mult;
		ray_dir = normalize(ray_dir);
		vec3 ray_pos = cascades.data[cascade].offset + vec3(active_position.xyz * int(params.dense_probe_stride)) / cascades.data[cascade].to_cell;
		vec3 abs_ray_dir = abs(ray_dir);
		ray_pos += ray_dir / max(abs_ray_dir.x, max(abs_ray_dir.y, abs_ray_dir.z)) * params.ray_bias / cascades.data[cascade].to_cell;

		ivec2 atlas_position = atlas_base + direction_bin;
		uint cache_entry = imageLoad(active_hit_cache, atlas_position).r;
		bool cache_valid = (cache_entry & CACHE_IS_VALID) != 0u;
		bool hit = (cache_entry & CACHE_IS_HIT) != 0u;
		ivec3 hit_cell = ivec3((uvec3(cache_entry) >> uvec3(0u, 8u, 16u)) & uvec3(0xFFu));
		int hit_cascade = int((cache_entry >> 24u) & 7u);
		if (cache_valid && hit) {
			uint version = imageLoad(active_hit_version, atlas_position).r;
			uint region_version = imageLoad(active_region_versions, (hit_cell / REGION_SIZE) + ivec3(0, hit_cascade * (params.grid_size.y / REGION_SIZE), 0)).r;
			cache_valid = version == region_version;
		}
		if (!cache_valid) {
			ivec3 hit_face;
			bool traced_hit = trace_ray_hdda(ray_pos, ray_dir, cascade, hit_cell, hit_face, hit_cascade);
			hit = traced_hit;
			cache_entry = CACHE_IS_VALID;
			if (hit) {
				hit_cell += hit_face;
				ivec3 region_offset = cascades.data[hit_cascade].region_world_offset * REGION_SIZE;
				hit_cell = (hit_cell + region_offset) & (params.grid_size - 1);
				cache_entry |= CACHE_IS_HIT | ((uint(hit_cell.x) & 0xFFu) << 0u) | ((uint(hit_cell.y) & 0xFFu) << 8u) | ((uint(hit_cell.z) & 0xFFu) << 16u) | (uint(hit_cascade) << 24u);
				uint region_version = imageLoad(active_region_versions, (hit_cell / REGION_SIZE) + ivec3(0, hit_cascade * (params.grid_size.y / REGION_SIZE), 0)).r;
				imageStore(active_hit_version, atlas_position, uvec4(region_version));
			} else {
				imageStore(active_hit_version, atlas_position, uvec4(0u));
			}
			imageStore(active_hit_cache, atlas_position, uvec4(cache_entry));
		}

		vec3 radiance = vec3(0.0);
		if (hit) {
			ivec3 read_cell = hit_cell;
			read_cell.y += params.grid_size.y * hit_cascade;
			radiance = hddagi_read_light(read_cell);
		} else if (bool(params.sky_flags & SKY_FLAGS_MODE_COLOR)) {
			radiance = params.sky_color_or_orientation * params.sky_energy;
		} else if (bool(params.sky_flags & SKY_FLAGS_MODE_SKY)) {
			float sky_sign = bool(params.sky_flags & SKY_FLAGS_ORIENTATION_SIGN) ? 1.0 : -1.0;
			vec4 sky_quat = vec4(params.sky_color_or_orientation, sky_sign * sqrt(1.0 - dot(params.sky_color_or_orientation, params.sky_color_or_orientation)));
			vec3 sky_direction = cross(sky_quat.xyz, ray_dir);
			sky_direction = ray_dir + ((sky_direction * sky_quat.w) + cross(sky_quat.xyz, sky_direction)) * 2.0;
#ifdef USE_RADIANCE_OCTMAP_ARRAY
			radiance = textureLod(sampler2DArray(active_sky_irradiance, active_sky_sampler), vec3(vec3_to_oct_with_border(sky_direction, params.sky_irradiance_border_size), 0.0), 2.0).rgb * params.sky_energy;
#else
			radiance = textureLod(sampler2D(active_sky_irradiance, active_sky_sampler), vec3_to_oct_with_border(sky_direction, params.sky_irradiance_border_size), 2.0).rgb * params.sky_energy;
#endif
		}
		vec4 previous_radiance = imageLoad(active_radiance, atlas_position);
		float previous_weight = clamp(previous_radiance.a, 0.0, float(params.pad));
		float current_weight = min(previous_weight + 1.0, float(params.pad));
		float response = 1.0 / max(current_weight, 1.0);
		vec3 filtered_radiance = mix(previous_radiance.rgb, max(radiance, vec3(0.0)), response);
		imageStore(active_radiance, atlas_position, vec4(filtered_radiance, current_weight));

		float x = ray_dir.x;
		float y = ray_dir.y;
		float z = ray_dir.z;
		float basis[9] = float[9](0.2820947918, 0.4886025119 * y, 0.4886025119 * z, 0.4886025119 * x, 1.0925484306 * x * y, 1.0925484306 * y * z, 0.3153915653 * (3.0 * z * z - 1.0), 1.0925484306 * x * z, 0.5462742153 * (x * x - y * y));
		float oct_jacobian = pow(abs(x) + abs(y) + abs(z), 3.0);
		for (int coefficient = 0; coefficient < 9; coefficient++) {
			// Update only this direction bin. The octahedral bin's solid angle is
			// 4 * Jacobian / (N * N), so unvisited bins leave Dense SH unchanged.
			active_sh_samples[gl_LocalInvocationIndex][coefficient] = (filtered_radiance - previous_radiance.rgb) * basis[coefficient] * (4.0 * oct_jacobian / float(ACTIVE_DIRECTIONAL_SIZE * ACTIVE_DIRECTIONAL_SIZE));
		}
	}
	barrier();
	if (gl_LocalInvocationIndex == 0u) {
		ivec3 dense_axis = params.grid_size / int(params.dense_probe_stride) + ivec3(1);
		ivec3 dense_probe = hddagi_wrap_probe(params.world_offset + active_position.xyz, dense_axis);
		ivec3 dense_texel = ivec3(dense_probe.x * DENSE_SH_TEXELS, dense_probe.y + dense_probe.z * dense_axis.y, cascade);
		for (int coefficient = 0; coefficient < 9; coefficient++) {
			vec3 previous = imageLoad(dense_sh_data, dense_texel + ivec3(coefficient, 0, 0)).rgb;
			vec3 delta = vec3(0.0);
			for (uint sample_index = 0u; sample_index < min(params.dense_rays_per_update, 64u); sample_index++) {
				delta += active_sh_samples[sample_index][coefficient];
			}
			imageStore(dense_sh_data, dense_texel + ivec3(coefficient, 0, 0), vec4(clamp(previous + delta, vec3(-65504.0), vec3(65504.0)), 1.0));
		}
	}
	return;
#endif

#ifdef MODE_DENSE_SH
	uint lane = gl_LocalInvocationIndex;
	uint dense_axis_x = uint(params.probe_axis_size.x);
	uint dense_axis_y = uint(params.probe_axis_size.y);
	uint dense_axis_z = uint(params.probe_axis_size.z);
	uint dense_probe_count = dense_axis_x * dense_axis_y * dense_axis_z;
	uint job = gl_WorkGroupID.x;
	if (job >= uint(params.dense_updates_per_cascade) || dense_probe_count == 0u) {
		return;
	}
	uint probe_index = dense_jobs.data[job];
	if (probe_index == 0xFFFFFFFFu || probe_index >= dense_probe_count) {
		return;
	}
	ivec3 probe_cell = ivec3(probe_index % dense_axis_x, (probe_index / dense_axis_x) % dense_axis_y, probe_index / (dense_axis_x * dense_axis_y));
	ivec3 probe_world = params.world_offset + probe_cell;
	uint active_index = uint(params.cascade) * dense_probe_count + probe_index;
	if (dense_active_slots.data[active_index] != 0xFFFFFFFFu) {
		return;
	}
	ivec3 probe_scroll = hddagi_wrap_probe(probe_world, params.probe_axis_size);
	ivec3 dense_texel = ivec3(probe_scroll.x * DENSE_SH_TEXELS, probe_scroll.y + probe_scroll.z * int(dense_axis_y), params.cascade);

	vec3 probe_cell_size = vec3(params.grid_size) / vec3(params.probe_axis_size - ivec3(1)) / cascades.data[params.cascade].to_cell;
	vec3 ray_pos = cascades.data[params.cascade].offset + vec3(probe_cell) * probe_cell_size;
	vec3 sh_sample[DENSE_SH_COEFFICIENTS];
	for (uint coefficient = 0u; coefficient < DENSE_SH_COEFFICIENTS; coefficient++) {
		sh_sample[coefficient] = vec3(0.0);
	}

	if (lane < min(params.dense_rays_per_update, 4u)) {
		uvec3 random = hash3(uvec3(probe_world) ^ uvec3(uint(params.global_frame) * 4u + lane, lane * 7919u, uint(params.global_frame)));
		float u = dense_uint_to_unit(random.x);
		float v = dense_uint_to_unit(random.y);
		float z = 1.0 - 2.0 * u;
		float phi = 6.283185307179586 * v;
		float radial = sqrt(max(0.0, 1.0 - z * z));
		vec3 ray_dir = vec3(radial * cos(phi), radial * sin(phi), z);
		ray_dir.y *= params.y_mult;
		ray_dir = normalize(ray_dir);
		vec3 abs_ray_dir = abs(ray_dir);
		ray_pos += ray_dir / max(abs_ray_dir.x, max(abs_ray_dir.y, abs_ray_dir.z)) * params.ray_bias / cascades.data[params.cascade].to_cell;

		ivec3 hit_cell;
		ivec3 hit_face;
		int hit_cascade;
		bool hit = trace_ray_hdda(ray_pos, ray_dir, params.cascade, hit_cell, hit_face, hit_cascade);
		vec3 radiance = vec3(0.0);
		if (hit) {
			hit_cell += hit_face;
			ivec3 region_offset = cascades.data[hit_cascade].region_world_offset * REGION_SIZE;
			ivec3 read_cell = (hit_cell + region_offset) & (params.grid_size - 1);
			read_cell.y += params.grid_size.y * hit_cascade;
			radiance = hddagi_read_light(read_cell);
		} else if (bool(params.sky_flags & SKY_FLAGS_MODE_COLOR)) {
			radiance = params.sky_color_or_orientation * params.sky_energy;
		} else if (bool(params.sky_flags & SKY_FLAGS_MODE_SKY)) {
			float sky_sign = bool(params.sky_flags & SKY_FLAGS_ORIENTATION_SIGN) ? 1.0 : -1.0;
			vec4 sky_quat = vec4(params.sky_color_or_orientation, sky_sign * sqrt(1.0 - dot(params.sky_color_or_orientation, params.sky_color_or_orientation)));
			vec3 sky_dir = cross(sky_quat.xyz, ray_dir);
			sky_dir = ray_dir + ((sky_dir * sky_quat.w) + cross(sky_quat.xyz, sky_dir)) * 2.0;
#ifdef USE_RADIANCE_OCTMAP_ARRAY
			radiance = textureLod(sampler2DArray(dense_sky_irradiance, dense_sky_sampler), vec3(vec3_to_oct_with_border(sky_dir, params.sky_irradiance_border_size), 0.0), 2.0).rgb * params.sky_energy;
#else
			radiance = textureLod(sampler2D(dense_sky_irradiance, dense_sky_sampler), vec3_to_oct_with_border(sky_dir, params.sky_irradiance_border_size), 2.0).rgb * params.sky_energy;
#endif
		}

		float x = ray_dir.x;
		float y = ray_dir.y;
		float zz = ray_dir.z;
		float basis[DENSE_SH_COEFFICIENTS] = float[DENSE_SH_COEFFICIENTS](
			0.2820947918,
			0.4886025119 * y,
			0.4886025119 * zz,
			0.4886025119 * x,
			1.0925484306 * x * y,
			1.0925484306 * y * zz,
			0.3153915653 * (3.0 * zz * zz - 1.0),
			1.0925484306 * x * zz,
			0.5462742153 * (x * x - y * y));
		for (uint coefficient = 0u; coefficient < DENSE_SH_COEFFICIENTS; coefficient++) {
			sh_sample[coefficient] = radiance * basis[coefficient] * 12.566370614359172 / float(max(params.dense_rays_per_update, 1u));
		}
	}

	for (uint coefficient = 0u; coefficient < DENSE_SH_COEFFICIENTS; coefficient++) {
		dense_shared_samples[lane][coefficient] = sh_sample[coefficient];
	}
	barrier();
	if (lane == 0u) {
		float old_weight = imageLoad(dense_sh_data, dense_texel + ivec3(DENSE_SH_COEFFICIENTS, 0, 0)).x;
		float sample_count = float(max(params.dense_rays_per_update, 1u));
		float blend = sample_count / max(old_weight + sample_count, 1.0);
		for (uint coefficient = 0u; coefficient < DENSE_SH_COEFFICIENTS; coefficient++) {
			vec3 sample_value = vec3(0.0);
			for (uint sample_index = 0u; sample_index < 4u; sample_index++) {
				sample_value += dense_shared_samples[sample_index][coefficient];
			}
			vec4 previous = imageLoad(dense_sh_data, dense_texel + ivec3(int(coefficient), 0, 0));
			imageStore(dense_sh_data, dense_texel + ivec3(int(coefficient), 0, 0), vec4(clamp(mix(previous.rgb, sample_value, blend), vec3(-65504.0), vec3(65504.0)), 1.0));
		}
		imageStore(dense_sh_data, dense_texel + ivec3(DENSE_SH_COEFFICIENTS, 0, 0), vec4(min(old_weight + sample_count, float(params.dense_history_max_weight)), 0.0, 0.0, 1.0));
	}
	return;
#endif

#ifdef MODE_CAMERA_VISIBILITY

	ivec3 region = ivec3(gl_GlobalInvocationID.xyz);

	if (any(greaterThanEqual(region, params.grid_size / REGION_SIZE))) {
		return;
	}

	vec3 half_extents = vec3(REGION_SIZE * 0.5);
	vec3 ofs = vec3(region * REGION_SIZE) + half_extents;

	for (int i = 0; i < MAX_CAMERA_PLANES; i++) {
		vec4 plane = camera.planes[i];
		vec3 point = ofs + mix(+half_extents, -half_extents, greaterThan(plane.xyz, vec3(0.0)));
		if (dot(plane.xyz, point) > plane.w) {
			return;
		}
	}

	// The region's axes can separate it from a frustum even when all plane tests pass.
	ivec3 bad_points_pos = ivec3(0);
	ivec3 bad_points_neg = ivec3(0);
	vec3 test_min = ofs - half_extents;
	vec3 test_max = ofs + half_extents;
	for (int i = 0; i < MAX_CAMERA_POINTS; i++) {
		vec3 point = camera.points[i].xyz;
		bad_points_neg += mix(ivec3(0), ivec3(1), lessThan(point, test_min));
		bad_points_pos += mix(ivec3(0), ivec3(1), greaterThan(point, test_max));
	}

	if (any(equal(bad_points_pos, ivec3(MAX_CAMERA_POINTS))) || any(equal(bad_points_neg, ivec3(MAX_CAMERA_POINTS)))) {
		return;
	}

	for (int i = 0; i < 8; i++) {
		ivec3 probe = params.world_offset + region + ((ivec3(i) >> ivec3(0, 1, 2)) & ivec3(1));
		ivec3 probe_scroll_pos = hddagi_wrap_probe(probe, params.probe_axis_size);
		ivec3 probe_pos = ivec3((probe_scroll_pos.xy + ivec2(0, probe_scroll_pos.z * params.probe_axis_size.y)), params.cascade);

		imageStore(lightprobe_camera_visibility, probe_pos, vec4(1.0));
	}

#endif
}
