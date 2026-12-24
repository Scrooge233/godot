/**************************************************************************/
/*  gi_hddagi_debug.cpp                                                   */
/**************************************************************************/
/*                         This file is part of:                          */
/*                             GODOT ENGINE                               */
/*                        https://godotengine.org                         */
/**************************************************************************/
/* Copyright (c) 2014-present Godot Engine contributors (see AUTHORS.md). */
/* Copyright (c) 2007-2014 Juan Linietsky, Ariel Manzur.                  */
/*                                                                        */
/* Permission is hereby granted, free of charge, to any person obtaining  */
/* a copy of this software and associated documentation files (the        */
/* "Software"), to deal in the Software without restriction, including    */
/* without limitation the rights to use, copy, modify, merge, publish,    */
/* distribute, sublicense, and/or sell copies of the Software, and to     */
/* permit persons to whom the Software is furnished to do so, subject to  */
/* the following conditions:                                              */
/*                                                                        */
/* The above copyright notice and this permission notice shall be         */
/* included in all copies or substantial portions of the Software.        */
/*                                                                        */
/* THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,        */
/* EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF     */
/* MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. */
/* IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY   */
/* CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,   */
/* TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE      */
/* SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.                 */
/**************************************************************************/

#include "servers/rendering/renderer_rd/effects/copy_effects.h"
#include "servers/rendering/renderer_rd/environment/gi.h"
#include "core/config/project_settings.h"
#include "servers/rendering/renderer_rd/storage_rd/material_storage.h"
#include "servers/rendering/renderer_rd/storage_rd/render_scene_buffers_rd.h"
#include "servers/rendering/renderer_rd/storage_rd/texture_storage.h"
#include "servers/rendering/renderer_rd/uniform_set_cache_rd.h"

using namespace RendererRD;

void GI::HDDAGI::debug_draw(Ref<RenderSceneBuffersRD> p_render_buffers, const Projection *p_projections, const Vector3 *p_eye_offsets, const Transform3D &p_transform) {
	ERR_FAIL_COND(p_render_buffers.is_null());
	const uint32_t view_count = p_render_buffers->get_view_count();
	ERR_FAIL_COND(view_count == 0 || view_count > 2);
	const Size2i size = p_render_buffers->get_internal_size();
	const RID sampler = MaterialStorage::get_singleton()->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_LINEAR, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED);

	RD::get_singleton()->draw_command_begin_label("Debug HDDAGI Voxels");
	for (uint32_t v = 0; v < view_count; v++) {
		RID uniform_set = UniformSetCacheRD::get_singleton()->get_cache(
				gi->hddagi_shader.debug_shader_version, 0,
				RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 1, voxel_bits_tex),
				RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 2, voxel_region_tex),
				RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 3, voxel_data),
				RD::Uniform(RD::UNIFORM_TYPE_SAMPLER, 4, sampler),
				RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 5, voxel_page_table),
				RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 6, cascades_ubo),
				RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 7, p_render_buffers->get_internal_texture(v)));

		HDDAGIShader::DebugPushConstant push_constant = {};
		push_constant.max_cascades = cascades.size();
		push_constant.y_mult = y_mult;

		const Projection inverse = p_projections[v].inverse();
		const Vector3 near_origin = inverse.xform(Vector3(-1, -1, -1));
		const Vector3 near_x = inverse.xform(Vector3(1, -1, -1)) - near_origin;
		const Vector3 near_y = inverse.xform(Vector3(-1, 1, -1)) - near_origin;
		const bool orthogonal = p_projections[v].is_orthogonal();
		const Vector3 ray_origin = p_transform.xform(p_eye_offsets[v] + (orthogonal ? near_origin : Vector3()));
		const Vector3 ray_direction = p_transform.basis.xform(orthogonal ? Vector3(0, 0, -1) : near_origin);
		const Vector3 ray_x = p_transform.basis.xform(near_x);
		const Vector3 ray_y = p_transform.basis.xform(near_y);
		for (int axis = 0; axis < 3; axis++) {
			push_constant.grid_size[axis] = cascade_size[axis];
			push_constant.ray_origin[axis] = ray_origin[axis];
			push_constant.ray_direction[axis] = ray_direction[axis];
			push_constant.ray_x[axis] = orthogonal ? 0.0f : ray_x[axis];
			push_constant.ray_y[axis] = orthogonal ? 0.0f : ray_y[axis];
			push_constant.origin_x[axis] = orthogonal ? ray_x[axis] : 0.0f;
			push_constant.origin_y[axis] = orthogonal ? ray_y[axis] : 0.0f;
		}

		RD::ComputeListID compute_list = RD::get_singleton()->compute_list_begin();
		RD::get_singleton()->compute_list_bind_compute_pipeline(compute_list, gi->hddagi_shader.debug_pipeline);
		RD::get_singleton()->compute_list_bind_uniform_set(compute_list, uniform_set, 0);
		RD::get_singleton()->compute_list_set_push_constant(compute_list, &push_constant, sizeof(push_constant));
		RD::get_singleton()->compute_list_dispatch_threads(compute_list, size.x, size.y, 1);
		RD::get_singleton()->compute_list_end();
	}

	TextureStorage *texture_storage = TextureStorage::get_singleton();
	const RID render_target = p_render_buffers->get_render_target();
	const Size2i target_size = texture_storage->render_target_get_size(render_target);
	CopyEffects::get_singleton()->copy_to_fb_rect(p_render_buffers->get_internal_texture(), texture_storage->render_target_get_rd_framebuffer(render_target), Rect2i(Point2i(), target_size), true, false, false, false, RID(), view_count > 1);
	RD::get_singleton()->draw_command_end_label();
}

void GI::HDDAGI::debug_probes(RID p_framebuffer, uint32_t p_view_count, const Projection *p_camera_with_transforms) {
	ERR_FAIL_COND(p_view_count == 0 || p_view_count > 2);
	if (cascades.is_empty() || dense_sh_data.is_null() || active_radiance_data.is_null()) {
		return;
	}
	const HDDAGIShader::ProbeDebugMode mode = p_view_count > 1 ? HDDAGIShader::PROBE_DEBUG_PROBES_MULTIVIEW : HDDAGIShader::PROBE_DEBUG_PROBES;
	if (gi->hddagi_shader.debug_probes_shader_version[mode].is_null()) {
		return;
	}

	HDDAGIShader::DebugProbesSceneData scene_data = {};
	if (debug_probes_scene_data_ubo.is_null()) {
		debug_probes_scene_data_ubo = RD::get_singleton()->uniform_buffer_create(sizeof(scene_data));
	}
	for (uint32_t v = 0; v < p_view_count; v++) {
		MaterialStorage::store_camera(p_camera_with_transforms[v], scene_data.projection[v]);
	}
	RD::get_singleton()->buffer_update(debug_probes_scene_data_ubo, 0, sizeof(scene_data), &scene_data);

	HDDAGIShader::DebugProbesPushConstant push_constant = {};
	constexpr uint32_t BAND_POINTS = 16;
	constexpr uint32_t BAND_POWER = 4;
	push_constant.band_power = BAND_POWER;
	push_constant.sections_in_band = (BAND_POINTS / 2) - 1;
	push_constant.band_mask = BAND_POINTS - 2;
	push_constant.section_arc = Math::TAU / float(push_constant.sections_in_band);
	push_constant.y_mult = y_mult;
	const Vector3i probe_axis_count = cascade_size / int(dense_probe_stride) + Vector3i(1, 1, 1);
	for (int axis = 0; axis < 3; axis++) {
		push_constant.grid_size[axis] = cascade_size[axis];
		push_constant.probe_axis_size[axis] = probe_axis_count[axis];
	}

	push_constant.dense_probe_stride = dense_probe_stride;
	push_constant.probe_radius = MIN(0.12f, cascades[0].cell_size * float(dense_probe_stride) * 0.15f);
	push_constant.pad3[0] = active_probe_frame;
	const uint32_t total_points = push_constant.sections_in_band * BAND_POINTS;
	const uint32_t dense_probe_count = probe_axis_count.x * probe_axis_count.y * probe_axis_count.z;
	Vector<uint32_t> probe_states;
	probe_states.resize(dense_probe_count * 2);
	uint32_t *states = probe_states.ptrw();
	for (uint32_t index = 0; index < dense_probe_count; index++) {
		const uint32_t slot = active_slot_map[index];
		states[index * 2] = slot;
		uint32_t flags = 0;
		if (slot < uint32_t(active_slots.size())) {
			const ActiveProbeSlot &probe = active_slots[slot];
			flags = 1u; // Registered in the active atlas.
			if (!probe.initialized) { // Pending initialization must not read a recycled slot.
				flags |= 2u;
				uint32_t age = active_probe_frame - 1u - probe.last_update;
				if (age < 8u) {
					flags |= (8u - age) << 8u;
				}
			}
		}
		states[index * 2 + 1] = flags;
	}
	const uint32_t state_bytes = probe_states.size() * sizeof(uint32_t);
	if (debug_probes_state_buffer.is_null()) {
		debug_probes_state_buffer = RD::get_singleton()->storage_buffer_create(state_bytes);
	}
	RD::get_singleton()->buffer_update(debug_probes_state_buffer, 0, state_bytes, probe_states.ptr());
	RID uniform_set = UniformSetCacheRD::get_singleton()->get_cache(
			gi->hddagi_shader.debug_probes_shader_version[mode], 0,
			RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 1, cascades_ubo),
			RD::Uniform(RD::UNIFORM_TYPE_SAMPLER, 3, MaterialStorage::get_singleton()->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_LINEAR, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED)),
			RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 4, debug_probes_scene_data_ubo),
			RD::Uniform(RD::UNIFORM_TYPE_TEXTURE, 5, dense_sh_data),
			RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 6, debug_probes_state_buffer),
			RD::Uniform(RD::UNIFORM_TYPE_TEXTURE, 8, active_radiance_data),
			RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 9, active_slot_map_buffer),
			RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 10, active_select_states_buffer));

	RD::get_singleton()->draw_command_begin_label("Debug HDDAGI Dense SH and Active World Probes");
	RD::DrawListID draw_list = RD::get_singleton()->draw_list_begin(p_framebuffer);
	RD::get_singleton()->draw_list_bind_render_pipeline(draw_list, gi->hddagi_shader.debug_probes_pipeline[mode].get_render_pipeline(RD::INVALID_FORMAT_ID, RD::get_singleton()->framebuffer_get_format(p_framebuffer)));
	RD::get_singleton()->draw_list_bind_uniform_set(draw_list, uniform_set, 0);
	RD::get_singleton()->draw_list_set_push_constant(draw_list, &push_constant, sizeof(push_constant));
	RD::get_singleton()->draw_list_draw(draw_list, false, dense_probe_count, total_points);
	RD::get_singleton()->draw_list_end();
	RD::get_singleton()->draw_command_end_label();
}

void GI::HDDAGI::debug_screen_probes(Ref<RenderSceneBuffersRD> p_render_buffers, bool p_show_coverage) {
	ERR_FAIL_COND(p_render_buffers.is_null());
	const uint32_t view_count = p_render_buffers->get_view_count();
	ERR_FAIL_COND(view_count == 0 || view_count > RendererSceneRender::MAX_RENDER_VIEWS);
	RD *rd = RD::get_singleton();
	const Size2i screen_size = p_render_buffers->get_internal_size();
	const StringName debug_scope = SNAME("hddagi_screen_probe_debug");
	const StringName trace_scope = RB_SCOPE_HDDAGI_SCREEN_PROBE_TRACE;
	const uint32_t debug_usage = RD::TEXTURE_USAGE_STORAGE_BIT | RD::TEXTURE_USAGE_SAMPLING_BIT | RD::TEXTURE_USAGE_CAN_COPY_TO_BIT;
	bool debug_output_matches = p_render_buffers->has_texture(debug_scope, RB_TEX_HDDAGI_SCREEN_PROBE_DEBUG_OUTPUT);
	if (debug_output_matches) {
		const RD::TextureFormat format = p_render_buffers->get_texture_format(debug_scope, RB_TEX_HDDAGI_SCREEN_PROBE_DEBUG_OUTPUT);
		debug_output_matches = format.format == RD::DATA_FORMAT_R16G16B16A16_SFLOAT && format.width == uint32_t(screen_size.x) && format.height == uint32_t(screen_size.y) && format.array_layers == view_count && p_render_buffers->get_texture(debug_scope, RB_TEX_HDDAGI_SCREEN_PROBE_DEBUG_OUTPUT).is_valid();
	}
	if (!debug_output_matches) {
		if (p_render_buffers->has_texture(debug_scope, RB_TEX_HDDAGI_SCREEN_PROBE_DEBUG_OUTPUT)) {
			const bool has_coverage = p_render_buffers->has_texture(debug_scope, RB_TEX_HDDAGI_SCREEN_PROBE_COVERAGE);
			RD::TextureFormat coverage_format;
			if (has_coverage) {
				coverage_format = p_render_buffers->get_texture_format(debug_scope, RB_TEX_HDDAGI_SCREEN_PROBE_COVERAGE);
			}
			p_render_buffers->clear_context(debug_scope);
			if (has_coverage) {
				p_render_buffers->create_texture(debug_scope, RB_TEX_HDDAGI_SCREEN_PROBE_COVERAGE, coverage_format.format, RD::TEXTURE_USAGE_STORAGE_BIT | RD::TEXTURE_USAGE_SAMPLING_BIT, RD::TEXTURE_SAMPLES_1, Size2i(coverage_format.width, coverage_format.height), coverage_format.array_layers);
			}
		}
		p_render_buffers->create_texture(debug_scope, RB_TEX_HDDAGI_SCREEN_PROBE_DEBUG_OUTPUT, RD::DATA_FORMAT_R16G16B16A16_SFLOAT, debug_usage, RD::TEXTURE_SAMPLES_1, screen_size, view_count);
	}
	const RID debug_output = p_render_buffers->get_texture(debug_scope, RB_TEX_HDDAGI_SCREEN_PROBE_DEBUG_OUTPUT);
	const bool show_trace_source = p_show_coverage;
	const bool valid = screen_probe_history_initialized && (!p_show_coverage || screen_probe_trace_source_valid) && p_render_buffers->has_texture(RB_SCOPE_HDDAGI_SCREEN_PROBES, RB_TEX_HDDAGI_SCREEN_PROBE_DIRECTIONAL_AMBIENT) &&
			p_render_buffers->has_texture(RB_SCOPE_HDDAGI_SCREEN_PROBES, RB_TEX_HDDAGI_SCREEN_PROBE_SURFACE) &&
			p_render_buffers->has_texture(RB_SCOPE_HDDAGI_SCREEN_PROBES, RB_TEX_HDDAGI_SCREEN_PROBE_DIRECTIONAL_RADIANCE) &&
			(show_trace_source ? p_render_buffers->has_texture(trace_scope, RB_TEX_HDDAGI_SCREEN_PROBE_TRACE_SOURCE_COUNTS) : p_render_buffers->has_texture(debug_scope, RB_TEX_HDDAGI_SCREEN_PROBE_COVERAGE)) && debug_output.is_valid();
	const int probe_size = CLAMP(GLOBAL_GET_CACHED(int, "rendering/global_illumination/hddagi/screen_probe_spacing"), 16, 32);
	const Size2i probe_count((screen_size.x + probe_size - 1) / probe_size, (screen_size.y + probe_size - 1) / probe_size);
	const bool adaptive = p_render_buffers->has_texture(RB_SCOPE_HDDAGI_SCREEN_PROBES, RB_TEX_HDDAGI_SCREEN_PROBE_ADAPTIVE_TILES) &&
			p_render_buffers->get_texture_format(RB_SCOPE_HDDAGI_SCREEN_PROBES, RB_TEX_HDDAGI_SCREEN_PROBE_SURFACE).height > uint32_t(probe_count.y);
	const uint32_t adaptive_variant = (show_trace_source ? 2u : 0u) + (adaptive ? 1u : 0u);
	const RID pipeline = gi->hddagi_shader.screen_probe_debug_pipeline[adaptive_variant];
	const RID debug_shader = gi->hddagi_shader.screen_probe_debug_shader_version[adaptive_variant];
	const RID render_target = p_render_buffers->get_render_target();
	TextureStorage *texture_storage = TextureStorage::get_singleton();
	const RID framebuffer = texture_storage->render_target_get_rd_framebuffer(render_target);
	if (!valid || !pipeline.is_valid() || !debug_shader.is_valid()) {
		for (uint32_t v = 0; v < view_count; v++) {
			if (debug_output.is_valid()) {
				rd->texture_clear(p_render_buffers->get_texture_slice(debug_scope, RB_TEX_HDDAGI_SCREEN_PROBE_DEBUG_OUTPUT, v, 0), Color(0, 0, 0, 1), 0, 1, 0, 1);
			}
		}
		if (debug_output.is_valid()) {
			CopyEffects::get_singleton()->copy_to_fb_rect(debug_output, framebuffer, Rect2i(Point2i(), texture_storage->render_target_get_size(render_target)), false, false, false, false, RID(), view_count > 1);
		}
		return;
	}

	const RID sampler = MaterialStorage::get_singleton()->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_NEAREST, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED);
	const uint32_t history_slot = screen_probe_history_slot;
	const int quality = CLAMP(GLOBAL_GET_CACHED(int, "rendering/global_illumination/hddagi/quality"), 0, 2);
	const uint32_t diffuse_shift = quality == 0 ? 2u : (quality == 1 ? 1u : 0u);
	for (uint32_t v = 0; v < view_count; v++) {
		const uint32_t history_layer = v * 2u + history_slot;
		const RID surface = p_render_buffers->get_texture_slice(RB_SCOPE_HDDAGI_SCREEN_PROBES, RB_TEX_HDDAGI_SCREEN_PROBE_SURFACE, history_layer, 0);
		const RID radiance = p_render_buffers->get_texture_slice(RB_SCOPE_HDDAGI_SCREEN_PROBES, RB_TEX_HDDAGI_SCREEN_PROBE_DIRECTIONAL_RADIANCE, history_layer, 0);
		const RID ambient = p_render_buffers->get_texture_slice(RB_SCOPE_HDDAGI_SCREEN_PROBES, RB_TEX_HDDAGI_SCREEN_PROBE_DIRECTIONAL_AMBIENT, v, 0);
		const RID coverage = p_render_buffers->get_texture_slice(debug_scope, RB_TEX_HDDAGI_SCREEN_PROBE_COVERAGE, v, 0);
		const RID trace_source_counts = show_trace_source ? p_render_buffers->get_texture_slice(trace_scope, RB_TEX_HDDAGI_SCREEN_PROBE_TRACE_SOURCE_COUNTS, v, 0) : RID();
		const RID depth = p_render_buffers->get_depth_texture(v);
		const RID tiles = adaptive ? p_render_buffers->get_texture_slice(RB_SCOPE_HDDAGI_SCREEN_PROBES, RB_TEX_HDDAGI_SCREEN_PROBE_ADAPTIVE_TILES, history_layer, 0) : RID();
		if (!surface.is_valid() || !radiance.is_valid() || !ambient.is_valid() || (!show_trace_source && !coverage.is_valid()) || (show_trace_source && !trace_source_counts.is_valid()) || !depth.is_valid() || (adaptive && !tiles.is_valid())) {
			rd->texture_clear(p_render_buffers->get_texture_slice(debug_scope, RB_TEX_HDDAGI_SCREEN_PROBE_DEBUG_OUTPUT, v, 0), Color(0, 0, 0, 1), 0, 1, 0, 1);
			continue;
		}
		LocalVector<RD::Uniform> uniforms = {
			RD::Uniform(RD::UNIFORM_TYPE_TEXTURE, 0, ambient),
			RD::Uniform(RD::UNIFORM_TYPE_TEXTURE, 1, coverage),
			RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 2, surface),
			RD::Uniform(RD::UNIFORM_TYPE_TEXTURE, 4, depth),
			RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 5, p_render_buffers->get_texture_slice(debug_scope, RB_TEX_HDDAGI_SCREEN_PROBE_DEBUG_OUTPUT, v, 0)),
			RD::Uniform(RD::UNIFORM_TYPE_SAMPLER, 6, sampler),
			RD::Uniform(RD::UNIFORM_TYPE_TEXTURE, 8, radiance),
		};
		if (adaptive) {
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 3, tiles));
		}
		if (show_trace_source) {
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 7, trace_source_counts));
		}
		RID uniform_set = UniformSetCacheRD::get_singleton()->get_cache_vec(debug_shader, 0, uniforms);
		HDDAGIShader::ScreenProbeDebugPushConstant push_constant = {};
		push_constant.screen_size[0] = screen_size.x;
		push_constant.screen_size[1] = screen_size.y;
		push_constant.probe_count[0] = probe_count.x;
		push_constant.probe_count[1] = probe_count.y;
		push_constant.probe_size = probe_size;
		push_constant.diffuse_shift = diffuse_shift;
		push_constant.mode = p_show_coverage ? 1u : 0u;
		push_constant.pad = history_layer;
		RD::ComputeListID compute_list = rd->compute_list_begin();
		rd->compute_list_bind_compute_pipeline(compute_list, pipeline);
		rd->compute_list_bind_uniform_set(compute_list, uniform_set, 0);
		rd->compute_list_set_push_constant(compute_list, &push_constant, sizeof(push_constant));
		rd->compute_list_dispatch_threads(compute_list, screen_size.x, screen_size.y, 1);
		rd->compute_list_end();
	}
	CopyEffects::get_singleton()->copy_to_fb_rect(debug_output, framebuffer, Rect2i(Point2i(), texture_storage->render_target_get_size(render_target)), false, false, false, false, RID(), view_count > 1);
}
