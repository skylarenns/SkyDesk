/// Preserve scalar boundaries within each 20-unit keyboard event.
func forEachTextChunk(_ text: String, submit: ([UInt16]) -> Void) {
    let limit = 20
    var chunk: [UInt16] = []
    chunk.reserveCapacity(limit)
    for unit in text.utf16 {
        if chunk.count == limit || (chunk.count == limit - 1 && (0xD800...0xDBFF).contains(unit)) {
            submit(chunk)
            chunk.removeAll(keepingCapacity: true)
        }
        chunk.append(unit)
    }
    if !chunk.isEmpty { submit(chunk) }
}
