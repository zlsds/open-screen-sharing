package rfb

import (
	"net"
	"time"
)

type Statistics struct {
	RoundTrip      time.Duration
	RoundTripKnown bool
	ReceivedBytes  uint64
}

func (c *Client) Statistics() Statistics {
	tcp, ok := c.conn.(*net.TCPConn)
	if !ok {
		return Statistics{}
	}
	return tcpStatistics(tcp)
}
