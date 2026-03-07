// SharedBuffer.swift - Shared memory buffer for cross-domain data transfer

import Foundation
import Metal

/// Info about a shared buffer for Metal codegen
public struct SharedBufferInfo {
    /// Metal buffer binding index (20, 21, ...)
    public let bufferIndex: Int
    /// Number of frames (evaluation points)
    public let sampleCount: Int
    /// Strands per frame (interleaved)
    public let strandCount: Int
    /// Sample rate for time-to-index conversion
    public let sampleRate: Double

    public init(bufferIndex: Int, sampleCount: Int, strandCount: Int, sampleRate: Double) {
        self.bufferIndex = bufferIndex
        self.sampleCount = sampleCount
        self.strandCount = strandCount
        self.sampleRate = sampleRate
    }
}

/// Shared buffer backed by a Metal buffer with storageModeShared.
/// Used for rich cross-domain transfers where the consuming shader needs per-pixel
/// indexed access into the producing backend's data.
public class SharedBuffer {
    public let name: String
    public let mtlBuffer: MTLBuffer
    public let sampleCount: Int
    public let strandCount: Int
    public let sampleRate: Double

    private init(name: String, mtlBuffer: MTLBuffer, sampleCount: Int, strandCount: Int, sampleRate: Double) {
        self.name = name
        self.mtlBuffer = mtlBuffer
        self.sampleCount = sampleCount
        self.strandCount = strandCount
        self.sampleRate = sampleRate
    }

    /// Create directly from an AudioSampleBuffer — just a memcpy, no per-sample evaluation.
    /// The AudioSampleBuffer's interleaved layout matches SharedBuffer's layout exactly.
    public static func fromAudioSampleBuffer(
        device: MTLDevice,
        name: String,
        audioSample: AudioSampleBuffer
    ) -> SharedBuffer? {
        let byteCount = audioSample.samples.count * MemoryLayout<Float>.stride
        guard byteCount > 0 else { return nil }
        guard let buffer = audioSample.samples.withUnsafeBufferPointer({ ptr in
            device.makeBuffer(bytes: ptr.baseAddress!, length: byteCount, options: .storageModeShared)
        }) else {
            return nil
        }
        return SharedBuffer(
            name: name,
            mtlBuffer: buffer,
            sampleCount: audioSample.frameCount,
            strandCount: audioSample.channels,
            sampleRate: audioSample.sampleRate
        )
    }
}
