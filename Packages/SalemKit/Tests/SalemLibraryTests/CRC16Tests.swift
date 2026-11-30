import SalemCore
import Testing

@testable import SalemLibrary

/// The frame CRC (polynomial 0x8005, initial 0, unreflected: CRC-16/UMTS in the CRC catalogues).
struct CRC16Tests {
    private func crc(_ bytes: [UInt8], chunk: Int = .max) -> UInt16 {
        var crc = CRC16()
        var start = 0
        while start < bytes.count {
            let end = min(bytes.count, start + chunk)
            bytes[start..<end].withUnsafeBytes { crc.update($0) }
            start = end
        }
        return crc.value
    }

    /// Bit by bit, straight from the polynomial.
    private func reference(_ bytes: [UInt8]) -> UInt16 {
        bytes.reduce(UInt16(0)) { crc, byte in
            (0..<8).reduce(crc ^ UInt16(byte) << 8) { crc, _ in crc & 0x8000 != 0 ? crc << 1 ^ 0x8005 : crc << 1 }
        }
    }

    @Test func matchesTheCatalogueCheckValue() {
        #expect(crc(Array("123456789".utf8)) == 0xFEE8)
    }

    @Test(arguments: [1, 2, 7, 8, 9, 64, 1_000])
    func anySplitGivesTheBitByBitResult(chunk: Int) {
        var rng = SplitMix64(seed: UInt64(chunk))
        let bytes = (0..<1_000).map { _ in UInt8.random(in: 0...255, using: &rng) }
        #expect(crc(bytes, chunk: chunk) == reference(bytes))
    }
}
