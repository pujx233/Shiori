import Foundation
import CoreML

// Persistent Core ML process for manga-ocr-nar-small. The anonymous pipes carry
// one batch at a time. Crops are never written to disk by this helper.
private enum ReaderError: Error { case truncated, invalidPacket, incompatibleModel }

private func readExactly(_ size: Int) throws -> Data {
    var data = Data()
    data.reserveCapacity(size)
    while data.count < size {
        guard let chunk = try FileHandle.standardInput.read(upToCount: size - data.count),
              !chunk.isEmpty else { throw ReaderError.truncated }
        data.append(chunk)
    }
    return data
}

private struct Vocabulary: Decodable { let characters: [String] }

private final class Reader {
    private let compiled: URL
    private let tokens: [String]
    private var networks: [Int: MLModel] = [:]
    private static let patchSize = 14 * 14
    private static let features = 3 * patchSize
    private static let limit = 324
    private static let channels: [[Float]] = zip([0.48145466, 0.4578275, 0.40821073], [0.26862954, 0.26130258, 0.27577711]).map { mean, deviation in
        (0...255).map { (Float($0) / 255 - Float(mean)) / Float(deviation) }
    }

    init(folder: URL) throws {
        let vocabulary = try Data(contentsOf: folder.appendingPathComponent("nar_vocabulary_6817.json"))
        tokens = try JSONDecoder().decode(Vocabulary.self, from: vocabulary).characters
        guard tokens.count == 6817 else { throw ReaderError.incompatibleModel }
        compiled = folder.appendingPathComponent("reader.mlmodelc")
        if !FileManager.default.fileExists(atPath: compiled.path) {
            let package = folder.appendingPathComponent("coreml/mangaocr_nar_small_fp16.mlpackage")
            let temporary = try MLModel.compileModel(at: package)
            defer { try? FileManager.default.removeItem(at: temporary) }
            do { try FileManager.default.moveItem(at: temporary, to: compiled) }
            catch { if !FileManager.default.fileExists(atPath: compiled.path) { throw error } }
        }
    }

    private func network(_ batch: Int) throws -> MLModel {
        if let existing = networks[batch] { return existing }
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndGPU
        config.functionName = "b" + String(batch)
        let model = try MLModel(contentsOf: compiled, configuration: config)
        networks[batch] = model
        return model
    }

    // UInt8 count, followed per crop by a pair of little-endian UInt16 grid
    // dimensions (rows, columns) and row-major 3 x 14 x 14 RGB patches.
    func readBatch(count: Int) throws -> [String?] {
        guard count > 0, let batch = [1, 2, 4, 8, 16].first(where: { $0 >= count }) else {
            throw ReaderError.invalidPacket
        }
        let limit = Self.limit, size = Self.features
        func array(_ shape: [Int], _ type: MLMultiArrayDataType) throws -> MLMultiArray {
            let value = try MLMultiArray(shape: shape.map { NSNumber(value: $0) }, dataType: type)
            memset(value.dataPointer, 0, value.count * 4)
            return value
        }
        let patches = try array([batch, limit, size], .float32)
        let valid = try array([batch, limit], .float32)
        let rows = try array([batch, limit], .int32), cols = try array([batch, limit], .int32)
        let heights = try array([batch], .int32), widths = try array([batch], .int32)
        let p = patches.dataPointer.assumingMemoryBound(to: Float.self)
        let v = valid.dataPointer.assumingMemoryBound(to: Float.self)
        let r = rows.dataPointer.assumingMemoryBound(to: Int32.self)
        let c = cols.dataPointer.assumingMemoryBound(to: Int32.self)
        let h = heights.dataPointer.assumingMemoryBound(to: Int32.self)
        let w = widths.dataPointer.assumingMemoryBound(to: Int32.self)
        for index in 0..<batch {
            let start = index * limit
            if index >= count {
                // Unused entries still require a nonempty grid.
                h[index] = 1; w[index] = 1; v[start] = 1
                continue
            }
            let header = try readExactly(4)
            let height = Int(header[0]) + 256 * Int(header[1])
            let width = Int(header[2]) + 256 * Int(header[3])
            guard height > 0, width > 0, height * width <= limit else { throw ReaderError.invalidPacket }
            h[index] = Int32(height); w[index] = Int32(width)
            let bytes = try readExactly(height * width * size)
            bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                let source = raw.bindMemory(to: UInt8.self)
                for patch in 0..<(height * width) {
                    let pos = start + patch
                    v[pos] = 1; r[pos] = Int32(patch / width); c[pos] = Int32(patch % width)
                    for channel in 0..<3 {
                        let lut = Self.channels[channel]
                        let offset = patch * size + channel * Self.patchSize
                        let target = start * size + offset
                        for k in 0..<Self.patchSize { p[target+k] = lut[Int(source[offset+k])] }
                    }
                }
            }
        }
        let inputs = try MLDictionaryFeatureProvider(dictionary: [
            "P": patches, "V": valid, "R": rows, "C": cols, "H": heights, "W": widths
        ])
        let out = try network(batch).prediction(from: inputs)
        guard let ids = out.featureValue(for: "ids")?.multiArrayValue, ids.dataType == .int32,
              ids.count == batch * 65 else { throw ReaderError.incompatibleModel }
        return try (0..<count).map { index -> String? in
            var text = ""
            for position in 0..<65 {
                let id = ids[index * 65 + position].intValue
                if id == tokens.count { return text }
                guard tokens.indices.contains(id) else { throw ReaderError.incompatibleModel }
                text += tokens[id]
            }
            // Missing EOS means this crop needs subdivision. Never commit a prefix.
            return nil
        }
    }
}

do {
    guard CommandLine.arguments.count == 2 else { throw ReaderError.invalidPacket }
    let reader = try Reader(folder: URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true))
    while let header = try FileHandle.standardInput.read(upToCount: 1), let count = header.first {
        try autoreleasepool {
            let texts = try reader.readBatch(count: Int(count))
            var data = try JSONEncoder().encode(texts)
            data.append(10)
            try FileHandle.standardOutput.write(contentsOf: data)
        }
    }
} catch {
    FileHandle.standardError.write(Data("Core ML reader unavailable\n".utf8))
    exit(1)
}
