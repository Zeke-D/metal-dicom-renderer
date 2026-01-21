//
//  visionOS_MetalApp.swift
//  visionOS_Metal
//
//  Created by Zeke D'Ascoli on 6/28/25.
//

import SwiftUI
import Metal
import MetalKit
import RealityKit
import CompositorServices


// Todo:
// - [ ] Refactor API to be drag-and-drop into other project
// - [ ] Integrate with realitykit entities (get drag gesture working as PoC)
// - [ ] Create axial / sagital / coronal view shader
// - [ ] Create custom 3D trackbox cursor

extension LayerRenderer.Clock.Instant.Duration {
    var timeInterval: TimeInterval {
        let nanoseconds = TimeInterval(components.attoseconds / 1_000_000_000)
        return TimeInterval(components.seconds) + (nanoseconds / TimeInterval(NSEC_PER_SEC))
    }
}

struct HounsfieldRanges {
    static let Lung       : [Float] = [-700.0, -600];
    static let Water      : [Float] = [   0.0,    0];
    static let Blood      : [Float] = [  13.0,   50]
    static let Muscle     : [Float] = [  35.0,   55]
    static let SoftTissue : [Float] = [ 100.0,  300]
    static let Bone       : [Float] = [ 700.0, 3000]
    static let Metal      : [Float] = [3000.0, Float(1<<16)]
}

// Data structure used to store common information relating
// to interactive gestures
struct GestureData {
    var initial_position: SIMD3<Float>?;
}

class DicomRenderer {
    
    // public variables, change these to alter behavior
    let contrast: Float = 10;
    let minimum_hounsfield_threshold : Float = 0;
    let maximum_hounsfield_threshold : Float = 3000;

    let root_anchor = Entity()
    
    
    
    // Private vars for internal behavior
    
    
    // Two-Eye renderer, please adjust by species.
    final let num_eyes = 2
    fileprivate var layer_renderer: LayerRenderer
    fileprivate var library: MTLLibrary!
    fileprivate var device: MTLDevice
    fileprivate var queue: MTLCommandQueue!
    fileprivate var render_pipeline_state: MTLRenderPipelineState!
    private let depthState: MTLDepthStencilState
    private let supportsMSAA: Bool
    
    // Data buffers
    private var multisampleRenderTargets: [(color: MTLTexture, depth: MTLTexture)?] = []
    private var quad_buff: MTLBuffer

    // Per-Open-Dicom variables
    private var points : [MTLBuffer] = [] // backing data for scans
    private var dicom_scans : [DicomScan] = []

    // AR things
    private let arSession: ARKitSession
    private let worldTracking: WorldTrackingProvider
    private let handTracking: HandTrackingProvider

    
    init(layer_renderer: LayerRenderer) {
        
        self.root_anchor.setPosition(SIMD3<Float>(0, 0, 0), relativeTo: nil)
        
        self.layer_renderer = layer_renderer
        self.device = self.layer_renderer.device
        self.library = self.device.makeDefaultLibrary()
        self.queue = self.device.makeCommandQueue()
        self.multisampleRenderTargets = .init(repeating: nil, count: 1) // maybe increase?

        let depthStateDescriptor = MTLDepthStencilDescriptor()
        depthStateDescriptor.depthCompareFunction = MTLCompareFunction.greater
        depthStateDescriptor.isDepthWriteEnabled = true
        self.depthState = device.makeDepthStencilState(descriptor: depthStateDescriptor)!
        self.supportsMSAA = self.device.supportsTextureSampleCount(4) && self.device.supports32BitMSAA
        
        self.arSession = ARKitSession()
        self.worldTracking = WorldTrackingProvider()
        self.handTracking = HandTrackingProvider()
        

        let pipeline_state_descriptor = MTLRenderPipelineDescriptor()
        pipeline_state_descriptor.vertexFunction = self.library.makeFunction(name: "vertex_function")!
        pipeline_state_descriptor.fragmentFunction = self.library.makeFunction(name: "fragment_function")!
        pipeline_state_descriptor.colorAttachments[0].pixelFormat = self.layer_renderer.configuration.colorFormat
        pipeline_state_descriptor.colorAttachments[0].isBlendingEnabled = true;
        pipeline_state_descriptor.colorAttachments[0].rgbBlendOperation = .add;
        pipeline_state_descriptor.colorAttachments[0].alphaBlendOperation = .add;
        pipeline_state_descriptor.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha;
        pipeline_state_descriptor.colorAttachments[0].sourceAlphaBlendFactor = .one;
        pipeline_state_descriptor.colorAttachments[0].destinationRGBBlendFactor = .one;
        pipeline_state_descriptor.colorAttachments[0].destinationAlphaBlendFactor = .one;

        pipeline_state_descriptor.rasterSampleCount = 1; // self.supportsMSAA ? 4 : 1
        pipeline_state_descriptor.depthAttachmentPixelFormat = self.layer_renderer.configuration.depthFormat
        pipeline_state_descriptor.maxVertexAmplificationCount = self.layer_renderer.properties.viewCount
        
        
        if #available(visionOS 26.0, *) {
            pipeline_state_descriptor.colorAttachments[1].pixelFormat = self.layer_renderer.configuration.trackingAreasFormat
        }

        
        do {
            self.render_pipeline_state = try self.device.makeRenderPipelineState(descriptor: pipeline_state_descriptor)
        } catch {
            print("Couldn't initialize the render pipeline.")
        }
        
        
        // setup screen-space quad
        let quad_positions : [Float] = [
            // Upper tri
             1,  1,
            -1,  1,
            -1, -1,
             
             // Lower tri
             -1, -1,
             1, -1,
             1,  1,
        ]
        let quad_byte_size = quad_positions.count * MemoryLayout<Float>.size
        self.quad_buff = self.device.makeBuffer(length: quad_byte_size)!
        self.quad_buff.contents().copyMemory(from: quad_positions, byteCount: quad_byte_size)
        
        
        var dicom_scan = DicomScan(
            file_description: DicomFileDescription(
                path: Bundle.main.path(forResource: "output_file", ofType: "4f32")!,
                scan_resolution: SIMD3<Int>(512, 512, 185),
            ),
            dimensions:      SIMD3<Float>(1, 1, 1),
            position:        SIMD3<Float>(-0.5, 0, 2),
            scale: 1,
            device: self.device
        )
        self.dicom_scans.append(dicom_scan)
    }
    
    
   
    func run_render_loop() async throws {
        let authorizations: [ARKitSession.AuthorizationType] = WorldTrackingProvider.requiredAuthorizations
        let dataProviders: [any DataProvider] = [worldTracking]
                
        _ = await arSession.requestAuthorization(for: authorizations)
        try await arSession.run(dataProviders)
        // Render loop
        while true {
            if self.layer_renderer.state == .invalidated {
                print("Layer is invalidated")
                Task { @MainActor in
                    arSession.stop()
                }
                
                return
            } else if self.layer_renderer.state == .paused {
                self.layer_renderer.waitUntilRunning()
                continue
            } else {
                try await self.submit_frame()
            }
        }
    }
    
   
    func submit_frame() async throws {
        guard let frame = self.layer_renderer.queryNextFrame() else { return }
        
        frame.startUpdate()

        guard let timing = frame.predictTiming() else { return }
        var maybe_drawable: LayerRenderer.Drawable?;
        let drawables = {
            if #available(visionOS 26.0, *) {
                return frame.queryDrawables()
            } else {
                return frame.queryDrawable().map { [$0] } ?? []
            }
        }()
        
        if drawables.isEmpty { return }
        for pair in drawables.enumerated() {
            maybe_drawable = pair.element
        }

        guard let drawable = maybe_drawable else { return }
        guard let command_buffer = self.queue.makeCommandBuffer() else { return }
        
        if #available(visionOS 26.0, *) {
            for index in 0..<self.dicom_scans.count {
                // Add 10 because we can't use 0 (reserved for invalid identifiers)
                let tracking_area = drawable.addTrackingArea(identifier: .init(UInt64(10 + index)))
                tracking_area.addHoverEffect(.automatic)
                self.dicom_scans[index].tracking_area_id = tracking_area.renderValue.rawValue;
            }
        }


        let render_pass_descriptor = MTLRenderPassDescriptor()
        // TODO: Do I need multiple color attachments?
        //        for idx in drawable.views.indices {
//            render_pass_descriptor.colorAttachments[idx].texture = drawable.colorTextures[idx]
//            render_pass_descriptor.colorAttachments[idx].storeAction = .store
//            render_pass_descriptor.colorAttachments[idx].loadAction = .clear
//            render_pass_descriptor.colorAttachments[idx].clearColor = MTLClearColorMake(0, 0, 0, 0)
//        }
        render_pass_descriptor.colorAttachments[0].texture = drawable.colorTextures[0]
        render_pass_descriptor.colorAttachments[0].storeAction = .store
        render_pass_descriptor.colorAttachments[0].loadAction = .clear
        render_pass_descriptor.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)

        render_pass_descriptor.depthAttachment.texture = drawable.depthTextures[0];
        render_pass_descriptor.depthAttachment.storeAction = .store
        render_pass_descriptor.depthAttachment.loadAction = .clear
        render_pass_descriptor.depthAttachment.clearDepth = 0.0


        // Tracking Area
        if #available(visionOS 26.0, *) {
            render_pass_descriptor.colorAttachments[1].texture = drawable.trackingAreasTextures[0]
            render_pass_descriptor.colorAttachments[1].storeAction = .store
            render_pass_descriptor.colorAttachments[1].loadAction = .clear
        }

        render_pass_descriptor.rasterizationRateMap = drawable.rasterizationRateMaps.first
        render_pass_descriptor.renderTargetArrayLength = self.multisampleRenderTargets.count
        
        if self.layer_renderer.configuration.layout == .layered {
            render_pass_descriptor.renderTargetArrayLength = drawable.views.count
        }
        
        
        // do computation for data (user interaction stoof)
        
        guard let render_encoder = command_buffer.makeRenderCommandEncoder(descriptor: render_pass_descriptor) else { return }
        
        // limit this to rendering commands and device pose info...
        // TODO: get anchors
        render_encoder.label = "Primary Render Encoder"
        render_encoder.pushDebugGroup("Pointcloud drawing")
        render_encoder.setDepthStencilState(self.depthState)
        
        if drawable.views.count > 1 {
            var viewMappings = (0..<drawable.views.count).map {
                MTLVertexAmplificationViewMapping(viewportArrayIndexOffset: UInt32($0), renderTargetArrayIndexOffset: UInt32($0))
            }
            render_encoder.setVertexAmplificationCount(drawable.views.count, viewMappings: &viewMappings)
        }
        
        let viewports = drawable.views.map { $0.textureMap.viewport }
        render_encoder.setViewports(viewports)
        render_encoder.setCullMode(.none)
        render_encoder.setRenderPipelineState(self.render_pipeline_state)
        
        let time = LayerRenderer.Clock.Instant.epoch.duration(to: timing.presentationTime).timeInterval
        let deviceAnchor = worldTracking.queryDeviceAnchor(atTimestamp: time)
        drawable.deviceAnchor = deviceAnchor
        
        for index in 0..<self.dicom_scans.count {

            render_encoder.setFragmentTexture(self.dicom_scans[index].texture, index: index);
            var uniforms = Uniforms.init(
                drawable: drawable,
                dicom_scan: self.dicom_scans[index],
            )
            uniforms.dicom_controls = DicomControls(
                lower_threshold: self.minimum_hounsfield_threshold,
                upper_threshold: self.maximum_hounsfield_threshold,
                contrast:        self.contrast
            )
            render_encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
        }
        
        render_encoder.setVertexBuffer(self.quad_buff, offset: 0, index: 0);
        render_encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)

        render_encoder.popDebugGroup()
        render_encoder.endEncoding()
        
        frame.endUpdate()
        
        try await LayerRenderer.Clock().sleep(until: timing.optimalInputTime, tolerance: nil)
        
        frame.startSubmission()

        drawable.encodePresent(commandBuffer: command_buffer)
        command_buffer.commit()
        frame.endSubmission()
       
    }
 
}

struct CustomConfiguration : CompositorLayerConfiguration {
    func makeConfiguration(capabilities: LayerRenderer.Capabilities, configuration: inout LayerRenderer.Configuration) {
        configuration.depthFormat = .depth32Float
        configuration.colorFormat = .bgra8Unorm_srgb
        configuration.isFoveationEnabled = capabilities.supportsFoveation
        if #available(visionOS 26.0, *) {
            // Enable the tracking area buffer for Metal.
            configuration.trackingAreasFormat = .r8Uint
        }
            

        // setup texture layout
        let options: LayerRenderer.Capabilities.SupportedLayoutsOptions = configuration.isFoveationEnabled
            ? [ .foveationEnabled]
            : [];
        let supported_layouts = capabilities.supportedLayouts(options: options)
        // use layered rendering (one texture with two slices -- one for each eye)
        configuration.layout = supported_layouts.contains(.layered) ? .layered : .shared;
        
    }
}

@main
struct visionOS_MetalApp: App {
    
    @State private var appModel = AppModel()
    @State private var renderer: DicomRenderer?
    
    @Environment(\.openImmersiveSpace)    var openImmersiveSpace
    @Environment(\.dismissImmersiveSpace) var dismissImmersiveSpace
    @Environment(\.openWindow)    var openWindow
    @Environment(\.dismissWindow) var dismissWindow

    var body: some SwiftUI.Scene {
        
        WindowGroup {
            VStack(alignment: .leading) {
                if self.appModel.immersiveSpaceState == .open {
                    Button("Dismiss Space") {
                        Task {
                            self.appModel.immersiveSpaceState = .inTransition
                            await dismissImmersiveSpace()
                            self.appModel.immersiveSpaceState = .closed
                        }
                    }
                }
                else if self.appModel.immersiveSpaceState == .closed {
                    Button("Open Space") {
                        Task {
                            self.appModel.immersiveSpaceState = .inTransition
                            await openImmersiveSpace(id: appModel.immersiveSpaceID)
//                            await openWindow(id: "vol")
                            self.appModel.immersiveSpaceState = .open
                        }
                        
                    }

                }
            }
        }
        
        WindowGroup(id: "vol") {
            RealityView { content in
                let material = SimpleMaterial(color: .white, isMetallic: false)
                let box_entity = Entity()
                let box_mesh = MeshResource.generateBox(size: 1)
                box_entity.components.set(ModelComponent(mesh: box_mesh, materials: [ material ]))
                content.add(box_entity)
            }
        }
        .windowStyle(.volumetric)
        .defaultSize(width: 1.1, height: 1.1, depth: 1.1, in: .meters)
        .windowResizability(.contentMinSize)
        
        ImmersiveSpace(id: appModel.immersiveSpaceID) {
            CompositorLayer(configuration: CustomConfiguration()) { layerRenderer in
                self.renderer = DicomRenderer(layer_renderer: layerRenderer)
                Task(priority: .high) {
                    try await self.renderer?.run_render_loop()
                }
            }
            
        }
        .immersionStyle(selection: .constant(.mixed), in: .mixed, .full)
        .upperLimbVisibility(.automatic)

    }
}
