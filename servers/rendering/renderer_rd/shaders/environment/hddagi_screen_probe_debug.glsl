#[compute]

#version 460

#VERSION_DEFINES

#extension GL_EXT_samplerless_texture_functions : require

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(push_constant, std430) uniform Params {
	ivec2 screen_size;
	ivec2 probe_count;
	int probe_size;
	uint diffuse_shift;
	uint mode;
	uint history_layer;
} params;

layout(set = 0, binding = 0) uniform texture2D final_irradiance;
layout(set = 0, binding = 1) uniform texture2D coverage_texture;
layout(rgba32ui, set = 0, binding = 2) uniform readonly uimage2D surface_atlas;
#ifdef MODE_ADAPTIVE
layout(rg32ui, set = 0, binding = 3) uniform readonly uimage2D adaptive_tiles;
#endif
layout(set = 0, binding = 4) uniform texture2D depth_texture;
layout(rgba16f, set = 0, binding = 5) uniform writeonly image2D output_texture;
layout(set = 0, binding = 6) uniform sampler nearest_sampler;
#ifdef MODE_TRACE_SOURCE
layout(r32ui, set = 0, binding = 7) uniform readonly uimage2D trace_source_counts;
#endif
layout(set = 0, binding = 8) uniform texture2D directional_radiance;

vec3 probe_marker_color(ivec2 probe, vec3 default_color) {
	// Each probe has an 8x8 directional tile; alpha records actual CDF use this frame.
	bool cdf_used = texelFetch(sampler2D(directional_radiance, nearest_sampler), probe * 8, 0).a > 0.5;
	return cdf_used ? mix(default_color, vec3(1.0, 1.0, 0.0), 0.8) : default_color;
}

#ifdef MODE_TRACE_SOURCE
uvec3 decode_trace_source_counts(uint packed) {
	return uvec3(packed & 0x3ffu, (packed >> 10u) & 0x3ffu, (packed >> 20u) & 0x3ffu);
}
#endif

void main() {
	ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(pixel, params.screen_size))) {
		return;
	}
	float depth = texelFetch(sampler2D(depth_texture, nearest_sampler), pixel, 0).r;
	vec3 color = vec3(0.0);
	if (depth > 0.0) {
		if (params.mode == 0u) {
			vec2 uv = (vec2(pixel) + 0.5) / vec2(params.screen_size);
			color = textureLod(sampler2D(final_irradiance, nearest_sampler), uv, 0.0).rgb;
			color = color / (vec3(1.0) + color);
		} else {
			ivec2 tile = clamp(pixel / params.probe_size, ivec2(0), params.probe_count - 1);
#ifdef MODE_TRACE_SOURCE
			uvec3 counts = decode_trace_source_counts(imageLoad(trace_source_counts, tile).r);
#ifdef MODE_ADAPTIVE
			uvec2 adaptive_list = imageLoad(adaptive_tiles, tile).rg;
			uint adaptive_count = min(adaptive_list.y, 8u);
			for (uint i = 0u; i < adaptive_count; i++) {
				uint slot = adaptive_list.x + i;
				ivec2 probe = ivec2(int(slot % uint(params.probe_count.x)), int(slot / uint(params.probe_count.x)) + params.probe_count.y);
				if (probe.y < imageSize(trace_source_counts).y) {
					counts += decode_trace_source_counts(imageLoad(trace_source_counts, probe).r);
				}
			}
#endif
			float total = float(counts.x + counts.y + counts.z);
			if (total > 0.0) {
				vec3 proportions = vec3(counts) / total;
				// Green = HiZ detail endpoint, yellow = voxel HDDA, red = environment fallback.
				color = vec3(proportions.y + proportions.z, proportions.x + proportions.y, 0.0);
			}
#else
			ivec2 coverage_size = textureSize(sampler2D(coverage_texture, nearest_sampler), 0);
			ivec2 coverage_pixel = min(pixel >> int(params.diffuse_shift), coverage_size - 1);
			float coverage = clamp(texelFetch(sampler2D(coverage_texture, nearest_sampler), coverage_pixel, 0).r, 0.0, 1.0);
			color = vec3(1.0 - coverage, coverage, 0.0);
#endif
		}
		ivec2 tile = pixel / params.probe_size;
		for (int y = max(0, tile.y - 1); y <= min(params.probe_count.y - 1, tile.y + 1); y++) {
			for (int x = max(0, tile.x - 1); x <= min(params.probe_count.x - 1, tile.x + 1); x++) {
				ivec2 base_probe = ivec2(x, y);
				uvec4 packed = imageLoad(surface_atlas, base_probe);
				ivec2 probe_pixel = ivec2(packed.xy);
				if (all(greaterThanEqual(packed.xy, uvec2(0))) && all(lessThan(packed.xy, uvec2(params.screen_size))) && all(equal(pixel, probe_pixel))) {
					color = probe_marker_color(base_probe, vec3(1.0));
				}
				uvec2 list = uvec2(0u);
#ifdef MODE_ADAPTIVE
				list = imageLoad(adaptive_tiles, base_probe).rg;
				uint adaptive_count = min(list.y, 8u);
				for (uint i = 0u; i < adaptive_count; i++) {
					uint slot = list.x + i;
					ivec2 extra = ivec2(int(slot % uint(params.probe_count.x)), int(slot / uint(params.probe_count.x)) + params.probe_count.y);
					if (extra.y >= imageSize(surface_atlas).y) {
						continue;
					}
					ivec2 extra_pixel = ivec2(imageLoad(surface_atlas, extra).xy);
					if (all(lessThan(uvec2(extra_pixel), uvec2(params.screen_size))) && all(greaterThanEqual(extra_pixel, ivec2(0))) && all(equal(pixel, extra_pixel))) {
						color = probe_marker_color(extra, vec3(0.0, 1.0, 1.0));
					}
				}
#endif
			}
		}
	}
	imageStore(output_texture, pixel, vec4(color, 1.0));
}
