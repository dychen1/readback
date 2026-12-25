import Foundation

public enum WAVEncoder {
    /// Size of a RIFF/WAVE header with one `fmt ` chunk and one `data` chunk.
    private static let headerSize = 44
    private static let bytesPerSample = MemoryLayout<Float>.size

    public static func encodeFloat32PCM(samples: [Float]) -> Data {
        var data = Data(count: samples.count * bytesPerSample)
        data.withUnsafeMutableBytes { writeSamples(samples, to: $0) }
        return data
    }

    public static func encodeFloat32Mono(samples: [Float], sampleRate: Int) -> Data {
        precondition(sampleRate > 0)
        let payloadSize = samples.count * bytesPerSample

        var data = Data(count: headerSize + payloadSize)
        data.withUnsafeMutableBytes { bytes in
            writeHeader(to: bytes, payloadSize: payloadSize, sampleRate: sampleRate)
            writeSamples(
                samples,
                to: UnsafeMutableRawBufferPointer(rebasing: bytes[headerSize...])
            )
        }
        return data
    }

    private static func writeHeader(
        to bytes: UnsafeMutableRawBufferPointer,
        payloadSize: Int,
        sampleRate: Int
    ) {
        var offset = 0
        func put(tag: String) {
            UnsafeMutableRawBufferPointer(rebasing: bytes[offset...]).copyBytes(from: tag.utf8)
            offset += tag.utf8.count
        }
        func put<Value: FixedWidthInteger>(_ value: Value) {
            bytes.storeBytes(of: value.littleEndian, toByteOffset: offset, as: Value.self)
            offset += MemoryLayout<Value>.size
        }

        put(tag: "RIFF")
        put(UInt32(36 + payloadSize))
        put(tag: "WAVE")
        put(tag: "fmt ")
        put(UInt32(16))
        put(UInt16(3))
        put(UInt16(1))
        put(UInt32(sampleRate))
        put(UInt32(sampleRate * bytesPerSample))
        put(UInt16(bytesPerSample))
        put(UInt16(bytesPerSample * 8))
        put(tag: "data")
        put(UInt32(payloadSize))
    }

    /// Writes each sample as a little-endian Float32. Non-finite samples become 0 and the rest
    /// are clamped to -1...1.
    private static func writeSamples(_ samples: [Float], to bytes: UnsafeMutableRawBufferPointer) {
        samples.withUnsafeBufferPointer { source in
            var index = 0

            #if _endian(little)
            // On a little-endian host the vector's memory layout is already the output layout.
            let width = SIMD8<Float>.scalarCount
            let finiteLimit = SIMD8<Float>(repeating: .greatestFiniteMagnitude)
            let one = SIMD8<Float>(repeating: 1)
            let input = UnsafeRawBufferPointer(source)
            while index + width <= source.count {
                let byteOffset = index * bytesPerSample
                let vector = input.loadUnaligned(fromByteOffset: byteOffset, as: SIMD8<Float>.self)
                // Every comparison with NaN is false, so NaN and both infinities fail this test.
                let finite = (vector .>= -finiteLimit) .& (vector .<= finiteLimit)
                let clean = SIMD8<Float>.zero
                    .replacing(with: vector, where: finite)
                    .clamped(lowerBound: -one, upperBound: one)
                bytes.storeBytes(of: clean, toByteOffset: byteOffset, as: SIMD8<Float>.self)
                index += width
            }
            #endif

            while index < source.count {
                let sample = source[index]
                let clean = min(max(sample.isFinite ? sample : 0, -1), 1)
                bytes.storeBytes(
                    of: clean.bitPattern.littleEndian,
                    toByteOffset: index * bytesPerSample,
                    as: UInt32.self
                )
                index += 1
            }
        }
    }
}
