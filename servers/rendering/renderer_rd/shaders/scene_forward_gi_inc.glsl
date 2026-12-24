// Functions related to GI/HDDAGI for our forward renderer.
float hddagi_forward_active_sign_not_zero(float value) {
	return value >= 0.0 ? 1.0 : -1.0;
}

vec2 hddagi_forward_active_equal_area_encode(vec3 direction) {
	const float pi = 3.14159265358979323846;
	float x = abs(direction.x);
	float z = abs(direction.z);
	float radius = sqrt(max(0.0, 1.0 - abs(direction.y)));
	float major = max(x, z);
	float ratio = major > 0.0 ? min(x, z) / major : 0.0;
	float phi = atan(ratio) * (2.0 / pi);
	if (x < z) {
		phi = 1.0 - phi;
	}
	float v = phi * radius;
	float u = radius - v;
	if (direction.y < 0.0) {
		float old_u = u;
		u = 1.0 - v;
		v = 1.0 - old_u;
	}
	return vec2(0.5 * (hddagi_forward_active_sign_not_zero(direction.x) * u + 1.0), 0.5 * (hddagi_forward_active_sign_not_zero(direction.z) * v + 1.0));
}

//standard voxel cone trace
vec4 voxel_cone_trace(texture3D probe, vec3 cell_size, vec3 pos, vec3 direction, float tan_half_angle, float max_distance, float p_bias) {
	float dist = p_bias;
	vec4 color = vec4(0.0);

	while (dist < max_distance && color.a < 0.95) {
		float diameter = max(1.0, 2.0 * tan_half_angle * dist);
		vec3 uvw_pos = (pos + dist * direction) * cell_size;
		float half_diameter = diameter * 0.5;
		//check if outside, then break
		if (any(greaterThan(abs(uvw_pos - 0.5), vec3(0.5f + half_diameter * cell_size)))) {
			break;
		}
		vec4 scolor = textureLod(sampler3D(probe, DEFAULT_SAMPLER_LINEAR_WITH_MIPMAPS_CLAMP), uvw_pos, log2(diameter));
		float a = (1.0 - color.a);
		color += a * scolor;
		dist += half_diameter;
	}

	return color;
}

vec4 voxel_cone_trace_45_degrees(texture3D probe, vec3 cell_size, vec3 pos, vec3 direction, float tan_half_angle, float max_distance, float p_bias) {
	float dist = p_bias;
	vec4 color = vec4(0.0);
	float radius = max(0.5, tan_half_angle * dist);
	float lod_level = log2(radius * 2.0);

	while (dist < max_distance && color.a < 0.95) {
		vec3 uvw_pos = (pos + dist * direction) * cell_size;

		//check if outside, then break
		if (any(greaterThan(abs(uvw_pos - 0.5), vec3(0.5f + radius * cell_size)))) {
			break;
		}
		vec4 scolor = textureLod(sampler3D(probe, DEFAULT_SAMPLER_LINEAR_WITH_MIPMAPS_CLAMP), uvw_pos, lod_level);
		lod_level += 1.0;

		float a = (1.0 - color.a);
		scolor *= a;
		color += scolor;
		dist += radius;
		radius = max(0.5, tan_half_angle * dist);
	}

	return color;
}

void voxel_gi_compute(uint index, vec3 position, vec3 normal, vec3 ref_vec, mat3 normal_xform, float roughness, vec3 ambient, vec3 environment, inout vec4 out_spec, inout vec4 out_diff) {
	position = (voxel_gi_instances.data[index].xform * vec4(position, 1.0)).xyz;
	ref_vec = normalize((voxel_gi_instances.data[index].xform * vec4(ref_vec, 0.0)).xyz);
	normal = normalize((voxel_gi_instances.data[index].xform * vec4(normal, 0.0)).xyz);

	position += normal * voxel_gi_instances.data[index].normal_bias;

	//this causes corrupted pixels, i have no idea why..
	if (any(bvec2(any(lessThan(position, vec3(0.0))), any(greaterThan(position, voxel_gi_instances.data[index].bounds))))) {
		return;
	}

	vec3 blendv = abs(position / voxel_gi_instances.data[index].bounds * 2.0 - 1.0);
	float blend = clamp(1.0 - max(blendv.x, max(blendv.y, blendv.z)), 0.0, 1.0);
	//float blend=1.0;

	float max_distance = length(voxel_gi_instances.data[index].octree_size);
	vec3 cell_size = 1.0 / voxel_gi_instances.data[index].octree_size;

	//radiance

#define MAX_CONE_DIRS 4

	vec3 cone_dirs[MAX_CONE_DIRS] = vec3[](
			vec3(0.707107, 0.0, 0.707107),
			vec3(0.0, 0.707107, 0.707107),
			vec3(-0.707107, 0.0, 0.707107),
			vec3(0.0, -0.707107, 0.707107));

	float cone_weights[MAX_CONE_DIRS] = float[](0.25, 0.25, 0.25, 0.25);
	float cone_angle_tan = 0.98269;

	vec3 light = vec3(0.0);

	for (int i = 0; i < MAX_CONE_DIRS; i++) {
		vec3 dir = normalize((voxel_gi_instances.data[index].xform * vec4(normal_xform * cone_dirs[i], 0.0)).xyz);

		vec4 cone_light = voxel_cone_trace_45_degrees(voxel_gi_textures[index], cell_size, position, dir, cone_angle_tan, max_distance, voxel_gi_instances.data[index].bias);

		if (voxel_gi_instances.data[index].blend_ambient) {
			cone_light.rgb = mix(ambient, cone_light.rgb, min(1.0, cone_light.a / 0.95));
		}

		light += cone_weights[i] * cone_light.rgb;
	}

	light *= voxel_gi_instances.data[index].dynamic_range * voxel_gi_instances.data[index].exposure_normalization;
	out_diff += vec4(light * blend, blend);

	//irradiance
	vec4 irr_light = voxel_cone_trace(voxel_gi_textures[index], cell_size, position, ref_vec, tan(roughness * 0.5 * M_PI * 0.99), max_distance, voxel_gi_instances.data[index].bias);
	if (voxel_gi_instances.data[index].blend_ambient) {
		irr_light.rgb = mix(environment, irr_light.rgb, min(1.0, irr_light.a / 0.95));
	}
	irr_light.rgb *= voxel_gi_instances.data[index].dynamic_range * voxel_gi_instances.data[index].exposure_normalization;
	//irr_light=vec3(0.0);

	out_spec += vec4(irr_light.rgb * blend, blend);
}

vec2 octahedron_wrap(vec2 v) {
	vec2 signVal;
	signVal.x = v.x >= 0.0 ? 1.0 : -1.0;
	signVal.y = v.y >= 0.0 ? 1.0 : -1.0;
	return (1.0 - abs(v.yx)) * signVal;
}

vec2 octahedron_encode(vec3 n) {
	// https://twitter.com/Stubbesaurus/status/937994790553227264
	n /= (abs(n.x) + abs(n.y) + abs(n.z));
	n.xy = n.z >= 0.0 ? n.xy : octahedron_wrap(n.xy);
	n.xy = n.xy * 0.5 + 0.5;
	return n.xy;
}

#define PROBE_CELLS 8
#define OCC16_DISTANCE_MAX 256.0
#define ROUGHNESS_TO_REFLECTION_TRESHOOLD 0.2
#define LIGHTPROBE_OCT_SIZE HDDAGI_OCT_SIZE

ivec3 modi(ivec3 value, ivec3 p_y) {
	return mix(value % p_y, p_y - ((abs(value) - ivec3(1)) % p_y) - 1, lessThan(sign(value), ivec3(0)));
}

ivec2 probe_to_tex(ivec3 local_probe, int p_cascade) {
	ivec3 cell = modi(hddagi.cascades[p_cascade].region_world_offset + local_probe, hddagi.probe_axis_size);
	return cell.xy + ivec2(0, cell.z * int(hddagi.probe_axis_size.y));
}

vec3 hddagi_dense_sh_eval(ivec3 dense_probe, int cascade, vec3 direction, bool cosine_convolved) {
	ivec3 dense_axis = hddagi.grid_size / 4 + ivec3(1);
	ivec3 world_probe = hddagi.cascades[cascade].region_world_offset * 2 + dense_probe;
	ivec3 wrapped = abs(world_probe) % dense_axis;
	wrapped = mix(wrapped, (dense_axis - wrapped) % dense_axis, lessThan(world_probe, ivec3(0)));
	ivec2 tile = ivec2(wrapped.x * 10, wrapped.y + wrapped.z * dense_axis.y);
	vec3 n = normalize(direction);
	float x = n.x;
	float y = n.y;
	float z = n.z;
	float basis[9] = float[9](0.2820947918, 0.4886025119 * y, 0.4886025119 * z, 0.4886025119 * x, 1.0925484306 * x * y, 1.0925484306 * y * z, 0.3153915653 * (3.0 * z * z - 1.0), 1.0925484306 * x * z, 0.5462742153 * (x * x - y * y));
	vec3 result = vec3(0.0);
	for (int coefficient = 0; coefficient < 9; coefficient++) {
		float convolution = cosine_convolved ? (coefficient == 0 ? 1.0 : (coefficient < 4 ? 2.0 / 3.0 : 0.25)) : 1.0;
		result += texelFetch(sampler2DArray(hddagi_dense_sh, SAMPLER_LINEAR_CLAMP), ivec3(tile + ivec2(coefficient, 0), cascade), 0).rgb * basis[coefficient] * convolution;
	}
	return max(result, vec3(0.0));
}

void sdfvoxel_gi_process(int cascade, vec3 cascade_pos, vec3 cam_pos, vec3 cam_normal, vec3 cam_specular_normal, float roughness, out vec3 diffuse_light, out vec3 specular_light) {
	vec3 posf = cascade_pos + cam_normal;
	ivec3 dense_axis = hddagi.grid_size / 4 + ivec3(1);
	vec3 dense_position = posf / 4.0;
	ivec3 dense_base = ivec3(floor(dense_position));
	vec3 dense_fraction = fract(dense_position);
	vec3 diffuse_accum = vec3(0.0);
	vec3 specular_accum = vec3(0.0);
	vec3 active_specular_accum = vec3(0.0);
	float weight_accum = 0.0;
	float active_specular_weight = 0.0;
	for (int i = 0; i < 8; i++) {
		ivec3 corner = (ivec3(i) >> ivec3(0, 1, 2)) & 1;
		float weight = (corner.x == 0 ? 1.0 - dense_fraction.x : dense_fraction.x) *
				(corner.y == 0 ? 1.0 - dense_fraction.y : dense_fraction.y) *
				(corner.z == 0 ? 1.0 - dense_fraction.z : dense_fraction.z);
		ivec3 dense_probe = clamp(dense_base + corner, ivec3(0), dense_axis - 1);
		vec3 dense_diffuse = hddagi_dense_sh_eval(dense_probe, cascade, cam_normal, true);
		vec3 dense_specular = hddagi_dense_sh_eval(dense_probe, cascade, cam_specular_normal, false);
		diffuse_accum += dense_diffuse * weight;
		specular_accum += dense_specular * weight;
		weight_accum += weight;
		uint dense_count = uint(dense_axis.x * dense_axis.y * dense_axis.z);
		uint active_slot = hddagi_active_slot_map.data[uint(cascade) * dense_count + uint(dense_probe.x + dense_axis.x * (dense_probe.y + dense_axis.y * dense_probe.z))];
		if (active_slot != 0xFFFFFFFFu) {
			uint slot_x = active_slot & 127u;
			uint slot_y = active_slot >> 7u;
			vec2 atlas_size = vec2(textureSize(sampler2D(hddagi_active_radiance, SAMPLER_LINEAR_CLAMP), 0));
			vec2 texel = (vec2(slot_x * 16u, slot_y * 16u) + hddagi_forward_active_equal_area_encode(normalize(cam_specular_normal)) * 16.0 + 0.5) / atlas_size;
			active_specular_accum += textureLod(sampler2D(hddagi_active_radiance, SAMPLER_LINEAR_CLAMP), texel, 0.0).rgb * weight;
			active_specular_weight += weight;
		}
	}
	diffuse_light = diffuse_accum / max(weight_accum, 1e-6);
	specular_light = (active_specular_weight > 1e-5 ? active_specular_accum / active_specular_weight : specular_accum / max(weight_accum, 1e-6));
}

void hddagi_process(vec3 vertex, vec3 normal, vec3 reflection, float roughness, out vec4 ambient_light, out vec4 reflection_light) {
	vertex.y *= hddagi.y_mult;
	normal.y *= hddagi.y_mult;
	reflection.y *= hddagi.y_mult;
	normal = normalize(normal);
	reflection = normalize(reflection);
	vec3 cam_pos = vertex;
	vec3 cam_normal = normal;
	int cascade = 0x7FFFFFFF;
	vec3 cascade_pos;
	for (int i = 0; i < hddagi.max_cascades; i++) {
		cascade_pos = (cam_pos - hddagi.cascades[i].position) * hddagi.cascades[i].to_cell;
		if (any(lessThan(cascade_pos, vec3(0.0))) || any(greaterThanEqual(cascade_pos, vec3(hddagi.grid_size)))) {
			continue;
		}
		cascade = i;
		break;
	}
	if (cascade < HDDAGI_MAX_CASCADES) {
		ambient_light = vec4(0, 0, 0, 1);
		reflection_light = vec4(0, 0, 0, 1);
		float blend;
		vec3 diffuse, specular;
		sdfvoxel_gi_process(cascade, cascade_pos, cam_pos, cam_normal, reflection, roughness, diffuse, specular);
		vec3 blend_from = ((vec3(hddagi.probe_axis_size) - 1) / 2.0);
		vec3 inner_pos = (cam_pos - hddagi.cascades[cascade].blend_position) * hddagi.cascades[cascade].to_probe;
		vec3 inner_dist = blend_from - abs(inner_pos);
		float min_d = min(inner_dist.x, min(inner_dist.y, inner_dist.z));
		blend = clamp(1.0 - smoothstep(0.5, 2.5, min_d), 0, 1);
		if (blend > 0.0) {
			if (cascade == hddagi.max_cascades - 1) {
				ambient_light.a = 1.0 - blend;
				reflection_light.a = 1.0 - blend;
			} else {
				vec3 diffuse2, specular2;
				cascade_pos = (cam_pos - hddagi.cascades[cascade + 1].position) * hddagi.cascades[cascade + 1].to_cell;
				sdfvoxel_gi_process(cascade + 1, cascade_pos, cam_pos, cam_normal, reflection, roughness, diffuse2, specular2);
				diffuse = mix(diffuse, diffuse2, blend);
				specular = mix(specular, specular2, blend);
			}
		}
		ambient_light.rgb = diffuse * hddagi.energy;
		reflection_light.rgb = specular * hddagi.energy;
	} else {
		ambient_light = vec4(0);
		reflection_light = vec4(0);
	}
}
