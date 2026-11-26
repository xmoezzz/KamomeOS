// Host tests execute the actual page-table/reference algorithms in heap-backed
// physical memory. Architectural translation/cache operations are no-ops here;
// the EL0 QEMU gate separately checks hardware protections and SIGBUS delivery.
private enum HostPhysicalPool {
    static let pool = UnsafeMutableRawPointer.allocate(byteCount: VirtualMemory.pageCount * 4096, alignment: 4096)
    static let bitmap = UnsafeMutablePointer<UInt8>.allocate(capacity: VirtualMemory.pageCount)
}
func arch_page_pool_start() -> UInt64 { UInt64(UInt(bitPattern: HostPhysicalPool.pool)) }
func arch_page_pool_end() -> UInt64 { arch_page_pool_start() + UInt64(VirtualMemory.pageCount * 4096) }
func arch_page_bitmap() -> UInt64 { UInt64(UInt(bitPattern: HostPhysicalPool.bitmap)) }
func arch_kernel_text_start() -> UInt64 { 0x40200000 }
func arch_kernel_text_end() -> UInt64 { 0x40201000 }
func arch_kernel_rodata_start() -> UInt64 { 0x40201000 }
func arch_kernel_rodata_end() -> UInt64 { 0x40202000 }
func arch_cpu_id() -> UInt64 { 0 }
func arch_vm_switch(_ root: UInt64) {}
func arch_vm_flush() {}
func arch_sync_icache(_ address: UInt64, _ length: UInt64) {}
func arch_dma_barrier() {}
func panic(_ text: StaticString) -> Never { fatalError(String(describing: text)) }
extension Clock { static func milliseconds() -> UInt64 { tick += 1; return tick } }
extension Console { static func put(_ byte: UInt8) {} }
