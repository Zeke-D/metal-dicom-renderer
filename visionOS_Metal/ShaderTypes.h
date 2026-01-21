#include <simd/simd.h>

typedef struct {
//    matrix_float4x4 model;
//    matrix_float4x4 view;
//    matrix_float4x4 projection;
    matrix_float4x4 view_to_world;
    matrix_float4x4 device_to_world;
} SingleViewUniforms;

typedef struct {
    float lower_threshold; // Thresholds given in Hounsfield Units
    float upper_threshold;
    float contrast;
} DicomControls;

typedef struct {
    simd_float3 position;
    simd_float3 dimensions; // width (x), height (y), depth (z)
    float scale;
    uint16_t tracking_area_id;
} VolumetricScan;

typedef struct {
    SingleViewUniforms view_uniforms[2];
    simd_float3 camera_pos; // same for both eyes...?
    float time; // world time
    DicomControls dicom_controls;
    VolumetricScan volumetric_scan; // TODO: make array
    simd_float2 depth_range;
} Uniforms;
