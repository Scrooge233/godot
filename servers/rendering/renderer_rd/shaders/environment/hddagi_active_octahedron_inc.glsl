#ifndef HDDAGI_ACTIVE_OCTAHEDRON_INC_GLSL
#define HDDAGI_ACTIVE_OCTAHEDRON_INC_GLSL

const float HDDAGI_ACTIVE_PI = 3.14159265358979323846;

float hddagi_active_sign_not_zero(float value) {
	return value >= 0.0 ? 1.0 : -1.0;
}

vec3 hddagi_active_equal_area_to_direction(vec2 st) {
	vec2 uv = st * 2.0 - 1.0;
	float signed_distance = 1.0 - (abs(uv.x) + abs(uv.y));
	float radius = 1.0 - abs(signed_distance);
	float phi = radius > 1e-6 ? ((abs(uv.y) - abs(uv.x)) / radius + 1.0) * (HDDAGI_ACTIVE_PI * 0.25) : 0.0;
	float y = hddagi_active_sign_not_zero(signed_distance) * (1.0 - radius * radius);
	float tangent = radius * sqrt(max(0.0, 2.0 - radius * radius));
	return vec3(hddagi_active_sign_not_zero(uv.x) * cos(phi) * tangent, y, hddagi_active_sign_not_zero(uv.y) * sin(phi) * tangent);
}

vec2 hddagi_active_equal_area_encode(vec3 direction) {
	float x = abs(direction.x);
	float z = abs(direction.z);
	float radius = sqrt(max(0.0, 1.0 - abs(direction.y)));
	float major = max(x, z);
	float ratio = major > 0.0 ? min(x, z) / major : 0.0;
	float phi = atan(ratio) * (2.0 / HDDAGI_ACTIVE_PI);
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
	return vec2(0.5 * (hddagi_active_sign_not_zero(direction.x) * u + 1.0), 0.5 * (hddagi_active_sign_not_zero(direction.z) * v + 1.0));
}

#endif
