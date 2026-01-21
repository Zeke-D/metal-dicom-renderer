import CompositorServices

extension SIMD4 {
    var xyz: SIMD3<Scalar> {
        .init(x, y, z)
    }
}

extension Uniforms {
    init(drawable: LayerRenderer.Drawable, dicom_scan: DicomScan) {
        let device_to_world = drawable.deviceAnchor?.originFromAnchorTransform ?? matrix_identity_float4x4
        func createUniforms(forViewIndex viewIndex: Int) -> SingleViewUniforms {
            let view_transform = drawable.views[viewIndex].transform
            let view_to_world = device_to_world * view_transform
//            let world_to_view = view_to_world.inverse
//            let projection = drawable.computeProjection(convention: .rightUpBack, viewIndex: viewIndex)
//            let modelMatrix = matrix_identity_float4x4 // dicom_scan.anchor.transformMatrix(relativeTo: nil);
            
//              * float4x4(diagonal: SIMD4<Float>(scale_factor, scale_factor, scale_factor, 1.0));
            
            return SingleViewUniforms(
//                model: modelMatrix,
//                view: world_to_view,
//                projection: projection,
                view_to_world:   view_to_world,
                device_to_world: device_to_world,
            );
        }
        
//        let cameraPos = simdDeviceAnchor.columns.3.xyz
        let cameraPos = (device_to_world * simd_float4(0, 0, 0, 1)).xyz;
        
        var views : [SingleViewUniforms] = [ createUniforms(forViewIndex: 0)]
        if drawable.views.count > 1 {
            views.append( createUniforms(forViewIndex: 1) )
        }
        else {
            views.append( createUniforms(forViewIndex: 0) )
        }

       
        // do from start of today bc otherwise float cast loses too much precision (like literally hundreds of seconds)
        let time = Float(Date().timeIntervalSince(Calendar.current.startOfDay(for: Date())));
        
        // setup default dicom controls
        let dicom_controls = DicomControls(lower_threshold: 800, upper_threshold: 2300, contrast: 1)
        
        let volumetric_scan = VolumetricScan(
            position:   dicom_scan.position,
            dimensions: dicom_scan.dimensions,
            scale:      dicom_scan.scale,
            tracking_area_id: dicom_scan.tracking_area_id ?? 0
        );
        
        self.init(
            view_uniforms: (views[0], views[1]),
            camera_pos: cameraPos,
            time: time,
            dicom_controls: dicom_controls,
            volumetric_scan: volumetric_scan,
            depth_range: drawable.depthRange,
        )
    }
}

/* Copyright 2025 Ezekiel D'Ascoli */
