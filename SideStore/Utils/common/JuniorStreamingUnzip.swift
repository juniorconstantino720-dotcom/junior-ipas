//
//  JuniorStreamingUnzip.swift
//  Junior IPAS
//
//  Extracao de IPA em streaming, com suporte a ZIP64.
//
//  O unzip do SideSign (Archive.extractData) le cada arquivo do IPA
//  inteiro para a memoria (comprimido + descomprimido) e nao entende
//  ZIP64 (tamanhos/offsets UInt32). Num IPA de 3,58 GB o arquivo de
//  dados do jogo passa de 1 GB sozinho: o iOS mata o Junior IPAS por
//  memoria (jetsam) no meio da instalacao, sem erro na tela.
//
//  Aqui nada passa de um buffer de 256 KB: le do disco, descomprime
//  (Compression, DEFLATE cru) e escreve no disco, pedaco a pedaco,
//  com CRC32 incremental. Vale para IPA de qualquer tamanho.
//

import Foundation
import Compression

enum JuniorStreamingUnzip {

    enum UnzipError: LocalizedError {
        case corrupt(String)
        case unsupported(String)

        var errorDescription: String? {
            switch self {
            case .corrupt(let reason):
                return "IPA corrompido ou incompleto: \(reason)"
            case .unsupported(let reason):
                return "IPA nao suportado: \(reason)"
            }
        }
    }

    private struct Entry {
        var name: String
        var method: UInt16
        var crc: UInt32
        var compressedSize: UInt64
        var uncompressedSize: UInt64
        var localHeaderOffset: UInt64
        var externalAttributes: UInt32

        var isDirectory: Bool { name.hasSuffix("/") }
        var posixMode: UInt32 { externalAttributes >> 16 }
        var isSymlink: Bool { (posixMode & 0o170000) == 0o120000 }
    }

    private static let chunkSize = 262_144

    // MARK: - Public

    /// Extrai o IPA e devolve a URL do .app (mesmo contrato do
    /// FileManager.unzipAppBundle do SideSign).
    static func unzipAppBundle(at ipaURL: URL,
                               to directoryURL: URL,
                               progress: ((Double) -> Void)? = nil) throws -> URL {
        try unzipArchive(at: ipaURL, to: directoryURL, progress: progress)

        let payload = directoryURL.appendingPathComponent("Payload")
        let contents = try FileManager.default.contentsOfDirectory(atPath: payload.path)
        for file in contents where file.lowercased().hasSuffix(".app") {
            let appURL = payload.appendingPathComponent(file)
            let outputURL = directoryURL.appendingPathComponent(file)
            if FileManager.default.fileExists(atPath: outputURL.path) {
                try FileManager.default.removeItem(at: outputURL)
            }
            try FileManager.default.moveItem(at: appURL, to: outputURL)
            try? FileManager.default.removeItem(at: payload)
            return outputURL
        }
        throw UnzipError.corrupt("nenhum .app dentro de Payload")
    }

    static func unzipArchive(at archiveURL: URL,
                             to directoryURL: URL,
                             progress: ((Double) -> Void)? = nil) throws {
        let handle = try FileHandle(forReadingFrom: archiveURL)
        defer { try? handle.close() }

        let fileSize = try handle.seekToEnd()
        let entries = try readEntries(handle: handle, fileSize: fileSize)
        let totalBytes = entries.reduce(UInt64(0)) { $0 + $1.uncompressedSize }
        var extractedBytes: UInt64 = 0

        try FileManager.default.createDirectory(at: directoryURL,
                                                withIntermediateDirectories: true,
                                                attributes: nil)

        for entry in entries {
            if entry.name.hasPrefix("__MACOSX") || entry.name.contains("/__MACOSX/") {
                continue
            }
            try autoreleasepool {
                try extract(entry, handle: handle, to: directoryURL)
            }
            extractedBytes += entry.uncompressedSize
            if totalBytes > 0 {
                progress?(Double(extractedBytes) / Double(totalBytes))
            }
        }
        progress?(1)
    }

    // MARK: - Central directory (ZIP64)

    private static func readEntries(handle: FileHandle, fileSize: UInt64) throws -> [Entry] {
        guard fileSize >= 22 else { throw UnzipError.corrupt("arquivo pequeno demais") }

        // End Of Central Directory: procura a assinatura no rabo do arquivo.
        let tailLength = min(fileSize, 65_536 + 22)
        try handle.seek(toOffset: fileSize - tailLength)
        let tail = try readExact(handle, count: Int(tailLength))

        var eocdOffset: Int? = nil
        if tail.count >= 22 {
            for i in stride(from: tail.count - 22, through: 0, by: -1) {
                if tail.uint32LE(at: i) == 0x0605_4b50 {
                    let commentLength = Int(tail.uint16LE(at: i + 20))
                    if i + 22 + commentLength == tail.count {
                        eocdOffset = i
                        break
                    }
                }
            }
        }
        guard let eocd = eocdOffset else {
            throw UnzipError.corrupt("fim do diretorio central nao encontrado")
        }

        var totalEntries = UInt64(tail.uint16LE(at: eocd + 10))
        var cdSize = UInt64(tail.uint32LE(at: eocd + 12))
        var cdOffset = UInt64(tail.uint32LE(at: eocd + 16))

        // ZIP64: valores sentinela no EOCD apontam para o registro ZIP64,
        // localizado pelo locator de 20 bytes logo antes do EOCD.
        if totalEntries == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF {
            guard eocd >= 20, tail.uint32LE(at: eocd - 20) == 0x0706_4b50 else {
                throw UnzipError.corrupt("locator ZIP64 nao encontrado")
            }
            let zip64Offset = tail.uint64LE(at: eocd - 20 + 8)
            try handle.seek(toOffset: zip64Offset)
            let record = try readExact(handle, count: 56)
            guard record.uint32LE(at: 0) == 0x0606_4b50 else {
                throw UnzipError.corrupt("registro ZIP64 invalido")
            }
            totalEntries = record.uint64LE(at: 32)
            cdSize = record.uint64LE(at: 40)
            cdOffset = record.uint64LE(at: 48)
        }

        guard cdOffset + cdSize <= fileSize else {
            throw UnzipError.corrupt("diretorio central fora do arquivo")
        }

        // Le entrada a entrada: o diretorio nunca vai inteiro p/ memoria.
        var entries: [Entry] = []
        entries.reserveCapacity(Int(min(totalEntries, 100_000)))
        try handle.seek(toOffset: cdOffset)

        for _ in 0..<totalEntries {
            let header = try readExact(handle, count: 46)
            guard header.uint32LE(at: 0) == 0x0201_4b50 else {
                throw UnzipError.corrupt("entrada do diretorio central invalida")
            }
            let method = header.uint16LE(at: 10)
            let crc = header.uint32LE(at: 16)
            var compressedSize = UInt64(header.uint32LE(at: 20))
            var uncompressedSize = UInt64(header.uint32LE(at: 24))
            let nameLength = Int(header.uint16LE(at: 28))
            let extraLength = Int(header.uint16LE(at: 30))
            let commentLength = Int(header.uint16LE(at: 32))
            let externalAttributes = header.uint32LE(at: 38)
            var localHeaderOffset = UInt64(header.uint32LE(at: 42))

            let nameData = try readExact(handle, count: nameLength)
            let name = String(decoding: nameData, as: UTF8.self)
            let extra = try readExact(handle, count: extraLength)
            if commentLength > 0 {
                try handle.seek(toOffset: handle.offsetInFile + UInt64(commentLength))
            }

            // Extra ZIP64 (0x0001): so traz os campos que estao sentinela,
            // nesta ordem: descomprimido, comprimido, offset local.
            if uncompressedSize == 0xFFFF_FFFF || compressedSize == 0xFFFF_FFFF
                || localHeaderOffset == 0xFFFF_FFFF {
                var cursor = 0
                while cursor + 4 <= extra.count {
                    let tag = extra.uint16LE(at: cursor)
                    let size = Int(extra.uint16LE(at: cursor + 2))
                    let valueStart = cursor + 4
                    guard valueStart + size <= extra.count else { break }
                    if tag == 0x0001 {
                        var p = valueStart
                        if uncompressedSize == 0xFFFF_FFFF, p + 8 <= valueStart + size {
                            uncompressedSize = extra.uint64LE(at: p); p += 8
                        }
                        if compressedSize == 0xFFFF_FFFF, p + 8 <= valueStart + size {
                            compressedSize = extra.uint64LE(at: p); p += 8
                        }
                        if localHeaderOffset == 0xFFFF_FFFF, p + 8 <= valueStart + size {
                            localHeaderOffset = extra.uint64LE(at: p); p += 8
                        }
                    }
                    cursor = valueStart + size
                }
            }

            entries.append(Entry(name: name,
                                 method: method,
                                 crc: crc,
                                 compressedSize: compressedSize,
                                 uncompressedSize: uncompressedSize,
                                 localHeaderOffset: localHeaderOffset,
                                 externalAttributes: externalAttributes))
        }
        return entries
    }

    // MARK: - Extract one entry, streaming

    private static func extract(_ entry: Entry, handle: FileHandle, to directoryURL: URL) throws {
        // Sem path traversal: nada de ".." nem caminho absoluto.
        let components = entry.name.split(separator: "/", omittingEmptySubsequences: true)
        guard !entry.name.hasPrefix("/"),
              !components.contains("..") else {
            throw UnzipError.corrupt("caminho invalido no IPA: \(entry.name)")
        }
        var outputURL = directoryURL
        for component in components {
            outputURL.appendPathComponent(String(component))
        }

        let permissions = entry.posixMode & 0o777

        if entry.isDirectory {
            try FileManager.default.createDirectory(at: outputURL,
                                                    withIntermediateDirectories: true,
                                                    attributes: nil)
            applyPermissions(permissions, to: outputURL)
            return
        }

        try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true,
                                                attributes: nil)
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }

        if entry.isSymlink {
            // Alvo do link e pequeno por definicao.
            guard entry.uncompressedSize < 4096 else {
                throw UnzipError.corrupt("symlink grande demais: \(entry.name)")
            }
            var target = Data()
            try streamEntry(entry, handle: handle) { target.append($0) }
            let targetPath = String(decoding: target, as: UTF8.self)
            try FileManager.default.createSymbolicLink(atPath: outputURL.path,
                                                       withDestinationPath: targetPath)
            return
        }

        FileManager.default.createFile(atPath: outputURL.path, contents: nil, attributes: nil)
        let outHandle = try FileHandle(forWritingTo: outputURL)
        do {
            try streamEntry(entry, handle: handle) { chunk in
                try outHandle.write(contentsOf: chunk)
            }
            try outHandle.close()
        } catch {
            try? outHandle.close()
            try? FileManager.default.removeItem(at: outputURL)
            throw error
        }
        applyPermissions(permissions, to: outputURL)
    }

    /// Descomprime a entrada pedaco a pedaco e entrega cada pedaco ao sink.
    /// Memoria maxima: dois buffers de 256 KB, qualquer que seja o arquivo.
    private static func streamEntry(_ entry: Entry,
                                    handle: FileHandle,
                                    sink: (Data) throws -> Void) throws {
        // Cabecalho local: nome/extra podem diferir do diretorio central.
        try handle.seek(toOffset: entry.localHeaderOffset)
        let localHeader = try readExact(handle, count: 30)
        guard localHeader.uint32LE(at: 0) == 0x0403_4b50 else {
            throw UnzipError.corrupt("cabecalho local invalido: \(entry.name)")
        }
        let nameLength = UInt64(localHeader.uint16LE(at: 26))
        let extraLength = UInt64(localHeader.uint16LE(at: 28))
        try handle.seek(toOffset: entry.localHeaderOffset + 30 + nameLength + extraLength)

        var crc = CRC32()
        var produced: UInt64 = 0

        func emit(_ chunk: Data) throws {
            crc.update(chunk)
            produced += UInt64(chunk.count)
            try sink(chunk)
        }

        switch entry.method {
        case 0:
            // Stored: copia direta em pedacos.
            var remaining = entry.compressedSize
            while remaining > 0 {
                let count = Int(min(UInt64(chunkSize), remaining))
                let chunk = try readExact(handle, count: count)
                remaining -= UInt64(chunk.count)
                try emit(chunk)
            }

        case 8:
            // DEFLATE cru via Compression (COMPRESSION_ZLIB = raw deflate).
            let inBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
            let outBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
            defer {
                inBuffer.deallocate()
                outBuffer.deallocate()
            }

            var stream = compression_stream(dst_ptr: outBuffer,
                                            dst_size: chunkSize,
                                            src_ptr: inBuffer,
                                            src_size: 0,
                                            state: nil)
            guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
                    == COMPRESSION_STATUS_OK else {
                throw UnzipError.corrupt("nao foi possivel iniciar o descompressor")
            }
            defer { compression_stream_destroy(&stream) }

            var remaining = entry.compressedSize
            while true {
                if stream.src_size == 0 && remaining > 0 {
                    let count = Int(min(UInt64(chunkSize), remaining))
                    let chunk = try readExact(handle, count: count)
                    chunk.copyBytes(to: inBuffer, count: chunk.count)
                    remaining -= UInt64(chunk.count)
                    stream.src_ptr = UnsafePointer(inBuffer)
                    stream.src_size = chunk.count
                }

                stream.dst_ptr = outBuffer
                stream.dst_size = chunkSize
                let flags: Int32 = remaining == 0 ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                let status = compression_stream_process(&stream, flags)
                let written = chunkSize - stream.dst_size
                if written > 0 {
                    try emit(Data(bytes: outBuffer, count: written))
                }

                if status == COMPRESSION_STATUS_END {
                    break
                }
                guard status == COMPRESSION_STATUS_OK else {
                    throw UnzipError.corrupt("falha ao descomprimir \(entry.name)")
                }
                if written == 0 && stream.src_size == 0 && remaining == 0 {
                    throw UnzipError.corrupt("arquivo truncado no IPA: \(entry.name)")
                }
            }

        default:
            throw UnzipError.unsupported("metodo de compressao \(entry.method) em \(entry.name)")
        }

        guard produced == entry.uncompressedSize else {
            throw UnzipError.corrupt("tamanho extraido nao bate em \(entry.name)")
        }
        if entry.crc != 0 && crc.value != entry.crc {
            throw UnzipError.corrupt("CRC nao bate em \(entry.name)")
        }
    }

    private static func applyPermissions(_ permissions: UInt32, to url: URL) {
        guard permissions != 0 else { return }
        try? FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: permissions)],
            ofItemAtPath: url.path)
    }

    private static func readExact(_ handle: FileHandle, count: Int) throws -> Data {
        if count == 0 { return Data() }
        var data = Data()
        data.reserveCapacity(count)
        while data.count < count {
            guard let chunk = try handle.read(upToCount: count - data.count),
                  !chunk.isEmpty else {
                throw UnzipError.corrupt("fim inesperado do arquivo")
            }
            data.append(chunk)
        }
        return data
    }

    // MARK: - CRC32 incremental

    private struct CRC32 {
        private static let table: [UInt32] = (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }

        private var state: UInt32 = 0xFFFF_FFFF
        var value: UInt32 { state ^ 0xFFFF_FFFF }

        mutating func update(_ data: Data) {
            var crc = state
            let table = Self.table
            data.withUnsafeBytes { buffer in
                for i in 0..<buffer.count {
                    crc = table[Int((crc ^ UInt32(buffer[i])) & 0xFF)] ^ (crc >> 8)
                }
            }
            state = crc
        }
    }
}

private extension Data {
    func uint16LE(at offset: Int) -> UInt16 {
        UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }

    func uint32LE(at offset: Int) -> UInt32 {
        UInt32(uint16LE(at: offset)) | (UInt32(uint16LE(at: offset + 2)) << 16)
    }

    func uint64LE(at offset: Int) -> UInt64 {
        UInt64(uint32LE(at: offset)) | (UInt64(uint32LE(at: offset + 4)) << 32)
    }
}
