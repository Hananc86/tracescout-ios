import Foundation
#if canImport(MachO)
import MachO

@_silgen_name("_NSGetMachExecuteHeader")
private func ts_NSGetMachExecuteHeader() -> UnsafeRawPointer?
#endif

public enum MachOBuildIdentity {
    /// Why no identity was declared. Closed tokens, never a value.
    public enum Refusal: String, Error, Equatable {
        case notMachO64 = "not_macho64"
        case notMainExecutable = "not_main_executable"
        case truncated = "truncated_load_commands"
        case missingUUID = "missing_uuid"
        case ambiguousUUID = "ambiguous_uuid"
        case zeroUUID = "zero_uuid"
        case unknownArch = "unknown_arch"
        case noMainExecutableImage = "no_main_executable_image"
        case unsupportedPlatform = "unsupported_platform"
    }

    public struct Identity: Equatable {
        public let uuid: String
        public let arch: String

        public let textVMSize: UInt64?
        public init(uuid: String, arch: String, textVMSize: UInt64? = nil) {
            self.uuid = uuid
            self.arch = arch
            self.textVMSize = textVMSize
        }
    }

    static let mhMagic64: UInt32 = 0xFEED_FACF
    static let mhExecute: UInt32 = 0x2
    static let lcUUID: UInt32 = 0x1B
    static let lcSegment64: UInt32 = 0x19

    static let segmentCommand64Size = 72
    static let headerSize = 32

    static let maxLoadCommandBytes = 1 << 20

    public static func identity(fromImage bytes: UnsafeRawBufferPointer) -> Result<Identity, Refusal> {
        guard bytes.count >= headerSize else { return .failure(.notMachO64) }
        let magic = u32(bytes, 0)
        guard magic == mhMagic64 else { return .failure(.notMachO64) }
        let cputype = u32(bytes, 4)
        let cpusubtype = u32(bytes, 8)
        let filetype = u32(bytes, 12)
        let ncmds = Int(u32(bytes, 16))
        let sizeofcmds = Int(u32(bytes, 20))
        guard filetype == mhExecute else { return .failure(.notMainExecutable) }
        guard let arch = archName(cputype: cputype, cpusubtype: cpusubtype) else {
            return .failure(.unknownArch)
        }
        guard sizeofcmds <= maxLoadCommandBytes,
              headerSize + sizeofcmds <= bytes.count else { return .failure(.truncated) }
        let end = headerSize + sizeofcmds
        var at = headerSize
        var found: [UInt8]? = nil
        var textSizes: [UInt64] = []
        for _ in 0..<ncmds {
            guard at + 8 <= end else { return .failure(.truncated) }
            let cmd = u32(bytes, at)
            let cmdsize = Int(u32(bytes, at + 4))
            guard cmdsize >= 8, cmdsize % 8 == 0, at + cmdsize <= end else {
                return .failure(.truncated)
            }
            if cmd == lcUUID {
                guard cmdsize == 24 else { return .failure(.truncated) }
                guard found == nil else { return .failure(.ambiguousUUID) }
                found = (0..<16).map { bytes[at + 8 + $0] }
            } else if cmd == lcSegment64, cmdsize >= segmentCommand64Size {
                let name = (0..<16).map { bytes[at + 8 + $0] }
                if name == textSegmentName { textSizes.append(u64(bytes, at + 32)) }
            }
            at += cmdsize
        }
        guard at == end else { return .failure(.truncated) }
        guard let raw = found else { return .failure(.missingUUID) }
        guard raw.contains(where: { $0 != 0 }) else { return .failure(.zeroUUID) }
        return .success(Identity(uuid: canonicalUUID(raw), arch: arch,
                                 textVMSize: textSizes.count == 1 && textSizes[0] > 0 ? textSizes[0] : nil))
    }

    static func archName(cputype: UInt32, cpusubtype: UInt32) -> String? {
        let sub = cpusubtype & 0x00FF_FFFF
        switch cputype {
        case 0x0100_0007: return "x86_64"
        case 0x0100_000C: return sub == 2 ? "arm64e" : "arm64"
        default: return nil
        }
    }

    static func canonicalUUID(_ b: [UInt8]) -> String {
        let hex = b.map { String(format: "%02X", $0) }.joined()
        let s = Array(hex)
        return String(s[0..<8]) + "-" + String(s[8..<12]) + "-" + String(s[12..<16])
            + "-" + String(s[16..<20]) + "-" + String(s[20..<32])
    }

    static let textSegmentName: [UInt8] = Array("__TEXT".utf8) + [UInt8](repeating: 0, count: 10)

    private static func u64(_ b: UnsafeRawBufferPointer, _ at: Int) -> UInt64 {
        UInt64(u32(b, at)) | UInt64(u32(b, at + 4)) << 32
    }

    private static func u32(_ b: UnsafeRawBufferPointer, _ at: Int) -> UInt32 {
        UInt32(b[at]) | UInt32(b[at + 1]) << 8 | UInt32(b[at + 2]) << 16 | UInt32(b[at + 3]) << 24
    }

    public static func mainExecutable() -> Result<Identity, Refusal> {
        #if canImport(MachO)
        guard let raw = ts_NSGetMachExecuteHeader() else { return .failure(.noMainExecutableImage) }
        guard raw.load(as: UInt32.self) == mhMagic64 else { return .failure(.notMachO64) }
        guard raw.load(fromByteOffset: 12, as: UInt32.self) == mhExecute else {
            return .failure(.notMainExecutable)
        }
        let sizeofcmds = Int(raw.load(fromByteOffset: 20, as: UInt32.self))
        guard sizeofcmds <= maxLoadCommandBytes else { return .failure(.truncated) }
        return identity(fromImage: UnsafeRawBufferPointer(start: raw, count: headerSize + sizeofcmds))
        #else
        return .failure(.unsupportedPlatform)
        #endif
    }

    static let processIdentity: Identity? = {
        if case .success(let id) = mainExecutable() { return id }
        return nil
    }()

    static let processDeclaration: MobileEvent.BuildIdentity? = processIdentity.map { .declaring($0) }
}

extension MobileEvent {
    public struct BuildIdentity: Encodable, Equatable {
        public struct NativeArtifact: Encodable, Equatable {
            public let kind: String
            public let identifier: String
            public let arch: String?
        }
        public let nativeArtifacts: [NativeArtifact]

        static func declaring(_ id: MachOBuildIdentity.Identity) -> BuildIdentity {
            BuildIdentity(nativeArtifacts: [
                NativeArtifact(kind: "dsym_uuid", identifier: id.uuid, arch: id.arch)
            ])
        }
    }
}
