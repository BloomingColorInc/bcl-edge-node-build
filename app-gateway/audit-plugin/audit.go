// Package gatewayaudit records best-effort gateway connection events.
package gatewayaudit

import (
	"encoding/json"
	"fmt"
	"net"
	"sync"
	"sync/atomic"
	"time"

	"github.com/caddyserver/caddy/v2"
	"github.com/caddyserver/caddy/v2/caddyconfig/caddyfile"
	"github.com/mholt/caddy-l4/layer4"
	"go.uber.org/zap"
)

const socketPath = "/run/gateway-audit/ingest.sock"

type event struct {
	Type       string   `json:"type"`
	Time       float64  `json:"time"`
	Instance   string   `json:"instance"`
	ID         string   `json:"id,omitempty"`
	Remote     string   `json:"remote,omitempty"`
	Local      string   `json:"local,omitempty"`
	ServerName string   `json:"server_name,omitempty"`
	Dropped    uint64   `json:"dropped"`
	Metrics    *metrics `json:"metrics,omitempty"`
}

type sender struct {
	queue      chan event
	dropped    atomic.Uint64
	counter    atomic.Uint64
	instance   string
	logger     *zap.Logger
	meter      meter
	started    time.Time
	deployment *deployment
}

var shared struct {
	once   sync.Once
	sender *sender
}

func init() {
	caddy.RegisterModule(&Handler{})
}

type Handler struct {
	Mode string `json:"mode,omitempty"`
}

func (*Handler) CaddyModule() caddy.ModuleInfo {
	return caddy.ModuleInfo{ID: "layer4.handlers.gateway_audit", New: func() caddy.Module { return new(Handler) }}
}

func (h *Handler) Provision(ctx caddy.Context) error {
	if h.Mode != "start" && h.Mode != "accepted" && h.Mode != "rejected" {
		return fmt.Errorf("invalid gateway audit mode %q", h.Mode)
	}
	shared.once.Do(func() {
		s := &sender{
			queue:      make(chan event, 4096),
			instance:   fmt.Sprintf("%d", time.Now().UnixNano()),
			logger:     ctx.Logger(h),
			started:    time.Now(),
			deployment: runningDeployment(),
		}
		shared.sender = s
		go s.run(ctx)
	})
	return nil
}

func (h *Handler) Handle(cx *layer4.Connection, next layer4.Handler) error {
	s := shared.sender
	id, _ := cx.GetVar("gateway_audit_id").(string)
	if h.Mode == "start" {
		id = fmt.Sprintf("%s-%d", s.instance, s.counter.Add(1))
		cx.SetVar("gateway_audit_id", id)
		// Matching may already have prefetched bytes; count them once on admission.
		counted := &meteredConn{Conn: cx.Conn, meter: &s.meter, pending: uint64(len(cx.MatchingBytes()))}
		cx.Conn = counted
		cx.SetVar("gateway_audit_meter", counted)
		defer counted.finish()
	}
	name, _ := cx.Replacer().Get("l4.tls.server_name")
	serverName, _ := name.(string)
	if len(serverName) > 253 {
		serverName = ""
	}
	outcome := h.Mode
	if outcome == "rejected" && serverName == "" {
		outcome = "incomplete"
	}
	s.enqueue(event{Type: outcome, ID: id, Remote: cx.RemoteAddr().String(), Local: cx.LocalAddr().String(), ServerName: serverName})
	if h.Mode != "start" {
		cx.SetVar("gateway_audit_decided", true)
		if h.Mode == "accepted" {
			if counted, ok := cx.GetVar("gateway_audit_meter").(*meteredConn); ok {
				counted.accept()
			} else {
				return fmt.Errorf("gateway audit accepted handler requires a start handler")
			}
		}
		return next.Handle(cx)
	}
	err := next.Handle(cx)
	if cx.GetVar("gateway_audit_decided") != true {
		s.enqueue(event{Type: "incomplete", ID: id, Remote: cx.RemoteAddr().String(), Local: cx.LocalAddr().String()})
	}
	return err
}

func (s *sender) enqueue(e event) {
	e.Time = float64(time.Now().UnixNano()) / 1e9
	e.Instance = s.instance
	select {
	case s.queue <- e:
	default:
		s.dropped.Add(1)
	}
}

func (s *sender) run(ctx caddy.Context) {
	ticker := time.NewTicker(5 * time.Second)
	defer ticker.Stop()
	var conn net.Conn
	var lastError bool
	defer func() {
		if conn != nil {
			_ = conn.Close()
		}
	}()
	send := func(e event) {
		e.Dropped = s.dropped.Load()
		data, err := json.Marshal(e)
		if err == nil && conn == nil {
			conn, err = net.DialTimeout("unixgram", socketPath, 100*time.Millisecond)
		}
		if err == nil {
			err = conn.SetWriteDeadline(time.Now().Add(100 * time.Millisecond))
		}
		if err == nil {
			_, err = conn.Write(data)
		}
		if err != nil {
			if e.Type != "heartbeat" {
				s.dropped.Add(1)
			}
			if conn != nil {
				_ = conn.Close()
				conn = nil
			}
			if !lastError {
				s.logger.Error("gateway connection logging unavailable", zap.Error(err))
				lastError = true
			}
		} else if lastError {
			s.logger.Info("gateway connection logging resumed", zap.Uint64("dropped", s.dropped.Load()))
			lastError = false
		}
	}
	for {
		select {
		case <-ctx.Done():
			return
		case e := <-s.queue:
			send(e)
		case <-ticker.C:
			snapshot := s.meter.snapshot()
			snapshot.Uptime = time.Since(s.started).Seconds()
			snapshot.CPU, snapshot.CPUError = readCPU("/sys/fs/cgroup/cpu.stat")
			snapshot.Deployment = s.deployment
			send(event{Type: "heartbeat", Time: float64(time.Now().UnixNano()) / 1e9, Instance: s.instance, Metrics: &snapshot})
		}
	}
}

func (h *Handler) UnmarshalCaddyfile(d *caddyfile.Dispenser) error {
	d.Next()
	if !d.AllArgs(&h.Mode) {
		return d.ArgErr()
	}
	return nil
}

var (
	_ caddy.Provisioner     = (*Handler)(nil)
	_ caddyfile.Unmarshaler = (*Handler)(nil)
	_ layer4.NextHandler    = (*Handler)(nil)
)
