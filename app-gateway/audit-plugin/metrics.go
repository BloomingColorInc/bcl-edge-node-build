package gatewayaudit

import (
	"fmt"
	"net"
	"os"
	"strconv"
	"strings"
	"sync"
)

type cpuMetrics struct {
	UsageUsec     uint64 `json:"usage_usec"`
	ThrottledUsec uint64 `json:"throttled_usec"`
	Throttled     uint64 `json:"nr_throttled"`
}

type metrics struct {
	Upload   uint64      `json:"upload_bytes"`
	Download uint64      `json:"download_bytes"`
	Active   uint64      `json:"active_connections"`
	Uptime   float64     `json:"uptime_seconds"`
	CPU      *cpuMetrics `json:"cpu"`
	CPUError string      `json:"cpu_error,omitempty"`
}

type meter struct {
	mu sync.Mutex
	metrics
}

func (m *meter) snapshot() metrics {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.metrics
}

// Only the client-facing socket is metered, not the two proxy legs.
// Embedding net.Conn deliberately avoids io.ReaderFrom/io.WriterTo bypasses.
type meteredConn struct {
	net.Conn
	meter    *meter
	pending  uint64
	accepted bool
}

func (c *meteredConn) Read(p []byte) (int, error) {
	n, err := c.Conn.Read(p)
	c.meter.mu.Lock()
	if c.accepted {
		c.meter.Upload += uint64(n)
	} else {
		c.pending += uint64(n)
	}
	c.meter.mu.Unlock()
	return n, err
}

func (c *meteredConn) Write(p []byte) (int, error) {
	n, err := c.Conn.Write(p)
	c.meter.mu.Lock()
	if c.accepted {
		c.meter.Download += uint64(n)
	}
	c.meter.mu.Unlock()
	return n, err
}

func (c *meteredConn) accept() {
	c.meter.mu.Lock()
	defer c.meter.mu.Unlock()
	if !c.accepted {
		c.accepted = true
		c.meter.Upload += c.pending
		c.pending = 0
		c.meter.Active++
	}
}

func (c *meteredConn) finish() {
	c.meter.mu.Lock()
	defer c.meter.mu.Unlock()
	if c.accepted {
		c.meter.Active--
		c.accepted = false
	}
}

func (c *meteredConn) CloseWrite() error {
	if conn, ok := c.Conn.(interface{ CloseWrite() error }); ok {
		return conn.CloseWrite()
	}
	return fmt.Errorf("gateway connection does not support half-close")
}

func readCPU(path string) (*cpuMetrics, string) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err.Error()
	}
	values := make(map[string]uint64)
	for _, line := range strings.Split(string(data), "\n") {
		fields := strings.Fields(line)
		if len(fields) == 2 {
			value, err := strconv.ParseUint(fields[1], 10, 64)
			if err != nil {
				return nil, fmt.Sprintf("invalid cgroup CPU counter %s: %v", fields[0], err)
			}
			values[fields[0]] = value
		}
	}
	for _, key := range []string{"usage_usec", "throttled_usec", "nr_throttled"} {
		if _, ok := values[key]; !ok {
			return nil, "cgroup v2 CPU counter missing: " + key
		}
	}
	return &cpuMetrics{UsageUsec: values["usage_usec"], ThrottledUsec: values["throttled_usec"], Throttled: values["nr_throttled"]}, ""
}
