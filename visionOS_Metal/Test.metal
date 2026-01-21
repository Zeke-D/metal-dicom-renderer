//
//  Test.metal
//  visionOS_Metal
//
//  Created by Zeke D'Ascoli on 6/28/25.
//


#include <metal_stdlib>
#import "ShaderTypes.h"
using namespace metal;


typedef struct {
    float3 min;
    float3 max;
} BoundingBox;

typedef struct {
    float3 origin;
    float3 dir; // NORMALIZED direction of the ray
    float3 dir_inv; // precomputed helper
} Ray;

typedef struct {
    float4 position [[position]];
    float2 uv;
    uint viewport [[viewport_array_index]];
    float3 ray_dir;
    float3 cam_pos;
    BoundingBox scan_box; // TODO: array?
    Ray ray;
    float time;
    float2 depth_range;
    
    DicomControls dicom_controls;
} VertexOut;

typedef struct Hit_s {
    float enter; // coefficient of near ray intersection
    float exit;  // coefficient of far ray intersection
} Hit;

// takes the origin, normalized ray dir, and box describing the
// based on https://how-to-3d.twodee.org/interaction/ray-box-intersection.html
Hit intersect(Ray ray, BoundingBox box) {
    float tmin = -1000.0;
    float tmax =  1000.0;
    for (int d = 0; d < 3; d++) {
        float t1 = (box.min[d] - ray.origin[d]) / ray.dir[d];
        float t2 = (box.max[d] - ray.origin[d]) / ray.dir[d];
        tmin = max(tmin, min(t1, t2));
        tmax = min(tmax, max(t1, t2));
    }
    return Hit { .enter = tmin, .exit = tmax };
}

#define RESCALE_SLOPE 1
#define RESCALE_INTERCEPT -1024
inline float dicom_to_hounsfield(float dicom_reading) {
    return dicom_reading * RESCALE_SLOPE + RESCALE_INTERCEPT;
}

// Thank you Inigo Quilez!
float3 pal(float t, float3 a, float3 b, float3 c, float3 d )
{
    return a + b*cos( 6.28318*(c*t+d) );
}

vertex VertexOut vertex_function(
    constant float2* points [[buffer(0)]],
    constant Uniforms& uniforms [[buffer(1)]],
    ushort viewID [[amplification_id]],
    uint vertexID [[vertex_id]]
) {
    VertexOut o;
    o.position = float4(points[vertexID].x, points[vertexID].y, .5, 1.);
    SingleViewUniforms u = uniforms.view_uniforms[viewID];
    o.time = uniforms.time;
    
    float2 uv_coords = points[vertexID];
    o.uv = uv_coords;
    
    // in NDC
    float3 focus_plane = float3(uv_coords, -1);
    
    // remap to world pos
    float4 focus_plane_world = u.view_to_world * float4(focus_plane, 1.);
    float4 eye_pos_world     = u.view_to_world * float4(0, 0, 0, 1);
    float3 eye_to_focus_plane_dir = normalize(focus_plane_world - eye_pos_world).xyz;
    o.ray = Ray {
        .origin = eye_pos_world.xyz,
        .dir = eye_to_focus_plane_dir
    };
    
    // Convert incoming volumetric scan to AABB
    o.scan_box = {
        .min = uniforms.volumetric_scan.position,
        .max = uniforms.volumetric_scan.dimensions * uniforms.volumetric_scan.scale + uniforms.volumetric_scan.position,
    };
    
    o.dicom_controls = uniforms.dicom_controls;
    
    o.depth_range = uniforms.depth_range;

    return o;
}


// thanks inigo
float sdBox( float3 p, float3 b )
{
    float3 d = abs(p) - b;
    return min(max(d.x,max(d.y,d.z)),0.0) + length(max(d,0.0));
}

float3 world_pos_to_bbox_coord(float3 world_pos, BoundingBox box) {
    float3 scan_box_dim = box.max - box.min;
    float3 box_pos = world_pos - box.min;
    float3 sample_pos = box_pos / scan_box_dim;
    // invert X and Y to match texture sample space, which has origin in top left
    sample_pos.x = 1. - sample_pos.x;
    sample_pos.y = 1. - sample_pos.y;
    return sample_pos;
}

#define STEP_SIZE 0.01
#define MIN_DIST 0.0001
#define MAX_DIST 100.0
#define MAX_STEPS 400.0
struct FragOut {
    float4 color [[ color(0) ]];
    uint16_t tracking_area [[ color(1) ]];
    float depth [[depth(greater)]];
};
fragment FragOut fragment_function(
  VertexOut in [[stage_in]],
                                  // todo: make array of all
  texture3d<float> scan_data [[ texture(0) ]]
) {
    FragOut out;
//    out.color = float4(0);
    out.depth = 0;
    out.color = float4(float3(out.depth), 1);
    
    Hit hit = intersect(in.ray, in.scan_box);
    
    // did not hit case (either entered after exited or exited behind camera)
    if (hit.enter >= hit.exit || hit.exit < 0) return out;
    
    // otherwise, did hit
    
    // max to start at camera if camera is closer than enter pos
    float enter_pos = max(hit.enter, 0.0);
    float3 hit_pos = in.ray.origin + enter_pos * in.ray.dir;
    
    constexpr sampler tex_sampler(mag_filter::nearest, min_filter::nearest);
    float3 scan_box_dim = (in.scan_box.max - in.scan_box.min);
    float max_length = length(scan_box_dim);
    float step_distance = max_length / MAX_STEPS;
    
    float scan_dist;
    float density = 0;
    float num_samples = 0;
    float total_density = 0;
    float total_samples = 0;
    
    float min_threshold = in.dicom_controls.lower_threshold;
    float max_threshold = in.dicom_controls.upper_threshold;
//    float grayscale_range = 1 << 16;
    for (scan_dist = 0; scan_dist < hit.exit - enter_pos; scan_dist += step_distance) {
        float3 scan_pos = (hit_pos + in.ray.dir * scan_dist);
        float3 sample_pos = world_pos_to_bbox_coord(scan_pos, in.scan_box);
        float data = dicom_to_hounsfield(scan_data.sample(tex_sampler, sample_pos).r);
        total_density += data;
        total_samples += 1;
        if (data > min_threshold && data < max_threshold) {
            density += data;
            num_samples += 1;
        }
    }
    // the 10 here is arbitrary... maybe adjustable uniform?
//    return float4(float3(density), 1);
//    density /= 20;
//    float remapped_density = clamp((3. + 2. * sin(in.time)) * density - .3, 0.0, 1.0);
//    float remapped_density = 20 * (density / num_samples);
//    return float4(float3(remapped_density), remapped_density > 0.01 ? 1 : 0);
//        float remapped_density = 20 * (density / num_samples);
    float remap_density = ((density / num_samples) - min_threshold) / (max_threshold - min_threshold); // 0 – 1
    // y = m(x - c) translate and scale
//    float m = 1 + 10 * (0.5 + 0.5 * sin(in.time));
//    float c = 0.1; //* (0.5 + 0.5 * sin(in.time));
    float c = 0;
    // if we want to keep the window centered around contrast multiplier (m),
    // then we set c equal to 0.5 - half the width of the unit after new slope
//    float c = (m - 1) / (2 * m);
    
//    float c = 0;
    
    remap_density = in.dicom_controls.contrast * (remap_density - c);
    remap_density = clamp(remap_density, 0., 1.);
    float3 color = pal(
       remap_density,
       float3(0.5,0.5,0.5),
       float3(0.5,0.5,0.5),
       float3(.77),
       float3(0.0,0.33,0.67) + float3(.28)
    );
//    float3 color = float3(remap_density);
//    return float4(color, 1.);
    out.color = float4(color, remap_density * 20);
    float depth_scale = 1;
    float scene_depth = 1 / (depth_scale * length(in.ray.origin.xyz - hit_pos) + 1);
    // DEBUG DEPTH: (this is not working rn)
//    out.color = float4(float3(scene_depth), 1.);
    out.depth = scene_depth;
    out.tracking_area = 1;
    return out;
}
