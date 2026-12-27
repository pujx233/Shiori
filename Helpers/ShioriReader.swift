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
    private let package: URL
    private let repairLock = NSLock()
    private var attemptedRepair = false
    private let tokens: [String]
    private var single: MLModel?
    private var group: MLModel?
    private let singleLoader = DispatchQueue(label: "ShioriReader.single")
    private let groupLoader = DispatchQueue(label: "ShioriReader.group")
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
        package = folder.appendingPathComponent("coreml/mangaocr_nar_small_fp16.mlpackage")
        if !FileManager.default.fileExists(atPath: compiled.path) {
            let temporary = try MLModel.compileModel(at: package)
            defer { try? FileManager.default.removeItem(at: temporary) }
            do { try FileManager.default.moveItem(at: temporary, to: compiled) }
            catch { if !FileManager.default.fileExists(atPath: compiled.path) { throw error } }
        }
    }

    private func load(_ batch: Int, at url: URL? = nil) throws -> MLModel {
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndGPU
        config.functionName = "b" + String(batch)
        return try MLModel(contentsOf: url ?? compiled, configuration: config)
    }

    // Probe both functions before publishing a rebuilt cache. A source or
    // device failure leaves the previous directory in place. RENAME_SWAP
    // atomically isolates the old directory at the disposable temporary path.
    private func repair() throws {
        repairLock.lock(); defer { repairLock.unlock() }
        guard !attemptedRepair else { return }
        attemptedRepair = true
        let temporary = try MLModel.compileModel(at: package)
        defer { try? FileManager.default.removeItem(at: temporary) }
        for batch in [1, 8] {
            try autoreleasepool {
                _ = try readGroup(count: 0, batch: batch, probe: load(batch, at: temporary))
            }
        }
        if renamex_np(temporary.path, compiled.path, UInt32(RENAME_SWAP)) != 0 {
            guard errno == ENOENT else { throw ReaderError.incompatibleModel }
            try FileManager.default.moveItem(at: temporary, to: compiled)
        }
    }

    func verify() throws {
        for batch in [1, 8] {
            _ = try autoreleasepool { try readGroup(count: 0, batch: batch) }
        }
    }

    func preparePage(preflight: Bool) {
        if preflight {
            // Warm both common shapes during detector startup. Neither probe
            // reads stdin. A real request waits only for its own shape.
            for batch in [1, 8] {
                DispatchQueue.global(qos: .userInitiated).async {
                    autoreleasepool { _ = try? self.readGroup(count: 0, batch: batch) }
                }
            }
        } else {
            groupLoader.async { self.group = try? self.load(8) }
        }
    }

    private func predict(_ inputs: MLFeatureProvider, batch: Int, probe: MLModel?) throws -> MLMultiArray {
        func run(_ model: MLModel) throws -> MLMultiArray {
            let out = try model.prediction(from: inputs)
            guard let ids = out.featureValue(for: "ids")?.multiArrayValue, ids.dataType == .int32,
                  ids.count == batch * 65 else { throw ReaderError.incompatibleModel }
            return ids
        }
        if let probe { return try run(probe) }
        return try (batch == 1 ? singleLoader : groupLoader).sync {
            let cached = batch == 1 ? single : group
            func reload() throws -> MLModel {
                let model = try load(batch)
                if batch == 1 { single = model } else { group = model }
                return model
            }
            do { return try run(cached ?? reload()) }
            catch {
                // The packet is already in memory. Retry the same inputs once
                // without consuming a second packet or rebuilding in a loop.
                try repair()
                return try run(reload())
            }
        }
    }

    // UInt8 count, followed per crop by a pair of little-endian UInt16 grid
    // dimensions (rows, columns) and row-major 3 x 14 x 14 RGB patches.
    func readBatch(count: Int) throws -> [String?] {
        guard (1...16).contains(count) else { throw ReaderError.invalidPacket }
        // Core ML loads and specializes each function independently. Reuse
        // b8 for full groups and b1 for small tails instead of compiling and
        // retaining three extra networks as the bubble count changes.
        // Overlap loading b1 with the first b8 only when a tail needs it.
        if (9...13).contains(count) {
            singleLoader.async {
                if self.single == nil { self.single = try? self.load(1) }
            }
        }
        var texts: [String?] = []
        while texts.count < count {
            let remaining = count - texts.count
            // Five b1 calls are still cheaper than padding to eight.
            let length = remaining <= 5 ? 1 : min(8, remaining)
            texts += try readGroup(count: length, batch: length == 1 ? 1 : 8)
        }
        return texts
    }

    private func readGroup(count: Int, batch: Int, probe: MLModel? = nil) throws -> [String?] {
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
        let ids = try predict(inputs, batch: batch, probe: probe)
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
    let preflight = CommandLine.arguments.count == 3 && CommandLine.arguments.last == "--prepare"
    let verification = CommandLine.arguments.count == 3 && CommandLine.arguments.last == "--verify"
    guard CommandLine.arguments.count == 2 || preflight || verification else { throw ReaderError.invalidPacket }
    let reader = try Reader(folder: URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true))
    if verification { try reader.verify(); exit(0) }
    reader.preparePage(preflight: preflight)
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
