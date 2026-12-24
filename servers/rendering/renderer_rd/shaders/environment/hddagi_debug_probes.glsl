#[vertex]

#version 450

#VERSION_DEFINES

#include "hddagi_active_octahedron_inc.glsl"

#if defined(USE_MULTIVIEW) && defined(has_VK_KHR_multiview)
#extension GL_EXT_multiview : enable
#define ViewIndex gl_ViewIndex
#else
#define ViewIndex 0
#endif

#define MAX_CASCADES 8
#define MAX_VIEWS 2

layout(push_constant, std430) uniform Params {
	uint band_power;
	uint sections_in_band;
	uint band_mask;
	float section_arc;
	vec3 grid_size;
	uint cascade;
	int oct_size;
	float y_mult;
	uvec2 pad;
	ivec3 probe_axis_size;
	uint pad2;
	uint dense_probe_stride;
	float probe_radius;
	uvec2 pad3;
}
params;

vec3 get_sphere_vertex(uint vertex_id) {
	float x_angle = float(vertex_id & 1u) + float(vertex_id >> params.band_power);
	float y_angle = float((vertex_id & params.band_mask) >> 1u) + float((vertex_id >> params.band_power) * params.sections_in_band);
	x_angle *= params.section_arc * 0.5;
	y_angle *= -params.section_arc;
	return vec3(sin(x_angle) * sin(y_angle), cos(x_angle), sin(x_angle) * cos(y_angle));
}

layout(location = 0) out vec3 normal_interp;
layout(location = 1) out flat uint probe_index;

struct CascadeData {
	vec3 offset;
	float to_cell;
	ivec3 region_world_offset;
	uint pad;
	vec4 pad2;
};

layout(set = 0, binding = 1, std140) uniform Cascades {
	CascadeData data[MAX_CASCADES];
}
cascades;

layout(set = 0, binding = 4, std140) uniform SceneData {
	mat4 projection[MAX_VIEWS];
}
scene_data;

void main() {
	probe_index = gl_InstanceIndex;
	ivec3 probe_cell = ivec3(int(probe_index) % params.probe_axis_size.x,
			(int(probe_index) / params.probe_axis_size.x) % params.probe_axis_size.y,
			int(probe_index) / (params.probe_axis_size.x * params.probe_axis_size.y));
	normal_interp = get_sphere_vertex(gl_VertexIndex);
	vec3 center = cascades.data[params.cascade].offset + vec3(probe_cell * int(params.dense_probe_stride)) / cascades.data[params.cascade].to_cell;
	center.y /= params.y_mult;
	vec3 vertex = center + normal_interp * params.probe_radius;
	gl_Position = scene_data.projection[ViewIndex] * vec4(vertex, 1.0);
}

#[fragment]

#version 450

#VERSION_DEFINES

#include "hddagi_active_octahedron_inc.glsl"

#include "../oct_inc.glsl"

#define MAX_CASCADES 8

layout(location = 0) out vec4 frag_color;
layout(location = 0) in vec3 normal_interp;
layout(location = 1) in flat uint probe_index;

layout(set = 0, binding = 3) uniform sampler linear_sampler;
layout(set = 0, binding = 5) uniform texture2DArray dense_sh_data;
layout(set = 0, binding = 6, std430) readonly buffer ProbeStates {
	uvec2 data[]; // Active slot, initialization flags and recent-update age.
}
probe_states;
layout(set = 0, binding = 8) uniform texture2D active_radiance;
layout(set = 0, binding = 9, std430) readonly buffer ActiveSlotMap {
	uint data[];
}
active_slot_map;
struct ActiveProbeSlotData {
	uvec4 key;
	uvec4 state;
	ivec4 position;
};
layout(set = 0, binding = 10, std430) readonly buffer ActiveSlotStates {
	ActiveProbeSlotData data[];
}
active_slot_states;

layout(push_constant, std430) uniform Params {
	uint band_power;
	uint sections_in_band;
	uint band_mask;
	float section_arc;
	vec3 grid_size;
	uint cascade;
	int oct_size;
	float y_mult;
	uvec2 pad;
	ivec3 probe_axis_size;
	uint pad2;
	uint dense_probe_stride;
	float probe_radius;
	uvec2 pad3;
}
params;

struct CascadeData {
	vec3 offset;
	float to_cell;
	ivec3 region_world_offset;
	uint pad;
	vec4 pad2;
};

layout(set = 0, binding = 1, std140) uniform Cascades {
	CascadeData data[MAX_CASCADES];
}
cascades;

void main() {
	ivec3 probe_cell = ivec3(int(probe_index) % params.probe_axis_size.x,
			(int(probe_index) / params.probe_axis_size.x) % params.probe_axis_size.y,
			int(probe_index) / (params.probe_axis_size.x * params.probe_axis_size.y));
	ivec3 world_probe = probe_cell + cascades.data[params.cascade].region_world_offset * (8 / int(params.dense_probe_stride));
	ivec3 wrapped = abs(world_probe) % params.probe_axis_size;
	wrapped = mix(wrapped, (params.probe_axis_size - wrapped) % params.probe_axis_size, lessThan(world_probe, ivec3(0)));
	ivec2 tile = ivec2(wrapped.x * 10, wrapped.y + wrapped.z * params.probe_axis_size.y);
	vec3 n = normalize(normal_interp);
	float x = n.x;
	float y = n.y;
	float z = n.z;
	float basis[9] = float[9](0.2820947918, 0.4886025119 * y, 0.4886025119 * z, 0.4886025119 * x, 1.0925484306 * x * y, 1.0925484306 * y * z, 0.3153915653 * (3.0 * z * z - 1.0), 1.0925484306 * x * z, 0.5462742153 * (x * x - y * y));
	vec3 color = vec3(0.0);
	for (int coefficient = 0; coefficient < 9; coefficient++) {
		float convolution = coefficient == 0 ? 1.0 : (coefficient < 4 ? 2.0 / 3.0 : 0.25);
		color += texelFetch(sampler2DArray(dense_sh_data, linear_sampler), ivec3(tile + ivec2(coefficient, 0), params.cascade), 0).rgb * basis[coefficient] * convolution;
	}
	color = max(color, vec3(0.0));
	if (texelFetch(sampler2DArray(dense_sh_data, linear_sampler), ivec3(tile + ivec2(9, 0), params.cascade), 0).x <= 0.0) {
		color = vec3(0.06); // Uninitialized SH is not a measurement of black radiance.
	}
	uint dense_count = uint(params.probe_axis_size.x * params.probe_axis_size.y * params.probe_axis_size.z);
	uint slot = active_slot_map.data[uint(params.cascade) * dense_count + uint(probe_index)];
	uvec4 state = slot != 0xFFFFFFFFu ? active_slot_states.data[slot].state : uvec4(0u);
	if ((state.w & 1u) != 0u && n.y >= 0.0) {
		ivec2 atlas_base = ivec2((slot & 127u) * 16u, (slot >> 7u) * 16u);
		vec2 texel = vec2(atlas_base) + clamp(hddagi_active_equal_area_encode(n) * 16.0, vec2(0.5), vec2(15.5));
		color = textureLod(sampler2D(active_radiance, linear_sampler), texel / vec2(textureSize(sampler2D(active_radiance, linear_sampler), 0)), 0.0).rgb;
	}
	if ((state.w & 1u) != 0u && abs(n.y) < 0.16) {
		float recent_update = clamp(float(params.pad3.x - state.x) / 8.0, 0.0, 1.0);
		color = mix(vec3(0.0, 0.7, 1.0), vec3(2.0, 0.35, 0.02), recent_update);
	}
	frag_color = vec4(color, 1.0);
}
