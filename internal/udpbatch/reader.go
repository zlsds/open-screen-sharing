package udpbatch

// Reader receives available datagrams without waiting to fill the batch.
// The returned slices may be used until Release or the next Read.
type Reader interface {
	Read() ([][]byte, error)
	Release()
	DroppedOversized() uint64
}
