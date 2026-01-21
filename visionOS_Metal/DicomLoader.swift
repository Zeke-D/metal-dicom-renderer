//
//  DicomLoader.swift
//  visionOS_Metal
//
//  Created by Zeke D'Ascoli on 11/30/25.
//
import Metal
import RealityKit

struct DicomFileDescription {
    let path: String;
    let scan_resolution: SIMD3<Int>; // voxel resolution (w/h/d)
}

class DicomScan {
    let file_description: DicomFileDescription;
    let dimensions: SIMD3<Float>; // width, height, depth in meters
    var position: SIMD3<Float>;
    var scale: Float = 1; // uniform scale factor
    var anchor: Entity = Entity();
    // TODO: rotation... is AABB rn so can't
    // TODO: maybe separate more distinctly the data necesary to load
    //       and the data necessary after load...
    var gesture_data: GestureData = GestureData();
    var texture: MTLTexture? = nil;
    var tracking_area_id: UInt16? = nil;
    
    init(
        file_description: DicomFileDescription,
        dimensions: SIMD3<Float>,
        position: SIMD3<Float>,
        scale: Float = 1,
        device: MTLDevice?, // If a device is not provided, caller must call load themselves
    ) {
        self.dimensions = dimensions
        self.position = position
        self.scale = scale
        self.file_description = file_description
        if device != nil {
            self.load_on_device(device: device!)
        }
    }
    
    func load_on_device(device: MTLDevice) {
        self.texture = try! DicomLoader.load_scan_into_3d_texture(
            device: device,
            file_description: self.file_description
        )
    }
}

class DicomLoader {
    
    enum LoadPointCloudError : Error {
        case FileOpenFailure
        case ReadFailure
    }
    
    static func load_file_description_into_buffer(file_description: DicomFileDescription) throws -> UnsafeMutableRawPointer {
        let file = fopen(file_description.path, "r")
        if file == nil {
            throw LoadPointCloudError.FileOpenFailure
        }
        defer { fclose(file) }
        fseek(file, 0, SEEK_END);
        let bytes = ftell(file);
        fseek(file, 0, SEEK_SET)
        let initial_points = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 1)
        let num_read_bytes = fread(initial_points, 1, bytes, file);
        if num_read_bytes != bytes {
            throw LoadPointCloudError.ReadFailure
        }
        return initial_points;
    }
    
    // Attempts to create a GPU 3D texture populated with the voxel scan data of the provided dicom file.
    static func load_scan_into_3d_texture(device: MTLDevice, file_description: DicomFileDescription) throws -> MTLTexture {
        let initial_points = try! load_file_description_into_buffer(file_description: file_description)
        defer {initial_points.deallocate()}

        let width  = file_description.scan_resolution.x
        let height = file_description.scan_resolution.y
        let depth  = file_description.scan_resolution.z

        let texture_desc = MTLTextureDescriptor();
        texture_desc.textureType = MTLTextureType.type3D
        texture_desc.width  = width
        texture_desc.height = height
        texture_desc.depth  = depth
        texture_desc.pixelFormat = .r32Float
        texture_desc.usage = .shaderRead
        let texture = device.makeTexture(descriptor: texture_desc)!
        texture.replace(
            region: MTLRegionMake3D(0, 0, 0, width, height, depth),
            mipmapLevel: 0,
            slice: 0,
            withBytes: initial_points,
            bytesPerRow: width * 4, // (stored as f32, so 4 bytes)
            bytesPerImage: width * height * 4,
        )
        return texture;
    }
    
    // Attempts to create a GPU 2D texture populated with the voxel scan data of the provided dicom file.
    // It will be the width of one image across, and the height of the height of 1 image * the number of images
    // (as if they were all stacked vertically onto themselves).
    static func load_scan_into_2d_texture(device: MTLDevice, file_description: DicomFileDescription) throws -> MTLTexture {
        let initial_points = try! load_file_description_into_buffer(file_description: file_description)
        defer {initial_points.deallocate()}

        let width  = file_description.scan_resolution.x
        let height = file_description.scan_resolution.y
        let depth  = file_description.scan_resolution.z

        let texture_desc = MTLTextureDescriptor();
        texture_desc.textureType = MTLTextureType.type2D
        texture_desc.width  = width
        texture_desc.height = height * depth;
        texture_desc.pixelFormat = .r32Float
        texture_desc.usage = .shaderRead
        let texture = device.makeTexture(descriptor: texture_desc)!
        texture.replace(
            region: MTLRegionMake2D(0, 0, width, height * depth),
            mipmapLevel: 0,
            slice: 0,
            withBytes: initial_points,
            bytesPerRow: width * 4, // (stored as f32, so 4 bytes)
            bytesPerImage: width * height * depth * 4,
        )
        return texture;
    }

    
}
