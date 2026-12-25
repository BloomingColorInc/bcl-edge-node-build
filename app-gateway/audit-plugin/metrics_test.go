package gatewayaudit

import (
	"bytes"
	"io"
	"net"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/mholt/caddy-l4/layer4"
	"go.uber.org/zap"
)

type testConn struct {
	input      *bytes.Reader
	output     bytes.Buffer
	halfClosed bool
}

func (c *testConn) Read(p []byte) (int, error)     { return c.input.Read(p) }
func (c *testConn) Write(p []byte) (int, error)    { return c.output.Write(p) }
func (*testConn) Close() error                     { return nil }
func (*testConn) LocalAddr() net.Addr              { return &net.TCPAddr{Port: 443} }
func (*testConn) RemoteAddr() net.Addr             { return &net.TCPAddr{Port: 1234} }
func (*testConn) SetDeadline(time.Time) error      { return nil }
func (*testConn) SetReadDeadline(time.Time) error  { return nil }
func (*testConn) SetWriteDeadline(time.Time) error { return nil }
func (c *testConn) CloseWrite() error              { c.halfClosed = true; return nil }

func TestBufferedAdmissionAndCopies(t *testing.T) {
	s := &sender{queue: make(chan event, 8), instance: "test"}
	previous := shared.sender
	shared.sender = s
	defer func() { shared.sender = previous }()
	conn := &testConn{input: bytes.NewReader([]byte("upload"))}
	cx := layer4.WrapConnection(conn, []byte("hello"), zap.NewNop())
	start, accepted := &Handler{Mode: "start"}, &Handler{Mode: "accepted"}
	err := start.Handle(cx, layer4.HandlerFunc(func(cx *layer4.Connection) error {
		return accepted.Handle(cx, layer4.HandlerFunc(func(cx *layer4.Connection) error {
			var upload bytes.Buffer
			if _, err := io.Copy(&upload, cx); err != nil {
				return err
			}
			if upload.String() != "helloupload" {
				t.Fatalf("buffer replay: %q", upload.String())
			}
			if _, err := io.Copy(cx, bytes.NewReader([]byte("download"))); err != nil {
				return err
			}
			snapshot := s.meter.snapshot()
			if snapshot.Upload != 11 || snapshot.Download != 8 || snapshot.Active != 1 {
				t.Fatalf("active snapshot: %+v", snapshot)
			}
			counted := cx.Conn.(*meteredConn)
			if _, ok := any(counted).(io.ReaderFrom); ok {
				t.Fatal("copy can bypass writes")
			}
			if _, ok := any(counted).(io.WriterTo); ok {
				t.Fatal("copy can bypass reads")
			}
			return counted.CloseWrite()
		}))
	}))
	if err != nil {
		t.Fatal(err)
	}
	if !conn.halfClosed || conn.output.String() != "download" || s.meter.snapshot().Active != 0 {
		t.Fatal("connection lifecycle or payload changed")
	}
}

func TestPendingRejectedAndConcurrentTransfers(t *testing.T) {
	var m meter
	rejected := &meteredConn{Conn: &testConn{input: bytes.NewReader([]byte("reject"))}, meter: &m, pending: 5}
	if _, err := io.Copy(io.Discard, rejected); err != nil {
		t.Fatal(err)
	}
	rejected.finish()
	if snapshot := m.snapshot(); snapshot.Upload != 0 || snapshot.Download != 0 || snapshot.Active != 0 {
		t.Fatalf("rejected bytes counted: %+v", snapshot)
	}
	var wg sync.WaitGroup
	for i := 0; i < 20; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			conn := &meteredConn{Conn: &testConn{input: bytes.NewReader(make([]byte, 1024))}, meter: &m}
			if _, err := conn.Read(make([]byte, 10)); err != nil {
				t.Error(err)
			}
			conn.accept()
			conn.accept()
			if _, err := io.Copy(io.Discard, conn); err != nil {
				t.Error(err)
			}
			if _, err := io.Copy(conn, bytes.NewReader(make([]byte, 2048))); err != nil {
				t.Error(err)
			}
			conn.finish()
		}()
	}
	wg.Wait()
	if snapshot := m.snapshot(); snapshot.Upload != 20*1024 || snapshot.Download != 20*2048 || snapshot.Active != 0 {
		t.Fatalf("concurrent totals: %+v", snapshot)
	}
}

func TestCPUAvailability(t *testing.T) {
	path := filepath.Join(t.TempDir(), "cpu.stat")
	if cpu, err := readCPU(path); cpu != nil || err == "" {
		t.Fatal("missing file not reported")
	}
	if err := os.WriteFile(path, []byte("usage_usec 5000000\nnr_throttled 12\nthrottled_usec 200000\n"), 0600); err != nil {
		t.Fatal(err)
	}
	cpu, err := readCPU(path)
	if err != "" || cpu.UsageUsec != 5000000 || cpu.ThrottledUsec != 200000 || cpu.Throttled != 12 {
		t.Fatalf("CPU: %+v %s", cpu, err)
	}
	if err := os.WriteFile(path, []byte("usage_usec invalid\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if cpu, err := readCPU(path); cpu != nil || err == "" {
		t.Fatal("invalid counter not reported")
	}
}
