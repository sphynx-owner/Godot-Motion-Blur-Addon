#[compute]
#version 450

// ENGINE_VERSION

#define FLT_MAX 3.402823466e+38
#define FLT_MIN 1.175494351e-38
#define PIXEL_RADIUS_SQUARED 0.25

// Arrived at via experimentation. Using dot-product operation
// on sub-1-length velocities squares their length, and it ends
// up very small. Since this value is also used to distinguish
// static from dynamic elements, we don't want it to be too permissive
// as it may allow static geometry whose extracted object velocity is
// the result of precision errors.
#define UV_CHANGE_EPSILON 0.00001

#define LENGTH_SQUARED(vec) dot((vec), (vec))

layout(set = 0, binding = 0) uniform sampler2D depth_sampler;
layout(set = 0, binding = 1) uniform sampler2D vector_sampler;
layout(rgba16f, set = 0, binding = 2) uniform writeonly image2D vector_output;
// DEBUG_UNIFORMS

#define MAX_VIEWS 2

#define view_mat3x4_to_mat4(matrix) transpose(mat4(matrix[0], matrix[1], matrix[2], vec4(0.0, 0.0, 0.0, 1.0)))

#define sharp_step(lower, upper, x) clamp((x - lower) / (upper - lower), 0, 1)

#define clamp_length(vec, length_vec, max_length) vec *= max_length / max(max_length, length(length_vec))

#define uv_to_ndc(uv) uv * 2.0 - 1.0

#define ndc_to_uv(ndc) ndc * 0.5 + 0.5

struct SceneData {
	mat4 projection_matrix;
	mat4 inv_projection_matrix;
	mat3x4 inv_view_matrix;
	mat3x4 view_matrix;

#ifdef USE_DOUBLE_PRECISION
	vec4 inv_view_precision;
#endif


	// only used for multiview
	mat4 projection_matrix_view[MAX_VIEWS];
	mat4 inv_projection_matrix_view[MAX_VIEWS];
	vec4 eye_offset[MAX_VIEWS];

	// Used for billboards to cast correct shadows.
	mat4 main_cam_inv_view_matrix;

	vec2 viewport_size;
	vec2 screen_pixel_size;

	// Use vec4s because std140 doesn't play nice with vec2s, z and w are wasted.
	vec4 directional_penumbra_shadow_kernel[32];
	vec4 directional_soft_shadow_kernel[32];
	vec4 penumbra_shadow_kernel[32];
	vec4 soft_shadow_kernel[32];

	vec2 shadow_atlas_pixel_size;
	vec2 directional_shadow_pixel_size;
 
	float radiance_pixel_size;
	float radiance_border_size;
	vec2 reflection_atlas_border_size;

	uint directional_light_count;
	float dual_paraboloid_side;
	float z_far;
	float z_near;

	float roughness_limiter_amount;
	float roughness_limiter_limit;
	float opaque_prepass_threshold;
	uint flags;

	mat3 radiance_inverse_xform;

	vec4 ambient_light_color_energy;

#if defined(ENGINE_VERSION_4_8)
	vec3 reflection_color;
	uint pad;
#endif

	float ambient_color_sky_mix;
	float fog_density;
	float fog_height;
	float fog_height_density;

	float fog_depth_curve;
	float fog_depth_begin;
	float fog_depth_end;
	float fog_sun_scatter;

	vec3 fog_light_color;
	float fog_aerial_perspective;

	float time;
	float taa_frame_count;
	vec2 taa_jitter;

	float emissive_exposure_normalization;
	float IBL_exposure_normalization;
	uint camera_visible_layers;
	float pass_alpha_multiplier;
};

layout(set = 0, binding = 3, std140) uniform SceneDataBlock {
	SceneData data;
	SceneData prev_data;
}
scene;

layout(push_constant, std430) uniform Params {
	float rotation_velocity_multiplier;
	float movement_velocity_multiplier;
	float object_velocity_multiplier;
	float activation_threshold;

	float activation_smoothing;
	float support_fsr2;
	float motion_blur_intensity;
	float tile_size;

	float framerate_normalization_factor;
	float pad1;
	float pad2;
	float pad3;
}
params;

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

void main() {
	ivec2 render_size = ivec2(textureSize(vector_sampler, 0));

	ivec2 uvi = ivec2(gl_GlobalInvocationID.xy);
	
	if ((uvi.x >= render_size.x) || (uvi.y >= render_size.y)) {
		return;
	}

	SceneData scene_data = scene.data;

	SceneData previous_scene_data = scene.prev_data;

	vec2 uvn = vec2(uvi + vec2(0.5) + vec2(0, -0.1)) / render_size;

	// We get the view-space position at the pixel
	// ---------------------------------------------------
	float depth = texelFetch(depth_sampler, uvi, 0).x;

	vec4 view_position = scene_data.inv_projection_matrix * vec4(uv_to_ndc(uvn), depth, 1.0);

	view_position.xyz /= view_position.w;
	// ---------------------------------------------------

	// We derive a current_uv which we can compare against our manually extracted UVs.
	vec3 current_uv = vec3(uvn, depth);

	mat4 inv_view_matrix = view_mat3x4_to_mat4(scene_data.inv_view_matrix);

	// per https://github.com/godotengine/godot/pull/93108, the translation on the inverse view matrix
	// is negated on double precision builds.
#ifdef USE_DOUBLE_PRECISION
	inv_view_matrix[3].xyz = -inv_view_matrix[3].xyz;
#endif
	
	// We take the view position, transform it to a world position, and then back to a view position using the past view matrix, resulting in an estimation of where the pixel
	// was last frame. This estimation only works for static environment. It breaks for moving objects.
	// ---------------------------------------------------
	vec4 world_position = inv_view_matrix * vec4(view_position.xyz, 1.0);

	mat4 prev_view_matrix = view_mat3x4_to_mat4(previous_scene_data.view_matrix);

	vec4 view_past_position = prev_view_matrix * vec4(world_position.xyz, 1.0);
	// ---------------------------------------------------

	// We extract a UV and depth change
	// ---------------------------------------------------
	vec4 view_past_ndc = previous_scene_data.projection_matrix * view_past_position;

	view_past_ndc.xyz /= view_past_ndc.w;

	vec3 past_uv = vec3(ndc_to_uv(view_past_ndc.xy), view_past_ndc.z);

	vec4 view_past_ndc_cache = view_past_ndc;

	vec3 camera_uv_change = past_uv - current_uv;
	// ---------------------------------------------------

	// We do a similar process, but this time only using the rotation part of the view matrices,
	// resulting in the part of the UV change that was caused by the rotation between frames.
	// ---------------------------------------------------
	world_position = mat4(mat3(inv_view_matrix)) * vec4(view_position.xyz, 1.0);

	view_past_position = mat4(mat3(prev_view_matrix)) * vec4(world_position.xyz, 1.0);

	view_past_ndc = previous_scene_data.projection_matrix * view_past_position;

	view_past_ndc.xyz /= view_past_ndc.w;

	past_uv = vec3(ndc_to_uv(view_past_ndc.xy), view_past_ndc.z);

	vec3 camera_rotation_uv_change = past_uv - current_uv;
	// ---------------------------------------------------

	// By subtracting the rotation part of the UV change from the total UV change, we can arrive
	// at the UV change that was cause by the camera's movement.
	vec3 camera_movement_uv_change = camera_uv_change - camera_rotation_uv_change;

	// Get a velocity sample
	vec2 sampled_velocity = texelFetch(vector_sampler, uvi, 0).xy;

	// FSR2 alters the velocity buffer in a very specific way:
	// 1. Static geometry has its velocity replaced with a vec2(-1).
	if (params.support_fsr2 > 0.5) {
		if (sampled_velocity == vec2(-1)) {
			sampled_velocity = camera_uv_change.xy;
		}
	}

	/**
	In Godot, background and skyboxes do not write to the velocity buffer. However, our manually-extracted UV change uses the view-matrices and the depth buffer to generate equivalent velocities, and it works even when the depth is 0 (infinity/background). Assuming the skybox is always static (does not move on its own), the value we extracted can serve as the ground truth. We set the base velocity to that of the manually extracted vectors, and keep it if the depth is 0 (background depth). It's not currently possible, but in the future you may be able to write to the veolcity buffer without writing to the depth buffer, so I'm checking for non-zero velocity as well just to be safe.
	**/
	// ---------------------------------------------------
	vec3 base_velocity = camera_uv_change;

	if (depth > 0 || LENGTH_SQUARED(sampled_velocity * render_size) > PIXEL_RADIUS_SQUARED)
	{
		base_velocity.xy = sampled_velocity;
	}
	// ---------------------------------------------------

	// By subtracting the "original" UV change stored on base_velocity from the manuall-derived
	// camera UV change, we end up with the UV change that was caused by the object's motion
	vec3 object_uv_change = base_velocity - camera_uv_change;

	// If depth == 0 (skybox), or the objcet is not static (has some object uv change), clear z velocity.
	// The z velocity was manually extracted using view matrices and thus can only be safely assumed for static environment.
	// In the case of background pixels, it does not make much sense for them to have "depth velocity".
	if (depth == 0 || LENGTH_SQUARED(object_uv_change.xy) > UV_CHANGE_EPSILON) {
		base_velocity.z = 0;
		camera_rotation_uv_change.z = 0;
		camera_movement_uv_change.z = 0;
		object_uv_change.z = 0;
	}

	// This is a heuristic I came up with. Simply scaling down individual components of the original velocity
	// can yield unintuivite results if those components are large but cancel out. For example, if a camera is following
	// a speeding car, that car appears stationary in the camera's view, and so it's original velocity is small or zero.
	// However under the hood that velocity is comprized of a very large object movement component on the car, cancelled out
	// by the movement component of the camera that follows it. In that scenario, turning off just the object movement component would
	// uncover that hidden camera movement component, and we would see the car start blurring more instead of less.
	// The solution I stumbled across when trying to solve this issue, has proven to be more robust than expected.
	// The rule of thumb is that users that configure these velocity multipliers expect to REDUCE one or more aspects
	// that otherwise trigger motion blur. So intuitively, the final velocity that decides the motion blur amount should
	// be reduced or kept the same as the original velocity. Now, if all multipliers are set to lower than 1, we can 
	// adjust our expectations and say that we expect the final velocity to be no larger than the largest configured multiplier multiplied
	// by the original velocity. So if we have 0.2 object movement, 0.4 camera movement, and 0.1 camera rotation, we should not
	// see any velocity that's larger than 0.4 of the original velocity.
	// The same logic can be applied in the other direction. If the resulting velocity somehow collapses to a smaller value than the
	// minimum multiplier's fraction of the original velocity, we can fallback to such original velocity times the minimum multiplier.
	//
	// EDIT @sphynx-owner: added hierarcical approach that first handles the camera movement and object velocities as described above,
	// and then handles the result of that with the camera rotation.
	// This is done to handle a common case of moving reference frames, such as vehicle interior or 3d huds.
	// The general limitation with a uniform clamping for each component equally, is that when 2 components cancel each
	// other out perfectly, and we apply a multiplier to one of them which reveales the hidden vectors, it might saturate
	// the clamp, and since the clamping reverts to the pre-multiplier velocities, it uses the third, non-cancelled out component
	// to derive a fallback velocity, multiplied by the largest multiplier amongst the three. If that third component's
	// configured multiplier is much smaller, that means the third component appears to apply a lot more than the multiplier we
	// set for it.
	//
	// In a moving reference frame, such as inside a vehicle interior, the vehicle's motion cancells out with the camera movement
	// perfectly. The camera's rotation is also by default set to a very low value as recommended. If we then modify either the
	// camera movment or object movement multipliers so that they no longer cancel out, and the vehicle moves sufficiently fast,
	// an agnostic clamping system would revert to using the base velocity, which will be derived from mostly camera rotation, and
	// mutliply it by the largest multiplier, either the object or camera movment, leading to large camera rotation blur regardless
	// of the multiplier we set for it.
	//
	// Technically this issue could happen for any of the velocity components, and a truly agnostic solution might exist out there
	// to handle this pitfall for all of them equally. From my relatively short research I found this solution
	// to solve the biggest offender, being camera rotation in a moving reference frame, with little
	// additional complexity.
	// ---------------------------------------------------
	vec3 mov_obj = camera_movement_uv_change + object_uv_change;

	vec3 mul_mov_obj = camera_movement_uv_change * params.movement_velocity_multiplier + object_uv_change * params.object_velocity_multiplier;


	vec3 max_mov_obj = mov_obj * max(params.movement_velocity_multiplier, params.object_velocity_multiplier);

	vec3 min_mov_obj = mov_obj * min(params.movement_velocity_multiplier, params.object_velocity_multiplier);


	float mov_obj_length = LENGTH_SQUARED(mul_mov_obj.xy);


	if (mov_obj_length > LENGTH_SQUARED(max_mov_obj.xy)) {
		mul_mov_obj = max_mov_obj;
	}
	else if (mov_obj_length < LENGTH_SQUARED(min_mov_obj.xy)) {
		mul_mov_obj = min_mov_obj;
	}


	vec3 rot_mul_mov_obj = camera_rotation_uv_change + camera_movement_uv_change + object_uv_change;

	vec3 mul_rot_mov_obj = camera_rotation_uv_change * params.rotation_velocity_multiplier + mul_mov_obj;


	vec3 max_rot_mov_obj = rot_mul_mov_obj * max(params.rotation_velocity_multiplier, max(params.movement_velocity_multiplier, params.object_velocity_multiplier));

	vec3 min_rot_mov_obj = rot_mul_mov_obj * min(params.rotation_velocity_multiplier, min(params.movement_velocity_multiplier, params.object_velocity_multiplier));


	float mul_rot_mov_obj_length = LENGTH_SQUARED(mul_rot_mov_obj.xy);
	

	vec3 total_velocity = mul_rot_mov_obj;


	if (mul_rot_mov_obj_length > LENGTH_SQUARED(max_rot_mov_obj.xy)) {
		total_velocity = max_rot_mov_obj;
	}
	else if (mul_rot_mov_obj_length < LENGTH_SQUARED(min_rot_mov_obj.xy)) {
		total_velocity = min_rot_mov_obj;
	}
	// ---------------------------------------------------
	
	// Here is where we apply the velocity thresholds and the intensity, customized by the user. Note that we scale
	// the velocity's y component that's fed into the thresholds to counter the effects on aspect ratio on its perceived length.
	// Also note that we apply framerate normalization on the velocity fed to the thresholds. The point of the velocity
	// thresholds is to be aware of human's eye tracking capabilities, keeping eye-trackable objects crisp.
	// This revolve around the object's speed across the screen which is framerate-independent, meaning activation of the
	// blur should also be framerate-independent.
	float thresholds_multiplier = sharp_step(params.activation_threshold, params.activation_threshold + params.activation_smoothing, length(total_velocity.xy * vec2(float(render_size.x) / float(render_size.y), 1)) * params.framerate_normalization_factor * params.motion_blur_intensity);

	// If the previous position is happening behind the camera's near clip plane, which can happen when the camera moves backwards at high speed,
	// the w component of the projected vector would be negative, and the velocity vector would be flipped.
	// This happens with Godot's native motion vectors as well. We can detect this and flip them back, avoiding
	// crazy artifacts.
	total_velocity *= thresholds_multiplier * params.motion_blur_intensity * (view_past_ndc_cache.w < 0 ? -1 : 1);

	total_velocity.xy *= render_size;

	// Now we clamp the velocity magnitudes to the tile size. This avoids saturating tiles and
	// revealing the seams between them. It also tames the velocities in general, otherwise
	// causing abnoxious blurring at high movement speeds or at lower framerates.
	// We multiply the tile size by 2 because we blur the velocity
	// symmetrically forwards and backwards so its radius is half its magnitude.
	// NOTE @sphynx-owner: this clamp also handles the asymptotical behavior of near-clip-plane velocities.
	// ---------------------------------------------------
	clamp_length(total_velocity, total_velocity.xy, params.tile_size * 2);
	// ---------------------------------------------------

	// total_velocity up to this point was backwards, because it was derived using UV differences, which were vectors
	// pointing to the previous UV, meaning the velocity of the pixel is in the other direction.
	imageStore(vector_output, uvi, vec4(-total_velocity, depth));

// Ignore
#ifdef DEBUG
	imageStore(debug_2_image, uvi, vec4(texelFetch(depth_sampler, uvi, 0).x * 5));
	imageStore(debug_3_image, uvi, vec4(-sampled_velocity, 0.0, 0.0));
	imageStore(debug_4_image, uvi, vec4(abs(total_velocity.xy) / render_size, abs(-total_velocity.z) * 1000, depth));
	imageStore(debug_9_image, uvi, vec4(thresholds_multiplier, 0.0, 0.0, 0.0));
	imageStore(debug_11_image, uvi, vec4(
		clamp(length(camera_rotation_uv_change.xy) * 100, 0.0, 1.0),
		clamp(length(camera_movement_uv_change.xy) * 100, 0.0, 1.0),
		clamp(length(object_uv_change.xy) * 100, 0.0, 1.0),
		0.0
	));
#endif
}
